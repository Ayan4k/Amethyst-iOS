//
//  AmethystPairing.swift
//  AmethystPairing framework
//
//  Swift conversion of AmethystPairing.m (main @ 83c3d0d).
//  Same behaviour, strings and @objc names (AmethystPairingService,
//  AmethystPairingSession, startWithProgress:completion:, cancel);
//  the Objective-C header AmethystPairing.h is replaced by the
//  protocol below. The idevice FFI stays a static C library
//  (libidevice_ffi.a); its header is not in the repo (the build script
//  downloads it), so the six functions used are declared with
//  @_silgen_name, with signatures taken from the original call sites.
//  Protocol errors and payloads are never logged.
//

import AVFoundation
import Darwin
import Foundation
import UIKit
import UserNotifications

// Loaded only by supported iOS device builds. The host does not link this
// framework, so other targets and older iOS versions keep their current setup.
// (Same @objc protocol as Natives/jit/BuiltinJIT.swift in the host binary.)
@objc(AmethystPairingSession)
protocol AmethystPairingSession {
    @objc(startWithProgress:completion:)
    func start(withProgress progress: @escaping (String, String) -> Void,
               completion: @escaping (Data?, Error?) -> Void)
    @objc(cancel)
    func cancel()
}

// MARK: - idevice FFI (idevice.h, stays C)

private typealias IdeviceFfiError = UnsafeMutableRawPointer
private typealias PairableHostHandle = UnsafeMutableRawPointer
private typealias RpPairingFileHandle = UnsafeMutableRawPointer

@_silgen_name("pairable_host_prepare")
private func pairable_host_prepare(
    _ hostname: UnsafePointer<CChar>?,
    _ model: UnsafePointer<CChar>?,
    _ flag: Bool,
    _ host: UnsafeMutablePointer<PairableHostHandle?>?,
    _ serviceID: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
    _ txtBytes: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
    _ txtLength: UnsafeMutablePointer<UInt>?,
    _ reserved: UnsafeMutableRawPointer?) -> IdeviceFfiError?

@_silgen_name("pairable_host_accept_fd")
private func pairable_host_accept_fd(
    _ host: PairableHostHandle?,
    _ fd: Int32,
    _ pinCallback: (@convention(c) (UnsafePointer<CChar>?,
                                     UnsafeMutableRawPointer?) -> Void)?,
    _ context: UnsafeMutableRawPointer?,
    _ reserved: UnsafeMutableRawPointer?,
    _ record: UnsafeMutablePointer<RpPairingFileHandle?>?) -> IdeviceFfiError?

@_silgen_name("rp_pairing_file_to_bytes")
private func rp_pairing_file_to_bytes(
    _ record: RpPairingFileHandle?,
    _ bytes: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
    _ length: UnsafeMutablePointer<UInt>?) -> IdeviceFfiError?

@_silgen_name("idevice_error_free")
private func idevice_error_free(_ error: IdeviceFfiError?)

@_silgen_name("rp_pairing_file_free")
private func rp_pairing_file_free(_ record: RpPairingFileHandle?)

@_silgen_name("pairable_host_free")
private func pairable_host_free(_ host: PairableHostHandle?)

@_silgen_name("idevice_string_free")
private func idevice_string_free(_ string: UnsafeMutablePointer<CChar>?)

@_silgen_name("idevice_data_free")
private func idevice_data_free(_ bytes: UnsafeMutablePointer<UInt8>?,
                               _ length: UInt)

private let PINNotification = "amethyst.pairing.pin"

private func pairingError(_ key: String) -> NSError {
    NSError(domain: "AmethystPairing", code: 1,
            userInfo: [NSLocalizedDescriptionKey: NSLocalizedString(key, comment: "")])
}

private func consumeError(_ error: IdeviceFfiError?) -> NSError? {
    guard let error else { return nil }
    // Do not log protocol errors or include protocol payloads in the UI.
    idevice_error_free(error)
    return pairingError("jit.pairing.error.handshake")
}

