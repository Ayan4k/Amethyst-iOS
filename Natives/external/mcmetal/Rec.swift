// Rec.swift
// Swift port of rec.m (frame recording). Exported mcr_* symbols keep their
// C names/signatures via @_cdecl; see McMetalTypes.swift for the
// boundary/ownership rules. VideoToolbox/CoreMedia are still dlopen'd at
// the recorder's start and reached only through dlsym, exactly as before:
// without the recorder the process never loads them, so neither framework
// is imported (their types/constants are spelled out below). CoreVideo
// was linked and called directly in the original, and still is.
import Foundation
import Metal
import CoreVideo

private let REC_SLOTS_MAX = 16
private let SLOT_FREE: Int32 = 0
private let SLOT_GPU: Int32 = 1
private let SLOT_READY: Int32 = 2
private let SLOT_FAILED: Int32 = 3

// snprintf(err, errCap, ...) with the message already formatted.
private func recErr(_ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32, _ msg: String) {
    guard let err, errCap > 0 else { return }
    _ = msg.withCString { strlcpy(err, $0, Int(errCap)) }
}

private final class Rec {
    var ctx: Ctx
    var pso: MTLComputePipelineState
    var slots: [MTLBuffer?] = Array(repeating: nil, count: REC_SLOTS_MAX)
    var slotCount: Int32
    // the original's _Atomic state/frame arrays, guarded by one lock
    let lock = NSLock()
    var state: [Int32] = Array(repeating: SLOT_FREE, count: REC_SLOTS_MAX)
    var frame: [Int64] = Array(repeating: 0, count: REC_SLOTS_MAX)
    let ready = DispatchSemaphore(value: 0)
    var copy: MTLTexture?  // a readable copy, only if the frame's texture isn't shader-readable

    init(ctx: Ctx, pso: MTLComputePipelineState, slotCount: Int32) {
        self.ctx = ctx
        self.pso = pso
        self.slotCount = slotCount
    }
}

