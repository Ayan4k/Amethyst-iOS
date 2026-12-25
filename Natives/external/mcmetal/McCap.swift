// McCap.swift
// Swift port of mccap.m (frame capture for mcopt-own). Exported mcc_*
// symbols keep their C names/signatures via @_cdecl; see McMetalTypes.swift
// for the boundary/ownership rules. Handles written into `out` arrays are
// unretained identities, exactly as the (intptr_t) casts in the original.
import Foundation
import Metal

private let MCC_PAGE = 65536

// An object's identity as the caller sees it, without retaining it.
private func mcHandle(_ obj: AnyObject?) -> Int64 {
    guard let obj else { return 0 }
    return Int64(Int(bitPattern: Unmanaged.passUnretained(obj).toOpaque()))
}

// buffer: out[0] length, [1] storageMode, [2] hazardTrackingMode, [3] CPU-visible
@_cdecl("mcc_buffer_info")
func mcc_buffer_info(_ bPtr: UnsafeMutableRawPointer?, _ out: UnsafeMutablePointer<Int64>) {
    let b: MTLBuffer? = mcIdObj(bPtr)
    out[0] = Int64(b?.length ?? 0)
    out[1] = Int64(b?.storageMode.rawValue ?? 0)
    out[2] = Int64(b?.hazardTrackingMode.rawValue ?? 0)
    out[3] = (b?.storageMode ?? .shared) == .shared ? 1 : 0
}

// texture: out[0] pixelFormat, [1] textureType, [2] width, [3] height, [4] mips, [5] arrayLength, [6] usage, [7] storageMode,
// [8] has a parent (a view), [9] parentRelativeLevel, [10] parent mips, [11] parent usage, [12] parent width, [13] parent height,
// [14] parent pixelFormat, [15] parent handle, [16-18] texture buffer: buffer, offset, bytes per row
@_cdecl("mcc_texture_info")
func mcc_texture_info(_ tPtr: UnsafeMutableRawPointer?, _ out: UnsafeMutablePointer<Int64>) {
    let t: MTLTexture? = mcIdObj(tPtr)
    out[0] = Int64(t?.pixelFormat.rawValue ?? 0)
    out[1] = Int64(t?.textureType.rawValue ?? 0)
    out[2] = Int64(t?.width ?? 0)
    out[3] = Int64(t?.height ?? 0)
    out[4] = Int64(t?.mipmapLevelCount ?? 0)
    out[5] = Int64(t?.arrayLength ?? 0)
    out[6] = Int64(t?.usage.rawValue ?? 0)
    out[7] = Int64(t?.storageMode.rawValue ?? 0)
    let p = t?.parentTexture
    out[8] = p != nil ? 1 : 0
    out[9] = p != nil ? Int64(t!.parentRelativeLevel) : 0
    out[10] = p != nil ? Int64(p!.mipmapLevelCount) : 0
    out[11] = p != nil ? Int64(p!.usage.rawValue) : 0
    out[12] = p != nil ? Int64(p!.width) : 0
    out[13] = p != nil ? Int64(p!.height) : 0
    out[14] = p != nil ? Int64(p!.pixelFormat.rawValue) : 0
    out[15] = mcHandle(p)
    // [16] a texture buffer's buffer handle, [17] its offset, [18] its bytes per row
    let tb = t?.buffer
    out[16] = mcHandle(tb)
    out[17] = tb != nil ? Int64(t!.bufferOffset) : 0
    out[18] = tb != nil ? Int64(t!.bufferBytesPerRow) : 0
}

// the encoder's level pass: out[0] render open, [1] renderSerial, [2] colorCount, [3] width, [4] height, [5] depth handle,
// [6] depth pixelFormat, then per color (8): handle, pixelFormat
@_cdecl("mcc_enc_state")
func mcc_enc_state(_ encPtr: UnsafeMutableRawPointer?, _ out: UnsafeMutablePointer<Int64>) {
    let enc: Enc = mcObj(encPtr)!
    out[0] = enc.render != nil ? 1 : 0
    out[1] = Int64(enc.renderSerial)
    out[2] = Int64(enc.colorCount)
    out[3] = Int64(enc.width)
    out[4] = Int64(enc.height)
    out[5] = mcHandle(enc.depth)
    out[6] = enc.depth != nil ? Int64(enc.depth!.pixelFormat.rawValue) : 0
    for i in 0..<MAX_COLORS {
        out[7 + 2 * i] = i < Int(enc.colorCount) ? mcHandle(enc.colors[i]) : 0
        out[8 + 2 * i] = i < Int(enc.colorCount) && enc.colors[i] != nil ? Int64(enc.colors[i]!.pixelFormat.rawValue) : 0
    }
}