private func pairingPIN(_ pin: UnsafePointer<CChar>?,
                        _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    // Unretained, like the original __bridge cast: the session is kept
    // alive by the host's pairingSession and the pairing worker.
    let session = Unmanaged<AmethystPairingService>
        .fromOpaque(context).takeUnretainedValue()
    let value = pin.map { String(cString: $0) }
    guard let value, !value.isEmpty else { return }
    DispatchQueue.main.async {
        if session.isCancelled { return }
        guard let progress = session.progress else { return }
        progress("pin", value)
        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString("jit.pairing.pin.title", comment: "")
        content.body = String(
            format: NSLocalizedString("jit.pairing.pin.body", comment: ""), value)
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: PINNotification,
                                  content: content, trigger: nil)) { error in
            if error != nil {
                DispatchQueue.main.async {
                    session.stopWithError(pairingError("jit.pairing.error.notifications"))
                }
            }
        }
    }
}

@objc(AmethystPairingService)
final class AmethystPairingService: NSObject, AmethystPairingSession,
                                    NetServiceDelegate {
    private var listener: Int32 = -1
    private var connection: Int32 = -1
    private var cancelled = false
    private var finished = false
    // Replaces @synchronized(self) in the original.
    private let lock = NSLock()

    private let hostname: String
    fileprivate var progress: ((String, String) -> Void)?
    private var completion: ((Data?, Error?) -> Void)?
    private var service: NetService?
    private var terminalError: Error?
    private var audio: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var oldCategory: AVAudioSession.Category?
    private var oldMode: AVAudioSession.Mode?
    private var oldOptions: AVAudioSession.CategoryOptions = []
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    override init() {
        hostname = String(format: "Amethyst-%06u", arc4random_uniform(1000000))
        super.init()
    }

    fileprivate var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    @objc(startWithProgress:completion:)
    func start(withProgress progress: @escaping (String, String) -> Void,
               completion: @escaping (Data?, Error?) -> Void) {
        assert(Thread.isMainThread, "Pairing starts on the main thread")
        self.progress = progress
        self.completion = completion
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound]) { granted, error in
            DispatchQueue.main.async { [self] in
                if isCancelled {
                    finish(nil, error: terminalError)
                    return
                }
                if !granted || error != nil {
                    finish(nil, error: pairingError("jit.pairing.error.notifications"))
                    return
                }
                do {
                    try startKeepAlive()
                } catch {
                    finish(nil, error: pairingError("jit.pairing.error.background"))
                    return
                }
                backgroundTask = UIApplication.shared.beginBackgroundTask(
                    withName: "Amethyst pairing") { [self] in
                    // Background audio owns the longer pairing session. Release
                    // this finite transition task as soon as the system asks.
                    endBackgroundTask()
                }
                // A pairing session is always bounded, including when Settings is open.
                DispatchQueue.main.asyncAfter(deadline: .now() + 180) { [self] in
                    if !finished {
                        stopWithError(pairingError("jit.pairing.error.timeout"))
                    }
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in pair() }
            }
        }
    }

    private func startKeepAlive() throws {
        let session = AVAudioSession.sharedInstance()
        oldCategory = session.category
        oldMode = session.mode
        oldOptions = session.categoryOptions
        try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
        try session.setActive(true)
        let audio = AVAudioEngine()
        let player = AVAudioPlayerNode()
        self.audio = audio
        self.player = player
        audio.attach(player)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        audio.connect(player, to: audio.mainMixerNode, format: format)
        let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
        silence.frameLength = 44100
        if let channel = silence.floatChannelData?.pointee {
            memset(channel, 0, 44100 * MemoryLayout<Float>.size)
        }
        player.scheduleBuffer(silence, at: nil, options: .loops,
                              completionHandler: nil)
        try audio.start()
        player.play()
    }

    private func pair() {
        autoreleasepool {
            var host: PairableHostHandle?
            var record: RpPairingFileHandle?
            var serviceID: UnsafeMutablePointer<CChar>?
            var txtBytes: UnsafeMutablePointer<UInt8>?
            var recordBytes: UnsafeMutablePointer<UInt8>?
            var txtLength: UInt = 0
            var recordLength: UInt = 0
            var error: NSError?
            var data: Data?

            // The original's do { ... } while (0) with break on failure.
            pairAttempt: do {
                error = consumeError(pairable_host_prepare(
                    hostname, "Mac17,7", false,
                    &host, &serviceID, &txtBytes, &txtLength, nil))
                if error != nil { break pairAttempt }
                guard let host, let serviceID, let txtBytes,
                      txtLength <= 64 * 1024 else {
                    error = pairingError("jit.pairing.error.handshake")
                    break pairAttempt
                }
                let txt = try? PropertyListSerialization.propertyList(
                    from: Data(bytes: txtBytes, count: Int(txtLength)),
                    options: [], format: nil)
                guard let txt = txt as? [String: Any] else {
                    error = pairingError("jit.pairing.error.handshake")
                    break pairAttempt
                }
                var records: [String: Data] = [:]
                for (key, rawValue) in txt {
                    var value = rawValue
                    if let string = value as? String {
                        value = Data(string.utf8)
                    }
                    if let number = value as? NSNumber {
                        value = Data(number.stringValue.utf8)
                    }
                    if let data = value as? Data {
                        records[key] = data
                    }
                }
                let listenerFD = socket(AF_INET, SOCK_STREAM, 0)
                lock.lock()
                listener = listenerFD
                lock.unlock()
                if isCancelled { break pairAttempt }
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_addr.s_addr = 0 // INADDR_ANY
                var size = socklen_t(MemoryLayout<sockaddr_in>.size)
                // Same short-circuit order as the original.
                var setupFailed = listenerFD < 0
                if !setupFailed && fcntl(listenerFD, F_SETFL, O_NONBLOCK) != 0 {
                    setupFailed = true
                }
                if !setupFailed {
                    let bindResult = withUnsafePointer(to: &address) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            bind(listenerFD, $0, size)
                        }
                    }
                    setupFailed = bindResult != 0
                }
                if !setupFailed && listen(listenerFD, 1) != 0 {
                    setupFailed = true
                }
                if !setupFailed {
                    let nameResult = withUnsafeMutablePointer(to: &address) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            getsockname(listenerFD, $0, &size)
                        }
                    }
                    setupFailed = nameResult != 0
                }
                if setupFailed {
                    error = pairingError("jit.pairing.error.network")
                    break pairAttempt
                }
                let name = String(cString: serviceID)
                let port = Int32(UInt16(bigEndian: address.sin_port))
                DispatchQueue.main.sync { [self] in
                    if isCancelled { return }
                    let service = NetService(domain: "local.",
                                             type: "_remotepairing-pairable-host._tcp.",
                                             name: name, port: port)
                    self.service = service
                    service.delegate = self
                    service.setTXTRecord(NetService.data(fromTXTRecord: records))
                    service.publish()
                }
                var accepted: Int32 = -1
                while !isCancelled {
                    // Do not depend on shutdown waking accept on a listening socket.
                    var event = pollfd(fd: listenerFD, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&event, 1, 250)
                    if ready == 0 { continue }
                    if ready < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    if event.revents & Int16(POLLIN) == 0 { break }
                    accepted = accept(listenerFD, nil, nil)
                    if accepted < 0 {
                        if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                            continue
                        }
                        break
                    }
                    // Darwin may inherit O_NONBLOCK from the listening socket.
                    if fcntl(accepted, F_SETFL, 0) != 0 {
                        close(accepted)
                        accepted = -1
                        break
                    }
                    // Only this phone may pair. A nearby device cannot replace its record.
                    var peer = sockaddr_in()
                    var local = sockaddr_in()
                    var peerSize = socklen_t(MemoryLayout<sockaddr_in>.size)
                    var localSize = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let peerResult = withUnsafeMutablePointer(to: &peer) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            getpeername(accepted, $0, &peerSize)
                        }
                    }
                    let localResult: Int32 = peerResult == 0
                        ? withUnsafeMutablePointer(to: &local) { pointer in
                            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                getsockname(accepted, $0, &localSize)
                            }
                        }
                        : -1
                    let sameDevice = peerResult == 0 && localResult == 0 &&
                        peer.sin_family == sa_family_t(AF_INET) &&
                        peer.sin_addr.s_addr == local.sin_addr.s_addr
                    if sameDevice { break }
                    close(accepted)
                    accepted = -1
                }
                lock.lock()
                connection = accepted
                if cancelled && accepted >= 0 { shutdown(accepted, SHUT_RDWR) }
                lock.unlock()
                if isCancelled { break pairAttempt }
                if accepted < 0 {
                    error = pairingError("jit.pairing.error.network")
                    break pairAttempt
                }
                error = consumeError(pairable_host_accept_fd(
                    host, accepted, pairingPIN,
                    Unmanaged.passUnretained(self).toOpaque(), nil, &record))
                if error != nil || isCancelled { break pairAttempt }
                guard let record else {
                    error = pairingError("jit.pairing.error.handshake")
                    break pairAttempt
                }
                error = consumeError(rp_pairing_file_to_bytes(
                    record, &recordBytes, &recordLength))
                if error != nil { break pairAttempt }
                guard let recordBytes, recordLength != 0,
                      recordLength <= 2 * 1024 * 1024 else {
                    error = pairingError("jit.pairing.error.handshake")
                    break pairAttempt
                }
                data = Data(bytes: recordBytes, count: Int(recordLength))
            }

            lock.lock()
            if connection >= 0 { close(connection) }
            if listener >= 0 { close(listener) }
            connection = -1
            listener = -1
            lock.unlock()
            rp_pairing_file_free(record)
            pairable_host_free(host)
            idevice_string_free(serviceID)
            idevice_data_free(txtBytes, txtLength)
            idevice_data_free(recordBytes, recordLength)
            DispatchQueue.main.async { [self] in finish(data, error: error) }
        }
    }

    func netServiceDidPublish(_ sender: NetService) {
        if !finished && !isCancelled {
            progress?("waiting", hostname)
        }
    }

    func netService(_ sender: NetService,
                    didNotPublish errorDict: [String: NSNumber]) {
        stopWithError(pairingError("jit.pairing.error.network"))
    }

    fileprivate func stopWithError(_ error: Error) {
        lock.lock()
        if finished || cancelled {
            lock.unlock()
            return
        }
        cancelled = true
        terminalError = error
        // The worker owns each descriptor and closes it only after its FFI call
        // returns. shutdown also interrupts the descriptor duplicated by idevice.
        if listener >= 0 { shutdown(listener, SHUT_RDWR) }
        if connection >= 0 { shutdown(connection, SHUT_RDWR) }
        lock.unlock()
        service?.stop()
        player?.stop()
        audio?.stop()
    }

    @objc func cancel() {
        stopWithError(NSError(domain: NSCocoaErrorDomain,
                              code: NSUserCancelledError, userInfo: nil))
    }

    private func endBackgroundTask() {
        if backgroundTask == .invalid { return }
        let task = backgroundTask
        backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    private func finish(_ data: Data?, error: Error?) {
        if finished { return }
        finished = true
        var data = data
        var error = error
        if isCancelled {
            data = nil
            error = terminalError
        }
        if data == nil && error == nil {
            error = pairingError("jit.pairing.error.handshake")
        }
        service?.delegate = nil
        service?.stop()
        service = nil
        player?.stop()
        audio?.stop()
        if let oldCategory, let oldMode {
            try? AVAudioSession.sharedInstance().setActive(
                false, options: .notifyOthersOnDeactivation)
            try? AVAudioSession.sharedInstance().setCategory(
                oldCategory, mode: oldMode, options: oldOptions)
        }
        player = nil
        audio = nil
        endBackgroundTask()
        let notifications = UNUserNotificationCenter.current()
        notifications.removePendingNotificationRequests(
            withIdentifiers: [PINNotification])
        notifications.removeDeliveredNotifications(
            withIdentifiers: [PINNotification])
        let completion = self.completion
        self.completion = nil
        progress = nil
        completion?(data, error)
    }
}
