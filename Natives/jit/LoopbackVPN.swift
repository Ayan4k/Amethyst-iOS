//
//  LoopbackVPN.swift
//  Amethyst-iOS
//
//  Swift conversion of LoopbackVPN.m (main @ 83c3d0d).
//  Same behaviour, strings, log lines and @objc names; the Objective-C
//  header LoopbackVPN.h is replaced by the generated Swift header.
//  The WireGuard crypto core stays C (jit/wg_loopback.c); it is reached
//  through @_silgen_name declarations below so this file needs no
//  bridging-header import for wg_loopback.h.
//

import Darwin
import Foundation
import UIKit

let LoopbackVPNStatusDidChangeNotification =
    Notification.Name("LoopbackVPNStatusDidChange")

@objc(LoopbackVPNStatus)
enum LoopbackVPNStatus: Int {
    case unknown = 0
    case off
    case wireGuardWaiting
    case wireGuardConnected
    case localDevVPNConnected
    case portConflict
    case error
}

// MARK: - wg_loopback C core (jit/wg_loopback.h, stays C)

// wg_event / wg_status values from wg_loopback.h.
private let WG_EVENT_DROP: Int32 = 0
private let WG_EVENT_HANDSHAKE: Int32 = 1
private let WG_EVENT_DATA: Int32 = 2
private let WG_EVENT_KEEPALIVE: Int32 = 3
private let WG_OK: Int32 = 0

// The wg_responder struct is opaque here: wg_loopback.h defines it as
// 1320 bytes on arm64 (three wg_session values plus key material).
// It is allocated zeroed with generous headroom; if wg_loopback.h ever
// grows the struct past this, raise the size. Calls are serialised on
// LoopbackVPN's queue, as the C core requires.
private let wgResponderStorageSize = 8192

@_silgen_name("wg_responder_init")
private func wg_responder_init(_ responder: UnsafeMutableRawPointer,
                               _ responderPrivateKey: UnsafePointer<UInt8>,
                               _ expectedClientPublicKey: UnsafePointer<UInt8>,
                               _ rng: (@convention(c) (UnsafeMutableRawPointer?,
                                                        UnsafeMutablePointer<UInt8>?,
                                                        Int) -> Int32)?,
                               _ rngContext: UnsafeMutableRawPointer?) -> Int32

@_silgen_name("wg_responder_process_datagram")
private func wg_responder_process_datagram(_ responder: UnsafeMutableRawPointer,
                                           _ input: UnsafePointer<UInt8>,
                                           _ inputLength: Int,
                                           _ output: UnsafeMutablePointer<UInt8>,
                                           _ outputCapacity: Int,
                                           _ outputLength: UnsafeMutablePointer<Int>,
                                           _ plaintext: UnsafeMutablePointer<UInt8>,
                                           _ plaintextCapacity: Int,
                                           _ plaintextLength: UnsafeMutablePointer<Int>,
                                           _ event: UnsafeMutablePointer<Int32>) -> Int32

@_silgen_name("wg_responder_encrypt_packet")
private func wg_responder_encrypt_packet(_ responder: UnsafeMutableRawPointer,
                                         _ plaintext: UnsafePointer<UInt8>,
                                         _ plaintextLength: Int,
                                         _ output: UnsafeMutablePointer<UInt8>,
                                         _ outputCapacity: Int,
                                         _ outputLength: UnsafeMutablePointer<Int>) -> Int32

