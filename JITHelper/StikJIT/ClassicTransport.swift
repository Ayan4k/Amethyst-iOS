// Amethyst Classic no-VPN transport. Licensed under MPL-2.0, same as
// the StikJIT sources this file is copied into (see
// scripts/build-stikjit-helper.sh: JITHelper/StikJIT/*.swift replaces
// and extends upstream Sources/, no build-script change needed).
//
// This is the Classic pairing path proven on device in LDProbe
// (runClassicImportExperiment + runJITPhase), moved into the StikJIT
// module so the JIT helper can try it before the loopback-VPN path:
//
//   mapped lo0 socket -> lockdownd:62078 (StartSession with the
//   Classic pairing record) -> answered heartbeat over TLS
//   (idevice_start_session + heartbeat_new, Marco/Polo thread) ->
//   StartService CoreDeviceProxy -> TLS wrap ->
//   core_device_proxy_create_tcp_adapter -> RSD handshake ->
//   remote_server + debug_proxy -> DDI installed check ->
//   universal script through the internal ScriptRunner.
//
// The RemotePairing/RSD route cannot do this without a VPN: the RSD
// service rejects a connection from the device to itself. The Classic
// lockdownd/CoreDeviceProxy route accepts the mapped lo0 socket, which
// is why no WireGuard/LocalDevVPN tunnel is needed here. The VPN path
// in the helper is untouched and remains the fallback for every
// failure that happens before the JIT script starts.
//
// C entry points are declared with @_silgen_name under
// AmethystClassic-prefixed Swift names, with signatures copied exactly
// from LDProbe's FFI declarations (which link against the same pinned
// libidevice_ffi.a). Declaring them here instead of relying on the
// idevice module's imported types keeps this file compiling regardless
// of how the C header's handle/error types are imported into Swift;
// the symbols and ABI are the ones LDProbe already proved on device.
// The Classic pairing record is a full trust credential: its contents
// are never logged, only passed to idevice_pairing_file_from_bytes.
import Darwin
import Foundation
@_implementationOnly import idevice

/// Failure of the Classic no-VPN transport. `scriptStarted` separates
/// the two cases the helper must treat differently: before the JIT
/// script starts, falling back to the VPN path is safe; once the
/// script may have attached the debugger, a VPN retry could double
/// attach, so the helper must surface the error instead.
public struct AmethystClassicNoVPNError: LocalizedError {
    public let message: String
    public let scriptStarted: Bool

    public init(message: String, scriptStarted: Bool) {
        self.message = message
        self.scriptStarted = scriptStarted
    }

    public var errorDescription: String? { message }
}

public extension StikJIT {
    /// Classic no-VPN equivalent of prepareDevice: brings up the whole
    /// Classic tunnel (heartbeat, CoreDeviceProxy, adapter, RSD,
    /// remote server, debug proxy) and verifies the Developer Disk
    /// Image is already installed, then tears it down. If the DDI is
    /// not installed this throws before any script work so the caller
    /// can fall back to the VPN prepare path, which downloads and
    /// mounts it. Throws AmethystClassicNoVPNError with
    /// scriptStarted == false on every failure.
    static func prepareClassicNoVPN(classicPairingData: Data,
                                    interfaceAddress: String,
                                    log: @escaping (String) -> Void) throws {
        let session = AmethystClassicSession(
            classicPairingData: classicPairingData,
            interfaceAddress: interfaceAddress, log: log)
        defer { session.teardown() }
        try session.connect()
        log("classic no-VPN prepare ready: heartbeat, CoreDeviceProxy tunnel, "
            + "RSD, DDI installed, debug proxy connected")
    }

    /// Classic no-VPN equivalent of enableJIT for an already-running
    /// target: same tunnel as prepareClassicNoVPN, then the ack-mode
    /// handshake and the universal script through ScriptRunner (the
    /// same runner the VPN path uses, so page blessing keeps the
    /// full-width JITMemory fix). Failures before ScriptRunner starts
    /// throw with scriptStarted == false and are safe to retry over
    /// the VPN; failures from the script itself throw with
    /// scriptStarted == true because the debugger may already be
    /// attached.
    static func enableClassicNoVPN(classicPairingData: Data,
                                   interfaceAddress: String,
                                   targetPID: Int32,
                                   scriptBase64: String,
                                   log: @escaping (String) -> Void) throws {
        let session = AmethystClassicSession(
            classicPairingData: classicPairingData,
            interfaceAddress: interfaceAddress, log: log)
        defer { session.teardown() }
        try session.connect()
        try session.runScript(targetPID: targetPID, scriptBase64: scriptBase64)
    }
}

// MARK: - idevice FFI (signatures copied from LDProbe, names prefixed)

private struct AmethystClassicFfiError {
    var code: Int32
    var subCode: Int32
    var message: UnsafePointer<CChar>?
}

