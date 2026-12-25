// LodSeam.swift
// Swift port of lodseam.m: the far terrain's transition probe
// (-Dmcopt.lod.seam, LodSeam.java, mcopt/lod/seam.metal): one compute dispatch
// at the end of the level over the main target's color and depth. Only called
// with the probe on. Same exported mcl_* C symbols and signature shapes;
// Ctx*/Enc*/LodSeam*/id cross as opaque pointers via McMetalTypes.swift's
// mcPtr/mcObj/mcIdPtr/mcIdObj (returned objects passRetained, received ones
// unretained, as in the -fno-objc-arc code). Shared helpers
// mc_pre/mc_blit/mc_frame_cmd/mc_pre_end_encoders come from McMetal.swift in
// the same module, called directly with the Enc object; mc_pre/mc_frame_cmd
// return the MTLCommandBuffer, mc_blit the blit encoder.
// -Dmcopt.lod.taa's gSeamTaaOn/gSeamTaaHist/gSeamTaaBytes are the shared
// globals in McMetalTypes.swift (defined here in the original, read by mclod.m).
import Foundation
import Metal

final class LodSeam {
    var ctx: Ctx!
    var probe: MTLComputePipelineState!
    var blob: MTLComputePipelineState!
    var publish: MTLComputePipelineState!
    var taa: MTLComputePipelineState!
    var colorCopy: MTLTexture?  // readable copies when the game's textures aren't shader-readable
    var depthCopy: MTLTexture?
    var taaTex: [MTLTexture?] = [nil, nil]  // -Dmcopt.lod.taa: the filter's output and history, ping-ponged
    var taaCur: Int32 = 0
    var tileFn: MTLFunction?  // -Dmcopt.lod.taaTile: the tile function and its pipeline (for one colour format)
    var tilePso: MTLRenderPipelineState?
    var tileFormat: MTLPixelFormat = .invalid
    var tileTex: [MTLTexture?] = [nil, nil]
    var tileCur: Int32 = 0
}

