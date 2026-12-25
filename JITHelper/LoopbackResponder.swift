//
//  LoopbackResponder.swift
//  AmethystJITHelper
//
//  Swift conversion of LoopbackResponder.m (main @ 83c3d0d).
//  Same behaviour, strings and log lines. The two entry points keep
//  their exact C names (AmethystStartHelperLoopbackResponder /
//  AmethystStopHelperLoopbackResponder) via @_cdecl, so
//  AmethystJITHelper.swift's existing @_silgen_name declarations link
//  unchanged; the Swift names here differ only to avoid a duplicate
//  declaration in the same module. The WireGuard crypto core stays C
//  (Natives/jit/wg_loopback.c), reached through @_silgen_name below.
//
//  WireGuard loopback responder for the JIT helper process.
//
//  Why here and not in the host app: Prepare/Enable attach a debugger to
//  the host, which suspends every host thread.  A responder living in the
//  host therefore dies mid-operation and the helper's connection to
//  10.7.0.1 resets after the tunnel has already carried traffic.  This
//  helper process is not suspended when it attaches, so its responder
//  keeps reflecting packets for the whole session, the same way
//  SideInstaller's separate app does.  The host stops its own responder
//  (freeing UDP 51820) before starting a helper operation and takes it
//  back afterwards for status detection.
//
//  The keys are intentionally public: they only authenticate a tunnel
//  whose endpoint is 127.0.0.1 on the same device.  They must match
//  LoopbackVPN.swift in the host and must never be reused for a real VPN.
//

import Darwin
import Foundation

// MARK: - wg_loopback C core (Natives/jit/wg_loopback.h, stays C)

// wg_event / wg_status values from wg_loopback.h.
private let WG_EVENT_DROP: Int32 = 0
private let WG_EVENT_HANDSHAKE: Int32 = 1
private let WG_EVENT_DATA: Int32 = 2
private let WG_OK: Int32 = 0

// The wg_responder struct is opaque here: wg_loopback.h defines it as
// 1320 bytes on arm64. Allocated zeroed with generous headroom; if
// wg_loopback.h ever grows the struct past this, raise the size.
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

private let kResponderPrivateKey: [UInt8] = [
    80, 143, 172, 8, 49, 36, 122, 213, 195, 171, 171, 206, 2, 39, 75, 123,
    73, 152, 136, 122, 32, 50, 29, 83, 3, 108, 224, 220, 42, 165, 196, 64
]
private let kClientPublicKey: [UInt8] = [
    0xa3, 0x0d, 0x35, 0x74, 0x6c, 0xab, 0x81, 0x14, 0xab, 0x8e, 0x59, 0xfd, 0x6c, 0x66, 0xfa, 0x7f,
    0x1d, 0x05, 0xc1, 0x8e, 0x57, 0x29, 0x25, 0x4c, 0x4d, 0xaa, 0x0a, 0x43, 0x61, 0x83, 0x4a, 0x43
]

private func helperRandomBytes(_ ctx: UnsafeMutableRawPointer?,
                               _ buffer: UnsafeMutablePointer<UInt8>?,
                               _ length: Int) -> Int32 {
    if let buffer { arc4random_buf(buffer, length) }
    return 0
}

// Swap source and destination so the packet is delivered back to this
// device as if it came from 10.7.0.1, like em_proxy.  Trim WireGuard's
// 16-byte-multiple padding to the IPv4 total length first.  Swapping
// (rather than rewriting) keeps IPv4 and TCP/UDP checksums valid.
private func helperReflectPacket(_ packet: UnsafeMutablePointer<UInt8>,
                                 _ lengthPtr: UnsafeMutablePointer<Int>) -> Bool {
    let length = lengthPtr.pointee
    if length < 20 || (packet[0] >> 4) != 4 { return false }
    let headerLength = Int(packet[0] & 0x0F) * 4
    if headerLength < 20 || headerLength > length { return false }
    let totalLength = (Int(packet[2]) << 8) | Int(packet[3])
    if totalLength < headerLength || totalLength > length { return false }
    var source: UInt32 = 0
    var destination: UInt32 = 0
    memcpy(&source, packet + 12, 4)
    memcpy(&destination, packet + 16, 4)
    memcpy(packet + 12, &destination, 4)
    memcpy(packet + 16, &source, 4)
    lengthPtr.pointee = totalLength
    return true
}

// The responder must stop when the helper request completes.  The
// system keeps this extension process warm afterwards, so a responder
// thread that runs forever keeps UDP 51820 bound and the host then
// reports its own helper as another app holding the port.
private let helperResponderLock = NSLock()
private var helperResponderRunning = false
private var helperResponderStop = false
private var helperResponderExited: DispatchSemaphore?