@_cdecl("mcr_new")
func mcr_new(_ ctxPtr: UnsafeMutableRawPointer?, _ source: UnsafePointer<CChar>?, _ slots: Int32,
             _ slotBytes: UInt64, _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> UnsafeMutableRawPointer? {
    let ctx: Ctx = mcObj(ctxPtr)!
    return autoreleasepool {
        if slots < 1 || slots > Int32(REC_SLOTS_MAX) {
            recErr(err, errCap, "slots \(slots) out of range")
            return nil
        }
        let o = MTLCompileOptions()
        o.languageVersion = .version3_1
        var lib: MTLLibrary?
        var eDesc: String?
        do {
            lib = try ctx.device.makeLibrary(source: String(cString: source!), options: o)
        } catch {
            eDesc = (error as NSError).description
        }
        guard let lib else {
            recErr(err, errCap, "rec.metal: \(eDesc ?? "?")")
            return nil
        }
        let fn = lib.makeFunction(name: "rec_yuv")
        var pso: MTLComputePipelineState?
        if let fn {
            do {
                pso = try ctx.device.makeComputePipelineState(function: fn)
            } catch {
                eDesc = (error as NSError).description
            }
        }
        guard let pso else {
            recErr(err, errCap, "rec_yuv: \(eDesc ?? "no function")")
            return nil
        }
        let r = Rec(ctx: ctx, pso: pso, slotCount: slots)
        for i in 0..<Int(slots) {
            r.slots[i] = ctx.device.makeBuffer(length: Int(slotBytes), options: .storageModeShared)
            if r.slots[i] == nil {
                recErr(err, errCap, "slot buffer of \(slotBytes) bytes failed")
                return nil
            }
            r.state[i] = SLOT_FREE
        }
        return mcPtr(r)
    }
}

// A free slot, now owned by the caller (the render thread), or -1 when every slot is on the GPU or with the writer.
@_cdecl("mcr_take")
func mcr_take(_ rPtr: UnsafeMutableRawPointer?) -> Int32 {
    let r: Rec = mcObj(rPtr)!
    r.lock.lock()
    defer { r.lock.unlock() }
    for i in 0..<Int(r.slotCount) {
        if r.state[i] == SLOT_FREE {
            r.state[i] = SLOT_GPU
            return Int32(i)
        }
    }
    return -1
}

// Hands a slot taken with mcr_take back without using it.
@_cdecl("mcr_untake")
func mcr_untake(_ rPtr: UnsafeMutableRawPointer?, _ slot: Int32) {
    let r: Rec = mcObj(rPtr)!
    r.lock.lock()
    r.state[Int(slot)] = SLOT_FREE
    r.lock.unlock()
}

// Encodes the conversion of src into slot (taken with mcr_take) at the end of the frame's command buffer. gridW x gridH:
// output blocks of 2 x 2. Returns 0, or -1 when nothing was encoded (the slot is free again).
@_cdecl("mcr_capture")
func mcr_capture(_ rPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
                 _ srcPtr: UnsafeMutableRawPointer?, _ slot: Int32, _ frame: Int64,
                 _ params: UnsafeRawPointer?, _ paramsLength: Int32,
                 _ gridW: Int32, _ gridH: Int32) -> Int32 {
    let r: Rec = mcObj(rPtr)!
    let enc: Enc = mcObj(encPtr)!
    let src: MTLTexture? = mcIdObj(srcPtr)
    guard let src, slot >= 0, slot < r.slotCount else { return -1 }
    autoreleasepool {
        let cb = mc_frame_cmd(enc)
        var t: MTLTexture? = src
        if !src.usage.contains(.shaderRead) {
            if r.copy == nil || r.copy!.width != src.width || r.copy!.height != src.height
                || r.copy!.pixelFormat != src.pixelFormat {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: src.pixelFormat,
                                                                 width: src.width, height: src.height, mipmapped: false)
                d.usage = .shaderRead
                d.storageMode = .private
                r.copy = r.ctx.device.makeTexture(descriptor: d)
            }
            if let copy = r.copy {
                let b = cb.makeBlitCommandEncoder()!
                b.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                       sourceSize: MTLSize(width: src.width, height: src.height, depth: 1),
                       to: copy, destinationSlice: 0, destinationLevel: 0,
                       destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                b.endEncoding()
            }
            t = r.copy
        }
        r.lock.lock()
        r.frame[Int(slot)] = frame
        r.lock.unlock()
        let ce = cb.makeComputeCommandEncoder()!
        ce.label = "mcopt rec"
        ce.setComputePipelineState(r.pso)
        ce.setTexture(t, index: 0)
        ce.setBuffer(r.slots[Int(slot)], offset: 0, index: 0)
        ce.setBytes(params!, length: Int(paramsLength), index: 1)
        ce.dispatchThreads(MTLSize(width: Int(gridW), height: Int(gridH), depth: 1),
                           threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        ce.endEncoding()
        let s = Int(slot)
        cb.addCompletedHandler { done in
            r.lock.lock()
            r.state[s] = done.status == .completed ? SLOT_READY : SLOT_FAILED
            r.lock.unlock()
            r.ready.signal()
        }
    }
    return 0
}

// Writer thread: waits up to timeoutMs for a slot to finish on the GPU. Returns the finished slot with the lowest frame
// (ready or failed; mcr_state tells which), -1 on timeout.
@_cdecl("mcr_wait")
func mcr_wait(_ rPtr: UnsafeMutableRawPointer?, _ timeoutMs: Int32) -> Int32 {
    let r: Rec = mcObj(rPtr)!
    if r.ready.wait(timeout: .now() + .milliseconds(Int(timeoutMs))) != .success { return -1 }
    var best: Int32 = -1
    var bestFrame: Int64 = 0
    r.lock.lock()
    for i in 0..<Int(r.slotCount) {
        let st = r.state[i]
        if st != SLOT_READY && st != SLOT_FAILED { continue }
        let f = r.frame[i]
        if best < 0 || f < bestFrame {
            best = Int32(i)
            bestFrame = f
        }
    }
    r.lock.unlock()
    return best
}

@_cdecl("mcr_state")
func mcr_state(_ rPtr: UnsafeMutableRawPointer?, _ slot: Int32) -> Int32 {
    let r: Rec = mcObj(rPtr)!
    r.lock.lock()
    defer { r.lock.unlock() }
    return r.state[Int(slot)]
}

@_cdecl("mcr_frame")
func mcr_frame(_ rPtr: UnsafeMutableRawPointer?, _ slot: Int32) -> Int64 {
    let r: Rec = mcObj(rPtr)!
    r.lock.lock()
    defer { r.lock.unlock() }
    return r.frame[Int(slot)]
}

@_cdecl("mcr_contents")
func mcr_contents(_ rPtr: UnsafeMutableRawPointer?, _ slot: Int32) -> UnsafeMutableRawPointer? {
    let r: Rec = mcObj(rPtr)!
    return r.slots[Int(slot)]!.contents()
}

// Writer thread: done with a finished slot.
@_cdecl("mcr_release")
func mcr_release(_ rPtr: UnsafeMutableRawPointer?, _ slot: Int32) {
    let r: Rec = mcObj(rPtr)!
    r.lock.lock()
    r.state[Int(slot)] = SLOT_FREE
    r.lock.unlock()
}

// Slots on the GPU or finished and not yet released (the writer drains to 0 before closing the file).
@_cdecl("mcr_busy")
func mcr_busy(_ rPtr: UnsafeMutableRawPointer?) -> Int32 {
    let r: Rec = mcObj(rPtr)!
    var n: Int32 = 0
    r.lock.lock()
    for i in 0..<Int(r.slotCount) { n += r.state[i] != SLOT_FREE ? 1 : 0 }
    r.lock.unlock()
    return n
}

// ---- in-process encoding (-Dmcopt.rec.codec=vt, the default) ----
// The kernel (rec_nv12_tex) writes each recorded frame into an IOSurface-backed NV12 pixel buffer from a pool, and
// VideoToolbox encodes that buffer in place: no copies, no raw frames through a pipe. A serial queue hands frames to the
// encoder in tick order (the last picture again for ticks without one, so the stream is constant 60 fps); the encoder's
// output (H.264, Annex B) goes through a pipe to ffmpeg, which only muxes it into the mp4 (-c copy). VideoToolbox and
// CoreMedia are opened here, at the recorder's start: without the recorder the process never loads them.

// The VideoToolbox/CoreMedia types used, spelled out so neither framework
// is linked (see above). CMTime's layout is CoreMedia's.
private typealias VTCompressionSessionRef = UnsafeMutableRawPointer
private typealias CMSampleBufferRef = UnsafeMutableRawPointer
private typealias CMBlockBufferRef = UnsafeMutableRawPointer
private typealias CMFormatDescriptionRef = UnsafeMutableRawPointer

private struct CMTime {
    var value: Int64
    var timescale: Int32
    var flags: UInt32
    var epoch: Int64
}

private let kCMVideoCodecType_H264: UInt32 = 0x61766331  // 'avc1'
private let kCMTimeFlags_Valid: UInt32 = 1
private let kVTEncodeInfo_FrameDropped: UInt32 = 2
private let kCMBlockBufferNoErr: Int32 = 0

private typealias VTOutputCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
                                                     Int32, UInt32, CMSampleBufferRef?) -> Void
