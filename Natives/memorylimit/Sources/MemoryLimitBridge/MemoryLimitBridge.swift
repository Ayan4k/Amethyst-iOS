//
//  MemoryLimitBridge.swift
//  Amethyst-iOS
//
//  Objective-C facing bridge over SideSign for the launcher's
//  "Memory Limit" settings section.
//
//  Flow: sign in with the Apple ID that signed this copy of Amethyst,
//  pick the developer team, pick the App ID matching the installed
//  bundle, then enable the INCREASED_MEMORY_LIMIT capability (and
//  EXTENDED_VIRTUAL_ADDRESSING when Apple accepts it) on that App ID
//  through the Apple Developer API, preserving every capability the
//  App ID already has. The new provisioning profile is downloaded to
//  verify the entitlement landed. The user still has to reinstall /
//  refresh the app from their sideloader for the new profile to apply.
//
//  The Apple ID password is only held in memory for the duration of
//  the sign-in call and is never stored. Anisette provisioning data
//  (device identifier + ADI blob) is kept in the Keychain so repeat
//  sign-ins do not re-provision from scratch.
//
//  Logic follows the approach of iRAM-Plus (MIT,
//  https://github.com/NexSideloading/iRAM-Plus); this is an original
//  implementation against the SideSign API.
//

import Foundation
import Security
import SideSign
import AnisetteKit

@objc(AMEMemoryLimitBridge)
public final class AMEMemoryLimitBridge: NSObject, @unchecked Sendable {

    @objc(shared) public static let shared = AMEMemoryLimitBridge()

    // MARK: - Anisette servers
    //
    // Server picker modelled on SideInstaller's Settings > Anisette
    // Server (https://github.com/FrizzleM/SideInstaller): "Auto"
    // starts with the server that signed in last, then tries the
    // others, the ones most likely to work first; picking a server
    // (or a custom address) tries only that one. The list is the
    // community list SideStore and iLoader read from
    // (servers.sidestore.io/servers.json), refreshed live when the
    // Memory Limit section opens, with the bundled snapshot below
    // used until then and whenever the fetch fails.

    private struct AnisetteServerOption {
        let name: String
        let address: String
    }

    /// Snapshot of the community list, in list order.
    private static let bundledAnisetteServers: [AnisetteServerOption] = [
        .init(name: "SideStore", address: "https://ani.sidestore.io"),
        .init(name: "SideStore (.app)", address: "https://ani.sidestore.app"),
        .init(name: "SideStore (.zip)", address: "https://ani.sidestore.zip"),
        .init(name: "SideStore (.xyz)", address: "https://ani.846969.xyz"),
        .init(name: "SideStore (New)", address: "https://new.ani.sidestore.io"),
        .init(name: "jkcoxson", address: "https://mac-ani.jkcoxson.com"),
        // The community list still calls this "jkcoxson (Windows ADI)";
        // it runs Apple's macOS ADI library now.
        .init(name: "jkcoxson (Mac ADI)", address: "https://ani.jkcoxson.com"),
        .init(name: "SideStore (Windows ADI)", address: "https://win.ani.sidestore.io"),
        .init(name: "nythepegasus", address: "https://ani.npeg.us"),
        .init(name: "Macley", address: "http://5.249.163.88:6969"),
        .init(name: "WE. Studio", address: "https://anisette.wedotstud.io"),
        .init(name: "SteX", address: "https://ani.xu30.top"),
        .init(name: "owoellen", address: "https://ani.owoellen.rocks"),
        .init(name: "iDH Server", address: "https://ani.idevicehacked.com"),
        .init(name: "neoarz", address: "https://ani.neoarz.com"),
        .init(name: "pythonplayer123", address: "https://ani3server.fly.dev"),
        .init(name: "Jayden's Server", address: "https://ani.jaydenha.uk"),
        .init(name: "crystall1nedev's server", address: "https://anisette.crystall1ne.dev"),
        .init(name: "ethxn's omnisette server :3", address: "https://omni.ethxn.xyz"),
        .init(name: "koremi", address: "https://ani.sjwon0368.dpdns.org"),
        .init(name: "uwucloud", address: "https://ani.uwucloud.fun"),
        .init(name: "Lill q", address: "https://anisette.lillq.me"),
    ]

    /// Mac-ADI servers that are not on the community list, appended
    /// to it (as SideInstaller and iLoader list them).
    private static let extraAnisetteServers: [AnisetteServerOption] = [
        .init(name: "StikStore (Mac ADI)", address: "https://ani3.stikstore.app"),
        .init(name: "StikStore 2 (Mac ADI)", address: "https://ani2.stikstore.app"),
        .init(name: "iLoader (Mac ADI)", address: "https://ani.iloader.app"),
        .init(name: "iLoader 2 (Mac ADI)", address: "https://ani2.iloader.app"),
    ]

    /// The server a first sign-in starts with in Auto: lillq's pool,
    /// which hands out a client Apple currently lets through.
    private static let defaultAnisetteServer = "https://anisette.lillq.me"
    /// The only server builds before the picker signed in through
    /// first. Anyone with a saved anisette identity provisioned it
    /// there (or through new.ani.sidestore.io after a fall-through),
    /// so Auto keeps starting there for them instead of moving
    /// libraries and costing a fresh provisioning and 2FA.
    private static let legacyAnisetteServer = "https://ani.sidestore.io"

