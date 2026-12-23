import Darwin
import Foundation
import StikJIT

// The WireGuard loopback responder runs in this helper process, not in
// the host app: attaching the debugger suspends every host thread, so a
// host-side responder dies mid-Prepare/Enable and the connection to
// 10.7.0.1 resets.  This process is not suspended when it attaches.
@_silgen_name("AmethystStartHelperLoopbackResponder")
func AmethystStartHelperLoopbackResponder() -> Int32

@_silgen_name("AmethystStopHelperLoopbackResponder")
func AmethystStopHelperLoopbackResponder()

// Blocking StikJIT calls must remain ordered on a dedicated queue, separate
// from the host process that participates in the Universal JIT protocol.
@objc(AmethystJITHelperHandler)
final class AmethystJITHelperHandler: NSObject, NSExtensionRequestHandling {
    private static let queue = DispatchQueue(label: "org.angelauramc.amethyst.jit-helper")

    func beginRequest(with context: NSExtensionContext) {
        let request = (context.inputItems.first as? NSExtensionItem)?.userInfo?["amethyst-jit-request"] as? [String: Any]
        Self.queue.async {
            let response = Self.handle(request)
            // The request is over (for enable, the JIT session has
            // ended), so release UDP 51820.  This process stays warm
            // after completing, and a responder left running here makes
            // the host report its own helper as a port conflict.
            AmethystStopHelperLoopbackResponder()
            let item = NSExtensionItem()
            item.userInfo = ["amethyst-jit-response": response]
            context.completeRequest(returningItems: [item], completionHandler: nil)
        }
    }