private typealias VTCreateFn = @convention(c) (CFAllocator?, Int32, Int32, UInt32, CFDictionary?, CFDictionary?,
                                               CFAllocator?, VTOutputCallback?, UnsafeMutableRawPointer?,
                                               UnsafeMutablePointer<VTCompressionSessionRef?>?) -> Int32
private typealias VTSetFn = @convention(c) (VTCompressionSessionRef?, CFString?, CFTypeRef?) -> Int32
private typealias VTPrepareFn = @convention(c) (VTCompressionSessionRef?) -> Int32
// CMTime is a Swift struct, so it is not C-representable in a @convention(c) type. It is 24 bytes, and on arm64 a
// non-HFA composite larger than 16 bytes is passed indirectly, by pointer to a copy, so a raw pointer to the value
// occupies the same argument register and the calls below pass &pts / &noTime.
private typealias VTEncodeFn = @convention(c) (VTCompressionSessionRef?, CVPixelBuffer, UnsafeRawPointer,
                                               UnsafeRawPointer, CFDictionary?, UnsafeMutableRawPointer?,
                                               UnsafeMutablePointer<UInt32>?) -> Int32
private typealias VTCompleteFn = @convention(c) (VTCompressionSessionRef?, UnsafeRawPointer) -> Int32
private typealias VTInvalidateFn = @convention(c) (VTCompressionSessionRef?) -> Void
private typealias CMDataFn = @convention(c) (CMSampleBufferRef?) -> CMBlockBufferRef?
private typealias CMLengthFn = @convention(c) (CMBlockBufferRef?) -> Int
private typealias CMCopyFn = @convention(c) (CMBlockBufferRef?, Int, Int, UnsafeMutableRawPointer?) -> Int32
private typealias CMFormatFn = @convention(c) (CMSampleBufferRef?) -> CMFormatDescriptionRef?
private typealias CMParamsFn = @convention(c) (CMFormatDescriptionRef?, Int,
                                               UnsafeMutablePointer<UnsafePointer<UInt8>?>?,
                                               UnsafeMutablePointer<Int>?, UnsafeMutablePointer<Int>?,
                                               UnsafeMutablePointer<Int32>?) -> Int32
private typealias CMAttachmentsFn = @convention(c) (CMSampleBufferRef?, Bool) -> CFArray?

private var pVTCreate: VTCreateFn?
private var pVTSet: VTSetFn?
private var pVTPrepare: VTPrepareFn?
private var pVTEncode: VTEncodeFn?
private var pVTComplete: VTCompleteFn?
private var pVTInvalidate: VTInvalidateFn?
private var pCMData: CMDataFn?
private var pCMLength: CMLengthFn?
private var pCMCopy: CMCopyFn?
private var pCMFormat: CMFormatFn?
private var pCMParams: CMParamsFn?
private var pCMAttachments: CMAttachmentsFn?
private var kNotSync: CFString!
private var kRealTime: CFString!
private var kProfile: CFString!
private var kHigh: CFString!
private var kBitRate: CFString!
private var kFrameRate: CFString!
private var kKeyInterval: CFString!
private var kReorder: CFString!
private var kPrimaries: CFString!
private var kTransfer: CFString!
private var kMatrix: CFString!
private var kRequireHw: CFString!
private var kSpeed: CFString!