    /// Hosts on Apple's macOS ADI library, in the order Auto tries
    /// them. An identity provisioned through one works with the
    /// others; the remaining community servers run the Android
    /// library, whose sign-in token Apple refuses (-80046), so Auto
    /// leaves them out unless one is the saved pick.
    private static let macADIOrder = [
        "new.ani.sidestore.io", "mac-ani.jkcoxson.com", "ani.iloader.app",
        "ani3.stikstore.app", "ani2.iloader.app", "ani.jkcoxson.com",
        "ani2.stikstore.app",
    ]
    private static let windowsADIHosts: Set<String> = ["win.ani.sidestore.io"]
    private static let poolHosts: Set<String> = ["anisette.lillq.me"]

    private static let anisetteAutoKey = "anisetteServerAuto"
    private static let anisetteURLKey = "anisetteServerURL"
    private static let anisetteListURL = URL(string: "https://servers.sidestore.io/servers.json")!

    /// The live list once fetched; bundled until then.
    private var cachedAnisetteServers: [AnisetteServerOption]?

    private var anisetteServers: [AnisetteServerOption] {
        lock.lock()
        defer { lock.unlock() }
        return cachedAnisetteServers
            ?? Self.bundledAnisetteServers + Self.extraAnisetteServers
    }

    /// Whether sign-in may fall through to other servers. On by
    /// default, as in SideInstaller.
    @objc(anisetteServerAuto) public var anisetteServerAuto: Bool {
        get { (UserDefaults.standard.object(forKey: Self.anisetteAutoKey) as? Bool) ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.anisetteAutoKey)
            NSLog("[Amethyst] MemoryLimitBridge anisette server selection: %@",
                  newValue ? "Auto" : anisetteServerURL)
        }
    }

    /// The picked server, or the one Auto starts with (the last one
    /// that signed in). Saved across launches.
    @objc(anisetteServerURL) public var anisetteServerURL: String {
        get {
            if let saved = UserDefaults.standard.string(forKey: Self.anisetteURLKey),
               !saved.isEmpty {
                return saved
            }
            let start = BridgeKeychain.shared.anisetteDeviceIdentifier != nil
                ? Self.legacyAnisetteServer : Self.defaultAnisetteServer
            UserDefaults.standard.set(start, forKey: Self.anisetteURLKey)
            return start
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            UserDefaults.standard.set(trimmed, forKey: Self.anisetteURLKey)
            NSLog("[Amethyst] MemoryLimitBridge anisette server set to %@", trimmed)
        }
    }

    /// Name of the server Auto starts with, for "Starts with %@".
    @objc(anisetteAutoStartServerName) public var anisetteAutoStartServerName: String {
        let url = anisetteServerURL
        return anisetteServers.first {
            Self.normalizedAnisetteAddress($0.address) == Self.normalizedAnisetteAddress(url)
        }?.name ?? url
    }

    /// The picker list as [{name, address}]: bundled snapshot, or
    /// the live list once `refreshAnisetteServers` has fetched it.
    @objc(anisetteServers) public func anisetteServerOptions() -> [[String: String]] {
        anisetteServers.map { ["name": $0.name, "address": $0.address] }
    }

    /// Refreshes the picker list from the community list, keeping
    /// the bundled one when the fetch fails.
    @objc(refreshAnisetteServersWithCompletion:) public func refreshAnisetteServers(
        completion: @escaping ([[String: String]]) -> Void
    ) {
        Task {
            do {
                var request = URLRequest(url: Self.anisetteListURL)
                request.timeoutInterval = 15
                request.setValue("Amethyst", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: request)
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(statusCode),
                      let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let entries = body["servers"] as? [[String: Any]]
                else { throw BridgeError.message("HTTP \(statusCode)") }
                var servers: [AnisetteServerOption] = entries.compactMap { entry in
                    guard let name = entry["name"] as? String,
                          let address = entry["address"] as? String,
                          URL(string: address)?.host != nil
                    else { return nil }
                    // The list still calls jkcoxson's moved server
                    // "jkcoxson (Windows ADI)".
                    let relabeled = Self.macADIOrder.contains(URL(string: address)?.host ?? "")
                        ? name.replacingOccurrences(of: "Windows ADI", with: "Mac ADI")
                        : name
                    return AnisetteServerOption(name: relabeled, address: address)
                }
                guard !servers.isEmpty else {
                    throw BridgeError.message("empty server list")
                }
                for extra in Self.extraAnisetteServers where !servers.contains(where: {
                    Self.normalizedAnisetteAddress($0.address)
                        == Self.normalizedAnisetteAddress(extra.address)
                }) {
                    servers.append(extra)
                }
                lock.lock()
                cachedAnisetteServers = servers
                lock.unlock()
                NSLog("[Amethyst] MemoryLimitBridge loaded %d anisette servers", servers.count)
            } catch {
                NSLog("[Amethyst] MemoryLimitBridge couldn't refresh anisette servers (%@); using %d bundled",
                      error.localizedDescription, anisetteServers.count)
            }
            completion(anisetteServerOptions())
        }
    }

    private static func normalizedAnisetteAddress(_ address: String) -> String {
        var value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value.lowercased()
    }

    private enum AnisetteLibrary { case pool, mac, windows, other }

    private static func anisetteLibrary(of address: String) -> AnisetteLibrary {
        let host = URL(string: normalizedAnisetteAddress(address))?.host?.lowercased() ?? ""
        if poolHosts.contains(host) { return .pool }
        if macADIOrder.contains(host) { return .mac }
        if windowsADIHosts.contains(host) { return .windows }
        return .other
    }

    /// Servers sign-in tries, in order. A picked server is the only
    /// one. In Auto: the saved pick first (it keeps the anisette
    /// identity and Apple's trust in that machine), then lillq's
    /// pool, the Mac-ADI servers most likely to work first, then
    /// the Windows-ADI one. The other community servers are left
    /// out of Auto for the reason at `macADIOrder`.
    private func anisetteCandidates() -> [URL] {
        let pick = anisetteServerURL
        guard anisetteServerAuto else {
            return URL(string: pick).map { [$0] } ?? []
        }
        let servers = anisetteServers
        func addresses(_ library: AnisetteLibrary) -> [String] {
            servers.filter { Self.anisetteLibrary(of: $0.address) == library }
                .map(\.address)
        }
        let mac = Self.macADIOrder.compactMap { host in
            servers.first {
                URL(string: Self.normalizedAnisetteAddress($0.address))?.host?.lowercased() == host
            }?.address
        } + addresses(.mac)
        var seen = Set<String>()
        var ordered: [URL] = []
        for address in [pick] + addresses(.pool) + mac + addresses(.windows) {
            let key = Self.normalizedAnisetteAddress(address)
            guard !key.isEmpty, seen.insert(key).inserted,
                  let url = URL(string: address), url.host != nil
            else { continue }
            ordered.append(url)
        }
        return ordered
    }
    // Fallback client identity, used only when the anisette server's
    // /v3/client_info cannot be fetched. These are the values the
    // SideStore anisette servers currently advertise there. Builds
    // 60-63 hardcoded an iMac18,3 / macOS 27 identity instead, so a
    // freshly provisioned ADI identity was presented to GrandSlam
    // with a device description that did not match the one the
    // server provisioned it under, and GrandSlam answered HTTP 503
    // on every first sign-in (savedIdentifier=no in the log).
    private let fallbackClientInfo = "<MacBookPro13,3> <Mac OS X;10.12.6;16G29> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    private let fallbackUserAgent = "akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0"

    private struct ClientIdentity {
        let clientInfo: String
        let userAgent: String
    }

    private let lock = NSLock()
    private var account: Account?
    private var session: Session?
    private var teams: [Team] = []
    private var selectedTeam: Team?
    private var appIDs: [AppID] = []
    // The anisette server that produced the identity Apple accepted at
    // sign-in. Later authenticated requests must keep using it instead
    // of reverting to the first server, which may be the unreachable
    // one sign-in fell through from.
    private var signedInAnisetteServerURL: URL?

    private override init() {
        super.init()
        NSLog("[Amethyst] MemoryLimitBridge loaded (SideSign)")
    }

    // MARK: - Objective-C API
    //
    // Selector names are pinned explicitly: the launcher declares this
    // interface by hand in LauncherPrefMemoryLimitViewController.m, and
    // build 60 crashed on device with an unrecognized selector for the
    // inferred sign-in name. Do not rely on @objc name inference here.

    /// Signs in and returns the developer teams as
    /// [{name, identifier}]. `verificationCodeHandler` is called on an
    /// arbitrary queue when Apple asks for a two-factor code; reply with
    /// the code, or nil to cancel sign-in.
    @objc(signInWithAppleID:password:verificationCodeHandler:completion:) public func signIn(
        appleID: String,
        password: String,
        verificationCodeHandler: @escaping (@escaping (String?) -> Void) -> Void,
        completion: @escaping ([[String: String]]?, String?) -> Void
    ) {
        Task {
            do {
                let teams = try await self.performSignIn(
                    appleID: appleID,
                    password: password,
                    verificationCodeHandler: verificationCodeHandler
                )
                completion(teams.map { ["name": $0.name, "identifier": $0.identifier] }, nil)
            } catch {
                completion(nil, Self.describe(error))
            }
        }
    }

    /// Fetches the App IDs of a team as
    /// [{name, bundleIdentifier, identifier, increasedMemoryLimit}].
    @objc(fetchAppIDsWithTeamIdentifier:completion:) public func fetchAppIDs(
        teamIdentifier: String,
        completion: @escaping ([[String: String]]?, String?) -> Void
    ) {
        Task {
            do {
                let ids = try await self.performFetchAppIDs(teamIdentifier: teamIdentifier)
                completion(ids.map {
                    [
                        "name": $0.name,
                        "bundleIdentifier": $0.bundleIdentifier,
                        "identifier": $0.identifier,
                        "increasedMemoryLimit": $0.features[.increasedMemoryLimit] == "true" ? "1" : "0"
                    ]
                }, nil)
            } catch {
                completion(nil, Self.describe(error))
            }
        }
    }

    /// Enables Increased Memory Limit (and Extended Virtual Addressing
    /// when accepted) on the App ID. Result keys: httpStatus,
    /// verifiedIncreasedMemoryLimit, verifiedExtendedVirtualAddressing,
    /// extendedVirtualAddressingEnabled, message.
    @objc(enableMemoryLimitWithAppIDIdentifier:completion:) public func enableMemoryLimit(
        appIDIdentifier: String,
        completion: @escaping (NSDictionary?, String?) -> Void
    ) {
        Task {
            do {
                let result = try await self.performEnableMemoryLimit(appIDIdentifier: appIDIdentifier)
                completion(result as NSDictionary, nil)
            } catch {
                completion(nil, Self.describe(error))
            }
        }
    }

    @objc(signOut) public func signOut() {
        lock.lock()
        account = nil
        session = nil
        teams = []
        selectedTeam = nil
        appIDs = []
        signedInAnisetteServerURL = nil
        lock.unlock()
        NSLog("[Amethyst] MemoryLimitBridge signed out")
    }

    // MARK: - Sign-in

    private func performSignIn(
        appleID: String,
        password: String,
        verificationCodeHandler: @escaping (@escaping (String?) -> Void) -> Void
    ) async throws -> [Team] {
        // Try the candidate servers in order (`anisetteCandidates`):
        // just the picked one, or in Auto the last one that signed
        // in and then the others most likely to work first.
        // Failing to fetch anisette data from one server (a TLS or
        // other connection error to that host, as in the iPad log
        // where ani.sidestore.io could not be reached securely)
        // must not end sign-in while another candidate remains. A
        // GrandSlam 503 likewise means the provisioning identity
        // that server produced was rejected, so discard that
        // server's identity and fall through; so does Apple
        // refusing the sign-in token for that server's ADI library
        // (-80046). Anything else (wrong password, cancelled 2FA,
        // rate limiting) would fail through every server, so it
        // stops sign-in instead of replaying the password at each.
        let candidates = anisetteCandidates()
        guard !candidates.isEmpty else {
            throw BridgeError.message("The anisette server address is not valid. Pick another server in the Anisette Server section.")
        }
        NSLog("[Amethyst] MemoryLimitBridge anisette selection=%@ candidates=%d startsWith=%@",
              anisetteServerAuto ? "Auto" : "manual", candidates.count,
              candidates[0].host ?? candidates[0].absoluteString)
        var authentication: AuthSession?
        var authenticatedServerURL: URL?
        var lastError: Error?
        for (index, serverURL) in candidates.enumerated() {
            NSLog("[Amethyst] MemoryLimitBridge fetching anisette data from %@ (%d/%d)",
                  serverURL.host ?? serverURL.absoluteString, index + 1, candidates.count)
            let anisetteData: AnisetteData
            do {
                anisetteData = try await fetchAnisetteData(serverURL: serverURL)
            } catch {
                lastError = error
                guard index < candidates.count - 1 else { throw error }
                let nsError = error as NSError
                NSLog("[Amethyst] MemoryLimitBridge anisette fetch via %@ failed (\(nsError.domain) \(nsError.code): %@); trying next anisette server",
                      serverURL.host ?? "?", error.localizedDescription)
                continue
            }
            NSLog("[Amethyst] MemoryLimitBridge authenticating with Apple (gsa.apple.com)")
            do {
                authentication = try await authenticateWithApple(
                    appleID: appleID, password: password,
                    anisetteData: anisetteData,
                    verificationCodeHandler: verificationCodeHandler)
                authenticatedServerURL = serverURL
                break
            } catch {
                let unavailable = Self.isGrandSlamUnavailable(error)
                guard unavailable || Self.isTokenRefusal(error) else { throw error }
                if unavailable {
                    // The identity this server provisioned was
                    // rejected; do not present it again next time.
                    BridgeKeychain.shared.clearAnisetteIdentity(
                        for: serverURL.absoluteString)
                }
                lastError = error
                guard index < candidates.count - 1 else { throw error }
                NSLog("[Amethyst] MemoryLimitBridge Apple auth via %@ failed (%@); trying next anisette server",
                      serverURL.host ?? "?",
                      unavailable ? "GrandSlam 503" : "token refused -80046")
            }
        }
        guard let authentication else { throw lastError! }
        let fetchedTeams = try await DeveloperPortal.shared.fetchTeams(
            for: authentication.account,
            session: authentication.session
        )
        guard !fetchedTeams.isEmpty else {
            throw BridgeError.message("No developer teams were returned for this Apple Account.")
        }

        if anisetteServerAuto, let authenticatedServerURL {
            // Auto starts with the server that signed in last.
            anisetteServerURL = authenticatedServerURL.absoluteString
        }
        lock.lock()
        account = authentication.account
        session = authentication.session
        teams = fetchedTeams
        selectedTeam = fetchedTeams.first
        appIDs = []
        signedInAnisetteServerURL = authenticatedServerURL
        lock.unlock()

        NSLog("[Amethyst] MemoryLimitBridge signed in via %@, %d team(s)",
              authenticatedServerURL?.host ?? "?", fetchedTeams.count)
        return fetchedTeams
    }


    private func authenticateWithApple(
        appleID: String,
        password: String,
        anisetteData: AnisetteData,
        verificationCodeHandler: @escaping (@escaping (String?) -> Void) -> Void
    ) async throws -> AuthSession {
        try await DeveloperPortal.shared.authenticate(
            appleID: appleID,
            password: password,
            anisetteData: anisetteData,
            xcodeVersion: "26.0",
            verificationHandler: { request in
                if case .selectDeliveryMethod(let preferredMode, let phoneNumbers) = request {
                    switch preferredMode {
                    case .trustedDevice:
                        return .requestTrustedDevice
                    case .sms:
                        return .requestSMS(phoneID: phoneNumbers.first?.id ?? "1")
                    case .voice:
                        return .requestVoice(phoneID: phoneNumbers.first?.id ?? "1")
                    }
                }
                let code: String? = await withCheckedContinuation { continuation in
                    verificationCodeHandler { code in
                        continuation.resume(returning: code)
                    }
                }
                guard let code, !code.isEmpty else { return .cancel }
                return .verificationCode(code)
            }
        )
    }

    /// True when GrandSlam answered with an HTTP 503 HTML page instead of
    /// the expected plist (SideSign surfaces it as invalidResponseFormat
    /// carrying the raw HTML payload).
    private static func isGrandSlamUnavailable(_ error: Error) -> Bool {
        let text = (error as? LocalizedError)?.errorDescription
            ?? (error as NSError).localizedDescription
        return text.contains("503") && text.contains("Service Temporarily Unavailable")
    }

    /// True when Apple refused the sign-in token for the anisette
    /// data's ADI library (-80046): another library's server may
    /// still be accepted, so Auto falls through.
    private static func isTokenRefusal(_ error: Error) -> Bool {
        let text = (error as? LocalizedError)?.errorDescription
            ?? (error as NSError).localizedDescription
        return text.contains("-80046")
    }

    private func performFetchAppIDs(teamIdentifier: String) async throws -> [AppID] {
        lock.lock()
        let session = self.session
        let team = teams.first { $0.identifier == teamIdentifier }
        lock.unlock()
        guard let session else { throw BridgeError.message("Please sign in first.") }
        guard let team else { throw BridgeError.message("That developer team is no longer available. Sign in again.") }

        let ids = try await DeveloperPortal.shared.fetchAppIDs(for: team, session: session)
        guard !ids.isEmpty else {
            throw BridgeError.message("No App IDs were found for this developer team.")
        }

        lock.lock()
        selectedTeam = team
        appIDs = ids
        lock.unlock()

        NSLog("[Amethyst] MemoryLimitBridge fetched %d App ID(s)", ids.count)
        return ids
    }

    // MARK: - Capability enablement

    private func performEnableMemoryLimit(appIDIdentifier: String) async throws -> [String: Any] {
        lock.lock()
        let session = self.session
        let team = self.selectedTeam
        let appID = appIDs.first { $0.identifier == appIDIdentifier }
        lock.unlock()
        guard let session, let team else { throw BridgeError.message("Please sign in first.") }
        guard let appID else {
            throw BridgeError.message("That App ID is no longer available. Fetch the App ID list again.")
        }

        NSLog("[Amethyst] MemoryLimitBridge enabling memory limit for %@ (%@)",
              appID.name, appID.bundleIdentifier)

        // Read the App ID's current capabilities first so the update
        // preserves everything already enabled instead of replacing it.
        let existing = try await fetchCurrentCapabilities(appID: appID, team: team, session: session)
        NSLog("[Amethyst] MemoryLimitBridge App ID has %d existing capabilit(ies)", existing.count)

        var requested = existing
        for capability in ["INCREASED_MEMORY_LIMIT", "EXTENDED_VIRTUAL_ADDRESSING"]
        where !requested.contains(where: { $0.id == capability }) {
            requested.append(Capability(id: capability, settings: []))
        }

        var statusCode: Int
        var extendedVirtualAddressingEnabled = true
        do {
            statusCode = try await patchCapabilities(requested, appID: appID, team: team, session: session)
        } catch {
            // Extended Virtual Addressing is not accepted for every App
            // ID; retry with Increased Memory Limit alone rather than
            // failing the whole operation.
            NSLog("[Amethyst] MemoryLimitBridge combined capability update failed (%@), retrying without EXTENDED_VIRTUAL_ADDRESSING",
                  Self.describe(error))
            let withoutEVA = requested.filter { $0.id != "EXTENDED_VIRTUAL_ADDRESSING" }
            statusCode = try await patchCapabilities(withoutEVA, appID: appID, team: team, session: session)
            extendedVirtualAddressingEnabled = existing.contains { $0.id == "EXTENDED_VIRTUAL_ADDRESSING" }
        }
        NSLog("[Amethyst] MemoryLimitBridge Apple accepted capability update (HTTP %d)", statusCode)

        var verifiedIML = false
        var verifiedEVA = false
        var message = "Apple accepted the capability update."
        do {
            let profile = try await DeveloperPortal.shared.downloadProvisioningProfile(
                for: appID, team: team, session: session
            )
            verifiedIML = profile.entitlements["com.apple.developer.kernel.increased-memory-limit"] as? Bool == true
            verifiedEVA = profile.entitlements["com.apple.developer.kernel.extended-virtual-addressing"] as? Bool == true
            if verifiedIML {
                message += "\n\nVerified: Increased Memory Limit is present in the downloaded provisioning profile."
            } else {
                message += "\n\nThe downloaded profile does not contain the entitlement yet. Refresh or regenerate the profile, then sign and reinstall the app."
            }
        } catch {
            message += "\n\nApple accepted the request, but profile verification failed: \(Self.describe(error))"
        }

        return [
            "httpStatus": statusCode,
            "verifiedIncreasedMemoryLimit": verifiedIML,
            "verifiedExtendedVirtualAddressing": verifiedEVA,
            "extendedVirtualAddressingEnabled": extendedVirtualAddressingEnabled,
            "message": message
        ]
    }

    private struct Capability {
        let id: String
        let settings: [[String: Any]]
    }

    private func fetchCurrentCapabilities(appID: AppID, team: Team, session: Session) async throws -> [Capability] {
        let url = DeveloperPortal.shared.servicesBaseURL
            .appendingPathComponent("bundleIds")
            .appendingPathComponent(appID.identifier)

        // Developer services reads are team-scoped through the same
        // wrapper SideSign uses for its JSON services requests: a POST
        // carrying X-HTTP-Method-Override: GET and the query (teamId
        // included) in urlEncodedQueryParams. A plain GET with no team
        // is rejected with HTTP 403 "Please select a team."
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "teamId", value: team.identifier),
            URLQueryItem(name: "include", value: "bundleIdCapabilities")
        ]
        guard let query = components.percentEncodedQuery else {
            throw BridgeError.message("Could not build the App ID request.")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("GET", forHTTPHeaderField: "X-HTTP-Method-Override")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["urlEncodedQueryParams": query]
        )
        request.timeoutInterval = 45
        try await applyAuthHeaders(to: &request, session: session)
        NSLog("[Amethyst] MemoryLimitBridge reading App ID capabilities (team-scoped)")

        let (data, response) = try await URLSession.shared.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let errors = body?["errors"] as? [[String: Any]], !errors.isEmpty {
            throw BridgeError.message("Apple rejected reading the App ID (HTTP \(statusCode)): \(Self.appleErrorText(errors))")
        }
        guard (200..<300).contains(statusCode) else {
            // Refuse to continue blind: patching without knowing the
            // current set could drop capabilities the App ID relies on.
            throw BridgeError.message("Could not read the App ID's current capabilities (HTTP \(statusCode)). Nothing was changed.")
        }

        var capabilities: [Capability] = []
        for item in body?["included"] as? [[String: Any]] ?? [] {
            guard item["type"] as? String == "bundleIdCapabilities",
                  let attributes = item["attributes"] as? [String: Any],
                  attributes["enabled"] as? Bool == true,
                  let relationships = item["relationships"] as? [String: Any],
                  let capability = relationships["capability"] as? [String: Any],
                  let capabilityData = capability["data"] as? [String: Any],
                  let capabilityID = capabilityData["id"] as? String
            else { continue }
            let settings = attributes["settings"] as? [[String: Any]] ?? []
            capabilities.append(Capability(id: capabilityID, settings: settings))
        }
        return capabilities
    }

    private func patchCapabilities(
        _ capabilities: [Capability],
        appID: AppID,
        team: Team,
        session: Session
    ) async throws -> Int {
        let url = DeveloperPortal.shared.servicesBaseURL
            .appendingPathComponent("bundleIds")
            .appendingPathComponent(appID.identifier)
        let capabilityPayload: [[String: Any]] = capabilities.map { capability in
            [
                "type": "bundleIdCapabilities",
                "attributes": ["enabled": true, "settings": capability.settings],
                "relationships": ["capability": ["data": ["type": "capabilities", "id": capability.id]]]
            ]
        }
        let payload: [String: Any] = [
            "data": [
                "type": "bundleIds",
                "id": appID.identifier,
                "attributes": [
                    "identifier": appID.bundleIdentifier,
                    "teamId": team.identifier,
                    "seedId": team.identifier,
                    "bundleType": "bundle",
                    "name": appID.name,
                    "hasExclusiveManagedCapabilities": false
                ],
                "relationships": ["bundleIdCapabilities": ["data": capabilityPayload]]
            ]
        ]

        // The PATCH is team-scoped through data.attributes.teamId /
        // seedId above, matching iRAM-Plus; the profile download below
        // passes the team to SideSign, which sends teamId itself.
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        request.timeoutInterval = 45
        try await applyAuthHeaders(to: &request, session: session)

        let (data, response) = try await URLSession.shared.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let errors = body?["errors"] as? [[String: Any]], !errors.isEmpty {
            throw BridgeError.message("Apple rejected the capability update (HTTP \(statusCode)): \(Self.appleErrorText(errors))")
        }
        guard (200..<300).contains(statusCode), body?["data"] is [String: Any] else {
            let raw = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw BridgeError.message(
                "Unable to update the App ID (HTTP \(statusCode)): \(raw.isEmpty ? "No server error details were returned." : String(raw.prefix(1200)))"
            )
        }
        return statusCode
    }

    private func applyAuthHeaders(to request: inout URLRequest, session: Session) async throws {
        lock.lock()
        let serverURL = signedInAnisetteServerURL
        lock.unlock()
        let anisetteData = try await fetchAnisetteData(serverURL: serverURL)
        AnisetteDataManager.toHTTPHeaders(data: anisetteData).forEach {
            request.setValue($0.value, forHTTPHeaderField: $0.key)
        }
        let headers = DeveloperPortal.shared.customHeaders
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("en-us", forHTTPHeaderField: "Accept-Language")
        request.setValue(headers.developerServices.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(headers.grandSlam.authApp, forHTTPHeaderField: "X-Apple-App-Info")
        request.setValue(session.xcodeVersion, forHTTPHeaderField: "X-Xcode-Version")
        request.setValue(session.dsid, forHTTPHeaderField: "X-Apple-I-Identity-Id")
        request.setValue(session.authToken, forHTTPHeaderField: "X-Apple-GS-Token")
        request.setValue(anisetteData.locale, forHTTPHeaderField: "X-Apple-I-Locale")
    }

    // MARK: - Anisette

    /// Fetches the client identity the anisette server advertises at
    /// /v3/client_info, so provisioning headers, the AnisetteData
    /// handed to SideSign, and the GrandSlam / AppleAuth User-Agent
    /// all describe the same device the server provisions for.
    /// Falls back to the values the servers currently advertise.
    private func fetchClientIdentity(serverURL: URL) async -> ClientIdentity {
        let fallback = ClientIdentity(clientInfo: fallbackClientInfo, userAgent: fallbackUserAgent)
        let url = serverURL.appendingPathComponent("v3").appendingPathComponent("client_info")
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            let (data, response) = try await URLSession.shared.data(for: request)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(statusCode),
                  let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let clientInfo = body["client_info"] as? String, !clientInfo.isEmpty,
                  let userAgent = body["user_agent"] as? String, !userAgent.isEmpty
            else {
                NSLog("[Amethyst] MemoryLimitBridge client_info fetch from %@ unusable (HTTP %d), using fallback identity",
                      serverURL.host ?? "?", statusCode)
                return fallback
            }
            NSLog("[Amethyst] MemoryLimitBridge client identity from %@ client_info=%@",
                  serverURL.host ?? "?", clientInfo)
            return ClientIdentity(clientInfo: clientInfo, userAgent: userAgent)
        } catch {
            let nsError = error as NSError
            NSLog("[Amethyst] MemoryLimitBridge client_info fetch from %@ failed (\(nsError.domain) \(nsError.code): %@), using fallback identity",
                  serverURL.host ?? "?", error.localizedDescription)
            return fallback
        }
    }

    private func fetchAnisetteData(serverURL: URL? = nil) async throws -> AnisetteData {
        let serverURL = serverURL ?? URL(string: anisetteServerURL)
            ?? URL(string: Self.defaultAnisetteServer)!
        let keychain = BridgeKeychain.shared
        // One-time wipe: identities provisioned by builds 60-63 were
        // created under the mismatched hardcoded client identity, so
        // reusing that blob would keep drawing the same GrandSlam
        // rejection. Clear it once, marked by a storage version.
        if keychain.clientInfoIdentityVersion != "2" {
            NSLog("[Amethyst] MemoryLimitBridge clearing anisette identity provisioned under old client identity (one-time)")
            keychain.anisetteDeviceIdentifier = nil
            keychain.adiBlob = nil
            keychain.clientInfoIdentityVersion = "2"
        }
        let identity = await fetchClientIdentity(serverURL: serverURL)
        DeveloperPortal.shared.customHeaders.grandSlam.userAgent = identity.userAgent
        DeveloperPortal.shared.customHeaders.appleAuth.userAgent = identity.userAgent
        // One saved identity per server: an identity provisioned
        // through one ADI library is refused by the others
        // (-45061), so falling through in Auto must not overwrite
        // the identity the previous server will accept next time.
        // Builds before the picker kept a single identity, used
        // with ani.sidestore.io (or new.ani.sidestore.io after a
        // fall-through); it is adopted as that server's identity.
        var saved = keychain.anisetteIdentity(for: serverURL.absoluteString)
        if saved.identifier == nil,
           ["ani.sidestore.io", "new.ani.sidestore.io"].contains(serverURL.host ?? ""),
           let legacyIdentifier = keychain.anisetteDeviceIdentifier {
            saved = (legacyIdentifier, keychain.adiBlob)
        }
        let savedIdentifier = saved.identifier
        let identifier = savedIdentifier ?? UUID()
        let savedBlob = savedIdentifier == nil ? nil : saved.blob
        NSLog("[Amethyst] MemoryLimitBridge anisette server=%@ savedIdentifier=%@ savedBlob=%@",
              serverURL.host ?? "?",
              savedIdentifier == nil ? "no" : "yes",
              savedBlob == nil ? "no" : "yes")

        let manager = AnisetteDataManager(mode: .remote(server: serverURL))
        let headers = AnisetteRequestHeaders().with {
            $0.clientInfo = identity.clientInfo
            $0.userAgent = identity.userAgent
        }

        let result: (data: AnisetteData, newAdiBlob: Data?)
        do {
            result = try await manager.fetchAnisetteData(
                identifier: identifier,
                existingAdiBlob: savedBlob,
                headers: headers
            )
        } catch SideSign.AnisetteError.badServerResponse(_, let payload)
            where savedBlob != nil && payload.contains("-45061") {
            // Provisioning expired; retry once with a fresh session.
            NSLog("[Amethyst] MemoryLimitBridge anisette provisioning expired, retrying fresh")
            result = try await manager.fetchAnisetteData(identifier: identifier, headers: headers)
        }

        if let newBlob = result.newAdiBlob {
            keychain.setAnisetteIdentity(identifier: identifier, blob: newBlob,
                                         for: serverURL.absoluteString)
            let readBack = keychain.anisetteIdentity(for: serverURL.absoluteString)
            NSLog("[Amethyst] MemoryLimitBridge anisette identity saved=%@",
                  readBack.identifier == identifier && readBack.blob == newBlob ? "yes" : "NO")
        } else {
            NSLog("[Amethyst] MemoryLimitBridge anisette fetch returned no new ADI blob (savedIdentifier was %@)",
                  savedIdentifier == nil ? "no" : "yes")
        }
        return result.data
    }

    // MARK: - Errors

    private enum BridgeError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self {
            case .message(let text): return text
            }
        }
    }

    private static func appleErrorText(_ errors: [[String: Any]]) -> String {
        let message = errors.compactMap {
            ($0["detail"] as? String) ?? ($0["title"] as? String) ?? ($0["code"] as? String)
        }.joined(separator: "; ")
        return message.isEmpty ? "Unknown Apple API error" : message
    }

    private static func describe(_ error: Error) -> String {
        if isGrandSlamUnavailable(error) {
            NSLog("[Amethyst] MemoryLimitBridge sign-in failed: Apple GrandSlam returned HTTP 503 (raw payload suppressed from UI)")
            return "Apple's sign-in server returned 503 (Service Temporarily Unavailable). Please try again in a few minutes."
        }
        var lines: [String] = []
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription, !description.isEmpty {
            lines.append(description)
        } else {
            lines.append((error as NSError).localizedDescription)
        }
        if let localized = error as? LocalizedError {
            if let reason = localized.failureReason { lines.append("Reason: \(reason)") }
            if let suggestion = localized.recoverySuggestion { lines.append("Suggestion: \(suggestion)") }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Keychain (anisette provisioning only, never passwords)

private final class BridgeKeychain {
    static let shared = BridgeKeychain()

    private let service = Bundle.main.bundleIdentifier ?? "org.angelauramc.amethyst"

    var anisetteDeviceIdentifier: UUID? {
        get {
            guard let data = read(key: "anisetteDeviceIdentifier"),
                  let string = String(data: data, encoding: .utf8)
            else { return nil }
            return UUID(uuidString: string)
        }
        set {
            write(key: "anisetteDeviceIdentifier", data: newValue?.uuidString.data(using: .utf8))
        }
    }

    var adiBlob: Data? {
        get { read(key: "adiBlob") }
        set { write(key: "adiBlob", data: newValue) }
    }

    var clientInfoIdentityVersion: String? {
        get {
            guard let data = read(key: "clientInfoIdentityVersion") else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set { write(key: "clientInfoIdentityVersion", data: newValue?.data(using: .utf8)) }
    }

    /// The saved anisette identity for one server address.
    func anisetteIdentity(for address: String) -> (identifier: UUID?, blob: Data?) {
        let suffix = "|" + address.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let identifier = read(key: "anisetteDeviceIdentifier" + suffix)
            .flatMap { String(data: $0, encoding: .utf8) }
            .flatMap(UUID.init(uuidString:))
        return (identifier, identifier == nil ? nil : read(key: "adiBlob" + suffix))
    }

    func setAnisetteIdentity(identifier: UUID, blob: Data, for address: String) {
        let suffix = "|" + address.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        write(key: "anisetteDeviceIdentifier" + suffix,
              data: identifier.uuidString.data(using: .utf8))
        write(key: "adiBlob" + suffix, data: blob)
    }

    func clearAnisetteIdentity(for address: String) {
        let suffix = "|" + address.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        write(key: "anisetteDeviceIdentifier" + suffix, data: nil)
        write(key: "adiBlob" + suffix, data: nil)
    }

    private func read(key: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status != errSecSuccess && status != errSecItemNotFound {
            NSLog("[Amethyst] MemoryLimitBridge keychain read %@ failed OSStatus %d", key, status)
        }
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    private func write(key: String, data: Data?) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]
        SecItemDelete(query as CFDictionary)
        guard let data else { return }
        query[kSecAttrSynchronizable as String] = kCFBooleanTrue
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status != errSecSuccess {
            // Synchronizable items need iCloud Keychain entitlement, which a
            // guest app under LiveContainer may not have. Fall back to a
            // device-local item rather than silently losing the identity.
            NSLog("[Amethyst] MemoryLimitBridge keychain sync write %@ failed OSStatus %d, retrying device-local", key, status)
            attributes[kSecAttrSynchronizable as String] = kCFBooleanFalse
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        if status != errSecSuccess {
            NSLog("[Amethyst] MemoryLimitBridge keychain write %@ failed OSStatus %d", key, status)
        }
    }
}
