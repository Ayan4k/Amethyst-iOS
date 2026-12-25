// McOwn.swift
// Swift port of mcown.m (own terrain path), same module as
// McMetalTypes.swift / McMetal.swift. Every exported mco_* symbol keeps
// its C name and signature shape via @_cdecl; Own*/Ctx*/Enc*/id cross
// the boundary as opaque pointers (see McMetalTypes.swift for the
// ownership rules: returned objects passRetained, received objects
// unretained, mco_release balances one retain).
// Fields the C struct held as raw (non-retained) pointers to buffers
// owned elsewhere (OwnFrag/OwnTerrain/the caller) are weak here, so
// they neither extend nor shorten the owner's lifetime.
import Foundation
import Metal
import QuartzCore

private let OWN_MAX_LAYOUTS = 64

private struct OwnLayout {
    var colors: [MTLPixelFormat] = Array(repeating: .invalid, count: MAX_COLORS)
    var depth: MTLPixelFormat = .invalid
    var colorCount: Int32 = 0
    var cutout: Int32 = 0
    var pso: MTLRenderPipelineState?
}

// -Dmcopt.own.frag.vGroup per-args-buffer state (see Own.vg below)
private struct OwnVg {
    var args: MTLBuffer?
    var gArgs: MTLBuffer?
    var sh: Int32 = 0
    var copy: Int32 = 0
    var lists: Int32 = 0
    var classes: Int32 = 0
    var sizes: Int32 = 0
    var sizeQuads: Int32 = 0
    var run: Int32 = 0
    var flags: Int32 = 0
    var written: Int32 = 0
}

private final class Own {
    var ctx: Ctx!
    var library: MTLLibrary!
    var reset: MTLComputePipelineState!
    var cull: MTLComputePipelineState!
    var finish: MTLComputePipelineState!
    var clearVis: MTLComputePipelineState!
    var hiz0: MTLComputePipelineState!
    var hizn: MTLComputePipelineState!
    var occ: MTLComputePipelineState!
    var finishB: MTLComputePipelineState!
    var qReset: MTLComputePipelineState!
    var qSize: MTLComputePipelineState!
    var qA: MTLComputePipelineState!
    var qB: MTLComputePipelineState!
    var qFinish: MTLComputePipelineState!
    var clearWords: MTLComputePipelineState!  // the per-quad path
    var fragReset: MTLComputePipelineState!
    var fragCull: MTLComputePipelineState!
    var fragFinish: MTLComputePipelineState!
    var hizTile: MTLComputePipelineState!
    var hizPad: MTLComputePipelineState!  // the tiled pyramid (-Dmcopt.own.hizTile)
    // solid-section occlusion (-Dmcopt.own.solidOcc): the occluder depth (uint per texel), its pyramid, this frame's parameters
    var soClear: MTLComputePipelineState!
    var soRaster: MTLComputePipelineState!
    var soMip0: MTLComputePipelineState!
    var soFill: MTLComputePipelineState!
    var qStat: MTLComputePipelineState!  // the drawn-quad tally (-Dmcopt.own.qstats)
    var qPre: MTLComputePipelineState!  // the exact per-quad prefilter (-Dmcopt.own.prefilter)
    var cullR: MTLComputePipelineState!  // the cull a thread per record (-Dmcopt.own.cullR)
    var qBu: MTLComputePipelineState!
    var qSize2: MTLComputePipelineState!
    var qBq: MTLComputePipelineState!  // phase B in two passes (-Dmcopt.own.quads.units)
    var qBf: MTLComputePipelineState!  // phase B with its reads batched (-Dmcopt.own.quads.flat)
    var hizTop: MTLComputePipelineState!  // the pyramid's top levels in one dispatch (-Dmcopt.own.hizTop)
    var hizTileG: MTLComputePipelineState!  // own_hiz_tile with mip 0 gathered (-Dmcopt.own.hizGather)
    var qUnits: MTLBuffer?  // its unit list (QuadFrame.listCap entries)
    var soOcc: MTLBuffer?
    var soHead: MTLBuffer?
    var soFaces: MTLBuffer?
    var soTex: MTLTexture?
    var soViews: [MTLTexture?] = Array(repeating: nil, count: 16)
    var soNone: MTLTexture?
    var soW: Int32 = 0
    var soH: Int32 = 0
    var soMips: Int32 = 0
    var soParams: [UInt8] = Array(repeating: 0, count: 256)
    var soLength: Int32 = 0
    var soSpan: Int32 = 0
    weak var soCols: MTLBuffer?  // (not retained: OwnSolid keeps it)
    var hizTiled: Int32 = 0  // w.hiz was made padded (tiled layout)
    var vsQuads: MTLFunction?
    var hiz: MTLTexture?  // the depth pyramid (R32Float, mip 0 at half the pass size)
    var hizViews: [MTLTexture?] = Array(repeating: nil, count: 16)  // one view per mip, for writing
    var hizWidth: Int32 = 0
    var hizHeight: Int32 = 0
    var hizMips: Int32 = 0  // of the pass it was made for
    var vsModes: [MTLFunction?] = Array(repeating: nil, count: 3)  // the vertex stage per VS_MODE (probe variants 1, 2)
    var fsAlpha: MTLFunction?
    var vs: MTLFunction?
    var vsTranslucent: MTLFunction?
    var fsSolid: MTLFunction?
    var fsCutout: MTLFunction?
    var fsFlat: MTLFunction?
    var fsTranslucent: MTLFunction?
    var fsSolidLevel: MTLFunction?
    var fsCutoutLevel: MTLFunction?
    var depth: MTLDepthStencilState!
    var depthEqual: MTLDepthStencilState!
    var quadIdx: MTLBuffer!  // {0, 1, 2, 2, 3, 0} + 4q for 64 quads: vanilla's quad index order
    // -Dmcopt.own.frag.a1Exact: A1's lists drawn over a per-quad table the cull writes (no padding; two sets by frame parity)
    var a1Mode: Int32 = 0  // mode 0 off, 1 table draws, 2 count only (stats); A1's lists (layer 0, nearer bank)
    var a1Lists: Int32 = 0
    var a1ListCap: Int32 = 0
    var a1Set: Int32 = 0
    var a1MaskLo: UInt32 = 0  // the lists with a table (mco_frag_exact_mask; else the first a1Lists)
    var a1MaskHi: UInt32 = 0
    var a1MaskSet: Int32 = 0
    var a1Tab: [MTLBuffer?] = Array(repeating: nil, count: 2)  // table, per-list block counters, per-list table draws (+ telemetry, shared)
    var a1Cnt: [MTLBuffer?] = Array(repeating: nil, count: 2)
    var a1Draws: [MTLBuffer?] = Array(repeating: nil, count: 2)
    var a1ListsCap: Int32 = 0
    var exactPipeFallbacks: UInt32 = 0  // K_EXACT draws drawn as class draws: no specialized pipeline, or no table this frame
    var exactAllocFailed: UInt32 = 0  // the table's buffers couldn't be made (sticky: no further tries; the lists draw their class draws)
    var layouts: [OwnLayout] = []
    // frag variants (-Dmcopt.own.frag.*): functions specialized on first use (kind bits 10-12), the strict depth test, the classified cull
    var compact: Int32 = 0
    var fat: Int32 = 0
    var cpuClip: Int32 = 0
    var functions: [String: MTLFunction] = [:]
    var depthGreater: MTLDepthStencilState!
    var fragCullR: MTLComputePipelineState?
    var fragSig: MTLComputePipelineState?
    var animCopy: MTLComputePipelineState?  // -Dmcopt.own.int.animCopy + atlasWrite: the compute copy  // -Dmcopt.own.int.cullR: frag_cull_s, and =verify's list signatures
    var lastPso: MTLRenderPipelineState?  // the last draw's pipeline (follow-up draws, kind bit 24)
    // the frag path's two-phase occlusion in the mesh stage (kind bits 27 phase A, 28 phase B): per-record masks (not retained: OwnFrag
    // keeps them), the emitted-quad counters (in OwnFrag's args at fragStatsOffset), this frame's pyramid fields {screen, hiz0, mips}
    weak var fragMasks: MTLBuffer?
    weak var fragStats: MTLBuffer?
    var fragStatsOffset: UInt64 = 0
    var fragStatsOn: Int32 = 0
    var fragOcc: [UInt32] = Array(repeating: 0, count: 5)
    var uoccLastPyr: [UInt32] = Array(repeating: 0, count: 5)  // the last pyramid's {screen, hiz0, mips} (diagnostic nopyr reuses them)
    var uoccLastK: UInt32 = 0  // the last uocc pyramid's first built level (-Dmcopt.own.frag.pyrSkip / pyrAuto; testLate's test reads it)
    var hizTileGS: MTLComputePipelineState?  // own_hiz_tile_gs (the pyramid from level k up; made on first use)
    // -Dmcopt.own.frag.rpyr: uocc's own pyramid (render-target usage, the tiled pyramid's padded layout), its mip 0 drawn by own_pyr_*
    var rpHiz: MTLTexture?
    var rpViews: [MTLTexture?] = Array(repeating: nil, count: 16)
    var rpW: Int32 = 0
    var rpH: Int32 = 0
    var rpMips: Int32 = 0
    var rpPso: MTLRenderPipelineState?
    // the frag path's unit occlusion (-Dmcopt.own.frag.uocc; made on first use): per-record frame numbers, the tested units, phase B's
    // draws and lists (not retained: OwnFrag keeps them)
    var uoccTest: MTLComputePipelineState?
    var uoccFinish: MTLComputePipelineState?
    var uoccTestF: MTLComputePipelineState?
    var uoccTestFB: MTLComputePipelineState?
    var uoccTestFG: MTLComputePipelineState?
    weak var uoccVis: MTLBuffer?
    weak var uoccT: MTLBuffer?
    weak var uoccBArgs: MTLBuffer?
    weak var uoccListsB: MTLBuffer?
    // -Dmcopt.own.frag.tieClose: the tie components' record rings (terrain.metal fragTiePromote; not retained: OwnTerrain keeps it)
    weak var tieRing: MTLBuffer?
    // -Dmcopt.own.frag.tieCloseVerify: this frame's phase A lists (not retained) and the two check kernels (made on first use)
    weak var tieLists: MTLBuffer?
    var tieVerifyA: MTLComputePipelineState?
    var tieVerifyB: MTLComputePipelineState?
    var tieVerify: Int32 = 0
    // buffers to zero before the next frag cull's work (mco_frag_clear: a new occVis, so TIE_PROMO / TIE_SEEN read 0 until written)
    var fragClear: [MTLBuffer?] = Array(repeating: nil, count: 8)
    var fragClearN: Int32 = 0
    // the facing tally (-Dmcopt.own.frag.facestats; made on first use): the arena to read quads from (not retained), on or off
    var fragFace: MTLComputePipelineState?
    weak var faceArena: MTLBuffer?
    var faceOn: Int32 = 0
    // the visibility oracle (-Dmcopt.own.oracle, kind bit 30; not retained: OwnFrag keeps the buffers): the units drawn and the units
    // with a visible pixel, as the sample frame's number per record
    weak var oracleKept: MTLBuffer?
    weak var oracleVis: MTLBuffer?
    var vcount: MTLBuffer?  // -Dmcopt.own.vcount (measurement): own_vs' invocation counters, bound at vertex buffer 28
    var oracleFrame: UInt32 = 0
    // uocc in motion: on a sample frame, the unit test's verdicts copied here right after the test (one use, then nil)
    weak var oracleTest: MTLBuffer?
    var oracleCopy: MTLComputePipelineState?
    // -Dmcopt.own.tl.a1Split (mco_tl_a1split_req): the cull's encoder also writes one list's draw as two (own_tl_a1split), this frame's
    var a1sKernel: MTLComputePipelineState?
    weak var a1sOut: MTLBuffer?  // (requested for the next cull; nil = off)
    var a1sParams: [UInt32] = Array(repeating: 0, count: 4)
    var a1sWritten: Int32 = 0  // (the last cull wrote the two draws' arguments: Java draws the split halves only then, mco_tl_a1split_written)
    // -Dmcopt.own.frag.vGroup (FragFrame flags bits 24-25 = log2 units per instance): phase A's class draws as instances of 2^sh units
    // (own_vs F_GROUP, kind bit 11). Per args buffer (the frag cull's sets): its grouped draw arguments (frag_finish) and the frame
    // fields the class size of a list follows from (frag_reset's rule), as the last cull into it left them.
    // written: this frame's grouped writer (frag_finish_g / frag_uocc_finish_g) was made AND encoded for this args buffer; mco_draw and
    // the grouped a1Split use gArgs only then (fails closed: otherwise the ordinary finish's args, ungrouped).
    var vg: [OwnVg] = Array(repeating: OwnVg(), count: 4)
    var vgReqFrame: Int32 = 0  // (the last cull requested vGroup: its class draws are counted, grouped or not)
    var vgFrameA: Int32 = 0  // (the last cull encoded phase A's grouped writer: phase B may group only then, so a frame is grouped whole or not at all)
    // vGroup telemetry (mco_vgroup_stats): culls that requested it and grouped / didn't; class draws drawn grouped from phase A's args, from
    // phase B's, as tl.a1Split halves; class draws eligible but drawn ungrouped (no written grouped arguments for them this frame)
    var vgStat: [UInt64] = Array(repeating: 0, count: 6)
    var quadIdxG: MTLBuffer!  // {0, 1, 2, 2, 3, 0} + 4q for 256 quads (grouped instances)
    var fragFinishG: MTLComputePipelineState?  // frag_finish_g / frag_uocc_finish_g (the grouped arguments), made on first use
    var uoccFinishG: MTLComputePipelineState?
    // vGroup with tl.a1Split: this frame's split buffer when the split kernel split the GROUPED draw (frag_finish_g's arguments: instance
    // ranges in groups), its list's class quads and the group's log2; mco_draw then draws both halves grouped (NULL: none this frame)
    var a1sGOut: UnsafeMutableRawPointer?
    var a1sGBuf: MTLBuffer?  // (this frame's grouped halves, one of a1sGBufs: tl.a1Split's own out buffer keeps the plain halves, the fallback)
    var a1sGClass: UInt32 = 0
    var a1sGSh: UInt32 = 0
    var a1sGKey: [UnsafeMutableRawPointer?] = Array(repeating: nil, count: 4)  // (a grouped-halves buffer per tl.a1Split out buffer, so frames in flight never share one)
    var a1sGBufs: [MTLBuffer?] = Array(repeating: nil, count: 4)
    var qrecVerify: MTLComputePipelineState!  // records vs their 64-byte copies (-Dmcopt.own.mesh.qrecVerify)
}

// MARK: - byte helpers (the C memcpy/memset frame patching)

private func ownRead32(_ p: UnsafeRawPointer, _ off: Int) -> UInt32 {
    var v: UInt32 = 0
    memcpy(&v, p.advanced(by: off), 4)
    return v
}

private func ownReadI32(_ p: UnsafeRawPointer, _ off: Int) -> Int32 {
    var v: Int32 = 0
    memcpy(&v, p.advanced(by: off), 4)
    return v
}

private func ownRead32(_ a: [UInt8], _ off: Int) -> UInt32 {
    var v: UInt32 = 0
    a.withUnsafeBytes { memcpy(&v, $0.baseAddress!.advanced(by: off), 4) }
    return v
}

private func ownWrite32(_ a: inout [UInt8], _ off: Int, _ v: UInt32) {
    var x = v
    a.withUnsafeMutableBytes { memcpy($0.baseAddress!.advanced(by: off), &x, 4) }
}

private func ownCopyIn(_ a: inout [UInt8], _ src: UnsafeRawPointer?, _ n: Int) {
    a.withUnsafeMutableBytes { memcpy($0.baseAddress!, src, n) }
}

// identity of two Metal objects (the C pointer comparisons)
private func ownSame(_ a: AnyObject?, _ b: AnyObject?) -> Bool { a === b }

// an id<MTLBuffer> the caller packed into an int64 (mco_draw's uniforms)
private func ownBufFromAddr(_ v: Int64) -> MTLBuffer? {
    mcIdObj(UnsafeMutableRawPointer(bitPattern: Int(v)))
}

private func ownErr(_ e: Error?, _ what: String, _ err: UnsafeMutablePointer<CChar>?, _ cap: Int32) {
    if let err, cap > 0 {
        let msg = "\(what): \(e.map { "\($0)" } ?? "unknown error")"
        _ = msg.withCString { strlcpy(err, $0, Int(cap)) }
    }
}

