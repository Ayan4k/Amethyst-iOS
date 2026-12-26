// McMetal.swift
// Swift port of mcmetal.m (main @83c3d0d), the Metal backend.
// Same behaviour, constants, operation order and logging as the
// Objective-C original; shared types live in McMetalTypes.swift.
// Every exported C symbol keeps its name via @_cdecl wrappers at the
// bottom of this file; the typed Swift functions above them carry the
// same names for use by the other Swift files in this module.
// Ownership mirrors the old -fno-objc-arc code: objects returned to
// the C caller are passRetained (mcPtr/mcIdPtr), objects received
// from it are taken unretained (mcObj/mcIdObj), and mc_release /
// mc_profile_read / mc_profile_read_abs / mc_render_resume balance
// one retain exactly where the original released.
import Foundation
import Metal
import QuartzCore
import CoreVideo
import CoreGraphics
import Darwin


// C variadic functions (printf/fprintf) are unavailable in Swift;
// route them through vfprintf with a va_list instead.
private func mcFprintf(_ stream: UnsafeMutablePointer<FILE>?, _ format: String, _ args: CVarArg...) {
    format.withCString { fmt in withVaList(args) { _ = vfprintf(stream, fmt, $0) } }
}
private func mcPrintf(_ format: String, _ args: CVarArg...) {
    format.withCString { fmt in withVaList(args) { _ = vfprintf(stdout, fmt, $0) } }
}

let FAN_PRIMITIVE: Int32 = 5
let FAN_MAX_VERTICES = 65536  // vanilla fans are 10-18 vertices (sky, sunrise, debug shapes)

// MTLPrimitiveType has no fan case (the original stored the raw 5 in
// Enc.primitive), so fan-ness is remembered per Enc here; mc_enc_new
// clears the entry so a reused address can't inherit it.
private var fanByEnc: [ObjectIdentifier: Bool] = [:]
private func mcIsFan(_ enc: Enc) -> Bool { fanByEnc[ObjectIdentifier(enc)] ?? false }
private func mcPrimitive(_ enc: Enc) -> MTLPrimitiveType {
    // Where the original passed the raw 5 through (multi/indirect draws),
    // keep doing so when the type can hold it.
    mcIsFan(enc) ? (MTLPrimitiveType(rawValue: UInt(FAN_PRIMITIVE)) ?? .triangle) : enc.primitive
}

// C enum casts: an out-of-range int fell through to Metal in the
// original; here it lands on the fallback (the zero case) instead.
private func mcEnum<T: RawRepresentable>(_ v: Int32, _ fallback: T) -> T where T.RawValue == UInt {
    T(rawValue: UInt(UInt32(bitPattern: v))) ?? fallback
}
private func mcSame(_ a: AnyObject?, _ b: AnyObject?) -> Bool { a === b }