    private static func handle(_ request: [String: Any]?) -> [String: Any] {
        let manager = FileManager.default
        let root = manager.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StikJIT", isDirectory: true)
        let paths = DDIPaths.default(in: root)
        // The helper runs in its own process: its NSLog never reaches
        // the host's latestlog, which is how a failed direct attempt
        // used to vanish and only the VPN fallback error survived.
        // Every connection step is therefore also collected here and
        // returned to the host in the response, which logs it and
        // puts the direct failure into the error message.
        let started = Date()
        var diagnostics: [String] = []
        var directFailure: String?
        var currentTransport = "none"
        var lastStageName: String?
        func elapsed(since date: Date) -> String {
            String(format: "%.2fs", Date().timeIntervalSince(date))
        }
        func note(_ message: String) {
            let line = "[+\(elapsed(since: started))] \(message)"
            if diagnostics.count < 100 { diagnostics.append(line) }
            NSLog("[Connection] %@", line)
        }
        func response(_ success: Bool, _ message: String) -> [String: Any] {
            var result: [String: Any] = ["success": success, "message": message,
                                         "connectionLog": diagnostics]
            if let directFailure { result["directFailure"] = directFailure }
            if let present = StikJIT.isTXMPresent { result["txmPresent"] = present }
            return result
        }
        func report(_ stage: StikJIT.PreparationStage) {
            let name: String
            switch stage {
            case .checkingReachability: name = "checkingReachability"
            case .checkingDDI: name = "checkingDDI"
            case .downloadingDDI: name = "downloadingDDI"
            case .mountingDDI: name = "mountingDDI"
            case .verifyingDDI: name = "verifyingDDI"
            case .ready: name = "ready"
            }
            // Download/mount stages report fractions repeatedly; log
            // each stage once per attempt. The last stage before a
            // failure says where it died: checkingReachability means
            // the RSD port discovery or the endpoint probe, anything
            // later means the tunnel/DDI work after connecting.
            guard name != lastStageName else { return }
            lastStageName = name
            note("\(currentTransport) prepare stage: \(name)")
        }
        // One line that carries everything needed to judge an attempt:
        // transport, interface, configured endpoint, how long it took,
        // the stage it reached, and StikJIT's own reason (for a probe
        // timeout the reason itself names the resolved address:port).
        func failureDetail(transport: String, endpoint: String,
                           attemptStart: Date, reason: String) -> String {
            "\(transport) to \(endpoint) failed after \(elapsed(since: attemptStart)) " +
            "at stage \(lastStageName ?? "none"): \(reason)"
        }
        do {
            guard let request, let operation = request["operation"] as? String,
                  ["prepare", "enable", "resetDDI"].contains(operation) else {
                throw failure("Invalid JIT helper request.")
            }
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            // A cancelled/crashed extension cannot execute defer. Remove only
            // our own protected temporary records on the next serial request.
            let leftovers = (try? manager.contentsOfDirectory(at: manager.temporaryDirectory,
                includingPropertiesForKeys: nil)) ?? []
            for file in leftovers where file.lastPathComponent.hasPrefix("amethyst-jit-pairing-") && file.pathExtension == "plist" {
                try? manager.removeItem(at: file)
            }
            if operation == "resetDDI" {
                try StikJIT.resetCachedDDI(at: paths)
                return response(true, "Developer Disk Image cache reset.")
            }
            guard let pairing = request["pairingData"] as? Data, !pairing.isEmpty else {
                throw failure("The pairing file is missing.")
            }
            let pairingURL = manager.temporaryDirectory.appendingPathComponent("amethyst-jit-pairing-\(UUID().uuidString).plist")
            defer { try? manager.removeItem(at: pairingURL) }
            try pairing.write(to: pairingURL, options: [.atomic, .completeFileProtection])
            // Transport: try the direct connection first (Wi-Fi en0 or
            // Personal Hotspot bridge address, no VPN — the ldprobe
            // route, zhosix/ldprobe AGPL-3.0), and fall back to the
            // loopback VPN at 10.7.0.1 when direct does not answer.
            // Pairing and JIT enablement themselves are unchanged.
            let candidates = directCandidates()
            let direct = candidates.last(where: { $0.interface == "en0" })
                ?? candidates.first(where: { $0.interface.hasPrefix("bridge") })
            note("helper interfaces: " + (candidates.isEmpty
                ? "no Wi-Fi/hotspot candidate"
                : candidates.map { "\($0.interface)=\($0.address)" }.joined(separator: ", ")))
            // The host reports what its own lockdownd probe saw, so a
            // helper that discovers a different address (or none) than
            // the app is visible instead of silent. Selection is
            // unchanged: the helper still targets its own candidate.
            if let appInterface = request["directInterface"] as? String,
               let appAddress = request["directAddress"] as? String {
                note("app direct candidate: \(appInterface)=\(appAddress)" +
                     (direct.map { $0.address == appAddress ? " (matches helper)" : " (helper chose \($0.interface)=\($0.address))" }
                      ?? " (helper found none)"))
            } else {
                note("app reported no reachable direct candidate")
            }
            if let direct {
                // Port 49152 is the configured RSD port; StikJIT's
                // auto-discovery may resolve a different one, and its
                // timeout reason names the resolved endpoint.
                note("trying direct via \(direct.interface) (\(direct.address):49152 configured, RSD auto-discovery on), no VPN")
            } else {
                note("no Wi-Fi/hotspot interface, using loopback VPN")
            }
            // Bind the loopback responder synchronously before touching
            // 10.7.0.1.  The host stopped its own responder to free the
            // port; if another app still holds it, fail clearly instead
            // of timing out inside the tunnel. A direct attempt does
            // not need the responder, so a conflict only blocks the
            // VPN fallback.
            let bindError = AmethystStartHelperLoopbackResponder()
            if bindError != 0 {
                note("loopback responder bind failed (\(bindError))" +
                     (direct == nil ? "" : "; direct attempt continues, VPN fallback unavailable"))
            }
            if bindError != 0 && direct == nil {
                throw failure("Another loopback app is using port 51820. Close SideStore, SideInstaller, or any other loopback app, then try again.")
            }
            if operation == "prepare" {
                if let direct {
                    currentTransport = "direct"
                    lastStageName = nil
                    let attemptStart = Date()
                    switch StikJIT.prepareDevice(pairingFile: pairingURL, paths: paths,
                        configuration: .init(deviceAddress: direct.address), progress: report) {
                    case .ready:
                        note("direct prepare succeeded via \(direct.interface) in \(elapsed(since: attemptStart))")
                        return response(true, "The device is ready.")
                    case .unreachable(let reason), .preparationFailed(let reason):
                        directFailure = failureDetail(
                            transport: "Direct via \(direct.interface)",
                            endpoint: "\(direct.address):49152 configured, RSD auto-discovery on",
                            attemptStart: attemptStart, reason: reason)
                        note("\(directFailure!), falling back to loopback VPN")
                    }
                }
                if bindError != 0 {
                    throw failure([directFailure,
                        "Another loopback app is using port 51820. Close SideStore, SideInstaller, or any other loopback app, then try again."]
                        .compactMap { $0 }.joined(separator: "\n"))
                }
                currentTransport = "loopback VPN"
                lastStageName = nil
                let vpnStart = Date()
                switch StikJIT.prepareDevice(pairingFile: pairingURL, paths: paths, progress: report) {
                case .ready:
                    note("loopback VPN prepare succeeded in \(elapsed(since: vpnStart))")
                    return response(true, "The device is ready.")
                case .unreachable(let reason), .preparationFailed(let reason):
                    let vpnFailure = failureDetail(
                        transport: "Loopback VPN",
                        endpoint: "10.7.0.1:49152 configured, RSD auto-discovery on",
                        attemptStart: vpnStart, reason: reason)
                    note(vpnFailure)
                    // Both failures travel back, direct first: the VPN
                    // reason alone used to hide why direct was skipped.
                    return response(false, [directFailure, vpnFailure]
                        .compactMap { $0 }.joined(separator: "\n"))
                }
            }
            guard let pid = request["targetPID"] as? Int32, pid > 0, pid != getpid(),
                  let script = request["scriptBase64"] as? String, !script.isEmpty else {
                throw failure("The target process or Universal JIT script is missing.")
            }
            // Enable: pick the transport by preparing first. Direct
            // ready means enable over direct; anything else falls back
            // to the loopback VPN. Once enable starts on a transport
            // there is no retry on the other — the debugger may
            // already be attached.
            var configuration = StikJIT.Configuration.default
            var directReady = false
            if let direct {
                currentTransport = "direct"
                lastStageName = nil
                let attemptStart = Date()
                switch StikJIT.prepareDevice(pairingFile: pairingURL, paths: paths,
                    configuration: .init(deviceAddress: direct.address), progress: report) {
                case .ready:
                    directReady = true
                    configuration = .init(deviceAddress: direct.address)
                    note("direct ready via \(direct.interface) in \(elapsed(since: attemptStart)), enabling JIT directly")
                case .unreachable(let reason), .preparationFailed(let reason):
                    directFailure = failureDetail(
                        transport: "Direct via \(direct.interface)",
                        endpoint: "\(direct.address):49152 configured, RSD auto-discovery on",
                        attemptStart: attemptStart, reason: reason)
                    note("\(directFailure!), falling back to loopback VPN")
                }
            }
            if !directReady && bindError != 0 {
                throw failure([directFailure,
                    "Another loopback app is using port 51820. Close SideStore, SideInstaller, or any other loopback app, then try again."]
                    .compactMap { $0 }.joined(separator: "\n"))
            }
            currentTransport = directReady ? "direct" : "loopback VPN"
            lastStageName = nil
            let enableStart = Date()
            note("enabling JIT over \(currentTransport)")
            try StikJIT.enableJIT(targetPID: pid, pairingFile: pairingURL, ddiPaths: paths,
                configuration: configuration,
                script: .customBase64(script), forceScript: request["forceScript"] as? Bool ?? false,
                preparationProgress: report,
                progress: { note("enable: \($0)") })
            note("JIT enable finished over \(currentTransport) in \(elapsed(since: enableStart))")
            // On TXM devices this returns only after the host's script detaches.
            return response(true, "JIT session completed.")
        } catch {
            note("failed over \(currentTransport) after \(elapsed(since: started)): \(error.localizedDescription)")
            // A direct failure followed by a VPN failure must report
            // both; the thrown error alone is only the last transport.
            let message = [directFailure, error.localizedDescription]
                .compactMap { $0 }.joined(separator: "\n")
            return response(false, message)
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "AmethystJITHelper", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // The device's own address on a local interface StikJIT can target
    // directly instead of the tunnel's 10.7.0.1: Wi-Fi (en0) first,
    // then the Personal Hotspot bridge (bridge100). Cellular pdp_ip*
    // is point-to-point and never loops back locally, so it is not a
    // candidate; that case stays on the loopback VPN.
    private static func directCandidates() -> [(interface: String, address: String)] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(interfaces) }
        var candidates: [(interface: String, address: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let flags = entry.pointee.ifa_flags
            guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_RUNNING) != 0,
                  flags & UInt32(IFF_LOOPBACK) == 0, flags & UInt32(IFF_POINTOPOINT) == 0 else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard name == "en0" || name.hasPrefix("bridge") else { continue }
            var sin = sockaddr_in()
            memcpy(&sin, addr, min(Int(addr.pointee.sa_len), MemoryLayout<sockaddr_in>.size))
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin.sin_addr, &text, socklen_t(text.count)) != nil else { continue }
            candidates.append((interface: name, address: String(cString: text)))
        }
        return candidates
    }
}