// These are em_proxy's keys, shared with SideStore/SideInstaller on purpose:
// the same Loopback.conf works in all of them. They are intentionally
// public and only authenticate a tunnel whose endpoint is 127.0.0.1 on
// the same device. They must never be reused for a real network VPN.
private let kResponderPrivateKey: [UInt8] = [
    80, 143, 172, 8, 49, 36, 122, 213, 195, 171, 171, 206, 2, 39, 75, 123,
    73, 152, 136, 122, 32, 50, 29, 83, 3, 108, 224, 220, 42, 165, 196, 64
]
private let kClientPublicKey: [UInt8] = [
    0xa3, 0x0d, 0x35, 0x74, 0x6c, 0xab, 0x81, 0x14, 0xab, 0x8e, 0x59, 0xfd, 0x6c, 0x66, 0xfa, 0x7f,
    0x1d, 0x05, 0xc1, 0x8e, 0x57, 0x29, 0x25, 0x4c, 0x4d, 0xaa, 0x0a, 0x43, 0x61, 0x83, 0x4a, 0x43
]

private func loopbackRandomBytes(_ ctx: UnsafeMutableRawPointer?,
                                 _ buffer: UnsafeMutablePointer<UInt8>?,
                                 _ length: Int) -> Int32 {
    if let buffer { arc4random_buf(buffer, length) }
    return 0
}

// Amethyst cannot create a packet tunnel itself under free signing. The
// official WireGuard app owns the tunnel; this object is only the local
// WireGuard peer that reflects loopback packets back into that tunnel.
// LocalDevVPN needs no responder and remains a supported alternative.
@objc(LoopbackVPN)
final class LoopbackVPN: NSObject {
    @objc static let shared = LoopbackVPN()

    @objc private(set) var status: LoopbackVPNStatus = .unknown
    @objc private(set) var responderRunning = false
    @objc private(set) var lastWireGuardHandshakeDate: Date?
    @objc private(set) var lastErrorDescription: String?

    private var socketFD: Int32 = -1
    private var threadRunning = false
    private var stoppedForHandoff = false
    private var helperOwnsResponder = false
    private var reclaimDeadline: Date?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var keepAliveCount = 0
    private let queue = DispatchQueue(label: "org.angelauramc.amethyst.loopback-vpn")

    private let responder: UnsafeMutableRawPointer
    private var peerAddress = sockaddr_in()
    private var hasPeerAddress = false
    private var lastPacketDate: Date?
    private var lastHandshakeAttemptDate: Date?
    private var handshakeAttemptsInWindow = 0
    private static var loggedPackets = 0

    override init() {
        responder = UnsafeMutableRawPointer.allocate(
            byteCount: wgResponderStorageSize, alignment: 16)
        responder.initializeMemory(as: UInt8.self, repeating: 0,
                                   count: wgResponderStorageSize)
        super.init()
        _ = wg_responder_init(responder, kResponderPrivateKey, kClientPublicKey,
                              loopbackRandomBytes, nil)
    }

    private func publishStatus(_ status: LoopbackVPNStatus) {
        DispatchQueue.main.async { [self] in
            if self.status == status { return }
            self.status = status
            NSLog("[LoopbackVPN] status=%ld", status.rawValue)
            NotificationCenter.default.post(
                name: LoopbackVPNStatusDidChangeNotification, object: self)
        }
    }