// Small locked boxes standing in for the original _Atomic globals.
private final class McAtomicInt32 {
    private let lock = NSLock()
    private var v: Int32 = 0
    func load() -> Int32 { lock.lock(); defer { lock.unlock() }; return v }
    func store(_ x: Int32) { lock.lock(); v = x; lock.unlock() }
    func exchange(_ x: Int32) -> Int32 { lock.lock(); defer { lock.unlock() }; let old = v; v = x; return old }
}
private final class McAtomicInt64 {
    private let lock = NSLock()
    private var v: Int64 = 0
    func load() -> Int64 { lock.lock(); defer { lock.unlock() }; return v }
    func add(_ x: Int64) { lock.lock(); v += x; lock.unlock() }
}
private final class McAtomicUInt64 {
    private let lock = NSLock()
    private var v: UInt64 = 0
    func load() -> UInt64 { lock.lock(); defer { lock.unlock() }; return v }
    func store(_ x: UInt64) { lock.lock(); v = x; lock.unlock() }
    func exchange(_ x: UInt64) -> UInt64 { lock.lock(); defer { lock.unlock() }; let old = v; v = x; return old }
    func add(_ x: UInt64) { lock.lock(); v += x; lock.unlock() }
}
private final class McAtomicDouble {
    private let lock = NSLock()
    private var v: Double = 0
    var value: Double {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
    // v += (x - v) * 0.1, as one step (the original's _Atomic double
    // read-modify-write was likewise a single expression).
    func ema(toward x: Double) { lock.lock(); v += (x - v) * 0.1; lock.unlock() }
}

private let presentSource =
    "#include <metal_stdlib>\n" +
    "using namespace metal;\n" +
    "struct V { float4 pos [[position]]; float2 uv; };\n" +
    "vertex V present_vs(uint id [[vertex_id]]) {\n" +
    "  float2 p = float2((id << 1) & 2, id & 2);\n" +
    "  V v; v.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); v.uv = p; return v;\n" +   // uv.y = 0 at the bottom: row 0 is the scene's bottom row
    "}\n" +
    "fragment float4 present_fs(V v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n" +
    "  return t.sample(s, v.uv);\n" +
    "}\n" +
    "struct Clear { float4 color; float depth; };\n" +
    "vertex float4 clear_vs(uint id [[vertex_id]], constant Clear &c [[buffer(0)]]) {\n" +
    "  float2 p = float2((id << 1) & 2, id & 2);\n" +
    "  return float4(p * 2.0 - 1.0, c.depth, 1.0);\n" +
    "}\n" +
    "fragment float4 clear_fs(constant Clear &c [[buffer(0)]]) { return c.color; }\n";

func mc_create(_ name: UnsafeMutablePointer<CChar>?, _ nameCap: Int32,
               _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> Ctx? {
    autoreleasepool {
        guard let device = MTLCreateSystemDefaultDevice() else {
            mcCopyError(nil, err, errCap)
            return nil
        }
        let lib: MTLLibrary
        do {
            lib = try device.makeLibrary(source: presentSource, options: nil)
        } catch {
            mcCopyError(error, err, errCap)
            return nil
        }
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: "present_vs")
        pd.fragmentFunction = lib.makeFunction(name: "present_fs")
        pd.colorAttachments[0].pixelFormat = .bgra8Unorm
        let present: MTLRenderPipelineState
        do {
            present = try device.makeRenderPipelineState(descriptor: pd)
        } catch {
            mcCopyError(error, err, errCap)
            return nil
        }
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .nearest
        sd.magFilter = .nearest
        let dd = MTLDepthStencilDescriptor()
        dd.depthCompareFunction = .always

        let ctx = Ctx()
        ctx.device = device
        ctx.queue = device.makeCommandQueue(maxCommandBufferCount: 64)
        ctx.builtins = lib
        ctx.present = present
        ctx.presentSampler = device.makeSamplerState(descriptor: sd)
        ctx.clearPipelines = [:]
        ctx.depthKeep = device.makeDepthStencilState(descriptor: dd)
        dd.isDepthWriteEnabled = true
        ctx.depthWrite = device.makeDepthStencilState(descriptor: dd)
        ctx.fanIndices = device.makeBuffer(length: (FAN_MAX_VERTICES - 2) * 3 * MemoryLayout<UInt32>.size,
                                           options: .storageModeShared)
        if let fanIndices = ctx.fanIndices {
            let fan = fanIndices.contents().assumingMemoryBound(to: UInt32.self)
            for k in 0..<(FAN_MAX_VERTICES - 2) {
                fan[k * 3] = 0
                fan[k * 3 + 1] = UInt32(k + 1)
                fan[k * 3 + 2] = UInt32(k + 2)
            }
        }
        if let name, nameCap > 0 {
            _ = device.name.withCString { strlcpy(name, $0, Int(nameCap)) }
        }
        return ctx
    }
}

func mc_max_buffer_length(_ ctx: Ctx) -> UInt64 { UInt64(ctx.device.maxBufferLength) }
func mc_release(_ obj: AnyObject?) {
    _ = poolRelease(obj)
}

// ---- resources ----

// ---- opt-in stall diagnostics (-Dmcopt.metal.cbdiag=MS) ----
// Logs every buffer allocation of 1 MiB or more, and every command buffer that the kernel scheduled or the GPU ran for longer
// than MS, that started more than MS after its kernel scheduling ended, or that was committed in a submit with a big (>= 16 MiB)
// allocation. Times are host-clock ms relative to the commit; "at" is wall-clock seconds, to line up with report.json and gc.log.
private var diagOn: Int32 = 0
private var gcOn: Int32 = 0  // -Dmcopt.metal.gpuCount (GPU counting, measurement only: see 'GPU counting' below)
private var gcLabel = ""  // the next pipeline's name while counting (mc_gpucount_label), used once
private var diagMs: Double = 0
private var diagWallMinusHost: Double = 0
private let diagBigBytes = McAtomicUInt64()
private var diagPreBytes: UInt64 = 0
private var diagMainBytes: UInt64 = 0
private var diagSubmit: Int = 0

func mc_diag_enable(_ thresholdMs: Double) {
    var tv = timeval(tv_sec: 0, tv_usec: 0)
    gettimeofday(&tv, nil)
    diagWallMinusHost = Double(tv.tv_sec) + Double(tv.tv_usec) * 1e-6 - CACurrentMediaTime()
    diagMs = thresholdMs
    diagOn = 1
}

private func diagReport(_ which: String, _ submit: Int, _ commit: Double, _ big: UInt64, _ copied: UInt64,
                        _ cb: MTLCommandBuffer) {
    let ks = cb.kernelStartTime, ke = cb.kernelEndTime, gs = cb.gpuStartTime, ge = cb.gpuEndTime
    if big == 0 && (ke - ks) * 1e3 < diagMs && (ge - gs) * 1e3 < diagMs && (gs - ke) * 1e3 < diagMs { return }
    which.withCString { w in
        mcFprintf(stderr, "mcopt-metal diag: %s submit %ld at %.6f kernel %+.3f..%+.3f gpu %+.3f..%+.3f ms (gpu %.3f) copied %llu big %llu\n",
                w, submit, commit + diagWallMinusHost, (ks - commit) * 1e3, (ke - commit) * 1e3, (gs - commit) * 1e3, (ge - commit) * 1e3,
                (ge - gs) * 1e3, copied, big)
    }
}

// ---- provisioned buffers: memory made resident ahead of need, off the render thread ----
// newBufferWithLength only reserves address space. The pages are found, zeroed and wired for the GPU in the submission of the
// first command buffer that uses the buffer, the whole buffer at once, and when free memory is short the kernel first compresses
// other memory to make room, synchronously: for Sodium's fresh 179 MB arena that submission took 36-45 ms on the M4 mini with a
// 4 GiB heap (5 ms with plenty free), a stalled frame. mc_pool_add does that work on a background queue instead, for a buffer
// expected to be asked for later: it touches every page from the CPU, a little at a time so the kernel can reclaim memory for it
// in the background rather than in a burst that leaves other threads waiting for free pages, then adds the buffer to a residency
// set the command queue carries, which keeps it wired until it's released (a buffer wired only for one command buffer is
// unwired after it, and its idle pages get compressed again). mc_pool_take / mc_buffer_new hand it out once it's ready.
private let POOL_MAX = 8
private let RESIDENT_MAX = 32
private struct PoolSlot { var buffer: MTLBuffer?; var ready: Int32 = 0 }
private var pool: [PoolSlot] = Array(repeating: PoolSlot(), count: POOL_MAX)
private var resident: [MTLBuffer?] = Array(repeating: nil, count: RESIDENT_MAX)  // in residentSet: provisioned buffers, pooled or handed out, until released
private let poolLock = NSLock()  // pool and resident; held only for quick scans
private var provisionQueue: DispatchQueue?  // serial: provisioning, and every change to residentSet
private var residentSet: MTLResidencySet?
private var poolOnceDone = false
private let poolOnceLock = NSLock()

private func poolTake(_ minLength: UInt64, _ maxLength: UInt64) -> MTLBuffer? {
    var best: MTLBuffer?
    var at = -1
    poolLock.lock()
    for i in 0..<POOL_MAX {
        if let b = pool[i].buffer, pool[i].ready != 0,
           UInt64(b.length) >= minLength && UInt64(b.length) <= maxLength,
           best == nil || b.length < best!.length {
            best = b
            at = i
        }
    }
    if at >= 0 { pool[at].buffer = nil }
    poolLock.unlock()
    return best
}

// Provisions a buffer of size bytes for the pool, starting after delayMs. Returns 0 if the pool is full or already holds two
// buffers of this size (nothing allocated).
func mc_pool_add(_ ctx: Ctx, _ size: UInt64, _ delayMs: Int32) -> Int32 {
    poolOnceLock.lock()
    if !poolOnceDone {
        poolOnceDone = true
        provisionQueue = DispatchQueue(label: "mcopt.provision", qos: .utility)
        autoreleasepool {
            let d = MTLResidencySetDescriptor()
            d.label = "mcopt provisioned buffers"
            residentSet = try? ctx.device.makeResidencySet(descriptor: d)
        }
        if let residentSet {
            ctx.queue.addResidencySet(residentSet)
            residentSet.requestResidency()
        }
    }
    poolOnceLock.unlock()
    var slot = -1, same = 0
    poolLock.lock()
    for i in 0..<POOL_MAX {
        if pool[i].buffer == nil { slot = slot < 0 ? i : slot }
        else if UInt64(pool[i].buffer!.length) == size { same += 1 }
    }
    let b: MTLBuffer? = (slot < 0 || same >= 2) ? nil
        : ctx.device.makeBuffer(length: Int(size), options: .storageModeShared)
    if let b {
        pool[slot].buffer = b
        pool[slot].ready = 0
    }
    poolLock.unlock()
    guard let b else { return 0 }
    // The closure keeps b alive for the block: the pool's reference is handed out once ready, maybe before the block ends.
    provisionQueue!.asyncAfter(deadline: .now() + .milliseconds(Int(delayMs))) {
        let t0 = CACurrentMediaTime()
        let p = b.contents().assumingMemoryBound(to: UInt8.self)
        var o: UInt64 = 0
        while o < size {
            p[Int(o)] = 0
            if (o & ((2 << 20) - 1)) == (2 << 20) - 16384 { usleep(1000) }  // 2 MiB, then a breather
            o += 16384
        }
        let t1 = CACurrentMediaTime()
        var wired = 0
        if let residentSet {
            poolLock.lock()
            for i in 0..<RESIDENT_MAX where wired == 0 {
                if resident[i] == nil {
                    resident[i] = b
                    wired = 1
                }
            }
            poolLock.unlock()
            if wired != 0 {
                residentSet.addAllocation(b)
                residentSet.commit()
            }
        }
        let t2 = CACurrentMediaTime()
        poolLock.lock()
        pool[slot].ready = 1
        poolLock.unlock()
        if diagOn != 0 {
            (wired != 0 ? "" : " (not kept resident)").withCString { suffix in
                mcFprintf(stderr, "mcopt-metal diag: provisioned %llu at %.6f touch %.3f ms wire %.3f ms%s\n", size,
                        t0 + diagWallMinusHost, (t1 - t0) * 1e3, (t2 - t1) * 1e3, suffix)
            }
        }
    }
    return 1
}

// A ready provisioned buffer of minLength to maxLength bytes (the smallest), or nil. The caller owns it (mc_release as usual).
func mc_pool_take(_ minLength: UInt64, _ maxLength: UInt64) -> MTLBuffer? {
    let b = poolTake(minLength, maxLength)
    if let b, diagOn != 0 {
        mcFprintf(stderr, "mcopt-metal diag: took provisioned %llu at %.6f\n", UInt64(b.length),
                CACurrentMediaTime() + diagWallMinusHost)
    }
    return b
}

// -Dmcopt.metal.residentAnim: sprite animation frame textures in a residency set of their own that the queue carries, so they stay wired
// between the ticks that sample them (else their idle pages get compressed and the next tick's first pass waits for them). add 1 adds,
// 0 removes (before the texture's release). Returns 0 if residency sets aren't available.
private var animSet: MTLResidencySet?
private var animOnceDone = false
private let animOnceLock = NSLock()
func mc_texture_resident(_ ctx: Ctx, _ texture: MTLTexture?, _ add: Int32) -> Int32 {
    animOnceLock.lock()
    if !animOnceDone {
        animOnceDone = true
        autoreleasepool {
            let d = MTLResidencySetDescriptor()
            d.label = "mcopt animation frames"
            animSet = try? ctx.device.makeResidencySet(descriptor: d)
        }
        if let animSet { ctx.queue.addResidencySet(animSet) }
    }
    animOnceLock.unlock()
    guard let animSet, let texture else { return 0 }
    if add != 0 { animSet.addAllocation(texture) }
    else { animSet.removeAllocation(texture) }
    animSet.commit()
    if add != 0 { animSet.requestResidency() }
    return 1
}

// A provisioned buffer (pooled or handed out) leaves the residency set, which unwires it, before it's released: on the
// provisioning queue, as its commit can take a while. Every release of a buffer handle goes through mc_release, so this
// catches them all. Returns 0 (and does nothing) for anything else.
private func poolRelease(_ obj: AnyObject?) -> Bool {
    guard let provisionQueue, let obj else { return false }
    var owned = false
    poolLock.lock()
    for i in 0..<RESIDENT_MAX where !owned { owned = mcSame(resident[i] as AnyObject?, obj) }
    poolLock.unlock()
    if !owned { return false }
    provisionQueue.async {
        if let residentSet, let buffer = obj as? MTLBuffer {
            residentSet.removeAllocation(buffer)
            residentSet.commit()
        }
        poolLock.lock()
        for i in 0..<RESIDENT_MAX {
            if mcSame(resident[i] as AnyObject?, obj) { resident[i] = nil }
        }
        poolLock.unlock()
        // The caller's retain is balanced by mc_release's wrapper; this
        // closure's capture (and resident's) kept the buffer alive until here.
    }
    return true
}

func mc_buffer_length(_ buffer: MTLBuffer?) -> UInt64 { UInt64(buffer?.length ?? 0) }

func mc_buffer_new(_ ctx: Ctx, _ sizeIn: UInt64) -> MTLBuffer? {
    // Whole-buffer uniform bindings read the MSL struct's 16-byte-aligned size: allocate a multiple of 16 (zeros past the
    // caller's size, which the Java side keeps as the buffer's logical size).
    let size = (sizeIn + 15) & ~UInt64(15)
    // A provisioned buffer at most a quarter bigger (see mc_pool_add) is ready to use; it holds zeros, like a new one.
    if size >= (1 << 20) {
        if let b = mc_pool_take(size, size + size / 4) { return b }
    }
    // Unified memory: shared storage is both the CPU mapping and what the GPU reads. No staging copies.
    if diagOn == 0 || size < (1 << 20) {
        return ctx.device.makeBuffer(length: Int(size), options: .storageModeShared)
    }
    let t0 = CACurrentMediaTime()
    let b = ctx.device.makeBuffer(length: Int(size), options: .storageModeShared)
    let t1 = CACurrentMediaTime()
    if size >= (16 << 20) { diagBigBytes.add(size) }
    mcFprintf(stderr, "mcopt-metal diag: alloc %llu at %.6f took %.3f ms\n", size,
            t0 + diagWallMinusHost, (t1 - t0) * 1e3)
    return b
}
// A private copy of src's first size bytes, made before returning (a one-off at setup, so it waits). For a small index
// buffer an instanced draw rereads every instance: read from shared memory that runs about half speed in some processes,
// from private memory never (rig22).
func mc_buffer_private(_ ctx: Ctx, _ src: MTLBuffer?, _ size: UInt64) -> MTLBuffer? {
    autoreleasepool {
        let dst = ctx.device.makeBuffer(length: Int(size), options: .storageModePrivate)
        let cb = ctx.queue.makeCommandBuffer()
        let b = cb?.makeBlitCommandEncoder()
        if let src, let dst {
            b?.copy(from: src, sourceOffset: 0, to: dst, destinationOffset: 0, size: Int(size))
        }
        b?.endEncoding()
        cb?.commit()
        cb?.waitUntilCompleted()
        return dst
    }
}
func mc_buffer_contents(_ buffer: MTLBuffer?) -> UnsafeMutableRawPointer? { buffer?.contents() }
func mc_buffer_gpu_address(_ buffer: MTLBuffer?) -> UInt64 { buffer?.gpuAddress ?? 0 }

func mc_texture_new(_ ctx: Ctx, _ format: Int32, _ width: Int32, _ height: Int32, _ layers: Int32,
                    _ mips: Int32, _ usage: Int32, _ cube: Int32) -> MTLTexture? {
    autoreleasepool {
        let d = MTLTextureDescriptor()
        d.textureType = cube != 0 ? .typeCube : .type2D
        d.pixelFormat = mcEnum(format, .invalid)
        d.width = Int(width)
        d.height = Int(height)
        d.mipmapLevelCount = Int(mips)
        d.usage = MTLTextureUsage(rawValue: UInt(UInt32(bitPattern: usage)))
        d.storageMode = .private
        _ = layers  // cubes carry their 6 faces implicitly; arrays aren't used by the game yet
        return ctx.device.makeTexture(descriptor: d)
    }
}

func mc_texture_view(_ texture: MTLTexture?, _ baseMip: Int32, _ mips: Int32) -> MTLTexture? {
    guard let texture else { return nil }
    let slices = texture.textureType == .typeCube ? 6 : 1
    return texture.makeTextureView(pixelFormat: texture.pixelFormat, textureType: texture.textureType,
                                   levels: Int(baseMip)..<(Int(baseMip) + Int(mips)), slices: 0..<slices)
}

func mc_texture_buffer(_ ctx: Ctx, _ buffer: MTLBuffer?, _ format: Int32, _ offset: UInt64,
                       _ length: UInt64, _ texelSize: Int32) -> MTLTexture? {
    autoreleasepool {
        let texels = length / UInt64(texelSize)
        let d = MTLTextureDescriptor.textureBufferDescriptor(
            with: mcEnum(format, .invalid), width: Int(texels),
            resourceOptions: .storageModeShared, usage: .shaderRead)
        return buffer?.makeTexture(descriptor: d, offset: Int(offset), bytesPerRow: Int(texels) * Int(texelSize))
    }
}

func mc_texture_buffer_alignment(_ ctx: Ctx, _ format: Int32) -> UInt64 {
    UInt64(ctx.device.minimumLinearTextureAlignment(for: mcEnum(format, .invalid)))
}

func mc_sampler_new(_ ctx: Ctx, _ addressU: Int32, _ addressV: Int32, _ minFilter: Int32, _ magFilter: Int32,
                    _ mipFilter: Int32, _ anisotropy: Int32, _ maxLod: Float) -> MTLSamplerState? {
    autoreleasepool {
        let d = MTLSamplerDescriptor()
        d.sAddressMode = mcEnum(addressU, .clampToEdge)
        d.tAddressMode = mcEnum(addressV, .clampToEdge)
        d.minFilter = mcEnum(minFilter, .nearest)
        d.magFilter = mcEnum(magFilter, .nearest)
        d.mipFilter = mcEnum(mipFilter, .notMipmapped)
        d.maxAnisotropy = Int(anisotropy)
        d.lodMaxClamp = maxLod
        return ctx.device.makeSamplerState(descriptor: d)
    }
}

// ---- pipelines ----

func mc_library_new(_ ctx: Ctx, _ source: UnsafePointer<CChar>?,
                    _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> MTLLibrary? {
    autoreleasepool {
        let o = MTLCompileOptions()
        o.languageVersion = .version3_0
        o.mathMode = .fast
        guard let source else { return nil }
        do {
            return try ctx.device.makeLibrary(source: String(cString: source), options: o)
        } catch {
            mcCopyError(error, err, errCap)
            return nil
        }
    }
}

/*
 * desc layout (ints):
 *   [0] vertexBufferCount, then per buffer: bufferIndex, stride, stepRate(0 = per vertex)
 *   [.] attributeCount, then per attribute: location, bufferIndex, offset, vertexFormat
 *   [.] colorCount, then per color: pixelFormat (0 = unused), writeMask, blend, srcRGB, dstRGB, opRGB, srcA, dstA, opA
 *   [.] depthPixelFormat (0 = none)
 *   [.] topologyClass (MTLPrimitiveTopologyClass)
 */
func mc_pipeline_new(_ ctx: Ctx, _ vlib: MTLLibrary?, _ vname: UnsafePointer<CChar>?,
                     _ flib: MTLLibrary?, _ fname: UnsafePointer<CChar>?,
                     _ desc: UnsafePointer<Int32>?,
                     _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> MTLRenderPipelineState? {
    autoreleasepool { () -> MTLRenderPipelineState? in
        guard let desc else { return nil }
        let vnameStr = vname.map { String(cString: $0) } ?? ""
        let fnameStr = fname.map { String(cString: $0) } ?? ""
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = vlib?.makeFunction(name: vnameStr)
        pd.fragmentFunction = flib?.makeFunction(name: fnameStr)
        if gcOn != 0 {  // -Dmcopt.metal.gpuCount: the game's pipeline name (mc_gpucount_label) names the per-pipeline counts
            pd.label = !gcLabel.isEmpty ? gcLabel : "\(vnameStr)|\(fnameStr)"
            gcLabel = ""
        }
        let vd = MTLVertexDescriptor()
        var i = 0
        let buffers = desc[i]; i += 1
        for _ in 0..<buffers {
            let l = vd.layouts[Int(desc[i])]!
            l.stride = Int(desc[i + 1])
            if desc[i + 2] > 0 {
                l.stepFunction = .perInstance
                l.stepRate = Int(desc[i + 2])
            }
            i += 3
        }
        let attributes = desc[i]; i += 1
        for _ in 0..<attributes {
            let ad: MTLVertexAttributeDescriptor = vd.attributes[Int(desc[i])]
            ad.bufferIndex = Int(desc[i + 1])
            ad.offset = Int(desc[i + 2])
            ad.format = mcEnum(desc[i + 3], .invalid)
            i += 4
        }
        if buffers > 0 { pd.vertexDescriptor = vd }
        let colors = desc[i]; i += 1
        for c in 0..<colors {
            let cd: MTLRenderPipelineColorAttachmentDescriptor = pd.colorAttachments[Int(c)]
            cd.pixelFormat = mcEnum(desc[i], .invalid)
            cd.writeMask = MTLColorWriteMask(rawValue: UInt(UInt32(bitPattern: desc[i + 1])))
            cd.isBlendingEnabled = desc[i + 2] != 0
            cd.sourceRGBBlendFactor = mcEnum(desc[i + 3], .zero)
            cd.destinationRGBBlendFactor = mcEnum(desc[i + 4], .zero)
            cd.rgbBlendOperation = mcEnum(desc[i + 5], .add)
            cd.sourceAlphaBlendFactor = mcEnum(desc[i + 6], .zero)
            cd.destinationAlphaBlendFactor = mcEnum(desc[i + 7], .zero)
            cd.alphaBlendOperation = mcEnum(desc[i + 8], .add)
            i += 9
        }
        pd.depthAttachmentPixelFormat = mcEnum(desc[i], .invalid); i += 1
        pd.inputPrimitiveTopology = mcEnum(desc[i], .unspecified); i += 1
        do {
            return try ctx.device.makeRenderPipelineState(descriptor: pd)
        } catch {
            mcCopyError(error, err, errCap)
            return nil
        }
    }
}

func mc_depth_state_new(_ ctx: Ctx, _ compare: Int32, _ write: Int32) -> MTLDepthStencilState? {
    autoreleasepool {
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = mcEnum(compare, .never)
        d.isDepthWriteEnabled = write != 0
        if write != 0 { d.label = "w" }  // (mc_r_pipeline marks the open encoder's depth written: mc_tl_restart)
        return ctx.device.makeDepthStencilState(descriptor: d)
    }
}

// ---- command encoding ----

private var cpuAhead: Int32 = 0  // opt-in (-Dmcopt.cpu.cmdAhead, mc_cpu_flags bit 1)

func mc_enc_new(_ ctx: Ctx) -> Enc {
    let enc = Enc()
    enc.ctx = ctx
    fanByEnc[ObjectIdentifier(enc)] = false
    return enc
}

// The encoder log: main command buffers, pre command buffers and blit encoders opened since the last read (mc_enc_counters).
private var encCounters: [Int32] = [0, 0, 0]
func mc_enc_counters(_ out: UnsafeMutablePointer<Int32>?) {
    guard let out else { return }
    for i in 0..<3 {
        out[i] = encCounters[i]
        encCounters[i] = 0
    }
}

private func cmd(_ enc: Enc) -> MTLCommandBuffer {
    if enc.cmd == nil && enc.cpuNextPending != 0 {  // opt-in (cmdAhead): the buffer made after the last commit
        _ = enc.cpuNextReady?.wait()
        enc.cpuNextPending = 0
        enc.cmd = enc.cpuNext
        enc.cpuNext = nil
    }
    if enc.cmd == nil {
        autoreleasepool {
            enc.cmd = enc.ctx.queue.makeCommandBuffer()
            encCounters[0] += 1
        }
    }
    return enc.cmd!
}

private func endBlit(_ enc: Enc) {
    if let blit = enc.blit {
        blit.endEncoding()
        enc.blit = nil
    }
}

private let DEAD_DEPTH: UInt32 = 1 << 8

// Measurement (-Dmcopt.metal.trace=N's frame only): every render encoder's attachments with their load action when it opens and
// the store action endRender picks when it closes (MetalEncoder switches this on for the traced submit).
private var rpLog: Int32 = 0
func mc_set_rp_log(_ on: Int32) { rpLog = on }
private func rpLoad(_ a: MTLLoadAction) -> String { a == .load ? "load" : a == .clear ? "clear" : "dontCare" }
private func rpLogTex(_ what: String, _ i: Int, _ t: MTLTexture, _ action: String) {
    what.withCString { w in
        (t.label ?? "?").withCString { label in
            (t.storageMode == .memoryless ? "memoryless" : "memory").withCString { storage in
                action.withCString { act in
                    mcPrintf("mcopt-metal rp   %s%d %s %lux%lu fmt %lu %s %s\n", w, Int32(i), label,
                           UInt(t.width), UInt(t.height), t.pixelFormat.rawValue, storage, act)
                }
            }
        }
    }
}

// ---- GPU counting, measurement only (-Dmcopt.metal.gpuCount[=PATH]) ----------------------------------
// Per render encoder, and per debug group inside one: the samples that pass the depth/stencil test as the draws are submitted
// (a visibility-result counter in counting mode: depth-test traffic in submission order, an upper bound; NOT fragment shader
// invocations, helper lanes, unique pixels or cycles: these TBDR GPUs' hidden surface removal shades less, and the query may
// itself constrain it), and draws and primitives per pipeline. Direct draws count from their
// arguments; indirect draws from their GPU-written arguments, copied back by a blit right after the encoder ends. Both arms
// draw through this encoder, whatever encodes the draws (here, the own renderer, the alpha's terrain): while counting,
// enc.render is a proxy that counts each draw and forwards everything to the real encoder. One JSON line per segment
// (encoder + debug group) per frame goes to PATH (default gpucount.jsonl in the working directory, the game dir).
// Off (no flag): none of this runs; enc.render is the plain encoder and pass descriptors and pipelines are as before.
private var gcOut: UnsafeMutablePointer<FILE>?
private var gcFrame: Int = 0
private var gcEvery: Int = 1
private var gcGroups: Int32 = 1  // a new visibility slot at each debug group push/pop (-Dmcopt.metal.gpuCount.groups=false: one per encoder)
private let gcLock = NSLock()
private let GC_SLOTS = 2048

fileprivate struct GcPso { var pso: AnyObject?; var draws: Int = 0; var prims: Double = 0 }
private struct GcInd { var buf: MTLBuffer?; var off: UInt64; var indexed: Int32; var pso: Int; var type: MTLPrimitiveType }

private func gcPrims(_ t: MTLPrimitiveType, _ n: Double) -> Double {
    switch t {
    case .triangle: return floor(n / 3)
    case .triangleStrip: return n >= 3 ? n - 2 : 0
    case .line: return floor(n / 2)
    case .lineStrip: return n >= 2 ? n - 1 : 0
    default: return n
    }
}

final class McGcSeg: NSObject {
    var enc: Int32 = 0, seg: Int32 = 0, slot: Int32 = 0, w: Int32 = 0, h: Int32 = 0
    var group: String = ""
    var draws: Int = 0, indirect: Int = 0, icb: Int = 0
    var prims: Double = 0
    fileprivate var pso: [GcPso] = []
    fileprivate var ind: [GcInd] = []
    var args: MTLBuffer?  // the indirect draws' arguments, copied back (20 bytes each)
}

final class McGcCB: NSObject {  // one per command buffer that has counted encoders
    var cmd: MTLCommandBuffer?  // retained while this is the current record, so its address can't come back as another's
    var vis: MTLBuffer?  // GC_SLOTS visibility counts
    var slots: Int32 = 0, encoders: Int32 = 0, conflict: Int32 = 0
    var frame: Int = 0
    var segs: [McGcSeg] = []
}

// The counting stand-in for enc.render. The original was an NSProxy
// subclass; Swift can't subclass NSProxy usefully, so this is an
// NSObject that intercepts the draw/debug/visibility selectors below
// and forwards everything else to the real encoder (forwardingTarget),
// and is stored in enc.render through an unsafeBitCast (see gcWrap).
final class McGcEnc: NSObject {
    var real: MTLRenderCommandEncoder!
    var cmd: MTLCommandBuffer?  // not retained in the original: only used while encoding, before the commit
    var cb: McGcCB!
    var seg: McGcSeg!
    var pso: AnyObject?  // the current pipeline (retained by the encoder anyway)
    var groups: [String] = []
    var enc: Int32 = 0, segs: Int32 = 0, w: Int32 = 0, h: Int32 = 0

    override func forwardingTarget(for aSelector: Selector!) -> Any? { real }
    override func responds(to aSelector: Selector!) -> Bool { real.responds(to: aSelector) }
    override func conforms(to aProtocol: Protocol) -> Bool { real.conforms(to: aProtocol) }

    @objc func setRenderPipelineState(_ state: MTLRenderPipelineState) {
        pso = state as AnyObject
        real.setRenderPipelineState(state)
    }
    @objc func drawPrimitives(_ t: MTLPrimitiveType, vertexStart s: Int, vertexCount n: Int) {
        gcDraw(self, t, n, 1)
        real.drawPrimitives(type: t, vertexStart: s, vertexCount: n)
    }
    @objc func drawPrimitives(_ t: MTLPrimitiveType, vertexStart s: Int, vertexCount n: Int, instanceCount k: Int) {
        gcDraw(self, t, n, k)
        real.drawPrimitives(type: t, vertexStart: s, vertexCount: n, instanceCount: k)
    }
    @objc func drawPrimitives(_ t: MTLPrimitiveType, vertexStart s: Int, vertexCount n: Int,
                              instanceCount k: Int, baseInstance b: Int) {
        gcDraw(self, t, n, k)
        real.drawPrimitives(type: t, vertexStart: s, vertexCount: n, instanceCount: k, baseInstance: b)
    }
    @objc func drawIndexedPrimitives(_ t: MTLPrimitiveType, indexCount n: Int, indexType it: MTLIndexType,
                                     indexBuffer ib: MTLBuffer, indexBufferOffset io: Int) {
        gcDraw(self, t, n, 1)
        real.drawIndexedPrimitives(type: t, indexCount: n, indexType: it, indexBuffer: ib, indexBufferOffset: io)
    }
    @objc func drawIndexedPrimitives(_ t: MTLPrimitiveType, indexCount n: Int, indexType it: MTLIndexType,
                                     indexBuffer ib: MTLBuffer, indexBufferOffset io: Int, instanceCount k: Int) {
        gcDraw(self, t, n, k)
        real.drawIndexedPrimitives(type: t, indexCount: n, indexType: it, indexBuffer: ib,
                                   indexBufferOffset: io, instanceCount: k)
    }
    @objc func drawIndexedPrimitives(_ t: MTLPrimitiveType, indexCount n: Int, indexType it: MTLIndexType,
                                     indexBuffer ib: MTLBuffer, indexBufferOffset io: Int, instanceCount k: Int,
                                     baseVertex bv: Int, baseInstance bi: Int) {
        gcDraw(self, t, n, k)
        real.drawIndexedPrimitives(type: t, indexCount: n, indexType: it, indexBuffer: ib,
                                   indexBufferOffset: io, instanceCount: k, baseVertex: bv, baseInstance: bi)
    }
    @objc func drawPrimitives(_ t: MTLPrimitiveType, indirectBuffer b: MTLBuffer, indirectBufferOffset o: Int) {
        gcIndirect(self, t, b, o, 0)
        real.drawPrimitives(type: t, indirectBuffer: b, indirectBufferOffset: o)
    }
    @objc func drawIndexedPrimitives(_ t: MTLPrimitiveType, indexType it: MTLIndexType, indexBuffer ib: MTLBuffer,
                                     indexBufferOffset io: Int, indirectBuffer b: MTLBuffer,
                                     indirectBufferOffset o: Int) {
        gcIndirect(self, t, b, o, 1)
        real.drawIndexedPrimitives(type: t, indexType: it, indexBuffer: ib, indexBufferOffset: io,
                                   indirectBuffer: b, indirectBufferOffset: o)
    }
    @objc func executeCommandsInBuffer(_ icb: MTLIndirectCommandBuffer, withRange r: NSRange) {
        seg.icb += r.length  // counts unknown on the CPU: reported as icb draws
        real.executeCommandsInBuffer(icb, range: r.location..<(r.location + r.length))
    }
    @objc func pushDebugGroup(_ g: String) {
        real.pushDebugGroup(g)
        if gcGroups == 0 { return }  // one segment (one visibility slot) per encoder
        groups.append(g)
        seg = gcSegment(self)
    }
    @objc func popDebugGroup() {
        real.popDebugGroup()
        if gcGroups == 0 { return }
        if !groups.isEmpty { groups.removeLast() }
        seg = gcSegment(self)
    }
    @objc func setVisibilityResultMode(_ m: MTLVisibilityResultMode, offset o: Int) {
        cb.conflict = 1  // someone else uses visibility results in this encoder: its counts would mix with ours
        real.setVisibilityResultMode(m, offset: o)
    }
}

private func gcSegment(_ p: McGcEnc) -> McGcSeg {
    let s = McGcSeg()
    s.enc = p.enc
    s.seg = p.segs; p.segs += 1
    s.w = p.w
    s.h = p.h
    s.group = p.groups.joined(separator: "/")
    s.slot = p.cb.slots < Int32(GC_SLOTS) ? p.cb.slots : -1
    if s.slot >= 0 { p.cb.slots += 1 }
    p.real.setVisibilityResultMode(s.slot >= 0 ? .counting : .disabled,
                                   offset: s.slot >= 0 ? Int(s.slot) * 8 : 0)
    p.cb.segs.append(s)
    return s
}

private func gcPsoIndex(_ s: McGcSeg, _ pso: AnyObject?) -> Int {
    for i in 0..<s.pso.count where mcSame(s.pso[i].pso, pso) { return i }
    s.pso.append(GcPso(pso: pso))
    return s.pso.count - 1
}

private func gcDraw(_ p: McGcEnc, _ t: MTLPrimitiveType, _ count: Int, _ instances: Int) {
    let s = p.seg!
    let n = gcPrims(t, Double(count)) * Double(instances)
    let i = gcPsoIndex(s, p.pso)
    s.draws += 1; s.prims += n
    s.pso[i].draws += 1; s.pso[i].prims += n
}

private func gcIndirect(_ p: McGcEnc, _ t: MTLPrimitiveType, _ buf: MTLBuffer, _ off: Int, _ indexed: Int32) {
    let s = p.seg!
    s.ind.append(GcInd(buf: buf, off: UInt64(off), indexed: indexed, pso: gcPsoIndex(s, p.pso), type: t))
    s.draws += 1; s.indirect += 1
}

private func gcEscape(_ cap: Int, _ s: String?) -> String {
    // Same truncation as the original char buffer: at most cap - 1 bytes out.
    var out: [UInt8] = []
    for c in (s ?? "").utf8 {
        if out.count + 2 >= cap { break }
        if c == UInt8(ascii: "\"") || c == UInt8(ascii: "\\") { out.append(UInt8(ascii: "\\")) }
        out.append(c < 0x20 ? UInt8(ascii: " ") : c)
    }
    return String(decoding: out, as: UTF8.self)
}

private func gcReport(_ g: McGcCB, _ done: MTLCommandBuffer) {
    guard let gcOut else { return }
    let vis = g.vis?.contents().assumingMemoryBound(to: UInt64.self)
    let ms = (CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970) * 1000
    let gpuMs = (done.gpuEndTime - done.gpuStartTime) * 1000
    gcLock.lock()
    for s in g.segs {
        if let args = s.args {  // the indirect draws' GPU-written arguments
            let a = args.contents().assumingMemoryBound(to: UInt32.self)
            for i in 0..<s.ind.count {
                let r = a + i * 5
                let n = gcPrims(s.ind[i].type, Double(r[0])) * Double(r[1])
                s.prims += n
                s.pso[s.ind[i].pso].prims += n
                s.pso[s.ind[i].pso].draws += 1
            }
        }
        let group = gcEscape(512, s.group)
        group.withCString { groupPtr in
            (g.conflict != 0 ? ",\"conflict\":1" : "").withCString { conflictPtr in
                mcFprintf(gcOut, "{\"frame\":%ld,\"t\":%.1f,\"gpuMs\":%.3f,\"enc\":%d,\"seg\":%d,\"group\":\"%s\",\"w\":%d,\"h\":%d,\"samples\":%lld,"
                        + "\"draws\":%ld,\"indirect\":%ld,\"icb\":%ld,\"prims\":%.0f%s,\"pso\":[",
                        g.frame, ms, gpuMs, s.enc, s.seg, groupPtr, s.w, s.h,
                        s.slot >= 0 ? Int64(vis?[Int(s.slot)] ?? 0) : Int64(-1),
                        s.draws, s.indirect, s.icb, s.prims, conflictPtr)
            }
        }
        for i in 0..<s.pso.count {
            let p = s.pso[i].pso as? MTLRenderPipelineState
            let label = p?.label ?? (p != nil
                ? String(format: "pso@%p", OpaquePointer(Unmanaged.passUnretained(s.pso[i].pso!).toOpaque()))
                : "none")
            let pso = gcEscape(256, label)
            // The address as text: a nil pso has no pointer to print,
            // and UnsafeMutableRawPointer(bitPattern: 0) is nil, so
            // force-unwrapping it as the %p argument crashed here.
            let psoAddr = s.pso[i].pso.map {
                String(describing: Unmanaged.passUnretained($0).toOpaque())
            } ?? "0x0"
            (i != 0 ? "," : "").withCString { commaPtr in
                pso.withCString { psoPtr in
                    psoAddr.withCString { addrPtr in
                        mcFprintf(gcOut, "%s[\"%s\",%ld,%.0f,\"%s\"]", commaPtr, psoPtr, s.pso[i].draws, s.pso[i].prims,
                                addrPtr)
                    }
                }
            }
        }
        mcFprintf(gcOut, "]}\n")
    }
    fflush(gcOut)
    gcLock.unlock()
}

// Opening a render encoder while counting: the pass gets this command buffer's visibility buffer (rp), and the new encoder
// is wrapped (returned retained, the plain one released). gcCurrent (retained) is the record of the command buffer being
// encoded (render thread only); mc_enc_commit drops it, and the completion handler's block keeps it until the report.
private var gcCurrent: McGcCB?
private func gcBeforeOpen(_ enc: Enc, _ rp: MTLRenderPassDescriptor, _ c: MTLCommandBuffer) {
    if gcCurrent == nil || !mcSame(gcCurrent!.cmd as AnyObject?, c as AnyObject) {
        let g = McGcCB()
        g.cmd = c
        g.vis = enc.ctx.device.makeBuffer(length: GC_SLOTS * 8, options: .storageModeShared)
        if let vis = g.vis { memset(vis.contents(), 0, GC_SLOTS * 8) }
        g.segs = []
        g.frame = gcFrame
        c.addCompletedHandler { done in gcReport(g, done) }  // the copied block retains g
        gcCurrent = g
    }
    rp.visibilityResultBuffer = gcCurrent!.vis
}

private func gcWrap(_ enc: Enc, _ real: MTLRenderCommandEncoder, _ c: MTLCommandBuffer) -> MTLRenderCommandEncoder {
    let p = McGcEnc()
    p.real = real  // takes over the caller's retain
    p.cmd = c
    p.cb = gcCurrent
    p.groups = []
    p.enc = gcCurrent!.encoders; gcCurrent!.encoders += 1
    p.w = enc.width
    p.h = enc.height
    p.pso = nil
    p.segs = 0
    p.seg = gcSegment(p)
    // McGcEnc forwards every MTLRenderCommandEncoder selector it doesn't
    // intercept to `real`, exactly as the NSProxy original did; the cast
    // only tells Swift what the ObjC runtime already knows.
    return unsafeBitCast(p, to: MTLRenderCommandEncoder.self)
}

// After the counted encoder ended: copy each indirect draw's arguments into a shared buffer, read when the command buffer is done.
private func gcAfterEnd(_ render: MTLRenderCommandEncoder) {
    guard let p = render as? McGcEnc else { return }
    var b: MTLBlitCommandEncoder?
    for s in p.cb.segs {
        if s.enc != p.enc || s.ind.isEmpty || s.args != nil { continue }
        s.args = p.real.device.makeBuffer(length: s.ind.count * 20, options: .storageModeShared)
        if let args = s.args { memset(args.contents(), 0, s.ind.count * 20) }
        if b == nil { b = p.cmd?.makeBlitCommandEncoder() }
        for i in 0..<s.ind.count {
            if let buf = s.ind[i].buf, let args = s.args {
                b?.copy(from: buf, sourceOffset: Int(s.ind[i].off), to: args, destinationOffset: i * 20,
                        size: s.ind[i].indexed != 0 ? 20 : 16)
            }
        }
    }
    b?.endEncoding()
}

func mc_gpucount_label(_ name: UnsafePointer<CChar>?) {
    gcLabel = name.map { String(String(cString: $0).prefix(255)) } ?? ""
}

func mc_gpucount_enable(_ path: UnsafePointer<CChar>?, _ every: Int32, _ groups: Int32) {
    if gcOn != 0 { return }
    gcEvery = every > 0 ? Int(every) : 1
    gcGroups = groups
    let pathStr = (path != nil && path!.pointee != 0) ? String(cString: path!) : "gpucount.jsonl"
    gcOut = pathStr.withCString { fopen($0, "a") }
    if gcOut == nil {
        (path != nil ? String(cString: path!) : "gpucount.jsonl").withCString { p in
            mcFprintf(stderr, "mcopt-metal: gpuCount: can't open %s\n", p)
        }
        return
    }
    gcOn = 1
    (gcGroups != 0 ? " and debug group" : "").withCString { suffix in
        pathStr.withCString { p in
            mcFprintf(stderr, "mcopt-metal: gpuCount on (depth-passing samples + draws/primitives per pipeline, per render encoder%s, every %ld frame(s)): %s\n",
                    suffix, gcEvery, p)
        }
    }
}
// ---- end of GPU counting ---------------------------------------------------------------------------------------------------

private func endRender(_ enc: Enc) {
    guard let render = enc.render else { return }
    if rpLog != 0 {
        mcPrintf("mcopt-metal rp end #%d\n", Int32(bitPattern: enc.renderSerial))
        for i in 0..<Int(enc.colorCount) {
            if let color = enc.colors[i] {
                rpLogTex("color", i, color,
                         ((enc.dead >> UInt32(i)) & 1) != 0 || color.storageMode == .memoryless
                             ? "store dontCare" : "store")
            }
        }
        if let depth = enc.depth {
            rpLogTex("depth", 0, depth, (enc.dead & DEAD_DEPTH) != 0 ? "store dontCare" : "store")
        }
        fflush(stdout)
    }
    for i in 0..<Int(enc.colorCount) {
        // Memoryless attachments (the native shading pipeline's G-buffer) have nothing to store.
        if let color = enc.colors[i] {
            render.setColorStoreAction(
                ((enc.dead >> UInt32(i)) & 1) != 0 || color.storageMode == .memoryless ? .dontCare : .store,
                index: i)
        }
    }
    if enc.depth != nil {
        render.setDepthStoreAction((enc.dead & DEAD_DEPTH) != 0 ? .dontCare : .store)
    }
    if enc.renderGroup >= 0 && enc.renderGroup < 512 && !enc.sampleInfo[Int(enc.renderGroup)].isEmpty {
        let g = Int(enc.renderGroup)
        let suffix = " S\((enc.colors[0] != nil && (enc.dead & 1) != 0) ? 0 : 1)]"
        enc.sampleInfo[g] = String((enc.sampleInfo[g] + suffix).prefix(47))
    }
    enc.renderGroup = -1
    render.endEncoding()
    if gcOn != 0 { gcAfterEnd(render) }  // -Dmcopt.metal.gpuCount: the indirect draws' arguments, copied back
    enc.render = nil
    enc.dead = 0
}

// The texture's contents are dead (a full clear is pending); if it's attached to the open encoder, don't store it.
func mc_discard(_ enc: Enc, _ texture: MTLTexture?) {
    if enc.render == nil { return }
    for i in 0..<Int(enc.colorCount) {
        if mcSame(enc.colors[i] as AnyObject?, texture as AnyObject?) { enc.dead |= UInt32(1) << UInt32(i) }
    }
    if mcSame(enc.depth as AnyObject?, texture as AnyObject?) { enc.dead |= DEAD_DEPTH }
}

private func blit(_ enc: Enc) -> MTLBlitCommandEncoder {
    if enc.blit == nil {
        encCounters[2] += 1
        endRender(enc)
        autoreleasepool {
            enc.blit = cmd(enc).makeBlitCommandEncoder()
        }
    }
    return enc.blit!
}

func mc_blit(_ enc: Enc) -> MTLBlitCommandEncoder { blit(enc) }

// The native shading pipeline (mcshade.m) encodes compute work between passes: it ends whatever is open and gets the
// frame's command buffer.
func mc_frame_cmd(_ enc: Enc) -> MTLCommandBuffer {
    endBlit(enc)
    endRender(enc)
    return cmd(enc)
}

// ---- the pre command buffer (terrain culling) ----

func mc_pre_end_encoders(_ enc: Enc) {
    if let preBlit = enc.preBlit {
        preBlit.endEncoding()
        enc.preBlit = nil
    }
    if let preCompute = enc.preCompute {
        preCompute.endEncoding()
        enc.preCompute = nil
    }
}

private var lastComputeGroup: Int32 = -1

func mc_last_compute_group() -> Int32 {
    lastComputeGroup
}

func mc_profiled_compute(_ enc: Enc, _ c: MTLCommandBuffer, _ type: MTLDispatchType) -> MTLComputeCommandEncoder {
    autoreleasepool {
        lastComputeGroup = -1
        if let samples = enc.samples, enc.sampleCount + 4 <= Int32(samples.sampleCount) {
            // (as mcs_compute_begin: start and end in the "vertex" slots of the encoder's group of 4)
            let d = MTLComputePassDescriptor()
            d.dispatchType = type
            d.sampleBufferAttachments[0].sampleBuffer = samples
            d.sampleBufferAttachments[0].startOfEncoderSampleIndex = Int(enc.sampleCount)
            d.sampleBufferAttachments[0].endOfEncoderSampleIndex = Int(enc.sampleCount) + 1
            lastComputeGroup = enc.sampleCount / 4
            let group = enc.sampleCount / 4
            enc.sampleCount += 4
            let ce = c.makeComputeCommandEncoder(descriptor: d)!
            if group < 512 {
                enc.sampleEnc[Int(group)] = ce as AnyObject
                enc.sampleKind[Int(group)] = mcSame(c as AnyObject, enc.pre as AnyObject?)
                    ? CChar(UInt8(ascii: "P")) : CChar(UInt8(ascii: "C"))
            }
            return ce
        }
        return c.makeComputeCommandEncoder(dispatchType: type)!
    }
}

// A blit encoder on c, timestamped like mc_profiled_compute when the encoder log is on (kind 'B'). Retained: the caller releases it.
func mc_profiled_blit(_ enc: Enc, _ c: MTLCommandBuffer) -> MTLBlitCommandEncoder {
    autoreleasepool {
        if let samples = enc.samples, enc.sampleCount + 4 <= Int32(samples.sampleCount) {
            let d = MTLBlitPassDescriptor()
            d.sampleBufferAttachments[0].sampleBuffer = samples
            d.sampleBufferAttachments[0].startOfEncoderSampleIndex = Int(enc.sampleCount)
            d.sampleBufferAttachments[0].endOfEncoderSampleIndex = Int(enc.sampleCount) + 1
            let group = enc.sampleCount / 4
            enc.sampleCount += 4
            let be = c.makeBlitCommandEncoder(descriptor: d)!
            if group < 512 {
                enc.sampleEnc[Int(group)] = be as AnyObject
                enc.sampleKind[Int(group)] = CChar(UInt8(ascii: "B"))
            }
            return be
        }
        return c.makeBlitCommandEncoder()!
    }
}

func mc_pre(_ enc: Enc) -> MTLCommandBuffer {
    if enc.pre == nil {
        autoreleasepool {
            enc.pre = enc.ctx.queue.makeCommandBuffer()
            encCounters[1] += 1
        }
    }
    return enc.pre!
}

func mc_pre_compute(_ enc: Enc) -> MTLComputeCommandEncoder {
    if enc.preCompute == nil {
        mc_pre_end_encoders(enc)
        enc.preCompute = mc_profiled_compute(enc, mc_pre(enc), .serial)
    }
    return enc.preCompute!
}

// A copy that must land before this frame's culling reads the destination (Sodium's geometry uploads and moves).
private func preBlit(_ enc: Enc) -> MTLBlitCommandEncoder {
    if enc.preBlit == nil {
        mc_pre_end_encoders(enc)
        autoreleasepool {
            enc.preBlit = mc_pre(enc).makeBlitCommandEncoder()
        }
    }
    return enc.preBlit!
}

func mc_pre_blit_buffer(_ enc: Enc, _ src: MTLBuffer?, _ srcOffset: UInt64,
                        _ dst: MTLBuffer?, _ dstOffset: UInt64, _ size: UInt64) {
    if diagOn != 0 { diagPreBytes += size }
    if let src, let dst {
        preBlit(enc).copy(from: src, sourceOffset: Int(srcOffset), to: dst,
                          destinationOffset: Int(dstOffset), size: Int(size))
    }
}

func mc_pre_fill(_ enc: Enc, _ buffer: MTLBuffer?, _ offset: UInt64, _ length: UInt64, _ value: Int32) {
    if let buffer {
        preBlit(enc).fill(buffer: buffer, range: Int(offset)..<Int(offset + length),
                          value: UInt8(truncatingIfNeeded: value))
    }
}

// Commits everything recorded so far (the pre command buffer first). Returns the retained main command buffer so Java can
// wait on it (frame pacing, fences); it completes after the pre one.
func mc_enc_commit(_ enc: Enc) -> MTLCommandBuffer {
    var t: Double = 0
    var n: Int = 0
    var big: UInt64 = 0, preBytes: UInt64 = 0, mainBytes: UInt64 = 0
    if diagOn != 0 {
        t = CACurrentMediaTime()
        n = diagSubmit; diagSubmit += 1
        big = diagBigBytes.exchange(0)
        preBytes = diagPreBytes
        mainBytes = diagMainBytes
        diagPreBytes = 0
        diagMainBytes = 0
    }
    if let pre = enc.pre {
        mc_pre_end_encoders(enc)
        if diagOn != 0 {
            pre.addCompletedHandler { cb in diagReport("pre", n, t, big, preBytes, cb) }
        }
        pre.commit()
        enc.pre = nil
    }
    endBlit(enc)
    endRender(enc)
    let c = cmd(enc)
    if diagOn != 0 {
        c.addCompletedHandler { cb in diagReport("main", n, t, big, mainBytes, cb) }
    }
    c.commit()
    if gcOn != 0 {  // -Dmcopt.metal.gpuCount: the next frame's encoders get a new record and frame index
        gcFrame += 1
        gcCurrent = nil
    }
    enc.cmd = nil
    if cpuAhead != 0 && enc.cpuNextPending == 0 {  // opt-in: queue order is commit order, not creation order
        if enc.cpuNextReady == nil { enc.cpuNextReady = DispatchSemaphore(value: 0) }
        enc.cpuNextPending = 1
        let queue = enc.ctx.queue!
        DispatchQueue.global(qos: .userInteractive).async {
            autoreleasepool {
                enc.cpuNext = queue.makeCommandBuffer()
            }
            _ = enc.cpuNextReady?.signal()
        }
    }
    pqSubmit()  // -Dmcopt.metal.presentQueue: the present this frame encoded (nothing without the flag)
    return c
}

func mc_cmd_wait(_ c: MTLCommandBuffer?) { c?.waitUntilCompleted() }
func mc_cmd_done(_ c: MTLCommandBuffer?) -> Int32 {
    (c?.status.rawValue ?? 0) >= MTLCommandBufferStatus.completed.rawValue ? 1 : 0
}
// Nothing recorded since the last commit: no command buffer open (-Dmcopt.cpu.fence).
func mc_enc_empty(_ enc: Enc) -> Int32 { enc.cmd == nil && enc.pre == nil ? 1 : 0 }
func mc_cmd_gpu_us(_ c: MTLCommandBuffer?) -> Double { ((c?.gpuEndTime ?? 0) - (c?.gpuStartTime ?? 0)) * 1e6 }
func mc_cmd_gpu_end(_ c: MTLCommandBuffer?) -> Double { c?.gpuEndTime ?? 0 }
func mc_cmd_gpu_start(_ c: MTLCommandBuffer?) -> Double { c?.gpuStartTime ?? 0 }
func mc_host_seconds() -> Double { CACurrentMediaTime() }
// Opt-in cadence probe. Fixed storage; callbacks never enter Java. Callback time is NOT scanout time.
private let CADENCE_CAPACITY = 1048576
private var cadenceHandler: [UInt64] = Array(repeating: 0, count: CADENCE_CAPACITY)
private var cadencePresented: [UInt64] = Array(repeating: 0, count: CADENCE_CAPACITY)
private let cadenceLock = NSLock()
func mc_cadence_present(_ drawable: CAMetalDrawable?, _ slot: Int32) {
    if slot < 0 || slot >= Int32(CADENCE_CAPACITY) { return }
    let slot = Int(slot)
    drawable?.addPresentedHandler { d in
        cadenceLock.lock()
        cadencePresented[slot] = UInt64(d.presentedTime * 1e9)
        cadenceHandler[slot] = UInt64(CACurrentMediaTime() * 1e9)
        cadenceLock.unlock()
    }
}
func mc_cadence_handler(_ slot: Int32) -> UInt64 {
    if slot < 0 || slot >= Int32(CADENCE_CAPACITY) { return 0 }
    cadenceLock.lock(); defer { cadenceLock.unlock() }
    return cadenceHandler[Int(slot)]
}
func mc_cadence_presented(_ slot: Int32) -> UInt64 {
    if slot < 0 || slot >= Int32(CADENCE_CAPACITY) { return 0 }
    cadenceLock.lock(); defer { cadenceLock.unlock() }
    return cadencePresented[Int(slot)]
}


// ---- profiling: GPU timestamps at every render encoder's stage boundaries, for one submit at a time ----

private var profileCpu0: UInt64 = 0  // MTLTimestamp
private var profileGpu0: UInt64 = 0

func mc_profile_begin(_ enc: Enc, _ maxEncoders: Int32) -> Int32 {
    let device = enc.ctx.device!
    if !device.supportsCounterSampling(.atStageBoundary) { return 0 }
    return autoreleasepool {
        for set in device.counterSets ?? [] {
            if set.name != MTLCommonCounterSet.timestamp.rawValue { continue }
            let d = MTLCounterSampleBufferDescriptor()
            d.counterSet = set
            d.storageMode = .shared
            d.sampleCount = Int(maxEncoders) * 4
            enc.samples = try? device.makeCounterSampleBuffer(descriptor: d)
            enc.sampleCount = 0
            // calibrated once: the rate in mc_profile_read only gets better with a longer baseline, and the encoder log's absolute times
            // (mc_profile_read_abs) stay comparable across submits
            if profileGpu0 == 0 {
                (profileCpu0, profileGpu0) = device.sampleTimestamps()
            }
            return enc.samples != nil ? 1 : 0
        }
        return 0
    }
}

// Detaches the profiled submit's samples; call just before its commit, read them with mc_profile_read after it completes.
func mc_profile_end(_ enc: Enc, _ count: UnsafeMutablePointer<Int32>?) -> MTLCounterSampleBuffer? {
    let s = enc.samples
    count?.pointee = enc.sampleCount
    enc.samples = nil
    return s
}

// out: per encoder {vertex start, vertex end, fragment start, fragment end} in µs from the first sample (-1 = stage didn't run).
// Releases s (the @_cdecl wrapper balances the caller's retain).
func mc_profile_read(_ ctx: Ctx, _ s: MTLCounterSampleBuffer?, _ count: Int32,
                     _ out: UnsafeMutablePointer<Double>?) {
    var cpu1: UInt64 = 0, gpu1: UInt64 = 0
    (cpu1, gpu1) = ctx.device.sampleTimestamps()
    // Timestamps are in GPU ticks; the CPU side of the calibration pair is in nanoseconds.
    let usPerTick = Double(cpu1 &- profileCpu0) / Double(gpu1 &- profileGpu0) / 1000.0
    autoreleasepool {
        guard let s, let out, count > 0 else { return }
        guard let data = try? s.resolveCounterRange(0..<Int(count)) else { return }
        data.withUnsafeBytes { raw in
            let ts = raw.bindMemory(to: MTLCounterResultTimestamp.self)
            var origin = UInt64.max
            for i in 0..<Int(count) {
                // MTLCounterErrorValue is UINT64_MAX.
                if ts[i].timestamp != UInt64.max && ts[i].timestamp != 0 && ts[i].timestamp < origin {
                    origin = ts[i].timestamp
                }
            }
            for i in 0..<Int(count) {
                out[i] = ts[i].timestamp == UInt64.max || ts[i].timestamp == 0
                    ? -1 : Double(ts[i].timestamp - origin) * usPerTick
            }
        }
    }
}

// The encoder log (-Dmcopt.own.int.encLog): samples in µs since the first profiled submit's calibration (-1 = didn't run), so encoders of
// different submits compare; releases s.
func mc_profile_read_abs(_ ctx: Ctx, _ s: MTLCounterSampleBuffer?, _ count: Int32,
                         _ out: UnsafeMutablePointer<Double>?) {
    var cpu1: UInt64 = 0, gpu1: UInt64 = 0
    (cpu1, gpu1) = ctx.device.sampleTimestamps()
    let usPerTick = Double(cpu1 &- profileCpu0) / Double(gpu1 &- profileGpu0) / 1000.0
    autoreleasepool {
        guard let s, let out, count > 0 else { return }
        guard let data = try? s.resolveCounterRange(0..<Int(count)) else { return }
        data.withUnsafeBytes { raw in
            let ts = raw.bindMemory(to: MTLCounterResultTimestamp.self)
            for i in 0..<Int(count) {
                out[i] = ts[i].timestamp == UInt64.max || ts[i].timestamp == 0
                    ? -1 : Double(Int64(bitPattern: ts[i].timestamp &- profileGpu0)) * usPerTick
            }
        }
    }
}

// Metal memory the device has allocated (bytes): -Dmcopt.metal.atlasDouble logs it around making the second atlas copy.
func mc_device_allocated(_ ctx: Ctx) -> UInt64 { UInt64(ctx.device.currentAllocatedSize) }

func mc_profile_count(_ enc: Enc) -> Int32 { enc.samples != nil ? enc.sampleCount : -1 }

// The encoder log: each profiled group's kind (R render, C compute, P compute in the pre buffer) and Metal label into out (stride bytes
// a group, "K:label"), then lets the encoders go. Call before mc_profile_end.
func mc_profile_labels(_ enc: Enc, _ out: UnsafeMutablePointer<CChar>?, _ stride: Int32, _ max: Int32) {
    let n = enc.sampleCount / 4
    var g: Int32 = 0
    while g < n && g < 512 {
        let e = enc.sampleEnc[Int(g)]
        if g < max, let out, stride > 0 {
            let label = (e as? MTLCommandEncoder)?.label ?? ""
            let kind = enc.sampleKind[Int(g)] != 0 ? enc.sampleKind[Int(g)] : CChar(UInt8(ascii: "?"))
            let text = "\(Character(UnicodeScalar(UInt8(bitPattern: kind)))):\(label)\(enc.sampleInfo[Int(g)])"
            let bytes = Array(text.utf8.prefix(Int(stride) - 1))
            let dst = out + Int(g) * Int(stride)
            for (j, byte) in bytes.enumerated() { dst[j] = CChar(bitPattern: byte) }
            dst[bytes.count] = 0
        }
        enc.sampleEnc[Int(g)] = nil
        enc.sampleKind[Int(g)] = 0
        enc.sampleInfo[Int(g)] = ""
        g += 1
    }
}

func mc_blit_buffer(_ enc: Enc, _ src: MTLBuffer?, _ srcOffset: UInt64,
                    _ dst: MTLBuffer?, _ dstOffset: UInt64, _ size: UInt64) {
    if diagOn != 0 { diagMainBytes += size }
    if let src, let dst {
        blit(enc).copy(from: src, sourceOffset: Int(srcOffset), to: dst,
                       destinationOffset: Int(dstOffset), size: Int(size))
    }
}

func mc_blit_fill(_ enc: Enc, _ buffer: MTLBuffer?, _ offset: UInt64, _ length: UInt64, _ value: Int32) {
    if let buffer {
        blit(enc).fill(buffer: buffer, range: Int(offset)..<Int(offset + length),
                       value: UInt8(truncatingIfNeeded: value))
    }
}

func mc_blit_buffer_to_texture(_ enc: Enc, _ src: MTLBuffer?, _ offset: UInt64,
                               _ bytesPerRow: Int32, _ bytesPerImage: Int32,
                               _ dst: MTLTexture?, _ slice: Int32, _ mip: Int32,
                               _ x: Int32, _ y: Int32, _ w: Int32, _ h: Int32) {
    if let src, let dst {
        blit(enc).copy(from: src, sourceOffset: Int(offset), sourceBytesPerRow: Int(bytesPerRow),
                       sourceBytesPerImage: Int(bytesPerImage),
                       sourceSize: MTLSize(width: Int(w), height: Int(h), depth: 1),
                       to: dst, destinationSlice: Int(slice), destinationLevel: Int(mip),
                       destinationOrigin: MTLOrigin(x: Int(x), y: Int(y), z: 0))
    }
}

func mc_blit_texture_to_buffer(_ enc: Enc, _ src: MTLTexture?, _ mip: Int32,
                               _ x: Int32, _ y: Int32, _ w: Int32, _ h: Int32,
                               _ dst: MTLBuffer?, _ offset: UInt64, _ bytesPerRow: Int32) {
    if let src, let dst {
        blit(enc).copy(from: src, sourceSlice: 0, sourceLevel: Int(mip),
                       sourceOrigin: MTLOrigin(x: Int(x), y: Int(y), z: 0),
                       sourceSize: MTLSize(width: Int(w), height: Int(h), depth: 1),
                       to: dst, destinationOffset: Int(offset), destinationBytesPerRow: Int(bytesPerRow),
                       destinationBytesPerImage: Int(bytesPerRow) * Int(h))
    }
}

func mc_blit_texture_to_texture(_ enc: Enc, _ src: MTLTexture?, _ dst: MTLTexture?, _ mip: Int32,
                                _ dx: Int32, _ dy: Int32, _ sx: Int32, _ sy: Int32, _ w: Int32, _ h: Int32) {
    if let src, let dst {
        blit(enc).copy(from: src, sourceSlice: 0, sourceLevel: Int(mip),
                       sourceOrigin: MTLOrigin(x: Int(sx), y: Int(sy), z: 0),
                       sourceSize: MTLSize(width: Int(w), height: Int(h), depth: 1),
                       to: dst, destinationSlice: 0, destinationLevel: Int(mip),
                       destinationOrigin: MTLOrigin(x: Int(dx), y: Int(dy), z: 0))
    }
}

private func sameTargets(_ enc: Enc, _ count: Int32, _ colors: [MTLTexture?],
                         _ clears: UnsafePointer<Float>?, _ depth: MTLTexture?) -> Bool {
    if enc.render == nil || count != enc.colorCount
        || !mcSame(depth as AnyObject?, enc.depth as AnyObject?) { return false }
    for i in 0..<Int(count) {
        if !mcSame(colors[i] as AnyObject?, enc.colors[i] as AnyObject?)
            || clears == nil || clears![i * 5] != 0 { return false }
    }
    return true
}

// opt-in (-Dmcopt.cpu.pass, set by mc_cpu_flags at device creation; off: everything below runs as before).
// bit 0: foldDepthClear finds its pipeline by the attachments' pixel formats in a small table before building the string key
// (the pipeline is the same object: the table only remembers what clearPipelines returned, and clearPipelines never drops an
// entry); mc_render_begin fills one kept MTLRenderPassDescriptor, every field it may hold reset, instead of a new one per pass
// (Metal copies the descriptor when it makes the encoder).
private var cpuPass: Int32 = 0

func mc_cpu_flags(_ flags: Int32) {
    cpuPass = flags & 1
    cpuAhead = flags >> 1 & 1
}

private let FOLD_SLOTS = 16
private final class FoldSlot {
    var ctx: Ctx?
    var depth: MTLPixelFormat = .invalid
    var count: Int32 = 0
    var colors: [MTLPixelFormat] = Array(repeating: .invalid, count: MAX_COLORS)
    weak var pso: MTLRenderPipelineState?  // not retained: owned by the pipeline cache, which keeps every entry
}
private var foldSlots: [FoldSlot] = (0..<FOLD_SLOTS).map { _ in FoldSlot() }
private var foldUsed = 0
// The original kept fold pipelines in ctx.clearPipelines under an NSString
// key ("fold %lu ..."); McMetalTypes keys that dictionary by NSNumber, so
// they live in this side cache under the same string (prefixed with the
// ctx identity the per-ctx dictionary used to imply).
private var foldPipelines: [String: MTLRenderPipelineState] = [:]

private func foldFind(_ enc: Enc) -> MTLRenderPipelineState? {
    let depth = enc.depth?.pixelFormat ?? .invalid
    for s in 0..<foldUsed {
        if !mcSame(foldSlots[s].ctx as AnyObject?, enc.ctx as AnyObject?)
            || foldSlots[s].depth != depth || foldSlots[s].count != enc.colorCount { continue }
        var i = 0
        while i < Int(enc.colorCount) {
            if foldSlots[s].colors[i] != (enc.colors[i]?.pixelFormat ?? .invalid) { break }
            i += 1
        }
        if i == Int(enc.colorCount) { return foldSlots[s].pso }
    }
    return nil
}

private func foldKeep(_ enc: Enc, _ pso: MTLRenderPipelineState?) {
    guard let pso, foldUsed != FOLD_SLOTS else { return }
    foldSlots[foldUsed].ctx = enc.ctx
    foldSlots[foldUsed].depth = enc.depth?.pixelFormat ?? .invalid
    foldSlots[foldUsed].count = enc.colorCount
    for i in 0..<Int(enc.colorCount) {
        foldSlots[foldUsed].colors[i] = enc.colors[i]?.pixelFormat ?? .invalid
    }
    foldSlots[foldUsed].pso = pso
    foldUsed += 1
}

// Clears the open encoder's depth attachment in place with a depth-only full-screen triangle: cheaper than ending the encoder,
// which would store every attachment and load them all back for the next pass.
private func foldDepthClear(_ enc: Enc, _ depthValue: Float, _ width: Int32, _ height: Int32) {
    let ctx = enc.ctx!
    enc.tlDepthWritten = 1
    autoreleasepool {
        var pso: MTLRenderPipelineState? = cpuPass != 0 ? foldFind(enc) : nil  // opt-in
        if pso == nil {
            var key = "\(ObjectIdentifier(ctx)) fold \(enc.depth?.pixelFormat.rawValue ?? 0)"
            for i in 0..<Int(enc.colorCount) {
                key += " \(enc.colors[i]?.pixelFormat.rawValue ?? 0)"
            }
            pso = foldPipelines[key]
            if pso == nil {
                let pd = MTLRenderPipelineDescriptor()
                pd.vertexFunction = ctx.builtins.makeFunction(name: "clear_vs")
                for i in 0..<Int(enc.colorCount) {
                    guard let color = enc.colors[i] else { continue }
                    pd.colorAttachments[i].pixelFormat = color.pixelFormat
                    pd.colorAttachments[i].writeMask = []
                }
                pd.depthAttachmentPixelFormat = enc.depth?.pixelFormat ?? .invalid
                pso = try? ctx.device.makeRenderPipelineState(descriptor: pd)
                if let pso { foldPipelines[key] = pso }
            }
            if cpuPass != 0 { foldKeep(enc, pso) }
        }
        if let pso, let render = enc.render {
            var c: (Float, Float, Float, Float, Float, Float, Float, Float) =
                (0, 0, 0, 0, depthValue, 0, 0, 0)  // {color[4], depth, pad[3]}
            render.setRenderPipelineState(pso)
            render.setDepthStencilState(ctx.depthWrite)
            render.setCullMode(.none)
            render.setTriangleFillMode(.fill)
            render.setDepthBias(0, slopeScale: 0, clamp: 0)
            render.setScissorRect(MTLScissorRect(x: 0, y: 0, width: Int(width), height: Int(height)))
            render.setVertexBytes(&c, length: MemoryLayout.size(ofValue: c), index: 0)
            render.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
    }
    enc.dead &= ~DEAD_DEPTH
}

// Opens `render` on rp (with the profiling timestamps, while profiling) at enc's viewport size.
private func openRender(_ enc: Enc, _ rp: MTLRenderPassDescriptor) {
    if let samples = enc.samples, enc.sampleCount + 4 <= Int32(samples.sampleCount) {
        let s = rp.sampleBufferAttachments[0]!
        s.sampleBuffer = samples
        s.startOfVertexSampleIndex = Int(enc.sampleCount)
        s.endOfVertexSampleIndex = Int(enc.sampleCount) + 1
        s.startOfFragmentSampleIndex = Int(enc.sampleCount) + 2
        s.endOfFragmentSampleIndex = Int(enc.sampleCount) + 3
        enc.sampleCount += 4
    }
    let renderGroup: Int32 = (enc.samples != nil
        && mcSame(rp.sampleBufferAttachments[0].sampleBuffer as AnyObject?, enc.samples as AnyObject?))
        ? enc.sampleCount / 4 - 1 : -1
    let counted = gcOn != 0 && gcFrame % gcEvery == 0  // -Dmcopt.metal.gpuCount: see GPU counting above; nothing without the flag
    if counted { gcBeforeOpen(enc, rp, cmd(enc)) }
    else if gcOn != 0 { rp.visibilityResultBuffer = nil }  // a frame between counted ones (a kept descriptor may still name the buffer)
    enc.render = cmd(enc).makeRenderCommandEncoder(descriptor: rp)
    if renderGroup >= 0 && renderGroup < 512 {
        enc.sampleEnc[Int(renderGroup)] = enc.render as AnyObject?  // (the encoder itself, before any counting wrapper)
        enc.sampleKind[Int(renderGroup)] = CChar(UInt8(ascii: "R"))
        let t0 = rp.colorAttachments[0].texture ?? rp.depthAttachment.texture
        let load = rp.colorAttachments[0].texture != nil
            ? rp.colorAttachments[0].loadAction : rp.depthAttachment.loadAction
        enc.sampleInfo[Int(renderGroup)] = String(
            " [\(t0?.width ?? 0)x\(t0?.height ?? 0) L\(load.rawValue)\(rp.depthAttachment.texture != nil ? " +depth" : "")"
                .prefix(47))
    }
    if counted, let real = enc.render { enc.render = gcWrap(enc, real, cmd(enc)) }
    enc.renderGroup = renderGroup
    enc.renderSerial &+= 1
    if rpLog != 0 {
        mcPrintf("mcopt-metal rp open #%d\n", Int32(bitPattern: enc.renderSerial))
        for i in 0..<8 {
            if let texture = rp.colorAttachments[i].texture {
                rpLogTex("color", i, texture, rpLoad(rp.colorAttachments[i].loadAction))
            }
        }
        if let texture = rp.depthAttachment.texture {
            rpLogTex("depth", 0, texture, rpLoad(rp.depthAttachment.loadAction))
        }
        fflush(stdout)
    }
    enc.render?.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(enc.width),
                                        height: Double(enc.height), znear: 0, zfar: 1))
    enc.render?.setFrontFacing(.clockwise)  // vertex Y is flipped to keep GL/Vulkan row order, which mirrors winding too
    enc.tlDepthCleared = (rp.depthAttachment.texture != nil
        && rp.depthAttachment.loadAction == .clear) ? 1 : 0
    enc.tlDepthClearValue = Float(rp.depthAttachment.clearDepth)
    enc.tlDepthWritten = 0
}

// mc_tl_restart's attachment guard: 0 when the open render encoder is the standard pass a restart is known to keep exact (every colour a
// memory-backed single-sample 2D texture, depth a memory-backed single-sample Depth32Float, nothing marked dead: a pending discard would
// store don't-care and the reopened encoder would load garbage); else why not: 1 nothing open, 2 no colour, 3 a colour memoryless,
// 4 a colour multisampled or not 2D, 5 no depth, 6 depth not Depth32Float, 7 depth memoryless or multisampled, 8 a pending discard.
// (The backend binds no resolve or stencil attachments.)
func mc_tl_restart_ok(_ enc: Enc) -> Int32 {
    if enc.render == nil { return 1 }
    var colours = 0
    for i in 0..<Int(enc.colorCount) {
        guard let t = enc.colors[i] else { continue }
        colours += 1
        if t.storageMode == .memoryless { return 3 }
        if t.sampleCount != 1 || t.textureType != .type2D { return 4 }
    }
    if colours == 0 { return 2 }
    guard let depth = enc.depth else { return 5 }
    if depth.pixelFormat != .depth32Float { return 6 }
    if depth.storageMode == .memoryless || depth.sampleCount != 1 { return 7 }
    if enc.dead != 0 { return 8 }
    return 0
}

// mc_tl_restart: the open render encoder ended and reopened on the same attachments, colours loaded back, so the draws before and
// after are passes of their own (a pass's fragments start after all its vertex work; -Dmcopt.own.tl.a1Split splits phase A's first
// part this way). mode 2: when the encoder opened with its depth cleared and nothing in it wrote depth since, the depth still holds
// that clear value: it isn't stored and the new encoder clears it to the same value. Otherwise (mode 1) depth is stored and loaded.
// Returns 0 nothing open, 1 reopened (depth kept), 2 reopened (depth cleared again).
func mc_tl_restart(_ enc: Enc, _ mode: Int32) -> Int32 {
    if enc.render == nil || mc_tl_restart_ok(enc) != 0 { return 0 }  // (not a supported pass: the caller's draws stay in this encoder)
    let dead: Int32 = (mode == 2 && enc.depth != nil && enc.tlDepthCleared != 0
        && enc.tlDepthWritten == 0) ? 1 : 0
    let v = enc.tlDepthClearValue
    if dead != 0 { enc.dead |= DEAD_DEPTH }
    endRender(enc)
    endBlit(enc)
    autoreleasepool {
        let rp = MTLRenderPassDescriptor()
        for i in 0..<Int(enc.colorCount) {
            guard let color = enc.colors[i] else { continue }
            rp.colorAttachments[i].texture = color
            rp.colorAttachments[i].loadAction = color.storageMode == .memoryless ? .dontCare : .load
            rp.colorAttachments[i].storeAction = .unknown
        }
        if let depth = enc.depth {
            rp.depthAttachment.texture = depth
            rp.depthAttachment.loadAction = dead != 0 ? .clear : .load
            rp.depthAttachment.clearDepth = Double(v)
            rp.depthAttachment.storeAction = .unknown
        }
        openRender(enc, rp)
    }
    return 1 + dead
}

// opt-in (cpuPass): enc's kept pass descriptor with every field mc_render_begin or openRender may have set on it
// before back at its default, except the attachments this pass sets anyway (colors it names, depth when it has one).
private func keptPass(_ enc: Enc, _ count: Int32, _ colors: [MTLTexture?],
                      _ depth: MTLTexture?) -> MTLRenderPassDescriptor {
    let rp: MTLRenderPassDescriptor
    if let kept = enc.cpuPassDesc {
        rp = kept
    } else {
        rp = MTLRenderPassDescriptor()
        enc.cpuPassDesc = rp
    }
    let was = enc.cpuPassColors
    for i in 0..<Int(was) {
        if i < Int(count) && colors[i] != nil { continue }
        let c = rp.colorAttachments[i]!
        c.texture = nil
        c.loadAction = .dontCare
        c.storeAction = .dontCare
        c.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
    }
    enc.cpuPassColors = count
    if depth == nil {
        let d = rp.depthAttachment!
        d.texture = nil
        d.loadAction = .dontCare
        d.storeAction = .dontCare
        d.clearDepth = 1.0
    }
    rp.renderTargetWidth = 0
    rp.renderTargetHeight = 0
    rp.defaultRasterSampleCount = 0
    if enc.cpuPassSampled != 0 {
        let sb = rp.sampleBufferAttachments[0]!
        sb.sampleBuffer = nil
        // MTLCounterDontSample: all-ones, -1 as the signed Swift index.
        sb.startOfVertexSampleIndex = -1
        sb.endOfVertexSampleIndex = -1
        sb.startOfFragmentSampleIndex = -1
        sb.endOfFragmentSampleIndex = -1
        enc.cpuPassSampled = 0
    }
    return rp
}

/*
 * Starts a render pass. colors: `count` texture pointers (NULL = unused slot); clears: per color {doClear, r, g, b, a} as floats.
 * Region clears are expressed as a pass that loads, so partial clears go through mc_r_clear_rect.
 * Returns 0 when it opened a new encoder, 1 when the pass continues the open one (same attachments, nothing to clear),
 * 2 when it continues it after clearing depth in place.
 */
func mc_render_begin(_ enc: Enc, _ count: Int32, _ colors: [MTLTexture?],
                     _ clears: UnsafePointer<Float>?,
                     _ depth: MTLTexture?, _ clearDepth: Int32, _ depthValue: Float,
                     _ width: Int32, _ height: Int32) -> Int32 {
    endBlit(enc)
    if sameTargets(enc, count, colors, clears, depth) {
        if clearDepth == 0 { return 1 }
        foldDepthClear(enc, depthValue, width, height)
        return 2
    }
    endRender(enc)
    enc.colorCount = count
    for i in 0..<Int(count) { enc.colors[i] = colors[i] }
    enc.depth = depth
    autoreleasepool {
        let rp = cpuPass != 0 ? keptPass(enc, count, colors, depth) : MTLRenderPassDescriptor()  // opt-in
        for i in 0..<Int(count) {
            guard let color = colors[i] else { continue }
            let c = rp.colorAttachments[i]!
            c.texture = color
            let cl = clears! + i * 5
            // cl[0]: 0 load, 1 clear, 2 don't care (the pass overwrites every pixel; mcopt.metal.pack's full-screen passes).
            c.loadAction = cl[0] == 2 ? .dontCare : cl[0] != 0 ? .clear : .load
            if c.loadAction == .load && color.storageMode == .memoryless { c.loadAction = .dontCare }
            c.clearColor = MTLClearColor(red: Double(cl[1]), green: Double(cl[2]),
                                         blue: Double(cl[3]), alpha: Double(cl[4]))
            c.storeAction = .unknown  // decided in endRender
        }
        if let depth {
            rp.depthAttachment.texture = depth
            rp.depthAttachment.loadAction = clearDepth != 0 ? .clear : .load
            rp.depthAttachment.clearDepth = Double(depthValue)
            rp.depthAttachment.storeAction = .unknown
        }
        if count == 0 && depth == nil {
            rp.renderTargetWidth = Int(width)
            rp.renderTargetHeight = Int(height)
            rp.defaultRasterSampleCount = 1
        }
        enc.width = width
        enc.height = height
        openRender(enc, rp)
        if cpuPass != 0 && enc.samples != nil { enc.cpuPassSampled = 1 }
    }
    return 0
}

// -Dmcopt.metal.passTest=N,MODE (measurement only): N empty render passes at the head of the frame (every 20th), profiled like the frame's
// own (encoder log). MODE bits: 1 a depth attachment too, 2 each pass in its own command buffer (committed at once), 4 the passes target
// mips 0..N-1 of one texture (else N separate 256x32 textures), 8 load instead of clear, 16 the test textures untracked (no hazard tracking).
private var ptColor: [MTLTexture?] = Array(repeating: nil, count: 16)
private var ptDepth: [MTLTexture?] = Array(repeating: nil, count: 16)
private var ptMipColor: MTLTexture?
private var ptMipDepth: MTLTexture?
private var ptMode: Int32 = -1
private func ptTexture(_ ctx: Ctx, _ format: MTLPixelFormat, _ w: Int, _ h: Int,
                       _ mips: Int32, _ untracked: Bool) -> MTLTexture? {
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h,
                                                     mipmapped: mips > 1)
    if mips > 1 { d.mipmapLevelCount = Int(mips) }
    d.usage = [.renderTarget, .shaderRead]
    d.storageMode = .private
    if untracked { d.hazardTrackingMode = .untracked }
    return ctx.device.makeTexture(descriptor: d)
}
func mc_pass_test(_ enc: Enc, _ nIn: Int32, _ mode: Int32) {
    if nIn <= 0 { return }
    let n = nIn > 8 ? 8 : nIn
    let ctx = enc.ctx!
    autoreleasepool {
        if ptMode != mode {
            let un = (mode & 16) != 0
            for i in 0..<16 {
                ptColor[i] = ptTexture(ctx, .rgba8Unorm, 256, 32, 1, un)
                ptDepth[i] = ptTexture(ctx, .depth32Float, 256, 32, 1, un)
            }
            ptMipColor = ptTexture(ctx, .rgba8Unorm, 2048, 2048, 9, un)
            ptMipDepth = nil
            ptMode = mode
        }
        endRender(enc)
        endBlit(enc)
        for i in 0..<Int(n) {
            let rp = MTLRenderPassDescriptor()
            guard let c = (mode & 4) != 0 ? ptMipColor : ptColor[i] else { continue }
            rp.colorAttachments[0].texture = c
            if (mode & 4) != 0 { rp.colorAttachments[0].level = i }
            rp.colorAttachments[0].loadAction = (mode & 8) != 0 ? .load : .clear
            rp.colorAttachments[0].storeAction = .store
            if (mode & 1) != 0 && (mode & 4) == 0 {
                rp.depthAttachment.texture = ptDepth[i]
                rp.depthAttachment.loadAction = .clear
                rp.depthAttachment.storeAction = .store
            }
            var group: Int32 = -1
            if let samples = enc.samples, enc.sampleCount + 4 <= Int32(samples.sampleCount) {
                let sd = rp.sampleBufferAttachments[0]!
                sd.sampleBuffer = samples
                sd.startOfVertexSampleIndex = Int(enc.sampleCount)
                sd.endOfVertexSampleIndex = Int(enc.sampleCount) + 1
                sd.startOfFragmentSampleIndex = Int(enc.sampleCount) + 2
                sd.endOfFragmentSampleIndex = Int(enc.sampleCount) + 3
                group = enc.sampleCount / 4
                enc.sampleCount += 4
            }
            let cb = (mode & 2) != 0 ? ctx.queue.makeCommandBuffer() : cmd(enc)
            let re = cb?.makeRenderCommandEncoder(descriptor: rp)
            re?.label = "passtest"
            if group >= 0 && group < 512 {
                enc.sampleEnc[Int(group)] = re as AnyObject?
                enc.sampleKind[Int(group)] = CChar(UInt8(ascii: "R"))
                let shift = (mode & 4) != 0 ? i : 0
                enc.sampleInfo[Int(group)] = String(
                    " [\(c.width >> shift)x\(c.height >> shift) m\((mode & 4) != 0 ? i : 0) L\((mode & 8) != 0 ? 1 : 2)\(rp.depthAttachment.texture != nil ? " +depth" : "") S1]"
                        .prefix(47))
            }
            re?.endEncoding()
            if (mode & 2) != 0 { cb?.commit() }
        }
    }
}

// Terrain occlusion (mcterrain.m) only: ends the open render encoder with every live attachment stored and returns a
// concurrent compute encoder (dispatches overlap unless a barrier orders them) for work that reads them; mc_render_resume
// then reopens the pass on the same attachments with their contents loaded back. The reopened encoder has no state but the
// viewport and winding: the caller rebinds the rest.
func mc_render_suspend(_ enc: Enc) -> MTLComputeCommandEncoder {
    if rpLog != 0 { mcPrintf("mcopt-metal rp suspend (a split: compute between the pass's encoders)\n") }
    endRender(enc)
    endBlit(enc)  // MetalTerrain's held arena copies, recorded just before
    return mc_profiled_compute(enc, cmd(enc), .concurrent)
}

func mc_render_resume(_ enc: Enc, _ compute: MTLComputeCommandEncoder?) {
    compute?.endEncoding()
    // The @_cdecl wrapper balances the retain mc_render_suspend handed out.
    autoreleasepool {
        let rp = MTLRenderPassDescriptor()
        for i in 0..<Int(enc.colorCount) {
            guard let color = enc.colors[i] else { continue }
            rp.colorAttachments[i].texture = color
            rp.colorAttachments[i].loadAction = color.storageMode == .memoryless ? .dontCare : .load
            rp.colorAttachments[i].storeAction = .unknown
        }
        if let depth = enc.depth {
            rp.depthAttachment.texture = depth
            rp.depthAttachment.loadAction = .load
            rp.depthAttachment.storeAction = .unknown
        }
        openRender(enc, rp)
    }
}

func mc_r_pipeline(_ enc: Enc, _ pso: MTLRenderPipelineState?, _ depth: MTLDepthStencilState?,
                   _ cull: Int32, _ wireframe: Int32,
                   _ biasConstant: Float, _ biasSlope: Float, _ primitive: Int32) {
    let r = enc.render
    if let pso { r?.setRenderPipelineState(pso) }
    if let depth { r?.setDepthStencilState(depth) }
    if let depth, let label = depth.label, !label.isEmpty {
        enc.tlDepthWritten = 1  // (a writing depth state: mc_depth_state_new labels it)
    }
    r?.setCullMode(cull != 0 ? .back : .none)
    r?.setTriangleFillMode(wireframe != 0 ? .lines : .fill)
    r?.setDepthBias(biasConstant, slopeScale: biasSlope, clamp: 0)
    fanByEnc[ObjectIdentifier(enc)] = primitive == FAN_PRIMITIVE
    enc.primitive = mcEnum(primitive, .triangle)
}

func mc_r_buffer(_ enc: Enc, _ index: Int32, _ buffer: MTLBuffer?, _ offset: UInt64) {
    enc.render?.setVertexBuffer(buffer, offset: Int(offset), index: Int(index))
    enc.render?.setFragmentBuffer(buffer, offset: Int(offset), index: Int(index))
}

func mc_r_vertex_buffer(_ enc: Enc, _ index: Int32, _ buffer: MTLBuffer?, _ offset: UInt64) {
    enc.render?.setVertexBuffer(buffer, offset: Int(offset), index: Int(index))
}

func mc_r_bytes(_ enc: Enc, _ index: Int32, _ bytesIn: UnsafeRawPointer?, _ lengthIn: Int32) {
    // A uniform block's std140 size isn't always a multiple of 16, but the translated MSL struct is (its alignment): bind the
    // struct's size, zero-padded. Every member keeps its bytes; only the struct's tail padding was outside (Metal API validation:
    // "has space for N bytes, but argument has a length(N+4..8)").
    guard let bytes = bytesIn else { return }
    let length = lengthIn
    let padded = (length + 15) & ~15
    var tmp = [UInt8](repeating: 0, count: 4096)
    if padded != length && padded <= Int32(tmp.count) {
        tmp.withUnsafeMutableBytes { dst in
            dst.baseAddress!.copyMemory(from: bytes, byteCount: Int(length))
            memset(dst.baseAddress! + Int(length), 0, Int(padded - length))
        }
        tmp.withUnsafeBytes { src in
            enc.render?.setVertexBytes(src.baseAddress!, length: Int(padded), index: Int(index))
            enc.render?.setFragmentBytes(src.baseAddress!, length: Int(padded), index: Int(index))
        }
        return
    }
    enc.render?.setVertexBytes(bytes, length: Int(length), index: Int(index))
    enc.render?.setFragmentBytes(bytes, length: Int(length), index: Int(index))
}

func mc_r_texture(_ enc: Enc, _ index: Int32, _ texture: MTLTexture?, _ sampler: MTLSamplerState?) {
    enc.render?.setVertexTexture(texture, index: Int(index))
    enc.render?.setFragmentTexture(texture, index: Int(index))
    if let sampler {
        enc.render?.setVertexSamplerState(sampler, index: Int(index))
        enc.render?.setFragmentSamplerState(sampler, index: Int(index))
    }
}

func mc_r_scissor(_ enc: Enc, _ x: Int32, _ y: Int32, _ w: Int32, _ h: Int32) {
    enc.render?.setScissorRect(MTLScissorRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h)))
}