// Up to len bytes of b at offset (clamped to its length) into out; -1 if b isn't CPU-visible.
@_cdecl("mcc_bytes")
func mcc_bytes(_ bPtr: UnsafeMutableRawPointer?, _ offset: Int64, _ len: Int32, _ out: UnsafeMutableRawPointer?) -> Int32 {
    let b: MTLBuffer? = mcIdObj(bPtr)
    if (b?.storageMode ?? .shared) != .shared { return -1 }
    var n = Int64(b?.length ?? 0) - offset
    if n > Int64(len) { n = Int64(len) }
    if n <= 0 { return 0 }
    guard let b else { return 0 }  // nil buffer with a negative offset: the original would memcpy from nil
    _ = memcpy(out, b.contents().advanced(by: Int(offset)), Int(n))
    return Int32(n)
}

// ---- the page store: pages.bin (unique pages, each MCC_PAGE bytes, zero-padded), a hash table in memory ----

private final class Store {
    var pages: UnsafeMutablePointer<FILE>?
    var keys: UnsafeMutablePointer<UInt64>?  // hash (0 = empty)
    var vals: UnsafeMutablePointer<UInt32>?  // page index
    var cap: UInt32 = 0
    var used: UInt32 = 0
    var count: UInt32 = 0
}

private let store = Store()

private func pageHash(_ p: UnsafePointer<UInt8>, _ n: Int) -> UInt64 {
    // four multiply-xor lanes over 8-byte words; the tail word-padded with zeros (pages are zero-padded on disk too)
    var h: [UInt64] = [0x9E3779B97F4A7C15, 0xC2B2AE3D27D4EB4F, 0x165667B19E3779F9, 0x27D4EB2F165667C5]
    let words = n / 8
    var i = 0
    let raw = UnsafeRawPointer(p)
    while i + 4 <= words {
        for k in 0..<4 {
            h[k] ^= raw.loadUnaligned(fromByteOffset: (i + k) * 8, as: UInt64.self)
            h[k] &*= 0x100000001B3
            h[k] ^= h[k] >> 29
        }
        i += 4
    }
    while i < words {
        h[0] ^= raw.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)
        h[0] &*= 0x100000001B3
        h[0] ^= h[0] >> 29
        i += 1
    }
    var tail: UInt64 = 0
    if n % 8 != 0 { memcpy(&tail, p + words * 8, n % 8) }
    h[1] ^= tail
    var r = h[0] ^ (h[1] &* 31) ^ (h[2] &* 131) ^ (h[3] &* 1031) ^ UInt64(n)
    r ^= r >> 33
    r &*= 0xFF51AFD7ED558CCD
    r ^= r >> 33
    return r != 0 ? r : 1
}

// Opens (truncates) dir/pages.bin; resets the table. 0 ok.
@_cdecl("mcc_store_open")
func mcc_store_open(_ path: UnsafePointer<CChar>?) -> Int32 {
    if let pages = store.pages { fclose(pages) }
    free(store.keys)
    free(store.vals)
    store.pages = nil
    store.keys = nil
    store.vals = nil
    store.cap = 0
    store.used = 0
    store.count = 0
    store.pages = fopen(path, "wb")
    if store.pages == nil { return -1 }
    store.cap = 1 << 16
    store.keys = calloc(Int(store.cap), 8)?.assumingMemoryBound(to: UInt64.self)
    store.vals = calloc(Int(store.cap), 4)?.assumingMemoryBound(to: UInt32.self)
    return 0
}

@_cdecl("mcc_store_close")
func mcc_store_close() {
    if let pages = store.pages { fclose(pages) }
    store.pages = nil
}