@_silgen_name("idevice_error_free")
private func amethystClassicErrorFree(_ error: UnsafeMutablePointer<AmethystClassicFfiError>?)

/// Consumes an idevice error pointer; nil error means success.
private func amethystClassicErrorDescription(
    _ error: UnsafeMutablePointer<AmethystClassicFfiError>?) -> String? {
    guard let error else { return nil }
    let code = error.pointee.code
    let sub = error.pointee.subCode
    let message = error.pointee.message.map { String(cString: $0) } ?? ""
    amethystClassicErrorFree(error)
    return "code=\(code) sub=\(sub) \(message)"
}

@_silgen_name("idevice_from_fd")
private func amethystClassicIdeviceFromFD(_ fd: Int32, _ label: UnsafePointer<CChar>,
                                          _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("lockdownd_new")
private func amethystClassicLockdowndNew(_ socket: UnsafeMutableRawPointer,
                                         _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("lockdownd_start_session")
private func amethystClassicLockdowndStartSession(_ client: UnsafeMutableRawPointer,
                                                  _ pairingFile: UnsafeMutableRawPointer)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("lockdownd_start_service")
private func amethystClassicLockdowndStartService(_ client: UnsafeMutableRawPointer,
                                                  _ identifier: UnsafePointer<CChar>,
                                                  _ port: UnsafeMutablePointer<UInt16>,
                                                  _ ssl: UnsafeMutablePointer<Bool>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("idevice_pairing_file_from_bytes")
private func amethystClassicPairingFileFromBytes(_ data: UnsafePointer<UInt8>, _ size: Int,
                                                 _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("idevice_pairing_file_free")
private func amethystClassicPairingFileFree(_ pairingFile: UnsafeMutableRawPointer?)

@_silgen_name("lockdownd_client_free")
private func amethystClassicLockdowndClientFree(_ client: UnsafeMutableRawPointer?)

@_silgen_name("idevice_start_session")
private func amethystClassicIdeviceStartSession(_ socket: UnsafeMutableRawPointer,
                                                _ pairingFile: UnsafeMutableRawPointer,
                                                _ legacy: Bool)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("idevice_free")
private func amethystClassicIdeviceFree(_ socket: UnsafeMutableRawPointer?)

// heartbeat_new consumes an already-connected socket, so the mapped
// lo0 socket can be TLS-wrapped first with idevice_start_session and
// then handed to the heartbeat client (heartbeat_connect would dial
// plain TCP itself and cannot be used on-device).
@_silgen_name("heartbeat_new")
private func amethystClassicHeartbeatNew(_ socket: UnsafeMutableRawPointer,
                                         _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("heartbeat_get_marco")
private func amethystClassicHeartbeatGetMarco(_ client: UnsafeMutableRawPointer,
                                              _ interval: UInt64,
                                              _ newInterval: UnsafeMutablePointer<UInt64>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("heartbeat_send_polo")
private func amethystClassicHeartbeatSendPolo(_ client: UnsafeMutableRawPointer)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("heartbeat_client_free")
private func amethystClassicHeartbeatClientFree(_ client: UnsafeMutableRawPointer?)

@_silgen_name("core_device_proxy_new")
private func amethystClassicCoreDeviceProxyNew(_ socket: UnsafeMutableRawPointer,
                                               _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("core_device_proxy_get_server_rsd_port")
private func amethystClassicCoreDeviceProxyServerRSDPort(_ handle: UnsafeMutableRawPointer,
                                                         _ port: UnsafeMutablePointer<UInt16>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("core_device_proxy_create_tcp_adapter")
private func amethystClassicCoreDeviceProxyCreateTCPAdapter(_ handle: UnsafeMutableRawPointer,
                                                            _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("core_device_proxy_free")
private func amethystClassicCoreDeviceProxyFree(_ handle: UnsafeMutableRawPointer?)

@_silgen_name("adapter_connect")
private func amethystClassicAdapterConnect(_ adapter: UnsafeMutableRawPointer, _ port: UInt16,
                                           _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("adapter_free")
private func amethystClassicAdapterFree(_ handle: UnsafeMutableRawPointer?)

@_silgen_name("rsd_handshake_new")
private func amethystClassicRSDHandshakeNew(_ socket: UnsafeMutableRawPointer,
                                            _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("rsd_handshake_free")
private func amethystClassicRSDHandshakeFree(_ handle: UnsafeMutableRawPointer?)

@_silgen_name("remote_server_connect_rsd")
private func amethystClassicRemoteServerConnectRSD(_ adapter: UnsafeMutableRawPointer,
                                                   _ handshake: UnsafeMutableRawPointer,
                                                   _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("remote_server_free")
private func amethystClassicRemoteServerFree(_ handle: UnsafeMutableRawPointer?)

@_silgen_name("debug_proxy_connect_rsd")
private func amethystClassicDebugProxyConnectRSD(_ adapter: UnsafeMutableRawPointer,
                                                 _ handshake: UnsafeMutableRawPointer,
                                                 _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("debug_proxy_free")
private func amethystClassicDebugProxyFree(_ handle: UnsafeMutableRawPointer?)

@_silgen_name("cryptexd_installed_ddi")
private func amethystClassicCryptexdInstalledDDI(_ adapter: UnsafeMutableRawPointer,
                                                 _ handshake: UnsafeMutableRawPointer,
                                                 _ installed: UnsafeMutablePointer<UnsafeMutableRawPointer?>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("cryptexd_free_installed_cryptex")
private func amethystClassicCryptexdFreeInstalled(_ installed: UnsafeMutableRawPointer?)

@_silgen_name("debugserver_command_new")
private func amethystClassicDebugserverCommandNew(_ name: UnsafePointer<CChar>,
                                                  _ argv: UnsafeMutableRawPointer?,
                                                  _ argc: Int) -> UnsafeMutableRawPointer?

@_silgen_name("debugserver_command_free")
private func amethystClassicDebugserverCommandFree(_ handle: UnsafeMutableRawPointer?)

@_silgen_name("debug_proxy_send_command")
private func amethystClassicDebugProxySendCommand(_ handle: UnsafeMutableRawPointer,
                                                  _ command: UnsafeMutableRawPointer,
                                                  _ response: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("debug_proxy_send_ack")
private func amethystClassicDebugProxySendAck(_ handle: UnsafeMutableRawPointer)
    -> UnsafeMutablePointer<AmethystClassicFfiError>?

@_silgen_name("debug_proxy_set_ack_mode")
private func amethystClassicDebugProxySetAckMode(_ handle: UnsafeMutableRawPointer, _ enabled: Int32)

@_silgen_name("idevice_string_free")
private func amethystClassicIdeviceStringFree(_ string: UnsafeMutablePointer<CChar>?)

// MARK: - Session

private final class AmethystClassicSession {
    // com.apple.internal.devicecompute.CoreDeviceProxy, as in LDProbe.
    private static let coreDeviceProxyService =
        "com.apple.internal.devicecompute.CoreDeviceProxy"
    private static let heartbeatService = "com.apple.mobile.heartbeat"

    private let classicPairingData: Data
    private let interfaceAddress: String
    private let log: (String) -> Void
    private let logLock = NSLock()
    private let started = ProcessInfo.processInfo.systemUptime

    private var heartbeat: AmethystClassicHeartbeat?
    // Lockdownd client + pairing handle of the session that started
    // CoreDeviceProxy, retained for the tunnel's lifetime: closing
    // that client earlier can make the device drop the service.
    private var tunnelClient: UnsafeMutableRawPointer?
    private var tunnelPairing: UnsafeMutableRawPointer?
    private var adapter: UnsafeMutableRawPointer?
    private var handshake: UnsafeMutableRawPointer?
    private var remoteServer: UnsafeMutableRawPointer?
    private var debugProxy: UnsafeMutableRawPointer?

    init(classicPairingData: Data, interfaceAddress: String,
         log: @escaping (String) -> Void) {
        self.classicPairingData = classicPairingData
        self.interfaceAddress = interfaceAddress
        self.log = log
    }

    private func note(_ message: String) {
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        logLock.lock()
        log(String(format: "classic +%.2fs %@", elapsed, message))
        logLock.unlock()
    }

    private func failure(_ message: String) -> AmethystClassicNoVPNError {
        AmethystClassicNoVPNError(message: message, scriptStarted: false)
    }

    // MARK: Connect (everything before the script; safe to fall back)

    func connect() throws {
        guard !classicPairingData.isEmpty else {
            throw failure("Classic pairing record is empty.")
        }
        note("starting Classic no-VPN via \(interfaceAddress) "
             + "(pairing record \(classicPairingData.count) bytes, contents not logged)")

        // Answered heartbeat first: a CoreDeviceProxy service started
        // with no heartbeat connection open is closed at once, and an
        // opened-but-unanswered heartbeat only buys ~25 seconds.
        try startHeartbeat()

        // LDProbe's proven shape first (destination ::ffff:<en0 IP>),
        // then its other verified shape (destination ::ffff:0.0.0.0
        // with the source bound to the interface IP) if the first is
        // refused. The tap-relay diagnostic attempt is not ported.
        var proxy: UnsafeMutableRawPointer?
        var rsdPort: UInt16 = 0
        var attemptFailures: [String] = []
        for zeroDest in [false, true] {
            do {
                let attempt = try runTunnelAttempt(zeroDest: zeroDest)
                proxy = attempt.proxy
                rsdPort = attempt.rsdPort
                tunnelClient = attempt.client
                tunnelPairing = attempt.pairing
                break
            } catch let error as AmethystClassicNoVPNError {
                attemptFailures.append(error.message)
                note("CoreDeviceProxy attempt zeroDest=\(zeroDest) failed: \(error.message)")
            }
        }
        guard let proxy else {
            throw failure("Classic CoreDeviceProxy tunnel failed: "
                          + attemptFailures.joined(separator: "; "))
        }
        guard rsdPort != 0 else {
            amethystClassicCoreDeviceProxyFree(proxy)
            throw failure("Classic tunnel reported no server RSD port.")
        }
        note("CoreDeviceProxy tunnel established, server RSD port \(rsdPort); "
             + "heartbeat still answering")

        var adapterHandle: UnsafeMutableRawPointer?
        if let description = amethystClassicErrorDescription(
            amethystClassicCoreDeviceProxyCreateTCPAdapter(proxy, &adapterHandle)) {
            // On error the proxy handle is not consumed (LDProbe frees
            // it here); on success create_tcp_adapter consumes it and
            // it must never be touched again.
            amethystClassicCoreDeviceProxyFree(proxy)
            throw failure("core_device_proxy_create_tcp_adapter failed: \(description)")
        }
        guard let adapterHandle else {
            throw failure("core_device_proxy_create_tcp_adapter returned no handle.")
        }
        adapter = adapterHandle
        note("software TCP adapter ready")

        var stream: UnsafeMutableRawPointer?
        if let description = amethystClassicErrorDescription(
            amethystClassicAdapterConnect(adapterHandle, rsdPort, &stream)) {
            throw failure("adapter_connect to RSD port \(rsdPort) failed: \(description)")
        }
        guard let stream else {
            throw failure("adapter_connect returned no stream.")
        }
        var handshakeHandle: UnsafeMutableRawPointer?
        if let description = amethystClassicErrorDescription(
            amethystClassicRSDHandshakeNew(stream, &handshakeHandle)) {
            // rsd_handshake_new consumes the stream even on failure
            // (LDProbe does not free it on this path).
            throw failure("rsd_handshake_new failed: \(description)")
        }
        guard let handshakeHandle else {
            throw failure("rsd_handshake_new returned no handle.")
        }
        handshake = handshakeHandle
        note("RSD handshake ok over Classic tunnel")

        var remoteHandle: UnsafeMutableRawPointer?
        if let description = amethystClassicErrorDescription(
            amethystClassicRemoteServerConnectRSD(adapterHandle, handshakeHandle,
                                                  &remoteHandle)) {
            throw failure("remote_server_connect_rsd failed: \(description)")
        }
        remoteServer = remoteHandle

        var debugHandle: UnsafeMutableRawPointer?
        if let description = amethystClassicErrorDescription(
            amethystClassicDebugProxyConnectRSD(adapterHandle, handshakeHandle,
                                                &debugHandle)) {
            throw failure("debug_proxy_connect_rsd failed: \(description)")
        }
        guard let debugHandle else {
            throw failure("debug_proxy_connect_rsd returned no handle.")
        }
        debugProxy = debugHandle
        note("remote server + debug proxy connected over Classic tunnel")

        try checkDDIInstalled(adapter: adapterHandle, handshake: handshakeHandle)
    }

    /// DDI installed check only, never an install: if the image is
    /// missing, fail here (still before the script) so the VPN
    /// fallback prepare/enable path downloads and mounts it exactly as
    /// it does today. This is the cryptex check LDProbe proved; on a
    /// system where the DDI is not a cryptex this fails safe into the
    /// same fallback.
    private func checkDDIInstalled(adapter: UnsafeMutableRawPointer,
                                   handshake: UnsafeMutableRawPointer) throws {
        var installed: UnsafeMutableRawPointer?
        if let description = amethystClassicErrorDescription(
            amethystClassicCryptexdInstalledDDI(adapter, handshake, &installed)) {
            throw failure("cryptexd_installed_ddi failed: \(description)")
        }
        guard let installed else {
            throw failure("Developer Disk Image is not installed; "
                          + "the VPN fallback will download and mount it.")
        }
        amethystClassicCryptexdFreeInstalled(installed)
        note("Developer Disk Image already installed")
    }

    // MARK: Script (attach boundary)

    func runScript(targetPID: Int32, scriptBase64: String) throws {
        guard let debugProxy else {
            throw failure("Classic debug proxy is not connected.")
        }
        // StikJIT JITSession order, as in LDProbe runJITPhase:
        // send_ack, QStartNoAckMode, ack mode off, then the script.
        // No attach has happened yet, so a failure here is still safe
        // to retry over the VPN.
        if let description = amethystClassicErrorDescription(
            amethystClassicDebugProxySendAck(debugProxy)) {
            note("debug_proxy_send_ack failed (continuing): \(description)")
        }
        let ackResponse = sendDebugCommand("QStartNoAckMode", debugProxy: debugProxy)
        note("QStartNoAckMode response: \(ackResponse ?? "no response")")
        amethystClassicDebugProxySetAckMode(debugProxy, 0)

        note("running universal JIT script against pid \(targetPID) over Classic "
             + "no-VPN; past this point there is no VPN retry")
        do {
            // ScriptRunner is internal to this module; the debug proxy
            // handle it expects is the same pointer as an OpaquePointer.
            try ScriptRunner(targetPID: targetPID,
                             debugProxy: OpaquePointer(debugProxy),
                             script: .customBase64(scriptBase64),
                             progress: { [weak self] message in
                                 self?.note("script: \(message)")
                             }).run()
        } catch {
            throw AmethystClassicNoVPNError(
                message: "Classic no-VPN JIT script failed after it started "
                    + "(debugger may already be attached, not retrying over VPN): "
                    + error.localizedDescription,
                scriptStarted: true)
        }
        note("universal JIT script finished over Classic no-VPN (detached)")
    }

    private func sendDebugCommand(_ command: String,
                                  debugProxy: UnsafeMutableRawPointer) -> String? {
        guard let handle = command.withCString({
            amethystClassicDebugserverCommandNew($0, nil, 0)
        }) else {
            note("debugserver_command_new failed for \(command)")
            return nil
        }
        defer { amethystClassicDebugserverCommandFree(handle) }
        var response: UnsafeMutablePointer<CChar>?
        if let description = amethystClassicErrorDescription(
            amethystClassicDebugProxySendCommand(debugProxy, handle, &response)) {
            note("send_command \(command) failed: \(description)")
            if let response { amethystClassicIdeviceStringFree(response) }
            return nil
        }
        guard let response else { return "" }
        defer { amethystClassicIdeviceStringFree(response) }
        return String(cString: response)
    }

    // MARK: Teardown

    /// Reverse order of connect(): debug proxy, remote server,
    /// handshake and adapter first, then the heartbeat, and only then
    /// the lockdownd session that started CoreDeviceProxy. Idempotent
    /// and safe after a partial connect().
    func teardown() {
        if let debugProxy {
            amethystClassicDebugProxyFree(debugProxy)
            self.debugProxy = nil
        }
        if let remoteServer {
            amethystClassicRemoteServerFree(remoteServer)
            self.remoteServer = nil
        }
        if let handshake {
            amethystClassicRSDHandshakeFree(handshake)
            self.handshake = nil
        }
        if let adapter {
            amethystClassicAdapterFree(adapter)
            self.adapter = nil
        }
        stopHeartbeat()
        if let tunnelClient {
            amethystClassicLockdowndClientFree(tunnelClient)
            self.tunnelClient = nil
        }
        if let tunnelPairing {
            amethystClassicPairingFileFree(tunnelPairing)
            self.tunnelPairing = nil
        }
    }

    // MARK: Pairing / lockdownd helpers

    /// Fresh pairing-file handle per session: ownership of a handle
    /// passed to start_session is not documented as reusable, so no
    /// session ever shares one (LDProbe rule).
    private func freshPairingFile() throws -> UnsafeMutableRawPointer {
        var handle: UnsafeMutableRawPointer?
        let error = classicPairingData.withUnsafeBytes { buffer in
            amethystClassicPairingFileFromBytes(
                buffer.bindMemory(to: UInt8.self).baseAddress!,
                classicPairingData.count, &handle)
        }
        if let description = amethystClassicErrorDescription(error) {
            throw failure("Classic pairing record parse failed: \(description)")
        }
        guard let handle else {
            throw failure("Classic pairing record parse returned no handle.")
        }
        return handle
    }

    /// Mapped lo0 socket -> idevice handle, exactly LDProbe's
    /// LockdownConnection shape: dual-stack IPv6 socket, IPv4-mapped
    /// destination, IPV6_BOUND_IF=lo0. zeroDest uses the other proven
    /// shape: destination ::ffff:0.0.0.0 with the source bound to the
    /// interface IP, so the service sees peer 127.0.0.1.
    private func mappedIdevice(port: UInt16, label: String,
                               zeroDest: Bool = false) throws -> UnsafeMutableRawPointer {
        let fd = try connectMapped(port: port, label: label, zeroDest: zeroDest)
        let dupFD = dup(fd)
        guard dupFD >= 0 else {
            let reason = "dup errno=\(errno)"
            close(fd)
            throw failure("\(label) \(reason)")
        }
        var handle: UnsafeMutableRawPointer?
        if let description = amethystClassicErrorDescription(
            label.withCString { amethystClassicIdeviceFromFD(dupFD, $0, &handle) }) {
            close(dupFD)
            close(fd)
            throw failure("\(label) idevice_from_fd failed: \(description)")
        }
        close(fd)
        guard let handle else {
            throw failure("\(label) idevice_from_fd returned no handle.")
        }
        return handle
    }

    private func connectMapped(port: UInt16, label: String, zeroDest: Bool) throws -> Int32 {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { throw failure("\(label) socket errno=\(errno)") }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                   socklen_t(MemoryLayout<Int32>.size))
        var v6only: Int32 = 0
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only,
                   socklen_t(MemoryLayout<Int32>.size))
        var lo0 = if_nametoindex("lo0")
        if lo0 != 0 {
            setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &lo0,
                       socklen_t(MemoryLayout<UInt32>.size))
        }
        if zeroDest {
            var source = sockaddr_in6()
            source.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            source.sin6_family = sa_family_t(AF_INET6)
            source.sin6_port = 0
            let mappedSource = "::ffff:\(interfaceAddress)"
            if mappedSource.withCString({
                inet_pton(AF_INET6, $0, &source.sin6_addr)
            }) == 1 {
                let bindRC = withUnsafePointer(to: &source) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                    }
                }
                guard bindRC == 0 else {
                    let reason = "bind source errno=\(errno)"
                    close(fd)
                    throw failure("\(label) \(reason)")
                }
            }
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        let mapped = "::ffff:\(zeroDest ? "0.0.0.0" : interfaceAddress)"
        guard mapped.withCString({ inet_pton(AF_INET6, $0, &address.sin6_addr) }) == 1 else {
            close(fd)
            throw failure("\(label) bad destination \(mapped)")
        }
        let rc = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if rc != 0 {
            let connectError = errno
            guard connectError == EINPROGRESS || connectError == EWOULDBLOCK else {
                close(fd)
                throw failure("\(label) connect errno=\(connectError)")
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let polled = poll(&descriptor, 1, 3000)
            guard polled > 0 else {
                close(fd)
                throw failure("\(label) connect timeout")
            }
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length)
            guard socketError == 0 else {
                close(fd)
                throw failure("\(label) connect SO_ERROR=\(socketError)")
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        note("\(label) connected local=\(socketAddressName(fd, peer: false)) "
             + "peer=\(socketAddressName(fd, peer: true))")
        return fd
    }

    private func socketAddressName(_ fd: Int32, peer: Bool) -> String {
        var address = sockaddr_in6()
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let rc = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                peer ? getpeername(fd, $0, &length) : getsockname(fd, $0, &length)
            }
        }
        guard rc == 0 else { return "?" }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        var addr = address.sin6_addr
        guard inet_ntop(AF_INET6, &addr, &text, socklen_t(text.count)) != nil else {
            return "?"
        }
        return "[\(String(cString: text))]:\(UInt16(bigEndian: address.sin6_port))"
    }

    /// One authenticated lockdownd session. Caller owns client +
    /// pairing handle and must free both (client first).
    private func openSession(label: String, zeroDest: Bool = false)
        throws -> (client: UnsafeMutableRawPointer, pairing: UnsafeMutableRawPointer) {
        let pairing = try freshPairingFile()
        let socket: UnsafeMutableRawPointer
        do {
            socket = try mappedIdevice(port: 62078, label: "\(label)-lockdownd",
                                       zeroDest: zeroDest)
        } catch {
            amethystClassicPairingFileFree(pairing)
            throw error
        }
        var client: UnsafeMutableRawPointer?
        if let description = amethystClassicErrorDescription(
            amethystClassicLockdowndNew(socket, &client)) {
            // lockdownd_new consumes the socket even on failure
            // (LDProbe frees only the pairing handle here).
            amethystClassicPairingFileFree(pairing)
            throw failure("\(label) lockdownd_new failed: \(description)")
        }
        guard let client else {
            amethystClassicPairingFileFree(pairing)
            throw failure("\(label) lockdownd_new returned no client.")
        }
        if let description = amethystClassicErrorDescription(
            amethystClassicLockdowndStartSession(client, pairing)) {
            amethystClassicLockdowndClientFree(client)
            amethystClassicPairingFileFree(pairing)
            throw failure("\(label) lockdownd StartSession failed: \(description)")
        }
        note("\(label) lockdownd StartSession ok")
        return (client, pairing)
    }

    private func startService(client: UnsafeMutableRawPointer, name: String,
                              label: String) throws -> (port: UInt16, ssl: Bool) {
        var port: UInt16 = 0
        var ssl = false
        let error = name.withCString {
            amethystClassicLockdowndStartService(client, $0, &port, &ssl)
        }
        if let description = amethystClassicErrorDescription(error) {
            throw failure("\(label) StartService \(name) failed: \(description)")
        }
        note("\(label) StartService \(name) ok port=\(port) ssl=\(ssl)")
        return (port, ssl)
    }

    /// TLS-wraps a service socket when StartService said ssl=true,
    /// using the session's pairing record, legacy=false (LDProbe).
    private func wrapTLSIfNeeded(socket: UnsafeMutableRawPointer, ssl: Bool,
                                 pairing: UnsafeMutableRawPointer,
                                 label: String) throws {
        guard ssl else {
            note("\(label) ssl=false, no TLS wrap needed")
            return
        }
        if let description = amethystClassicErrorDescription(
            amethystClassicIdeviceStartSession(socket, pairing, false)) {
            amethystClassicIdeviceFree(socket)
            throw failure("\(label) TLS wrap (idevice_start_session) failed: \(description)")
        }
        note("\(label) TLS wrap ok")
    }

    // MARK: Heartbeat answered over TLS via heartbeat_new(socket)

    private func startHeartbeat() throws {
        let session = try openSession(label: "heartbeat")
        let hb = AmethystClassicHeartbeat()
        hb.lockdowndClient = session.client
        hb.pairing = session.pairing
        heartbeat = hb

        let service = try startService(client: session.client,
                                       name: Self.heartbeatService,
                                       label: "heartbeat")
        let socket = try mappedIdevice(port: service.port, label: "heartbeat")
        try wrapTLSIfNeeded(socket: socket, ssl: service.ssl,
                            pairing: session.pairing, label: "heartbeat")

        var client: UnsafeMutableRawPointer?
        if let description = amethystClassicErrorDescription(
            amethystClassicHeartbeatNew(socket, &client)) {
            // heartbeat_new consumes the socket even on failure; do
            // not free it again here.
            hb.recordError("new-failed")
            throw failure("heartbeat_new failed: \(description)")
        }
        guard let client else {
            hb.recordError("new-empty")
            throw failure("heartbeat_new returned no client.")
        }
        hb.client = client
        note("heartbeat_new ok; waiting for first Marco before CoreDeviceProxy")

        let thread = Thread { [weak self] in
            // Same loop shape as idevice's own heartbeat example:
            // get_marco(current), current = returned interval + 5
            // (capped), Polo. The cap only bounds how long teardown
            // may have to wait for a blocked get_marco to return.
            var waitInterval: UInt64 = 15
            while !hb.shouldStop {
                var newInterval: UInt64 = 0
                if let description = amethystClassicErrorDescription(
                    amethystClassicHeartbeatGetMarco(client, waitInterval, &newInterval)) {
                    if hb.shouldStop {
                        self?.note("heartbeat get_marco ended during stop: \(description)")
                    } else {
                        hb.recordError("marco-failed")
                        self?.note("heartbeat get_marco failed: \(description)")
                    }
                    break
                }
                let marcoNumber = hb.recordMarco(interval: newInterval)
                self?.note("heartbeat Marco #\(marcoNumber) interval=\(newInterval)")
                if let description = amethystClassicErrorDescription(
                    amethystClassicHeartbeatSendPolo(client)) {
                    hb.recordError("polo-failed")
                    self?.note("heartbeat Polo #\(marcoNumber) failed: \(description)")
                    break
                }
                let poloNumber = hb.recordPolo()
                self?.note("heartbeat Polo #\(poloNumber) sent")
                waitInterval = newInterval >= 10 ? 15 : newInterval + 5
            }
            let state = hb.snapshot()
            self?.note("heartbeat thread finished marco=\(state.marco) "
                       + "polo=\(state.polo) lastError=\(state.error)")
        }
        thread.name = "AmethystClassicHeartbeat"
        hb.thread = thread
        thread.start()

        // Confirm one full Marco/Polo exchange before starting
        // CoreDeviceProxy. The first get_marco waits up to 15 s,
        // matching idevice's example; allow scheduling slack beyond it.
        let deadline = ProcessInfo.processInfo.systemUptime + 20.0
        while ProcessInfo.processInfo.systemUptime < deadline {
            let state = hb.snapshot()
            if state.marco > 0 && state.polo > 0 {
                note("heartbeat first Marco/Polo confirmed marco=\(state.marco) "
                     + "polo=\(state.polo) interval=\(state.interval)")
                return
            }
            if state.error != "none" {
                throw failure("heartbeat first exchange failed marco=\(state.marco) "
                              + "polo=\(state.polo) lastError=\(state.error)")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let state = hb.snapshot()
        throw failure("heartbeat no complete Marco/Polo within 20s "
                      + "marco=\(state.marco) polo=\(state.polo) "
                      + "lastError=\(state.error)")
    }

    private func stopHeartbeat() {
        guard let hb = heartbeat else { return }
        heartbeat = nil
        hb.requestStop()
        if let thread = hb.thread, !thread.isFinished {
            note("heartbeat stop requested; waiting for blocked get_marco "
                 + "to return before freeing the client")
            let deadline = ProcessInfo.processInfo.systemUptime + 20.0
            while !thread.isFinished
                    && ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if !thread.isFinished {
                // Never free a handle another thread is inside. The
                // helper process stays warm between requests, so
                // leaking these handles is safer than a use-after-free
                // crash; the thread exits on its next Marco/timeout
                // and nothing touches the handles afterwards.
                let state = hb.snapshot()
                note("heartbeat thread still blocked after 20s; leaving "
                     + "heartbeat handles allocated marco=\(state.marco) "
                     + "polo=\(state.polo) lastError=\(state.error)")
                return
            }
        }
        if let client = hb.client { amethystClassicHeartbeatClientFree(client) }
        if let client = hb.lockdowndClient { amethystClassicLockdowndClientFree(client) }
        if let pairing = hb.pairing { amethystClassicPairingFileFree(pairing) }
        let state = hb.snapshot()
        note("heartbeat stopped marco=\(state.marco) polo=\(state.polo) "
             + "interval=\(state.interval) lastError=\(state.error)")
    }

    // MARK: One CoreDeviceProxy attempt

    /// Returns the proxy handle + RSD port + the session handles that
    /// must stay alive for the tunnel's lifetime. On failure every
    /// handle this attempt opened is freed before throwing.
    private func runTunnelAttempt(zeroDest: Bool) throws
        -> (proxy: UnsafeMutableRawPointer, rsdPort: UInt16,
            client: UnsafeMutableRawPointer, pairing: UnsafeMutableRawPointer) {
        let label = zeroDest ? "coreDeviceProxy-zero" : "coreDeviceProxy"
        note("\(label) attempt start")
        let session = try openSession(label: label, zeroDest: zeroDest)
        var keepSession = false
        defer {
            if !keepSession {
                amethystClassicLockdowndClientFree(session.client)
                amethystClassicPairingFileFree(session.pairing)
            }
        }
        let service = try startService(client: session.client,
                                       name: Self.coreDeviceProxyService,
                                       label: label)
        let tunnelSocket = try mappedIdevice(port: service.port, label: label,
                                             zeroDest: zeroDest)
        try wrapTLSIfNeeded(socket: tunnelSocket, ssl: service.ssl,
                            pairing: session.pairing, label: label)

        var candidate: UnsafeMutableRawPointer?
        if let description = amethystClassicErrorDescription(
            amethystClassicCoreDeviceProxyNew(tunnelSocket, &candidate)) {
            // core_device_proxy_new consumes the socket even on
            // failure (LDProbe does not free it on this path).
            throw failure("\(label) core_device_proxy_new failed: \(description)")
        }
        guard let candidate else {
            throw failure("\(label) core_device_proxy_new returned no handle.")
        }
        var rsdPort: UInt16 = 0
        if let description = amethystClassicErrorDescription(
            amethystClassicCoreDeviceProxyServerRSDPort(candidate, &rsdPort)) {
            note("\(label) server RSD port query failed: \(description)")
        }
        note("\(label) CDTunnel ok serverRSDPort=\(rsdPort)")
        keepSession = true
        return (candidate, rsdPort, session.client, session.pairing)
    }
}

/// Heartbeat state shared between the session and its Marco/Polo
/// thread. Only the heartbeat thread calls get_marco/send_polo; the
/// client handle is freed only after that thread has finished, never
/// while get_marco is blocked.
private final class AmethystClassicHeartbeat {
    var lockdowndClient: UnsafeMutableRawPointer?
    var pairing: UnsafeMutableRawPointer?
    var client: UnsafeMutableRawPointer?
    var thread: Thread?
    private var stopFlag = false
    private let lock = NSLock()
    private var marcoCount = 0
    private var poloCount = 0
    private var lastInterval: UInt64 = 0
    private var lastError = "none"

    func requestStop() {
        lock.lock(); stopFlag = true; lock.unlock()
    }
    var shouldStop: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopFlag
    }
    func snapshot() -> (marco: Int, polo: Int, interval: UInt64, error: String) {
        lock.lock(); defer { lock.unlock() }
        return (marcoCount, poloCount, lastInterval, lastError)
    }
    func recordMarco(interval: UInt64) -> Int {
        lock.lock(); defer { lock.unlock() }
        marcoCount += 1
        lastInterval = interval
        return marcoCount
    }
    func recordPolo() -> Int {
        lock.lock(); defer { lock.unlock() }
        poloCount += 1
        return poloCount
    }
    func recordError(_ error: String) {
        lock.lock(); defer { lock.unlock() }
        lastError = error
    }
}