private var vtLoaded = false

private func vtLoad(_ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> Int32 {
    if vtLoaded { return 0 }
    let vt = dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox", RTLD_NOW | RTLD_LOCAL)
    let cm = dlopen("/System/Library/Frameworks/CoreMedia.framework/CoreMedia", RTLD_NOW | RTLD_LOCAL)
    if vt == nil || cm == nil {
        recErr(err, errCap, "can't open VideoToolbox/CoreMedia: \(String(cString: dlerror()!))")
        return -1
    }
    func fn<T>(_ lib: UnsafeMutableRawPointer?, _ name: String, _ type: T.Type) -> T? {
        guard let sym = dlsym(lib, name) else {
            recErr(err, errCap, "missing \(name)")
            return nil
        }
        return unsafeBitCast(sym, to: T.self)
    }
    func key(_ lib: UnsafeMutableRawPointer?, _ name: String) -> CFString? {
        guard let sym = dlsym(lib, name) else {
            recErr(err, errCap, "missing \(name)")
            return nil
        }
        return sym.assumingMemoryBound(to: CFString.self).pointee
    }
    guard let f1 = fn(vt, "VTCompressionSessionCreate", VTCreateFn.self) else { return -1 }
    pVTCreate = f1
    guard let f2 = fn(vt, "VTSessionSetProperty", VTSetFn.self) else { return -1 }
    pVTSet = f2
    guard let f3 = fn(vt, "VTCompressionSessionPrepareToEncodeFrames", VTPrepareFn.self) else { return -1 }
    pVTPrepare = f3
    guard let f4 = fn(vt, "VTCompressionSessionEncodeFrame", VTEncodeFn.self) else { return -1 }
    pVTEncode = f4
    guard let f5 = fn(vt, "VTCompressionSessionCompleteFrames", VTCompleteFn.self) else { return -1 }
    pVTComplete = f5
    guard let f6 = fn(vt, "VTCompressionSessionInvalidate", VTInvalidateFn.self) else { return -1 }
    pVTInvalidate = f6
    guard let f7 = fn(cm, "CMSampleBufferGetDataBuffer", CMDataFn.self) else { return -1 }
    pCMData = f7
    guard let f8 = fn(cm, "CMBlockBufferGetDataLength", CMLengthFn.self) else { return -1 }
    pCMLength = f8
    guard let f9 = fn(cm, "CMBlockBufferCopyDataBytes", CMCopyFn.self) else { return -1 }
    pCMCopy = f9
    guard let f10 = fn(cm, "CMSampleBufferGetFormatDescription", CMFormatFn.self) else { return -1 }
    pCMFormat = f10
    guard let f11 = fn(cm, "CMVideoFormatDescriptionGetH264ParameterSetAtIndex", CMParamsFn.self) else { return -1 }
    pCMParams = f11
    guard let f12 = fn(cm, "CMSampleBufferGetSampleAttachmentsArray", CMAttachmentsFn.self) else { return -1 }
    pCMAttachments = f12
    guard let k1 = key(cm, "kCMSampleAttachmentKey_NotSync") else { return -1 }
    kNotSync = k1
    guard let k2 = key(vt, "kVTCompressionPropertyKey_RealTime") else { return -1 }
    kRealTime = k2
    guard let k3 = key(vt, "kVTCompressionPropertyKey_ProfileLevel") else { return -1 }
    kProfile = k3
    guard let k4 = key(vt, "kVTProfileLevel_H264_High_AutoLevel") else { return -1 }
    kHigh = k4
    guard let k5 = key(vt, "kVTCompressionPropertyKey_AverageBitRate") else { return -1 }
    kBitRate = k5
    guard let k6 = key(vt, "kVTCompressionPropertyKey_ExpectedFrameRate") else { return -1 }
    kFrameRate = k6
    guard let k7 = key(vt, "kVTCompressionPropertyKey_MaxKeyFrameInterval") else { return -1 }
    kKeyInterval = k7
    guard let k8 = key(vt, "kVTCompressionPropertyKey_AllowFrameReordering") else { return -1 }
    kReorder = k8
    guard let k9 = key(vt, "kVTCompressionPropertyKey_ColorPrimaries") else { return -1 }
    kPrimaries = k9
    guard let k10 = key(vt, "kVTCompressionPropertyKey_TransferFunction") else { return -1 }
    kTransfer = k10
    guard let k11 = key(vt, "kVTCompressionPropertyKey_YCbCrMatrix") else { return -1 }
    kMatrix = k11
    guard let k12 = key(vt, "kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder") else { return -1 }
    kRequireHw = k12
    guard let k13 = key(vt, "kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality") else { return -1 }
    kSpeed = k13
    vtLoaded = true
    return 0
}

// fcntl is variadic in C, so Swift doesn't import it -- and declaring
// the symbol itself with a fixed signature would be an ABI mismatch
// on arm64 (variadic arguments go on the stack, fixed ones in
// registers), so the arg might never arrive. Call the non-variadic
// C wrapper instead (McMetalShims.c); it makes the variadic call.
@_silgen_name("mcmetal_fcntl_int")
private func c_fcntl(_ fd: Int32, _ cmd: Int32, _ arg: Int32) -> Int32

private final class RecVT {
    var ctx: Ctx
    var pso: MTLComputePipelineState
    var cache: CVMetalTextureCache?
    var pool: CVPixelBufferPool?
    var aux: CFDictionary?
    var vt: VTCompressionSessionRef?
    var w: Int32 = 0
    var h: Int32 = 0
    var timescale: Int32 = 0
    var perFrame: Int32 = 0
    var fd: Int32 = -1
    var ffmpeg: pid_t = 0
    var q: DispatchQueue!
    var last: CVPixelBuffer?  // the picture of tick lastFrame (repeated for ticks without one)
    var lastFrame: Int64 = -1
    // the original's _Atomic counters, guarded by one lock
    let lock = NSLock()
    var pending: Int32 = 0
    var encoded: Int64 = 0
    var repeated: Int64 = 0
    var failed: Int64 = 0
    var late: Int64 = 0
    var dropped: Int64 = 0
    var bytes: Int64 = 0
    var au: UnsafeMutablePointer<UInt8>?  // Annex B access unit (VideoToolbox's output thread only)
    var nal: UnsafeMutablePointer<UInt8>?  // the encoder's output (VideoToolbox's output thread only)
    var auCap = 0
    var nalCap = 0
    var auLen = 0
    var broken: Int32 = 0

    init(ctx: Ctx, pso: MTLComputePipelineState) {
        self.ctx = ctx
        self.pso = pso
    }

    func add(_ counter: ReferenceWritableKeyPath<RecVT, Int64>, _ n: Int64) {
        lock.lock()
        self[keyPath: counter] += n
        lock.unlock()
    }

    func addPending(_ n: Int32) {
        lock.lock()
        pending += n
        lock.unlock()
    }

    func pendingNow() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return pending
    }
}