private func storeGrow() {
    let oc = store.cap
    let ok = store.keys
    let ov = store.vals
    store.cap = oc * 2
    store.keys = calloc(Int(store.cap), 8)?.assumingMemoryBound(to: UInt64.self)
    store.vals = calloc(Int(store.cap), 4)?.assumingMemoryBound(to: UInt32.self)
    for i in 0..<Int(oc) {
        if ok![i] == 0 { continue }
        var j = UInt32(truncatingIfNeeded: ok![i]) & (store.cap - 1)
        while store.keys![Int(j)] != 0 { j = (j + 1) & (store.cap - 1) }
        store.keys![Int(j)] = ok![i]
        store.vals![Int(j)] = ov![i]
    }
    free(ok)
    free(ov)
}

private var padPage = [UInt8](repeating: 0, count: MCC_PAGE)

private func storePage(_ p: UnsafePointer<UInt8>, _ n: Int) -> UInt32 {
    let h = pageHash(p, n)
    var j = UInt32(truncatingIfNeeded: h) & (store.cap - 1)
    while store.keys![Int(j)] != 0 {
        if store.keys![Int(j)] == h { return store.vals![Int(j)] }  // (64-bit hash: a collision is taken as equal)
        j = (j + 1) & (store.cap - 1)
    }
    let idx = store.count
    store.count += 1
    if n == MCC_PAGE {
        _ = fwrite(p, 1, MCC_PAGE, store.pages)
    } else {
        padPage.withUnsafeMutableBytes { pad in
            _ = memset(pad.baseAddress, 0, MCC_PAGE)
            _ = memcpy(pad.baseAddress, p, n)
            _ = fwrite(pad.baseAddress, 1, MCC_PAGE, store.pages)
        }
    }
    store.keys![Int(j)] = h
    store.vals![Int(j)] = idx
    store.used += 1
    if store.used * 2 > store.cap { storeGrow() }
    return idx
}

// The CPU-visible buffer b, page by page into the store: idx receives one page index a page (cap entries at most). The page count,
// or -1 (not CPU-visible, too many pages, no store).
@_cdecl("mcc_snap")
func mcc_snap(_ bPtr: UnsafeMutableRawPointer?, _ idx: UnsafeMutablePointer<UInt32>?, _ cap: Int64) -> Int64 {
    let b: MTLBuffer? = mcIdObj(bPtr)
    if store.pages == nil || (b?.storageMode ?? .shared) != .shared { return -1 }
    let len = UInt64(b?.length ?? 0)
    let pages = Int64((len + UInt64(MCC_PAGE) - 1) / UInt64(MCC_PAGE))
    if pages > cap { return -1 }
    if let b {
        let p = b.contents().assumingMemoryBound(to: UInt8.self)
        for i in 0..<pages {
            let off = UInt64(i) * UInt64(MCC_PAGE)
            let n = len - off < UInt64(MCC_PAGE) ? len - off : UInt64(MCC_PAGE)
            idx![Int(i)] = storePage(p + Int(off), Int(n))
        }
    }
    _ = fflush(store.pages)
    return pages
}

// ---- texture copies out of the open level pass ----

private func texelBytes(_ f: MTLPixelFormat) -> Int32 {
    switch f.rawValue {
    case 13, 14: return 1                                  // R8Uint, R8Sint
    case 20, 22, 23, 24, 32, 33, 34: return 2              // R16Unorm/Snorm/Uint/Sint, RG8Snorm/Uint/Sint
    case 53, 54, 60, 62, 63, 64, 65, 72, 73, 74, 91, 93, 94: return 4
    case 103, 104, 110, 112, 113, 114: return 8
    case 123, 124: return 16
    case 250: return 2                                     // Depth16Unorm
    default: break
    }
    switch f {
    case .r8Unorm: return 1
    case .rg8Unorm, .r16Float: return 2
    case .rgba8Unorm, .rgba8Unorm_srgb, .bgra8Unorm, .bgra8Unorm_srgb,
         .r32Float, .depth32Float, .rgb10A2Unorm, .rg16Float,
         .r32Uint, .rg11b10Float:
        return 4
    case .rgba16Float, .rg32Float, .depth32Float_stencil8: return 8
    case .rgba32Float: return 16
    default: return 0
    }
}

