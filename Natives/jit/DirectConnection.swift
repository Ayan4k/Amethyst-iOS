//
//  DirectConnection.swift
//  Amethyst-iOS
//
//  Swift conversion of DirectConnection.m (main @ 83c3d0d).
//  Same behaviour, strings, log lines and @objc names; the Objective-C
//  header DirectConnection.h is replaced by the generated Swift header.
//
//  VPN-free on-device lockdownd reachability, after zhosix/ldprobe
//  (AGPL-3.0, https://github.com/zhosix/ldprobe): an IPv4-mapped IPv6
//  destination on a dual-stack socket bound to lo0, sourced from a local
//  interface address (en0 Wi-Fi or the Personal Hotspot bridge) that
//  lockdownd's iOS 26.4+ peer check accepts. This only proves the device
//  services answer directly; pairing and JIT enablement are unchanged,
//  and the loopback VPN remains the fallback transport.
//

import Darwin
import Foundation

let DirectConnectionStatusDidChangeNotification =
    Notification.Name("DirectConnectionStatusDidChange")

@objc(DirectConnectionStatus)
enum DirectConnectionStatus: Int {
    case unknown = 0
    // lockdownd answered on this device with no VPN involved.
    case reachable
    // No Wi-Fi / Personal Hotspot interface, or lockdownd did not answer.
    case unreachable
}

// Direct lockdownd reachability without a loopback VPN, after
// zhosix/ldprobe (AGPL-3.0): connect to the device's own lockdownd
// (TCP 62078) through an IPv4-mapped IPv6 destination on a dual-stack
// socket with IPV6_BOUND_IF=lo0, sourced from a local interface
// address. The mapped destination plus lo0 binding passes the sandbox
// rule for the local lockdownd port, and the Wi-Fi / hotspot-bridge
// source address passes lockdownd's iOS 26.4+ peer check. Verified on
// device with the LDProbe diagnostic app (directReachable=true,
// wifiDirect=true, tunnels=0) before this integration.
@objc(DirectConnection)
final class DirectConnection: NSObject {
    @objc static let shared = DirectConnection()

    @objc private(set) var status: DirectConnectionStatus = .unknown
    // Interface that answered, e.g. "en0" or "bridge100", and its IPv4
    // address (the address the JIT helper targets directly). Nil unless
    // status is Reachable.
    @objc private(set) var interfaceName: String?
    @objc private(set) var address: String?
    @objc private(set) var lastErrorDescription: String?

    private var probing = false
    private var lastProbeDate: Date?
    // Replaces @synchronized(self) in the original.
    private let lock = NSLock()