private func auPut(_ v: RecVT, _ p: UnsafeRawPointer?, _ n: Int) {
    if v.auLen + n > v.auCap {
        v.auCap = (v.auLen + n) * 2
        v.au = realloc(v.au, v.auCap)?.assumingMemoryBound(to: UInt8.self)
    }
    _ = memcpy(v.au! + v.auLen, p, n)
    v.auLen += n
}

// VideoToolbox's output, one frame at a time in order: AVCC (length-prefixed NAL units) to Annex B (start codes, with the
// parameter sets in front of every keyframe), one write per frame into ffmpeg's pipe.
private func vtOutput(_ ref: UnsafeMutableRawPointer?, _ frameRef: UnsafeMutableRawPointer?,
                      _ status: Int32, _ flags: UInt32, _ sb: CMSampleBufferRef?) {
    let v: RecVT = Unmanaged.fromOpaque(ref!).takeUnretainedValue()
    _ = frameRef
    if status != 0 || sb == nil || (flags & kVTEncodeInfo_FrameDropped) != 0 {
        v.add(\.failed, 1)
        return
    }
    let start: [UInt8] = [0, 0, 0, 1]
    var key = 1
    if let att = pCMAttachments!(sb, false), CFArrayGetCount(att) > 0 {
        let d = Unmanaged<CFDictionary>.fromOpaque(CFArrayGetValueAtIndex(att, 0)!).takeUnretainedValue()
        var notSync: UnsafeRawPointer?
        if CFDictionaryGetValueIfPresent(d, Unmanaged.passUnretained(kNotSync).toOpaque(), &notSync),
           notSync == UnsafeRawPointer(Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()) {
            key = 0
        }
    }
    v.auLen = 0
    var nalLen: Int32 = 4
    if key != 0 {
        let fmt = pCMFormat!(sb)
        var count = 0
        if pCMParams!(fmt, 0, nil, nil, &count, &nalLen) == 0 {
            for i in 0..<count {
                var ps: UnsafePointer<UInt8>?
                var n = 0
                if pCMParams!(fmt, i, &ps, &n, nil, nil) == 0 {
                    start.withUnsafeBufferPointer { auPut(v, $0.baseAddress, 4) }
                    auPut(v, ps, n)
                }
            }
        }
    }
    let bb = pCMData!(sb)
    let len = bb != nil ? pCMLength!(bb) : 0
    if len > v.nalCap {
        v.nalCap = len * 2
        v.nal = realloc(v.nal, v.nalCap)?.assumingMemoryBound(to: UInt8.self)
    }
    if bb == nil || pCMCopy!(bb, 0, len, v.nal) != kCMBlockBufferNoErr {
        v.add(\.failed, 1)
        return
    }
    var at = 0
    while at + Int(nalLen) <= len {
        var n: UInt32 = 0
        for i in 0..<Int(nalLen) { n = n << 8 | UInt32(v.nal![at + i]) }
        at += Int(nalLen)
        if at + Int(n) > len { break }
        start.withUnsafeBufferPointer { auPut(v, $0.baseAddress, 4) }
        auPut(v, v.nal! + at, Int(n))
        at += Int(n)
    }
    var done = 0
    while v.broken == 0 && done < v.auLen {
        let w = write(v.fd, v.au! + done, v.auLen - done)
        if w > 0 {
            done += w
        } else if w < 0 && errno == EINTR {
            continue
        } else {
            v.broken = 1  // ffmpeg gone: count the frames, write nothing more
        }
    }
    v.add(\.bytes, Int64(v.auLen))
    v.add(\.encoded, 1)
}

