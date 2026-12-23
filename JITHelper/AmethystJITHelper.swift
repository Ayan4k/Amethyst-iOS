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
        func response(_ success: Bool, _ message: String) -> [String: Any] {
            var result: [String: Any] = ["success": success, "message": message]
            if let present = StikJIT.isTXMPresent { result["txmPresent"] = present }
            return result
        }
        func report(_ stage: StikJIT.PreparationStage) {
            NSLog("[AmethystStikJIT] prepare: %@", String(describing: stage))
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
            let direct = directCandidate()
            if let direct {
                NSLog("[Connection] trying direct via %@ (%@), no VPN", direct.interface, direct.address)
            } else {
                NSLog("[Connection] no Wi-Fi/hotspot interface, using loopback VPN")
            }
            // Bind the loopback responder synchronously before touching
            // 10.7.0.1.  The host stopped its own responder to free the
            // port; if another app still holds it, fail clearly instead
            // of timing out inside the tunnel. A direct attempt does
            // not need the responder, so a conflict only blocks the
            // VPN fallback.
            let bindError = AmethystStartHelperLoopbackResponder()
            if bindError != 0 && direct == nil {
                throw failure("Another loopback app is using port 51820. Close SideStore, SideInstaller, or any other loopback app, then try again.")
            }
            if operation == "prepare" {
                if let direct {
                    switch StikJIT.prepareDevice(pairingFile: pairingURL, paths: paths,
                        configuration: .init(deviceAddress: direct.address), progress: report) {
                    case .ready:
                        NSLog("[Connection] direct prepare succeeded via %@", direct.interface)
                        return response(true, "The device is ready.")
                    case .unreachable(let reason), .preparationFailed(let reason):
                        NSLog("[Connection] direct prepare failed (%@), falling back to loopback VPN", reason)
                    }
                }
                if bindError != 0 {
                    throw failure("Another loopback app is using port 51820. Close SideStore, SideInstaller, or any other loopback app, then try again.")
                }
                switch StikJIT.prepareDevice(pairingFile: pairingURL, paths: paths, progress: report) {
                case .ready:
                    NSLog("[Connection] loopback VPN prepare succeeded")
                    return response(true, "The device is ready.")
                case .unreachable(let reason), .preparationFailed(let reason):
                    NSLog("[Connection] loopback VPN prepare failed: %@", reason)
                    return response(false, reason)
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
                switch StikJIT.prepareDevice(pairingFile: pairingURL, paths: paths,
                    configuration: .init(deviceAddress: direct.address), progress: report) {
                case .ready:
                    directReady = true
                    configuration = .init(deviceAddress: direct.address)
                    NSLog("[Connection] direct ready via %@, enabling JIT directly", direct.interface)
                case .unreachable(let reason), .preparationFailed(let reason):
                    NSLog("[Connection] direct not ready (%@), falling back to loopback VPN", reason)
                }
            }
            if !directReady && bindError != 0 {
                throw failure("Another loopback app is using port 51820. Close SideStore, SideInstaller, or any other loopback app, then try again.")
            }
            try StikJIT.enableJIT(targetPID: pid, pairingFile: pairingURL, ddiPaths: paths,
                configuration: configuration,
                script: .customBase64(script), forceScript: request["forceScript"] as? Bool ?? false,
                preparationProgress: report,
                progress: { NSLog("[AmethystStikJIT] %@", $0) })
            NSLog("[Connection] JIT enable finished over %@", directReady ? "direct" : "loopback VPN")
            // On TXM devices this returns only after the host's script detaches.
            return response(true, "JIT session completed.")
        } catch {
            return response(false, error.localizedDescription)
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
    private static func directCandidate() -> (interface: String, address: String)? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var wifi: (String, String)?
        var hotspot: (String, String)?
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
            if name == "en0" { wifi = (name, String(cString: text)) }
            else if hotspot == nil { hotspot = (name, String(cString: text)) }
        }
        return wifi ?? hotspot
    }
}