// A buffer the vertex stage reaches through a GPU address stored in another buffer (bindless) must be made resident.
func mc_r_use(_ enc: Enc, _ buffer: MTLBuffer?) {
    if let buffer {
        enc.render?.useResource(buffer, usage: .read, stages: .vertex)
    }
}
func mc_r_index(_ enc: Enc, _ buffer: MTLBuffer?, _ intIndices: Int32) {
    enc.indexBuffer = buffer
    enc.indexType = intIndices != 0 ? .uint32 : .uint16
    enc.indexSize = intIndices != 0 ? 4 : 2
}

private func drawFan(_ enc: Enc, _ firstVertex: Int32, _ vertexCount: Int32,
                     _ instances: Int32, _ firstInstance: Int32) {
    if vertexCount < 3 { return }
    enc.render?.drawIndexedPrimitives(type: .triangle, indexCount: Int(vertexCount - 2) * 3,
                                      indexType: .uint32, indexBuffer: enc.ctx.fanIndices,
                                      indexBufferOffset: 0, instanceCount: Int(instances),
                                      baseVertex: Int(firstVertex), baseInstance: Int(firstInstance))
}

func mc_r_draw(_ enc: Enc, _ vertexCount: Int32, _ instances: Int32,
               _ firstVertex: Int32, _ firstInstance: Int32) {
    if mcIsFan(enc) {
        drawFan(enc, firstVertex, vertexCount, instances, firstInstance)
        return
    }
    enc.render?.drawPrimitives(type: enc.primitive, vertexStart: Int(firstVertex),
                               vertexCount: Int(vertexCount), instanceCount: Int(instances),
                               baseInstance: Int(firstInstance))
}