    // Starts an asynchronous probe if the last one is stale. Safe to call
    // repeatedly and from the main thread; results arrive through
    // DirectConnectionStatusDidChangeNotification.
    @objc func refreshStatus() {
        lock.lock()
        if probing {
            lock.unlock()
            return
        }
        if let lastProbeDate, Date().timeIntervalSince(lastProbeDate) < 5.0 {
            lock.unlock()
            return
        }
        probing = true
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            probe()
        }
    }

    private func publishStatus(_ status: DirectConnectionStatus,
                               interfaceName: String?,
                               address: String?,
                               error: String?) {
        lock.lock()
        // isEqualToString: on nil is NO, so nil vs nil counts as changed
        // and re-posts the notification, exactly like the original.
        func objcEqual(_ a: String?, _ b: String?) -> Bool {
            guard let a, let b else { return false }
            return a == b
        }
        let changed = self.status != status ||
            !objcEqual(self.interfaceName, interfaceName) ||
            !objcEqual(self.address, address)
        self.status = status
        self.interfaceName = interfaceName
        self.address = address
        lastErrorDescription = error
        probing = false
        lastProbeDate = Date()
        lock.unlock()
        NSLog("[Connection] direct %@%@%@",
              status == .reachable ? "reachable" : "unreachable",
              interfaceName.map { String(format: " via %@ (%@)", $0, address ?? "(null)") } ?? "",
              error.map { String(format: ": %@", $0) } ?? "")
        if changed {
            DispatchQueue.main.async { [self] in
                NotificationCenter.default.post(
                    name: DirectConnectionStatusDidChangeNotification, object: self)
            }
        }
    }

    // Local IPv4 interfaces lockdownd accepts as a peer: Wi-Fi (en0) and
    // the Personal Hotspot bridge (bridge100, present even with no clients
    // tethered). Cellular pdp_ip* is point-to-point and never loops back
    // locally, and tunnels are the VPN path, so both are excluded.
    private func candidateInterfaces() -> [(name: String, address: String)] {
        var candidates: [(name: String, address: String)] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) != 0 { return candidates }
        defer { freeifaddrs(list) }
        var entry = list
        while let current = entry {
            entry = current.pointee.ifa_next
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let flags = current.pointee.ifa_flags
            if flags & UInt32(IFF_UP) == 0 || flags & UInt32(IFF_RUNNING) == 0 { continue }
            if flags & (UInt32(IFF_LOOPBACK) | UInt32(IFF_POINTOPOINT)) != 0 { continue }
            let name = String(cString: current.pointee.ifa_name)
            if name != "en0" && !name.hasPrefix("bridge") { continue }
            var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &sin.sin_addr, &text, socklen_t(text.count)) == nil { continue }
            candidates.append((name: name, address: String(cString: text)))
        }
        // Wi-Fi first: it is the common case and the one verified on device.
        candidates.sort { a, b in
            let aWifi = a.name == "en0"
            let bWifi = b.name == "en0"
            if aWifi == bWifi { return false }
            return aWifi
        }
        return candidates
    }

    // One mapped-socket QueryType round trip to lockdownd. QueryType is
    // unauthenticated; this proves reachability only, never pairing.
    private func queryLockdownd(atAddress address: String) -> (ok: Bool, error: String?) {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        if fd < 0 {
            return (false, String(format: "socket errno=%d", errno))
        }
        var ok = false
        var failure: String?
        defer { close(fd) }

        var off: Int32 = 0
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off,
                   socklen_t(MemoryLayout<Int32>.size))
        var lo0 = if_nametoindex("lo0")
        if lo0 != 0 {
            setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &lo0,
                       socklen_t(MemoryLayout<UInt32>.size))
        }

        var ipv4 = in_addr()
        if inet_pton(AF_INET, address, &ipv4) != 1 {
            return (false, "bad candidate address")
        }
        // Destination is the candidate interface's own address, mapped.
        // No explicit source bind: the kernel sources from that interface,
        // so lockdownd sees a local-network peer, not loopback. This is
        // the exact shape LDProbe verified on device.
        var dest = sockaddr_in6()
        dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dest.sin6_family = sa_family_t(AF_INET6)
        withUnsafeMutableBytes(of: &dest.sin6_addr) { bytes in
            bytes[10] = 0xff
            bytes[11] = 0xff
            withUnsafeBytes(of: ipv4) { source in
                bytes[12] = source[0]
                bytes[13] = source[1]
                bytes[14] = source[2]
                bytes[15] = source[3]
            }
        }
        dest.sin6_port = UInt16(62078).bigEndian
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let connectResult = withUnsafePointer(to: &dest) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if connectResult != 0 && errno != EINPROGRESS {
            return (false, String(format: "connect errno=%d", errno))
        }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        if poll(&pfd, 1, 2000) <= 0 {
            return (false, "connect timed out")
        }
        var sockError: Int32 = 0
        var errorLength = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockError, &errorLength)
        if sockError != 0 {
            return (false, String(format: "connect errno=%d", sockError))
        }
        _ = fcntl(fd, F_SETFL, flags)
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))
        // lockdownd speaks length-prefixed plist. QueryType needs no pairing.
        let request = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
            + "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
            + "<plist version=\"1.0\"><dict>"
            + "<key>Request</key><string>QueryType</string>"
            + "</dict></plist>"
        var length = UInt32(request.utf8.count).bigEndian
        let sentLength = withUnsafeBytes(of: &length) {
            send(fd, $0.baseAddress, MemoryLayout<UInt32>.size, 0)
        }
        let sentBody = request.withCString {
            send(fd, $0, request.utf8.count, 0)
        }
        if sentLength != MemoryLayout<UInt32>.size || sentBody != request.utf8.count {
            return (false, String(format: "send errno=%d", errno))
        }
        // The reply is framed the same way: a 4-byte big-endian length, then
        // the plist body. Read until the whole frame has arrived, like
        // LDProbe's recvResponse does. A single recv is not enough: it may
        // return only the length prefix or part of the body. Searching the
        // raw buffer with strstr is also wrong, because the length prefix
        // starts with NUL bytes and strstr stops at the first one, so the
        // type string in the body is never seen.
        var response = Data()
        var targetLength = 0
        while targetLength == 0 || response.count < targetLength {
            var chunk = [UInt8](repeating: 0, count: 2048)
            let received = recv(fd, &chunk, chunk.count, 0)
            if received < 0 {
                if errno == EINTR { continue }
                failure = String(format: "recv errno=%d after %lu bytes",
                                 errno, UInt(response.count))
                return (false, failure)
            }
            if received == 0 { break }
            response.append(contentsOf: chunk[0..<received])
            if targetLength == 0 && response.count >= MemoryLayout<UInt32>.size {
                let prefix = [UInt8](response.prefix(MemoryLayout<UInt32>.size))
                let bodyLength = (UInt32(prefix[0]) << 24) |
                    (UInt32(prefix[1]) << 16) | (UInt32(prefix[2]) << 8) |
                    UInt32(prefix[3])
                // Same cap LDProbe uses; a QueryType reply is a few hundred bytes.
                targetLength = min(65536, MemoryLayout<UInt32>.size + Int(bodyLength))
            }
            if response.count >= 65536 { break }
        }
        if response.count <= MemoryLayout<UInt32>.size {
            return (false, String(format: "lockdownd reply too short: %lu bytes",
                                  UInt(response.count)))
        }
        let body = response.subdata(in: MemoryLayout<UInt32>.size..<response.count)
        ok = body.range(of: Data("com.apple.mobile.lockdown".utf8)) != nil
        if !ok {
            // Keep the evidence in the log: how much arrived and what the
            // start of the body actually says, with non-printables dotted.
            let previewLength = min(body.count, 120)
            var preview = ""
            preview.reserveCapacity(previewLength)
            for byte in body.prefix(previewLength) {
                preview.append((byte >= 0x20 && byte < 0x7f)
                    ? Character(UnicodeScalar(byte)) : ".")
            }
            failure = String(format: "lockdownd answered without its type: %lu bytes, body starts: %@",
                             UInt(response.count), preview)
        }
        return (ok, ok ? nil : failure)
    }

    private func probe() {
        let candidates = candidateInterfaces()
        if candidates.isEmpty {
            publishStatus(.unreachable, interfaceName: nil, address: nil,
                          error: "no Wi-Fi or Personal Hotspot interface")
            return
        }
        var lastError: String?
        for candidate in candidates {
            let result = queryLockdownd(atAddress: candidate.address)
            if result.ok {
                publishStatus(.reachable, interfaceName: candidate.name,
                              address: candidate.address, error: nil)
                return
            }
            lastError = String(format: "%@ (%@): %@",
                               candidate.name, candidate.address, result.error ?? "failed")
        }
        publishStatus(.unreachable, interfaceName: nil, address: nil, error: lastError)
    }
}
