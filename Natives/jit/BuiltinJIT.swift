//
//  BuiltinJIT.swift
//  Amethyst-iOS
//
//  Swift conversion of BuiltinJIT.m (main @ 83c3d0d).
//  Same behaviour, strings, Keychain keys, log lines and @objc names;
//  the Objective-C header BuiltinJIT.h is replaced by the generated
//  Swift header. Pairing file contents are never logged.
//
//  Bridging header must still expose utils.h (localize, isJITEnabled)
//  and LauncherPreferences.h (getPrefBool, getEntitlementValue), and
//  must no longer import jit/BuiltinJIT.h, jit/DirectConnection.h or
//  jit/LoopbackVPN.h (those classes now live in Swift).
//

import Darwin
import Foundation
import Security

let BuiltinJITStatusDidChangeNotification =
    Notification.Name("BuiltinJITStatusDidChange")

private let RequestKey = "amethyst-jit-request"
private let ResponseKey = "amethyst-jit-response"

// Every helper is kept for the life of the app, together with the
// callbacks set on it. A debugger session can stay attached long after
// an operation reports success, and releasing the helper (or letting a
// late callback fire into freed state) crashed the app after an
// otherwise successful run. The generation guard still decides which
// callbacks may act, so retained stale helpers stay inert.
private var retainedHelpers: [AnyObject] = []

// NSExtension is SPI. The helper uses a classic extension point so sideloaders
// can rewrite its bundle identifier together with the containing application.
@objc protocol AmethystJITExtensionClass {
    @objc(extensionWithIdentifier:error:)
    static func extensionWithIdentifier(_ identifier: String?) throws -> NSObject?
}

@objc protocol AmethystJITExtension {
    @objc(setRequestCompletionBlock:)
    func setRequestCompletionBlock(_ block: @escaping (UUID, [Any]) -> Void)
    @objc(setRequestCancellationBlock:)
    func setRequestCancellationBlock(_ block: @escaping (UUID, Error?) -> Void)
    @objc(setRequestInterruptionBlock:)
    func setRequestInterruptionBlock(_ block: @escaping (UUID) -> Void)
    @objc(beginExtensionRequestWithInputItems:completion:)
    func beginExtensionRequest(withInputItems items: [Any],
                               completion: @escaping (UUID?) -> Void)
    @objc(cancelExtensionRequestWithIdentifier:)
    func cancelExtensionRequest(withIdentifier identifier: UUID)
}

// Loaded only by supported iOS device builds. The host does not link this
// framework, so other targets and older iOS versions keep their current setup.
// (Same @objc protocol as JITPairing/AmethystPairing.swift, which lives in
// the separate AmethystPairing framework binary.)
@objc(AmethystPairingSession)
protocol AmethystPairingSession {
    @objc(startWithProgress:completion:)
    func start(withProgress progress: @escaping (String, String) -> Void,
               completion: @escaping (Data?, Error?) -> Void)
    @objc(cancel)
    func cancel()
}

// utils.h declares DeviceHasJITFlags(JITFlags); the plain C enum does not
// import into Swift with usable bitwise-or, so call the same symbol with
// the raw flag bits (JIT_FLAG_FORCE_MIRRORED = 1<<1, JIT_FLAG_HAS_TXM = 1<<2).
@_silgen_name("DeviceHasJITFlags")
private func deviceHasJITFlags(_ flags: Int32) -> Bool

@objc(BuiltinJIT)
final class BuiltinJIT: NSObject {
    @objc static let shared = BuiltinJIT()

    @objc private(set) var busy = false
    @objc private(set) var pairing = false
    private var enabling = false
    private var deliveredReady = false
    private var loopbackKeepAliveHeld = false
    private var pairingSession: AmethystPairingSession?
    private var statusText: String?
    private var operation: String?
    @objc private(set) var txmPresent: NSNumber?
    private var helper: AnyObject?
    private var requestIdentifier: UUID?
    private var generation: UUID?
    private var readinessTimer: DispatchSourceTimer?
    private var completion: ((Error?) -> Void)?

    private static var helperURL: URL? {
        Bundle.main.builtInPlugInsURL?
            .appendingPathComponent("AmethystJITHelper.appex")
    }

