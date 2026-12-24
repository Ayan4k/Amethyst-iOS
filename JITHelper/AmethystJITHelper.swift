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
        // puts the Classic failure into the error message.
        let started = Date()
        var diagnostics: [String] = []
        var classicFailure: String?
        var currentTransport = "none"
        var lastStageName: String?
        func elapsed(since date: Date) -> String {
            String(format: "%.2fs", Date().timeIntervalSince(date))
        }
        let diagnosticsLock = NSLock()
        func note(_ message: String) {
            let line = "[+\(elapsed(since: started))] \(message)"
            diagnosticsLock.lock()
            if diagnostics.count < 200 { diagnostics.append(line) }
            diagnosticsLock.unlock()
            NSLog("[Connection] %@", line)
        }
        func response(_ success: Bool, _ message: String) -> [String: Any] {
            var result: [String: Any] = ["success": success, "message": message,
                                         "connectionLog": diagnostics]
            // Key name kept from the mapped-proxy era so the host's
            // existing logging keeps working; the value is now the
            // Classic no-VPN failure that preceded the VPN fallback.
            if let classicFailure { result["directFailure"] = classicFailure }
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
            // Two pairing records can arrive: pairingData is the
            // RemotePairing record the loopback-VPN path needs, and
            // classicPairingData is the Classic record the no-VPN path
            // needs. Either may be absent; the Classic record's
            // contents are never logged. The VPN fallback still
            // requires pairingData, so a Classic-only request that
            // fails before the script fails with that said plainly
            // instead of silently doing nothing.
            let pairing = request["pairingData"] as? Data
            let classicPairing = request["classicPairingData"] as? Data
            guard (pairing?.isEmpty == false) || (classicPairing?.isEmpty == false) else {
                throw failure("The pairing file is missing.")
            }
            var pairingURL: URL?
            defer {
                if let pairingURL { try? manager.removeItem(at: pairingURL) }
            }
            func ensurePairingURL() throws -> URL {
                if let pairingURL { return pairingURL }
                guard let pairing, !pairing.isEmpty else {
                    throw failure([classicFailure,
                        "The RemotePairing pairing file is missing, so the loopback VPN fallback cannot run. Import the pairing file in Setup, or fix the Classic pairing record."]
                        .compactMap { $0 }.joined(separator: "\n"))
                }
                let url = manager.temporaryDirectory.appendingPathComponent("amethyst-jit-pairing-\(UUID().uuidString).plist")
                try pairing.write(to: url, options: [.atomic, .completeFileProtection])
                pairingURL = url
                return url
            }
            // Transport: try Classic no-VPN first when a Classic
            // pairing record and a local interface address are
            // available — the LDProbe-proven lockdownd/CoreDeviceProxy
            // route over a mapped lo0 socket, no VPN involved. Wi-Fi
            // (en0) is preferred; when Wi-Fi is absent the Personal
            // Hotspot bridge (bridge100) is used instead, exactly as
            // LDProbe proved on device. The mapped-proxy
            // RemotePairing attempt that used to run here is gone: the
            // RSD service rejects a connection from the device to
            // itself in every socket shape tried (Test builds
            // 114-118). Any Classic failure before the JIT script
            // starts falls back to the loopback VPN at 10.7.0.1
            // (WireGuard or LocalDevVPN) exactly as before.
            let candidates = directCandidates()
            // Ordered for Classic: en0 first, then hotspot bridges.
            // If the first fails before the script starts, the next
            // candidate is tried before the VPN fallback.
            let classicCandidates = candidates.filter { $0.interface == "en0" }
                + candidates.filter { $0.interface != "en0" }
            let classicCandidate = classicCandidates.first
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
                     (classicCandidate.map { $0.address == appAddress ? " (matches helper)" : " (helper chose \($0.interface)=\($0.address))" }
                      ?? " (helper found no Wi-Fi/hotspot interface)"))
            } else {
                note("app reported no reachable direct candidate")
            }
            let classicAvailable = classicPairing?.isEmpty == false && classicCandidate != nil
            if classicPairing?.isEmpty == false && classicCandidate == nil {
                classicFailure = "Classic no-VPN unavailable: no Wi-Fi or Personal Hotspot interface"
                note("\(classicFailure!), falling back to loopback VPN")
            } else if classicPairing == nil || classicPairing?.isEmpty == true {
                note("no Classic pairing record in request; loopback VPN only")
            }
            // Bind the loopback responder synchronously before touching
            // 10.7.0.1.  The host stopped its own responder to free the
            // port; if another app still holds it, fail clearly instead
            // of timing out inside the tunnel. The Classic attempt does
            // not need the responder, so a conflict only blocks the
            // VPN fallback.
            let bindError = AmethystStartHelperLoopbackResponder()
            if bindError != 0 {
                note("loopback responder bind failed (\(bindError)); Classic attempt continues, VPN fallback unavailable")
            }
            if operation == "prepare" {
                if classicAvailable, let classicPairing {
                    currentTransport = "classic no-VPN"
                    for candidate in classicCandidates {
                        let classicStart = Date()
                        note("trying Classic no-VPN prepare via \(candidate.interface)=\(candidate.address), no VPN")
                        do {
                            try StikJIT.prepareClassicNoVPN(
                                classicPairingData: classicPairing,
                                interfaceAddress: candidate.address, log: note)
                            note("Classic no-VPN prepare succeeded via \(candidate.interface) in \(elapsed(since: classicStart))")
                            return response(true, "The device is ready.")
                        } catch {
                            // Prepare never starts the script, so
                            // trying the next interface, then falling
                            // back to the VPN (which also installs
                            // the DDI if Classic found it missing),
                            // is always safe.
                            let failureText = "Classic no-VPN prepare via \(candidate.interface)=\(candidate.address) "
                                + "failed after \(elapsed(since: classicStart)): "
                                + error.localizedDescription
                            classicFailure = [classicFailure, failureText]
                                .compactMap { $0 }.joined(separator: "\n")
                            note("\(failureText); trying next interface or loopback VPN")
                        }
                    }
                }
                if bindError != 0 {
                    throw failure([classicFailure,
                        "Another loopback app is using port 51820. Close SideStore, SideInstaller, or any other loopback app, then try again."]
                        .compactMap { $0 }.joined(separator: "\n"))
                }
                currentTransport = "loopback VPN"
                lastStageName = nil
                let vpnStart = Date()
                switch StikJIT.prepareDevice(pairingFile: try ensurePairingURL(), paths: paths, progress: report) {
                case .ready:
                    note("loopback VPN prepare succeeded in \(elapsed(since: vpnStart))")
                    return response(true, "The device is ready.")
                case .unreachable(let reason), .preparationFailed(let reason):
                    let vpnFailure = failureDetail(
                        transport: "Loopback VPN",
                        endpoint: "10.7.0.1:49152 configured, RSD auto-discovery on",
                        attemptStart: vpnStart, reason: reason)
                    note(vpnFailure)
                    // Both failures travel back, Classic first: the VPN
                    // reason alone used to hide why Classic was skipped.
                    return response(false, [classicFailure, vpnFailure]
                        .compactMap { $0 }.joined(separator: "\n"))
                }
            }
            guard let pid = request["targetPID"] as? Int32, pid > 0, pid != getpid(),
                  let script = request["scriptBase64"] as? String, !script.isEmpty else {
                throw failure("The target process or Universal JIT script is missing.")
            }
            // Enable: Classic first when available. Once the Classic
            // script has started there is no retry on the VPN — the
            // debugger may already be attached, and a second attach
            // is exactly what scriptStarted exists to prevent. A
            // Classic failure before the script falls back to the
            // loopback VPN enable below, unchanged.
            if classicAvailable, let classicPairing {
                currentTransport = "classic no-VPN"
                for candidate in classicCandidates {
                    let classicStart = Date()
                    note("trying Classic no-VPN enable via \(candidate.interface)=\(candidate.address), no VPN")
                    do {
                        try StikJIT.enableClassicNoVPN(
                            classicPairingData: classicPairing,
                            interfaceAddress: candidate.address,
                            targetPID: pid, scriptBase64: script, log: note)
                        note("Classic no-VPN JIT enable finished via \(candidate.interface) in \(elapsed(since: classicStart))")
                        // On TXM devices this returns only after the host's script detaches.
                        return response(true, "JIT session completed.")
                    } catch let error as AmethystClassicNoVPNError where error.scriptStarted {
                        // The script started on this interface: never
                        // retry on another interface or the VPN, the
                        // debugger may already be attached.
                        let failureText = "Classic no-VPN enable via \(candidate.interface)=\(candidate.address) "
                            + "failed after \(elapsed(since: classicStart)): "
                            + error.localizedDescription
                        classicFailure = [classicFailure, failureText]
                            .compactMap { $0 }.joined(separator: "\n")
                        note(classicFailure!)
                        throw failure(classicFailure!)
                    } catch {
                        let failureText = "Classic no-VPN enable via \(candidate.interface)=\(candidate.address) "
                            + "failed before the JIT script started, after "
                            + "\(elapsed(since: classicStart)): "
                            + error.localizedDescription
                        classicFailure = [classicFailure, failureText]
                            .compactMap { $0 }.joined(separator: "\n")
                        note("\(failureText); trying next interface or loopback VPN")
                    }
                }
            }
            if bindError != 0 {
                throw failure([classicFailure,
                    "Another loopback app is using port 51820. Close SideStore, SideInstaller, or any other loopback app, then try again."]
                    .compactMap { $0 }.joined(separator: "\n"))
            }
            currentTransport = "loopback VPN"
            lastStageName = nil
            let enableStart = Date()
            note("enabling JIT over \(currentTransport)")
            try StikJIT.enableJIT(targetPID: pid, pairingFile: try ensurePairingURL(), ddiPaths: paths,
                configuration: StikJIT.Configuration.default,
                script: .customBase64(script), forceScript: request["forceScript"] as? Bool ?? false,
                preparationProgress: report,
                progress: { note("enable: \($0)") })
            note("JIT enable finished over \(currentTransport) in \(elapsed(since: enableStart))")
            // On TXM devices this returns only after the host's script detaches.
            return response(true, "JIT session completed.")
        } catch {
            note("failed over \(currentTransport) after \(elapsed(since: started)): \(error.localizedDescription)")
            // A Classic failure followed by a VPN failure must report
            // both; the thrown error alone is only the last transport.
            // (When the Classic script had started, classicFailure and
            // the thrown message are the same line; do not print it
            // twice.)
            let thrown = error.localizedDescription
            let message = classicFailure == thrown
                ? thrown
                : [classicFailure, thrown].compactMap { $0 }.joined(separator: "\n")
            return response(false, message)
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "AmethystJITHelper", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // The device's own addresses on local interfaces the Classic
    // no-VPN transport can target: Wi-Fi (en0) and the Personal
    // Hotspot bridge (bridge100), both proven on device in LDProbe.
    // Cellular pdp_ip* is point-to-point and never loops back
    // locally, so it is not a candidate; that case stays on the
    // loopback VPN.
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
