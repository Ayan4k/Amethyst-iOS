import Darwin
import Foundation
import Network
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
            // Plain sockets are reset by the RSD service at tunnel
            // creation whether they target the Wi-Fi address (Test
            // build 114) or 127.0.0.1 itself (Test build 116), both
            // code 54 at checkingDDI. The only shape known to pass
            // the peer check is the ldprobe socket: dual-stack,
            // IPv4-mapped destination, IPV6_BOUND_IF=lo0. StikJIT
            // opens its own plain sockets inside the prebuilt idevice
            // library, but its Configuration does take rsdPort and
            // automaticallyDiscoverRSDPort (StikJIT.swift in the
            // pinned 2.0.1 source). So the mapped proxy listens on
            // 127.0.0.1:49153 — 49152 itself is taken by the RSD
            // service (Test build 115, bind errno 48) — forwards
            // through the mapped socket to the Wi-Fi/hotspot address
            // on 49152, and StikJIT is pointed at the proxy with
            // discovery off so it cannot wander to the real port.
            let proxyPort: UInt16 = 49153
            var proxy: MappedLoopbackProxy?
            var directConfiguration: StikJIT.Configuration?
            defer { proxy?.stop() }
            // Test build 117: proxy on 49153 forwarding mapped to
            // en0:49152, discovery off. The service accepted the
            // connection, took the 188-byte RPPairing hello, and
            // closed without a reply (early eof at checkingDDI).
            // Two suspects, both settled by logging here:
            // 1. Port: 49152 is only the fallback. The VPN path runs
            //    Bonjour discovery (_remotepairing._tcp) and connects
            //    to the advertised port, which may not be 49152.
            //    Resolve it the same way and log it; the proxy then
            //    targets the real port.
            // 2. Destination shape: ::ffff:<en0 IP> with no source
            //    bind is a connection from the device's own address
            //    to itself. LDProbe's other verified lockdownd shape
            //    is ::ffff:0.0.0.0 with the source bound to
            //    ::ffff:<en0 IP>. Try that first, then the 117 shape
            //    on the discovered port.
            func attemptDirect() -> Bool {
                guard let direct else {
                    directFailure = "Direct via mapped proxy unavailable: no Wi-Fi or Personal Hotspot interface"
                    note("\(directFailure!), falling back to loopback VPN")
                    return false
                }
                let discovered = RemotePairingPortDiscovery.resolve(
                    timeout: 3, log: note)
                let targetPort = discovered ?? 49152
                note("remote pairing port discovery: " +
                     (discovered.map { "advertised \($0)" } ?? "nothing advertised, using fallback 49152"))
                var failures: [String] = []
                for mode in [MappedLoopbackProxy.DestinationMode.zeroAddressWithSourceBind,
                             .interfaceAddress] {
                    let candidate = MappedLoopbackProxy(
                        targetAddress: direct.address, targetInterface: direct.interface,
                        listenPort: proxyPort, targetPort: targetPort,
                        mode: mode, log: note)
                    if let reason = candidate.start() {
                        failures.append("Direct via mapped proxy [\(mode.label)] unavailable: \(reason)")
                        note("\(failures.last!), falling back to loopback VPN")
                        continue
                    }
                    let configuration = StikJIT.Configuration(
                        deviceAddress: "127.0.0.1", rsdPort: proxyPort,
                        automaticallyDiscoverRSDPort: false)
                    note("trying direct via mapped proxy 127.0.0.1:\(proxyPort) -> " +
                         "\(direct.interface)=\(direct.address):\(targetPort) [\(mode.label)], no VPN")
                    currentTransport = "direct mapped proxy"
                    lastStageName = nil
                    let attemptStart = Date()
                    switch StikJIT.prepareDevice(pairingFile: pairingURL, paths: paths,
                        configuration: configuration, progress: report) {
                    case .ready:
                        proxy = candidate
                        directConfiguration = configuration
                        note("direct mapped proxy prepare succeeded in \(elapsed(since: attemptStart)) [\(mode.label)]")
                        return true
                    case .unreachable(let reason), .preparationFailed(let reason):
                        let detail = failureDetail(
                            transport: "Direct mapped proxy",
                            endpoint: "127.0.0.1:\(proxyPort) -> \(direct.interface)=\(direct.address):\(targetPort) via mapped lo0 [\(mode.label)]",
                            attemptStart: attemptStart, reason: reason)
                        failures.append(detail)
                        note("\(detail), trying next direct shape")
                        candidate.stop()
                    }
                }
                directFailure = failures.joined(separator: "\n")
                note("all direct shapes failed, falling back to loopback VPN")
                return false
            }
            // Bind the loopback responder synchronously before touching
            // 10.7.0.1.  The host stopped its own responder to free the
            // port; if another app still holds it, fail clearly instead
            // of timing out inside the tunnel. A direct attempt does
            // not need the responder, so a conflict only blocks the
            // VPN fallback.
            let bindError = AmethystStartHelperLoopbackResponder()
            if bindError != 0 {
                note("loopback responder bind failed (\(bindError)); direct attempt continues, VPN fallback unavailable")
            }
            if operation == "prepare" {
                if attemptDirect() {
                    return response(true, "The device is ready.")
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
            let directReady = attemptDirect()
            if directReady, let directConfiguration {
                configuration = directConfiguration
                note("enabling JIT over mapped proxy")
            }
            if !directReady && bindError != 0 {
                throw failure([directFailure,
                    "Another loopback app is using port 51820. Close SideStore, SideInstaller, or any other loopback app, then try again."]
                    .compactMap { $0 }.joined(separator: "\n"))
            }
            currentTransport = directReady ? "direct mapped proxy" : "loopback VPN"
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

// MARK: - Mapped loopback proxy
//
// Test build 114 proved the shape of the problem: a plain socket to the
// Wi-Fi address passes StikJIT's reachability probe, then the RSD
// service resets the tunnel creation (code 54). That is the peer check
// the ldprobe route (zhosix/ldprobe, AGPL-3.0) bypasses with an
// IPv4-mapped IPv6 socket bound to lo0, sourced from the local
// interface address. StikJIT opens its own plain sockets inside the
// prebuilt idevice library, so the socket shape cannot be changed from
// outside. Instead the helper listens on 127.0.0.1:49153 and forwards
// every accepted connection through a mapped lo0-bound socket to the
// Wi-Fi/hotspot address on 49152. StikJIT is pointed at the proxy via
// Configuration.rsdPort with auto-discovery off, so the connection
// the RSD service sees has exactly the shape LDProbe verified on
// device. (49152 itself cannot be the listen port: the RSD service
// already holds it, Test build 115 bind errno 48.)
final class MappedLoopbackProxy {
    // How the mapped connection addresses the service. Test build 117
    // used .interfaceAddress (destination ::ffff:<en0 IP>, no source
    // bind — the shape that passed lockdownd QueryType in LDProbe) and
    // remotepairingdeviced closed the RPPairing handshake with early
    // eof after 188 bytes and no reply. .zeroAddressWithSourceBind is
    // LDProbe's other verified shape: destination ::ffff:0.0.0.0 with
    // the source explicitly bound to ::ffff:<en0 IP>, so the service
    // does not see a connection from its own address to itself.
    enum DestinationMode {
        case interfaceAddress
        case zeroAddressWithSourceBind
        var label: String {
            switch self {
            case .interfaceAddress: return "dest=en0IP no-src"
            case .zeroAddressWithSourceBind: return "dest=0.0.0.0 src=en0IP"
            }
        }
    }
    private let mode: DestinationMode
    private let targetAddress: String
    private let targetInterface: String
    private let listenPort: UInt16
    private let targetPort: UInt16
    private let log: (String) -> Void
    private var listenFD: Int32 = -1
    private var running = false
    private let lock = NSLock()
    private var connectionCount = 0
    private var openFDs: Set<Int32> = []

    init(targetAddress: String, targetInterface: String,
         listenPort: UInt16, targetPort: UInt16,
         mode: DestinationMode = .interfaceAddress,
         log: @escaping (String) -> Void) {
        self.mode = mode
        self.targetAddress = targetAddress
        self.targetInterface = targetInterface
        self.listenPort = listenPort
        self.targetPort = targetPort
        self.log = log
    }

    // Returns nil on success, or the reason the proxy could not start.
    func start() -> String? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return "socket errno=\(errno)" }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = listenPort.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let reason = "bind 127.0.0.1:\(listenPort) errno=\(errno)"
            close(fd)
            return reason
        }
        guard listen(fd, 16) == 0 else {
            let reason = "listen errno=\(errno)"
            close(fd)
            return reason
        }
        listenFD = fd
        running = true
        log("proxy listening on 127.0.0.1:\(listenPort), forwarding via mapped lo0 socket to \(targetInterface) \(targetAddress):\(targetPort) [\(mode.label)]")
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
        return nil
    }

    func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        let listener = listenFD
        listenFD = -1
        let fds = openFDs
        openFDs.removeAll()
        lock.unlock()
        if listener >= 0 { shutdown(listener, SHUT_RDWR); close(listener) }
        for fd in fds { shutdown(fd, SHUT_RDWR); close(fd) }
        log("proxy stopped after \(connectionCount) connection(s)")
    }

    private func acceptLoop() {
        while true {
            let client = accept(listenFD, nil, nil)
            if client < 0 {
                lock.lock(); let alive = running; lock.unlock()
                if !alive { return }
                continue
            }
            lock.lock()
            connectionCount += 1
            let number = connectionCount
            openFDs.insert(client)
            lock.unlock()
            Thread.detachNewThread { [weak self] in
                self?.handle(client: client, number: number)
            }
        }
    }

    // One mapped connection to the RSD service, exactly the LDProbe
    // shape: dual-stack IPv6 socket, destination IPv4-mapped, bound to
    // lo0, no explicit source bind so the kernel sources from the
    // local interface and the peer check sees a local-network peer.
    private func connectMapped() -> (fd: Int32, error: String?) {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return (-1, "socket errno=\(errno)") }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var off: Int32 = 0
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        var lo0 = if_nametoindex("lo0")
        if lo0 != 0 {
            setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &lo0, socklen_t(MemoryLayout<UInt32>.size))
        }
        var ipv4 = in_addr()
        guard inet_pton(AF_INET, targetAddress, &ipv4) == 1 else {
            close(fd)
            return (-1, "bad target address \(targetAddress)")
        }
        if mode == .zeroAddressWithSourceBind {
            var source = sockaddr_in6()
            source.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            source.sin6_family = sa_family_t(AF_INET6)
            source.sin6_addr.__u6_addr.__u6_addr8.10 = 0xff
            source.sin6_addr.__u6_addr.__u6_addr8.11 = 0xff
            withUnsafeBytes(of: ipv4) { bytes in
                withUnsafeMutableBytes(of: &source.sin6_addr) { raw in
                    raw.baseAddress!.advanced(by: 12).copyMemory(
                        from: bytes.baseAddress!, byteCount: 4)
                }
            }
            let bound = withUnsafePointer(to: &source) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard bound == 0 else {
                let reason = "mapped source bind \(targetAddress) errno=\(errno)"
                close(fd)
                return (-1, reason)
            }
        }
        var dest = sockaddr_in6()
        dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dest.sin6_family = sa_family_t(AF_INET6)
        dest.sin6_port = targetPort.bigEndian
        dest.sin6_addr.__u6_addr.__u6_addr8.10 = 0xff
        dest.sin6_addr.__u6_addr.__u6_addr8.11 = 0xff
        if mode == .interfaceAddress {
            withUnsafeBytes(of: ipv4) { bytes in
                withUnsafeMutableBytes(of: &dest.sin6_addr) { raw in
                    raw.baseAddress!.advanced(by: 12).copyMemory(
                        from: bytes.baseAddress!, byteCount: 4)
                }
            }
        }
        // .zeroAddressWithSourceBind leaves the destination as
        // ::ffff:0.0.0.0, LDProbe's other verified lockdownd shape.
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &dest) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard connected == 0 else {
            let reason = "mapped connect to \(targetAddress):\(targetPort) errno=\(errno)"
            close(fd)
            return (-1, reason)
        }
        // Log the local endpoint the kernel chose: whether the source
        // really is the interface address (as in LDProbe) or loopback
        // decides what peer the service sees.
        var local = sockaddr_in6()
        var localLength = socklen_t(MemoryLayout<sockaddr_in6>.size)
        if withUnsafeMutablePointer(to: &local, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &localLength)
            }
        }) == 0 {
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            var addr = local.sin6_addr
            if inet_ntop(AF_INET6, &addr, &text, socklen_t(text.count)) != nil {
                log("proxy mapped socket local=[\(String(cString: text))]:\(UInt16(bigEndian: local.sin6_port)) [\(mode.label)]")
            }
        }
        // Forwarding is long-lived; the connect timeout must not kill it.
        var none = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        return (fd, nil)
    }

    private func handle(client: Int32, number: Int) {
        let (upstream, error) = connectMapped()
        guard upstream >= 0 else {
            log("proxy connection \(number): \(error ?? "mapped connect failed")")
            lock.lock(); openFDs.remove(client); lock.unlock()
            close(client)
            return
        }
        lock.lock(); openFDs.insert(upstream); lock.unlock()
        log("proxy connection \(number) open: 127.0.0.1:\(listenPort) -> \(targetAddress):\(targetPort) via mapped lo0")
        let started = Date()
        var toUpstream: Int64 = 0
        var toClient: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 65536)
        var clientOpen = true
        var upstreamOpen = true
        while clientOpen || upstreamOpen {
            var fds: [pollfd] = []
            if clientOpen { fds.append(pollfd(fd: client, events: Int16(POLLIN), revents: 0)) }
            if upstreamOpen { fds.append(pollfd(fd: upstream, events: Int16(POLLIN), revents: 0)) }
            let ready = poll(&fds, nfds_t(fds.count), 1000)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                lock.lock(); let alive = running; lock.unlock()
                if !alive { break }
                continue
            }
            for entry in fds where entry.revents != 0 {
                let fromClient = entry.fd == client
                let source = entry.fd
                let sink = fromClient ? upstream : client
                let count = recv(source, &buffer, buffer.count, 0)
                if count > 0 {
                    var sent = 0
                    var failed = false
                    while sent < count {
                        let written = buffer.withUnsafeBytes {
                            send(sink, $0.baseAddress!.advanced(by: sent), count - sent, 0)
                        }
                        if written <= 0 {
                            if errno == EINTR { continue }
                            failed = true
                            break
                        }
                        sent += written
                    }
                    if fromClient { toUpstream += Int64(sent) } else { toClient += Int64(sent) }
                    if failed {
                        if fromClient { upstreamOpen = false } else { clientOpen = false }
                    }
                } else {
                    // EOF or error on one side: half-close the other so
                    // the peer sees a clean end, keep draining reverse.
                    if fromClient {
                        clientOpen = false
                        shutdown(upstream, SHUT_WR)
                    } else {
                        upstreamOpen = false
                        shutdown(client, SHUT_WR)
                    }
                }
            }
        }
        lock.lock()
        openFDs.remove(client)
        openFDs.remove(upstream)
        lock.unlock()
        close(client)
        close(upstream)
        let seconds = String(format: "%.2fs", Date().timeIntervalSince(started))
        log("proxy connection \(number) closed after \(seconds), \(toUpstream) bytes to device, \(toClient) bytes back")
    }
}


