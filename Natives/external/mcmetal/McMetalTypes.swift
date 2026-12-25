// McMetalTypes.swift
// Shared types for the Swift port of mcmetal (was mcmetal.h).
// Ctx/Enc were C structs full of Objective-C object pointers; they are
// Swift classes now. The C ABI seen by the game (mcopt) is unchanged:
// every exported mc_*/mcl_*/mcc_*/mcr_* symbol keeps its name and
// signature shape, with Ctx*/Enc*/id crossing the boundary as opaque
// pointers (Unmanaged). Ownership mirrors the old -fno-objc-arc code:
// objects returned to the caller are passRetained, objects received
// from the caller are taken unretained, and mc_release/mcl_release
// balance one retain.
import Foundation
import Metal
import QuartzCore

let MAX_COLORS = 8

final class Ctx {
    var device: MTLDevice!
    var queue: MTLCommandQueue!
    var builtins: MTLLibrary!
    var present: MTLRenderPipelineState!
    // flips the frame into the drawable (same row order as GL/Vulkan)
    var presentSampler: MTLSamplerState!
    var clearPipelines: [NSNumber: MTLRenderPipelineState] = [:]  // keyed by attachment formats
    var depthWrite: MTLDepthStencilState!
    var depthKeep: MTLDepthStencilState!
    var fanIndices: MTLBuffer!  // {0, k+1, k+2} per triangle: Metal has no fans
}

final class Enc {
    var ctx: Ctx!
    var cmd: MTLCommandBuffer?
    var blit: MTLBlitCommandEncoder?
    // Stays open after mc_render_end: if the next pass draws to the same
    // attachments without clearing, it continues in this encoder, which
    // on a tile GPU saves a full store + load of every attachment.
    // Anything else encoded ends it first.
    var render: MTLRenderCommandEncoder?
    var colors: [MTLTexture?] = Array(repeating: nil, count: MAX_COLORS)
    var depth: MTLTexture?
    var colorCount: Int32 = 0
    var width: Int32 = 0
    var height: Int32 = 0
    // Attachments whose contents died while `render` was open: bit i =
    // color i, bit 8 = depth. Their store actions are decided at
    // endEncoding, so dead ones are never written back to memory.
    var dead: UInt32 = 0
    var indexBuffer: MTLBuffer?
    var indexType: MTLIndexType = .uint16
    var indexSize: Int32 = 0
    var primitive: MTLPrimitiveType = .triangle
    var samples: MTLCounterSampleBuffer?
    var sampleCount: Int32 = 0
    // the encoder log: each profiled group's encoder (retained until
    // mc_profile_labels), its kind char and its info string
    var sampleEnc: [AnyObject?] = Array(repeating: nil, count: 512)
    var sampleKind: [CChar] = Array(repeating: 0, count: 512)
    var sampleInfo: [String] = Array(repeating: "", count: 512)
    var renderGroup: Int32 = 0
    // Terrain culling only: a command buffer committed right before the
    // frame's `cmd` (neither is enqueued earlier, so the queue runs pre
    // first), so work recorded into it mid-frame still runs on the GPU
    // before anything in `cmd`. Opened by the frame's first use (mc_pre).
    var pre: MTLCommandBuffer?
    var preBlit: MTLBlitCommandEncoder?
    var preCompute: MTLComputeCommandEncoder?
    var renderSerial: UInt32 = 0  // bumped for every render encoder opened
    // opt-in (-Dmcopt.cpu.pass): mc_render_begin's pass descriptor, kept
    // and reset instead of made per pass
    var cpuPassDesc: MTLRenderPassDescriptor?
    var cpuPassColors: Int32 = 0
    var cpuPassSampled: Int32 = 0
    // opt-in (-Dmcopt.cpu.cmdAhead): the next frame's command buffer,
    // made on a background queue right after a commit
    var cpuNext: MTLCommandBuffer?
    var cpuNextReady: DispatchSemaphore?
    var cpuNextPending: Int32 = 0
    // (mc_tl_restart) the open render encoder's depth was cleared at
    // open, and whether anything in it wrote depth since
    var tlDepthCleared: Int32 = 0
    var tlDepthWritten: Int32 = 0
    var tlDepthClearValue: Float = 0
}

// MARK: - C boundary helpers

@inline(__always)
func mcPtr<T: AnyObject>(_ obj: T?) -> UnsafeMutableRawPointer? {
    guard let obj else { return nil }
    return Unmanaged.passRetained(obj).toOpaque()
}

@inline(__always)
func mcObj<T: AnyObject>(_ ptr: UnsafeMutableRawPointer?) -> T? {
    guard let ptr else { return nil }
    return Unmanaged<T>.fromOpaque(ptr).takeUnretainedValue()
}

// id<MTLBuffer> etc. crossing to C: retained, caller releases via
// mc_release/mcl_release exactly as with the Objective-C build.
@inline(__always)
func mcIdPtr(_ obj: AnyObject?) -> UnsafeMutableRawPointer? {
    guard let obj else { return nil }
    return Unmanaged.passRetained(obj).toOpaque()
}

@inline(__always)
func mcIdObj<T>(_ ptr: UnsafeMutableRawPointer?) -> T? {
    guard let ptr else { return nil }
    return Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? T
}

func mcCopyError(_ e: Error?, _ err: UnsafeMutablePointer<CChar>?, _ cap: Int32) {
    guard let err, cap > 0 else { return }
    let msg = e.map { "\($0)" } ?? "unknown error"
    _ = msg.withCString { strlcpy(err, $0, Int(cap)) }
}

// -Dmcopt.lod.taa globals (were in lodseam.m, read by mclod.m)
var gSeamTaaOn: Int32 = 0
var gSeamTaaHist: MTLTexture?
var gSeamTaaBytes: [UInt8] = Array(repeating: 0, count: 96)