@_cdecl("mco_new")
func mco_new(_ ctxPtr: UnsafeMutableRawPointer?, _ source: UnsafePointer<CChar>?, _ compact: Int32, _ fat: Int32, _ cpuClip: Int32,
             _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> UnsafeMutableRawPointer? {
    let ctx: Ctx = mcObj(ctxPtr)!
    return autoreleasepool {
        let o = MTLCompileOptions()
        o.languageVersion = .version3_0
        o.mathMode = .fast  // as the backend compiles the game's own shaders
        var e: Error? = nil
        let lib: MTLLibrary?
        do {
            lib = try ctx.device.makeLibrary(source: String(cString: source!), options: o)
        } catch {
            e = error
            lib = nil
        }
        guard let lib else {
            ownErr(e, "own terrain.metal", err, errCap)
            return nil
        }
        let w = Own()
        w.ctx = ctx
        w.library = lib
        w.compact = compact
        w.fat = fat
        w.cpuClip = cpuClip
        let kernels = ["own_reset", "own_cull", "own_finish", "own_clear_vis", "own_hiz0", "own_hizn", "own_occ", "own_finish_b", "own_q_reset",
            "own_q_size", "own_q_a", "own_q_b", "own_q_finish", "own_clear_words", "frag_reset", "frag_cull", "frag_finish", "own_hiz_tile", "own_hiz_pad",
            "own_so_clear", "own_so_raster", "own_so_mip0", "own_so_fill", "own_qstat", "own_q_pre", "own_cull_r", "own_q_bu", "own_q_size2", "own_q_bq", "own_q_bf", "own_hiz_top", "own_hiz_tile_g", "own_qrec_verify"]
        var slots: [MTLComputePipelineState] = []
        for name in kernels {
            let fn = lib.makeFunction(name: name)
            var pso: MTLComputePipelineState? = nil
            if let fn {
                do {
                    pso = try ctx.device.makeComputePipelineState(function: fn)
                } catch {
                    e = error
                }
            }
            guard let pso else {
                ownErr(e, name, err, errCap)
                return nil
            }
            slots.append(pso)
        }
        w.reset = slots[0]; w.cull = slots[1]; w.finish = slots[2]; w.clearVis = slots[3]; w.hiz0 = slots[4]; w.hizn = slots[5]
        w.occ = slots[6]; w.finishB = slots[7]; w.qReset = slots[8]; w.qSize = slots[9]; w.qA = slots[10]; w.qB = slots[11]
        w.qFinish = slots[12]; w.clearWords = slots[13]; w.fragReset = slots[14]; w.fragCull = slots[15]; w.fragFinish = slots[16]
        w.hizTile = slots[17]; w.hizPad = slots[18]; w.soClear = slots[19]; w.soRaster = slots[20]; w.soMip0 = slots[21]
        w.soFill = slots[22]; w.qStat = slots[23]; w.qPre = slots[24]; w.cullR = slots[25]; w.qBu = slots[26]
        w.qSize2 = slots[27]; w.qBq = slots[28]; w.qBf = slots[29]; w.hizTop = slots[30]; w.hizTileG = slots[31]
        w.qrecVerify = slots[32]
        let vcv = MTLFunctionConstantValues()
        var cmp = compact != 0
        vcv.setConstantValue(&cmp, type: .bool, index: 1)
        var fatv = fat != 0
        vcv.setConstantValue(&fatv, type: .bool, index: 2)
        var clipv = cpuClip != 0
        vcv.setConstantValue(&clipv, type: .bool, index: 3)
        var no = false, yes = true
        var vsMode: Int32 = 0
        vcv.setConstantValue(&vsMode, type: .int, index: 7)
        vcv.setConstantValue(&no, type: .bool, index: 8)
        vcv.setConstantValue(&yes, type: .bool, index: 4)
        w.vsTranslucent = try? lib.makeFunction(name: "own_vs", constantValues: vcv)
        vcv.setConstantValue(&yes, type: .bool, index: 8)
        vcv.setConstantValue(&no, type: .bool, index: 4)
        w.vsQuads = try? lib.makeFunction(name: "own_vs", constantValues: vcv)
        vcv.setConstantValue(&no, type: .bool, index: 8)
        for mode in 0..<3 {
            vsMode = Int32(mode)
            vcv.setConstantValue(&vsMode, type: .int, index: 7)
            w.vsModes[mode] = try? lib.makeFunction(name: "own_vs", constantValues: vcv)
        }
        w.vs = w.vsModes[0]
        for c in 0..<5 {
            let cv = MTLFunctionConstantValues()
            var cut = c == 1 || c == 2 || c == 4
            var limit: Float = c == 2 ? 0.1 : 0.5  // vanilla's ALPHA_CUTOUT of translucent and cutout terrain
            var lvl = c >= 3
            cv.setConstantValue(&cut, type: .bool, index: 0)
            cv.setConstantValue(&limit, type: .float, index: 5)
            cv.setConstantValue(&lvl, type: .bool, index: 6)
            let fs: MTLFunction?
            do {
                fs = try lib.makeFunction(name: "own_fs", constantValues: cv)
            } catch {
                e = error
                fs = nil
            }
            guard let fs else {
                ownErr(e, "own_fs", err, errCap)
                return nil
            }
            if c == 4 { w.fsCutoutLevel = fs }
            else if c == 3 { w.fsSolidLevel = fs }
            else if c == 2 { w.fsTranslucent = fs }
            else if cut { w.fsCutout = fs }
            else { w.fsSolid = fs }
        }
        // (own_fs_flat reads the frag variants' optional constants, so it is made as a specialized function, with none set)
        w.fsFlat = try? lib.makeFunction(name: "own_fs_flat", constantValues: MTLFunctionConstantValues())
        if w.vs == nil || w.vsTranslucent == nil || w.vsQuads == nil {
            if let err, errCap > 0 { _ = "own terrain.metal: no own_vs".withCString { strlcpy(err, $0, Int(errCap)) } }
            return nil
        }
        let dd = MTLDepthStencilDescriptor()
        dd.depthCompareFunction = .greaterEqual  // the game's reversed Z (DepthStencilState.DEFAULT)
        dd.isDepthWriteEnabled = true
        w.depth = ctx.device.makeDepthStencilState(descriptor: dd)
        dd.depthCompareFunction = .greater  // solid after cutout (cutout keeps winning depth ties)
        w.depthGreater = ctx.device.makeDepthStencilState(descriptor: dd)
        dd.depthCompareFunction = .equal  // cutout colour after its depth pre-pass
        dd.isDepthWriteEnabled = false
        w.depthEqual = ctx.device.makeDepthStencilState(descriptor: dd)
        do {
            let acv = MTLFunctionConstantValues()
            var half: Float = 0.5
            var f = false
            acv.setConstantValue(&half, type: .float, index: 5)
            acv.setConstantValue(&f, type: .bool, index: 6)
            do {
                w.fsAlpha = try lib.makeFunction(name: "own_fs_alpha", constantValues: acv)
            } catch {
                e = error
                w.fsAlpha = nil
            }
            if w.fsAlpha == nil {
                ownErr(e, "own_fs_alpha", err, errCap)
                return nil
            }
        }
        var idx = [UInt16](repeating: 0, count: 64 * 6)
        for q in 0..<64 {
            let b = UInt16(q * 4)
            let k: [UInt16] = [b, b + 1, b + 2, b + 2, b + 3, b]
            for i in 0..<6 { idx[q * 6 + i] = k[i] }
        }
        w.quadIdx = idx.withUnsafeBytes {
            ctx.device.makeBuffer(bytes: $0.baseAddress!, length: 64 * 6 * 2, options: .storageModeShared)
        }
        var idxG = [UInt16](repeating: 0, count: 256 * 6)
        for q in 0..<256 {
            let b = UInt16(q * 4)
            let k: [UInt16] = [b, b + 1, b + 2, b + 2, b + 3, b]
            for i in 0..<6 { idxG[q * 6 + i] = k[i] }
        }
        w.quadIdxG = idxG.withUnsafeBytes {
            ctx.device.makeBuffer(bytes: $0.baseAddress!, length: 256 * 6 * 2, options: .storageModeShared)
        }
        return mcPtr(w)
    }
}

// shared: CPU-written, GPU-read (Apple silicon: the same memory), untracked (the CPU never rewrites what a frame in flight reads);
// else private and hazard-tracked (the cull's outputs: this frame's draws wait for this frame's cull)
@_cdecl("mco_buffer")
func mco_buffer(_ ctxPtr: UnsafeMutableRawPointer?, _ size: UInt64, _ shared: Int32) -> UnsafeMutableRawPointer? {
    let ctx: Ctx = mcObj(ctxPtr)!
    // 2: shared and hazard-tracked (the draws' arguments: GPU-written, read back by the CPU for stats only)
    return mcIdPtr(ctx.device.makeBuffer(length: Int(size),
        options: shared == 2 ? .storageModeShared : shared != 0 ? [.storageModeShared, .hazardTrackingModeUntracked]
        : .storageModePrivate))
}

@_cdecl("mco_contents")
func mco_contents(_ bPtr: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
    let b: MTLBuffer? = mcIdObj(bPtr)
    return b?.contents()
}

@_cdecl("mco_release")
func mco_release(_ obj: UnsafeMutableRawPointer?) {
    if let obj {
        _ = Unmanaged<AnyObject>.fromOpaque(obj).takeRetainedValue()
    }
}

// The cull, in an encoder of its own in the pre command buffer: reset the two draws' arguments, then a thread per section slot
// appends its visible records to its layer's list.
// ---- GPU timestamps of our compute encoders (-Dmcopt.own.gputime): start/end per slot, a ring of 4 frames ----
private let OP_SLOTS = 10
private let OP_RING = 4
private var opOn: Int32 = -1
private var opBuf: [MTLCounterSampleBuffer?] = Array(repeating: nil, count: OP_RING)
private var opFrame: Int32 = 0
private var opUsed: [Int32] = Array(repeating: 0, count: OP_RING)
private var opSum: [Double] = Array(repeating: 0, count: OP_SLOTS)
private var opCount: [Int32] = Array(repeating: 0, count: OP_SLOTS)
private var opFrames: Int32 = 0
private var opCpu0: MTLTimestamp = 0
private var opGpu0: MTLTimestamp = 0
private let opNames = ["cull", "quads A (list build)", "quads B pyramid", "prefilter", "solid occ", "quads B test",
    "uocc pyramid", "uocc test", "uocc finish", "uocc split"]  // (6-8: -Dmcopt.own.frag.uoccEnc's encoders; 9: the split's one encoder)

@_cdecl("mco_set_gputime")
func mco_set_gputime(_ on: Int32) {
    opOn = on
}

private func opInit(_ w: Own) {
    if opOn != 1 || opBuf[0] != nil { return }
    let device = w.ctx.device!
    if !device.supportsCounterSampling(.atStageBoundary) {
        fputs("mcopt-own gputime: no stage-boundary sampling on this device\n", stdout)
        opOn = 0
        return
    }
    for set in device.counterSets ?? [] {
        if set.name != MTLCommonCounterSet.timestamp.rawValue { continue }
        for i in 0..<OP_RING {
            let d = MTLCounterSampleBufferDescriptor()
            d.counterSet = set
            d.storageMode = .shared
            d.sampleCount = OP_SLOTS * 2
            opBuf[i] = try? device.makeCounterSampleBuffer(descriptor: d)
        }
        device.sampleTimestamps(&opCpu0, gpuTimestamp: &opGpu0)
    }
    if opBuf[0] == nil { opOn = 0 }
}

// A new frame (the cull's call): read the frame from OP_RING - 1 frames ago (done by now), add its durations.
private func opNewFrame(_ w: Own) {
    if opOn != 1 { return }
    opInit(w)
    if opBuf[0] == nil { return }
    opFrame += 1
    let r = Int(opFrame % Int32(OP_RING))
    if opUsed[r] != 0 {
        var cpu1: MTLTimestamp = 0
        var gpu1: MTLTimestamp = 0
        w.ctx.device.sampleTimestamps(&cpu1, gpuTimestamp: &gpu1)
        let usPerTick = Double(cpu1 - opCpu0) / Double(gpu1 - opGpu0) / 1000.0
        autoreleasepool {
            if let data = try? opBuf[r]!.resolveCounterRange(0..<(OP_SLOTS * 2)) {
                data.withUnsafeBytes { raw in
                    let ts = raw.bindMemory(to: MTLCounterResultTimestamp.self)
                    for k in 0..<OP_SLOTS {
                        if (opUsed[r] & (1 << Int32(k))) == 0 { continue }
                        let a = ts[2 * k].timestamp
                        let b = ts[2 * k + 1].timestamp
                        // MTLCounterErrorValue is UINT64_MAX (the C macro isn't imported into Swift).
                        if a == UInt64.max || b == UInt64.max || a == 0 || b < a { continue }
                        opSum[k] += Double(b - a) * usPerTick
                        opCount[k] += 1
                    }
                }
            }
        }
        opFrames += 1
        if opFrames >= 500 {
            var now = timespec()
            clock_gettime(CLOCK_REALTIME, &now)
            fputs("mcopt-own gputime at \(Int64(now.tv_sec) * 1000 + Int64(now.tv_nsec) / 1000000) (us per frame, mean of the frames it ran):", stdout)
            for k in 0..<OP_SLOTS {
                if opCount[k] != 0 {
                    fputs(" \(opNames[k]) \(String(format: "%.1f", opSum[k] / Double(opCount[k]))) (\(opCount[k]))", stdout)
                }
            }
            fputs("\n", stdout)
            fflush(stdout)
            for k in 0..<OP_SLOTS {
                opSum[k] = 0
                opCount[k] = 0
            }
            opFrames = 0
        }
    }
    opUsed[r] = 0
}

// A compute encoder on cmd timed into slot (or untimed when off).
private func opCompute(_ cmd: MTLCommandBuffer, _ slot: Int32, _ type: MTLDispatchType) -> MTLComputeCommandEncoder {
    if opOn == 1 && opBuf[0] != nil {
        let r = Int(opFrame % Int32(OP_RING))
        let d = MTLComputePassDescriptor()
        d.dispatchType = type
        d.sampleBufferAttachments[0].sampleBuffer = opBuf[r]
        d.sampleBufferAttachments[0].startOfEncoderSampleIndex = Int(2 * slot)
        d.sampleBufferAttachments[0].endOfEncoderSampleIndex = Int(2 * slot + 1)
        opUsed[r] |= 1 << slot
        return cmd.makeComputeCommandEncoder(descriptor: d)!
    }
    return type == .concurrent ? cmd.makeComputeCommandEncoder(dispatchType: type)! : cmd.makeComputeCommandEncoder()!
}

// The solid-section occlusion's parameters and pyramid for the culls (a zero 'on' and a 1 x 1 texture when it is off this frame).
private func ownBindSolid(_ w: Own, _ c: MTLComputeCommandEncoder) {
    if w.soNone == nil {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: 1, height: 1, mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .private
        w.soNone = w.ctx.device.makeTexture(descriptor: d)
    }
    if w.soLength > 0 {
        // built here, in the cull's own encoder, so the cull reads the finished pyramid (barriers, no cross-encoder view hazard)
        let width = w.soW
        let height = w.soH
        c.setBuffer(w.soOcc, offset: 0, index: 13)
        w.soParams.withUnsafeBytes { c.setBytes($0.baseAddress!, length: Int(w.soLength), index: 14) }
        c.setBuffer(w.soCols, offset: 0, index: 15)
        if w.soHead == nil {
            w.soHead = w.ctx.device.makeBuffer(length: 16, options: .storageModePrivate)
            w.soFaces = w.ctx.device.makeBuffer(length: 16384 * 48, options: .storageModePrivate)
        }
        c.setBuffer(w.soHead, offset: 0, index: 16)
        c.setBuffer(w.soFaces, offset: 0, index: 17)
        c.setComputePipelineState(w.soClear)
        c.dispatchThreads(MTLSize(width: Int(width) * Int(height), height: 1, depth: 1),
                          threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(w.soRaster)
        c.dispatchThreads(MTLSize(width: Int(w.soSpan), height: Int(w.soSpan), depth: 1),
                          threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(w.soFill)
        c.dispatchThreadgroups(indirectBuffer: w.soHead!, indirectBufferOffset: 0,
                               threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(w.soMip0)
        c.setTexture(w.soViews[0], index: 1)
        c.dispatchThreads(MTLSize(width: Int(width), height: Int(height), depth: 1),
                          threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        c.setComputePipelineState(w.hizn)
        for i in stride(from: 1, to: Int(w.soMips), by: 1) {
            c.memoryBarrier(scope: .textures)
            c.setTexture(w.soViews[i - 1], index: 0)
            c.setTexture(w.soViews[i], index: 1)
            c.dispatchThreads(MTLSize(width: max(1, Int(width) >> i), height: max(1, Int(height) >> i), depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        }
        c.memoryBarrier(scope: [.textures, .buffers])
        w.soParams.withUnsafeBytes { c.setBytes($0.baseAddress!, length: Int(w.soLength), index: 12) }
        c.setTexture(w.soTex, index: 1)
        c.setTexture(nil, index: 0)
    } else {
        let zero = [UInt8](repeating: 0, count: 256)
        zero.withUnsafeBytes { c.setBytes($0.baseAddress!, length: 256, index: 12) }
        c.setTexture(w.soNone, index: 1)
    }
}

// Solid-section occlusion for this frame, in the pre command buffer before the cull: clear the occluder depth, rasterize every
// column's opaque runs (span x span threads), build its pyramid; the culls then test units against it (ownBindSolid).
// params: SolidOcc with size/mips left for this to fill (bytes 112-123); length 0 turns it off for this frame.
@_cdecl("mco_solid_occ")
func mco_solid_occ(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?, _ params: UnsafeRawPointer?,
                   _ length: Int32, _ colsPtr: UnsafeMutableRawPointer?, _ width: Int32, _ height: Int32, _ span: Int32) {
    let w: Own = mcObj(wPtr)!
    _ = encPtr  // (unused, as in the original)
    let cols: MTLBuffer? = mcIdObj(colsPtr)
    if length <= 0 || length > 256 {
        w.soLength = 0
        return
    }
    if w.soTex == nil || w.soW != width || w.soH != height {
        var mips: Int32 = 1
        while (width >> mips) > 0 || (height >> mips) > 0 { mips += 1 }
        if mips > 16 { mips = 16 }
        autoreleasepool {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: Int(width), height: Int(height), mipmapped: true)
            d.mipmapLevelCount = Int(mips)
            d.usage = [.shaderRead, .shaderWrite, .pixelFormatView]
            d.storageMode = .private
            w.soTex = w.ctx.device.makeTexture(descriptor: d)
            for i in 0..<16 { w.soViews[i] = nil }
            for i in 0..<Int(mips) {
                w.soViews[i] = w.soTex?.makeTextureView(pixelFormat: .r32Float, textureType: .type2D, levels: i..<(i + 1), slices: 0..<1)
            }
        }
        w.soOcc = w.ctx.device.makeBuffer(length: Int(width) * Int(height) * 4, options: .storageModePrivate)
        w.soW = width
        w.soH = height
        w.soMips = mips
    }
    ownCopyIn(&w.soParams, params, Int(length))
    let sizes: [UInt32] = [UInt32(bitPattern: width), UInt32(bitPattern: height), UInt32(bitPattern: w.soMips), 1]
    for i in 0..<4 { ownWrite32(&w.soParams, 112 + i * 4, sizes[i]) }
    w.soLength = length
    w.soCols = cols
    w.soSpan = span
}

@_cdecl("mco_cull")
func mco_cull(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?, _ frame: UnsafeRawPointer?, _ frameLength: Int32,
              _ sectionsPtr: UnsafeMutableRawPointer?, _ recsPtr: UnsafeMutableRawPointer?, _ argsPtr: UnsafeMutableRawPointer?,
              _ listsPtr: UnsafeMutableRawPointer?, _ maskPtr: UnsafeMutableRawPointer?, _ sectionCount: Int32,
              _ prevVisPtr: UnsafeMutableRawPointer?, _ curVisPtr: UnsafeMutableRawPointer?, _ testedPtr: UnsafeMutableRawPointer?,
              _ visWordsIn: Int32, _ fatPtr: UnsafeMutableRawPointer?, _ recThreads: Int32) {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    let sections: MTLBuffer? = mcIdObj(sectionsPtr)
    let recs: MTLBuffer? = mcIdObj(recsPtr)
    let args: MTLBuffer? = mcIdObj(argsPtr)
    let lists: MTLBuffer? = mcIdObj(listsPtr)
    let mask: MTLBuffer? = mcIdObj(maskPtr)
    let prevVis: MTLBuffer? = mcIdObj(prevVisPtr)
    let curVis: MTLBuffer? = mcIdObj(curVisPtr)
    let tested: MTLBuffer? = mcIdObj(testedPtr)
    let fat: MTLBuffer? = mcIdObj(fatPtr)
    var visWords = visWordsIn
    opNewFrame(w)
    mc_pre_end_encoders(enc)
    autoreleasepool {
        let c = opOn == 1 ? opCompute(mc_pre(enc), 0, .serial)
            : mc_profiled_compute(enc, mc_pre(enc), .serial)  // (timed with gputime, else profiled while tracing)
        c.label = "own cull"
        c.setBytes(frame!, length: Int(frameLength), index: 0)
        c.setBuffer(sections, offset: 0, index: 1)
        c.setBuffer(recs, offset: 0, index: 2)
        c.setBuffer(args, offset: 0, index: 3)
        c.setBuffer(lists, offset: 0, index: 4)
        c.setBuffer(mask, offset: 0, index: 5)
        c.setBuffer(curVis, offset: 0, index: 6)
        c.setBytes(&visWords, length: 4, index: 7)
        c.setBuffer(prevVis, offset: 0, index: 8)
        c.setBuffer(tested, offset: 0, index: 9)
        c.setBuffer(fat, offset: 0, index: 10)
        ownBindSolid(w, c)
        c.setComputePipelineState(w.reset)
        c.dispatchThreads(MTLSize(width: 4, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 4, height: 1, depth: 1))
        if visWords > 0 {
            c.setComputePipelineState(w.clearVis)
            c.dispatchThreads(MTLSize(width: Int(visWords), height: 1, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        }
        c.memoryBarrier(scope: .buffers)
        if recThreads > 0 && visWords == 0 {
            // a thread per record, appends aggregated per SIMD group (two-phase unit occlusion keeps the per-section kernel)
            var cap = UInt32(bitPattern: recThreads)
            c.setBytes(&cap, length: 4, index: 13)
            c.setComputePipelineState(w.cullR)
            c.dispatchThreads(MTLSize(width: Int(recThreads), height: 1, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
        } else if sectionCount > 0 {
            c.setComputePipelineState(w.cull)
            c.dispatchThreads(MTLSize(width: Int(sectionCount), height: 1, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
        }
        c.setComputePipelineState(w.finish)
        c.dispatchThreads(MTLSize(width: 2, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 2, height: 1, depth: 1))
        c.endEncoding()
    }
}

// frag variants: a stage specialized for kind (bits 0-3 fragment kind, 4-5 vertex probe mode, 18 F_HALF, 19 F_LEAN, 20 F_NONIDX, 21 mesh,
// 22 F_REVERSE, 23 mesh with a thread per vertex, 25 F_TIGHT, 26 F_POSONLY (fragment kind 7 = own_fs_pos), 27 F_OCCA, 28 F_OCCB),
// made on first use and kept. vertex: 0 the fragment stage, 1 the vertex stage, 2 the mesh stage. nil (err set) if it can't be made.
private func ownStage(_ w: Own, _ kind: Int32, _ vertex: Int32, _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> MTLFunction? {
    let frag = kind & 15
    let vsMode0 = (kind >> 4) & 3
    let translucent = frag == 3
    var half = ((kind >> 18) & 1) != 0
    var lean = ((kind >> 19) & 1) != 0
    var nonidx = ((kind >> 20) & 1) != 0
    var rev = ((kind >> 22) & 1) != 0
    var quads = ((kind >> 7) & 1) != 0
    var tight = ((kind >> 25) & 1) != 0
    var posonly = ((kind >> 26) & 1) != 0
    var occA = ((kind >> 27) & 1) != 0
    var occB = ((kind >> 28) & 1) != 0
    var oracle = ((kind >> 30) & 1) != 0
    var fogvert = ((kind >> 14) & 1) != 0  // (bits 14, 15, 13: F_FOGVERT, F_FOGVERT_ALL, F_FOGVERT_T)
    var fogvertAll = ((kind >> 15) & 1) != 0
    var fogvertT = ((kind >> 13) & 1) != 0
    var qflat = ((kind >> 12) & 1) != 0  // (bit 12, a1Exact: F_QFLAT, the vertex stage reads its unit and quad from the per-quad table)
    var group = vertex == 1 && ((kind >> 11) & 1) != 0  // (bit 11, -Dmcopt.own.frag.vGroup: F_GROUP, instances of several units)
    let name = vertex == 2 ? (((kind >> 29) & 1) != 0 ? "own_mesh_q" : ((kind >> 23) & 1) != 0 ? "own_mesh4" : "own_mesh") : vertex != 0 ? "own_vs" : oracle ? "own_fs_oracle"
        : frag == 10 ? "own_fs_nofog"
        : frag == 9 ? "own_fs_nofade"
        : frag == 8 ? "own_fs_tex"
        : frag == 7 ? "own_fs_pos"
        : frag == 6 ? "own_fs_alpha"
        : frag == 2 ? "own_fs_flat" : "own_fs"
    let key = "\(name) \(vertex != 0 ? vsMode0 | (translucent ? 1 : 0) << 2 | (quads ? 1 : 0) << 3 : frag) \(half ? 1 : 0) \(lean ? 1 : 0) \(nonidx ? 1 : 0) \(rev ? 1 : 0) \(tight ? 1 : 0) \(posonly ? 1 : 0) \(occA ? 1 : 0) \(occB ? 1 : 0) \((kind >> 29) & 1) \(oracle ? 1 : 0) \(fogvert ? 1 : 0) \(fogvertAll ? 1 : 0) \(fogvertT ? 1 : 0) \(qflat ? 1 : 0)\(group ? " g" : "")"
    if let fn = w.functions[key] { return fn }
    let cv = MTLFunctionConstantValues()
    // the frag variants' constants 9-13 (8 is QUADS)
    cv.setConstantValue(&half, type: .bool, index: 9)
    cv.setConstantValue(&lean, type: .bool, index: 10)
    cv.setConstantValue(&nonidx, type: .bool, index: 11)
    cv.setConstantValue(&rev, type: .bool, index: 12)
    cv.setConstantValue(&tight, type: .bool, index: 13)
    cv.setConstantValue(&posonly, type: .bool, index: 14)
    cv.setConstantValue(&occA, type: .bool, index: 15)
    cv.setConstantValue(&occB, type: .bool, index: 16)
    cv.setConstantValue(&oracle, type: .bool, index: 17)
    cv.setConstantValue(&fogvert, type: .bool, index: 18)
    cv.setConstantValue(&fogvertAll, type: .bool, index: 19)
    cv.setConstantValue(&qflat, type: .bool, index: 21)
    cv.setConstantValue(&fogvertT, type: .bool, index: 20)
    if group { cv.setConstantValue(&group, type: .bool, index: 25) }
    if vertex != 0 {
        var cmp = w.compact != 0
        var fatv = w.fat != 0
        var clipv = w.cpuClip != 0
        var tr = translucent
        var vsMode = vsMode0
        cv.setConstantValue(&cmp, type: .bool, index: 1)
        cv.setConstantValue(&fatv, type: .bool, index: 2)
        cv.setConstantValue(&clipv, type: .bool, index: 3)
        cv.setConstantValue(&tr, type: .bool, index: 4)
        cv.setConstantValue(&vsMode, type: .int, index: 7)
        cv.setConstantValue(&quads, type: .bool, index: 8)  // QUADS (kind bit 7)
    } else {
        var cut = frag == 1 || frag == 3 || frag == 5
        var lvl = frag == 4 || frag == 5
        var limit: Float = frag == 3 ? 0.1 : 0.5
        cv.setConstantValue(&cut, type: .bool, index: 0)
        cv.setConstantValue(&limit, type: .float, index: 5)
        cv.setConstantValue(&lvl, type: .bool, index: 6)
    }
    var e: Error? = nil
    let fn: MTLFunction?
    do {
        fn = try w.library.makeFunction(name: name, constantValues: cv)
    } catch {
        e = error
        fn = nil
    }
    guard let fn else {
        ownErr(e, key, err, errCap)
        return nil
    }
    w.functions[key] = fn
    return fn
}

// kind: 0 solid, 1 cutout, 2 the probe's flat fragment stage, 3 translucent
// A draw kind's layer, for pipeline labels and debug groups (tools attribute GPU work by them): from the kind's low 4 bits, as the
// fragment stage and blend are chosen (the higher bits are variants: half / lean / tight / mesh / probes). 3 translucent; 1, 5 cutout
// (5: sampled at a computed level), 6 the cutout depth pre-pass; the rest solid (0, 2 flat, 4 level, 8-10 the A1 solid variants).
private func ownLayerName(_ kind: Int32) -> String {
    let k = kind & 15
    return k == 3 ? "own translucent" : k == 1 || k == 5 || k == 6 ? "own cutout" : "own solid"
}

private func ownPipeline(_ w: Own, _ enc: Enc, _ cutout: Int32, _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> MTLRenderPipelineState? {
    for k in w.layouts {
        if k.colorCount != enc.colorCount || k.cutout != cutout { continue }
        if (enc.depth?.pixelFormat ?? .invalid) != k.depth { continue }
        var same = true
        for c in 0..<Int(enc.colorCount) {
            if (enc.colors[c]?.pixelFormat ?? .invalid) != k.colors[c] { same = false }
        }
        if same { return k.pso }
    }
    return autoreleasepool { () -> MTLRenderPipelineState? in
        let pd = MTLRenderPipelineDescriptor()
        pd.label = ownLayerName(cutout)
        pd.vertexFunction = (cutout & 128) != 0 ? w.vsQuads : (cutout & 15) == 3 ? w.vsTranslucent : w.vsModes[Int((cutout >> 4) & 3)]
        // kind 4, 5: solid, cutout sampled at a computed level (SAMPLE_LEVEL); bits 4-5: the probe's vertex stage variant
        let frag = cutout & 15
        // kind 6: the cutout depth pre-pass (alpha decision only, no colour written)
        pd.fragmentFunction = frag == 6 ? w.fsAlpha : frag == 5 ? w.fsCutoutLevel : frag == 4 ? w.fsSolidLevel : frag == 3 ? w.fsTranslucent : frag == 2 ? w.fsFlat
            : frag != 0 ? w.fsCutout : w.fsSolid
        // (bit 12, a1Exact / a2Exact's table draw: its vertex stage must be the F_QFLAT variant; a plain one would read the table as a list)
        if (cutout & ((0x1f << 18) | (0x3f << 25) | (7 << 13) | (1 << 12) | (1 << 11))) != 0 || frag >= 8 {  // (kinds 8-10: own_fs_tex / _nofade / _nofog, made only as variants)
            // frag variants: both stages specialized alike (the vertex outputs and fragment inputs must match)
            pd.vertexFunction = ownStage(w, cutout, 1, err, errCap)
            pd.fragmentFunction = ownStage(w, cutout, 0, err, errCap)
            if pd.vertexFunction == nil || pd.fragmentFunction == nil { return nil }
        }
        var md: MTLMeshRenderPipelineDescriptor? = nil
        if (cutout & (1 << 21)) != 0 {
            // frag mesh shading: own_mesh instead of own_vs, the same fragment stage and attachments
            md = MTLMeshRenderPipelineDescriptor()
            md!.label = pd.label
            md!.meshFunction = ownStage(w, cutout, 2, err, errCap)
            md!.fragmentFunction = ownStage(w, cutout, 0, err, errCap)
            if md!.meshFunction == nil || md!.fragmentFunction == nil { return nil }
            md!.maxTotalThreadsPerMeshThreadgroup = (cutout & (1 << 23)) != 0 ? 128 : 32
        }
        for c in 0..<Int(enc.colorCount) {
            guard let color = enc.colors[c] else { continue }
            pd.colorAttachments[c].pixelFormat = color.pixelFormat
            pd.colorAttachments[c].writeMask = c == 0 && (cutout & 15) != 6 && (cutout & (1 << 30)) == 0 ? .all : []
            if c == 0 && (cutout & 15) == 3 {
                // vanilla's BlendFunction.TRANSLUCENT
                pd.colorAttachments[c].isBlendingEnabled = true
                pd.colorAttachments[c].sourceRGBBlendFactor = .sourceAlpha
                pd.colorAttachments[c].destinationRGBBlendFactor = .oneMinusSourceAlpha
                pd.colorAttachments[c].rgbBlendOperation = .add
                pd.colorAttachments[c].sourceAlphaBlendFactor = .one
                pd.colorAttachments[c].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                pd.colorAttachments[c].alphaBlendOperation = .add
            }
        }
        pd.depthAttachmentPixelFormat = enc.depth?.pixelFormat ?? .invalid
        pd.inputPrimitiveTopology = .triangle
        var e: Error? = nil
        var pso: MTLRenderPipelineState? = nil
        if let md {
            for c in 0..<Int(enc.colorCount) {
                md.colorAttachments[c].pixelFormat = pd.colorAttachments[c].pixelFormat
                md.colorAttachments[c].writeMask = pd.colorAttachments[c].writeMask
            }
            md.depthAttachmentPixelFormat = pd.depthAttachmentPixelFormat
            do {
                pso = try w.ctx.device.makeRenderPipelineState(meshDescriptor: md, options: [], reflection: nil)
            } catch {
                e = error
            }
        } else {
            do {
                pso = try w.ctx.device.makeRenderPipelineState(descriptor: pd)
            } catch {
                e = error
            }
        }
        guard let pso else {
            ownErr(e, "own pipeline", err, errCap)
            return nil
        }
        if w.layouts.count == OWN_MAX_LAYOUTS {
            w.layouts.removeFirst()
        }
        var k = OwnLayout()
        k.colorCount = enc.colorCount
        for c in 0..<Int(enc.colorCount) {
            k.colors[c] = enc.colors[c]?.pixelFormat ?? .invalid
        }
        k.depth = pd.depthAttachmentPixelFormat
        k.cutout = cutout
        k.pso = pso
        w.layouts.append(k)
        return pso
    }
}

// The frag occlusion's mesh-stage resources for a draw of kind (bit 27 phase A, 28 phase B; bit 0 the layer): terrain.metal FragOcc.
private func ownBindOcc(_ w: Own, _ r: MTLRenderCommandEncoder, _ kind: Int32) {
    let phaseB = (kind >> 28) & 1
    var fo: [UInt32] = [w.fragOcc[0], w.fragOcc[1], w.fragOcc[2], w.fragOcc[3], w.fragOcc[4],
        w.fragStatsOn != 0 && w.fragStats != nil ? 1 : 0,
        UInt32(bitPattern: phaseB * 2 + (kind & 1)), 0]
    if phaseB != 0 && w.hiz == nil { fo[4] = 0 }
    fo.withUnsafeBytes { r.setMeshBytes($0.baseAddress!, length: 8 * 4, index: 27) }
    r.setMeshBuffer(w.fragMasks, offset: 0, index: 26)
    r.setMeshBuffer(w.fragStats, offset: Int(w.fragStatsOffset), index: 28)
    if phaseB != 0 { r.setMeshTexture(w.hiz, index: 18) }
}

// -Dmcopt.own.frag.vGroup: the grouped-draw state of the frag cull's args buffer a (NULL if none)
private func ownVgFind(_ w: Own, _ a: MTLBuffer?) -> Int32 {
    for i in 0..<4 {
        if ownSame(w.vg[i].args, a) { return Int32(i) }
    }
    return -1
}

// a list's class quads as frag_reset sets its draw's index count (flags: 2 size classes, 16 cutout distance bins, 1024 two banks)
private func ownVgClass(_ w: Own, _ v: Int32, _ id: Int32) -> UInt32 {
    let fl = w.vg[Int(v)].flags
    let n = w.vg[Int(v)].lists
    let ib = (fl & 1024) != 0 ? id % (n / 2) : id
    let cls = (ib >> 1) % w.vg[Int(v)].classes
    let layer = (ib >> 1) / w.vg[Int(v)].classes
    if (layer == 1 && (fl & 16) != 0) || (fl & 2) == 0 { return UInt32(bitPattern: w.vg[Int(v)].run) }
    return UInt32(bitPattern: (min(cls, w.vg[Int(v)].sizes - 1) + 1) * w.vg[Int(v)].sizeQuads)
}

private var a1sSaid: Int32 = 0  // (was a static local in mco_draw)
private var vgSaid: Int32 = 0  // (was a static local in mco_draw)

// The layer's draw into the open render encoder: one instanced indexed draw of 64-quad instances, its instance count from
// the cull. u: projection, projOff, globals, globalsOff, terrain, terrainOff, fog, fogOff (the game's uniform buffers).
// Leaves pipeline, depth and cull state changed: the caller puts the game's back. 1 drawn, 0 no encoder open, -1 err set.
@_cdecl("mco_draw")
func mco_draw(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?, _ cutoutIn: Int32, _ frameIn: UnsafeRawPointer?,
              _ frameLength: Int32, _ arenaPtr: UnsafeMutableRawPointer?, _ sectionsPtr: UnsafeMutableRawPointer?,
              _ recsPtr: UnsafeMutableRawPointer?, _ listsPtr: UnsafeMutableRawPointer?, _ argsPtr: UnsafeMutableRawPointer?,
              _ argsOffset: Int64, _ u: UnsafePointer<Int64>?, _ atlasPtr: UnsafeMutableRawPointer?,
              _ atlasSamplerPtr: UnsafeMutableRawPointer?, _ lightPtr: UnsafeMutableRawPointer?,
              _ lightSamplerPtr: UnsafeMutableRawPointer?, _ indicesPtr: UnsafeMutableRawPointer?,
              _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> Int32 {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    let arena: MTLBuffer? = mcIdObj(arenaPtr)
    let sections: MTLBuffer? = mcIdObj(sectionsPtr)
    let recs: MTLBuffer? = mcIdObj(recsPtr)
    let lists: MTLBuffer? = mcIdObj(listsPtr)
    let args: MTLBuffer? = mcIdObj(argsPtr)
    let atlas: MTLTexture? = mcIdObj(atlasPtr)
    let atlasSampler: MTLSamplerState? = mcIdObj(atlasSamplerPtr)
    let light: MTLTexture? = mcIdObj(lightPtr)
    let lightSampler: MTLSamplerState? = mcIdObj(lightSamplerPtr)
    let indices: MTLBuffer? = mcIdObj(indicesPtr)
    var cutout = cutoutIn
    var frame = frameIn
    guard let r = enc.render else { return 0 }
    let equal = (cutout & 64) != 0  // kind bit 6: depth test EQUAL, no depth write (cutout colour after its pre-pass)
    // frag draw-time bits: 16 depth test GREATER (solid after cutout), 17 depth bias of one unit (the biased pre-pass); 20 F_NONIDX
    // and 21 mesh choose the draw call (and are pipeline bits too)
    let greater = (cutout & (1 << 16)) != 0
    let bias = (cutout & (1 << 17)) != 0
    let nonidx = (cutout & (1 << 20)) != 0
    // bit 24: a follow-up draw of the same sequence: everything but the pipeline, depth state, bias and frame is still bound
    let bound = (cutout & (1 << 24)) != 0
    cutout &= ~(64 | (1 << 16) | (1 << 17) | (1 << 24))
    // -Dmcopt.own.frag.vGroup: a phase A class draw (args of a frag cull that grouped this frame, a list's draw, the plain instanced path:
    // not the table, mesh, non-indexed, per-quad, reversed, tight, position-only or oracle variants, not translucent, not FAT lists)
    // becomes instances of 2^sh units: kind bit 11 (F_GROUP), frag_finish's arguments, the larger index buffer, the class size at 29
    var vgGrp: [UInt32] = [0, 0, 0, 0]
    var vgArgs: MTLBuffer? = nil
    var vgElig: Int32 = 0  // (a class draw vGroup could take, counted in vgStat when grouping was requested this frame)
    if indices == nil && w.fat == 0 && (cutout & 15) != 3 && (cutout & ((1 << 7) | (1 << 12) | (1 << 20) | (1 << 21) | (1 << 22) | (1 << 23) | (1 << 25) | (1 << 26)
        | (1 << 27) | (1 << 28) | (1 << 29) | (1 << 30))) == 0 {
        vgElig = w.vgReqFrame
        let v = ownVgFind(w, args)
        if w.a1sGOut != nil && argsPtr == w.a1sGOut && (argsOffset == 0 || argsOffset == 20) {
            // (tl.a1Split's halves of a grouped list: own_tl_a1split's ranges of groups, from our grouped-halves buffer at the same offset)
            vgGrp[0] = w.a1sGClass
            vgGrp[1] = ((1 << 21) + w.a1sGClass - 1) / w.a1sGClass
            vgGrp[2] = w.a1sGSh
            vgArgs = w.a1sGBuf
            cutout |= 1 << 11
            if a1sSaid == 0 {
                a1sSaid = 1
                fputs("mcopt-own: vGroup with tl.a1Split: the split list's halves drawn grouped (instances of \(1 << vgGrp[2]) units, class \(vgGrp[0]))\n", stderr)
            }
        } else if v >= 0 && w.vg[Int(v)].copy != 0 && w.vg[Int(v)].written != 0 && w.vg[Int(v)].gArgs != nil && argsOffset >= 0 && argsOffset % 20 == 0 && argsOffset / 20 < Int64(w.vg[Int(v)].lists) {
            vgArgs = w.vg[Int(v)].gArgs  // (vArgsCopy: the class draw as it is, its arguments from the finish's private copy)
        } else if v >= 0 && w.vg[Int(v)].sh > 0 && w.vg[Int(v)].written != 0 && w.vg[Int(v)].gArgs != nil && argsOffset >= 0 && argsOffset % 20 == 0 && argsOffset / 20 < Int64(w.vg[Int(v)].lists) {
            let id = Int32(argsOffset / 20)
            let c = ownVgClass(w, v, id)
            if c > 0 && c <= 64 && (c << UInt32(bitPattern: w.vg[Int(v)].sh)) <= 256 {
                vgGrp[0] = c
                vgGrp[1] = ((1 << 21) + c - 1) / c
                vgGrp[2] = UInt32(bitPattern: w.vg[Int(v)].sh)
                vgArgs = w.vg[Int(v)].gArgs
                cutout |= 1 << 11
            }
        }
    }
    var pso = ownPipeline(w, enc, cutout, err, errCap)
    if pso == nil && vgArgs != nil && vgGrp[0] != 0 {
        // (no grouped pipeline: the list's plain class draw)
        cutout &= ~(1 << 11)
        vgArgs = nil
        pso = ownPipeline(w, enc, cutout, err, errCap)
    }
    if vgElig != 0 {
        w.vgStat[vgArgs == nil ? 5 : ownSame(vgArgs, w.a1sGBuf) && w.a1sGOut == argsPtr ? 4 : ownSame(args, w.uoccBArgs) ? 3 : 2] += 1
    }
    var fbuf = [UInt8](repeating: 0, count: 256)
    var framePatched = false  // frame reads from fbuf (the exactPipeFallbacks copy below) instead of the caller's frame
    if pso == nil && (cutout & (1 << 12)) != 0 {
        // (a table draw without its F_QFLAT pipeline: the list's class draw instead, never the table under a plain vertex stage)
        cutout &= ~(1 << 12)
        pso = ownPipeline(w, enc, cutout, err, errCap)
        if pso != nil && frameLength <= 256 {
            ownCopyIn(&fbuf, frame, Int(frameLength))
            ownWrite32(&fbuf, 0, UInt32(bitPattern: Int32(argsOffset / 20) * w.a1ListCap))
            framePatched = true
            w.exactPipeFallbacks += 1
        }
    }
    guard let pso else { return -1 }
    let mesh = (cutout & (1 << 21)) != 0
    // the frame bytes as the binds read them: fbuf's copy when patched, else the caller's
    func setFrameBytes(meshStage: Bool) {
        if framePatched {
            fbuf.withUnsafeBytes {
                if meshStage { r.setMeshBytes($0.baseAddress!, length: Int(frameLength), index: 20) }
                else { r.setVertexBytes($0.baseAddress!, length: Int(frameLength), index: 20) }
            }
        } else if meshStage {
            r.setMeshBytes(frame!, length: Int(frameLength), index: 20)
        } else {
            r.setVertexBytes(frame!, length: Int(frameLength), index: 20)
        }
    }
    if bound {
        if !ownSame(pso, w.lastPso) { r.setRenderPipelineState(pso) }
        w.lastPso = pso
        r.setDepthStencilState(equal ? w.depthEqual : greater ? w.depthGreater : w.depth)
        r.setDepthBias(bias ? 1.0 : 0, slopeScale: 0, clamp: 0)
        setFrameBytes(meshStage: mesh)
        if mesh && (cutout & (3 << 27)) != 0 { ownBindOcc(w, r, cutout) }
    } else {
        w.lastPso = pso
        r.setRenderPipelineState(pso)
        r.setDepthStencilState(equal ? w.depthEqual : greater ? w.depthGreater : w.depth)
        r.setCullMode(.back)
        r.setFrontFacing(.clockwise)
        r.setTriangleFillMode(.fill)
        r.setDepthBias(bias ? 1.0 : 0, slopeScale: 0, clamp: 0)
        if mesh {
            setFrameBytes(meshStage: true)
            r.setMeshBuffer(arena, offset: 0, index: 16)
            r.setMeshBuffer(sections, offset: 0, index: 17)
            r.setMeshBuffer(recs, offset: 0, index: 18)
            r.setMeshBuffer(lists, offset: 0, index: 19)
            r.setMeshBuffer(ownBufFromAddr(u![0]), offset: Int(u![1]), index: 21)
            r.setMeshBuffer(ownBufFromAddr(u![2]), offset: Int(u![3]), index: 22)
            r.setMeshBuffer(ownBufFromAddr(u![4]), offset: Int(u![5]), index: 23)
            r.setMeshTexture(light, index: 17)
            r.setMeshSamplerState(lightSampler, index: 15)
            if (cutout & (3 << 27)) != 0 { ownBindOcc(w, r, cutout) }
            if (cutout & (1 << 29)) != 0 {
                // own_mesh_q: the per-quad path's arguments (count, start per list) and its index lists
                r.setMeshBuffer(args, offset: 0, index: 18)
                r.setMeshBuffer(indices, offset: 0, index: 25)
            }
        }
        setFrameBytes(meshStage: false)
        r.setVertexBuffer(arena, offset: 0, index: 16)
        r.setVertexBuffer(sections, offset: 0, index: 17)
        r.setVertexBuffer(recs, offset: 0, index: 18)
        r.setVertexBuffer(lists, offset: 0, index: 19)
        r.setVertexBuffer(ownBufFromAddr(u![0]), offset: Int(u![1]), index: 21)
        r.setVertexBuffer(ownBufFromAddr(u![2]), offset: Int(u![3]), index: 22)
        r.setVertexBuffer(ownBufFromAddr(u![4]), offset: Int(u![5]), index: 23)
        r.setFragmentBuffer(ownBufFromAddr(u![2]), offset: Int(u![3]), index: 22)
        r.setFragmentBuffer(ownBufFromAddr(u![4]), offset: Int(u![5]), index: 23)
        r.setFragmentBuffer(ownBufFromAddr(u![6]), offset: Int(u![7]), index: 24)
        if ((cutout >> 13) & 3) != 0 { r.setVertexBuffer(ownBufFromAddr(u![6]), offset: Int(u![7]), index: 24) }  // (F_FOGVERT: the fog block per vertex)
        r.setVertexTexture(light, index: 17)
        r.setVertexSamplerState(lightSampler, index: 15)
        r.setFragmentTexture(atlas, index: 16)
        r.setFragmentSamplerState(atlasSampler, index: 14)
    }
    // drawCall:
    if w.vcount != nil && !mesh { r.setVertexBuffer(w.vcount, offset: 0, index: 28) }
    if (cutout & (1 << 30)) != 0 {
        // the visibility oracle: the drawn units (vertex stage) and the units with a visible pixel (fragment stage), this sample's number
        var oracleFrame = w.oracleFrame
        r.setVertexBuffer(w.oracleKept, offset: 0, index: 26)
        r.setVertexBytes(&oracleFrame, length: 4, index: 27)
        r.setFragmentBuffer(w.oracleVis, offset: 0, index: 26)
        r.setFragmentBytes(&oracleFrame, length: 4, index: 27)
    }
    // the layer's debug group around the draw itself (a follow-up 'bound' draw too), so a GPU tool's groups delimit draws
    r.pushDebugGroup(ownLayerName(cutout))
    if let vgArgs {
        // (vGroup: frag_finish's {2^sh x class x 6, instances, 0, 0, 0} for this list, own_vs F_GROUP; vArgsCopy: its plain copy)
        if vgSaid == 0 {
            vgSaid = 1
            if vgGrp[0] != 0 {
                fputs("mcopt-own: vGroup on: phase A class draws as instances of \(1 << vgGrp[2]) units\n", stderr)
            } else {
                fputs("mcopt-own: vArgsCopy on: class draws read their arguments from the finish's private copy\n", stderr)
            }
        }
        if vgGrp[0] != 0 {
            vgGrp.withUnsafeBytes { r.setVertexBytes($0.baseAddress!, length: 4 * 4, index: 29) }
        }
        r.drawIndexedPrimitives(type: .triangle, indexType: .uint16, indexBuffer: vgGrp[0] != 0 ? w.quadIdxG : w.quadIdx,
                                indexBufferOffset: 0, indirectBuffer: vgArgs, indirectBufferOffset: Int(argsOffset))
    } else if mesh {
        // argsOffset: the list's {units, 1, 1} (terrain.metal frag_finish)
        r.drawMeshThreadgroups(indirectBuffer: args!, indirectBufferOffset: Int(argsOffset),
                               threadsPerObjectThreadgroup: MTLSize(width: 1, height: 1, depth: 1),
                               threadsPerMeshThreadgroup: MTLSize(width: (cutout & (1 << 23)) != 0 ? 128 : 32, height: 1, depth: 1))
    } else if nonidx {
        // the indexed arguments {count, instances, 0, 0, 0} read as {vertexCount, instanceCount, vertexStart, baseInstance};
        // the per-quad path's quad lists (-Dmcopt.own.quads.list): an entry a quad, the vertex stage reads it at vertex_id / 6
        if indices != nil { r.setVertexBuffer(indices, offset: 0, index: 25) }
        r.drawPrimitives(type: .triangle, indirectBuffer: args!, indirectBufferOffset: Int(argsOffset))
    } else if let indices {
        // the per-quad path: the GPU-built list of arena vertex indices (its arguments carry the region's start)
        r.drawIndexedPrimitives(type: .triangle, indexType: .uint32, indexBuffer: indices, indexBufferOffset: 0,
                                indirectBuffer: args!, indirectBufferOffset: Int(argsOffset))
    } else if (cutout & (1 << 12)) != 0 && w.a1Mode == 1 && w.a1Tab[Int(w.a1Set)] != nil {
        // a1Exact / a2Exact: this list (id = argsOffset / 20) over its region of the cull's per-block table (the table in place of the
        // lists; the frame's listBase 0, the draw's base vertex 4 x the region's first quad slot), then its fallback class draw
        let lid = Int32(argsOffset / 20)
        let set = Int(w.a1Set)
        r.setVertexBuffer(w.a1Tab[set], offset: 0, index: 19)
        // (instances of 64 quads over the region: the class draws' 16-bit quad indices, cached, with the region's base vertex)
        r.drawIndexedPrimitives(type: .triangle, indexType: .uint16, indexBuffer: w.quadIdx, indexBufferOffset: 0,
                                indirectBuffer: w.a1Draws[set]!, indirectBufferOffset: Int(lid) * 40)
        r.setVertexBuffer(lists, offset: 0, index: 19)
        // the class draw, with instances only if the list's region or the list overflowed (frag_finish): the same pipeline, its
        // vertex stage told by listBase bit 31 to read the list as a class draw does
        if frameLength <= 256 {
            ownCopyIn(&fbuf, frame, Int(frameLength))
            ownWrite32(&fbuf, 0, UInt32(bitPattern: lid * w.a1ListCap) | 0x80000000)
            fbuf.withUnsafeBytes { r.setVertexBytes($0.baseAddress!, length: Int(frameLength), index: 20) }
            r.drawIndexedPrimitives(type: .triangle, indexType: .uint16, indexBuffer: w.quadIdx, indexBufferOffset: 0,
                                    indirectBuffer: w.a1Draws[set]!, indirectBufferOffset: Int(lid) * 40 + 20)
            r.setVertexBytes(frame!, length: Int(frameLength), index: 20)
        }
    } else if (cutout & (1 << 12)) != 0 && frameLength <= 256 {
        // (a table draw without this frame's table, e.g. its buffers couldn't be made: the list's class draw through the same F_QFLAT
        // pipeline, listBase bit 31; never the table's listBase 0 against the list)
        ownCopyIn(&fbuf, frame, Int(frameLength))
        ownWrite32(&fbuf, 0, UInt32(bitPattern: Int32(argsOffset / 20) * w.a1ListCap) | 0x80000000)
        fbuf.withUnsafeBytes { r.setVertexBytes($0.baseAddress!, length: Int(frameLength), index: 20) }
        r.drawIndexedPrimitives(type: .triangle, indexType: .uint16, indexBuffer: w.quadIdx, indexBufferOffset: 0,
                                indirectBuffer: args!, indirectBufferOffset: Int(argsOffset))
        r.setVertexBytes(frame!, length: Int(frameLength), index: 20)
        w.exactPipeFallbacks += 1
    } else {
        r.drawIndexedPrimitives(type: .triangle, indexType: .uint16, indexBuffer: w.quadIdx, indexBufferOffset: 0,
                                indirectBuffer: args!, indirectBufferOffset: Int(argsOffset))
    }
    r.popDebugGroup()
    return 1
}

// Phase B of the occlusion, in the level pass after phase A's draws: the pass is split once (mc_render_suspend), the depth
// pyramid built from its depth, every unit phase A's cull tested (args' T list) checked against it, the newly visible
// appended to lists B, and the pass reopened (mc_render_resume): the caller binds the pass's state again (MetalBridge.restorePass).
// 1 done, 0 no render encoder or depth to split.
@_cdecl("mco_occ")
func mco_occ(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?, _ frame: UnsafeRawPointer?, _ frameLength: Int32,
             _ sectionsPtr: UnsafeMutableRawPointer?, _ recsPtr: UnsafeMutableRawPointer?, _ argsPtr: UnsafeMutableRawPointer?,
             _ listsPtr: UnsafeMutableRawPointer?, _ curVisPtr: UnsafeMutableRawPointer?, _ testedPtr: UnsafeMutableRawPointer?,
             _ hizOut: UnsafeMutablePointer<Int32>?, _ fatPtr: UnsafeMutableRawPointer?, _ stage: Int32) -> Int32 {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    let sections: MTLBuffer? = mcIdObj(sectionsPtr)
    let recs: MTLBuffer? = mcIdObj(recsPtr)
    let args: MTLBuffer? = mcIdObj(argsPtr)
    let lists: MTLBuffer? = mcIdObj(listsPtr)
    let curVis: MTLBuffer? = mcIdObj(curVisPtr)
    let tested: MTLBuffer? = mcIdObj(testedPtr)
    let fat: MTLBuffer? = mcIdObj(fatPtr)
    if enc.render == nil || enc.depth == nil { return 0 }
    let depth = enc.depth!
    let dw = Int32(depth.width)
    let dh = Int32(depth.height)
    let hw = (dw + 1) / 2
    let hh = (dh + 1) / 2
    if w.hiz == nil || w.hizWidth != hw || w.hizHeight != hh {
        var mips: Int32 = 1
        while (hw >> mips) > 0 || (hh >> mips) > 0 { mips += 1 }
        if mips > 16 { mips = 16 }
        autoreleasepool {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: Int(hw), height: Int(hh), mipmapped: true)
            d.mipmapLevelCount = Int(mips)
            d.usage = [.shaderRead, .shaderWrite, .pixelFormatView]
            d.storageMode = .private
            w.hiz = w.ctx.device.makeTexture(descriptor: d)
            for i in 0..<16 { w.hizViews[i] = nil }
            for i in 0..<Int(mips) {
                w.hizViews[i] = w.hiz?.makeTextureView(pixelFormat: .r32Float, textureType: .type2D, levels: i..<(i + 1), slices: 0..<1)
            }
        }
        w.hizWidth = hw
        w.hizHeight = hh
        w.hizMips = mips
    }
    // the frame's screen and pyramid fields (OccFrame: screen at byte 96, hiz0 at 104, mips at 112)
    var occFrame = [UInt8](repeating: 0, count: 256)
    if frameLength > 256 { return 0 }
    ownCopyIn(&occFrame, frame, Int(frameLength))
    let sizes: [UInt32] = [UInt32(bitPattern: dw), UInt32(bitPattern: dh), UInt32(bitPattern: hw), UInt32(bitPattern: hh),
                           UInt32(bitPattern: w.hizMips)]
    for i in 0..<5 { ownWrite32(&occFrame, 96 + i * 4, sizes[i]) }
    hizOut![0] = dw
    hizOut![1] = dh
    hizOut![2] = hw
    hizOut![3] = hh
    hizOut![4] = w.hizMips
    let c = mc_render_suspend(enc)
    c.label = "own occlusion"
    do {
        var two: UInt32 = 2
        c.setBytes(&two, length: 4, index: 2)
    }
    c.setComputePipelineState(w.hiz0)
    c.setTexture(depth, index: 0)
    c.setTexture(w.hizViews[0], index: 1)
    c.dispatchThreads(MTLSize(width: Int(hw), height: Int(hh), depth: 1),
                      threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    c.setComputePipelineState(w.hizn)
    for i in stride(from: 1, to: Int(w.hizMips), by: 1) {
        c.memoryBarrier(scope: .textures)
        c.setTexture(w.hizViews[i - 1], index: 0)
        c.setTexture(w.hizViews[i], index: 1)
        let mw = max(1, Int(hw) >> i)
        let mh = max(1, Int(hh) >> i)
        c.dispatchThreads(MTLSize(width: mw, height: mh, depth: 1),
                          threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    }
    if stage == 1 {  // probe "pyr": the split and the pyramid only
        mc_render_resume(enc, c)
        return 1
    }
    c.memoryBarrier(scope: [.textures, .buffers])
    c.setComputePipelineState(w.occ)
    occFrame.withUnsafeBytes { c.setBytes($0.baseAddress!, length: Int(frameLength), index: 0) }
    c.setBuffer(sections, offset: 0, index: 1)
    c.setBuffer(recs, offset: 0, index: 2)
    c.setBuffer(args, offset: 0, index: 3)
    c.setBuffer(lists, offset: 0, index: 4)
    c.setBuffer(curVis, offset: 0, index: 6)
    c.setBuffer(tested, offset: 0, index: 9)
    c.setBuffer(fat, offset: 0, index: 10)
    c.setTexture(w.hiz, index: 0)
    c.dispatchThreadgroups(indirectBuffer: args!, indirectBufferOffset: 21 * 4,
                           threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
    c.memoryBarrier(scope: .buffers)
    c.setComputePipelineState(w.finishB)
    occFrame.withUnsafeBytes { c.setBytes($0.baseAddress!, length: Int(frameLength), index: 0) }
    c.dispatchThreads(MTLSize(width: 2, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 2, height: 1, depth: 1))
    mc_render_resume(enc, c)
    return 1
}

// Probe only: split the open render pass and reopen it with nothing in between (the split's own cost). 1 done, 0 no pass.
@_cdecl("mco_split")
func mco_split(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?) -> Int32 {
    _ = wPtr
    let enc: Enc = mcObj(encPtr)!
    if enc.render == nil { return 0 }
    let c = mc_render_suspend(enc)
    mc_render_resume(enc, c)
    return 1
}

// frag variants (-Dmcopt.own.frag.*): the classified cull (terrain.metal frag_*), in the pre command buffer as mco_cull. fragFrame:
// terrain.metal FragFrame; lists: its list count (<= 64).
private func ownLazyKernel(_ w: Own, _ slot: MTLComputePipelineState?, _ name: String) -> MTLComputePipelineState? {
    if slot != nil { return slot }
    return autoreleasepool { () -> MTLComputePipelineState? in
        let fn = w.library.makeFunction(name: name)
        guard let fn else { return nil }
        return try? w.ctx.device.makeComputePipelineState(function: fn)
    }
}

// lanes > 0: the cull lanes (32, 16, 8 or 4; -Dmcopt.own.int.cullW) per section, over its records (frag_cull_s / _s16 / _s8 / _s4,
// -Dmcopt.own.int.cullR) instead of a thread per section. vArgs non-nil (=verify): frag_cull fills args / lists as usual, frag_cull_s fills vArgs / vLists, and frag_cull_sig writes both sets' list signatures to sig.
// -Dmcopt.own.frag.a1Exact (OwnFrag; probe key frag.a1Exact): mode 1 the cull also writes A1's per-quad table as it appends (terrain.metal
// A1Bind / fragOrderedAdd / a1Write: every A1 unit's real quads in its list's region, entry = record << 6 | quad) and frag_finish each
// A1 list's draws; mode 2 only counts A1's real quads (stats). lists: A1's list count (layer 0 of the nearer bank: ids 0 .. lists - 1),
// listCap: entries a list, set: this frame's set (0 / 1).
// -Dmcopt.own.frag.a1Exact / a2Exact: the lists with a table, a 64-bit mask over list ids (OwnFrag: A1 = the nearer bank's solid lists,
// A2 = the farther bank's solid lists and both banks' cutout lists). Without a call, the first `lists` of mco_frag_a1_exact.
private let A1_REGION: UInt32 = 32768  // (a1Exact / a2Exact: table blocks a list; 64 lists x 128 KB = 8 MB a set)

@_cdecl("mco_frag_exact_mask")
func mco_frag_exact_mask(_ wPtr: UnsafeMutableRawPointer?, _ lo: Int32, _ hi: Int32) {
    let w: Own = mcObj(wPtr)!
    w.a1MaskLo = UInt32(bitPattern: lo)
    w.a1MaskHi = UInt32(bitPattern: hi)
    w.a1MaskSet = 1
}

// (telemetry) out[0..11]: the last completed frame's per group (A1, A2 solid, A2 cutout) {table lists, fallback lists, blocks, units}
// (the other set's draws buffer: written two frames ago at the latest); out[12]: K_EXACT draws drawn as class draws (no pipeline)
@_cdecl("mco_frag_exact_telemetry")
func mco_frag_exact_telemetry(_ wPtr: UnsafeMutableRawPointer?, _ out: UnsafeMutablePointer<UInt32>?) {
    let w: Own = mcObj(wPtr)!
    memset(out, 0, 32 * 4)
    let b = w.a1Draws[Int(w.a1Set ^ 1)]
    if let b, b.storageMode == .shared && b.length >= (640 + 24) * 4 {
        memcpy(out, b.contents().advanced(by: 640 * 4), 24 * 4)
    }
    out![24] = w.exactPipeFallbacks
    out![25] = w.exactAllocFailed
    out![26] = w.a1Tab[0] != nil ? UInt32(w.a1Tab[0]!.length) : 0
    out![27] = A1_REGION
}

@_cdecl("mco_frag_a1_exact")
func mco_frag_a1_exact(_ wPtr: UnsafeMutableRawPointer?, _ mode: Int32, _ lists: Int32, _ listCap: Int32, _ set: Int32) {
    let w: Own = mcObj(wPtr)!
    w.a1Mode = mode
    w.a1Lists = lists
    w.a1ListCap = listCap
    w.a1Set = set & 1
}

// (mco_frag_cull) a1Exact / a2Exact's buffers for the cull's reset / cull / finish kernels (terrain.metal A1Bind; an empty mask: off).
// Every list with a table gets a region of A1_REGION blocks (2^A1_SH quads each); a list past it draws its class draw (frag_finish).
// mco_a1_sh is a real C global (McMetalShims.c, initialised to 2 in
// the image): @_silgen_name on a Swift var would not make it one, and
// a Swift global's lazy initialiser could overwrite a value written
// from C/Java before the first Swift access. Swift goes through the
// C accessors, so there is exactly one copy of the storage.
@_silgen_name("mcmetal_mco_a1_sh_get")
private func mcmetal_mco_a1_sh_get() -> Int32
@_silgen_name("mcmetal_mco_a1_sh_set")
private func mcmetal_mco_a1_sh_set(_ value: Int32)
var mco_a1_sh: Int32 {
    get { mcmetal_mco_a1_sh_get() }
    set { mcmetal_mco_a1_sh_set(newValue) }
}

private func ownA1Bind(_ w: Own, _ c: MTLComputeCommandEncoder) {
    var k: [UInt32] = [0, 0, 0, A1_REGION]
    let lo: UInt32 = w.a1MaskSet != 0 ? w.a1MaskLo : (w.a1Lists >= 32 ? 0xFFFFFFFF : (1 << UInt32(bitPattern: w.a1Lists)) - 1)
    let hi: UInt32 = w.a1MaskSet != 0 ? w.a1MaskHi : (w.a1Lists >= 64 ? 0xFFFFFFFF : w.a1Lists > 32 ? (1 << UInt32(bitPattern: w.a1Lists - 32)) - 1 : 0)
    if w.a1Mode != 0 && (lo | hi) != 0 && w.a1ListCap > 0 && w.exactAllocFailed == 0 {
        if w.a1Cnt[0] == nil {
            for i in 0..<2 {
                w.a1Cnt[i] = w.ctx.device.makeBuffer(length: 4 * 128, options: .storageModePrivate)
                w.a1Draws[i] = w.ctx.device.makeBuffer(length: 4 * (640 + 32), options: .storageModeShared)
                if let draws = w.a1Draws[i] { memset(draws.contents(), 0, 4 * (640 + 32)) }
            }
        }
        if w.a1Mode == 1 && w.a1Tab[0] == nil {
            for i in 0..<2 {
                w.a1Tab[i] = w.ctx.device.makeBuffer(length: 4 * Int(A1_REGION) * 64, options: .storageModePrivate)
            }
        }
        if w.a1Cnt[0] == nil || w.a1Cnt[1] == nil || w.a1Draws[0] == nil || w.a1Draws[1] == nil
            || (w.a1Mode == 1 && (w.a1Tab[0] == nil || w.a1Tab[1] == nil)) {
            // (sticky: no further tries; the K_EXACT draws find no table and draw their class draws, counted)
            w.exactAllocFailed = 1
            for i in 0..<2 {
                w.a1Tab[i] = nil
            }
            w.a1Mode = 0
        }
    }
    if w.a1Mode != 0 && (lo | hi) != 0 && w.a1ListCap > 0 && w.exactAllocFailed == 0 {
        let set = Int(w.a1Set)
        k[0] = lo
        k[1] = hi
        k[2] = w.a1Mode == 1 && w.a1Tab[set] != nil ? 1 : 2
        c.setBuffer(w.a1Cnt[set], offset: 0, index: 22)
        c.setBuffer(w.a1Draws[set], offset: 0, index: 24)
        if k[2] == 1 { c.setBuffer(w.a1Tab[set], offset: 0, index: 26) }
    }
    k.withUnsafeBytes { c.setBytes($0.baseAddress!, length: 4 * 4, index: 27) }
}

// -Dmcopt.own.frag.vGroup (FragFrame flags bits 24-25, log2 units per instance) for the finish of a draw-argument buffer a (the frag
// cull's args, phase B's bArgs): kept only where the tail of a list's last instance stays in its own region (listCap a multiple of
// the group; else the bits are cleared in the copy *frame then points to, ffb), and the buffer's state for mco_draw (the buffer
// retained, so its address can't come back as another buffer's while the state names it). Returns the group's log2 (0: none) and
// the state's slot (-1: none).
private func ownVgPrepare(_ w: Own, _ a: MTLBuffer?, _ frame: inout UnsafeRawPointer?, _ length: Int32, _ listCap: Int32,
                  _ allowed: Int32, _ ffb: inout [UInt8], _ slot: inout Int32) -> Int32 {
    slot = -1
    if length < 40 || length > 128 { return 0 }
    var fl = ownRead32(frame!, 12)
    var sh = Int32((fl >> 24) & 3)
    var cp = Int32((fl >> 26) & 1)
    let nl = ownRead32(frame!, 24)
    if sh != 0 && (allowed == 0 || listCap <= 0 || (listCap % (1 << sh)) != 0 || nl > 64) { sh = 0 }
    if cp != 0 && (allowed == 0 || nl > 64) { cp = 0 }
    var v = ownVgFind(w, a)
    if v < 0 && (sh != 0 || cp != 0) {
        for i in 0..<4 {
            if v < 0 && w.vg[i].args == nil { v = Int32(i) }
        }
        if v < 0 {
            // (the oldest out)
            for i in 1..<4 { w.vg[i - 1] = w.vg[i] }
            v = 3
            w.vg[3] = OwnVg()
        }
    }
    if v >= 0 {
        if !ownSame(w.vg[Int(v)].args, a) {
            w.vg[Int(v)].args = a
        }
        if (sh != 0 || cp != 0) && w.vg[Int(v)].gArgs == nil {
            w.vg[Int(v)].gArgs = w.ctx.device.makeBuffer(length: 64 * 20, options: .storageModePrivate)
        }
        if w.vg[Int(v)].gArgs == nil { sh = 0; cp = 0 }
        let g = frame!
        var f: [Int32] = [0, 0, 0, 0, 0, 0]
        f[0] = ownReadI32(g, 12)  // flags
        f[1] = ownReadI32(g, 16)  // sizes
        f[2] = ownReadI32(g, 20)  // sizeQuads
        f[3] = ownReadI32(g, 24)  // lists
        f[4] = ownReadI32(g, 28)  // classes
        f[5] = ownReadI32(g, 36)  // run
        w.vg[Int(v)].sh = sh
        w.vg[Int(v)].copy = sh == 0 && cp != 0 ? 1 : 0
        w.vg[Int(v)].written = 0  // (until this frame's grouped writer is encoded)
        w.vg[Int(v)].flags = f[0]
        w.vg[Int(v)].sizes = max(1, f[1])
        w.vg[Int(v)].sizeQuads = f[2]
        w.vg[Int(v)].lists = f[3]
        w.vg[Int(v)].classes = max(1, f[4])
        w.vg[Int(v)].run = f[5]
        slot = v
    }
    if (sh == 0 && ((fl >> 24) & 3) != 0) || (sh == 0 && cp == 0 && ((fl >> 26) & 1) != 0) || (sh != 0 && ((fl >> 26) & 1) != 0) {
        // (the bits off for the GPU too where they don't apply: no grouped arguments, no sentinels; grouping wins over the copy)
        ownCopyIn(&ffb, frame, Int(length))
        fl &= ~(3 << 24)
        if cp == 0 || sh != 0 { fl &= ~(1 << 26) }
        fl |= UInt32(bitPattern: sh) << 24
        ownWrite32(&ffb, 12, fl)
        ffb.withUnsafeBytes { frame = $0.baseAddress }
        // (frame points into ffb until the caller's setBytes copies it; ffb outlives that in every caller)
    }
    return sh != 0 || cp != 0 ? (sh != 0 ? sh : -1) : 0
}

// -Dmcopt.own.frag.vGroupFailA / vGroupFailB (test only): frag_finish_g / frag_uocc_finish_g treated as impossible to make, so the
// vGroup preflight fails and every frame draws ungrouped from the ordinary finishes (mco_vgroup_fail_test).
private var vgFailA: Int32 = 0
private var vgFailB: Int32 = 0

@_cdecl("mco_vgroup_fail_test")
func mco_vgroup_fail_test(_ a: Int32, _ b: Int32) {
    vgFailA = a
    vgFailB = b
}

// vGroup's preflight at the cull: both grouped writers (phase A's frag_finish_g, phase B's frag_uocc_finish_g) must exist before a
// frame may group at all. A failure is sticky (no new compile attempt each frame): from then on every frame draws ungrouped from the
// ordinary finishes, logged once with the writer(s) missing.
private var ownVgWritersFailed: Int32 = 0  // (was a static local)

private func ownVgWriters(_ w: Own) -> Int32 {
    if ownVgWritersFailed != 0 { return 0 }
    if vgFailA == 0 { w.fragFinishG = ownLazyKernel(w, w.fragFinishG, "frag_finish_g") }
    let a = vgFailA == 0 && w.fragFinishG != nil
    if vgFailB == 0 { w.uoccFinishG = ownLazyKernel(w, w.uoccFinishG, "frag_uocc_finish_g") }
    let b = vgFailB == 0 && w.uoccFinishG != nil
    if a && b && w.quadIdxG != nil { return 1 }  // (and the grouped draws' index buffer, made at mco_new)
    ownVgWritersFailed = 1
    fputs("mcopt-own: vGroup drawn ungrouped: frag_finish_g \(a ? "made" : "unavailable"), frag_uocc_finish_g \(b ? "made" : "unavailable")\(vgFailA != 0 || vgFailB != 0 ? " (forced: vGroupFailA / vGroupFailB)" : "")\n", stderr)
    return 0
}

@_cdecl("mco_frag_cull")
func mco_frag_cull(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?, _ frame: UnsafeRawPointer?,
                   _ frameLength: Int32, _ fragFrameIn: UnsafeRawPointer?, _ fragLength: Int32,
                   _ sectionsPtr: UnsafeMutableRawPointer?, _ recsPtr: UnsafeMutableRawPointer?,
                   _ argsPtr: UnsafeMutableRawPointer?, _ listsPtr: UnsafeMutableRawPointer?,
                   _ maskPtr: UnsafeMutableRawPointer?, _ sectionCount: Int32, _ listCount: Int32, _ lanesIn: Int32,
                   _ vArgsPtr: UnsafeMutableRawPointer?, _ vListsPtr: UnsafeMutableRawPointer?,
                   _ sigPtr: UnsafeMutableRawPointer?, _ listCap: Int32) {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    let sections: MTLBuffer? = mcIdObj(sectionsPtr)
    let recs: MTLBuffer? = mcIdObj(recsPtr)
    let args: MTLBuffer? = mcIdObj(argsPtr)
    let lists: MTLBuffer? = mcIdObj(listsPtr)
    let mask: MTLBuffer? = mcIdObj(maskPtr)
    let vArgs: MTLBuffer? = mcIdObj(vArgsPtr)
    let vLists: MTLBuffer? = mcIdObj(vListsPtr)
    let sig: MTLBuffer? = mcIdObj(sigPtr)
    var lanes = lanesIn
    var fragFrame = fragFrameIn
    if lanes != 32 && lanes != 16 && lanes != 8 && lanes != 4 { lanes = 0 }
    // -Dmcopt.own.frag.vGroup (FragFrame flags bits 24-25): see ownVgPrepare (not with =verify's second set: frag_finish runs on it too)
    var ffb = [UInt8](repeating: 0, count: 128)
    w.vgFrameA = 0
    var vgReq: Int32 = 0  // (counted below: grouped or not)
    if fragLength >= 40 && fragLength <= 128 {
        let fl = ownRead32(fragFrame!, 12)
        vgReq = (fl & (7 << 24)) != 0 ? 1 : 0
    }
    var vgOk: Int32 = vArgs == nil && (vgReq == 0 || ownVgWriters(w) != 0) ? 1 : 0
    if vgOk != 0 && vgReq != 0 && w.uoccBArgs != nil {
        // (phase B's state and grouped-argument buffer made now too: if they can't be, phase A doesn't group either, so a frame never
        // draws A grouped and B ungrouped; mco_frag_uocc prepares B again for its own frame fields)
        var fb2 = [UInt8](repeating: 0, count: 128)
        var ff2 = fragFrame
        var bSlot: Int32 = -1
        vgOk = ownVgPrepare(w, w.uoccBArgs, &ff2, fragLength, listCap, 1, &fb2, &bSlot) != 0 && bSlot >= 0 ? 1 : 0
    }
    var vgSlot: Int32 = -1
    let vgSh = ownVgPrepare(w, args, &fragFrame, fragLength, listCap, vgOk, &ffb, &vgSlot)
    let cullName = lanes == 16 ? "frag_cull_s16" : lanes == 8 ? "frag_cull_s8" : lanes == 4 ? "frag_cull_s4" : "frag_cull_s"  // (one width a run)
    if lanes > 0 {
        w.fragCullR = ownLazyKernel(w, w.fragCullR, cullName)
        if w.fragCullR == nil {
            lanes = 0
        } else if vArgs != nil {
            w.fragSig = ownLazyKernel(w, w.fragSig, "frag_cull_sig")
            if w.fragSig == nil { lanes = 0 }
        }
    }
    opNewFrame(w)  // (-Dmcopt.own.gputime: the frag path's frame for the timed uocc encoders)
    mc_pre_end_encoders(enc)
    autoreleasepool {
        if w.fragClearN > 0 {
            // (newly allocated buffers zeroed first, in the same pre command buffer, before the cull or any later pass reads them)
            let b = mc_pre(enc).makeBlitCommandEncoder()!
            b.label = "own frag clear"
            for i in 0..<Int(w.fragClearN) {
                b.fill(buffer: w.fragClear[i]!, range: 0..<w.fragClear[i]!.length, value: 0)
            }
            b.endEncoding()
            w.fragClearN = 0
        }
        let c = mc_profiled_compute(enc, mc_pre(enc), .serial)  // (profiled while tracing)
        c.label = "own frag cull"
        c.setBytes(frame!, length: Int(frameLength), index: 0)
        c.setBytes(fragFrame!, length: Int(fragLength), index: 11)
        c.setBuffer(sections, offset: 0, index: 1)
        c.setBuffer(recs, offset: 0, index: 2)
        c.setBuffer(args, offset: 0, index: 3)
        c.setBuffer(lists, offset: 0, index: 4)
        c.setBuffer(mask, offset: 0, index: 5)
        if w.uoccVis != nil {
            c.setBuffer(w.uoccVis, offset: 0, index: 13)
            c.setBuffer(w.uoccT, offset: 0, index: 14)
            c.setBuffer(w.uoccBArgs, offset: 0, index: 15)
        }
        ownBindSolid(w, c)
        ownA1Bind(w, c)
        c.setBuffer(w.tieRing ?? sections, offset: 0, index: 30)  // (read only under FragFrame's F_TIE_CLOSE, which needs the ring)
        c.setComputePipelineState(w.fragReset)
        let resetThreads = max(Int(listCount), 32)  // (the stats, occlusion counters, unit test, facing tally, culling funnel)
        c.dispatchThreads(MTLSize(width: resetThreads, height: 1, depth: 1),
                          threadsPerThreadgroup: MTLSize(width: resetThreads, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        if lanes > 0 && vArgs == nil && sectionCount > 0 {
            c.setComputePipelineState(w.fragCullR!)
            c.dispatchThreads(MTLSize(width: Int(sectionCount) * Int(lanes), height: 1, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
        } else if sectionCount > 0 {
            c.setComputePipelineState(w.fragCull)
            c.dispatchThreads(MTLSize(width: Int(sectionCount), height: 1, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
        }
        // (vGroup / vArgsCopy: frag_finish_g and its grouped arguments, marked written once encoded; else the base's frag_finish)
        let vgEnc = vgSh != 0 && vgSlot >= 0 && w.fragFinishG != nil && w.vg[Int(vgSlot)].gArgs != nil
        if vgEnc {
            c.setComputePipelineState(w.fragFinishG!)
            c.setBuffer(w.vg[Int(vgSlot)].gArgs, offset: 0, index: 28)
        } else {
            c.setComputePipelineState(w.fragFinish)
        }
        c.dispatchThreads(MTLSize(width: Int(listCount), height: 1, depth: 1),
                          threadsPerThreadgroup: MTLSize(width: Int(listCount), height: 1, depth: 1))
        if vgEnc {
            w.vg[Int(vgSlot)].written = 1
            w.vgFrameA = 1
        }
        if vgReq != 0 { w.vgStat[vgEnc ? 0 : 1] += 1 }
        w.vgReqFrame = vgReq
        w.a1sGOut = nil
        if w.a1sOut != nil && w.a1sKernel != nil {
            // (-Dmcopt.own.tl.a1Split: one list's finished arguments as two draws, mco_tl_a1split_req)
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(w.a1sKernel!)
            c.setBuffer(w.a1sOut, offset: 0, index: 29)
            w.a1sParams.withUnsafeBytes { c.setBytes($0.baseAddress!, length: 16, index: 28) }
            c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
            // (vGroup: the same split of frag_finish_g's GROUPED arguments of the list into a buffer of ours, so the two halves are ranges of
            // whole groups (the tail's sentinel units in the last group, the second half); mco_draw draws them grouped, as the unsplit list
            // would be. tl.a1Split's own buffer keeps the plain halves: the draw falls back to them if the grouped pipeline can't be made)
            var vgSplit = vgSh > 0 && vgSlot >= 0 && w.vg[Int(vgSlot)].written != 0 && Int32(bitPattern: w.a1sParams[0]) < w.vg[Int(vgSlot)].lists
            let gc: UInt32 = vgSplit ? ownVgClass(w, vgSlot, Int32(bitPattern: w.a1sParams[0])) : 0
            if vgSplit && (gc == 0 || gc > 64 || (gc << UInt32(bitPattern: vgSh)) > 256) { vgSplit = false }
            var gb: MTLBuffer? = nil
            if vgSplit {
                var k = -1
                for i in 0..<4 {
                    if k < 0 && w.a1sGKey[i] == Unmanaged.passUnretained(w.a1sOut! as AnyObject).toOpaque() { k = i }
                }
                for i in 0..<4 {
                    if k < 0 && w.a1sGKey[i] == nil { k = i }
                }
                if k < 0 {
                    k = 3  // (more than 4 split buffers seen: the last slot reused)
                    w.a1sGBufs[3] = nil
                }
                w.a1sGKey[k] = Unmanaged.passUnretained(w.a1sOut! as AnyObject).toOpaque()
                if w.a1sGBufs[k] == nil {
                    w.a1sGBufs[k] = w.ctx.device.makeBuffer(length: 64, options: .storageModePrivate)
                }
                gb = w.a1sGBufs[k]
            }
            if let gb {
                c.memoryBarrier(scope: .buffers)
                c.setBuffer(w.vg[Int(vgSlot)].gArgs, offset: 0, index: 3)
                c.setBuffer(gb, offset: 0, index: 29)
                c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
                c.setBuffer(args, offset: 0, index: 3)
                w.a1sGOut = Unmanaged.passUnretained(w.a1sOut! as AnyObject).toOpaque()
                w.a1sGBuf = gb
                w.a1sGClass = gc
                w.a1sGSh = UInt32(bitPattern: vgSh)
            }
            w.a1sWritten = 1
        }
        w.a1sOut = nil
        if lanes > 0 && vArgs != nil && sectionCount > 0 {
            // =verify: the record cull into the second set, then both sets' signatures
            c.memoryBarrier(scope: .buffers)
            c.setBuffer(vArgs, offset: 0, index: 3)
            c.setBuffer(vLists, offset: 0, index: 4)
            c.setComputePipelineState(w.fragReset)
            c.dispatchThreads(MTLSize(width: resetThreads, height: 1, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: resetThreads, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(w.fragCullR!)
            c.dispatchThreads(MTLSize(width: Int(sectionCount) * Int(lanes), height: 1, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(w.fragFinish)
            c.dispatchThreads(MTLSize(width: Int(listCount), height: 1, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: Int(listCount), height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(w.fragSig!)
            c.setBuffer(sig, offset: 0, index: 16)
            let total = Int(listCount) * Int(listCap)
            for set in 0..<2 {
                var set32 = UInt32(set)
                c.setBuffer(set == 0 ? args : vArgs, offset: 0, index: 3)
                c.setBuffer(set == 0 ? lists : vLists, offset: 0, index: 4)
                c.setBytes(&set32, length: 4, index: 17)
                c.dispatchThreads(MTLSize(width: total, height: 1, depth: 1),
                                  threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }
            c.setBuffer(args, offset: 0, index: 3)
            c.setBuffer(lists, offset: 0, index: 4)
        }
        if w.faceOn != 0 && w.faceArena != nil {
            if w.fragFace == nil {
                let fn = w.library.makeFunction(name: "frag_face_stats")
                w.fragFace = fn.flatMap { try? w.ctx.device.makeComputePipelineState(function: $0) }
                if w.fragFace == nil { w.faceOn = 0 }  // (stats only: off rather than failing the frame)
            }
            if let fragFace = w.fragFace {
                // every list's units, a threadgroup each (the lists' mesh dispatches {units, 1, 1} that frag_finish wrote)
                c.memoryBarrier(scope: .buffers)
                c.setComputePipelineState(fragFace)
                var compact: UInt32 = w.compact != 0 ? 1 : 0
                c.setBytes(&compact, length: 4, index: 8)
                c.setBuffer(w.faceArena, offset: 0, index: 15)
                for id in 0..<Int(listCount) {
                    var lid = UInt32(id)
                    c.setBytes(&lid, length: 4, index: 7)
                    c.dispatchThreadgroups(indirectBuffer: args!,
                                           indirectBufferOffset: (Int(listCount) * 5 + id * 3) * 4,
                                           threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                }
            }
        }
        c.endEncoding()
    }
}

// The facing tally (-Dmcopt.own.frag.facestats): on, and the arena the tally reads quads from (this frame's).
@_cdecl("mco_frag_face")
func mco_frag_face(_ wPtr: UnsafeMutableRawPointer?, _ arenaPtr: UnsafeMutableRawPointer?, _ on: Int32) {
    let w: Own = mcObj(wPtr)!
    w.faceArena = mcIdObj(arenaPtr)
    w.faceOn = on
}

// The depth pyramid of the open pass's depth into w.hiz (recreated for its size), on compute encoder c; fills the frame's
// screen and pyramid fields (bytes 96-115, as OccFrame and QuadFrame lay them out) in frame.
// mco_hiz_tiled is a real C global (McMetalShims.c, 0 in the image),
// set from Java (-Dmcopt.own.hizTile) before the first pyramid --
// possibly before any Swift in this library runs, which is exactly
// what a lazily-initialised Swift global would clobber. Swift goes
// through the C accessors; see mco_a1_sh above.
@_silgen_name("mcmetal_mco_hiz_tiled_get")
private func mcmetal_mco_hiz_tiled_get() -> Int32
@_silgen_name("mcmetal_mco_hiz_tiled_set")
private func mcmetal_mco_hiz_tiled_set(_ value: Int32)
var mco_hiz_tiled: Int32 {
    get { mcmetal_mco_hiz_tiled_get() }
    set { mcmetal_mco_hiz_tiled_set(newValue) }
}
private var mco_hiz_top: Int32 = 0  // -Dmcopt.own.hizTop: the tiled pyramid's levels from the first <= 32 x 32 up in one dispatch (own_hiz_top)
private var mco_hiz_gather: Int32 = 0  // -Dmcopt.own.hizGather: own_hiz_tile_g (mip 0 by depth gathers)
private var mco_uocc_debug: Int32 = 0  // -Dmcopt.own.frag.uoccDebug (measurement): FragTest.debug
private var mco_uocc_fast: Int32 = 0  // -Dmcopt.own.frag.testFast: uocc's unit test as frag_uocc_test_f (not with the hull test)
private var mco_uocc_box: Int32 = 0  // -Dmcopt.own.frag.testBox (with testFast): frag_uocc_test_fb
private var mco_uocc_gather: Int32 = 0  // -Dmcopt.own.frag.testGather (with testFast): frag_uocc_test_fg, given the pyramid's level views
private var mco_uocc_enc: Int32 = 0  // -Dmcopt.own.frag.uoccEnc (measurement): uocc's pyramid, test and finish each in a compute encoder of its own
private var mco_hiz_skip: Int32 = 0  // (uocc only, set around its ownPyramid call) the tiled pyramid built from level k up (own_hiz_tile_gs)

@_cdecl("mco_set_hiz_tiled")
func mco_set_hiz_tiled(_ on: Int32) {
    mco_hiz_tiled = on & 1
    mco_hiz_top = (on >> 1) & 1
    mco_hiz_gather = (on >> 2) & 1
    mco_uocc_debug = (on >> 8) & 255
    mco_uocc_enc = (on >> 16) & 1
    mco_uocc_fast = (on >> 17) & 1
    mco_uocc_box = (on >> 18) & 1
    mco_uocc_gather = (on >> 19) & 1
}

// (uoccEnc) the open compute encoder ended and a new one on the same command buffer, labelled: timed into op slot (-Dmcopt.own.gputime),
// else profiled like a pass
private func ownNextCompute(_ enc: Enc, _ cIn: MTLComputeCommandEncoder, _ label: String, _ slot: Int32) -> MTLComputeCommandEncoder {
    cIn.endEncoding()
    let c = opOn == 1 && opBuf[0] != nil ? opCompute(mc_frame_cmd(enc), slot, .concurrent)
        : mc_profiled_compute(enc, mc_frame_cmd(enc), .concurrent)
    c.label = label
    return c
}

private func ownPyramid(_ w: Own, _ enc: Enc, _ c: MTLComputeCommandEncoder, _ depth: MTLTexture, _ frame: inout [UInt8]) {
    _ = enc  // (unused, as in the original)
    let dw = Int32(depth.width)
    let dh = Int32(depth.height)
    // mip 0 at a power-of-two scale keeping it about 480+ texels wide (2-4 at 1080p, 8 at 5K): the pyramid's build reads the full
    // depth once and writes little; a coarser mip 0 only makes tests more conservative
    var scale: UInt32 = 2
    while dw / Int32(scale * 2) >= 960 { scale *= 2 }  // (scale 4 at 1080p measured slower: 16 reads a thread, fewer threads)
    if mco_hiz_tiled != 0 { scale = 2 }
    var hw = (dw + Int32(scale) - 1) / Int32(scale)
    var hh = (dh + Int32(scale) - 1) / Int32(scale)
    var skip: Int32 = 0
    if mco_hiz_tiled != 0 && mco_hiz_skip > 0 {
        w.hizTileGS = ownLazyKernel(w, w.hizTileGS, "own_hiz_tile_gs")
        if w.hizTileGS != nil { skip = mco_hiz_skip }
    }
    if mco_hiz_tiled != 0 {
        let pad = Int32(32) << skip  // padded: every level of the first five built halves exactly (from level skip up)
        hw = (hw + pad - 1) / pad * pad
        hh = (hh + pad - 1) / pad * pad
    }
    if w.hiz == nil || w.hizWidth != hw || w.hizHeight != hh {
        var mips: Int32 = 1
        while (hw >> mips) > 0 || (hh >> mips) > 0 { mips += 1 }
        if mips > 16 { mips = 16 }
        autoreleasepool {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: Int(hw), height: Int(hh), mipmapped: true)
            d.mipmapLevelCount = Int(mips)
            d.usage = [.shaderRead, .shaderWrite, .pixelFormatView]
            d.storageMode = .private
            w.hiz = w.ctx.device.makeTexture(descriptor: d)
            for i in 0..<16 { w.hizViews[i] = nil }
            for i in 0..<Int(mips) {
                w.hizViews[i] = w.hiz?.makeTextureView(pixelFormat: .r32Float, textureType: .type2D, levels: i..<(i + 1), slices: 0..<1)
            }
        }
        w.hizWidth = hw
        w.hizHeight = hh
        w.hizMips = mips
    }
    let sizes: [UInt32] = [UInt32(bitPattern: dw), UInt32(bitPattern: dh), UInt32(bitPattern: hw), UInt32(bitPattern: hh),
                           UInt32(bitPattern: w.hizMips)]
    for i in 0..<5 { ownWrite32(&frame, 96 + i * 4, sizes[i]) }
    ownWrite32(&frame, 136, scale)  // QuadFrame.hizScale
    if skip > 0 && w.hizMips < skip + 5 { skip = 0 }  // (too small a pyramid to start up there: the usual build)
    if mco_hiz_tiled != 0 && skip > 0 {
        // (levels below skip are left unwritten: the uocc tests read level skip or coarser, FragTest.minLevel)
        var k = UInt32(bitPattern: skip)
        c.setComputePipelineState(w.hizTileGS!)
        c.setTexture(depth, index: 0)
        for i in 0..<5 { c.setTexture(w.hizViews[Int(skip) + i], index: 1 + i) }
        c.setBytes(&k, length: 4, index: 0)
        c.dispatchThreadgroups(MTLSize(width: Int(hw >> skip) / 16, height: Int(hh >> skip) / 16, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        c.setComputePipelineState(w.hizPad)
        var i = Int(skip) + 5
        while i < Int(w.hizMips) {
            let mw = max(1, Int(hw) >> i)
            let mh = max(1, Int(hh) >> i)
            if mco_hiz_top != 0 && w.hizTop != nil && mw <= 32 && mh <= 32 { break }
            c.memoryBarrier(scope: .textures)
            c.setTexture(w.hizViews[i - 1], index: 0)
            c.setTexture(w.hizViews[i], index: 1)
            c.dispatchThreads(MTLSize(width: mw, height: mh, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            i += 1
        }
        if i < Int(w.hizMips) {
            var levels = UInt32(min(11, Int(w.hizMips) - i))
            c.memoryBarrier(scope: .textures)
            c.setComputePipelineState(w.hizTop)
            c.setTexture(w.hizViews[i - 1], index: 0)
            for q in 0..<Int(levels) { c.setTexture(w.hizViews[i + q], index: 1 + q) }
            c.setBytes(&levels, length: 4, index: 0)
            c.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 32, height: 32, depth: 1))
        }
        mco_hiz_skip = -skip  // (tells the caller the level it got: -k, 0 if none)
        return
    }
    if mco_hiz_tiled != 0 && w.hizMips >= 5 {
        c.setComputePipelineState(mco_hiz_gather != 0 && w.hizTileG != nil ? w.hizTileG! : w.hizTile)
        c.setTexture(depth, index: 0)
        for i in 0..<5 { c.setTexture(w.hizViews[i], index: 1 + i) }
        c.dispatchThreadgroups(MTLSize(width: Int(hw) / 16, height: Int(hh) / 16, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        c.setComputePipelineState(w.hizPad)
        var i = 5
        while i < Int(w.hizMips) {
            let mw = max(1, Int(hw) >> i)
            let mh = max(1, Int(hh) >> i)
            if mco_hiz_top != 0 && w.hizTop != nil && mw <= 32 && mh <= 32 { break }  // (the rest in one threadgroup below)
            c.memoryBarrier(scope: .textures)
            c.setTexture(w.hizViews[i - 1], index: 0)
            c.setTexture(w.hizViews[i], index: 1)
            c.dispatchThreads(MTLSize(width: mw, height: mh, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            i += 1
        }
        if i < Int(w.hizMips) {
            var levels = UInt32(min(11, Int(w.hizMips) - i))
            c.memoryBarrier(scope: .textures)
            c.setComputePipelineState(w.hizTop)
            c.setTexture(w.hizViews[i - 1], index: 0)
            for k in 0..<Int(levels) { c.setTexture(w.hizViews[i + k], index: 1 + k) }
            c.setBytes(&levels, length: 4, index: 0)
            c.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: 32, height: 32, depth: 1))
        }
        return
    }
    c.setComputePipelineState(w.hiz0)
    c.setBytes(&scale, length: 4, index: 2)
    c.setTexture(depth, index: 0)
    c.setTexture(w.hizViews[0], index: 1)
    c.dispatchThreads(MTLSize(width: Int(hw), height: Int(hh), depth: 1),
                      threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    c.setComputePipelineState(w.hizn)
    for i in stride(from: 1, to: Int(w.hizMips), by: 1) {
        c.memoryBarrier(scope: .textures)
        c.setTexture(w.hizViews[i - 1], index: 0)
        c.setTexture(w.hizViews[i], index: 1)
        let mw = max(1, Int(hw) >> i)
        let mh = max(1, Int(hh) >> i)
        c.dispatchThreads(MTLSize(width: mw, height: mh, depth: 1),
                          threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    }
}

// The frag occlusion (-Dmcopt.own.frag.occ) between its phases: split the open pass once, build the pyramid of its depth (ownPyramid,
// tiled with -Dmcopt.own.hizTile), reopen; the phase B draws read it (ownBindOcc). 1 done; 0 no pass or depth to split (phase B then
// tests nothing: everything that passes the clip and facing tests is visible, so the picture stays whole).
@_cdecl("mco_frag_occ")
func mco_frag_occ(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?) -> Int32 {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    w.fragOcc[4] = 0
    if enc.render == nil || enc.depth == nil { return 0 }
    var qf = [UInt8](repeating: 0, count: 128)
    let depth = enc.depth!
    let c = mc_render_suspend(enc)
    c.label = "own frag occlusion"
    ownPyramid(w, enc, c, depth, &qf)
    for i in 0..<5 { w.fragOcc[i] = ownRead32(qf, 96 + i * 4) }  // {screen, hiz0, mips}
    mc_render_resume(enc, c)
    return 1
}

// rpyr: uocc's pyramid with its mip 0 drawn by a render pass from depth (own_pyr_vs / own_pyr_fs) on command buffer cb; the levels above
// it are left to the caller (compute, from mip 0). sizes: {screen, hiz0, mips}. 0 if the pipeline can't be made (err set).
private func ownPyramidRP(_ w: Own, _ cb: MTLCommandBuffer, _ depth: MTLTexture, _ sizes: inout [UInt32],
                  _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> Int32 {
    let dw = Int32(depth.width)
    let dh = Int32(depth.height)
    let hw = ((dw + 1) / 2 + 31) / 32 * 32
    let hh = ((dh + 1) / 2 + 31) / 32 * 32
    let ok: Bool = autoreleasepool {
        if w.rpPso == nil {
            var e: Error? = nil
            let pd = MTLRenderPipelineDescriptor()
            pd.label = "own frag pyramid base"
            pd.vertexFunction = w.library.makeFunction(name: "own_pyr_vs")
            pd.fragmentFunction = w.library.makeFunction(name: "own_pyr_fs")
            pd.colorAttachments[0].pixelFormat = .r32Float
            if pd.vertexFunction != nil && pd.fragmentFunction != nil {
                do {
                    w.rpPso = try w.ctx.device.makeRenderPipelineState(descriptor: pd)
                } catch {
                    e = error
                    w.rpPso = nil
                }
            } else {
                w.rpPso = nil
            }
            if w.rpPso == nil {
                ownErr(e, "own_pyr", err, errCap)
                return false
            }
        }
        if w.rpHiz == nil || w.rpW != hw || w.rpH != hh {
            var mips: Int32 = 1
            while (hw >> mips) > 0 || (hh >> mips) > 0 { mips += 1 }
            if mips > 16 { mips = 16 }
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: Int(hw), height: Int(hh), mipmapped: true)
            d.mipmapLevelCount = Int(mips)
            d.usage = [.shaderRead, .shaderWrite, .renderTarget, .pixelFormatView]
            d.storageMode = .private
            w.rpHiz = w.ctx.device.makeTexture(descriptor: d)
            for i in 0..<16 { w.rpViews[i] = nil }
            for i in 0..<Int(mips) {
                w.rpViews[i] = w.rpHiz?.makeTextureView(pixelFormat: .r32Float, textureType: .type2D, levels: i..<(i + 1), slices: 0..<1)
            }
            w.rpW = hw
            w.rpH = hh
            w.rpMips = mips
        }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = w.rpViews[0]
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        let r = cb.makeRenderCommandEncoder(descriptor: rp)!
        r.label = "own frag pyramid base"
        r.setRenderPipelineState(w.rpPso!)
        r.setFragmentTexture(depth, index: 0)
        r.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        r.endEncoding()
        return true
    }
    if !ok { return 0 }
    sizes[0] = UInt32(bitPattern: dw)
    sizes[1] = UInt32(bitPattern: dh)
    sizes[2] = UInt32(bitPattern: hw)
    sizes[3] = UInt32(bitPattern: hh)
    sizes[4] = UInt32(bitPattern: w.rpMips)
    return 1
}

// The frag path's unit occlusion buffers (-Dmcopt.own.frag.uocc): occVis (a uint per unit record), tList (uint2 per tested unit), phase B's
// draw arguments and lists (the same layout as OwnFrag's). nil turns the binding off.
@_cdecl("mco_frag_uocc_buffers")
func mco_frag_uocc_buffers(_ wPtr: UnsafeMutableRawPointer?, _ occVisPtr: UnsafeMutableRawPointer?,
                           _ tListPtr: UnsafeMutableRawPointer?, _ bArgsPtr: UnsafeMutableRawPointer?,
                           _ listsBPtr: UnsafeMutableRawPointer?) {
    let w: Own = mcObj(wPtr)!
    w.uoccVis = mcIdObj(occVisPtr)
    w.uoccT = mcIdObj(tListPtr)
    w.uoccBArgs = mcIdObj(bArgsPtr)
    w.uoccListsB = mcIdObj(listsBPtr)
}

// -Dmcopt.own.frag.tieClose: the record rings of the tie components (a uint per record, OwnTerrain), nil: none.
@_cdecl("mco_frag_tie_ring")
func mco_frag_tie_ring(_ wPtr: UnsafeMutableRawPointer?, _ ringPtr: UnsafeMutableRawPointer?) {
    let w: Own = mcObj(wPtr)!
    w.tieRing = mcIdObj(ringPtr)
}

// A buffer to zero (a blit fill) at the start of the next mco_frag_cull, before anything reads it (OwnFrag: each new occVis).
@_cdecl("mco_frag_clear")
func mco_frag_clear(_ wPtr: UnsafeMutableRawPointer?, _ bufPtr: UnsafeMutableRawPointer?) {
    let w: Own = mcObj(wPtr)!
    let buf: MTLBuffer? = mcIdObj(bufPtr)
    if buf != nil && w.fragClearN < 8 {
        w.fragClear[Int(w.fragClearN)] = buf
        w.fragClearN += 1
    }
}

// -Dmcopt.own.frag.tieCloseVerify: on, and this frame's phase A lists (OwnFrag's), for the check after the unit test.
@_cdecl("mco_frag_tie_verify")
func mco_frag_tie_verify(_ wPtr: UnsafeMutableRawPointer?, _ listsPtr: UnsafeMutableRawPointer?, _ on: Int32) {
    let w: Own = mcObj(wPtr)!
    w.tieLists = mcIdObj(listsPtr)
    w.tieVerify = on
}

// The unit occlusion between its phases: split the open pass once, the tiled pyramid of its depth, every tested unit's box against it
// (terrain.metal frag_uocc_test: next frame's phase A by frame number, this frame's phase B lists), reopen. cullFrame / fragFrame: the
// frame's CullFrame and FragFrame; clip: 16 floats (FragTest.clip); lists: the list count (the T count and dispatch follow its
// arguments). 1 split, 0 no render pass, -1 err set.
@_cdecl("mco_frag_uocc")
func mco_frag_uocc(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?, _ cullFrame: UnsafeRawPointer?,
                   _ cullLength: Int32, _ fragFrameIn: UnsafeRawPointer?, _ fragLength: Int32,
                   _ clip: UnsafePointer<Float>?, _ sectionsPtr: UnsafeMutableRawPointer?,
                   _ recsPtr: UnsafeMutableRawPointer?, _ argsPtr: UnsafeMutableRawPointer?, _ lists: Int32,
                   _ fine: Int32, _ err: UnsafeMutablePointer<CChar>?, _ errCap: Int32) -> Int32 {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    let sections: MTLBuffer? = mcIdObj(sectionsPtr)
    let recs: MTLBuffer? = mcIdObj(recsPtr)
    let args: MTLBuffer? = mcIdObj(argsPtr)
    var fragFrame = fragFrameIn
    if enc.render == nil { return 0 }
    // (-Dmcopt.own.frag.vGroup: phase B's class draws grouped as phase A's, frag_uocc_finish writing their arguments)
    var ffb = [UInt8](repeating: 0, count: 128)
    var vgSlot: Int32 = -1
    var vgSh: Int32 = 0
    if w.uoccBArgs != nil && cullLength >= 124 {
        let cap = ownRead32(cullFrame!, 120)
        // (only in a frame whose phase A grouping was encoded, and with phase B's writer made: else B ungrouped like A)
        vgSh = ownVgPrepare(w, w.uoccBArgs, &fragFrame, fragLength, Int32(bitPattern: cap),
                            w.vgFrameA != 0 && vgFailB == 0 && w.uoccFinishG != nil ? 1 : 0, &ffb, &vgSlot)
    }
    if w.uoccTest == nil {
        let ok: Bool = autoreleasepool {
            var e: Error? = nil
            let t = w.library.makeFunction(name: "frag_uocc_test")
            let f = w.library.makeFunction(name: "frag_uocc_finish")
            if let t {
                do { w.uoccTest = try w.ctx.device.makeComputePipelineState(function: t) } catch { e = error; w.uoccTest = nil }
            } else {
                w.uoccTest = nil
            }
            if let f {
                do { w.uoccFinish = try w.ctx.device.makeComputePipelineState(function: f) } catch { e = error; w.uoccFinish = nil }
            } else {
                w.uoccFinish = nil
            }
            if w.uoccTest == nil || w.uoccFinish == nil {
                ownErr(e, "frag_uocc", err, errCap)
                return false
            }
            return true
        }
        if !ok { return -1 }
    }
    var qf = [UInt8](repeating: 0, count: 256)  // (ownPyramid writes the QuadFrame layout's pyramid fields, up to byte 140)
    var ft = [UInt32](repeating: 0, count: 28)  // FragTest: clip (16 floats), screen, hiz0, mips, fine, hull, debug, minLevel, (pad to the struct's 112 bytes)
    // (-Dmcopt.own.frag.pyrSkip: bits 13-14 the pyramid's first level, fixed; pyrAuto: bit 15, the level grows while the next one up
    // stays >= bits 16-23 x 64 texels wide)
    var pyrK = (fine >> 13) & 3
    if ((fine >> 15) & 1) != 0 {
        let target = ((fine >> 16) & 255) * 64
        pyrK = 0
        if let depth0 = enc.depth, target > 0 {
            while pyrK < 2 && (Int32(depth0.width) >> (pyrK + 2)) >= target { pyrK += 1 }
        }
    }
    ft.withUnsafeMutableBytes { memcpy($0.baseAddress!, clip, 64) }
    let depth = enc.depth
    var c = mc_render_suspend(enc)
    c.label = "own frag unit occlusion"
    // (-Dmcopt.own.gputime: the split's compute timed, in one encoder (slot 9) or with uoccEnc its pyramid's (6), test's and finish's)
    if opOn == 1 && opBuf[0] != nil && ((fine >> 12) & 1) == 0 {
        c = ownNextCompute(enc, c, mco_uocc_enc != 0 ? "own frag uocc pyramid" : "own frag unit occlusion",
                           mco_uocc_enc != 0 ? 6 : 9)
    }
    let noPyr = (fine >> 9) & 1  // (diagnostic only, not exact: the previous frame's pyramid, no read of this frame's depth)
    let rPyr = (fine >> 10) & 1  // (-Dmcopt.own.frag.rpyr: mip 0 by a render pass, then the levels above by compute)
    // (-Dmcopt.own.frag.testLate: the split in two calls. 2048: the pyramid only, in an encoder of its own; the render encoder
    // reopened after it (phase A's later part) then waits only for the pyramid's read of the depth. 4096: the test only, against
    // the pyramid the 2048 call built this frame, in an encoder after that render work: it runs under its fragment work.)
    let pyrOnly = (fine >> 11) & 1
    let testOnly = (fine >> 12) & 1
    if pyrOnly != 0 { c.label = "own frag pyramid" }
    var hizTex = w.hiz
    if let depth, testOnly != 0 {
        if w.hiz == nil {
            for i in 16..<21 { ft[i] = 0 }  // (no pyramid: every unit visible)
        } else {
            for i in 0..<5 { ft[16 + i] = w.uoccLastPyr[i] }
        }
        ft[24] = w.hiz != nil ? w.uoccLastK : 0
        ft[21] = UInt32(bitPattern: max(0, fine & 255))
        ft[22] = UInt32(bitPattern: (fine >> 8) & 1)
    } else if let depth, rPyr != 0 {
        c.endEncoding()
        let cb = mc_frame_cmd(enc)  // (the level pass is already ended: nothing else is open)
        var sizes: [UInt32] = [0, 0, 0, 0, 0]
        if ownPyramidRP(w, cb, depth, &sizes, err, errCap) == 0 {
            mc_render_resume(enc, mc_profiled_compute(enc, cb, .concurrent))
            return -1
        }
        c = mc_profiled_compute(enc, cb, .concurrent)
        c.label = "own frag unit occlusion"
        c.setComputePipelineState(w.hizPad)
        for i in stride(from: 1, to: Int(w.rpMips), by: 1) {
            if i > 1 { c.memoryBarrier(scope: .textures) }
            c.setTexture(w.rpViews[i - 1], index: 0)
            c.setTexture(w.rpViews[i], index: 1)
            let mw = max(1, Int(w.rpW) >> i)
            let mh = max(1, Int(w.rpH) >> i)
            c.dispatchThreads(MTLSize(width: mw, height: mh, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        }
        for i in 0..<5 { ft[16 + i] = sizes[i] }
        ft[21] = UInt32(bitPattern: max(0, fine & 255))
        ft[22] = UInt32(bitPattern: (fine >> 8) & 1)
        hizTex = w.rpHiz
        c.memoryBarrier(scope: [.textures, .buffers])
    } else if depth != nil && noPyr != 0 && w.hiz != nil {
        for i in 0..<5 { ft[16 + i] = w.uoccLastPyr[i] }
        ft[24] = w.uoccLastK
        ft[21] = UInt32(bitPattern: max(0, fine & 255))
        ft[22] = UInt32(bitPattern: (fine >> 8) & 1)
    } else if let depth {
        let tiled = mco_hiz_tiled
        mco_hiz_tiled = 1  // (the tile-local pyramid, whatever the per-quad path uses)
        mco_hiz_skip = pyrK
        ownPyramid(w, enc, c, depth, &qf)
        // (ownPyramid recreates w.hiz when the pyramid's size changes: a resize, or frag.pyrSkip switched in-run; the texture read
        // before the build would be the released one)
        hizTex = w.hiz
        let k: UInt32 = mco_hiz_skip < 0 ? UInt32(bitPattern: -mco_hiz_skip) : 0  // (the level it started at)
        mco_hiz_skip = 0
        mco_hiz_tiled = tiled
        for i in 0..<5 { ft[16 + i] = ownRead32(qf, 96 + i * 4) }  // {screen, hiz0, mips}
        for i in 0..<5 { w.uoccLastPyr[i] = ownRead32(qf, 96 + i * 4) }
        ft[24] = k  // FragTest.minLevel
        w.uoccLastK = k
        ft[21] = UInt32(bitPattern: max(0, fine & 255))  // FragTest.fine
        ft[22] = UInt32(bitPattern: (fine >> 8) & 1)  // FragTest.hull
        c.memoryBarrier(scope: [.textures, .buffers])
    }
    if pyrOnly != 0 {
        mc_render_resume(enc, c)
        return 1
    }
    ft[23] = UInt32(bitPattern: mco_uocc_debug)  // FragTest.debug (measurement)
    if mco_uocc_enc != 0 && testOnly == 0 { c = ownNextCompute(enc, c, "own frag uocc test", 7) }
    var test = w.uoccTest
    if mco_uocc_fast != 0 && ft[22] == 0 {
        let gather = mco_uocc_gather != 0 && depth != nil && ownSame(hizTex, w.hiz) && w.hiz != nil && w.hizMips <= 12
        if gather {
            w.uoccTestFG = ownLazyKernel(w, w.uoccTestFG, "frag_uocc_test_fg")
            test = w.uoccTestFG
        } else if mco_uocc_box != 0 {
            w.uoccTestFB = ownLazyKernel(w, w.uoccTestFB, "frag_uocc_test_fb")
            test = w.uoccTestFB
        } else {
            w.uoccTestF = ownLazyKernel(w, w.uoccTestF, "frag_uocc_test_f")
            test = w.uoccTestF
        }
        if gather && test != nil {
            for k in 0..<Int(w.hizMips) { c.setTexture(w.hizViews[k], index: 1 + k) }
        }
        if test == nil {
            if let err, errCap > 0 { _ = "frag_uocc_test_f: no pipeline".withCString { strlcpy(err, $0, Int(errCap)) } }
            mc_render_resume(enc, c)
            return -1
        }
    }
    c.setComputePipelineState(test!)
    c.setBytes(cullFrame!, length: Int(cullLength), index: 0)
    c.setBytes(fragFrame!, length: Int(fragLength), index: 11)
    ft.withUnsafeBytes { c.setBytes($0.baseAddress!, length: 28 * 4, index: 17) }
    c.setBuffer(sections, offset: 0, index: 1)
    c.setBuffer(recs, offset: 0, index: 2)
    c.setBuffer(args, offset: 0, index: 3)
    c.setBuffer(w.uoccVis, offset: 0, index: 13)
    c.setBuffer(w.uoccT, offset: 0, index: 14)
    c.setBuffer(w.uoccBArgs, offset: 0, index: 15)
    c.setBuffer(w.uoccListsB, offset: 0, index: 16)
    c.setTexture(depth != nil ? hizTex : nil, index: 0)
    c.dispatchThreadgroups(indirectBuffer: args!, indirectBufferOffset: (Int(lists) * 8 + 19) * 4,
                           threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
    if mco_uocc_enc != 0 {
        c = ownNextCompute(enc, c, "own frag uocc finish", 8)
    } else {
        c.memoryBarrier(scope: .buffers)
    }
    // (vGroup / vArgsCopy: frag_uocc_finish_g and phase B's grouped arguments; else the base's frag_uocc_finish)
    let vgEnc = vgSh != 0 && vgSlot >= 0 && w.uoccFinishG != nil && w.vg[Int(vgSlot)].gArgs != nil
    if vgEnc {
        c.setComputePipelineState(w.uoccFinishG!)
        if mco_uocc_enc != 0 {
            // (a new encoder: the finish's inputs again)
            c.setBytes(cullFrame!, length: Int(cullLength), index: 0)
            c.setBytes(fragFrame!, length: Int(fragLength), index: 11)
            c.setBuffer(w.uoccBArgs, offset: 0, index: 15)
        }
        c.setBuffer(w.uoccListsB, offset: 0, index: 16)
        c.setBuffer(w.vg[Int(vgSlot)].gArgs, offset: 0, index: 28)
    } else {
        c.setComputePipelineState(w.uoccFinish!)
    }
    c.dispatchThreads(MTLSize(width: Int(lists), height: 1, depth: 1),
                      threadsPerThreadgroup: MTLSize(width: Int(lists), height: 1, depth: 1))
    if vgEnc { w.vg[Int(vgSlot)].written = 1 }  // (phase B's grouped arguments encoded this frame: its draws may read them)
    if w.tieVerify != 0 && w.tieLists != nil && cullLength >= 124 {
        // (tieCloseVerify: phase A's submitted lists stamp their records, then each B entry is checked against them; terrain.metal)
        w.tieVerifyA = ownLazyKernel(w, w.tieVerifyA, "frag_tie_verify_a")
        w.tieVerifyB = ownLazyKernel(w, w.tieVerifyB, "frag_tie_verify_b")
        let va = w.tieVerifyA
        let vb = w.tieVerifyB
        let listCap = ownRead32(cullFrame!, 120)
        if let va, let vb, listCap > 0 {
            let total = Int(lists) * Int(listCap)
            c.memoryBarrier(scope: .buffers)
            c.setBuffer(w.tieLists, offset: 0, index: 4)
            c.setComputePipelineState(va)
            c.dispatchThreads(MTLSize(width: total, height: 1, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(vb)
            c.dispatchThreads(MTLSize(width: total, height: 1, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }
    }
    if w.oracleTest != nil && w.uoccVis != nil {
        // the visibility oracle (a sample frame): this frame's unit-test verdicts, kept for the CPU
        if w.oracleCopy == nil {
            let fn = w.library.makeFunction(name: "own_oracle_copy")
            w.oracleCopy = fn.flatMap { try? w.ctx.device.makeComputePipelineState(function: $0) }
        }
        if let oracleCopy = w.oracleCopy {
            var n = UInt32(min(w.uoccVis!.length, w.oracleTest!.length) / 4)
            c.memoryBarrier(scope: .buffers)
            c.setComputePipelineState(oracleCopy)
            c.setBuffer(w.uoccVis, offset: 0, index: 0)
            c.setBuffer(w.oracleTest, offset: 0, index: 1)
            c.setBytes(&n, length: 4, index: 2)
            c.dispatchThreads(MTLSize(width: Int(n), height: 1, depth: 1),
                              threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        }
        w.oracleTest = nil
    }
    mc_render_resume(enc, c)
    return 1
}

// The frag occlusion's buffers: masks (a uint per unit record, read in phase A and rewritten in phase B), the emitted-quad counters
// (4 uints at statsOffset in stats, counted when on).
@_cdecl("mco_frag_masks")
func mco_frag_masks(_ wPtr: UnsafeMutableRawPointer?, _ masksPtr: UnsafeMutableRawPointer?,
                    _ statsPtr: UnsafeMutableRawPointer?, _ statsOffset: Int64, _ on: Int32) {
    let w: Own = mcObj(wPtr)!
    w.fragMasks = mcIdObj(masksPtr)
    w.fragStats = mcIdObj(statsPtr)
    w.fragStatsOffset = UInt64(bitPattern: statsOffset)
    w.fragStatsOn = on
}

// The per-quad path's phase A, in the pre command buffer after mco_cull (run with occ = 2, which lists every unit it passes in
// T): clear this frame's quad visibility, size the quad threads, list last frame's visible quads (solid from the front of
// region 0, cutout from its back), finish the draws' arguments.
@_cdecl("mco_quads_a")
func mco_quads_a(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?, _ frame: UnsafeRawPointer?,
                 _ frameLength: Int32, _ recsPtr: UnsafeMutableRawPointer?, _ argsPtr: UnsafeMutableRawPointer?,
                 _ testedPtr: UnsafeMutableRawPointer?, _ prevVisPtr: UnsafeMutableRawPointer?,
                 _ curVisPtr: UnsafeMutableRawPointer?, _ visWordsIn: Int32, _ idxPtr: UnsafeMutableRawPointer?,
                 _ qargsPtr: UnsafeMutableRawPointer?, _ tfatPtr: UnsafeMutableRawPointer?) {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    let recs: MTLBuffer? = mcIdObj(recsPtr)
    let args: MTLBuffer? = mcIdObj(argsPtr)
    let tested: MTLBuffer? = mcIdObj(testedPtr)
    let prevVis: MTLBuffer? = mcIdObj(prevVisPtr)
    let curVis: MTLBuffer? = mcIdObj(curVisPtr)
    let idx: MTLBuffer? = mcIdObj(idxPtr)
    let qargs: MTLBuffer? = mcIdObj(qargsPtr)
    let tfat: MTLBuffer? = mcIdObj(tfatPtr)
    var visWords = visWordsIn
    mc_pre_end_encoders(enc)
    autoreleasepool {
        let c = opCompute(mc_pre(enc), 1, .serial)
        c.label = "own quads A"
        c.setBuffer(tfat, offset: 0, index: 10)
        c.setBytes(frame!, length: Int(frameLength), index: 0)
        c.setBuffer(recs, offset: 0, index: 2)
        c.setBuffer(args, offset: 0, index: 3)
        c.setBuffer(tested, offset: 0, index: 9)
        c.setBuffer(qargs, offset: 0, index: 11)
        c.setBuffer(prevVis, offset: 0, index: 12)
        c.setBuffer(idx, offset: 0, index: 13)
        c.setBuffer(curVis, offset: 0, index: 14)
        c.setBytes(&visWords, length: 4, index: 7)
        c.setComputePipelineState(w.clearWords)
        c.dispatchThreads(MTLSize(width: max(1, Int(visWords)), height: 1, depth: 1),
                          threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        c.setComputePipelineState(w.qReset)
        c.dispatchThreads(MTLSize(width: 4, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 4, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(w.qSize)
        c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(w.qA)
        c.dispatchThreadgroups(indirectBuffer: qargs!, indirectBufferOffset: 24 * 4,
                               threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(w.qFinish)
        c.dispatchThreads(MTLSize(width: 4, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 4, height: 1, depth: 1))
        c.endEncoding()
    }
}

// The per-quad path's phase B, in the level pass after phase A's draws: split once, pyramid, every listed quad tested
// (visible -> this frame's visibility; not drawn in A -> region 1), finish, reopen. 1 done, 0 no pass or depth.
@_cdecl("mco_quads_b")
func mco_quads_b(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?, _ frame: UnsafeRawPointer?,
                 _ frameLength: Int32, _ sectionsPtr: UnsafeMutableRawPointer?, _ recsPtr: UnsafeMutableRawPointer?,
                 _ argsPtr: UnsafeMutableRawPointer?, _ testedPtr: UnsafeMutableRawPointer?,
                 _ prevVisPtr: UnsafeMutableRawPointer?, _ curVisPtr: UnsafeMutableRawPointer?,
                 _ idxPtr: UnsafeMutableRawPointer?, _ qargsPtr: UnsafeMutableRawPointer?,
                 _ arenaPtr: UnsafeMutableRawPointer?, _ boxesPtr: UnsafeMutableRawPointer?,
                 _ tfatPtr: UnsafeMutableRawPointer?) -> Int32 {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    let sections: MTLBuffer? = mcIdObj(sectionsPtr)
    let recs: MTLBuffer? = mcIdObj(recsPtr)
    let args: MTLBuffer? = mcIdObj(argsPtr)
    let tested: MTLBuffer? = mcIdObj(testedPtr)
    let prevVis: MTLBuffer? = mcIdObj(prevVisPtr)
    let curVis: MTLBuffer? = mcIdObj(curVisPtr)
    let idx: MTLBuffer? = mcIdObj(idxPtr)
    let qargs: MTLBuffer? = mcIdObj(qargsPtr)
    let arena: MTLBuffer? = mcIdObj(arenaPtr)
    let boxes: MTLBuffer? = mcIdObj(boxesPtr)
    let tfat: MTLBuffer? = mcIdObj(tfatPtr)
    if enc.render == nil || enc.depth == nil { return 0 }
    var qf = [UInt8](repeating: 0, count: 256)
    if frameLength > 256 { return 0 }
    ownCopyIn(&qf, frame, Int(frameLength))
    let depth = enc.depth!
    var c = mc_render_suspend(enc)
    if opOn == 1 {
        // (timed: our own encoder in place of the backend's, on the same command buffer; resume ends and releases it as it would)
        c.endEncoding()
        c = opCompute(mc_frame_cmd(enc), 2, .concurrent)
    }
    c.label = "own quads B"
    ownPyramid(w, enc, c, depth, &qf)
    if opOn == 1 {
        // (timed apart: the pyramid's encoder ends here, the test gets its own)
        c.endEncoding()
        c = opCompute(mc_frame_cmd(enc), 5, .concurrent)
        c.label = "own quads B test"
    }
    c.memoryBarrier(scope: [.textures, .buffers])
    var units: UInt32 = 0
    var listCap: UInt32 = 0
    if frameLength >= 152 { units = ownRead32(qf, 148) }  // QuadFrame.units
    listCap = ownRead32(qf, 128)                        // QuadFrame.listCap
    if units != 0 && (w.qUnits == nil || w.qUnits!.length < Int(listCap) * 4) {
        // (the old one is left alive, not released: a frame still in flight may read it; growth is rare and doubles)
        w.qUnits = w.ctx.device.makeBuffer(length: max(Int(listCap) * 8, 4), options: .storageModePrivate)
    }
    var flat: UInt32 = 0
    if frameLength >= 168 { flat = ownRead32(qf, 164) }  // QuadFrame.flat
    c.setComputePipelineState(units != 0 ? w.qBu : flat != 0 && boxes != nil ? w.qBf : w.qB)
    qf.withUnsafeBytes { c.setBytes($0.baseAddress!, length: Int(frameLength), index: 0) }
    c.setBuffer(sections, offset: 0, index: 1)
    c.setBuffer(recs, offset: 0, index: 2)
    c.setBuffer(args, offset: 0, index: 3)
    c.setBuffer(tested, offset: 0, index: 9)
    c.setBuffer(qargs, offset: 0, index: 11)
    c.setBuffer(prevVis, offset: 0, index: 12)
    c.setBuffer(idx, offset: 0, index: 13)
    c.setBuffer(curVis, offset: 0, index: 14)
    c.setBuffer(arena, offset: 0, index: 15)
    c.setBuffer(boxes ?? arena, offset: 0, index: 17)  // (bound either way; read only with QuadFrame.box)
    c.setBuffer(tfat, offset: 0, index: 10)  // (the cull's TUnit entries; read only with QuadFrame.fatT)
    c.setTexture(w.hiz, index: 0)
    if units != 0 {
        // a thread per unit (phase A's dispatch size), then a thread per quad of the units it listed
        c.setBuffer(w.qUnits, offset: 0, index: 16)
        c.dispatchThreadgroups(indirectBuffer: qargs!, indirectBufferOffset: 24 * 4,
                               threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(w.qSize2)
        c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(w.qBq)
        c.dispatchThreadgroups(indirectBuffer: qargs!, indirectBufferOffset: 29 * 4,
                               threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
    } else {
        c.dispatchThreadgroups(indirectBuffer: qargs!, indirectBufferOffset: 20 * 4,
                               threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
    }
    c.memoryBarrier(scope: .buffers)
    c.setComputePipelineState(w.qFinish)
    c.dispatchThreads(MTLSize(width: 4, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 4, height: 1, depth: 1))
    mc_render_resume(enc, c)
    return 1
}

// The drawn-quad tally (-Dmcopt.own.qstats, measurement only): after the opaque lists are drawn, split the pass, build the
// pyramid of its depth, classify every quad of the lists (own_qstat), reopen. 1 done, 0 nothing to split.
@_cdecl("mco_qstats")
func mco_qstats(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?, _ frame: UnsafeRawPointer?,
                _ frameLength: Int32, _ sectionsPtr: UnsafeMutableRawPointer?, _ recsPtr: UnsafeMutableRawPointer?,
                _ argsPtr: UnsafeMutableRawPointer?, _ listsPtr: UnsafeMutableRawPointer?,
                _ arenaPtr: UnsafeMutableRawPointer?, _ statsPtr: UnsafeMutableRawPointer?, _ threads: Int32) -> Int32 {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    let sections: MTLBuffer? = mcIdObj(sectionsPtr)
    let recs: MTLBuffer? = mcIdObj(recsPtr)
    let args: MTLBuffer? = mcIdObj(argsPtr)
    let lists: MTLBuffer? = mcIdObj(listsPtr)
    let arena: MTLBuffer? = mcIdObj(arenaPtr)
    let stats: MTLBuffer? = mcIdObj(statsPtr)
    if enc.render == nil || enc.depth == nil { return 0 }
    var qf = [UInt8](repeating: 0, count: 256)
    if frameLength > 256 { return 0 }
    ownCopyIn(&qf, frame, Int(frameLength))
    let depth = enc.depth!
    let c = mc_render_suspend(enc)
    c.label = "own quad tally"
    ownPyramid(w, enc, c, depth, &qf)
    c.memoryBarrier(scope: [.textures, .buffers])
    c.setComputePipelineState(w.qStat)
    qf.withUnsafeBytes { c.setBytes($0.baseAddress!, length: Int(frameLength), index: 0) }
    c.setBuffer(sections, offset: 0, index: 1)
    c.setBuffer(recs, offset: 0, index: 2)
    c.setBuffer(args, offset: 0, index: 3)
    c.setBuffer(lists, offset: 0, index: 4)
    c.setBuffer(arena, offset: 0, index: 15)
    c.setBuffer(stats, offset: 0, index: 18)
    c.setTexture(w.hiz, index: 0)
    c.dispatchThreads(MTLSize(width: Int(threads), height: 1, depth: 1),
                      threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
    mc_render_resume(enc, c)
    return 1
}

// The exact per-quad prefilter (-Dmcopt.own.prefilter), in the pre command buffer after mco_cull (occ = 2: every passed unit
// in T): size the quad threads, list the quads that can make a fragment (own_q_pre) into region 0, finish the arguments.
@_cdecl("mco_quads_pre")
func mco_quads_pre(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?, _ frame: UnsafeRawPointer?,
                   _ frameLength: Int32, _ sectionsPtr: UnsafeMutableRawPointer?, _ recsPtr: UnsafeMutableRawPointer?,
                   _ argsPtr: UnsafeMutableRawPointer?, _ testedPtr: UnsafeMutableRawPointer?,
                   _ idxPtr: UnsafeMutableRawPointer?, _ qargsPtr: UnsafeMutableRawPointer?,
                   _ arenaPtr: UnsafeMutableRawPointer?) {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    let sections: MTLBuffer? = mcIdObj(sectionsPtr)
    let recs: MTLBuffer? = mcIdObj(recsPtr)
    let args: MTLBuffer? = mcIdObj(argsPtr)
    let tested: MTLBuffer? = mcIdObj(testedPtr)
    let idx: MTLBuffer? = mcIdObj(idxPtr)
    let qargs: MTLBuffer? = mcIdObj(qargsPtr)
    let arena: MTLBuffer? = mcIdObj(arenaPtr)
    mc_pre_end_encoders(enc)
    autoreleasepool {
        let c = opCompute(mc_pre(enc), 3, .serial)
        c.label = "own quad prefilter"
        c.setBytes(frame!, length: Int(frameLength), index: 0)
        c.setBuffer(sections, offset: 0, index: 1)
        c.setBuffer(recs, offset: 0, index: 2)
        c.setBuffer(args, offset: 0, index: 3)
        c.setBuffer(tested, offset: 0, index: 9)
        c.setBuffer(qargs, offset: 0, index: 11)
        c.setBuffer(idx, offset: 0, index: 13)
        c.setBuffer(arena, offset: 0, index: 15)
        c.setComputePipelineState(w.qReset)
        c.dispatchThreads(MTLSize(width: 4, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 4, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(w.qSize)
        c.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(w.qPre)
        c.dispatchThreadgroups(indirectBuffer: qargs!, indirectBufferOffset: 20 * 4,
                               threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        c.memoryBarrier(scope: .buffers)
        c.setComputePipelineState(w.qFinish)
        c.dispatchThreads(MTLSize(width: 4, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 4, height: 1, depth: 1))
        c.endEncoding()
    }
}

// -Dmcopt.own.mesh.qrecVerify: in the pre command buffer, every section slot's solid / cutout records compared with their 64-byte
// copies as the per-quad readers and the vertex stage decode them (own_qrec_verify; counts added to stats).
@_cdecl("mco_qrec_verify")
func mco_qrec_verify(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
                     _ sectionsPtr: UnsafeMutableRawPointer?, _ recsPtr: UnsafeMutableRawPointer?,
                     _ arenaPtr: UnsafeMutableRawPointer?, _ statsPtr: UnsafeMutableRawPointer?, _ slots: Int32) {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    let sections: MTLBuffer? = mcIdObj(sectionsPtr)
    let recs: MTLBuffer? = mcIdObj(recsPtr)
    let arena: MTLBuffer? = mcIdObj(arenaPtr)
    let stats: MTLBuffer? = mcIdObj(statsPtr)
    if slots <= 0 { return }
    mc_pre_end_encoders(enc)
    autoreleasepool {
        let c = mc_pre(enc).makeComputeCommandEncoder()!
        c.label = "own qrec verify"
        var n = UInt32(bitPattern: slots)
        c.setComputePipelineState(w.qrecVerify)
        c.setBuffer(sections, offset: 0, index: 1)
        c.setBuffer(recs, offset: 0, index: 2)
        c.setBuffer(arena, offset: 0, index: 15)
        c.setBuffer(stats, offset: 0, index: 18)
        c.setBytes(&n, length: 4, index: 7)
        c.dispatchThreads(MTLSize(width: Int(n), height: 1, depth: 1),
                          threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        c.endEncoding()
    }
}

// The visibility oracle's buffers and this sample's frame number (OwnFrag; kind bit 30 draws bind them).
// -Dmcopt.own.vcount: own_vs' invocation counters (terrain.metal OWN_VCOUNT), bound to every vertex-stage draw.
@_cdecl("mco_set_vcount")
func mco_set_vcount(_ wPtr: UnsafeMutableRawPointer?, _ countersPtr: UnsafeMutableRawPointer?) {
    let w: Own = mcObj(wPtr)!
    w.vcount = mcIdObj(countersPtr)
}

@_cdecl("mco_oracle")
func mco_oracle(_ wPtr: UnsafeMutableRawPointer?, _ keptPtr: UnsafeMutableRawPointer?,
                _ visPtr: UnsafeMutableRawPointer?, _ frame: UInt32) {
    let w: Own = mcObj(wPtr)!
    w.oracleKept = mcIdObj(keptPtr)
    w.oracleVis = mcIdObj(visPtr)
    w.oracleFrame = frame
}

// The oracle's unit-test copy for this frame's mco_frag_uocc (one use; OwnFrag keeps the buffer).
@_cdecl("mco_oracle_test")
func mco_oracle_test(_ wPtr: UnsafeMutableRawPointer?, _ testPtr: UnsafeMutableRawPointer?) {
    let w: Own = mcObj(wPtr)!
    w.oracleTest = mcIdObj(testPtr)
}

// -Dmcopt.own.int.preEarly: commit the pre command buffer now (right after our cull is encoded) instead of with the frame's main
// buffer, so the GPU can start the cull while the CPU still encodes the rest of the frame. Anything recorded into the pre buffer later
// in the frame goes into a new one (mc_pre makes it on demand), committed with the frame as before; the queue keeps the order.
@_cdecl("mco_pre_commit")
func mco_pre_commit(_ encPtr: UnsafeMutableRawPointer?) {
    let enc: Enc = mcObj(encPtr)!
    if enc.pre == nil { return }
    mc_pre_end_encoders(enc)
    enc.pre!.commit()
    enc.pre = nil
}

// -Dmcopt.own.int.animCopy + atlasWrite: count rectangles (rects: 6 uints each) copied from src's mip into dst's mip in one dispatch, in the
// frame's command buffer (whatever pass or blit is open ends first; the scratch passes before it are tracked hazards). 0 if the kernel
// isn't there.
@_cdecl("mco_anim_copy")
func mco_anim_copy(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?, _ srcPtr: UnsafeMutableRawPointer?,
                   _ dstPtr: UnsafeMutableRawPointer?, _ mip: Int32, _ rects: UnsafePointer<UInt32>?,
                   _ count: Int32, _ maxW: Int32, _ maxH: Int32) -> Int32 {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    let src: MTLTexture? = mcIdObj(srcPtr)
    let dst: MTLTexture? = mcIdObj(dstPtr)
    if count <= 0 { return 1 }
    w.animCopy = ownLazyKernel(w, w.animCopy, "anim_copy")
    if w.animCopy == nil { return 0 }
    autoreleasepool {
        let s = src!.makeTextureView(pixelFormat: src!.pixelFormat, textureType: .type2D,
                                     levels: Int(mip)..<(Int(mip) + 1), slices: 0..<1)
        let d = dst!.makeTextureView(pixelFormat: dst!.pixelFormat, textureType: .type2D,
                                     levels: Int(mip)..<(Int(mip) + 1), slices: 0..<1)
        let c = mc_profiled_compute(enc, mc_frame_cmd(enc), .serial)
        c.label = "mcopt animation copy"
        c.setComputePipelineState(w.animCopy!)
        c.setTexture(s, index: 0)
        c.setTexture(d, index: 1)
        c.setBytes(rects!, length: Int(count) * 24, index: 0)
        c.dispatchThreads(MTLSize(width: Int(maxW), height: Int(maxH), depth: Int(count)),
                          threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        c.endEncoding()
    }
    return 1
}

// -Dmcopt.own.int.animOnePass: count rectangles (7 uints each: srcX, srcY, dstX, dstY, w, h, mip; sorted by mip) copied from the scratch
// (one level) into dst's mips, all in ONE compute encoder (a dispatch a mip on a single-level view of dst). 0 if the kernel isn't there.
// AnimOnePass's copies as blits (no ShaderWrite usage on the atlas needed, so it keeps its lossless compression): count rects (7 ints each:
// src x, y, dst x, y (at the mip), w, h, mip) from the single-level scratch src into dst's mips, all in ONE blit encoder.
@_cdecl("mco_anim_blit_mips")
func mco_anim_blit_mips(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
                        _ srcPtr: UnsafeMutableRawPointer?, _ dstPtr: UnsafeMutableRawPointer?,
                        _ rects: UnsafePointer<UInt32>?, _ count: Int32) -> Int32 {
    _ = wPtr
    let enc: Enc = mcObj(encPtr)!
    let src: MTLTexture? = mcIdObj(srcPtr)
    let dst: MTLTexture? = mcIdObj(dstPtr)
    if count <= 0 { return 1 }
    autoreleasepool {
        let b = mc_profiled_blit(enc, mc_frame_cmd(enc))
        b.label = "mcopt animation copy (one blit encoder)"
        for i in 0..<Int(count) {
            let r = rects!.advanced(by: i * 7)
            b.copy(from: src!, sourceSlice: 0, sourceLevel: 0,
                   sourceOrigin: MTLOrigin(x: Int(r[0]), y: Int(r[1]), z: 0),
                   sourceSize: MTLSize(width: Int(r[4]), height: Int(r[5]), depth: 1),
                   to: dst!, destinationSlice: 0, destinationLevel: Int(r[6]),
                   destinationOrigin: MTLOrigin(x: Int(r[2]), y: Int(r[3]), z: 0))
        }
        b.endEncoding()
    }
    return 1
}

// AnimOnePass's preflight: the compute copy's kernel loads (1) or doesn't (0), before an atlas's upload is taken over.
@_cdecl("mco_anim_kernel_ready")
func mco_anim_kernel_ready(_ wPtr: UnsafeMutableRawPointer?) -> Int32 {
    let w: Own = mcObj(wPtr)!
    w.animCopy = ownLazyKernel(w, w.animCopy, "anim_copy")
    return w.animCopy != nil ? 1 : 0
}

@_cdecl("mco_anim_copy_mips")
func mco_anim_copy_mips(_ wPtr: UnsafeMutableRawPointer?, _ encPtr: UnsafeMutableRawPointer?,
                       _ srcPtr: UnsafeMutableRawPointer?, _ dstPtr: UnsafeMutableRawPointer?,
                       _ rects: UnsafePointer<UInt32>?, _ count: Int32) -> Int32 {
    let w: Own = mcObj(wPtr)!
    let enc: Enc = mcObj(encPtr)!
    let src: MTLTexture? = mcIdObj(srcPtr)
    let dst: MTLTexture? = mcIdObj(dstPtr)
    if count <= 0 { return 1 }
    w.animCopy = ownLazyKernel(w, w.animCopy, "anim_copy")
    if w.animCopy == nil { return 0 }
    autoreleasepool {
        let c = mc_profiled_compute(enc, mc_frame_cmd(enc), .serial)
        c.label = "mcopt animation copy (one encoder)"
        c.setComputePipelineState(w.animCopy!)
        c.setTexture(src, index: 0)
        var group = [UInt32](repeating: 0, count: 6 * 512)
        var i: Int32 = 0
        while i < count {
            let mip = Int32(bitPattern: rects![Int(i) * 7 + 6])
            var n: Int32 = 0
            var maxW: Int32 = 0
            var maxH: Int32 = 0
            while i < count && Int32(bitPattern: rects![Int(i) * 7 + 6]) == mip && n < 512 {
                for k in 0..<6 { group[Int(n) * 6 + k] = rects![Int(i) * 7 + k] }
                if Int32(bitPattern: rects![Int(i) * 7 + 4]) > maxW { maxW = Int32(bitPattern: rects![Int(i) * 7 + 4]) }
                if Int32(bitPattern: rects![Int(i) * 7 + 5]) > maxH { maxH = Int32(bitPattern: rects![Int(i) * 7 + 5]) }
                n += 1
                i += 1
            }
            let d = dst!.makeTextureView(pixelFormat: dst!.pixelFormat, textureType: .type2D,
                                         levels: Int(mip)..<(Int(mip) + 1), slices: 0..<1)
            c.setTexture(d, index: 1)
            group.withUnsafeBytes { c.setBytes($0.baseAddress!, length: Int(n) * 24, index: 0) }
            c.dispatchThreads(MTLSize(width: Int(maxW), height: Int(maxH), depth: Int(n)),
                              threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        }
        c.endEncoding()
    }
    return 1
}

// -Dmcopt.own.tl.a1Split: the next cull's encoder (mco_frag_cull) also writes list `list`'s draw arguments as two draws into
// out (terrain.metal own_tl_a1split: the first num/den of its instances, then the rest), so phase A's first part can be drawn as two render
// passes with the same units in the same order. out nil: off. The cull's arguments buffer is the one mco_frag_cull binds at 3.
// Fails closed: 0 (nothing requested) when the kernel can't be made (or -Dmcopt.own.tl.a1SplitFailTest stubs that to fail); the caller
// then draws the list unsplit. After the cull, mco_tl_a1split_written says whether this frame's arguments were actually written.
private var a1sFailTest: Int32 = 0

@_cdecl("mco_tl_a1split_test")
func mco_tl_a1split_test(_ fail: Int32) { a1sFailTest = fail }

@_cdecl("mco_tl_a1split_written")
func mco_tl_a1split_written(_ wPtr: UnsafeMutableRawPointer?) -> Int32 {
    let w: Own = mcObj(wPtr)!
    return w.a1sWritten
}

@_cdecl("mco_tl_a1split_req")
func mco_tl_a1split_req(_ wPtr: UnsafeMutableRawPointer?, _ outPtr: UnsafeMutableRawPointer?,
                        _ list: Int32, _ num: Int32, _ den: Int32) -> Int32 {
    let w: Own = mcObj(wPtr)!
    let out: MTLBuffer? = mcIdObj(outPtr)
    w.a1sWritten = 0
    w.a1sOut = nil
    if out == nil || num <= 0 || num >= den || a1sFailTest != 0 { return 0 }
    w.a1sKernel = ownLazyKernel(w, w.a1sKernel, "own_tl_a1split")
    if w.a1sKernel == nil { return 0 }
    w.a1sOut = out
    w.a1sParams[0] = UInt32(bitPattern: list)
    w.a1sParams[1] = UInt32(bitPattern: num)
    w.a1sParams[2] = UInt32(bitPattern: den)
    w.a1sParams[3] = 0
    return 1
}

// vGroup telemetry: out[0..5] = culls grouped, culls requested but ungrouped, class draws grouped from phase A's args, from phase B's,
// tl.a1Split halves drawn grouped, class draws drawn ungrouped while requested (totals since start)
@_cdecl("mco_vgroup_stats")
func mco_vgroup_stats(_ wPtr: UnsafeMutableRawPointer?, _ out: UnsafeMutablePointer<UInt64>?) {
    let w: Own = mcObj(wPtr)!
    for i in 0..<6 { out![i] = w.vgStat[i] }
}
