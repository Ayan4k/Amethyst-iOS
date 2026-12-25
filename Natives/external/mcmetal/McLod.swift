// McLod.swift
// Swift port of mclod.m (far terrain: columns walk/composite, mesh cull/draw,
// position-keyed lists). Same exported mcl_* C symbols and signature shapes;
// Ctx*/Enc*/LodCols*/id cross as opaque pointers via McMetalTypes.swift's
// mcPtr/mcObj/mcIdPtr/mcIdObj (returned objects passRetained, received ones
// unretained, mcl_release balances one retain, as in the -fno-objc-arc code).
// Shared helpers mc_pre/mc_blit/mc_frame_cmd/mc_pre_end_encoders come from
// McMetal.swift in the same module, called directly with the Enc object;
// mc_pre/mc_frame_cmd return the MTLCommandBuffer, mc_blit the blit encoder.
// lodmesh.c stays C: lm_mesh is declared with @_silgen_name below.
// -Dmcopt.lod.taa's gSeamTaaOn/gSeamTaaHist/gSeamTaaBytes are the shared
// globals in McMetalTypes.swift (were externs from lodseam.m).
import Foundation
import Metal

let LOD_MAX_LAYOUTS = 8

// snprintf(err, cap, "%s", msg): writes nothing when err is nil or cap <= 0
// (the C call sites that skipped the nil check were UB in that case anyway).
func mcWriteErr(_ err: UnsafeMutablePointer<CChar>?, _ cap: Int32, _ msg: String) {
    guard let err, cap > 0 else { return }
    _ = msg.withCString { strlcpy(err, $0, Int(cap)) }
}

private func lodErr(_ e: Error?, _ what: String, _ err: UnsafeMutablePointer<CChar>?, _ cap: Int32) {
    // e.description in the original: NSError's description, not Swift's
    mcWriteErr(err, cap, "\(what): \(e.map { ($0 as NSError).description } ?? "unknown error")")
}

// Attachment count of the open render encoder (0: none open), for the caller to pick the flavor.
@_cdecl("mcl_attachments")
public func mcl_attachments(_ encPtr: UnsafeMutableRawPointer?) -> Int32 {
    let enc: Enc = mcObj(encPtr)!
    return enc.render != nil ? enc.colorCount : 0
}

// A shared buffer the CPU writes and the GPU reads (Apple silicon: the same memory).
@_cdecl("mcl_buffer")
public func mcl_buffer(_ ctxPtr: UnsafeMutableRawPointer?, _ size: UInt64) -> UnsafeMutableRawPointer? {
    let ctx: Ctx = mcObj(ctxPtr)!
    return mcIdPtr(ctx.device.makeBuffer(length: Int(size),
        options: [.storageModeShared, .hazardTrackingModeUntracked]))
}

@_cdecl("mcl_contents")
public func mcl_contents(_ bPtr: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    let b: MTLBuffer? = mcIdObj(bPtr)
    return b?.contents()
}

@_cdecl("mcl_release")
public func mcl_release(_ objPtr: UnsafeMutableRawPointer?) {
    guard let objPtr else { return }  // [nil release] was a no-op
    Unmanaged<AnyObject>.fromOpaque(objPtr).release()
}

// ---- far terrain per screen column (columns.metal): a compute walk in the pre command buffer, a composite in the level pass ----

// what a layout's pipeline draws: the walk's composite, the mesh's opaque faces, its plants
let LOD_PSO_COMP: Int32 = 0
let LOD_PSO_MESH: Int32 = 1
let LOD_PSO_PLANT: Int32 = 2

struct ColLayout {
    var colors: [MTLPixelFormat] = Array(repeating: .invalid, count: MAX_COLORS)
    var depth: MTLPixelFormat = .invalid
    var colorCount: Int32 = 0
    var gbuffer: Int32 = 0
    var kind: Int32 = 0
    var pso: MTLRenderPipelineState
}

final class LodCols {
    var ctx: Ctx!
    var library: MTLLibrary!
    var march: MTLComputePipelineState!
    var segMax: MTLComputePipelineState?
    var segFill: MTLComputePipelineState?
    var rows: MTLComputePipelineState?
    var meshReset: MTLComputePipelineState?
    var meshCull: MTLComputePipelineState?
    var meshFinish: MTLComputePipelineState?
    var meshQuads: MTLComputePipelineState?
    var meshFinish2: MTLComputePipelineState?
    var hzClear: MTLComputePipelineState?
    var hzPrefix: MTLComputePipelineState?
    var meshEmit: MTLComputePipelineState?
    var meshFinishList: MTLComputePipelineState?
    var meshVs: MTLFunction!
    var meshFsVanilla: MTLFunction!
    var meshFsGbuffer: MTLFunction!
    var plantVs: MTLFunction!
    var plantFsVanilla: MTLFunction!
    var plantFsGbuffer: MTLFunction!
    var meshIdx: MTLBuffer?   // {0, 1, 2, 2, 3, 0} + 4q for the survivors' 64-quad and the plants' 32-quad instances
    var plantIdx: MTLBuffer?
    var depthTest: MTLDepthStencilState?  // declared in the original, never set or used
    // -Dmcopt.lod.meshFences: the cull's outputs untracked, ordered by two fences instead: the draw's vertex stage waits for
    // this frame's cull (cullDone), the next cull waits for this frame's vertex stage (drawDone). The level pass's earlier
    // draws (the real terrain) then overlap the cull instead of waiting for it.
    var cullDone: MTLFence?
    var drawDone: MTLFence?
    var vs: MTLFunction!
    var fsVanilla: MTLFunction!
    var fsGbuffer: MTLFunction!
    var depth: MTLDepthStencilState?
    var atlasSampler: MTLSamplerState?  // the block atlas as the game samples blocks: nearest texels, blended mips
    var layouts: [ColLayout] = []
    // the culls' GPU time (the position-keyed lists' load-based switch): the next cull's encoder samples its start and end
    // into slot cullSlot (-1: none) of cullTimes
    var cullTimes: MTLCounterSampleBuffer?
    var cullSlot: Int32 = -1
    var cullTimesTried: Int32 = 0
    var cullCpu0: MTLTimestamp = 0
    var cullGpu0: MTLTimestamp = 0
    var cullLast: [UInt64] = Array(repeating: 0, count: 16)
}