func mc_r_draw_indexed(_ enc: Enc, _ indexCount: Int32, _ instances: Int32,
                       _ firstIndex: Int32, _ baseVertex: Int32, _ firstInstance: Int32) {
    // Indexed fans only come with the game's sequential index buffer, so index i is vertex i.
    if mcIsFan(enc) {
        drawFan(enc, baseVertex + firstIndex, indexCount, instances, firstInstance)
        return
    }
    guard let indexBuffer = enc.indexBuffer else { return }
    enc.render?.drawIndexedPrimitives(type: enc.primitive, indexCount: Int(indexCount),
                                      indexType: enc.indexType, indexBuffer: indexBuffer,
                                      indexBufferOffset: Int(firstIndex) * Int(enc.indexSize),
                                      instanceCount: Int(instances), baseVertex: Int(baseVertex),
                                      baseInstance: Int(firstInstance))
}

// params: drawCount × {firstIndex, indexCount, vertexOffset} (VkMultiDrawIndexedInfoEXT layout).
func mc_r_multi_draw_indexed(_ enc: Enc, _ paramsIn: UnsafePointer<Int32>?,
                             _ drawCount: Int32, _ instances: Int32, _ firstInstance: Int32) {
    guard let paramsIn, let indexBuffer = enc.indexBuffer else { return }
    var params = paramsIn
    for _ in 0..<drawCount {
        enc.render?.drawIndexedPrimitives(type: mcPrimitive(enc), indexCount: Int(params[1]),
                                          indexType: enc.indexType, indexBuffer: indexBuffer,
                                          indexBufferOffset: Int(params[0]) * Int(enc.indexSize),
                                          instanceCount: Int(instances), baseVertex: Int(params[2]),
                                          baseInstance: Int(firstInstance))
        params += 3
    }
}

