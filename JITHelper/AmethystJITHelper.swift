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
            // A plain socket to the Wi-Fi address reaches the RSD
            // service but its peer check resets tunnel creation
            // (Test build 114, code 54). StikJIT's Configuration only
            // takes deviceAddress, so route it through the mapped
            // loopback proxy: StikJIT connects to 127.0.0.1:49152 and
            // the proxy forwards through the ldprobe socket shape.
            // The proxy stays up for the whole operation (prepare and
            // enable share it) and stops on every return path.
            var proxy: MappedLoopbackProxy?
            var directEndpoint: String?
            if let direct {
                let candidate = MappedLoopbackProxy(
                    targetAddress: direct.address,
                    targetInterface: direct.interface, log: note)
                if let startError = candidate.start() {
                    note("proxy could not start: \(startError); trying direct without it")
                    directEndpoint = direct.address
                } else {
                    proxy = candidate
                    directEndpoint = "127.0.0.1"
                }
                note("trying direct via \(direct.interface) (\(direct.address):49152 through mapped proxy, RSD auto-discovery on), no VPN")
            } else {
                note("no Wi-Fi/hotspot interface, using loopback VPN")
            }
            defer { proxy?.stop() }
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
                        configuration: .init(deviceAddress: directEndpoint ?? direct.address), progress: report) {
                    case .ready:
                        note("direct prepare succeeded via \(direct.interface) in \(elapsed(since: attemptStart))")
                        return response(true, "The device is ready.")
                    case .unreachable(let reason), .preparationFailed(let reason):
                        directFailure = failureDetail(
                            transport: "Direct via \(direct.interface)",
                            endpoint: "\(direct.address):49152 through mapped proxy, RSD auto-discovery on",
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
                    configuration: .init(deviceAddress: directEndpoint ?? direct.address), progress: report) {
                case .ready:
                    directReady = true
                    configuration = .init(deviceAddress: directEndpoint ?? direct.address)
                    note("direct ready via \(direct.interface) in \(elapsed(since: attemptStart)), enabling JIT directly")
                case .unreachable(let reason), .preparationFailed(let reason):
                    directFailure = failureDetail(
                        transport: "Direct via \(direct.interface)",
                        endpoint: "\(direct.address):49152 through mapped proxy, RSD auto-discovery on",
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

// MARK: - Mapped loopback proxy
//
// Test build 114 proved the shape of the problem: a plain socket to the
// Wi-Fi address passes StikJIT's reachability probe, then the RSD
// service resets the tunnel creation (code 54). That is the peer check
// the ldprobe route (zhosix/ldprobe, AGPL-3.0) bypasses with an
// IPv4-mapped IPv6 socket bound to lo0, sourced from the local
// interface address. StikJIT opens its own plain sockets and its
// Configuration only takes deviceAddress (port 49152 configured, RSD
// auto-discovery on), so the socket shape cannot be changed from
// outside. Instead the helper listens on 127.0.0.1:49152 and forwards
// every accepted connection through a mapped lo0-bound socket to the
// Wi-Fi/hotspot address on the same port. StikJIT is pointed at
// 127.0.0.1, so the connection the RSD service sees has exactly the
// shape LDProbe verified on device. If auto-discovery resolves a port
// other than 49152, StikJIT will connect to 127.0.0.1 on that port,
// find nothing listening, and its timeout reason names the endpoint —
// visible in the log, and the VPN fallback still runs.
final class MappedLoopbackProxy {
    private let targetAddress: String
    private let targetInterface: String
    private let port: UInt16
    private let log: (String) -> Void
    private var listenFD: Int32 = -1
    private var running = false
    private let lock = NSLock()
    private var connectionCount = 0
    private var openFDs: Set<Int32> = []

    init(targetAddress: String, targetInterface: String, port: UInt16 = 49152,
         log: @escaping (String) -> Void) {
        self.targetAddress = targetAddress
        self.targetInterface = targetInterface
        self.port = port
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
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let reason = "bind 127.0.0.1:\(port) errno=\(errno)"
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
        log("proxy listening on 127.0.0.1:\(port), forwarding via mapped lo0 socket to \(targetInterface) \(targetAddress):\(port)")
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
        var dest = sockaddr_in6()
        dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dest.sin6_family = sa_family_t(AF_INET6)
        dest.sin6_port = port.bigEndian
        dest.sin6_addr.__u6_addr.__u6_addr8.10 = 0xff
        dest.sin6_addr.__u6_addr.__u6_addr8.11 = 0xff
        withUnsafeBytes(of: ipv4) { bytes in
            withUnsafeMutableBytes(of: &dest.sin6_addr) { raw in
                raw.baseAddress!.advanced(by: 12).copyMemory(
                    from: bytes.baseAddress!, byteCount: 4)
            }
        }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &dest) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard connected == 0 else {
            let reason = "mapped connect to \(targetAddress):\(port) errno=\(errno)"
            close(fd)
            return (-1, reason)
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
        log("proxy connection \(number) open: 127.0.0.1:\(port) -> \(targetAddress):\(port) via mapped lo0")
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