// MARK: - Remote pairing port discovery
//
// Same Bonjour browse StikJIT's RemotePairingPortResolver runs on the
// VPN path (service _remotepairing._tcp, loopback interface preferred),
// duplicated here because that class is internal to StikJIT and the
// direct attempt needs the advertised port as its proxy target while
// StikJIT itself is pointed at the proxy with discovery off. Every
// candidate is logged so the log settles whether the real port is
// 49152 or something else.
final class RemotePairingPortDiscovery {
    private let queue = DispatchQueue(label: "org.angelauramc.amethyst.remote-pairing-discovery")
    private let completion = DispatchSemaphore(value: 0)
    private let log: (String) -> Void
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var selectedService: NWEndpoint?
    private var selectedLoopback = false
    private var resolvedPort: UInt16?
    private var finished = false

    private init(log: @escaping (String) -> Void) { self.log = log }

    static func resolve(timeout: TimeInterval,
                        log: @escaping (String) -> Void) -> UInt16? {
        let worker = RemotePairingPortDiscovery(log: log)
        worker.queue.async { worker.start() }
        _ = worker.completion.wait(timeout: .now() + max(timeout, 0.1))
        return worker.queue.sync {
            worker.finish()
            return worker.resolvedPort
        }
    }

    private func start() {
        guard !finished else { return }
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(
            for: .bonjour(type: "_remotepairing._tcp", domain: "local."),
            using: parameters)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, !self.finished else { return }
            let candidates = results.compactMap { result -> (endpoint: NWEndpoint, isLoopback: Bool, interfaces: String)? in
                guard case .service = result.endpoint else { return nil }
                return (result.endpoint,
                        result.interfaces.contains { $0.name.hasPrefix("lo") },
                        result.interfaces.map(\.name).joined(separator: ","))
            }
            for candidate in candidates {
                self.log("discovery candidate \\(candidate.endpoint) interfaces=[\\(candidate.interfaces)] loopback=\\(candidate.isLoopback)")
            }
            guard let selected = candidates.first(where: { $0.isLoopback }) ?? candidates.first,
                  self.selectedService == nil || (!self.selectedLoopback && selected.isLoopback) else { return }
            self.selectedService = selected.endpoint
            self.selectedLoopback = selected.isLoopback
            self.connection?.cancel()
            let connection = NWConnection(to: selected.endpoint, using: parameters)
            self.connection = connection
            connection.pathUpdateHandler = { [weak self, weak connection] path in
                guard let self, let connection, self.connection === connection, !self.finished else { return }
                if path.status == .satisfied { self.recordPort(from: connection) }
            }
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection, self.connection === connection, !self.finished else { return }
                switch state {
                case .ready, .waiting:
                    self.recordPort(from: connection)
                case .failed(let error):
                    self.log("discovery connection failed: \\(error)")
                    self.finish()
                default:
                    break
                }
            }
            connection.start(queue: self.queue)
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                self?.log("discovery browser failed: \\(error)")
                self?.finish()
            }
        }
        browser.start(queue: queue)
    }

    private func recordPort(from connection: NWConnection) {
        guard case .hostPort(let host, let port) = connection.currentPath?.remoteEndpoint,
              port.rawValue != 0 else { return }
        log("discovery resolved remote endpoint \\(host):\\(port.rawValue)")
        resolvedPort = port.rawValue
        finish()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        browser?.cancel()
        connection?.cancel()
        completion.signal()
    }
}