// GL-style separate arrays: byte offsets into the index buffer, index counts, base vertices.
func mc_r_multi_draw_indexed_separate(_ enc: Enc, _ offsets: UnsafePointer<UInt64>?,
                                      _ counts: UnsafePointer<Int32>?,
                                      _ baseVertices: UnsafePointer<Int32>?, _ drawCount: Int32) {
    guard let offsets, let counts, let baseVertices, let indexBuffer = enc.indexBuffer else { return }
    for i in 0..<Int(drawCount) {
        enc.render?.drawIndexedPrimitives(type: mcPrimitive(enc), indexCount: Int(counts[i]),
                                          indexType: enc.indexType, indexBuffer: indexBuffer,
                                          indexBufferOffset: Int(offsets[i]), instanceCount: 1,
                                          baseVertex: Int(baseVertices[i]), baseInstance: 0)
    }
}

// params: drawCount × {firstVertex, vertexCount} (VkMultiDrawInfoEXT layout).
func mc_r_multi_draw(_ enc: Enc, _ paramsIn: UnsafePointer<Int32>?,
                     _ drawCount: Int32, _ instances: Int32, _ firstInstance: Int32) {
    guard let paramsIn else { return }
    var params = paramsIn
    for _ in 0..<drawCount {
        enc.render?.drawPrimitives(type: mcPrimitive(enc), vertexStart: Int(params[0]),
                                   vertexCount: Int(params[1]), instanceCount: Int(instances),
                                   baseInstance: Int(firstInstance))
        params += 2
    }
}