// Every mip and slice of texture t into a new shared buffer (blit b); levels laid out one after another, rows tight. The bytes
// per texel go to *bpp (Depth32Float_Stencil8: its depth only, 4). nil if the format isn't handled.
private func copyOut(_ dev: MTLDevice, _ b: MTLBlitCommandEncoder, _ t: MTLTexture, _ bpp: inout Int32) -> MTLBuffer? {
    var tb = texelBytes(t.pixelFormat)
    if tb == 0 || t.storageMode == .memoryless { return nil }
    var opt: MTLBlitOption = []
    if t.pixelFormat == .depth32Float_stencil8 {
        tb = 4
        opt = .depthFromDepthStencil
    }
    bpp = tb
    let slices = t.textureType == .typeCube ? 6 : t.arrayLength
    var total = 0
    for m in 0..<t.mipmapLevelCount { total += max(1, t.width >> m) * max(1, t.height >> m) * Int(tb) * slices }
    let out = dev.makeBuffer(length: total, options: .storageModeShared)!
    var at = 0
    for s in 0..<slices {
        for m in 0..<t.mipmapLevelCount {
            let w = max(1, t.width >> m), h = max(1, t.height >> m)
            b.copy(from: t, sourceSlice: s, sourceLevel: m, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                   sourceSize: MTLSize(width: w, height: h, depth: 1), to: out,
                   destinationOffset: at, destinationBytesPerRow: w * Int(tb),
                   destinationBytesPerImage: w * h * Int(tb), options: opt)
            at += w * h * Int(tb)
        }
    }
    return out
}

// Writes each buffer (with its header, possibly empty) to its path; the
// completed-handler body shared by mcc_split_copy and mcc_copy_out.
private func writeCopies(_ bufs: [MTLBuffer], _ heads: [Data], _ names: [String]) {
    for i in 0..<bufs.count {
        guard let f = fopen(names[i], "wb") else { continue }
        if !heads[i].isEmpty {
            heads[i].withUnsafeBytes { _ = fwrite($0.baseAddress, 1, heads[i].count, f) }
        }
        let out = bufs[i]
        _ = fwrite(out.contents(), 1, out.length, f)
        _ = fclose(f)
    }
}

private func texHead(_ t: MTLTexture, _ bpp: Int32) -> Data {
    var head: [Int32] = [0x5854434D, Int32(t.pixelFormat.rawValue), Int32(t.width), Int32(t.height),
                         Int32(t.mipmapLevelCount), Int32(t.textureType == .typeCube ? 6 : t.arrayLength), bpp]
    return Data(bytes: &head, count: head.count * 4)
}

// In the open level pass of enc: split it once, copy each of the n textures (all mips) out, reopen it (the caller rebinds the
// pass's state, MetalBridge.restorePass). When the frame completes each lands in paths[i]: header "MCTX" + {format, width,
// height, mips, slices, bytes per texel} as int32, then the levels. 1 done, 0 no pass open, -1 a format not handled.
@_cdecl("mcc_split_copy")
func mcc_split_copy(_ encPtr: UnsafeMutableRawPointer?, _ n: Int32, _ texsPtr: UnsafeRawPointer?,
                    _ pathsPtr: UnsafeRawPointer?) -> Int32 {
    let enc: Enc = mcObj(encPtr)!
    if enc.render == nil { return 0 }
    let texs = texsPtr!.assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
    let paths = pathsPtr!.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
    return autoreleasepool {
        do {
            let c = mc_render_suspend(enc)
            c.endEncoding()
        }
        let cmd = enc.cmd!
        let b = cmd.makeBlitCommandEncoder()!
        var ok: Int32 = 1
        var bufs: [MTLBuffer] = []
        var heads: [Data] = []
        var names: [String] = []
        for i in 0..<Int(n) {
            let t: MTLTexture? = mcIdObj(texs[i])
            guard let t else { continue }
            var bpp: Int32 = 0
            guard let out = copyOut(enc.ctx.device, b, t, &bpp) else {
                fputs("mcopt-own capture: texture format \(t.pixelFormat.rawValue) not handled (\(String(cString: paths[i]!)))\n", stderr)
                ok = -1
                continue
            }
            bufs.append(out)
            heads.append(texHead(t, bpp))
            names.append(String(cString: paths[i]!))
        }
        b.endEncoding()
        cmd.addCompletedHandler { _ in writeCopies(bufs, heads, names) }
        mc_render_resume(enc, mc_profiled_compute(enc, cmd, .concurrent))
        return ok
    }
}