private func cfSetInt(_ s: VTCompressionSessionRef?, _ k: CFString, _ value: Int64) {
    var value = value
    let n = CFNumberCreate(nil, .sInt64Type, &value)
    _ = pVTSet!(s, k, n)
}

// Opens the encoder and the muxer (ffmpeg -f h264 ... -c copy OUT, its messages into LOG). fps must be a whole number.
@_cdecl("mcr_vt_open")
func mcr_vt_open(_ ctxPtr: UnsafeMutableRawPointer?, _ source: UnsafePointer<CChar>?,
                 _ w: Int32, _ h: Int32, _ fps: Int32, _ bitrate: Int64, _ speed: Int32,
                 _ ffmpeg: UnsafePointer<CChar>?, _ out: UnsafePointer<CChar>?,
                 _ log: UnsafePointer<CChar>?, _ err: UnsafeMutablePointer<CChar>?,
                 _ errCap: Int32) -> UnsafeMutableRawPointer? {
    let ctx: Ctx = mcObj(ctxPtr)!
    return autoreleasepool {
        if vtLoad(err, errCap) != 0 { return nil }
        let o = MTLCompileOptions()
        o.languageVersion = .version3_1
        var lib: MTLLibrary?
        var eDesc: String?
        do {
            lib = try ctx.device.makeLibrary(source: String(cString: source!), options: o)
        } catch {
            eDesc = (error as NSError).description
        }
        let fn = lib?.makeFunction(name: "rec_nv12_tex")
        var pso: MTLComputePipelineState?
        if let fn {
            do {
                pso = try ctx.device.makeComputePipelineState(function: fn)
            } catch {
                eDesc = (error as NSError).description
            }
        }
        guard let pso else {
            recErr(err, errCap, "rec_nv12_tex: \(eDesc ?? "no function")")
            return nil
        }
        let v = RecVT(ctx: ctx, pso: pso)
        v.w = w
        v.h = h
        v.timescale = fps * 1000
        v.perFrame = 1000
        v.lastFrame = -1
        v.fd = -1
        if CVMetalTextureCacheCreate(nil, nil, ctx.device, nil, &v.cache) != kCVReturnSuccess {
            recErr(err, errCap, "CVMetalTextureCacheCreate failed")
            return nil
        }
        let pb: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferWidthKey as String: NSNumber(value: w),
            kCVPixelBufferHeightKey as String: NSNumber(value: h),
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: NSNumber(value: true),
        ]
        let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: NSNumber(value: 6)]
        if CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, pb as CFDictionary, &v.pool) != kCVReturnSuccess {
            recErr(err, errCap, "CVPixelBufferPoolCreate failed")
            return nil
        }
        // past this many buffers (on the GPU, with the encoder, the last picture) a tick is skipped instead of allocating more
        v.aux = [kCVPixelBufferPoolAllocationThresholdKey as String: NSNumber(value: 16)] as CFDictionary
        let spec: [String: Any] = [kRequireHw as String: NSNumber(value: true)]
        let st = pVTCreate!(nil, w, h, kCMVideoCodecType_H264, spec as CFDictionary, nil, nil,
                            vtOutput, Unmanaged.passUnretained(v).toOpaque(), &v.vt)
        if st != 0 {
            recErr(err, errCap, "VTCompressionSessionCreate: \(st)")
            return nil
        }
        _ = pVTSet!(v.vt, kRealTime, kCFBooleanTrue)
        _ = pVTSet!(v.vt, kProfile, kHigh)
        _ = pVTSet!(v.vt, kReorder, kCFBooleanFalse)
        cfSetInt(v.vt, kBitRate, bitrate)
        cfSetInt(v.vt, kFrameRate, Int64(fps))
        cfSetInt(v.vt, kKeyInterval, Int64(fps) * 2)
        _ = pVTSet!(v.vt, kPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        _ = pVTSet!(v.vt, kTransfer, kCVImageBufferTransferFunction_ITU_R_709_2)
        _ = pVTSet!(v.vt, kMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        if speed != 0 { _ = pVTSet!(v.vt, kSpeed, kCFBooleanTrue) }
        _ = pVTPrepare!(v.vt)
        // the muxer: Annex B in, mp4 out, nothing re-encoded
        var pipeFd: [Int32] = [0, 0]
        if pipe(&pipeFd) != 0 {
            recErr(err, errCap, "pipe: \(String(cString: strerror(errno)!))")
            return nil
        }
        _ = c_fcntl(pipeFd[1], F_SETNOSIGPIPE, 1)
        let rate = "\(fps)"
        // (a raw H.264 stream has no timestamps: frame n is at n / fps, no reordering)
        let setts = "setts=pts=N/(\(fps)*TB):dts=N/(\(fps)*TB)"
        let argvStrings = [String(cString: ffmpeg!), "-hide_banner", "-nostats", "-loglevel", "warning", "-y",
                           "-f", "h264", "-framerate", rate, "-i", "pipe:0", "-c:v", "copy",
                           "-bsf:v", setts,
                           "-movflags", "+faststart", String(cString: out!)]
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        argv.append(nil)
        var fa: posix_spawn_file_actions_t?
        _ = posix_spawn_file_actions_init(&fa)
        _ = posix_spawn_file_actions_adddup2(&fa, pipeFd[0], 0)
        _ = posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fa, 2, log, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        var sa: posix_spawnattr_t?
        _ = posix_spawnattr_init(&sa)
        _ = posix_spawnattr_setflags(&sa, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))  // only 0-2 go to the child
        // environ is not exposed to Swift unambiguously; read the C variable itself through dlsym.
        // RTLD_DEFAULT is (void *)-2 on Darwin and isn't imported into Swift.
        let environPtr = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "environ")?
            .assumingMemoryBound(to: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.self).pointee
        let rc = posix_spawn(&v.ffmpeg, ffmpeg, &fa, &sa, argv, environPtr.map { UnsafePointer($0) })
        _ = posix_spawn_file_actions_destroy(&fa)
        _ = posix_spawnattr_destroy(&sa)
        for arg in argv { free(arg) }
        _ = close(pipeFd[0])
        if rc != 0 {
            _ = close(pipeFd[1])
            recErr(err, errCap, "can't start \(String(cString: ffmpeg!)): \(String(cString: strerror(rc)!))")
            return nil
        }
        v.fd = pipeFd[1]
        v.q = DispatchQueue(label: "mcopt.rec.vt")
        return mcPtr(v)
    }
}