func mc_r_multi_draw_separate(_ enc: Enc, _ firsts: UnsafePointer<Int32>?,
                              _ counts: UnsafePointer<Int32>?, _ drawCount: Int32) {
    guard let firsts, let counts else { return }
    for i in 0..<Int(drawCount) {
        enc.render?.drawPrimitives(type: mcPrimitive(enc), vertexStart: Int(firsts[i]),
                                   vertexCount: Int(counts[i]))
    }
}

func mc_r_draw_indexed_indirect(_ enc: Enc, _ buffer: MTLBuffer?, _ offset: UInt64, _ drawCount: Int32) {
    guard let buffer, let indexBuffer = enc.indexBuffer else { return }
    for i in 0..<drawCount {
        enc.render?.drawIndexedPrimitives(type: mcPrimitive(enc), indexType: enc.indexType,
                                          indexBuffer: indexBuffer, indexBufferOffset: 0,
                                          indirectBuffer: buffer,
                                          indirectBufferOffset: Int(offset + UInt64(i) * 20))
    }
}

func mc_r_draw_indirect(_ enc: Enc, _ buffer: MTLBuffer?, _ offset: UInt64, _ drawCount: Int32) {
    guard let buffer else { return }
    for i in 0..<drawCount {
        enc.render?.drawPrimitives(type: mcPrimitive(enc), indirectBuffer: buffer,
                                   indirectBufferOffset: Int(offset + UInt64(i) * 16))
    }
}

func mc_r_debug_push(_ enc: Enc, _ label: UnsafePointer<CChar>?) {
    autoreleasepool {
        if let label {
            enc.render?.pushDebugGroup(String(cString: label))
        }
    }
}

func mc_r_debug_pop(_ enc: Enc) { enc.render?.popDebugGroup() }

// Clears part of a color and/or depth texture by drawing a scissored full-screen triangle (Metal can only clear whole attachments).
// depth < 0 leaves the depth texture untouched.
func mc_clear_rect(_ enc: Enc, _ color: MTLTexture?, _ depthTex: MTLTexture?,
                   _ r: Float, _ g: Float, _ b: Float, _ a: Float, _ depth: Float,
                   _ x: Int32, _ y: Int32, _ w: Int32, _ h: Int32, _ mip: Int32) {
    endBlit(enc)
    endRender(enc)
    let ctx = enc.ctx!
    autoreleasepool {
        let key = NSNumber(value: (UInt64(color?.pixelFormat.rawValue ?? 0) << 16)
                           | UInt64(depthTex?.pixelFormat.rawValue ?? 0))
        var pso = ctx.clearPipelines[key]
        if pso == nil {
            let pd = MTLRenderPipelineDescriptor()
            pd.vertexFunction = ctx.builtins.makeFunction(name: "clear_vs")
            pd.fragmentFunction = color != nil ? ctx.builtins.makeFunction(name: "clear_fs") : nil
            if let color { pd.colorAttachments[0].pixelFormat = color.pixelFormat }
            if let depthTex { pd.depthAttachmentPixelFormat = depthTex.pixelFormat }
            pso = try? ctx.device.makeRenderPipelineState(descriptor: pd)
            if let pso { ctx.clearPipelines[key] = pso }
        }
        let rp = MTLRenderPassDescriptor()
        if let color {
            rp.colorAttachments[0].texture = color
            rp.colorAttachments[0].level = Int(mip)
            rp.colorAttachments[0].loadAction = .load
            rp.colorAttachments[0].storeAction = .store
        }
        if let depthTex {
            rp.depthAttachment.texture = depthTex
            rp.depthAttachment.level = Int(mip)
            rp.depthAttachment.loadAction = .load
            rp.depthAttachment.storeAction = .store
        }
        let re = cmd(enc).makeRenderCommandEncoder(descriptor: rp)
        var c: (Float, Float, Float, Float, Float, Float, Float, Float) =
            (r, g, b, a, depth < 0 ? 0 : depth, 0, 0, 0)  // {color[4], depth, pad[3]}
        if let pso { re?.setRenderPipelineState(pso) }
        re?.setDepthStencilState(depth >= 0 ? ctx.depthWrite : ctx.depthKeep)
        re?.setScissorRect(MTLScissorRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h)))
        re?.setVertexBytes(&c, length: MemoryLayout.size(ofValue: c), index: 0)
        re?.setFragmentBytes(&c, length: MemoryLayout.size(ofValue: c), index: 0)
        re?.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        re?.endEncoding()
    }
}

// ---- surface ----

func mc_layer_configure(_ ctx: Ctx, _ layer: CAMetalLayer?, _ width: Int32, _ height: Int32, _ vsync: Int32) {
    guard let layer else { return }
    layer.device = ctx.device
    layer.pixelFormat = .bgra8Unorm
    layer.framebufferOnly = true
    layer.drawableSize = CGSize(width: Double(width), height: Double(height))
    // vsync: bit 0 = display sync; bits 8-15 = maximumDrawableCount (0 = the default, 3; -Dmcopt.metal.drawables)
    #if os(macOS)
    layer.displaySyncEnabled = (vsync & 1) != 0
    #endif
    let drawables = (vsync >> 8) & 0xff
    layer.maximumDrawableCount = drawables == 2 || drawables == 3 ? Int(drawables) : 3
}

// ---- present pacing ----
// Minecraft renders far more frames than the display shows, and every present costs the copy pass in mc_present plus
// WindowServer work. Paced, only the last frame that can still make the next refresh is presented; the others render in
// full and are dropped before the copy, as the compositor would have dropped them. The refresh grid comes from a display
// link on the main display (presented handlers report no presentedTime on some displays, the rig's among them). The lead
// is the measured encode-to-GPU-done time of presented frames plus the caller's margin for the compositor's latch.
private let nextRefresh = McAtomicDouble()
private let refreshPeriod = McAtomicDouble()
private let gpuLatency = McAtomicDouble()
private var pacedFor: Double = 0
private var lastPace: Double = 0
private var frameInterval: Double = 0

#if os(macOS)
// CVDisplayLink: its replacement needs a run loop to deliver on
private var onRefreshHostSeconds: Double = 0
private var displayLink: CVDisplayLink?
private func onRefresh(_ link: CVDisplayLink, _ now: UnsafePointer<CVTimeStamp>,
                       _ next: UnsafePointer<CVTimeStamp>, _ flags: CVOptionFlags,
                       _ outFlags: UnsafeMutablePointer<CVOptionFlags>,
                       _ user: UnsafeMutableRawPointer?) -> CVReturn {
    if onRefreshHostSeconds == 0 {
        var tb = mach_timebase_info_data_t(numer: 0, denom: 0)
        mach_timebase_info(&tb)
        onRefreshHostSeconds = Double(tb.numer) / Double(tb.denom) / 1e9
    }
    nextRefresh.value = Double(next.pointee.hostTime) * onRefreshHostSeconds // host time is CACurrentMediaTime's clock
    refreshPeriod.value = next.pointee.videoTimeScale != 0
        ? Double(next.pointee.videoRefreshPeriod) / Double(next.pointee.videoTimeScale) : 0
    return kCVReturnSuccess
}

private func startDisplayLink() {
    var linkRef: CVDisplayLink?
    if CVDisplayLinkCreateWithCGDisplay(CGMainDisplayID(), &linkRef) != kCVReturnSuccess { return }
    guard let link = linkRef else { return }
    displayLink = link  // runs for the life of the process
    CVDisplayLinkSetOutputCallback(link, onRefresh, nil)
    CVDisplayLinkStart(link)
}
#else
// ios has no CVDisplayLink, use a CADisplayLink on its own thread
final class MCRefreshTarget: NSObject {
    @objc func tick(_ link: CADisplayLink) {
        let period = link.targetTimestamp - link.timestamp
        nextRefresh.value = link.targetTimestamp
        refreshPeriod.value = period > 0 ? period : link.duration
    }
}