@_cdecl("mcl_seam_new")
public func mcl_seam_new(_ ctxPtr: UnsafeMutableRawPointer?, _ source: UnsafePointer<CChar>?,
    _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> UnsafeMutableRawPointer? {
    let ctx: Ctx = mcObj(ctxPtr)!
    let seam: LodSeam? = autoreleasepool {
        let o = MTLCompileOptions()
        o.languageVersion = .version3_1
        o.mathMode = .safe
        var e: Error?
        let lib: MTLLibrary
        do {
            lib = try ctx.device.makeLibrary(source: String(cString: source!), options: o)
        } catch {
            mcWriteErr(err, errCap, "seam.metal: \((error as NSError).description)")
            return nil
        }
        // newComputePipelineStateWithFunction:error: with the original's reused
        // e (only a throw sets it; a missing function leaves it as it was, and
        // the message falls back to "no function" only while e is still nil)
        func makePso(_ name: String) -> MTLComputePipelineState? {
            guard let fn = lib.makeFunction(name: name) else { return nil }
            do { return try ctx.device.makeComputePipelineState(function: fn) }
            catch { e = error; return nil }
        }
        func fail(_ name: String) {
            mcWriteErr(err, errCap,
                "\(name): \(e.map { ($0 as NSError).description } ?? "no function")")
        }
        guard let pso = makePso("seam_probe") else { fail("seam_probe"); return nil }
        guard let blob = makePso("seam_blob") else { fail("seam_blob"); return nil }
        guard let publish = makePso("seam_publish") else { fail("seam_publish"); return nil }
        guard let taa = makePso("seam_taa") else { fail("seam_taa"); return nil }
        let s = LodSeam()
        s.tileFn = lib.makeFunction(name: "seam_tile")
        s.taa = taa
        s.publish = publish
        s.ctx = ctx
        s.probe = pso
        s.blob = blob
        return s
    }
    return mcPtr(seam)
}

// A shared, hazard-tracked buffer (frames read what earlier frames wrote).
@_cdecl("mcl_seam_buffer")
public func mcl_seam_buffer(_ ctxPtr: UnsafeMutableRawPointer?, _ size: UInt64) -> UnsafeMutableRawPointer? {
    let ctx: Ctx = mcObj(ctxPtr)!
    guard let b = ctx.device.makeBuffer(length: Int(size), options: .storageModeShared) else {
        return nil  // the original memset the nil buffer's contents and crashed
    }
    memset(b.contents(), 0, Int(size))
    return mcIdPtr(b)
}

private func readable(_ s: LodSeam, _ enc: Enc, _ t: MTLTexture, _ copy: inout MTLTexture?) -> MTLTexture {
    if t.usage.contains(.shaderRead) { return t }
    if copy == nil || copy!.width != t.width || copy!.height != t.height
        || copy!.pixelFormat != t.pixelFormat {
        copy = nil  // [copy release]
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: t.pixelFormat,
            width: t.width, height: t.height, mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .private
        copy = s.ctx.device.makeTexture(descriptor: d)
    }
    if let b = mc_frame_cmd(enc).makeBlitCommandEncoder() {
        b.copy(from: t, sourceSlice: 0, sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: t.width, height: t.height, depth: 1),
            to: copy!, destinationSlice: 0, destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        b.endEncoding()
    }
    return copy!
}

// Returns 0, or -1 when the textures don't fit (no dispatch).
@_cdecl("mcl_seam_probe")
public func mcl_seam_probe(_ sPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
    _ colorPtr: UnsafeMutableRawPointer?, _ depthPtr: UnsafeMutableRawPointer?,
    _ frame: UnsafeRawPointer?, _ frameLength: Int32, _ ringPtr: UnsafeMutableRawPointer?,
    _ marksPtr: UnsafeMutableRawPointer?, _ statsPtr: UnsafeMutableRawPointer?,
    _ changesPtr: UnsafeMutableRawPointer?, _ width: Int32, _ height: Int32) -> Int32 {
    let s: LodSeam = mcObj(sPtr)!
    let enc: Enc = mcObj(encPtr)!
    let color: MTLTexture? = mcIdObj(colorPtr)
    let depth: MTLTexture? = mcIdObj(depthPtr)
    guard let color, let depth, Int32(color.width) == width, Int32(color.height) == height,
        Int32(depth.width) == width, Int32(depth.height) == height else { return -1 }
    let ring: MTLBuffer? = mcIdObj(ringPtr)
    let marks: MTLBuffer? = mcIdObj(marksPtr)
    let stats: MTLBuffer? = mcIdObj(statsPtr)
    let changes: MTLBuffer? = mcIdObj(changesPtr)
    autoreleasepool {
        _ = mc_frame_cmd(enc)
        let c = readable(s, enc, color, &s.colorCopy)
        let d = readable(s, enc, depth, &s.depthCopy)
        if let ce = mc_frame_cmd(enc).makeComputeCommandEncoder() {
            ce.label = "lod seam probe"
            ce.setComputePipelineState(s.probe)
            ce.setBytes(frame!, length: Int(frameLength), index: 0)
            ce.setBuffer(ring, offset: 0, index: 1)
            ce.setBuffer(marks, offset: 0, index: 2)
            ce.setBuffer(stats, offset: 0, index: 3)
            ce.setBuffer(changes, offset: 0, index: 4)
            ce.setTexture(c, index: 0)
            ce.setTexture(d, index: 1)
            ce.dispatchThreads(MTLSize(width: Int(width), height: Int(height), depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            ce.memoryBarrier(scope: .buffers)
            ce.setComputePipelineState(s.blob)
            ce.dispatchThreads(MTLSize(width: Int(width), height: Int(height), depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            ce.endEncoding()
        }
    }
    return 0
}

// -Dmcopt.lod.publish=gpu: count staged tiles' words into the clipmap, in the pre command buffer (before the cull, which
// opens its own encoder after this one). The destination buffers are hazard-tracked (LodClip with publish=gpu).
@_cdecl("mcl_seam_publish")
public func mcl_seam_publish(_ sPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
    _ frame: UnsafeRawPointer?, _ frameLength: Int32, _ tilesPtr: UnsafeMutableRawPointer?,
    _ stagingPtr: UnsafeMutableRawPointer?, _ geomPtr: UnsafeMutableRawPointer?,
    _ colorPtr: UnsafeMutableRawPointer?, _ crownPtr: UnsafeMutableRawPointer?,
    _ texPtr: UnsafeMutableRawPointer?, _ count: Int32) {
    if count <= 0 { return }
    let s: LodSeam = mcObj(sPtr)!
    let enc: Enc = mcObj(encPtr)!
    let tiles: MTLBuffer? = mcIdObj(tilesPtr)
    let staging: MTLBuffer? = mcIdObj(stagingPtr)
    let geom: MTLBuffer? = mcIdObj(geomPtr)
    let color: MTLBuffer? = mcIdObj(colorPtr)
    let crown: MTLBuffer? = mcIdObj(crownPtr)
    let tex: MTLBuffer? = mcIdObj(texPtr)
    mc_pre_end_encoders(enc)
    autoreleasepool {
        guard let c = mc_pre(enc).makeComputeCommandEncoder() else { return }
        c.label = "lod publish"
        c.setComputePipelineState(s.publish)
        c.setBytes(frame!, length: Int(frameLength), index: 0)
        c.setBuffer(tiles, offset: 0, index: 1)
        c.setBuffer(staging, offset: 0, index: 2)
        c.setBuffer(geom, offset: 0, index: 3)
        c.setBuffer(color, offset: 0, index: 4)
        c.setBuffer(crown, offset: 0, index: 5)
        c.setBuffer(tex, offset: 0, index: 6)
        c.dispatchThreads(MTLSize(width: 4096, height: Int(count), depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        c.endEncoding()
    }
}

// -Dmcopt.lod.taa (LodTaa): the far terrain's temporal filter over rows [r0, r0 + rows) of the frame, at the end of the level.
// Returns 1 when the history textures were (re)made (the caller restarts its history), 0 otherwise, -1 when it can't run.
@_cdecl("mcl_seam_taa")
public func mcl_seam_taa(_ sPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
    _ colorPtr: UnsafeMutableRawPointer?, _ depthPtr: UnsafeMutableRawPointer?,
    _ frame: UnsafeRawPointer?, _ frameLength: Int32, _ r0: Int32, _ rows: Int32) -> Int32 {
    let s: LodSeam = mcObj(sPtr)!
    let enc: Enc = mcObj(encPtr)!
    let color: MTLTexture? = mcIdObj(colorPtr)
    let depth: MTLTexture? = mcIdObj(depthPtr)
    guard let color, let depth, color.width == depth.width, color.height == depth.height,
        rows > 0 else { return -1 }
    var made: Int32 = 0
    autoreleasepool {
        if s.taaTex[0] == nil || s.taaTex[0]!.width != color.width
            || s.taaTex[0]!.height != color.height
            || s.taaTex[0]!.pixelFormat != color.pixelFormat {
            for i in 0..<2 {
                s.taaTex[i] = nil  // [s->taaTex[i] release]
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: color.pixelFormat,
                    width: color.width, height: color.height, mipmapped: false)
                d.usage = [.shaderRead, .shaderWrite]
                d.storageMode = .private
                s.taaTex[i] = s.ctx.device.makeTexture(descriptor: d)
            }
            made = 1
        }
        _ = mc_frame_cmd(enc)
        let c = readable(s, enc, color, &s.colorCopy)
        let d = readable(s, enc, depth, &s.depthCopy)
        let out = s.taaTex[Int(s.taaCur)]
        let hist = s.taaTex[1 - Int(s.taaCur)]
        if let ce = mc_frame_cmd(enc).makeComputeCommandEncoder() {
            ce.label = "lod taa"
            ce.setComputePipelineState(s.taa)
            ce.setBytes(frame!, length: Int(frameLength), index: 0)
            ce.setTexture(c, index: 0)
            ce.setTexture(d, index: 1)
            ce.setTexture(hist, index: 2)
            ce.setTexture(out, index: 3)
            ce.dispatchThreads(MTLSize(width: color.width, height: Int(rows), depth: 1),
                threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
            ce.endEncoding()
        }
        if let b = mc_frame_cmd(enc).makeBlitCommandEncoder() {
            b.label = "lod taa copy"
            b.copy(from: out!, sourceSlice: 0, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: Int(r0), z: 0),
                sourceSize: MTLSize(width: color.width, height: Int(rows), depth: 1),
                to: color, destinationSlice: 0, destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: Int(r0), z: 0))
            b.endEncoding()
        }
        s.taaCur = 1 - s.taaCur
    }
    return made
}

// ---- -Dmcopt.lod.taa in the mesh's fragment stage (mclod.m binds these when gSeamTaaOn) ----

private var gSeamTaaTex: MTLTexture?

// The constants for this frame's draw (SeamTaaFrame: prevVP, camDelta, params).
@_cdecl("mcl_seam_taa_set")
public func mcl_seam_taa_set(_ bytes: UnsafeRawPointer?, _ length: Int32) {
    let n = min(Int(length), gSeamTaaBytes.count)  // sizeof(gSeamTaaBytes): 96
    if n > 0 {
        gSeamTaaBytes.withUnsafeMutableBytes { raw in
            memcpy(raw.baseAddress!, bytes!, n)
        }
    }
    gSeamTaaOn = gSeamTaaTex != nil ? 1 : 0
    // strong in McMetalTypes.swift where the original assignment borrowed:
    // a history remake before the next set keeps the old texture alive
    // instead of leaving gSeamTaaHist dangling
    gSeamTaaHist = gSeamTaaTex
}

// Top of the level: the previous frame's picture (still in the main target: nothing cleared it yet) over rows [r0, r0 + rows)
// into the history. Returns 1 when the history texture was (re)made (its contents aren't a frame yet), 0 otherwise.
@_cdecl("mcl_seam_taa_history")
public func mcl_seam_taa_history(_ ctxPtr: UnsafeMutableRawPointer?,
    _ encPtr: UnsafeMutableRawPointer?, _ colorPtr: UnsafeMutableRawPointer?,
    _ r0: Int32, _ rows: Int32) -> Int32 {
    let ctx: Ctx = mcObj(ctxPtr)!
    let enc: Enc = mcObj(encPtr)!
    let color: MTLTexture = mcIdObj(colorPtr)!
    var made: Int32 = 0
    autoreleasepool {
        if gSeamTaaTex == nil || gSeamTaaTex!.width != color.width
            || gSeamTaaTex!.height != color.height
            || gSeamTaaTex!.pixelFormat != color.pixelFormat {
            gSeamTaaTex = nil  // [gSeamTaaTex release]
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: color.pixelFormat,
                width: color.width, height: color.height, mipmapped: false)
            d.usage = .shaderRead
            d.storageMode = .private
            gSeamTaaTex = ctx.device.makeTexture(descriptor: d)
            made = 1
        }
        if rows > 0 && r0 >= 0 && Int(r0) + Int(rows) <= color.height {
            let b = mc_blit(enc)
            b.copy(from: color, sourceSlice: 0, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: Int(r0), z: 0),
                sourceSize: MTLSize(width: color.width, height: Int(rows), depth: 1),
                to: gSeamTaaTex!, destinationSlice: 0, destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: Int(r0), z: 0))
        }
    }
    return made
}

// -Dmcopt.lod.taaTile (LodTaa): the far filter as a tile function dispatched inside the open level encoder (the frame's
// colour stays in tile memory: nothing is stored or reloaded). mode 1: the bare dispatch (an empty kernel), 2: the filter.
// Returns 1 when its history was (re)made, 0 when it ran, -1 when it couldn't (no open render encoder with one colour
// attachment, or no pipeline); err gets the reason once.
@_cdecl("mcl_seam_tile")
public func mcl_seam_tile(_ sPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
    _ frame: UnsafeRawPointer?, _ frameLength: Int32, _ err: UnsafeMutablePointer<CChar>?,
    _ errCap: Int32) -> Int32 {
    let s: LodSeam = mcObj(sPtr)!
    let enc: Enc = mcObj(encPtr)!
    guard let r = enc.render, enc.colorCount == 1, let color = enc.colors[0],
        let tileFn = s.tileFn else { return -1 }
    var made: Int32 = 0
    return autoreleasepool {
        if s.tilePso == nil || s.tileFormat != color.pixelFormat {
            s.tilePso = nil  // [s->tilePso release]
            let d = MTLTileRenderPipelineDescriptor()
            d.tileFunction = tileFn
            d.colorAttachments[0].pixelFormat = color.pixelFormat
            d.rasterSampleCount = 1
            d.threadgroupSizeMatchesTileSize = true
            var e: Error?
            do {
                s.tilePso = try s.ctx.device.makeRenderPipelineState(tileDescriptor: d,
                    options: [], reflection: nil)
            } catch {
                e = error
            }
            s.tileFormat = color.pixelFormat
            if s.tilePso == nil {
                mcWriteErr(err, errCap,
                    "seam_tile pipeline: \(e.map { ($0 as NSError).description } ?? "?")")
                return -1
            }
        }
        if s.tileTex[0] == nil || s.tileTex[0]!.width != color.width
            || s.tileTex[0]!.height != color.height
            || s.tileTex[0]!.pixelFormat != color.pixelFormat {
            for i in 0..<2 {
                s.tileTex[i] = nil  // [s->tileTex[i] release]
                let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: color.pixelFormat,
                    width: color.width, height: color.height, mipmapped: false)
                td.usage = [.shaderRead, .shaderWrite]
                td.storageMode = .private
                s.tileTex[i] = s.ctx.device.makeTexture(descriptor: td)
            }
            made = 1
        }
        r.setRenderPipelineState(s.tilePso!)
        r.setTileBytes(frame!, length: Int(frameLength), index: 0)
        r.setTileTexture(s.tileTex[1 - Int(s.tileCur)], index: 0)
        r.setTileTexture(s.tileTex[Int(s.tileCur)], index: 1)
        r.dispatchThreadsPerTile(MTLSize(width: r.tileWidth, height: r.tileHeight, depth: 1))
        s.tileCur = 1 - s.tileCur
        return made
    }
}