// (CMTime by hand: CMTimeMake and kCMTimeInvalid live in CoreMedia, which isn't linked)
private var noTime = CMTime(value: 0, timescale: 0, flags: 0, epoch: 0)  // var: passed by address (see VTEncodeFn)

private func vtEncode(_ v: RecVT, _ pb: CVPixelBuffer, _ frame: Int64) {
    var flags: UInt32 = 0
    var pts = CMTime(value: frame * Int64(v.perFrame), timescale: v.timescale,
                     flags: kCMTimeFlags_Valid, epoch: 0)
    if pVTEncode!(v.vt, pb, &pts, &noTime, nil, nil, &flags) != 0 { v.add(\.failed, 1) }
}

// Serial queue: frame `frame` is on its pixel buffer; ticks since the last frame get the last picture again.
private func vtSubmit(_ v: RecVT, _ pb: CVPixelBuffer, _ frame: Int64) {
    if frame <= v.lastFrame {
        v.add(\.late, 1)
        return
    }
    var k = v.lastFrame + 1
    while k < frame {
        vtEncode(v, v.last ?? pb, k)
        v.add(\.repeated, 1)
        k += 1
    }
    vtEncode(v, pb, frame)
    v.last = pb
    v.lastFrame = frame
}

// (the cache's textures are shader-read only unless asked: the kernel writes them)
private var writable: CFDictionary?