private func startDisplayLink() {
    Thread.detachNewThread {
        let t = MCRefreshTarget()
        let l = CADisplayLink(target: t, selector: #selector(MCRefreshTarget.tick(_:)))
        l.add(to: RunLoop.current, forMode: .common)
        withExtendedLifetime((t, l)) {
            CFRunLoopRun()
        }
    }
}
#endif

// 1 if this frame should be presented: it is the first to make some refresh, and the next one, allowing it twice the
// usual frame interval, would miss it. Frame times jitter, so with one interval of slack the frame after a skip often came
// in late and ~1 refresh in 11 got nothing new (55.6 presents/s at 60 Hz); two give 59.7 at the same fps.
// -Dmcopt.metal.paceAdapt (opt-in): the margin learns the compositor's latch from scanout times. Every paced present registers
// a presented handler with the refresh it was aimed at (paceTarget). If the frame reached the screen more than half a refresh
// after that, it missed the latch (on the laptop's 120 Hz panel such a frame shows a refresh late, or ~1.9 ms after the next
// refresh, right before its successor: the paired presents of LATENCY.md lt4), and the lead grows by PACE_UP; a frame on time
// shrinks it by PACE_DOWN. That settles at about PACE_DOWN / PACE_UP (2%) late frames, just at the latch deadline. Without
// scanout times (presentedTime 0, as on the mini's display) nothing changes: the margin stays the caller's.
private var paceAdapt: Int32 = 0
private let paceExtra = McAtomicDouble()  // seconds added to the caller's margin
private var paceTarget: Double = 0         // the refresh the frame being presented was paced for (render thread)
private let PACE_UP = 0.00025
private let PACE_DOWN = 0.000005
private let PACE_EXTRA_MAX = 0.006
func mc_pace_adapt(_ on: Int32) { paceAdapt = on }
func mc_pace_extra_ms() -> Double { paceExtra.value * 1e3 }
private func paceWatch(_ drawable: CAMetalDrawable) {
    if paceAdapt == 0 || paceTarget <= 0 { return }
    let target = paceTarget, period = refreshPeriod.value
    drawable.addPresentedHandler { d in
        let shown = d.presentedTime
        if shown <= 0 || period <= 0 { return }
        var e = paceExtra.value
        e = shown - target > period * 0.5 ? e + PACE_UP : e - PACE_DOWN
        paceExtra.value = e < 0 ? 0 : e > PACE_EXTRA_MAX ? PACE_EXTRA_MAX : e
    }
}

private var paceStarted = false
func mc_pace(_ margin: Double) -> Int32 {
    if !paceStarted {
        paceStarted = true
        startDisplayLink()
    }
    let now = CACurrentMediaTime()
    let anchor = nextRefresh.value
    let period = refreshPeriod.value
    let lead = gpuLatency.value + margin + paceExtra.value
    if lastPace > 0 { frameInterval += (now - lastPace - frameInterval) * 0.1 }
    lastPace = now
    if period <= 0 || now - anchor > 0.25 { return 1 } // no refreshes lately (starting, display asleep): present everything
    let target = anchor + ceil((now + lead - anchor) / period) * period
    if target < pacedFor + period / 2 || now + 2 * frameInterval + lead < target { return 0 }
    pacedFor = target
    paceTarget = target
    return 1
}

// ---- frame limiter wait ----
// Blocks the calling thread for ns on a kernel timer that may not be deferred: NOTE_CRITICAL with zero leeway. The frame
// limiter's own wait (parkNanos) is a normal-urgency timer, which macOS coalesces by up to a quarter of the wait for the
// render thread's latency tier, so a 60 fps cap ran at 51-57 fps and the limiter spun away the rest of each frame.
func mc_sleep_precise(_ ns: Int64) {
    if ns <= 0 { return }
    // The original's __thread kqueue, kept in the thread dictionary.
    var kq = (Thread.current.threadDictionary["mcSleepKq"] as? NSNumber)?.int32Value ?? -1
    if kq < 0 {
        kq = kqueue()
        Thread.current.threadDictionary["mcSleepKq"] = NSNumber(value: kq)
    }
    var ev = kevent64_s(ident: 1, filter: Int16(EVFILT_TIMER),
                        flags: UInt16(EV_ADD | EV_ONESHOT),
                        fflags: UInt32(NOTE_NSECONDS | NOTE_CRITICAL | NOTE_LEEWAY),
                        data: ns, udata: 0, ext: (0, 0))
    var out = kevent64_s(ident: 0, filter: 0, flags: 0, fflags: 0, data: 0, udata: 0, ext: (0, 0))
    if kq < 0 || kevent64(kq, &ev, 1, &out, 1, 0, nil) < 0 {
        var t = timespec(tv_sec: Int(ns / 1000000000), tv_nsec: Int(ns % 1000000000))
        nanosleep(&t, nil)
    }
}

func mc_layer_next(_ layer: CAMetalLayer?) -> CAMetalDrawable? {
    autoreleasepool {
        layer?.nextDrawable()
    }
}

// Draws src into the drawable (flipped back to top-down) and schedules the present on the current command buffer.
func mc_present(_ enc: Enc, _ drawable: CAMetalDrawable?, _ src: MTLTexture?) {
    endBlit(enc)
    endRender(enc)
    guard let drawable else { return }
    autoreleasepool {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        let c = cmd(enc)
        let r = c.makeRenderCommandEncoder(descriptor: rp)
        r?.setRenderPipelineState(enc.ctx.present)
        r?.setFragmentTexture(src, index: 0)
        r?.setFragmentSamplerState(enc.ctx.presentSampler, index: 0)
        r?.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        r?.endEncoding()
        let encodedAt = CACurrentMediaTime()
        c.addCompletedHandler { _ in gpuLatency.ema(toward: CACurrentMediaTime() - encodedAt) }
        paceWatch(drawable)
        c.present(drawable)
    }
}

// ---- present off the frame's command buffer (opt-in: -Dmcopt.metal.presentQueue) ----
// Idea: ByteV0rtex, noahdunnagan/mcopt#2. mc_present encodes the drawable's draw and presentDrawable into the frame's own
// command buffer, so the frame's completion, which the render thread waits on (MAX_IN_FLIGHT retire, the uniform ring's
// fences), is tied to the drawable. Here the frame's command buffer only copies the finished image into a staging slot and
// signals pqEvent; once the frame is committed, a command buffer on a second queue waits for that signal, draws the slot into
// the drawable and presents it. Staging slots are fenced: a slot is busy from the frame that fills it until the present
// command buffer that reads it completes (its completed handler clears the flag). If the next slot is still busy, the frame
// skips its present (returns 0) instead of waiting, so the render thread never blocks here and no slot is overwritten while
// it is read. Single caller (the render thread); the handlers only touch atomics.
private let PQ_SLOTS = 3
private var pqQueue: MTLCommandQueue?
private var pqEvent: MTLEvent?
private var pqValue: UInt64 = 0
private var pqStaging: [MTLTexture?] = Array(repeating: nil, count: PQ_SLOTS)
private let pqBusy: [McAtomicInt32] = (0..<PQ_SLOTS).map { _ in McAtomicInt32() }
private var pqNext = 0
private var pqDrawable: CAMetalDrawable?  // retained: encoded by mc_present_queued, presented by pqSubmit after the commit
private var pqSlot = 0
private var pqWait: UInt64 = 0
private let pqSkipped = McAtomicInt64()
private var pqCtx: Ctx?

// Fills the next staging slot with src in the frame's command buffer and signals pqEvent; the slot index, or -1 if that slot
// is still being read by an earlier present (the caller skips this frame's present).
private func pqFill(_ enc: Enc, _ src: MTLTexture?) -> Int32 {
    endBlit(enc)
    endRender(enc)
    let ctx = enc.ctx!
    pqCtx = ctx
    let k = pqNext
    if pqBusy[k].load() != 0 {
        pqSkipped.add(1)
        return -1
    }
    guard let src else { return -1 }
    autoreleasepool {
        if pqQueue == nil {
            pqQueue = ctx.device.makeCommandQueue()
            pqEvent = ctx.device.makeEvent()
        }
        var st = pqStaging[k]
        if st == nil || st!.width != src.width || st!.height != src.height
            || st!.pixelFormat != src.pixelFormat {
            // not busy: the present that read it has completed
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: src.pixelFormat,
                                                             width: src.width, height: src.height,
                                                             mipmapped: false)
            d.usage = .shaderRead
            d.storageMode = .private
            st = ctx.device.makeTexture(descriptor: d)
            pqStaging[k] = st
        }
        pqBusy[k].store(1)
        pqNext = (k + 1) % PQ_SLOTS
        let b = cmd(enc).makeBlitCommandEncoder()
        if let st {
            b?.copy(from: src, sourceSlice: 0, sourceLevel: 0,
                    sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                    sourceSize: MTLSize(width: src.width, height: src.height, depth: 1),
                    to: st, destinationSlice: 0, destinationLevel: 0,
                    destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        }
        b?.endEncoding()
        pqValue &+= 1
        if let pqEvent {
            cmd(enc).encodeSignalEvent(pqEvent, value: pqValue)
        }
    }
    return Int32(k)
}

// Draws staging slot `slot` into `drawable` on a pqQueue command buffer that first waits for the slot's fill, presents it,
// and frees the slot when the GPU is done with it.
private func pqEncodePresent(_ drawable: CAMetalDrawable, _ slot: Int, _ wait: UInt64, _ queuedAt: Double) {
    let ctx = pqCtx!
    guard let p = pqQueue?.makeCommandBuffer() else { return }
    if let pqEvent {
        p.encodeWaitForEvent(pqEvent, value: wait)
    }
    let rp = MTLRenderPassDescriptor()
    rp.colorAttachments[0].texture = drawable.texture
    rp.colorAttachments[0].loadAction = .dontCare
    rp.colorAttachments[0].storeAction = .store
    let r = p.makeRenderCommandEncoder(descriptor: rp)
    r?.setRenderPipelineState(ctx.present)
    r?.setFragmentTexture(pqStaging[slot], index: 0)
    r?.setFragmentSamplerState(ctx.presentSampler, index: 0)
    r?.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    r?.endEncoding()
    p.addCompletedHandler { _ in
        gpuLatency.ema(toward: CACurrentMediaTime() - queuedAt)
        pqBusy[slot].store(0)
    }
    paceWatch(drawable)
    p.present(drawable)
    p.commit()
}

func mc_present_queued(_ enc: Enc, _ drawable: CAMetalDrawable?, _ src: MTLTexture?) -> Int32 {
    let k = pqFill(enc, src)
    if k < 0 { return 0 }
    if pqDrawable != nil {  // a present encoded but not yet submitted (two in one frame): the newer one wins, free the older slot
        pqBusy[pqSlot].store(0)
    }
    pqDrawable = drawable
    pqSlot = Int(k)
    pqWait = pqValue
    return 1
}

// -Dmcopt.metal.presentQueue=acquire: the drawable is acquired on the present side too, so the render thread never waits in
// nextDrawable. The frame hands its filled slot to pqWorker (a serial queue at user-interactive QoS) after its commit; the
// worker acquires the drawable, registers the scanout probe and encodes the present. One hand-off is held at a time: a
// newer frame's replaces one the worker hasn't taken yet (the older slot is freed, counted in pqDropped).
private var pqWorker: DispatchQueue?
private let pqHandoff = McAtomicUInt64()  // fill value << 2 | slot; 0 = none
private let pqScheduled = McAtomicInt32()
private let pqDropped = McAtomicInt64()
private var pqLayer: CAMetalLayer?
private var pqCadence: [Int] = Array(repeating: 0, count: PQ_SLOTS)
private var pqQueuedAt: [Double] = Array(repeating: 0, count: PQ_SLOTS)
private var pqAcq: UInt64 = 0  // this frame's hand-off, published by pqSubmit after the commit

func mc_present_queued_acquire(_ enc: Enc, _ layer: CAMetalLayer?, _ src: MTLTexture?,
                               _ cadence: Int) -> Int32 {
    let k = pqFill(enc, src)
    if k < 0 { return 0 }
    if pqAcq != 0 { pqBusy[Int(pqAcq & 3)].store(0) }  // two presents in one frame: the newer one wins
    pqLayer = layer
    pqCadence[Int(k)] = cadence
    pqQueuedAt[Int(k)] = CACurrentMediaTime()
    pqAcq = pqValue << 2 | UInt64(k)
    return 1
}

private func pqWork() {
    while true {
        pqScheduled.store(0)
        let h = pqHandoff.exchange(0)
        if h == 0 { return }
        let slot = Int(h & 3)
        let drawable = autoreleasepool { pqLayer?.nextDrawable() }
        guard let drawable else {  // window hidden: drop this present
            pqBusy[slot].store(0)
            continue
        }
        autoreleasepool {
            if pqCadence[slot] >= 0 { mc_cadence_present(drawable, Int32(pqCadence[slot])) }
            pqEncodePresent(drawable, slot, h >> 2, pqQueuedAt[slot])
        }
    }
}

private func pqPublish() {
    let old = pqHandoff.exchange(pqAcq)
    pqAcq = 0
    if old != 0 {
        pqBusy[Int(old & 3)].store(0)
        pqDropped.add(1)
    }
    if pqScheduled.exchange(1) == 0 {
        if pqWorker == nil {
            pqWorker = DispatchQueue(label: "mcopt.present", qos: .userInteractive)
        }
        pqWorker!.async { pqWork() }
    }
}

func mc_present_dropped() -> Int { Int(pqDropped.load()) }

// After the frame's command buffer is committed: the present command buffer on pqQueue (or the hand-off to pqWorker).
private func pqSubmit() {
    if pqAcq != 0 { pqPublish() }
    guard let drawable = pqDrawable else { return }
    autoreleasepool {
        pqEncodePresent(drawable, pqSlot, pqWait, CACurrentMediaTime())
    }
    pqDrawable = nil
}

func mc_present_skipped() -> Int { Int(pqSkipped.load()) }

// ---- C ABI (@_cdecl wrappers) ----
// One wrapper per exported symbol of mcmetal.m, same name and signature
// shape: Ctx*/Enc*/id cross as UnsafeMutableRawPointer? (passRetained
// out, unretained in), int as Int32, long as Int, uint64_t as UInt64.
// The typed functions above carry the same names for Swift callers in
// this module (mc_pre, mc_pre_compute, mc_profiled_compute,
// mc_profiled_blit, mc_last_compute_group, mc_pre_end_encoders,
// mc_render_suspend, mc_blit, mc_set_rp_log, mc_frame_cmd,
// mc_render_resume, and the rest).

@_cdecl("mc_create")
func mc_create_c(_ name: UnsafeMutablePointer<CChar>?, _ nameCap: Int32, _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> UnsafeMutableRawPointer? {
    mcPtr(mc_create(name, nameCap, err, errCap))
}

@_cdecl("mc_max_buffer_length")
func mc_max_buffer_length_c(_ ctx: UnsafeMutableRawPointer?) -> UInt64 {
    guard let ctx: Ctx = mcObj(ctx) else { return 0 }
        return mc_max_buffer_length(ctx)
}

@_cdecl("mc_release")
func mc_release_c(_ obj: UnsafeMutableRawPointer?) {
    guard let obj else { return }
        _ = poolRelease(Unmanaged<AnyObject>.fromOpaque(obj).takeUnretainedValue())
        Unmanaged<AnyObject>.fromOpaque(obj).release()
}

@_cdecl("mc_diag_enable")
func mc_diag_enable_c(_ thresholdMs: Double) {
    mc_diag_enable(thresholdMs)
}

@_cdecl("mc_pool_add")
func mc_pool_add_c(_ ctx: UnsafeMutableRawPointer?, _ size: UInt64, _ delayMs: Int32) -> Int32 {
    guard let ctx: Ctx = mcObj(ctx) else { return 0 }
        return mc_pool_add(ctx, size, delayMs)
}

@_cdecl("mc_pool_take")
func mc_pool_take_c(_ minLength: UInt64, _ maxLength: UInt64) -> UnsafeMutableRawPointer? {
    mcIdPtr(mc_pool_take(minLength, maxLength) as AnyObject?)
}

@_cdecl("mc_texture_resident")
func mc_texture_resident_c(_ ctx: UnsafeMutableRawPointer?, _ texture: UnsafeMutableRawPointer?, _ add: Int32) -> Int32 {
    guard let ctx: Ctx = mcObj(ctx) else { return 0 }
        return mc_texture_resident(ctx, mcIdObj(texture), add)
}

@_cdecl("mc_buffer_length")
func mc_buffer_length_c(_ buffer: UnsafeMutableRawPointer?) -> UInt64 {
    mc_buffer_length(mcIdObj(buffer))
}

@_cdecl("mc_buffer_new")
func mc_buffer_new_c(_ ctx: UnsafeMutableRawPointer?, _ size: UInt64) -> UnsafeMutableRawPointer? {
    guard let ctx: Ctx = mcObj(ctx) else { return nil }
        return mcIdPtr(mc_buffer_new(ctx, size) as AnyObject?)
}

@_cdecl("mc_buffer_private")
func mc_buffer_private_c(_ ctx: UnsafeMutableRawPointer?, _ src: UnsafeMutableRawPointer?, _ size: UInt64) -> UnsafeMutableRawPointer? {
    guard let ctx: Ctx = mcObj(ctx) else { return nil }
        return mcIdPtr(mc_buffer_private(ctx, mcIdObj(src), size) as AnyObject?)
}

@_cdecl("mc_buffer_contents")
func mc_buffer_contents_c(_ buffer: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    mc_buffer_contents(mcIdObj(buffer))
}

@_cdecl("mc_buffer_gpu_address")
func mc_buffer_gpu_address_c(_ buffer: UnsafeMutableRawPointer?) -> UInt64 {
    mc_buffer_gpu_address(mcIdObj(buffer))
}

@_cdecl("mc_texture_new")
func mc_texture_new_c(_ ctx: UnsafeMutableRawPointer?, _ format: Int32, _ width: Int32, _ height: Int32, _ layers: Int32, _ mips: Int32, _ usage: Int32, _ cube: Int32) -> UnsafeMutableRawPointer? {
    guard let ctx: Ctx = mcObj(ctx) else { return nil }
        return mcIdPtr(mc_texture_new(ctx, format, width, height, layers, mips, usage, cube) as AnyObject?)
}

@_cdecl("mc_texture_view")
func mc_texture_view_c(_ texture: UnsafeMutableRawPointer?, _ baseMip: Int32, _ mips: Int32) -> UnsafeMutableRawPointer? {
    mcIdPtr(mc_texture_view(mcIdObj(texture), baseMip, mips) as AnyObject?)
}

@_cdecl("mc_texture_buffer")
func mc_texture_buffer_c(_ ctx: UnsafeMutableRawPointer?, _ buffer: UnsafeMutableRawPointer?, _ format: Int32, _ offset: UInt64, _ length: UInt64, _ texelSize: Int32) -> UnsafeMutableRawPointer? {
    guard let ctx: Ctx = mcObj(ctx) else { return nil }
        return mcIdPtr(mc_texture_buffer(ctx, mcIdObj(buffer), format, offset, length, texelSize) as AnyObject?)
}

@_cdecl("mc_texture_buffer_alignment")
func mc_texture_buffer_alignment_c(_ ctx: UnsafeMutableRawPointer?, _ format: Int32) -> UInt64 {
    guard let ctx: Ctx = mcObj(ctx) else { return 0 }
        return mc_texture_buffer_alignment(ctx, format)
}

@_cdecl("mc_sampler_new")
func mc_sampler_new_c(_ ctx: UnsafeMutableRawPointer?, _ addressU: Int32, _ addressV: Int32, _ minFilter: Int32, _ magFilter: Int32, _ mipFilter: Int32, _ anisotropy: Int32, _ maxLod: Float) -> UnsafeMutableRawPointer? {
    guard let ctx: Ctx = mcObj(ctx) else { return nil }
        return mcIdPtr(mc_sampler_new(ctx, addressU, addressV, minFilter, magFilter, mipFilter, anisotropy, maxLod) as AnyObject?)
}

@_cdecl("mc_library_new")
func mc_library_new_c(_ ctx: UnsafeMutableRawPointer?, _ source: UnsafePointer<CChar>?, _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> UnsafeMutableRawPointer? {
    guard let ctx: Ctx = mcObj(ctx) else { return nil }
        return mcIdPtr(mc_library_new(ctx, source, err, errCap) as AnyObject?)
}

@_cdecl("mc_pipeline_new")
func mc_pipeline_new_c(_ ctx: UnsafeMutableRawPointer?, _ vlib: UnsafeMutableRawPointer?, _ vname: UnsafePointer<CChar>?, _ flib: UnsafeMutableRawPointer?, _ fname: UnsafePointer<CChar>?, _ desc: UnsafePointer<Int32>?, _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> UnsafeMutableRawPointer? {
    guard let ctx: Ctx = mcObj(ctx) else { return nil }
        return mcIdPtr(mc_pipeline_new(ctx, mcIdObj(vlib), vname, mcIdObj(flib), fname, desc, err, errCap) as AnyObject?)
}

@_cdecl("mc_depth_state_new")
func mc_depth_state_new_c(_ ctx: UnsafeMutableRawPointer?, _ compare: Int32, _ write: Int32) -> UnsafeMutableRawPointer? {
    guard let ctx: Ctx = mcObj(ctx) else { return nil }
        return mcIdPtr(mc_depth_state_new(ctx, compare, write) as AnyObject?)
}

@_cdecl("mc_enc_new")
func mc_enc_new_c(_ ctx: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let ctx: Ctx = mcObj(ctx) else { return nil }
        return mcPtr(mc_enc_new(ctx))
}

@_cdecl("mc_enc_counters")
func mc_enc_counters_c(_ out: UnsafeMutablePointer<Int32>?) {
    mc_enc_counters(out)
}

@_cdecl("mc_set_rp_log")
func mc_set_rp_log_c(_ on: Int32) {
    mc_set_rp_log(on)
}

@_cdecl("mc_gpucount_label")
func mc_gpucount_label_c(_ name: UnsafePointer<CChar>?) {
    mc_gpucount_label(name)
}

@_cdecl("mc_gpucount_enable")
func mc_gpucount_enable_c(_ path: UnsafePointer<CChar>?, _ every: Int32, _ groups: Int32) {
    mc_gpucount_enable(path, every, groups)
}

@_cdecl("mc_discard")
func mc_discard_c(_ enc: UnsafeMutableRawPointer?, _ texture: UnsafeMutableRawPointer?) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_discard(enc, mcIdObj(texture))
}

@_cdecl("mc_blit")
func mc_blit_c(_ enc: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let enc: Enc = mcObj(enc) else { return nil }
        return mcIdPtr(mc_blit(enc) as AnyObject)
}

@_cdecl("mc_frame_cmd")
func mc_frame_cmd_c(_ enc: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let enc: Enc = mcObj(enc) else { return nil }
        return mcIdPtr(mc_frame_cmd(enc) as AnyObject)
}

@_cdecl("mc_pre_end_encoders")
func mc_pre_end_encoders_c(_ enc: UnsafeMutableRawPointer?) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_pre_end_encoders(enc)
}

@_cdecl("mc_last_compute_group")
func mc_last_compute_group_c() -> Int32 {
    mc_last_compute_group()
}

@_cdecl("mc_profiled_compute")
func mc_profiled_compute_c(_ enc: UnsafeMutableRawPointer?, _ c: UnsafeMutableRawPointer?, _ type: Int32) -> UnsafeMutableRawPointer? {
    guard let enc: Enc = mcObj(enc), let c: MTLCommandBuffer = mcIdObj(c) else { return nil }
        return mcIdPtr(mc_profiled_compute(enc, c, mcEnum(type, .serial)) as AnyObject)
}

@_cdecl("mc_profiled_blit")
func mc_profiled_blit_c(_ enc: UnsafeMutableRawPointer?, _ c: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let enc: Enc = mcObj(enc), let c: MTLCommandBuffer = mcIdObj(c) else { return nil }
        return mcIdPtr(mc_profiled_blit(enc, c) as AnyObject)
}

@_cdecl("mc_pre")
func mc_pre_c(_ enc: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let enc: Enc = mcObj(enc) else { return nil }
        return mcIdPtr(mc_pre(enc) as AnyObject)
}

@_cdecl("mc_pre_compute")
func mc_pre_compute_c(_ enc: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let enc: Enc = mcObj(enc) else { return nil }
        return mcIdPtr(mc_pre_compute(enc) as AnyObject)
}

@_cdecl("mc_pre_blit_buffer")
func mc_pre_blit_buffer_c(_ enc: UnsafeMutableRawPointer?, _ src: UnsafeMutableRawPointer?, _ srcOffset: UInt64, _ dst: UnsafeMutableRawPointer?, _ dstOffset: UInt64, _ size: UInt64) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_pre_blit_buffer(enc, mcIdObj(src), srcOffset, mcIdObj(dst), dstOffset, size)
}

@_cdecl("mc_pre_fill")
func mc_pre_fill_c(_ enc: UnsafeMutableRawPointer?, _ buffer: UnsafeMutableRawPointer?, _ offset: UInt64, _ length: UInt64, _ value: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_pre_fill(enc, mcIdObj(buffer), offset, length, value)
}

@_cdecl("mc_enc_commit")
func mc_enc_commit_c(_ enc: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let enc: Enc = mcObj(enc) else { return nil }
        return mcIdPtr(mc_enc_commit(enc) as AnyObject)
}

@_cdecl("mc_cmd_wait")
func mc_cmd_wait_c(_ c: UnsafeMutableRawPointer?) {
    mc_cmd_wait(mcIdObj(c))
}

@_cdecl("mc_cmd_done")
func mc_cmd_done_c(_ c: UnsafeMutableRawPointer?) -> Int32 {
    mc_cmd_done(mcIdObj(c))
}

@_cdecl("mc_enc_empty")
func mc_enc_empty_c(_ enc: UnsafeMutableRawPointer?) -> Int32 {
    guard let enc: Enc = mcObj(enc) else { return 0 }
        return mc_enc_empty(enc)
}

@_cdecl("mc_cmd_gpu_us")
func mc_cmd_gpu_us_c(_ c: UnsafeMutableRawPointer?) -> Double {
    mc_cmd_gpu_us(mcIdObj(c))
}

@_cdecl("mc_cmd_gpu_end")
func mc_cmd_gpu_end_c(_ c: UnsafeMutableRawPointer?) -> Double {
    mc_cmd_gpu_end(mcIdObj(c))
}

@_cdecl("mc_cmd_gpu_start")
func mc_cmd_gpu_start_c(_ c: UnsafeMutableRawPointer?) -> Double {
    mc_cmd_gpu_start(mcIdObj(c))
}

@_cdecl("mc_host_seconds")
func mc_host_seconds_c() -> Double {
    mc_host_seconds()
}

@_cdecl("mc_cadence_present")
func mc_cadence_present_c(_ drawable: UnsafeMutableRawPointer?, _ slot: Int32) {
    mc_cadence_present(mcIdObj(drawable), slot)
}

@_cdecl("mc_cadence_handler")
func mc_cadence_handler_c(_ slot: Int32) -> UInt64 {
    mc_cadence_handler(slot)
}

@_cdecl("mc_cadence_presented")
func mc_cadence_presented_c(_ slot: Int32) -> UInt64 {
    mc_cadence_presented(slot)
}

@_cdecl("mc_profile_begin")
func mc_profile_begin_c(_ enc: UnsafeMutableRawPointer?, _ maxEncoders: Int32) -> Int32 {
    guard let enc: Enc = mcObj(enc) else { return 0 }
        return mc_profile_begin(enc, maxEncoders)
}

@_cdecl("mc_profile_end")
func mc_profile_end_c(_ enc: UnsafeMutableRawPointer?, _ count: UnsafeMutablePointer<Int32>?) -> UnsafeMutableRawPointer? {
    guard let enc: Enc = mcObj(enc) else { return nil }
        return mcIdPtr(mc_profile_end(enc, count) as AnyObject?)
}

@_cdecl("mc_profile_read")
func mc_profile_read_c(_ ctx: UnsafeMutableRawPointer?, _ s: UnsafeMutableRawPointer?, _ count: Int32, _ out: UnsafeMutablePointer<Double>?) {
    guard let ctx: Ctx = mcObj(ctx) else { return }
        mc_profile_read(ctx, mcIdObj(s), count, out)
        if let s { Unmanaged<AnyObject>.fromOpaque(s).release() }  // the original released s
}

@_cdecl("mc_profile_read_abs")
func mc_profile_read_abs_c(_ ctx: UnsafeMutableRawPointer?, _ s: UnsafeMutableRawPointer?, _ count: Int32, _ out: UnsafeMutablePointer<Double>?) {
    guard let ctx: Ctx = mcObj(ctx) else { return }
        mc_profile_read_abs(ctx, mcIdObj(s), count, out)
        if let s { Unmanaged<AnyObject>.fromOpaque(s).release() }  // the original released s
}

@_cdecl("mc_device_allocated")
func mc_device_allocated_c(_ ctx: UnsafeMutableRawPointer?) -> UInt64 {
    guard let ctx: Ctx = mcObj(ctx) else { return 0 }
        return mc_device_allocated(ctx)
}

@_cdecl("mc_profile_count")
func mc_profile_count_c(_ enc: UnsafeMutableRawPointer?) -> Int32 {
    guard let enc: Enc = mcObj(enc) else { return -1 }
        return mc_profile_count(enc)
}

@_cdecl("mc_profile_labels")
func mc_profile_labels_c(_ enc: UnsafeMutableRawPointer?, _ out: UnsafeMutablePointer<CChar>?, _ stride: Int32, _ max: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_profile_labels(enc, out, stride, max)
}

@_cdecl("mc_blit_buffer")
func mc_blit_buffer_c(_ enc: UnsafeMutableRawPointer?, _ src: UnsafeMutableRawPointer?, _ srcOffset: UInt64, _ dst: UnsafeMutableRawPointer?, _ dstOffset: UInt64, _ size: UInt64) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_blit_buffer(enc, mcIdObj(src), srcOffset, mcIdObj(dst), dstOffset, size)
}