// Frame mode (FrameCapture.afterCommit): the contents of n objects (kinds[i] 0: texture, all mips and slices; 1: buffer) copied on a
// command buffer of their own, committed now: queued after everything committed so far, so it sees the state the next frame starts
// from. Each lands in paths[i] when done (textures as copyOut's .tex, buffers raw). 1 queued, -1 a texture format not handled.
@_cdecl("mcc_copy_out")
func mcc_copy_out(_ ctxPtr: UnsafeMutableRawPointer?, _ n: Int32, _ objsPtr: UnsafeRawPointer?,
                  _ kinds: UnsafePointer<Int32>?, _ pathsPtr: UnsafeRawPointer?) -> Int32 {
    let ctx: Ctx = mcObj(ctxPtr)!
    let objs = objsPtr!.assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
    let paths = pathsPtr!.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
    return autoreleasepool {
        let cmd = ctx.queue.makeCommandBuffer()!
        let b = cmd.makeBlitCommandEncoder()!
        var ok: Int32 = 1
        var bufs: [MTLBuffer] = []
        var heads: [Data] = []
        var names: [String] = []
        for i in 0..<Int(n) {
            if objs[i] == nil { continue }
            let out: MTLBuffer
            var head = Data()
            if kinds![i] == 1 {
                let src: MTLBuffer = mcIdObj(objs[i])!
                out = ctx.device.makeBuffer(length: src.length, options: .storageModeShared)!
                b.copy(from: src, sourceOffset: 0, to: out, destinationOffset: 0, size: src.length)
            } else {
                let t: MTLTexture = mcIdObj(objs[i])!
                if t.buffer != nil { continue }  // (a texture over a buffer: its contents are the buffer's, captured as pages)
                var bpp: Int32 = 0
                guard let copied = copyOut(ctx.device, b, t, &bpp) else {
                    fputs("mcopt-own capture: texture format \(t.pixelFormat.rawValue) not handled (\(String(cString: paths[i]!)))\n", stderr)
                    ok = -1
                    continue
                }
                out = copied
                head = texHead(t, bpp)
            }
            bufs.append(out)
            heads.append(head)
            names.append(String(cString: paths[i]!))
        }
        b.endEncoding()
        cmd.addCompletedHandler { _ in writeCopies(bufs, heads, names) }
        cmd.commit()
        return ok
    }
}

// CPU analysis opt-in: a completed, coherent producer-output bundle. This is
// deliberately separate from replay's async discovery/start-state copies.
// Called after main commit and before Java begins the next frame/cull/reset.
// Waiting is measurement-only; these frames are not performance evidence.
@_cdecl("mcc_copy_buffers_completed")
func mcc_copy_buffers_completed(_ ctxPtr: UnsafeMutableRawPointer?, _ n: Int32, _ srcPtr: UnsafeRawPointer?,
                                _ pathsPtr: UnsafeRawPointer?) -> Int32 {
    let ctx: Ctx = mcObj(ctxPtr)!
    let src = srcPtr!.assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
    let paths = pathsPtr!.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
    return autoreleasepool {
        if n <= 0 || n > 64 { return -1 }
        let cmd = ctx.queue.makeCommandBuffer()!
        let blit = cmd.makeBlitCommandEncoder()!
        var outputs: [MTLBuffer] = []
        outputs.reserveCapacity(Int(n))
        for i in 0..<Int(n) {
            let s: MTLBuffer? = mcIdObj(src[i])
            if s == nil || paths[i] == nil || s!.length == 0 {
                blit.endEncoding()
                return -1
            }
            guard let out = ctx.device.makeBuffer(length: s!.length, options: .storageModeShared) else {
                blit.endEncoding()
                return -2
            }
            blit.copy(from: s!, sourceOffset: 0, to: out, destinationOffset: 0, size: s!.length)
            outputs.append(out)
        }
        blit.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        if cmd.status != .completed { return -3 }
        for i in 0..<Int(n) {
            let out = outputs[i]
            guard let f = fopen(paths[i], "wb") else { return -4 }
            let wrote = fwrite(out.contents(), 1, out.length, f)
            let closed = fclose(f)
            if wrote != out.length || closed != 0 { return -5 }
        }
        return 1
    }
}