    // True when the app is running as a guest inside LiveContainer.
    @objc class func isRunningInLiveContainer() -> Bool {
        // LiveContainer points the guest's HOME at its own container.
        getenv("LC_HOME_PATH") != nil
    }

    @objc class func unavailableReason() -> String? {
        #if targetEnvironment(simulator) || targetEnvironment(macCatalyst) || os(tvOS)
        return localize("jit.error.device", nil)
        #else
        if #available(iOS 17.4, *) {
            if helperURL.flatMap({ Bundle(url: $0) })?.bundleIdentifier?.isEmpty != false {
                return localize("jit.error.helper", nil)
            }
            return nil
        }
        return localize("jit.error.os", nil)
        #endif
    }

    @objc var status: String {
        statusText ?? localize("jit.status.idle", nil)
    }

    private func publishStatus(_ status: String) {
        statusText = status
        NotificationCenter.default.post(
            name: BuiltinJITStatusDidChangeNotification, object: self)
    }

    private var pairingQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "") + ".StikJIT",
         kSecAttrAccount as String: "pairingFile"]
    }

    private var pairingData: Data? {
        var query = pairingQuery
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return status == errSecSuccess ? result as? Data : nil
    }

    @objc var pairingFileName: String? {
        var query = pairingQuery
        query[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) != errSecSuccess {
            return nil
        }
        let attributes = result as? [String: Any]
        return attributes?[kSecAttrLabel as String] as? String ?? "pairingFile.plist"
    }

    @objc var hasPairingFile: Bool { pairingFileName != nil }

    // The Classic pairing file is a full trust credential, so it lives in
    // its own Keychain item, completely separate from the RemotePairing
    // file. Its contents are never logged.
    private var classicPairingQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "") + ".StikJIT",
         kSecAttrAccount as String: "classicPairingFile"]
    }

    private var classicPairingData: Data? {
        var query = classicPairingQuery
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return status == errSecSuccess ? result as? Data : nil
    }

    @objc var classicPairingFileName: String? {
        var query = classicPairingQuery
        query[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) != errSecSuccess {
            return nil
        }
        let attributes = result as? [String: Any]
        return attributes?[kSecAttrLabel as String] as? String
            ?? "classicPairingFile.plist"
    }

    @objc var hasClassicPairingFile: Bool { classicPairingFileName != nil }

    private static func jitError(_ message: String) -> NSError {
        NSError(domain: "AmethystStikJIT", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    // Inside LiveContainer the two failure modes have different fixes, so name them.
    // The helper could not start. LiveContainer owns the reason, so do not claim one.
    private static func jitHelperStartError() -> NSError {
        jitError(localize(isRunningInLiveContainer()
            ? "jit.error.lc.helper_failed" : "jit.error.helper", nil))
    }

    // The helper ran but the process still has no JIT: LiveContainer itself was not
    // launched with JIT, so the attach did not take.
    private static func jitNotReadyError() -> NSError {
        jitError(localize(isRunningInLiveContainer()
            ? "jit.error.lc.no_jit" : "jit.error.not_ready", nil))
    }

    // The helper/framework reports connection failures in protocol terms,
    // e.g. "The device is not ready for JIT: Timed out connecting to
    // 10.7.0.1:49152". The user cannot act on an address and port, so the
    // alert says plainly what to do instead — including that Wi-Fi or
    // Personal Hotspot alone is not enough without the classic pairing
    // file. The technical detail stays in the log only.
    private static func jitUserFacingError(_ message: String) -> NSError {
        let lower = message.lowercased()
        let connectionFailure = lower.contains("10.7.0.1") ||
            lower.contains("timed out connecting") ||
            lower.contains("not ready for jit") ||
            lower.contains("unreachable") ||
            lower.contains("connection refused") ||
            lower.contains("could not connect") ||
            lower.contains("failed to connect") ||
            lower.contains("classic no-vpn unavailable")
        if connectionFailure {
            NSLog("[Connection] device connection failed: %@", message)
            return jitError(localize("JIT is not ready\n\nAmethyst could not connect to this device.\n\nChoose one way to connect:\n• No VPN: Connect to Wi-Fi or turn on Personal Hotspot, and import a classic pairing file in JIT setup.\n• With VPN: Turn on WireGuard Loopback or LocalDevVPN.\n\nWi-Fi or Personal Hotspot alone will not work without the classic pairing file.\n\nThen tap Play again.", nil))
        }
        return jitError(message)
    }

    @objc(importPairingFile:error:)
    func importPairingFile(_ url: URL) throws {
        if busy { throw Self.jitError(localize("jit.error.busy", nil)) }
        let scoped = url.startAccessingSecurityScopedResource()
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw error
        }
        if scoped { url.stopAccessingSecurityScopedResource() }
        try storePairingData(data, name: url.lastPathComponent)
    }

    private func storePairingData(_ data: Data, name: String) throws {
        let plist: Any? = data.count <= 2 * 1024 * 1024
            ? try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            : nil
        let record = plist as? [String: Any]
        guard let publicKey = record?["public_key"] as? Data, publicKey.count == 32,
              let privateKey = record?["private_key"] as? Data, privateKey.count == 32,
              let identifier = record?["identifier"] as? String, !identifier.isEmpty else {
            throw Self.jitError(localize("jit.error.pairing_format", nil))
        }
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: name,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var query = pairingQuery
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            for (key, value) in values { query[key] = value }
            status = SecItemAdd(query as CFDictionary, nil)
        }
        if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: nil)
        }
        txmPresent = nil
        publishStatus(localize("jit.status.imported", nil))
    }

    @objc(importClassicPairingFile:error:)
    func importClassicPairingFile(_ url: URL) throws {
        if busy { throw Self.jitError(localize("jit.error.busy", nil)) }
        let scoped = url.startAccessingSecurityScopedResource()
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw error
        }
        if scoped { url.stopAccessingSecurityScopedResource() }
        let plist: Any? = data.count <= 2 * 1024 * 1024
            ? try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            : nil
        let record = plist as? [String: Any]
        // A Classic record is identified by its host identity and
        // certificates. Check key names and types only; never log values.
        guard let hostID = record?["HostID"] as? String, !hostID.isEmpty,
              let hostCertificate = record?["HostCertificate"] as? Data,
              !hostCertificate.isEmpty,
              let hostPrivateKey = record?["HostPrivateKey"] as? Data,
              !hostPrivateKey.isEmpty,
              let rootCertificate = record?["RootCertificate"] as? Data,
              !rootCertificate.isEmpty else {
            throw Self.jitError(localize("This is not a Classic pairing file. Pick the Classic pairing file created on a computer.", nil))
        }
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: url.lastPathComponent,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var query = classicPairingQuery
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            for (key, value) in values { query[key] = value }
            status = SecItemAdd(query as CFDictionary, nil)
        }
        if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: nil)
        }
        publishStatus(localize("Classic pairing file imported.", nil))
    }

    @objc class func onDevicePairingUnavailableReason() -> String? {
        if let reason = unavailableReason() { return reason }
        if #available(iOS 27.0, *) {
            if let frameworksPath = Bundle.main.privateFrameworksPath {
                let path = (frameworksPath as NSString).appendingPathComponent(
                    "AmethystPairing.framework/AmethystPairing")
                if FileManager.default.fileExists(atPath: path) { return nil }
            }
            return localize("jit.pairing.error.framework", nil)
        }
        return localize("jit.pairing.error.os", nil)
    }

    @objc(startOnDevicePairingWithCompletion:)
    func startOnDevicePairing(completion: @escaping (Error?) -> Void) {
        assert(Thread.isMainThread, "Pairing starts on the main thread")
        var reason = Self.onDevicePairingUnavailableReason()
        if reason == nil && busy { reason = localize("jit.error.busy", nil) }
        if let reason {
            completion(Self.jitError(reason))
            return
        }
        guard let frameworksPath = Bundle.main.privateFrameworksPath else {
            completion(Self.jitError(localize("jit.pairing.error.framework", nil)))
            return
        }
        let path = (frameworksPath as NSString).appendingPathComponent(
            "AmethystPairing.framework/AmethystPairing")
        if dlopen(path, RTLD_NOW | RTLD_LOCAL) == nil {
            completion(Self.jitError(localize("jit.pairing.error.framework", nil)))
            return
        }
        guard let serviceClass = NSClassFromString("AmethystPairingService")
                as? NSObject.Type else {
            completion(Self.jitError(localize("jit.pairing.error.framework", nil)))
            return
        }
        let sessionObject = serviceClass.init()
        // The class comes from the dlopened framework and does not declare
        // conformance to this binary's copy of the protocol, so check the
        // selectors and cast without a conformance test, like the original.
        if !sessionObject.responds(to: NSSelectorFromString("startWithProgress:completion:")) ||
            !sessionObject.responds(to: NSSelectorFromString("cancel")) {
            completion(Self.jitError(localize("jit.pairing.error.framework", nil)))
            return
        }
        let session = unsafeBitCast(sessionObject, to: AmethystPairingSession.self)
        busy = true
        pairing = true
        pairingSession = session
        publishStatus(localize("jit.pairing.starting", nil))
        session.start(withProgress: { [weak self] stage, value in
            let key = stage == "pin" ? "jit.pairing.pin.status" : "jit.pairing.waiting"
            self?.publishStatus(String(format: localize(key, nil), value))
        }, completion: { [weak self] record, error in
            guard let manager = self else { return }
            manager.pairingSession = nil
            manager.busy = false
            manager.pairing = false
            var error = error
            if record == nil && error == nil {
                error = Self.jitError(localize("jit.pairing.error.handshake", nil))
            }
            if error == nil, let record {
                do {
                    try manager.storePairingData(record, name: "OnDevicePairing.plist")
                } catch let storeError {
                    error = storeError
                }
            }
            if let nsError = error as NSError?,
               nsError.domain == NSCocoaErrorDomain,
               nsError.code == NSUserCancelledError {
                manager.publishStatus(localize("jit.pairing.cancelled", nil))
            } else {
                manager.publishStatus(error?.localizedDescription
                    ?? localize("jit.pairing.complete", nil))
            }
            completion(error)
        })
    }

    @objc func cancelOnDevicePairing() {
        pairingSession?.cancel()
    }

    @objc(removePairingFile:)
    func removePairingFile() throws {
        if busy { throw Self.jitError(localize("jit.error.busy", nil)) }
        let status = SecItemDelete(pairingQuery as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: nil)
        }
        txmPresent = nil
        publishStatus(localize("jit.status.idle", nil))
    }

    @objc(removeClassicPairingFile:)
    func removeClassicPairingFile() throws {
        if busy { throw Self.jitError(localize("jit.error.busy", nil)) }
        let status = SecItemDelete(classicPairingQuery as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: nil)
        }
        publishStatus(localize("Classic pairing file removed.", nil))
    }

    @objc(prepareWithCompletion:)
    func prepare(completion: @escaping (Error?) -> Void) {
        runOperation("prepare", completion: completion)
    }

    @objc(resetDDIWithCompletion:)
    func resetDDI(completion: @escaping (Error?) -> Void) {
        runOperation("resetDDI", completion: completion)
    }

    // The ready callback runs when the host can start its existing JIT protocol.
    // Keep the extension request alive until that protocol's script detaches.
    @objc(enableWithReadyHandler:)
    func enable(withReadyHandler handler: @escaping (Error?) -> Void) {
        runOperation("enable", completion: handler)
    }

    private func runOperation(_ operation: String,
                              completion: @escaping (Error?) -> Void) {
        assert(Thread.isMainThread, "JIT requests must start on the main thread")
        var reason = Self.unavailableReason()
        if reason == nil && busy { reason = localize("jit.error.busy", nil) }
        if reason == nil && !getEntitlementValue("get-task-allow") {
            reason = localize("jit.error.signing", nil)
        }
        var pairing: Data?
        var classicPairing: Data?
        if reason == nil && operation != "resetDDI" {
            pairing = pairingData
            classicPairing = classicPairingData
            // Either file is enough: the helper tries the no-VPN Classic
            // path first when it has one and falls back to the VPN path.
            if (pairing?.isEmpty != false) && (classicPairing?.isEmpty != false) {
                reason = localize("jit.error.pairing_missing", nil)
            }
        }
        if let reason {
            completion(Self.jitError(reason))
            return
        }

        var request: [String: Any] = [
            "operation": operation,
            "targetPID": getpid(),
            "forceScript": getPrefBool("jit.force_script")
        ]
        if let pairing { request["pairingData"] = pairing }
        if let classicPairing { request["classicPairingData"] = classicPairing }
        if operation != "resetDDI" {
            NSLog("[Connection] classic pairing file %@",
                  (classicPairing?.isEmpty == false) ? "present" : "missing")
        }
        // Tell the helper what the app's own lockdownd probe found. The
        // helper still discovers and targets its own candidate; this is
        // only so a helper that sees a different address (or none) than
        // the app shows up in the log instead of failing silently.
        let direct = DirectConnection.shared
        if direct.status == .reachable,
           let interfaceName = direct.interfaceName,
           let address = direct.address {
            request["directInterface"] = interfaceName
            request["directAddress"] = address
            NSLog("[Connection] app direct candidate %@ (%@), asking helper to try direct first",
                  interfaceName, address)
        } else {
            NSLog("[Connection] app direct status %ld%@",
                  direct.status.rawValue,
                  direct.lastErrorDescription.map {
                      String(format: ": %@", $0)
                  } ?? "")
        }
        let enabling = operation == "enable"
        if enabling {
            let script = Bundle.main.url(forResource: "UniversalJIT26",
                                         withExtension: "js")
                .flatMap { try? Data(contentsOf: $0) }
            guard let script, !script.isEmpty else {
                completion(Self.jitError(localize("jit.error.script", nil)))
                return
            }
            request["scriptBase64"] = script.base64EncodedString(options: [])
            // Respect the same JIT_FLAGS overrides as the existing Java launcher.
            request["forceScript"] = getPrefBool("jit.force_script") ||
                deviceHasJITFlags((1 << 1) | (1 << 2))
        }

        var extensionClass = NSClassFromString("NSExtension")
        if extensionClass == nil {
            _ = dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation",
                       RTLD_NOW)
            extensionClass = NSClassFromString("NSExtension")
        }
        guard let extensionClass else {
            completion(Self.jitHelperStartError())
            return
        }
        let identifier = Self.helperURL.flatMap { Bundle(url: $0) }?.bundleIdentifier
        let helperObject: NSObject?
        do {
            helperObject = try unsafeBitCast(extensionClass,
                                             to: AmethystJITExtensionClass.Type.self)
                .extensionWithIdentifier(identifier)
        } catch {
            completion(error)
            return
        }
        guard let helperObject else {
            completion(Self.jitHelperStartError())
            return
        }
        retainedHelpers.append(helperObject)
        let helper = unsafeBitCast(helperObject, to: AmethystJITExtension.self)

        // Hand the WireGuard responder to the helper process.  Attaching the
        // debugger suspends every thread in this process, so a responder
        // living here dies mid-Prepare/Enable and the helper's connection to
        // 10.7.0.1 resets (the tunnel itself is fine; reflect logs prove it).
        // The helper binds its own responder on the freed port and is not
        // suspended when it attaches to us.  LocalDevVPN needs no responder;
        // the helper binding one anyway is harmless there.
        if operation != "resetDDI" {
            LoopbackVPN.shared.stopForHelperHandoff()
            loopbackKeepAliveHeld = true
        }
        self.helper = helperObject
        busy = true
        self.enabling = enabling
        self.operation = operation
        deliveredReady = false
        self.completion = completion
        let generation = UUID()
        self.generation = generation
        helper.setRequestCompletionBlock { [weak self] _, items in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                let response = (items.first as? NSExtensionItem)?
                    .userInfo?[ResponseKey] as? [String: Any]
                guard let response else {
                    self.finish(Self.jitError(localize("jit.error.response", nil)))
                    return
                }
                self.txmPresent = response["txmPresent"] as? NSNumber
                // The helper's NSLog lives in its own process and never
                // reaches this log; it returns its connection steps in
                // the response so the direct attempt is visible here.
                if let connectionLog = response["connectionLog"] as? [Any] {
                    for line in connectionLog {
                        if let line = line as? String {
                            NSLog("[Connection] helper %@", line)
                        }
                    }
                }
                if let directFailure = response["directFailure"] as? String {
                    NSLog("[Connection] direct attempt failed: %@", directFailure)
                }
                var result: NSError? =
                    (response["success"] as? NSNumber)?.boolValue == true
                    ? nil
                    : Self.jitUserFacingError(response["message"] as? String
                        ?? localize("jit.error.response", nil))
                if result == nil && self.enabling && !self.deliveredReady &&
                    !isJITEnabled(false) {
                    result = Self.jitNotReadyError()
                }
                self.finish(result)
            }
        }
        helper.setRequestCancellationBlock { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                self.finish(error as NSError?
                    ?? Self.jitError(localize("jit.error.interrupted", nil)))
            }
        }
        helper.setRequestInterruptionBlock { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                self.finish(Self.jitError(localize("jit.error.interrupted", nil)))
            }
        }
        publishStatus(localize("jit.status.working", nil))
        let item = NSExtensionItem()
        item.userInfo = [RequestKey: request]
        helper.beginExtensionRequest(withInputItems: [item]) { [weak self] uuid in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else {
                    if let uuid {
                        helper.cancelExtensionRequest(withIdentifier: uuid)
                    }
                    return
                }
                self.requestIdentifier = uuid
                if uuid == nil { self.finish(Self.jitHelperStartError()) }
            }
        }
        if enabling {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now(), repeating: .milliseconds(200),
                           leeway: .milliseconds(20))
            timer.setEventHandler { [weak self] in
                if isJITEnabled(false) { self?.deliverReady() }
            }
            readinessTimer = timer
            timer.resume()
        }
        // A script can legitimately remain attached for the entire game. The startup
        // deadline applies only until readiness, never to an active debugger session.
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self] in
            guard let self, self.generation == generation,
                  !self.deliveredReady else { return }
            self.abort(Self.jitError(localize("jit.error.timeout", nil)))
        }
    }

    private func stopReadinessTimer() {
        readinessTimer?.cancel()
        readinessTimer = nil
    }

    private func endLoopbackKeepAlive() {
        if !loopbackKeepAliveHeld { return }
        loopbackKeepAliveHeld = false
        // The helper operation is over, so take the responder back for status
        // detection.  The helper stops its responder as its request
        // completes; resume retries briefly while it releases the port and
        // does not report our own handoff as a port conflict.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            LoopbackVPN.shared.resumeAfterHelperHandoff()
        }
    }

    private func deliverReady() {
        if deliveredReady { return }
        deliveredReady = true
        stopReadinessTimer()
        // Do not take the responder back yet: the helper's debugger session
        // can stay attached for the whole game, and its responder owns the
        // port until finish:.
        publishStatus(localize("jit.status.attached", nil))
        let completion = self.completion
        self.completion = nil
        completion?(nil)
    }

    private func finish(_ error: NSError?) {
        stopReadinessTimer()
        endLoopbackKeepAlive()
        let completion = self.completion
        self.completion = nil
        generation = nil
        requestIdentifier = nil
        // Deliberately keep self.helper (and the static retained copy):
        // the helper and its callbacks live for the whole app lifetime.
        busy = false
        let successKey = enabling ? "jit.status.enabled"
            : (operation == "resetDDI" ? "jit.status.reset" : "jit.status.prepared")
        publishStatus(error?.localizedDescription ?? localize(successKey, nil))
        NSLog("[StikJIT] %@", status)
        completion?(error)
    }

    private func abort(_ error: NSError) {
        let helperObject = helper
        let identifier = requestIdentifier
        finish(error)
        if let identifier, let helperObject {
            unsafeBitCast(helperObject, to: AmethystJITExtension.self)
                .cancelExtensionRequest(withIdentifier: identifier)
        }
    }

    @objc func cancelPendingEnable() {
        if busy && enabling && !deliveredReady {
            abort(NSError(domain: NSCocoaErrorDomain,
                          code: NSUserCancelledError, userInfo: nil))
        }
    }
}