@_cdecl("mc_blit_fill")
func mc_blit_fill_c(_ enc: UnsafeMutableRawPointer?, _ buffer: UnsafeMutableRawPointer?, _ offset: UInt64, _ length: UInt64, _ value: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_blit_fill(enc, mcIdObj(buffer), offset, length, value)
}

@_cdecl("mc_blit_buffer_to_texture")
func mc_blit_buffer_to_texture_c(_ enc: UnsafeMutableRawPointer?, _ src: UnsafeMutableRawPointer?, _ offset: UInt64, _ bytesPerRow: Int32, _ bytesPerImage: Int32, _ dst: UnsafeMutableRawPointer?, _ slice: Int32, _ mip: Int32, _ x: Int32, _ y: Int32, _ w: Int32, _ h: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_blit_buffer_to_texture(enc, mcIdObj(src), offset, bytesPerRow, bytesPerImage, mcIdObj(dst), slice, mip, x, y, w, h)
}

@_cdecl("mc_blit_texture_to_buffer")
func mc_blit_texture_to_buffer_c(_ enc: UnsafeMutableRawPointer?, _ src: UnsafeMutableRawPointer?, _ mip: Int32, _ x: Int32, _ y: Int32, _ w: Int32, _ h: Int32, _ dst: UnsafeMutableRawPointer?, _ offset: UInt64, _ bytesPerRow: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_blit_texture_to_buffer(enc, mcIdObj(src), mip, x, y, w, h, mcIdObj(dst), offset, bytesPerRow)
}

@_cdecl("mc_blit_texture_to_texture")
func mc_blit_texture_to_texture_c(_ enc: UnsafeMutableRawPointer?, _ src: UnsafeMutableRawPointer?, _ dst: UnsafeMutableRawPointer?, _ mip: Int32, _ dx: Int32, _ dy: Int32, _ sx: Int32, _ sy: Int32, _ w: Int32, _ h: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_blit_texture_to_texture(enc, mcIdObj(src), mcIdObj(dst), mip, dx, dy, sx, sy, w, h)
}

@_cdecl("mc_cpu_flags")
func mc_cpu_flags_c(_ flags: Int32) {
    mc_cpu_flags(flags)
}

@_cdecl("mc_tl_restart_ok")
func mc_tl_restart_ok_c(_ enc: UnsafeMutableRawPointer?) -> Int32 {
    guard let enc: Enc = mcObj(enc) else { return 1 }
        return mc_tl_restart_ok(enc)
}

@_cdecl("mc_tl_restart")
func mc_tl_restart_c(_ enc: UnsafeMutableRawPointer?, _ mode: Int32) -> Int32 {
    guard let enc: Enc = mcObj(enc) else { return 0 }
        return mc_tl_restart(enc, mode)
}

@_cdecl("mc_render_begin")
func mc_render_begin_c(_ enc: UnsafeMutableRawPointer?, _ count: Int32, _ colors: UnsafePointer<UnsafeMutableRawPointer?>?, _ clears: UnsafePointer<Float>?, _ depth: UnsafeMutableRawPointer?, _ clearDepth: Int32, _ depthValue: Float, _ width: Int32, _ height: Int32) -> Int32 {
    guard let enc: Enc = mcObj(enc) else { return 0 }
        let colorArray: [MTLTexture?] = (0..<max(0, Int(count))).map { i in
            let texture: MTLTexture? = colors.flatMap { mcIdObj($0[i]) }
            return texture
        }
        return mc_render_begin(enc, count, colorArray, clears, mcIdObj(depth), clearDepth, depthValue, width, height)
}

@_cdecl("mc_pass_test")
func mc_pass_test_c(_ enc: UnsafeMutableRawPointer?, _ n: Int32, _ mode: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_pass_test(enc, n, mode)
}

@_cdecl("mc_render_suspend")
func mc_render_suspend_c(_ enc: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    guard let enc: Enc = mcObj(enc) else { return nil }
        return mcIdPtr(mc_render_suspend(enc) as AnyObject)
}

@_cdecl("mc_render_resume")
func mc_render_resume_c(_ enc: UnsafeMutableRawPointer?, _ compute: UnsafeMutableRawPointer?) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_render_resume(enc, mcIdObj(compute))
        if let compute { Unmanaged<AnyObject>.fromOpaque(compute).release() }  // the original released compute
}

@_cdecl("mc_r_pipeline")
func mc_r_pipeline_c(_ enc: UnsafeMutableRawPointer?, _ pso: UnsafeMutableRawPointer?, _ depth: UnsafeMutableRawPointer?, _ cull: Int32, _ wireframe: Int32, _ biasConstant: Float, _ biasSlope: Float, _ primitive: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_pipeline(enc, mcIdObj(pso), mcIdObj(depth), cull, wireframe, biasConstant, biasSlope, primitive)
}

@_cdecl("mc_r_buffer")
func mc_r_buffer_c(_ enc: UnsafeMutableRawPointer?, _ index: Int32, _ buffer: UnsafeMutableRawPointer?, _ offset: UInt64) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_buffer(enc, index, mcIdObj(buffer), offset)
}

@_cdecl("mc_r_vertex_buffer")
func mc_r_vertex_buffer_c(_ enc: UnsafeMutableRawPointer?, _ index: Int32, _ buffer: UnsafeMutableRawPointer?, _ offset: UInt64) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_vertex_buffer(enc, index, mcIdObj(buffer), offset)
}

@_cdecl("mc_r_bytes")
func mc_r_bytes_c(_ enc: UnsafeMutableRawPointer?, _ index: Int32, _ bytes: UnsafeRawPointer?, _ length: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_bytes(enc, index, bytes, length)
}

@_cdecl("mc_r_texture")
func mc_r_texture_c(_ enc: UnsafeMutableRawPointer?, _ index: Int32, _ texture: UnsafeMutableRawPointer?, _ sampler: UnsafeMutableRawPointer?) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_texture(enc, index, mcIdObj(texture), mcIdObj(sampler))
}

@_cdecl("mc_r_scissor")
func mc_r_scissor_c(_ enc: UnsafeMutableRawPointer?, _ x: Int32, _ y: Int32, _ w: Int32, _ h: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_scissor(enc, x, y, w, h)
}

@_cdecl("mc_r_use")
func mc_r_use_c(_ enc: UnsafeMutableRawPointer?, _ buffer: UnsafeMutableRawPointer?) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_use(enc, mcIdObj(buffer))
}

@_cdecl("mc_r_index")
func mc_r_index_c(_ enc: UnsafeMutableRawPointer?, _ buffer: UnsafeMutableRawPointer?, _ intIndices: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_index(enc, mcIdObj(buffer), intIndices)
}

@_cdecl("mc_r_draw")
func mc_r_draw_c(_ enc: UnsafeMutableRawPointer?, _ vertexCount: Int32, _ instances: Int32, _ firstVertex: Int32, _ firstInstance: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_draw(enc, vertexCount, instances, firstVertex, firstInstance)
}

@_cdecl("mc_r_draw_indexed")
func mc_r_draw_indexed_c(_ enc: UnsafeMutableRawPointer?, _ indexCount: Int32, _ instances: Int32, _ firstIndex: Int32, _ baseVertex: Int32, _ firstInstance: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_draw_indexed(enc, indexCount, instances, firstIndex, baseVertex, firstInstance)
}

@_cdecl("mc_r_multi_draw_indexed")
func mc_r_multi_draw_indexed_c(_ enc: UnsafeMutableRawPointer?, _ params: UnsafePointer<Int32>?, _ drawCount: Int32, _ instances: Int32, _ firstInstance: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_multi_draw_indexed(enc, params, drawCount, instances, firstInstance)
}

@_cdecl("mc_r_multi_draw_indexed_separate")
func mc_r_multi_draw_indexed_separate_c(_ enc: UnsafeMutableRawPointer?, _ offsets: UnsafePointer<UInt64>?, _ counts: UnsafePointer<Int32>?, _ baseVertices: UnsafePointer<Int32>?, _ drawCount: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_multi_draw_indexed_separate(enc, offsets, counts, baseVertices, drawCount)
}

@_cdecl("mc_r_multi_draw")
func mc_r_multi_draw_c(_ enc: UnsafeMutableRawPointer?, _ params: UnsafePointer<Int32>?, _ drawCount: Int32, _ instances: Int32, _ firstInstance: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_multi_draw(enc, params, drawCount, instances, firstInstance)
}

@_cdecl("mc_r_multi_draw_separate")
func mc_r_multi_draw_separate_c(_ enc: UnsafeMutableRawPointer?, _ firsts: UnsafePointer<Int32>?, _ counts: UnsafePointer<Int32>?, _ drawCount: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_multi_draw_separate(enc, firsts, counts, drawCount)
}

@_cdecl("mc_r_draw_indexed_indirect")
func mc_r_draw_indexed_indirect_c(_ enc: UnsafeMutableRawPointer?, _ buffer: UnsafeMutableRawPointer?, _ offset: UInt64, _ drawCount: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_draw_indexed_indirect(enc, mcIdObj(buffer), offset, drawCount)
}

@_cdecl("mc_r_draw_indirect")
func mc_r_draw_indirect_c(_ enc: UnsafeMutableRawPointer?, _ buffer: UnsafeMutableRawPointer?, _ offset: UInt64, _ drawCount: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_draw_indirect(enc, mcIdObj(buffer), offset, drawCount)
}

@_cdecl("mc_r_debug_push")
func mc_r_debug_push_c(_ enc: UnsafeMutableRawPointer?, _ label: UnsafePointer<CChar>?) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_debug_push(enc, label)
}

@_cdecl("mc_r_debug_pop")
func mc_r_debug_pop_c(_ enc: UnsafeMutableRawPointer?) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_r_debug_pop(enc)
}

@_cdecl("mc_clear_rect")
func mc_clear_rect_c(_ enc: UnsafeMutableRawPointer?, _ color: UnsafeMutableRawPointer?, _ depthTex: UnsafeMutableRawPointer?, _ r: Float, _ g: Float, _ b: Float, _ a: Float, _ depth: Float, _ x: Int32, _ y: Int32, _ w: Int32, _ h: Int32, _ mip: Int32) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_clear_rect(enc, mcIdObj(color), mcIdObj(depthTex), r, g, b, a, depth, x, y, w, h, mip)
}

@_cdecl("mc_layer_configure")
func mc_layer_configure_c(_ ctx: UnsafeMutableRawPointer?, _ layer: UnsafeMutableRawPointer?, _ width: Int32, _ height: Int32, _ vsync: Int32) {
    guard let ctx: Ctx = mcObj(ctx) else { return }
        mc_layer_configure(ctx, mcIdObj(layer), width, height, vsync)
}

@_cdecl("mc_pace_adapt")
func mc_pace_adapt_c(_ on: Int32) {
    mc_pace_adapt(on)
}

@_cdecl("mc_pace_extra_ms")
func mc_pace_extra_ms_c() -> Double {
    mc_pace_extra_ms()
}

@_cdecl("mc_pace")
func mc_pace_c(_ margin: Double) -> Int32 {
    mc_pace(margin)
}

@_cdecl("mc_sleep_precise")
func mc_sleep_precise_c(_ ns: Int64) {
    mc_sleep_precise(ns)
}

@_cdecl("mc_layer_next")
func mc_layer_next_c(_ layer: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    mcIdPtr(mc_layer_next(mcIdObj(layer)) as AnyObject?)
}

@_cdecl("mc_present")
func mc_present_c(_ enc: UnsafeMutableRawPointer?, _ drawable: UnsafeMutableRawPointer?, _ src: UnsafeMutableRawPointer?) {
    guard let enc: Enc = mcObj(enc) else { return }
        mc_present(enc, mcIdObj(drawable), mcIdObj(src))
}

@_cdecl("mc_present_queued")
func mc_present_queued_c(_ enc: UnsafeMutableRawPointer?, _ drawable: UnsafeMutableRawPointer?, _ src: UnsafeMutableRawPointer?) -> Int32 {
    guard let enc: Enc = mcObj(enc) else { return 0 }
        return mc_present_queued(enc, mcIdObj(drawable), mcIdObj(src))
}

@_cdecl("mc_present_queued_acquire")
func mc_present_queued_acquire_c(_ enc: UnsafeMutableRawPointer?, _ layer: UnsafeMutableRawPointer?, _ src: UnsafeMutableRawPointer?, _ cadence: Int) -> Int32 {
    guard let enc: Enc = mcObj(enc) else { return 0 }
        return mc_present_queued_acquire(enc, mcIdObj(layer), mcIdObj(src), cadence)
}

@_cdecl("mc_present_dropped")
func mc_present_dropped_c() -> Int {
    mc_present_dropped()
}

@_cdecl("mc_present_skipped")
func mc_present_skipped_c() -> Int {
    mc_present_skipped()
}