    // Tunnel interfaces carry the loopback addresses themselves, which is how
    // the two VPNs are told apart before any packet reaches the responder:
    // WireGuard Loopback assigns 10.7.0.10, LocalDevVPN assigns 10.7.0.0 or
    // 10.7.1.1.
    private func interfaceStatus() -> LoopbackVPNStatus {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&interfaces) != 0 { return .unknown }
        defer { freeifaddrs(interfaces) }
        var result: LoopbackVPNStatus = .off
        var entry = interfaces
        while let current = entry {
            entry = current.pointee.ifa_next
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            let address = UInt32(bigEndian: sin.sin_addr.s_addr)
            if address == 0x0A07000A { // 10.7.0.10
                result = .wireGuardWaiting
                break
            }
            if address == 0x0A070000 || address == 0x0A070101 { // 10.7.0.0, 10.7.1.1
                result = .localDevVPNConnected
            }
        }
        return result
    }

    // While the helper owns the responder the port being held is our own
    // handoff, never a conflict.  The tunnel interface alone decides the
    // status then: WireGuard up means the helper is carrying it.
    private func helperOwnedStatus() -> LoopbackVPNStatus {
        let interface = interfaceStatus()
        if interface == .wireGuardWaiting {
            return .wireGuardConnected
        }
        return interface
    }

    @objc func refreshStatus() {
        queue.async { [self] in
            if helperOwnsResponder {
                publishStatus(helperOwnedStatus())
                return
            }
            let interface = interfaceStatus()
            // The tunnel interface only carries 10.7.0.10 while WireGuard
            // is actually up, and our responder is listening, so that pair
            // already means connected. Requiring a recent handshake left
            // the indicator spinning forever when the VPN was turned on
            // before the app opened: no handshake or data arrives until
            // Prepare JIT generates traffic, which is exactly when users
            // saw it flip green.
            if interface == .wireGuardWaiting && responderRunning {
                publishStatus(.wireGuardConnected)
            } else if interface == .localDevVPNConnected {
                publishStatus(.localDevVPNConnected)
            } else if !responderRunning && status == .portConflict {
                // Keep the conflict visible until a retry binds successfully;
                // the other responder may still carry the tunnel meanwhile.
                if interface == .wireGuardWaiting {
                    publishStatus(.portConflict)
                } else {
                    publishStatus(interface)
                }
            } else {
                publishStatus(interface)
            }
        }
    }

    // Starts (or retries) the UDP responder on 127.0.0.1:51820 and refreshes
    // tunnel detection. Safe to call repeatedly and from the main thread.
    @objc func start() {
        queue.async { [self] in
            if helperOwnsResponder {
                // Our helper holds 51820 for the JIT session.  Trying to
                // bind here only manufactures a false port conflict.
                refreshStatusLocked()
                return
            }
            stoppedForHandoff = false
            if threadRunning {
                refreshStatusLocked()
                return
            }
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            if fd < 0 {
                lastErrorDescription = String(cString: strerror(errno))
                publishStatus(.error)
                return
            }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(51820).bigEndian
            address.sin_addr.s_addr = UInt32(0x7F000001).bigEndian // INADDR_LOOPBACK
            let bindResult = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindResult != 0 {
                let error = errno
                close(fd)
                if error == EADDRINUSE,
                   let reclaimDeadline,
                   reclaimDeadline.timeIntervalSinceNow > 0 {
                    // The helper is still releasing the port after our own
                    // handoff.  Retry quietly instead of blaming another app.
                    NSLog("[LoopbackVPN] reclaiming port 51820 from helper")
                    publishStatus(helperOwnedStatus())
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
                        start()
                    }
                } else if error == EADDRINUSE {
                    NSLog("[LoopbackVPN] port 51820 is held by another loopback app")
                    publishStatus(.portConflict)
                } else {
                    lastErrorDescription = String(cString: strerror(error))
                    publishStatus(.error)
                }
                return
            }
            // Bursts (DDI download, RSD) overflow the default UDP buffers and
            // drop packets; SideInstaller's responder raises them the same way.
            var bufferSize: Int32 = 4 << 20
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufferSize,
                       socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufferSize,
                       socklen_t(MemoryLayout<Int32>.size))
            socketFD = fd
            reclaimDeadline = nil
            responderRunning = true
            threadRunning = true
            lastErrorDescription = nil
            NSLog("[LoopbackVPN] responder listening on 127.0.0.1:51820")
            Thread { [self] in responderThread() }.start()
            refreshStatusLocked()
        }
    }

    // refreshStatus without re-dispatching onto the serial queue.
    private func refreshStatusLocked() {
        if helperOwnsResponder {
            publishStatus(helperOwnedStatus())
            return
        }
        let interface = interfaceStatus()
        // See refreshStatus: tunnel interface up + responder listening is
        // connected, no handshake needs to have been seen this run.
        if interface == .wireGuardWaiting && responderRunning {
            publishStatus(.wireGuardConnected)
        } else {
            publishStatus(interface)
        }
    }

    private func responderThread() {
        autoreleasepool {
            var input = [UInt8](repeating: 0, count: 2048)
            var output = [UInt8](repeating: 0, count: 2048)
            var packet = [UInt8](repeating: 0, count: 2048)
            let fd = socketFD
            while !stoppedForHandoff {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, 1000)
                if stoppedForHandoff { return }
                if ready < 0 && errno != EINTR {
                    // iOS can take the socket while the app is backgrounded;
                    // bind a fresh one instead of polling a dead fd forever.
                    let error = errno
                    NSLog("[LoopbackVPN] socket failed (%@); rebinding",
                          String(cString: strerror(error)))
                    queue.sync { [self] in
                        close(socketFD)
                        socketFD = -1
                        threadRunning = false
                        responderRunning = false
                    }
                    Thread.sleep(forTimeInterval: 0.2)
                    start()
                    return
                }
                if ready <= 0 { continue }
                var source = sockaddr_in()
                var sourceLength = socklen_t(MemoryLayout<sockaddr_in>.size)
                let received = input.withUnsafeMutableBufferPointer { buffer in
                    withUnsafeMutablePointer(to: &source) { sourcePointer in
                        sourcePointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            recvfrom(fd, buffer.baseAddress!, buffer.count, 0,
                                     $0, &sourceLength)
                        }
                    }
                }
                if received <= 0 { continue }
                // The responder only ever talks to the WireGuard app on this
                // device; anything else is not our peer.
                if source.sin_addr.s_addr != UInt32(0x7F000001).bigEndian { continue } // INADDR_LOOPBACK
                // dispatch_sync blocks until done, so the buffers stay alive.
                input.withUnsafeMutableBufferPointer { inputBuffer in
                    output.withUnsafeMutableBufferPointer { outputBuffer in
                        packet.withUnsafeMutableBufferPointer { packetBuffer in
                            queue.sync { [self] in
                                handleDatagram(inputBuffer.baseAddress!,
                                               length: received,
                                               from: &source,
                                               output: outputBuffer.baseAddress!,
                                               packet: packetBuffer.baseAddress!)
                            }
                        }
                    }
                }
            }
        }
    }

    private func handleDatagram(_ input: UnsafeMutablePointer<UInt8>,
                                length: Int,
                                from source: UnsafeMutablePointer<sockaddr_in>,
                                output: UnsafeMutablePointer<UInt8>,
                                packet: UnsafeMutablePointer<UInt8>) {
        let isHandshake = length >= 4 && input[0] == 1 && input[1] == 0 &&
            input[2] == 0 && input[3] == 0
        if isHandshake {
            // WireGuard retries every few seconds; anything faster is noise.
            let now = Date()
            if lastHandshakeAttemptDate == nil ||
                now.timeIntervalSince(lastHandshakeAttemptDate!) > 60 {
                lastHandshakeAttemptDate = now
                handshakeAttemptsInWindow = 0
            }
            handshakeAttemptsInWindow += 1
            if handshakeAttemptsInWindow > 30 { return }
        }

        var outputLength = 0
        var packetLength = 0
        var event: Int32 = WG_EVENT_DROP
        let result = wg_responder_process_datagram(
            responder, input, length,
            output, 2048, &outputLength, packet, 2048, &packetLength, &event)
        if result != WG_OK {
            NSLog("[LoopbackVPN] responder error %d", result)
            return
        }
        switch event {
        case WG_EVENT_HANDSHAKE:
            peerAddress = source.pointee
            hasPeerAddress = true
            lastWireGuardHandshakeDate = Date()
            // 148 bytes is our own initiation (the client held keys from
            // a previous run); 92 is our response; 32 is the keepalive
            // confirming our initiation.  "Connected" is only claimed
            // once authenticated data actually decrypts, below.
            NSLog("[LoopbackVPN] WireGuard handshake datagram (%zu bytes)",
                  UInt(outputLength))
            if outputLength > 0 {
                _ = source.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(socketFD, output, outputLength, 0,
                           $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        case WG_EVENT_DATA:
            peerAddress = source.pointee
            hasPeerAddress = true
            lastPacketDate = Date()
            lastWireGuardHandshakeDate = Date()
            publishStatus(.wireGuardConnected)
            if !reflectPacket(packet, length: &packetLength) { return }
            var replyLength = 0
            if wg_responder_encrypt_packet(responder, packet, packetLength,
                                           output, 2048, &replyLength) == WG_OK &&
                replyLength > 0 {
                _ = source.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(socketFD, output, replyLength, 0,
                           $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        case WG_EVENT_KEEPALIVE:
            peerAddress = source.pointee
            hasPeerAddress = true
            lastPacketDate = Date()
            lastWireGuardHandshakeDate = Date()
            publishStatus(.wireGuardConnected)
        default:
            break
        }
    }

    // Swap source and destination so the packet is delivered back to this
    // device as if it came from 10.7.0.1, like SideStore/SideInstaller
    // em_proxy. The IPv4 and TCP/UDP checksums cover the same address words
    // either way round, so they stay valid.
    private func reflectPacket(_ packet: UnsafeMutablePointer<UInt8>,
                               length lengthPtr: UnsafeMutablePointer<Int>) -> Bool {
        let length = lengthPtr.pointee
        if length < 20 || (packet[0] >> 4) != 4 { return false }
        let headerLength = Int(packet[0] & 0x0F) * 4
        if headerLength < 20 || headerLength > length { return false }
        // WireGuard pads transport plaintext to a multiple of 16 bytes. The
        // decrypted buffer therefore carries zero padding after the IP packet;
        // trim to the IPv4 total length or the tunnel interface can drop the
        // reflected packet for disagreeing with its own header.
        let totalLength = (Int(packet[2]) << 8) | Int(packet[3])
        if totalLength < headerLength || totalLength > length { return false }
        var source: UInt32 = 0
        var destination: UInt32 = 0
        memcpy(&source, packet + 12, 4)
        memcpy(&destination, packet + 16, 4)
        // Log the first packets in detail (ports and TCP flags) so a stall
        // shows whether the SYN-ACK ever came back through the tunnel.
        if LoopbackVPN.loggedPackets < 60 {
            LoopbackVPN.loggedPackets += 1
            var srcPort = 0
            var dstPort = 0
            var flags = 0
            if (packet[9] == 6 || packet[9] == 17) &&
                totalLength >= headerLength + 4 {
                srcPort = (Int(packet[headerLength]) << 8) |
                    Int(packet[headerLength + 1])
                dstPort = (Int(packet[headerLength + 2]) << 8) |
                    Int(packet[headerLength + 3])
            }
            if packet[9] == 6 && totalLength >= headerLength + 14 {
                flags = Int(packet[headerLength + 13])
            }
            NSLog("[LoopbackVPN] reflect #%ld %u.%u.%u.%u:%u -> %u.%u.%u.%u:%u proto %u flags 0x%02x %zu bytes",
                  LoopbackVPN.loggedPackets,
                  UInt32(packet[12]), UInt32(packet[13]),
                  UInt32(packet[14]), UInt32(packet[15]), UInt32(srcPort),
                  UInt32(packet[16]), UInt32(packet[17]),
                  UInt32(packet[18]), UInt32(packet[19]), UInt32(dstPort),
                  UInt32(packet[9]), UInt32(flags), UInt(totalLength))
        }
        // Swap, do not rewrite: swapping keeps the IPv4 and TCP/UDP checksums
        // valid whatever the source was, exactly like em_proxy.  Rewriting to
        // fixed addresses breaks both checksums if the source was anything
        // other than 10.7.0.10, and the packet is then dropped by the stack.
        memcpy(packet + 12, &destination, 4)
        memcpy(packet + 16, &source, 4)
        lengthPtr.pointee = totalLength
        return true
    }

    // Synchronously stop the responder and free UDP 51820 so the JIT helper
    // process can bind its own responder before it attaches a debugger to
    // this process.  Attaching suspends every thread here, including the
    // responder, so a responder living in this process cannot carry the
    // tunnel through Prepare/Enable; the helper's copy can.  Call start
    // again once the helper operation has finished.
    @objc func stopForHelperHandoff() {
        // Synchronous: the helper must be able to bind 51820 before it starts
        // talking to 10.7.0.1, and this process may be suspended by the
        // debugger at any point after that.
        queue.sync { [self] in
            stoppedForHandoff = true
            helperOwnsResponder = true
            reclaimDeadline = nil
            if socketFD >= 0 {
                close(socketFD)
                socketFD = -1
            }
            threadRunning = false
            responderRunning = false
            NSLog("[LoopbackVPN] responder stopped for helper handoff")
        }
    }

    // The helper operation finished and its responder is stopping.  Take the
    // port back, retrying briefly while the helper releases it; that wait is
    // our own handoff, not a conflict with another app.
    @objc func resumeAfterHelperHandoff() {
        queue.async { [self] in
            helperOwnsResponder = false
            // The helper stops its responder as its request completes, but
            // the extension process may take a moment to let go of the
            // socket.  Give reclaiming a short grace window before the
            // port being held counts as another app's conflict.
            reclaimDeadline = Date(timeIntervalSinceNow: 15)
            NSLog("[LoopbackVPN] taking responder back from helper")
        }
        start()
    }

    // Keep the process assertion only while a JIT operation is in flight.
    @objc func beginKeepingAliveForJIT() {
        DispatchQueue.main.async { [self] in
            keepAliveCount += 1
            if backgroundTask != .invalid { return }
            backgroundTask = UIApplication.shared.beginBackgroundTask(
                withName: "AmethystLoopbackVPN") { [weak self] in
                guard let manager = self else { return }
                NSLog("[LoopbackVPN] background assertion expired")
                UIApplication.shared.endBackgroundTask(manager.backgroundTask)
                manager.backgroundTask = .invalid
            }
        }
    }

    @objc func endKeepingAliveForJIT() {
        DispatchQueue.main.async { [self] in
            if keepAliveCount > 0 { keepAliveCount -= 1 }
            if keepAliveCount == 0 && backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
    }

    // The file the user imports once into the official WireGuard app.
    @objc func wireGuardConfiguration() -> String {
        // The client private key is public by design (see above); the tunnel
        // endpoint is this same device.
        // AllowedIPs must cover the whole /24, not just 10.7.0.1/32: iOS
        // derives the tunnel's included routes from it, and a reflected
        // packet is addressed to 10.7.0.10.  With a /32 the system drops
        // that packet before it reaches the local stack, so the SYN is
        // reflected but no SYN-ACK ever comes back.  em_proxy uses /24.
        return "[Interface]\n"
            + "PrivateKey = AIIeeUDvk3NeAFJ9BWCQvPJize/9WZibMnGJ/0rt5k4=\n"
            + "Address = 10.7.0.10/24\n"
            + "\n"
            + "[Peer]\n"
            + "PublicKey = kHDoekeYhBvfW9a9UQ+UCmpbG423eejTjcjW+DT+JF0=\n"
            + "Endpoint = 127.0.0.1:51820\n"
            + "AllowedIPs = 10.7.0.0/24\n"
    }

    @objc func writeWireGuardConfigurationFile() throws -> URL {
        let file = URL(fileURLWithPath:
            (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("Loopback.conf"))
        try wireGuardConfiguration().write(to: file, atomically: true,
                                           encoding: .utf8)
        return file
    }
}