// The socket is created and bound synchronously in
// AmethystStartHelperLoopbackResponder, before prepareDevice/enableJIT
// touch 10.7.0.1.  Starting it async raced the first connection: on a
// slower device the SYN entered the tunnel before anything listened on
// 51820 and Prepare timed out even though WireGuard showed Connected.
private func helperResponderThread(_ fd: Int32) {
    autoreleasepool {
        let responder = UnsafeMutableRawPointer.allocate(
            byteCount: wgResponderStorageSize, alignment: 16)
        responder.initializeMemory(as: UInt8.self, repeating: 0,
                                   count: wgResponderStorageSize)
        defer { responder.deallocate() }
        _ = wg_responder_init(responder, kResponderPrivateKey, kClientPublicKey,
                              helperRandomBytes, nil)
        var input = [UInt8](repeating: 0, count: 2048)
        var output = [UInt8](repeating: 0, count: 2048)
        var packet = [UInt8](repeating: 0, count: 2048)
        var reflected = 0
        while !helperResponderStop {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 200)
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
            if source.sin_addr.s_addr != UInt32(0x7F000001).bigEndian { continue } // INADDR_LOOPBACK
            var outputLength = 0
            var packetLength = 0
            var event: Int32 = WG_EVENT_DROP
            let result = input.withUnsafeMutableBufferPointer { inputBuffer in
                output.withUnsafeMutableBufferPointer { outputBuffer in
                    packet.withUnsafeMutableBufferPointer { packetBuffer in
                        wg_responder_process_datagram(
                            responder, inputBuffer.baseAddress!, received,
                            outputBuffer.baseAddress!, outputBuffer.count,
                            &outputLength,
                            packetBuffer.baseAddress!, packetBuffer.count,
                            &packetLength, &event)
                    }
                }
            }
            if result != WG_OK { continue }
            if event == WG_EVENT_HANDSHAKE {
                NSLog("[LoopbackVPN] helper handshake datagram (%zu bytes)",
                      UInt(outputLength))
                if outputLength > 0 {
                    _ = output.withUnsafeMutableBufferPointer { buffer in
                        withUnsafeMutablePointer(to: &source) { sourcePointer in
                            sourcePointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(fd, buffer.baseAddress!, outputLength, 0,
                                       $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            } else if event == WG_EVENT_DATA {
                let reflectedOK = packet.withUnsafeMutableBufferPointer { buffer in
                    helperReflectPacket(buffer.baseAddress!, &packetLength)
                }
                if !reflectedOK { continue }
                reflected += 1
                if reflected <= 60 {
                    NSLog("[LoopbackVPN] helper reflect #%ld %zu bytes",
                          reflected, UInt(packetLength))
                }
                var replyLength = 0
                let encryptResult = packet.withUnsafeMutableBufferPointer { packetBuffer in
                    output.withUnsafeMutableBufferPointer { outputBuffer in
                        wg_responder_encrypt_packet(
                            responder, packetBuffer.baseAddress!, packetLength,
                            outputBuffer.baseAddress!, outputBuffer.count,
                            &replyLength)
                    }
                }
                if encryptResult == WG_OK && replyLength > 0 {
                    _ = output.withUnsafeMutableBufferPointer { buffer in
                        withUnsafeMutablePointer(to: &source) { sourcePointer in
                            sourcePointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(fd, buffer.baseAddress!, replyLength, 0,
                                       $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }
        }
        close(fd)
        helperResponderLock.lock()
        helperResponderRunning = false
        let exited = helperResponderExited
        helperResponderLock.unlock()
        NSLog("[LoopbackVPN] helper responder stopped, port 51820 released")
        exited?.signal()
    }
}

// Returns 0 once the responder is bound and listening, or the errno
// that prevented binding (EADDRINUSE when another loopback app holds
// the port) so the caller can fail with a clear message instead of a
// silent tunnel timeout.
@_cdecl("AmethystStartHelperLoopbackResponder")
func amethystStartHelperLoopbackResponder() -> Int32 {
    helperResponderLock.lock()
    if helperResponderRunning {
        helperResponderLock.unlock()
        return 0
    }
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    if fd < 0 {
        let error = errno
        NSLog("[LoopbackVPN] helper responder socket failed (%@)",
              String(cString: strerror(error)))
        helperResponderLock.unlock()
        return error
    }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(51820).bigEndian
    address.sin_addr.s_addr = UInt32(0x7F000001).bigEndian // INADDR_LOOPBACK
    // The host stops its responder before this request, but its socket
    // can take a moment to release.  Retry briefly before giving up.
    var error: Int32 = 0
    for _ in 0..<20 {
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindResult == 0 {
            error = 0
            break
        }
        error = errno
        if error != EADDRINUSE { break }
        usleep(100 * 1000)
    }
    if error != 0 {
        NSLog("[LoopbackVPN] helper responder could not bind 51820 (%@)",
              String(cString: strerror(error)))
        close(fd)
        helperResponderLock.unlock()
        return error
    }
    var bufferSize: Int32 = 4 << 20
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufferSize,
               socklen_t(MemoryLayout<Int32>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufferSize,
               socklen_t(MemoryLayout<Int32>.size))
    NSLog("[LoopbackVPN] helper responder listening on 127.0.0.1:51820")
    helperResponderRunning = true
    helperResponderStop = false
    helperResponderExited = DispatchSemaphore(value: 0)
    helperResponderLock.unlock()
    DispatchQueue.global(qos: .userInitiated).async {
        helperResponderThread(fd)
    }
    return 0
}

// Stop the responder and wait until the socket is closed, so the host
// can bind 51820 again for status detection.  A later request starts a
// fresh responder with AmethystStartHelperLoopbackResponder.
@_cdecl("AmethystStopHelperLoopbackResponder")
func amethystStopHelperLoopbackResponder() {
    helperResponderLock.lock()
    if !helperResponderRunning {
        helperResponderLock.unlock()
        return
    }
    helperResponderStop = true
    let exited = helperResponderExited
    helperResponderLock.unlock()
    _ = exited?.wait(timeout: .now() + 2)
}