@_cdecl("mcl_cols_new")
public func mcl_cols_new(_ ctxPtr: UnsafeMutableRawPointer?, _ source: UnsafePointer<CChar>?,
    _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> UnsafeMutableRawPointer? {
    let ctx: Ctx = mcObj(ctxPtr)!
    let cols: LodCols? = autoreleasepool {
        let o = MTLCompileOptions()
        o.languageVersion = .version3_1
        // safe math: under fast math the compiler may assume no NaN or infinity, and a walk whose exit test meets one may never
        // end (a GPU that never finishes a frame takes WindowServer down with it)
        o.mathMode = .safe
        var e: Error?
        let lib: MTLLibrary
        do {
            lib = try ctx.device.makeLibrary(source: String(cString: source!), options: o)
        } catch {
            lodErr(error, "columns.metal", err, errCap)
            return nil
        }
        guard let marchFn = lib.makeFunction(name: "lod_columns") else {
            mcWriteErr(err, errCap, "columns.metal: no lod_columns")
            return nil
        }
        // newComputePipelineStateWithFunction:error: with the original's reused
        // e (only a throw sets it; a missing function leaves it as it was)
        func makePso(_ fn: MTLFunction?) -> MTLComputePipelineState? {
            guard let fn else { return nil }
            do { return try ctx.device.makeComputePipelineState(function: fn) }
            catch { e = error; return nil }
        }
        guard let march = makePso(marchFn) else {
            lodErr(e, "lod_columns pipeline", err, errCap)
            return nil
        }
        // (on a failure below the original leaked the half-built LodCols and
        // everything in it; ARC releases them here instead)
        let l = LodCols()
        l.ctx = ctx
        l.cullSlot = -1
        l.library = lib
        l.march = march
        l.segMax = makePso(lib.makeFunction(name: "lod_seg_max"))
        l.segFill = makePso(lib.makeFunction(name: "lod_seg_fill"))
        if l.segMax == nil || l.segFill == nil {
            lodErr(e, "lod_seg pipelines", err, errCap)
            return nil
        }
        l.rows = makePso(lib.makeFunction(name: "lod_rows"))
        if l.rows == nil {
            lodErr(e, "lod_rows pipeline", err, errCap)
            return nil
        }
        l.vs = lib.makeFunction(name: "lod_comp_vs")
        l.fsVanilla = lib.makeFunction(name: "lod_comp_vanilla")
        l.fsGbuffer = lib.makeFunction(name: "lod_comp_gbuffer")
        let dd = MTLDepthStencilDescriptor()
        dd.depthCompareFunction = .greaterEqual  // the game's projection is reversed Z
        dd.isDepthWriteEnabled = true
        l.depth = ctx.device.makeDepthStencilState(descriptor: dd)
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .nearest
        sd.magFilter = .nearest
        sd.mipFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        l.atlasSampler = ctx.device.makeSamplerState(descriptor: sd)
        if l.vs == nil || l.fsVanilla == nil || l.fsGbuffer == nil {
            mcWriteErr(err, errCap, "columns.metal: missing entry points")
            return nil
        }
        // the mesh (-Dmcopt.lod.render=mesh)
        let kernels: [(String, ReferenceWritableKeyPath<LodCols, MTLComputePipelineState?>)] = [
            ("lod_mesh_reset", \.meshReset), ("lod_mesh_cull", \.meshCull), ("lod_mesh_finish", \.meshFinish),
            ("lod_mesh_quads", \.meshQuads), ("lod_mesh_finish2", \.meshFinish2), ("lod_mesh_hz_clear", \.hzClear),
            ("lod_mesh_hz_prefix", \.hzPrefix), ("lod_mesh_emit", \.meshEmit), ("lod_mesh_finish_list", \.meshFinishList),
        ]
        for (name, slot) in kernels {
            l[keyPath: slot] = makePso(lib.makeFunction(name: name))
            if l[keyPath: slot] == nil {
                lodErr(e, name, err, errCap)
                return nil
            }
        }
        l.meshVs = lib.makeFunction(name: "lod_mesh_vs2")
        l.meshFsVanilla = lib.makeFunction(name: "lod_mesh_vanilla")
        l.meshFsGbuffer = lib.makeFunction(name: "lod_mesh_gbuffer")
        l.plantVs = lib.makeFunction(name: "lod_mesh_plant_vs")
        l.plantFsVanilla = lib.makeFunction(name: "lod_mesh_plant_vanilla")
        l.plantFsGbuffer = lib.makeFunction(name: "lod_mesh_plant_gbuffer")
        if l.meshVs == nil || l.meshFsVanilla == nil || l.meshFsGbuffer == nil
            || l.plantVs == nil || l.plantFsVanilla == nil || l.plantFsGbuffer == nil {
            mcWriteErr(err, errCap, "columns.metal: missing mesh entry points")
            return nil
        }
        var idx = [UInt16](repeating: 0, count: 64 * 6)
        for q in 0..<64 {
            let b = UInt16(q * 4)
            let k: [UInt16] = [b, b + 1, b + 2, b + 2, b + 3, b]
            for i in 0..<6 { idx[q * 6 + i] = k[i] }
        }
        l.meshIdx = idx.withUnsafeBufferPointer {
            ctx.device.makeBuffer(bytes: $0.baseAddress!, length: idx.count * MemoryLayout<UInt16>.size,
                options: .storageModeShared)
        }
        l.cullDone = ctx.device.makeFence()
        l.drawDone = ctx.device.makeFence()
        l.plantIdx = idx.withUnsafeBufferPointer {
            ctx.device.makeBuffer(bytes: $0.baseAddress!, length: 32 * 6 * MemoryLayout<UInt16>.size,
                options: .storageModeShared)
        }
        return l
    }
    return mcPtr(cols)
}

private func colPipeline(_ l: LodCols, _ enc: Enc, _ gbuffer: Int32, _ kind: Int32,
    _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> MTLRenderPipelineState? {
    for k in l.layouts {
        if k.colorCount != enc.colorCount || k.gbuffer != gbuffer || k.kind != kind { continue }
        if (enc.depth?.pixelFormat ?? .invalid) != k.depth { continue }
        var same = true
        for c in 0..<Int(enc.colorCount) {
            if (enc.colors[c]?.pixelFormat ?? .invalid) != k.colors[c] { same = false }
        }
        if same { return k.pso }
    }
    return autoreleasepool {
        let pd = MTLRenderPipelineDescriptor()
        pd.label = gbuffer != 0 ? "lod columns gbuffer" : "lod columns vanilla"
        pd.vertexFunction = kind == LOD_PSO_MESH ? l.meshVs : kind == LOD_PSO_PLANT ? l.plantVs : l.vs
        if kind == LOD_PSO_MESH {
            pd.fragmentFunction = gbuffer != 0 ? l.meshFsGbuffer : l.meshFsVanilla
        } else if kind == LOD_PSO_PLANT {
            pd.fragmentFunction = gbuffer != 0 ? l.plantFsGbuffer : l.plantFsVanilla
        } else {
            pd.fragmentFunction = gbuffer != 0 ? l.fsGbuffer : l.fsVanilla
        }
        for c in 0..<Int(enc.colorCount) {
            guard let color = enc.colors[c] else { continue }
            pd.colorAttachments[c].pixelFormat = color.pixelFormat
            let written = gbuffer != 0 ? (c >= 1 && c <= 4) : c == 0
            pd.colorAttachments[c].writeMask = written ? .all : []
        }
        pd.depthAttachmentPixelFormat = enc.depth?.pixelFormat ?? .invalid
        pd.inputPrimitiveTopology = .triangle
        let pso: MTLRenderPipelineState
        do {
            pso = try l.ctx.device.makeRenderPipelineState(descriptor: pd)
        } catch {
            lodErr(error, "lod columns pipeline", err, errCap)
            return nil
        }
        if l.layouts.count == LOD_MAX_LAYOUTS {
            l.layouts.removeFirst()  // releases layouts[0].pso, shifts the rest down
        }
        var k = ColLayout(pso: pso)
        k.colorCount = enc.colorCount
        for c in 0..<Int(enc.colorCount) {
            k.colors[c] = enc.colors[c]?.pixelFormat ?? .invalid
        }
        k.depth = pd.depthAttachmentPixelFormat
        k.gbuffer = gbuffer
        k.kind = kind
        l.layouts.append(k)
        return pso
    }
}

// The column walk, in an encoder of its own in the pre command buffer (it runs before anything in the frame's command
// buffer; `out` is hazard-tracked, so the composite that reads it waits for it, and the next frame's walk for the composite).
// segments < 0: the row-split walk, -segments threads per column (lod_rows);
// segments 0: the serial walk (a thread per column); else the segmented walk: `segments` (the level count) threads per
// column, a pass for each stretch's highest elevation into segMax, then the fill.
@_cdecl("mcl_cols_march")
public func mcl_cols_march(_ lPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
    _ frame: UnsafeRawPointer?, _ frameLength: Int32, _ geomPtr: UnsafeMutableRawPointer?,
    _ colorPtr: UnsafeMutableRawPointer?, _ maxmipPtr: UnsafeMutableRawPointer?,
    _ maskPtr: UnsafeMutableRawPointer?, _ outPtr: UnsafeMutableRawPointer?,
    _ dbgPtr: UnsafeMutableRawPointer?, _ crownsPtr: UnsafeMutableRawPointer?,
    _ columns: Int32, _ segments: Int32, _ segMaxPtr: UnsafeMutableRawPointer?,
    _ texWordsPtr: UnsafeMutableRawPointer?, _ palettePtr: UnsafeMutableRawPointer?) {
    if columns <= 0 { return }
    let l: LodCols = mcObj(lPtr)!
    let enc: Enc = mcObj(encPtr)!
    let geom: MTLBuffer? = mcIdObj(geomPtr)
    let color: MTLBuffer? = mcIdObj(colorPtr)
    let maxmip: MTLBuffer? = mcIdObj(maxmipPtr)
    let mask: MTLBuffer? = mcIdObj(maskPtr)
    let out: MTLBuffer? = mcIdObj(outPtr)
    let dbg: MTLBuffer? = mcIdObj(dbgPtr)
    let crowns: MTLBuffer? = mcIdObj(crownsPtr)
    let segMax: MTLBuffer? = mcIdObj(segMaxPtr)
    let texWords: MTLBuffer? = mcIdObj(texWordsPtr)
    let palette: MTLBuffer? = mcIdObj(palettePtr)
    mc_pre_end_encoders(enc)
    autoreleasepool {
        // a nil encoder made every message below a no-op in the original
        guard let c = mc_pre(enc).makeComputeCommandEncoder() else { return }
        c.label = "lod columns"
        c.setBytes(frame!, length: Int(frameLength), index: 0)
        c.setBuffer(geom, offset: 0, index: 1)
        c.setBuffer(color, offset: 0, index: 2)
        c.setBuffer(maxmip, offset: 0, index: 3)
        c.setBuffer(mask, offset: 0, index: 4)
        c.setBuffer(dbg, offset: 0, index: 6)
        c.setBuffer(crowns, offset: 0, index: 7)
        // level 0's texture words and plant words, and the palette (plant profiles)
        c.setBuffer(texWords, offset: 0, index: 9)
        c.setBuffer(palette, offset: 0, index: 10)
        if segments < 0 {
            c.setComputePipelineState(l.rows!)
            c.setBuffer(out, offset: 0, index: 5)
            let n = Int(columns) * -Int(segments)
            c.dispatchThreads(MTLSize(width: n, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: min(64, l.rows!.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        } else if segments == 0 {
            c.setComputePipelineState(l.march)
            c.setBuffer(out, offset: 0, index: 5)
            let tg = min(64, l.march.maxTotalThreadsPerThreadgroup)
            c.dispatchThreads(MTLSize(width: Int(columns), height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: tg, height: 1, depth: 1))
        } else {
            let n = Int(columns) * Int(segments)
            c.setComputePipelineState(l.segMax!)
            c.setBuffer(segMax, offset: 0, index: 5)
            c.dispatchThreads(MTLSize(width: n, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: min(64, l.segMax!.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(l.segFill!)
            c.setBuffer(out, offset: 0, index: 5)
            c.setBuffer(segMax, offset: 0, index: 8)
            c.dispatchThreads(MTLSize(width: n, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: min(64, l.segFill!.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        }
        c.endEncoding()
    }
}

// The composite: a quad over the band's rows into the open render encoder (shaders off: color 0 and depth; native shading:
// its G-buffer). Leaves pipeline, depth and cull state changed: the caller puts the game's back. 0, or -1 with err set.
@_cdecl("mcl_cols_composite")
public func mcl_cols_composite(_ lPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
    _ gbuffer: Int32, _ frame: UnsafeRawPointer?, _ frameLength: Int32,
    _ outPtr: UnsafeMutableRawPointer?, _ geomPtr: UnsafeMutableRawPointer?,
    _ colorPtr: UnsafeMutableRawPointer?, _ crownsPtr: UnsafeMutableRawPointer?,
    _ texWordsPtr: UnsafeMutableRawPointer?, _ palettePtr: UnsafeMutableRawPointer?,
    _ atlasPtr: UnsafeMutableRawPointer?, _ err: UnsafeMutablePointer<CChar>?,
    _ errCap: Int32) -> Int32 {
    let l: LodCols = mcObj(lPtr)!
    let enc: Enc = mcObj(encPtr)!
    guard let r = enc.render else { return 0 }
    guard let pso = colPipeline(l, enc, gbuffer, LOD_PSO_COMP, err, errCap) else { return -1 }
    let out: MTLBuffer? = mcIdObj(outPtr)
    let geom: MTLBuffer? = mcIdObj(geomPtr)
    let color: MTLBuffer? = mcIdObj(colorPtr)
    let crowns: MTLBuffer? = mcIdObj(crownsPtr)
    let texWords: MTLBuffer? = mcIdObj(texWordsPtr)
    let palette: MTLBuffer? = mcIdObj(palettePtr)
    let atlas: MTLTexture? = mcIdObj(atlasPtr)
    r.pushDebugGroup("lod columns")
    r.setRenderPipelineState(pso)
    r.setDepthStencilState(l.depth)
    r.setCullMode(.none)
    r.setTriangleFillMode(.fill)
    r.setDepthBias(0, slopeScale: 0, clamp: 0)
    r.setVertexBytes(frame!, length: Int(frameLength), index: 22)
    r.setFragmentBytes(frame!, length: Int(frameLength), index: 22)
    r.setFragmentBuffer(out, offset: 0, index: 23)
    r.setFragmentBuffer(geom, offset: 0, index: 24)
    r.setFragmentBuffer(color, offset: 0, index: 25)
    r.setFragmentBuffer(crowns, offset: 0, index: 26)
    r.setFragmentBuffer(texWords, offset: 0, index: 27)
    r.setFragmentBuffer(palette, offset: 0, index: 28)
    r.setFragmentTexture(atlas, index: 20)
    r.setFragmentSamplerState(l.atlasSampler, index: 14)
    r.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    r.popDebugGroup()
    return 0
}

// A GPU-only, hazard-tracked buffer (the walk's output: written by one command buffer, read by the next).
@_cdecl("mcl_private_buffer")
public func mcl_private_buffer(_ ctxPtr: UnsafeMutableRawPointer?, _ size: UInt64) -> UnsafeMutableRawPointer? {
    let ctx: Ctx = mcObj(ctxPtr)!
    return mcIdPtr(ctx.device.makeBuffer(length: Int(size), options: .storageModePrivate))
}

// A GPU-only buffer without hazard tracking: the mesh's cull outputs when fences order them (mcl_mesh_cull / mcl_mesh_draw).
@_cdecl("mcl_private_untracked_buffer")
public func mcl_private_untracked_buffer(_ ctxPtr: UnsafeMutableRawPointer?, _ size: UInt64) -> UnsafeMutableRawPointer? {
    let ctx: Ctx = mcObj(ctxPtr)!
    return mcIdPtr(ctx.device.makeBuffer(length: Int(size),
        options: [.storageModePrivate, .hazardTrackingModeUntracked]))
}

// The open render encoder's viewport, width << 16 | height (0: none open).
@_cdecl("mcl_enc_size")
public func mcl_enc_size(_ encPtr: UnsafeMutableRawPointer?) -> Int32 {
    let enc: Enc = mcObj(encPtr)!
    return enc.render != nil ? (enc.width << 16) | (enc.height & 0xFFFF) : 0
}

// ---- far terrain as meshes (-Dmcopt.lod.render=mesh) ----

// lodmesh.c (stays C): int lm_mesh(const LmIn *in, uint32_t *header, uint32_t *quads, int cap)
@_silgen_name("lm_mesh")
func lm_mesh(_ inPtr: UnsafeRawPointer?, _ header: UnsafeMutablePointer<UInt32>?,
    _ quads: UnsafeMutablePointer<UInt32>?, _ cap: Int32) -> Int32

// Meshes one tile of the clipmap (lodmesh.c), from any thread: the quads' count, or -1 when cap is too small.
@_cdecl("mcl_mesh_tile")
public func mcl_mesh_tile(_ geom: UnsafePointer<UInt32>?, _ crown: UnsafePointer<UInt32>?,
    _ runs: UnsafePointer<UInt32>?, _ plantA: UnsafePointer<UInt32>?, _ plantB: UnsafePointer<UInt32>?,
    _ logN: Int32, _ level: Int32, _ tx: Int32, _ tz: Int32, _ neighbors: Int32, _ block: Int32,
    _ header: UnsafeMutablePointer<UInt32>?, _ quads: UnsafeMutablePointer<UInt32>?, _ cap: Int32) -> Int32 {
    // LmIn (lodmesh.h) laid out by hand, so no Swift struct layout is assumed:
    // five pointers at 0/8/16/24/32, then logN/level/tx/tz/neighbors/block
    // as int32 at 40/44/48/52/56/60 (64 bytes total).
    let inBuf = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8)
    defer { inBuf.deallocate() }
    inBuf.storeBytes(of: geom, toByteOffset: 0, as: UnsafePointer<UInt32>?.self)
    inBuf.storeBytes(of: crown, toByteOffset: 8, as: UnsafePointer<UInt32>?.self)
    inBuf.storeBytes(of: runs, toByteOffset: 16, as: UnsafePointer<UInt32>?.self)
    inBuf.storeBytes(of: plantA, toByteOffset: 24, as: UnsafePointer<UInt32>?.self)
    inBuf.storeBytes(of: plantB, toByteOffset: 32, as: UnsafePointer<UInt32>?.self)
    inBuf.storeBytes(of: logN, toByteOffset: 40, as: Int32.self)
    inBuf.storeBytes(of: level, toByteOffset: 44, as: Int32.self)
    inBuf.storeBytes(of: tx, toByteOffset: 48, as: Int32.self)
    inBuf.storeBytes(of: tz, toByteOffset: 52, as: Int32.self)
    inBuf.storeBytes(of: neighbors, toByteOffset: 56, as: Int32.self)
    inBuf.storeBytes(of: block, toByteOffset: 60, as: Int32.self)
    return lm_mesh(inBuf, header, quads, cap)
}

// ---- the culls' GPU time ----

let CULL_SLOTS: Int32 = 16

// The cull's encoder in the pre command buffer, sampling its GPU start and end when a slot was asked for.
private func cullEncoder(_ l: LodCols, _ enc: Enc) -> MTLComputeCommandEncoder? {
    let cb = mc_pre(enc)
    let slot = l.cullSlot
    l.cullSlot = -1
    guard slot >= 0, let cullTimes = l.cullTimes else { return cb.makeComputeCommandEncoder() }
    let d = MTLComputePassDescriptor()
    d.sampleBufferAttachments[0].sampleBuffer = cullTimes
    d.sampleBufferAttachments[0].startOfEncoderSampleIndex = Int(2 * slot)
    d.sampleBufferAttachments[0].endOfEncoderSampleIndex = Int(2 * slot + 1)
    return cb.makeComputeCommandEncoder(descriptor: d)
}

// The next cull (mcl_mesh_cull or mcl_pk_cull) samples its GPU start and end into slot (0-15): 0, or -1 when the GPU can't.
@_cdecl("mcl_cull_time_slot")
public func mcl_cull_time_slot(_ lPtr: UnsafeMutableRawPointer?, _ slot: Int32) -> Int32 {
    let l: LodCols = mcObj(lPtr)!
    if l.cullTimesTried == 0 {
        l.cullTimesTried = 1
        let device = l.ctx.device!
        if device.supportsCounterSampling(.atStageBoundary) {
            autoreleasepool {
                for set in device.counterSets ?? [] {
                    if set.name != MTLCommonCounterSet.timestamp.rawValue { continue }
                    let d = MTLCounterSampleBufferDescriptor()
                    d.counterSet = set
                    d.storageMode = .shared
                    d.sampleCount = Int(CULL_SLOTS * 2)
                    l.cullTimes = try? device.makeCounterSampleBuffer(descriptor: d)
                    device.sampleTimestamps(&l.cullCpu0, gpuTimestamp: &l.cullGpu0)
                    break
                }
            }
        }
    }
    if l.cullTimes == nil || slot < 0 || slot >= CULL_SLOTS { return -1 }
    l.cullSlot = slot
    return 0
}

// The GPU time (ms) of the cull that sampled into slot, once its frame completed; -1 when there's no new sample there.
@_cdecl("mcl_cull_time_read")
public func mcl_cull_time_read(_ lPtr: UnsafeMutableRawPointer?, _ slot: Int32) -> Double {
    let l: LodCols = mcObj(lPtr)!
    guard let cullTimes = l.cullTimes, slot >= 0, slot < CULL_SLOTS else { return -1 }
    var cpu1: MTLTimestamp = 0
    var gpu1: MTLTimestamp = 0
    l.ctx.device.sampleTimestamps(&cpu1, gpuTimestamp: &gpu1)
    // (timestamps are in GPU ticks; the CPU side of the calibration pair is in nanoseconds)
    if gpu1 <= l.cullGpu0 || cpu1 <= l.cullCpu0 { return -1 }
    let nsPerTick = Double(cpu1 - l.cullCpu0) / Double(gpu1 - l.cullGpu0)
    var ms: Double = -1
    autoreleasepool {
        if let data = try? cullTimes.resolveCounterRange(Int(2 * slot)..<Int(2 * slot + 2)),
            data.count >= 2 * MemoryLayout<MTLCounterResultTimestamp>.size {
            data.withUnsafeBytes { raw in
                let ts = raw.bindMemory(to: MTLCounterResultTimestamp.self)
                let a = ts[0].timestamp
                let b = ts[1].timestamp
                // MTLCounterErrorValue is UINT64_MAX (the C macro isn't imported into Swift).
                if a != UInt64.max && b != UInt64.max && a != 0 && b > a
                    && a != l.cullLast[Int(slot)] {
                    l.cullLast[Int(slot)] = a
                    ms = Double(b - a) * nsPerTick / 1e6
                }
            }
        }
    }
    return ms
}

// The mesh's per-frame selection, in an encoder of its own in the pre command buffer: the block cull (blocks: threads, a
// block of every level's window each), then every candidate quad (an indirect dispatch the block cull sizes), leaving the
// draws' indirect arguments in args. args, inst, plantInst and survivors are GPU-only and hazard-tracked: the draws in
// this frame's level pass wait for them.
@_cdecl("mcl_mesh_cull")
public func mcl_mesh_cull(_ lPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
    _ frame: UnsafeRawPointer?, _ frameLength: Int32, _ comp: UnsafeRawPointer?, _ compLength: Int32,
    _ tablePtr: UnsafeMutableRawPointer?, _ arenaPtr: UnsafeMutableRawPointer?,
    _ maskPtr: UnsafeMutableRawPointer?, _ argsPtr: UnsafeMutableRawPointer?,
    _ instPtr: UnsafeMutableRawPointer?, _ plantInstPtr: UnsafeMutableRawPointer?,
    _ survivorsPtr: UnsafeMutableRawPointer?, _ horizonPtr: UnsafeMutableRawPointer?,
    _ listPtr: UnsafeMutableRawPointer?, _ geomPtr: UnsafeMutableRawPointer?,
    _ crownsPtr: UnsafeMutableRawPointer?, _ blocks: Int32, _ fences: Int32) {
    let l: LodCols = mcObj(lPtr)!
    let enc: Enc = mcObj(encPtr)!
    let table: MTLBuffer? = mcIdObj(tablePtr)
    let arena: MTLBuffer? = mcIdObj(arenaPtr)
    let mask: MTLBuffer? = mcIdObj(maskPtr)
    let args: MTLBuffer? = mcIdObj(argsPtr)
    let inst: MTLBuffer? = mcIdObj(instPtr)
    let plantInst: MTLBuffer? = mcIdObj(plantInstPtr)
    let survivors: MTLBuffer? = mcIdObj(survivorsPtr)
    let horizon: MTLBuffer? = mcIdObj(horizonPtr)
    let list: MTLBuffer? = mcIdObj(listPtr)
    let geom: MTLBuffer? = mcIdObj(geomPtr)
    let crowns: MTLBuffer? = mcIdObj(crownsPtr)
    mc_pre_end_encoders(enc)
    autoreleasepool {
        guard let c = cullEncoder(l, enc) else { return }
        c.label = "lod mesh cull"
        if fences != 0 { c.waitForFence(l.drawDone!) }
        c.setBytes(frame!, length: Int(frameLength), index: 0)
        c.setBuffer(table, offset: 0, index: 1)
        c.setBuffer(arena, offset: 0, index: 2)
        c.setBuffer(mask, offset: 0, index: 3)
        c.setBuffer(args, offset: 0, index: 4)
        c.setBuffer(inst, offset: 0, index: 5)
        c.setBuffer(plantInst, offset: 0, index: 6)
        c.setBuffer(survivors, offset: 0, index: 7)
        c.setBytes(comp!, length: Int(compLength), index: 22)
        c.setBuffer(inst, offset: 0, index: 23)
        c.setBuffer(arena, offset: 0, index: 24)
        c.setBuffer(horizon, offset: 0, index: 8)
        c.setBuffer(list, offset: 0, index: 9)
        c.setBuffer(geom, offset: 0, index: 12)
        c.setBuffer(crowns, offset: 0, index: 13)
        c.setComputePipelineState(l.meshReset!)
        c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        c.setComputePipelineState(l.hzClear!)
        c.dispatchThreads(MTLSize(width: 4096 * 128, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        // (the real terrain as an occluder: the far terrain's lowest tangent per horizon bin first)
        let farMin = (frame!.assumingMemoryBound(to: Int32.self)[98] & 16) != 0
            ? pkPso(l, "lod_mesh_far_min") : nil
        if let farMin {
            c.setComputePipelineState(farMin)
            c.dispatchThreads(MTLSize(width: Int(blocks), height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
        }
        c.setComputePipelineState(l.meshCull!)
        c.dispatchThreads(MTLSize(width: Int(blocks), height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(l.meshFinishList!)
        c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        c.setComputePipelineState(l.hzPrefix!)
        c.dispatchThreads(MTLSize(width: 4096, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(l.meshEmit!)
        c.dispatchThreadgroups(indirectBuffer: args!, indirectBufferOffset: 19 * 4,
            threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(l.meshFinish!)
        c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(l.meshQuads!)
        c.dispatchThreadgroups(indirectBuffer: args!, indirectBufferOffset: 16 * 4,
            threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(l.meshFinish2!)
        c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        if fences != 0 { c.updateFence(l.cullDone!) }
        c.endEncoding()
    }
}

// The mesh's two indirect draws into the open render encoder (shaders off: color 0 and depth; native shading: its
// G-buffer): the opaque faces that survived the culls, then the plants (two-sided, cut to their sprites). Leaves pipeline,
// depth and cull state changed: the caller puts the game's back. 0, or -1 with err set.
@_cdecl("mcl_mesh_draw")
public func mcl_mesh_draw(_ lPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
    _ gbuffer: Int32, _ comp: UnsafeRawPointer?, _ compLength: Int32,
    _ arenaPtr: UnsafeMutableRawPointer?, _ argsPtr: UnsafeMutableRawPointer?,
    _ instPtr: UnsafeMutableRawPointer?, _ plantInstPtr: UnsafeMutableRawPointer?,
    _ survivorsPtr: UnsafeMutableRawPointer?, _ geomPtr: UnsafeMutableRawPointer?,
    _ colorPtr: UnsafeMutableRawPointer?, _ crownsPtr: UnsafeMutableRawPointer?,
    _ texWordsPtr: UnsafeMutableRawPointer?, _ palettePtr: UnsafeMutableRawPointer?,
    _ atlasPtr: UnsafeMutableRawPointer?, _ tablePtr: UnsafeMutableRawPointer?,
    _ meshFrame: UnsafeRawPointer?, _ meshFrameLength: Int32, _ fences: Int32,
    _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> Int32 {
    let l: LodCols = mcObj(lPtr)!
    let enc: Enc = mcObj(encPtr)!
    guard let r = enc.render else { return 0 }
    guard let pso = colPipeline(l, enc, gbuffer, LOD_PSO_MESH, err, errCap),
        let ppso = colPipeline(l, enc, gbuffer, LOD_PSO_PLANT, err, errCap) else { return -1 }
    let arena: MTLBuffer? = mcIdObj(arenaPtr)
    let args: MTLBuffer? = mcIdObj(argsPtr)
    let inst: MTLBuffer? = mcIdObj(instPtr)
    let plantInst: MTLBuffer? = mcIdObj(plantInstPtr)
    let survivors: MTLBuffer? = mcIdObj(survivorsPtr)
    let geom: MTLBuffer? = mcIdObj(geomPtr)
    let color: MTLBuffer? = mcIdObj(colorPtr)
    let crowns: MTLBuffer? = mcIdObj(crownsPtr)
    let texWords: MTLBuffer? = mcIdObj(texWordsPtr)
    let palette: MTLBuffer? = mcIdObj(palettePtr)
    let atlas: MTLTexture? = mcIdObj(atlasPtr)
    let table: MTLBuffer? = mcIdObj(tablePtr)
    r.pushDebugGroup("lod mesh")
    if fences != 0 { r.waitForFence(l.cullDone!, before: .vertex) }
    r.setDepthStencilState(l.depth)
    r.setTriangleFillMode(.fill)
    r.setDepthBias(0, slopeScale: 0, clamp: 0)
    r.setVertexBytes(comp!, length: Int(compLength), index: 22)
    r.setFragmentBytes(comp!, length: Int(compLength), index: 22)
    r.setVertexBuffer(arena, offset: 0, index: 24)
    r.setVertexBuffer(args, offset: 0, index: 25)
    r.setVertexBuffer(survivors, offset: 0, index: 26)
    r.setFragmentBuffer(geom, offset: 0, index: 24)
    r.setFragmentBuffer(color, offset: 0, index: 25)
    r.setFragmentBuffer(crowns, offset: 0, index: 26)
    r.setFragmentBuffer(texWords, offset: 0, index: 27)
    r.setFragmentBuffer(palette, offset: 0, index: 28)
    r.setFragmentTexture(atlas, index: 20)
    r.setFragmentSamplerState(l.atlasSampler, index: 14)
    // the vertex stage's skirt feet: the tile table, the clipmap's words, MeshFrame
    r.setVertexBuffer(table, offset: 0, index: 27)
    r.setFragmentBuffer(table, offset: 0, index: 29)   // (-Dmcopt.lod.dissolve: the fragment stage reads install times; unused otherwise)
    // (-Dmcopt.lod.taa, lodseam.m: the far terrain's temporal filter's history and constants; set only with the flag)
    if gSeamTaaOn != 0, let hist = gSeamTaaHist {
        r.setFragmentTexture(hist, index: 21)
        gSeamTaaBytes.withUnsafeBytes { raw in
            r.setFragmentBytes(raw.baseAddress!, length: gSeamTaaBytes.count, index: 30)  // sizeof: 96
        }
    }
    r.setVertexBuffer(geom, offset: 0, index: 28)
    r.setVertexBuffer(crowns, offset: 0, index: 29)
    r.setVertexBytes(meshFrame!, length: Int(meshFrameLength), index: 30)
    r.setRenderPipelineState(pso)
    r.setCullMode(.back)
    r.setVertexBuffer(inst, offset: 0, index: 23)
    r.drawIndexedPrimitives(type: .triangle, indexType: .uint16, indexBuffer: l.meshIdx!,
        indexBufferOffset: 0, indirectBuffer: args!, indirectBufferOffset: 0)
    r.setRenderPipelineState(ppso)
    r.setCullMode(.none)
    r.setVertexBuffer(plantInst, offset: 0, index: 23)
    r.drawIndexedPrimitives(type: .triangle, indexType: .uint16, indexBuffer: l.plantIdx!,
        indexBufferOffset: 0, indirectBuffer: args!, indirectBufferOffset: 5 * 4)
    if fences != 0 { r.updateFence(l.drawDone!, after: .vertex) }
    r.popDebugGroup()
    return 0
}

// ---- position-keyed candidate lists (-Dmcopt.lod.pk; columns.metal lod_pk_*) ----

// (the original's static cache[24]/names[24]/count, shared by every LodCols:
// the first library a name was made from wins, and past 24 nothing is cached)
private var pkPsoCache: [MTLComputePipelineState] = []
private var pkPsoNames: [String] = []

private func pkPso(_ l: LodCols, _ name: String) -> MTLComputePipelineState? {
    for i in 0..<pkPsoNames.count {
        if pkPsoNames[i] == name { return pkPsoCache[i] }
    }
    return autoreleasepool {
        var e: Error?
        var p: MTLComputePipelineState?
        if let fn = l.library.makeFunction(name: name) {
            do { p = try l.ctx.device.makeComputePipelineState(function: fn) }
            catch { e = error }
        }
        guard let p else {
            fputs("mcopt-lod: \(name): \(e.map { ($0 as NSError).description } ?? "missing")\n", stderr)
            return nil
        }
        if pkPsoCache.count < 24 {
            pkPsoCache.append(p)
            pkPsoNames.append(name)
        }
        return p
    }
}

// A shared (CPU-readable), hazard-tracked buffer: the position-keyed lists' sector table.
@_cdecl("mcl_shared_tracked_buffer")
public func mcl_shared_tracked_buffer(_ ctxPtr: UnsafeMutableRawPointer?, _ size: UInt64) -> UnsafeMutableRawPointer? {
    let ctx: Ctx = mcObj(ctxPtr)!
    return mcIdPtr(ctx.device.makeBuffer(length: Int(size), options: .storageModeShared))
}

// The position-keyed lists' passes, in an encoder of their own in the pre command buffer: the position pass over the sectors
// params name (rebuild != 0), then (draw != 0) the live cull (the full cull's kernels over the live ring's blocks and the
// stale sectors' in view) and the per-frame pass over the drawable sectors in view, which append to the same draws'
// arguments in frameArgs (mcl_mesh_draw draws them: inst = pkInst, which also holds the sectors' stand-ins from
// PkParams.standBase on, plantInst = framePlants, survivors = frameSurv). bufs:
// table, arena, mask, pkArgs, pkInst, plantSec, recs, horizon, blockList, geom, crowns, sec, stand, list, frameArgs,
// frameSurv, framePlants. Returns -1 when a pipeline is missing (nothing encoded).
@_cdecl("mcl_pk_cull")
public func mcl_pk_cull(_ lPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
    _ frame: UnsafeRawPointer?, _ frameLength: Int32, _ comp: UnsafeRawPointer?, _ compLength: Int32,
    _ params: UnsafeRawPointer?, _ paramsLength: Int32, _ bufs: UnsafePointer<Int64>?,
    _ rebuild: Int32, _ draw: Int32, _ blocks: Int32) -> Int32 {
    let l: LodCols = mcObj(lPtr)!
    let enc: Enc = mcObj(encPtr)!
    let reset = pkPso(l, "lod_pk_reset")
    let hzClear = pkPso(l, "lod_pk_hz_clear")
    let cull = pkPso(l, "lod_pk_cull")
    let emit = pkPso(l, "lod_pk_emit")
    let quads = pkPso(l, "lod_pk_quads")
    let select = pkPso(l, "lod_pk_select")
    let framePass = pkPso(l, "lod_pk_frame")
    let plants = pkPso(l, "lod_pk_plants")
    let finish = pkPso(l, "lod_pk_finish")
    let live = pkPso(l, "lod_pk_live")
    let prefix = pkPso(l, "lod_pk_hz_prefix")
    guard let reset, let hzClear, let cull, let emit, let quads, let select, let framePass,
        let plants, let finish, let live, let prefix else { return -1 }
    // (the real terrain as an occluder: the far terrain's lowest tangent per horizon bin before the occluders)
    let realOcc = (frame!.assumingMemoryBound(to: Int32.self)[98] & 16) != 0
    let pkFarMin = realOcc ? pkPso(l, "lod_pk_far_min") : nil
    let liveFarMin = realOcc ? pkPso(l, "lod_pk_live_far_min") : nil
    if realOcc && (pkFarMin == nil || liveFarMin == nil) { return -1 }
    // #define B(i) ((id<MTLBuffer>) (void *) bufs[i])
    func B(_ i: Int) -> MTLBuffer? {
        let addr = bufs![i]
        guard addr != 0, let ptr = UnsafeMutableRawPointer(bitPattern: Int(addr)) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? MTLBuffer
    }
    mc_pre_end_encoders(enc)
    autoreleasepool {
        guard let c = cullEncoder(l, enc) else { return }
        c.label = "lod pk"
        c.setBytes(frame!, length: Int(frameLength), index: 0)
        c.setBytes(params!, length: Int(paramsLength), index: 14)
        if rebuild != 0 {
            c.setBuffer(B(0), offset: 0, index: 1)
            c.setBuffer(B(1), offset: 0, index: 2)
            c.setBuffer(B(2), offset: 0, index: 3)
            c.setBuffer(B(3), offset: 0, index: 4)
            c.setBuffer(B(4), offset: 0, index: 5)
            c.setBuffer(B(5), offset: 0, index: 6)
            c.setBuffer(B(6), offset: 0, index: 7)
            c.setBuffer(B(7), offset: 0, index: 8)
            c.setBuffer(B(8), offset: 0, index: 9)
            c.setBuffer(B(9), offset: 0, index: 12)
            c.setBuffer(B(10), offset: 0, index: 13)
            c.setBuffer(B(11), offset: 0, index: 15)
            c.setBuffer(B(12), offset: 0, index: 16)
            c.setComputePipelineState(reset)
            c.dispatchThreads(MTLSize(width: 128, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.setComputePipelineState(hzClear)
            c.dispatchThreads(MTLSize(width: 4096 * 128, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            if realOcc {
                c.setComputePipelineState(pkFarMin!)
                c.dispatchThreads(MTLSize(width: Int(blocks), height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
                c.memoryBarrier(scope: .buffers)
            }
            c.setComputePipelineState(cull)
            c.dispatchThreads(MTLSize(width: Int(blocks), height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(l.meshFinishList!)
            c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
            c.setComputePipelineState(prefix)
            c.dispatchThreads(MTLSize(width: 4096, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(emit)
            c.dispatchThreadgroups(indirectBuffer: B(3)!, indirectBufferOffset: 19 * 4,
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(l.meshFinish!)
            c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(quads)
            c.dispatchThreadgroups(indirectBuffer: B(3)!, indirectBufferOffset: 16 * 4,
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
        }
        if draw == 2 {
            // the live cull: the full cull's kernels over the stale sectors' blocks (and a live ring's, when maskDist.w has one)
            // (args, survivors and plants from the start; the lists append theirs after)
            c.setBuffer(B(0), offset: 0, index: 1)
            c.setBuffer(B(1), offset: 0, index: 2)
            c.setBuffer(B(2), offset: 0, index: 3)
            c.setBuffer(B(14), offset: 0, index: 4)
            c.setBuffer(B(4), offset: 0, index: 5)
            c.setBuffer(B(16), offset: 0, index: 6)
            c.setBuffer(B(15), offset: 0, index: 7)
            c.setBuffer(B(7), offset: 0, index: 8)
            c.setBuffer(B(8), offset: 0, index: 9)
            c.setBuffer(B(9), offset: 0, index: 12)
            c.setBuffer(B(10), offset: 0, index: 13)
            c.setBytes(comp!, length: Int(compLength), index: 22)
            c.setBuffer(B(4), offset: 0, index: 23)
            c.setBuffer(B(1), offset: 0, index: 24)
            c.setComputePipelineState(l.meshReset!)
            c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
            c.setComputePipelineState(l.hzClear!)
            c.dispatchThreads(MTLSize(width: 4096 * 128, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            if realOcc {
                c.setComputePipelineState(liveFarMin!)
                c.dispatchThreads(MTLSize(width: Int(blocks), height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
                c.memoryBarrier(scope: .buffers)
            }
            c.setComputePipelineState(live)
            c.dispatchThreads(MTLSize(width: Int(blocks), height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(l.meshFinishList!)
            c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
            c.setComputePipelineState(l.hzPrefix!)
            c.dispatchThreads(MTLSize(width: 4096, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(l.meshEmit!)
            c.dispatchThreadgroups(indirectBuffer: B(14)!, indirectBufferOffset: 19 * 4,
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(l.meshFinish!)
            c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(l.meshQuads!)
            c.dispatchThreadgroups(indirectBuffer: B(14)!, indirectBufferOffset: 16 * 4,
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
        }
        if draw != 0 {
            // the lists (lod_pk_select starts the draws' arguments when the live cull didn't run)
            c.setBytes(comp!, length: Int(compLength), index: 22)
            c.setBuffer(B(0), offset: 0, index: 1)
            c.setBuffer(B(1), offset: 0, index: 2)
            c.setBuffer(B(14), offset: 0, index: 4)
            c.setBuffer(B(5), offset: 0, index: 6)
            c.setBuffer(B(6), offset: 0, index: 7)
            c.setBuffer(B(13), offset: 0, index: 10)
            c.setBuffer(B(15), offset: 0, index: 11)
            c.setBuffer(B(16), offset: 0, index: 12)
            c.setBuffer(B(11), offset: 0, index: 15)
            c.setBuffer(B(12), offset: 0, index: 16)
            c.setComputePipelineState(select)
            c.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(framePass)
            c.dispatchThreadgroups(indirectBuffer: B(14)!, indirectBufferOffset: 16 * 4,
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.setComputePipelineState(plants)
            c.dispatchThreadgroups(indirectBuffer: B(14)!, indirectBufferOffset: 19 * 4,
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(finish)
            c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        }
        c.endEncoding()
    }
    return 0
}

// ---- the lists' visible set (-Dmcopt.lod.pkVis; columns.metal lod_pk_facet_*) ----

// The facets' resources, grown on demand (one LodCols in practice).
private final class PkVis {
    var pso: MTLRenderPipelineState?
    var depth: MTLDepthStencilState?
    var dist: MTLTexture?
    var depthT: MTLTexture?
    var w: Int32 = 0
    var h: Int32 = 0
    var surv: MTLBuffer?
    var out: MTLBuffer?
    var args: MTLBuffer?
    var cnt: MTLBuffer?
    var near: MTLBuffer?
    var tiles: MTLBuffer?
    var stride: Int32 = 0
    var tilesLen: Int32 = 0
}

private let pkVis = PkVis()

private func pkVisTexture(_ ctx: Ctx, _ f: MTLPixelFormat, _ w: Int32, _ h: Int32,
    _ usage: MTLTextureUsage, _ mode: MTLStorageMode) -> MTLTexture? {
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: Int(w), height: Int(h),
        mipmapped: false)
    d.usage = usage
    d.storageMode = mode
    return ctx.device.makeTexture(descriptor: d)
}

// Prunes the records of azimuth az's sectors in bandMask (1 the hand-off band, 2 the far band) against a depth facet: the
// records of the azimuth and its two neighbors, both bands, of the sectors in use (use: 4 x 32-bit masks), drawn from facet
// (a CompFrame: the facet's camera-relative viewProj, screen.xy its size fw x fh, origin and camFrac the build camera's).
// eps0, eps1: the bands' margins (blocks). stride: max(recCap, recCap0). bufs: as mcl_pk_cull's. Encoded in the pre command
// buffer, before the frame's cull. Returns -1 when a pipeline or a resource is missing (nothing encoded).
@_cdecl("mcl_pk_vis")
public func mcl_pk_vis(_ lPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
    _ frame: UnsafeRawPointer?, _ frameLength: Int32, _ facet: UnsafeRawPointer?, _ facetLength: Int32,
    _ params: UnsafeRawPointer?, _ paramsLength: Int32, _ bufs: UnsafePointer<Int64>?,
    _ az: Int32, _ bandMask: Int32, _ eps0: Float, _ eps1: Float, _ use: UnsafeRawPointer?,
    _ fw: Int32, _ fh: Int32, _ stride: Int32) -> Int32 {
    let l: LodCols = mcObj(lPtr)!
    let enc: Enc = mcObj(encPtr)!
    let gather = pkPso(l, "lod_pk_facet_gather")
    let args = pkPso(l, "lod_pk_facet_args")
    let reduce = pkPso(l, "lod_pk_facet_reduce")
    let prune = pkPso(l, "lod_pk_facet_prune")
    let commit = pkPso(l, "lod_pk_facet_commit")
    guard let gather, let args, let reduce, let prune, let commit, fw > 0, fh > 0, stride > 0 else {
        return -1
    }
    let ctx = l.ctx!
    return autoreleasepool {
        if pkVis.pso == nil {
            let pd = MTLRenderPipelineDescriptor()
            pd.label = "lod pk facet"
            pd.vertexFunction = l.meshVs
            pd.fragmentFunction = l.library.makeFunction(name: "lod_pk_facet_fs")
            if pd.fragmentFunction == nil { return -1 }
            pd.colorAttachments[0].pixelFormat = .r32Float
            pd.depthAttachmentPixelFormat = .depth32Float
            do {
                pkVis.pso = try ctx.device.makeRenderPipelineState(descriptor: pd)
            } catch {
                fputs("mcopt-lod: lod pk facet pipeline: \((error as NSError).description)\n", stderr)
                return -1
            }
            let dd = MTLDepthStencilDescriptor()
            dd.depthCompareFunction = .greaterEqual
            dd.isDepthWriteEnabled = true
            pkVis.depth = ctx.device.makeDepthStencilState(descriptor: dd)
            pkVis.args = ctx.device.makeBuffer(length: 128, options: .storageModePrivate)
            pkVis.cnt = ctx.device.makeBuffer(length: 16, options: .storageModePrivate)
            pkVis.near = ctx.device.makeBuffer(length: 16, options: .storageModePrivate)
        }
        if fw > pkVis.w || fh > pkVis.h {
            pkVis.dist = nil  // [pkVis.dist release]
            pkVis.depthT = nil
            pkVis.w = fw > pkVis.w ? fw : pkVis.w
            pkVis.h = fh > pkVis.h ? fh : pkVis.h
            pkVis.dist = pkVisTexture(ctx, .r32Float, pkVis.w, pkVis.h,
                [.renderTarget, .shaderRead], .private)
            pkVis.depthT = pkVisTexture(ctx, .depth32Float, pkVis.w, pkVis.h,
                .renderTarget, .memoryless)
            let tl = ((Int(pkVis.w) + 7) / 8) * ((Int(pkVis.h) + 7) / 8) * 4
            if tl > Int(pkVis.tilesLen) {
                pkVis.tiles = ctx.device.makeBuffer(length: tl, options: .storageModePrivate)
                pkVis.tilesLen = Int32(tl)
            }
        }
        if stride > pkVis.stride {
            pkVis.surv = ctx.device.makeBuffer(length: Int(stride) * 6 * 16, options: .storageModePrivate)
            pkVis.out = ctx.device.makeBuffer(length: Int(stride) * 2 * 16, options: .storageModePrivate)
            pkVis.stride = stride
        }
        if pkVis.dist == nil || pkVis.depthT == nil || pkVis.tiles == nil || pkVis.surv == nil
            || pkVis.out == nil || pkVis.args == nil || pkVis.cnt == nil || pkVis.near == nil {
            return -1
        }
        // #define B(i) ((id<MTLBuffer>) (void *) bufs[i])
        func B(_ i: Int) -> MTLBuffer? {
            let addr = bufs![i]
            guard addr != 0, let ptr = UnsafeMutableRawPointer(bitPattern: Int(addr)) else { return nil }
            return Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? MTLBuffer
        }
        mc_pre_end_encoders(enc)
        let cb = mc_pre(enc)
        if let b = cb.makeBlitCommandEncoder() {
            b.label = "lod pk facet reset"
            b.fill(buffer: pkVis.args!, range: 0..<128, value: 0)
            b.fill(buffer: pkVis.cnt!, range: 0..<16, value: 0)
            // (0x7f7f7f7f: a float past any distance)
            b.fill(buffer: pkVis.near!, range: 0..<4, value: 0x7f)
            b.endEncoding()
        }
        var a = UInt32(bitPattern: az)
        var cap = UInt32(truncatingIfNeeded: stride) &* 6
        let sel: [UInt32] = [UInt32(bitPattern: az), UInt32(bitPattern: bandMask)]
        let size: [UInt32] = [UInt32(fw), UInt32(fh)]
        let eps: [Float] = [eps0, eps1]
        if let c = cb.makeComputeCommandEncoder() {
            c.label = "lod pk facet gather"
            c.setBytes(params!, length: Int(paramsLength), index: 14)
            c.setBuffer(B(11), offset: 0, index: 15)
            c.setBuffer(B(6), offset: 0, index: 7)
            c.setBuffer(pkVis.surv, offset: 0, index: 11)
            c.setBuffer(pkVis.args, offset: 0, index: 4)
            c.setBytes(&a, length: 4, index: 20)
            c.setBytes(&cap, length: 4, index: 21)
            c.setBytes(use!, length: 16, index: 9)
            c.setComputePipelineState(gather)
            c.dispatchThreads(MTLSize(width: Int(cap), height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(args)
            c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
            c.endEncoding()
        }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = pkVis.dist
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 1e30, green: 0, blue: 0, alpha: 0)
        rp.colorAttachments[0].storeAction = .store
        rp.depthAttachment.texture = pkVis.depthT
        rp.depthAttachment.loadAction = .clear
        rp.depthAttachment.clearDepth = 0.0
        rp.depthAttachment.storeAction = .dontCare
        if let r = cb.makeRenderCommandEncoder(descriptor: rp) {
            r.label = "lod pk facet"
            r.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(fw), height: Double(fh),
                znear: 0, zfar: 1))
            r.setScissorRect(MTLScissorRect(x: 0, y: 0, width: Int(fw), height: Int(fh)))
            r.setRenderPipelineState(pkVis.pso!)
            r.setDepthStencilState(pkVis.depth)
            r.setCullMode(.none)
            r.setVertexBytes(facet!, length: Int(facetLength), index: 22)
            r.setVertexBuffer(B(4), offset: 0, index: 23)
            r.setVertexBuffer(B(1), offset: 0, index: 24)
            r.setVertexBuffer(pkVis.args, offset: 0, index: 25)
            r.setVertexBuffer(pkVis.surv, offset: 0, index: 26)
            r.setVertexBuffer(B(0), offset: 0, index: 27)
            r.setVertexBuffer(B(9), offset: 0, index: 28)
            r.setVertexBuffer(B(10), offset: 0, index: 29)
            r.setVertexBytes(frame!, length: Int(frameLength), index: 30)
            r.drawIndexedPrimitives(type: .triangle, indexType: .uint16, indexBuffer: l.meshIdx!,
                indexBufferOffset: 0, indirectBuffer: pkVis.args!, indirectBufferOffset: 0)
            r.endEncoding()
        }
        if let c = cb.makeComputeCommandEncoder() {
            c.label = "lod pk facet prune"
            c.setTexture(pkVis.dist, index: 0)
            c.setBuffer(pkVis.tiles, offset: 0, index: 0)
            c.setBuffer(pkVis.near, offset: 0, index: 1)
            size.withUnsafeBytes { c.setBytes($0.baseAddress!, length: 8, index: 2) }
            c.setComputePipelineState(reduce)
            c.dispatchThreads(MTLSize(width: (Int(fw) + 7) / 8, height: (Int(fh) + 7) / 8, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setBytes(facet!, length: Int(facetLength), index: 22)
            c.setBytes(frame!, length: Int(frameLength), index: 0)
            c.setBytes(params!, length: Int(paramsLength), index: 14)
            c.setBuffer(B(11), offset: 0, index: 15)
            c.setBuffer(B(6), offset: 0, index: 7)
            c.setBuffer(B(12), offset: 0, index: 16)
            c.setBuffer(B(1), offset: 0, index: 2)
            c.setBuffer(B(0), offset: 0, index: 1)
            c.setBuffer(pkVis.tiles, offset: 0, index: 8)
            c.setBuffer(pkVis.out, offset: 0, index: 11)
            c.setBuffer(pkVis.cnt, offset: 0, index: 12)
            sel.withUnsafeBytes { c.setBytes($0.baseAddress!, length: 8, index: 20) }
            eps.withUnsafeBytes { c.setBytes($0.baseAddress!, length: 8, index: 21) }
            c.setBuffer(pkVis.near, offset: 0, index: 9)
            c.setComputePipelineState(prune)
            c.dispatchThreads(MTLSize(width: Int(stride) * 2, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(commit)
            c.dispatchThreads(MTLSize(width: Int(stride) * 2, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            c.endEncoding()
        }
        return 0
    }
}