// Render thread: encodes tick `frame`'s conversion into a fresh pixel buffer at the end of the frame's command buffer.
// Returns 0; -2 when the pool is at its limit (skip this tick); -1 on failure.
@_cdecl("mcr_vt_capture")
func mcr_vt_capture(_ vPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
                    _ srcPtr: UnsafeMutableRawPointer?, _ frame: Int64,
                    _ params: UnsafeRawPointer?, _ paramsLength: Int32,
                    _ gridW: Int32, _ gridH: Int32) -> Int32 {
    let v: RecVT = mcObj(vPtr)!
    let enc: Enc = mcObj(encPtr)!
    let src: MTLTexture? = mcIdObj(srcPtr)
    guard let src, src.usage.contains(.shaderRead) else { return -1 }
    // the texture cache keeps each texture (and its pixel buffer, out of the pool) until flushed, even once released
    CVMetalTextureCacheFlush(v.cache!, 0)
    var pb: CVPixelBuffer?
    let cr = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, v.pool!, v.aux, &pb)
    if cr == kCVReturnWouldExceedAllocationThreshold || pb == nil {
        v.add(\.dropped, 1)
        return -2
    }
    CVBufferSetAttachment(pb!, kCVImageBufferColorPrimariesKey,
                          kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(pb!, kCVImageBufferTransferFunctionKey,
                          kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(pb!, kCVImageBufferYCbCrMatrixKey,
                          kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    var ty: CVMetalTexture?
    var tuv: CVMetalTexture?
    if writable == nil {
        writable = [kCVMetalTextureUsage as String:
                        NSNumber(value: MTLTextureUsage.shaderRead.rawValue | MTLTextureUsage.shaderWrite.rawValue)]
            as CFDictionary
    }
    _ = CVMetalTextureCacheCreateTextureFromImage(nil, v.cache!, pb!, writable, .r8Unorm,
                                              Int(v.w), Int(v.h), 0, &ty)
    _ = CVMetalTextureCacheCreateTextureFromImage(nil, v.cache!, pb!, writable, .rg8Unorm,
                                              Int(v.w) / 2, Int(v.h) / 2, 1, &tuv)
    let yt = ty != nil ? CVMetalTextureGetTexture(ty!) : nil
    let uvt = tuv != nil ? CVMetalTextureGetTexture(tuv!) : nil
    guard let yt, let uvt, yt.usage.contains(.shaderWrite), uvt.usage.contains(.shaderWrite) else {
        return -1  // ty/tuv/pb are released by ARC, as the CFRelease calls did
    }
    autoreleasepool {
        let cb = mc_frame_cmd(enc)
        let ce = cb.makeComputeCommandEncoder()!
        ce.label = "mcopt rec"
        ce.setComputePipelineState(v.pso)
        ce.setTexture(src, index: 0)
        ce.setTexture(yt, index: 1)
        ce.setTexture(uvt, index: 2)
        ce.setBytes(params!, length: Int(paramsLength), index: 1)
        ce.dispatchThreads(MTLSize(width: Int(gridW), height: Int(gridH), depth: 1),
                           threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        ce.endEncoding()
        v.addPending(1)
        cb.addCompletedHandler { done in
            let ok = done.status == .completed
            ty = nil
            tuv = nil
            v.q.async {
                if ok {
                    vtSubmit(v, pb!, frame)
                } else {
                    v.add(\.failed, 1)
                }
                pb = nil
                v.addPending(-1)
            }
        }
    }
    return 0
}

// Counters: encoded, repeated, failed, late, dropped (pool at its limit), bytes of H.264, captures not yet submitted.
@_cdecl("mcr_vt_stats")
func mcr_vt_stats(_ vPtr: UnsafeMutableRawPointer?, _ out: UnsafeMutablePointer<Int64>) {
    let v: RecVT = mcObj(vPtr)!
    v.lock.lock()
    out[0] = v.encoded
    out[1] = v.repeated
    out[2] = v.failed
    out[3] = v.late
    out[4] = v.dropped
    out[5] = v.bytes
    out[6] = Int64(v.pending)
    v.lock.unlock()
}

// Finishes the file (not the render thread: it waits): the GPU's last captures (at most 3 s), the encoder's last frames, ffmpeg
// (at most 60 s). Returns ffmpeg's exit status, or -1.
@_cdecl("mcr_vt_close")
func mcr_vt_close(_ vPtr: UnsafeMutableRawPointer?) -> Int32 {
    let v: RecVT = mcObj(vPtr)!
    var i = 0
    while i < 300 && v.pendingNow() > 0 {
        _ = usleep(10000)
        i += 1
    }
    v.q.sync {}
    pVTComplete!(v.vt, &noTime)
    pVTInvalidate!(v.vt)
    v.q.sync {
        v.last = nil
    }
    _ = close(v.fd)
    var status: Int32 = -1
    for _ in 0..<600 {
        let r = waitpid(v.ffmpeg, &status, WNOHANG)
        if r == v.ffmpeg {
            // WIFEXITED/WEXITSTATUS, which Swift doesn't import
            return (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1
        }
        if r < 0 { return -1 }
        _ = usleep(100000)
    }
    _ = kill(v.ffmpeg, SIGTERM)
    return -1
}
