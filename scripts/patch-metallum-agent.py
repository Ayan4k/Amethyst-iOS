#!/usr/bin/env python3
"""Patch the downloaded metallum agent jar for Minecraft 26.2.

The agent's RenderSystem transformer (MetallumAgent$20) rewrites
RenderSystem.initRenderer(GpuDevice) so it stores a MetalDevice in the
DEVICE field, unless metallum.mc.version contains "26.1" or "26.3".
On 26.2 that rewrite is invalid: DEVICE is the frontend
com.mojang.blaze3d.systems.GpuDevice class, while MetalDevice only
implements GpuDeviceBackend, so the game dies with

    VerifyError: Type 'com/metallum/client/metal/render/MetalDevice'
    is not assignable to 'com/mojang/blaze3d/systems/GpuDevice'

26.1 and 26.3 skip the rewrite and activate Metal through the
PreferredGraphicsApi backend list instead; 26.4's initRenderer takes
the renderpearl GpuDevice, so the descriptor never matches there.
Widening the agent's "26.1" version check to "26." makes every 26.x
skip the broken rewrite and use the backend-list route, which is the
path that already works on 26.1/26.3/26.4.

The patch is a single constant-pool UTF8 change in
MetallumAgent$20.class and is idempotent, so cached jars can be
patched again safely. It fails loudly if the expected constant is
not found, so an upstream agent update cannot silently reintroduce
the crash.

It also strips the agent jar's embedded iOS natives
(natives/ios/libspvc.dylib, natives/ios/libmetallum.dylib and the
ir1 pair). MetalNativeBridge extracts those into $POJAV_HOME/tmp
and System.load()s them from there, which iOS refuses with
"code signature invalid" whenever the dyld library-validation
bypass cannot run (TXM devices, LiveContainer) -- that is the
SPIRV-Cross setup failure on 26.4 and the tmp/libmetallum.dylib
signature error on 26.2. The supported copies already ship in
<Amethyst.app>/Frameworks (re-signed at packaging time) and are
found through java.library.path / org.lwjgl.spvc.libname, so the
embedded extraction copies only mask the real load error. With
them gone, configureBundledSpvcLibrary returns early and LWJGL
loads Frameworks/libspvc.dylib; if the Frameworks metallum load
ever fails, the agent now reports that instead of a tmp signature
error. The ios12111 natives are left alone: this launcher only
enables Metal on 26.x.

Finally, it stops MetallumAgent.premain from initialising the
agent's own copy of MetalNativeBridge. Premain reflectively calls
ensureSpvcLibraryConfigured() on the jar-root copy, which runs its
<clinit> and System.loadLibrary("metallum")s Frameworks/
libmetallum.dylib into the app classloader. The game copy the agent
later defines into PojavClassLoader then cannot load the same file
("already loaded in another classloader"), SymbolLookup.loaderLookup
only sees libraries its own loader loaded, and the extraction
fallback has no embedded natives left to extract, so its <clinit>
dies and MetalBackend reports "SPIRV-Cross setup failed: null" --
exactly the build #39 log, where the Frameworks dlopens succeeded
and ensureSpvcLibraryConfigured "called OK" in premain before the
game copy failed. Skipping that premain call leaves the game copy
as the first and only loader of libmetallum, which it finds through
java.library.path; configureBundledSpvcLibrary then returns early
(no embedded libspvc) and LWJGL uses the Frameworks path the
launcher passes in org.lwjgl.spvc.libname.

The skip must not introduce a branch: the Spvc check is reached by
fall-through in the original and carries no stack-map frame, so
rewriting the ldc_w that starts the reflective call into a goto to
it (build #40) dies at agent load with "VerifyError: Expecting a
stackmap frame at branch target 248". Instead the whole reflective
call is NOPed out in place, keeping its astore_2 fed by an
aconst_null so local 2 stays assigned (null is assignable to the
Class type the following exception handler's frame declares, and
nothing after the call reads local 2). No branch, no frame change,
and the rest of premain is untouched. A cached jar already carrying
the goto patch is converted the same way.

Build #47 (Mohamed's device test, 2026-12-17) booted and joined a
world on Metal, but Fabulous graphics lost the water, the game
lagged, and quitting sat on a black screen. The log explains the
lag first: 1,526,401 of its 1,598,817 lines are the agent's
LevelExtractor probe printing every setSectionDirty call, plus tens
of thousands of bindDrawState/push/setPipeline traces from the
classes264 backend. The probe is now skipped entirely and the
per-draw/per-present debug prints in the hot classes264 methods are
NOPed out (failure diagnostics in pipeline creation stay).

The missing Fabulous water is the OIT render pass: 26.4 runs it as
five subpasses (depth bounds, cull, transmittance MRT into two
bins, accumulate, composite into main), but the backend kept
rendering into the first subpass target because nextSubpass was a
no-op and the native bridge only expresses one colour attachment.
The compat helper now retargets the delegate pass on every
nextSubpass (clearing each attachment the first time it is used,
never re-clearing the shared depth), creates the transmittance
encoder with both bin attachments through the Objective-C runtime,
and configures the second colour attachment (format, blend, write
mask) on MRT pipeline descriptors the same way. Composite therefore
writes into the main target again instead of the depth-bounds
texture.

Build #48 then crashed on world join with "-[_MTLCommandEncoder
dealloc]: failed assertion `Command encoder released without
endEncoding'": renderCommandEncoderWithDescriptor returns an
autoreleased encoder, and the helper drained its autorelease pool
before returning, deallocating the MRT encoder it had just handed
to the backend as currentEncoder. The encoder is now retained
before the pool drains, matching the ownership of the native
bridge's own encoders (MTLCommandEncoder.endEncoding releases
it), and a failure after the retain ends and releases it instead
of leaving it open on the command buffer.

Build #49 (Mohamed's device test, 2026-12-17) fixed the water but
clouds blinked, performance was still bad, white speckles covered
his skin, and the first-person arm clipped into a wedge in water.
The first, third and fourth are one bug: createRenderPass applies
a pending colour clear to the first colour attachment, but for
depth it only removed the pending entry and dropped it, so passes
loaded last frame's depth. The game clears main depth to 0
(reverse-Z far) every frame and again before the hand pass, so far
clouds failed against stale closer depth, opaque fragments
speckled where the camera had moved, and the arm depth-tested
against the water surface. The pending depth entry now survives
createRenderPass (its remove became a get) and the helper applies
it to the pass before the first draw, descriptor clears winning.

Performance: submit() committed the frame's command buffer and
then awaited that same submit, so CPU encoding and GPU execution
never overlapped (MAX_SUBMITS_IN_FLIGHT was 1). Two submits are
now in flight: the slot/semaphore arrays grow to 2, submit waits
for the previous frame instead of the one it just committed, and
the destruction queue rotates over 3 slots so resources queued at
submit N are released only after frame N's completion has been
awaited. MetalTransientMemory.rotate also queued only the GPU
block free; the CPU staging free now goes through the same queue,
or the next frame could overwrite staging the GPU has not blitted
yet. The OIT cull subpass additionally targets a dontLoad
RGBA32_FLOAT attachment the native bridge always loaded; the
helper's Objective-C encoder now expresses DontCare for it.

Minecraft 26.4.1 removed the useLabels component from
GpuDebugOptions (and the labels boolean from the OpenGL/Vulkan
debug helpers), so classes264 died in createDevice with
NoSuchMethodError on GpuDebugOptions.useLabels() and the game
found no supported graphics backend. The two call sites in
MetalDevice now answer false in place, which is 26.4.1's
semantics and normal 26.4 play; only --renderDebugLabels on
26.4 loses its labels. A reference audit of the patched
classes264 against the official 26.4.1 jar found no other new
missing reference versus 26.4.

The clouds/skin fix above then changed nothing on Mohamed's
device (Intel #18, 2026-12-17): in 26.4 the main and clouds
passes clear through descriptor clear values, not the pending
clear queue, so they never took the repaired path. With load
and store both true they also took the native encoder path,
where the clear runs inside libmetallum (loadAction in
makeRenderCommandEncoder, or clearDraw on reuse) with no
source here to verify. Any pass carrying a clear now goes
through the helper's Objective-C encoder, which expresses
MTLLoadActionClear and the clear values explicitly, and a
depth clear executed in an encoder is always stored, even in
the OIT subpasses whose depth store is otherwise DontCare.

That changed nothing on Mohamed's device either (#53,
2026-12-17, 26.4.1 boots on Metal but clouds, skin and lag are
unchanged). The remaining DontCare in the frame is the OIT
depth store itself: bounds/transmittance/accumulate never write
depth, so the perf audit DontCare-stored the shared main depth
after them. But each subpass is a separate Metal encoder, and
DontCare leaves the attachment contents undefined for the next
encoder's load -- on a tile-based GPU that can discard the depth
compression metadata even when nothing was written, so cull,
transmittance, accumulate and composite depth-test against
garbage. Depth now takes the same effective store as colour
(descriptor store, or a later subpass targets it), which stores
the main depth after every OIT subpass. This trades back the
three full-screen D32 stores the perf audit removed; lag stays
GPU-bound at Fabulous/RD32/full resolution until render scale
or vsync changes, which is a product decision, not this fix.

Explicit-depth invariance then fixed the skin speckles on
Mohamed's device (Intel #24) but clouds still blinked, and
explicit pass boundaries plus the descriptor-skip cache
(de60bb4, Intel #25) changed neither the blink nor the lag.
The perf counters added there settle the lag: ~372k draws/s
and ~386k descriptor pushes/s at Fabulous/RD32, ~8,700 draws
per frame at 42.7 FPS, skip rate ~1% because every section
pushes a different ChunkSection slice. Terrain is decomposed
into one Java draw per section because metallum reports
multiDrawIndirect=false, nonZeroFirstInstance=false and
maxDrawIndirectDrawCount=1, which closes the game's
multi-draw-indirect terrain path; the backend already
implements drawIndexedIndirect and PerInstance vertex step,
so the features are now reported honestly and the count
raised to 65536. For the clouds, every fix so far changed
load/store actions or encoder boundaries inside the same
stage-scoped MTLFence regime; the helper now also encodes an
MTLEvent signal+wait at each clear-pass boundary, ordered
after attachment stores, covering the case where the pooled
clouds textures are hazard-untracked like the backend's
buffers and a fence update does not make the tile store
visible to the OIT stages sampling them.

A second-opinion review of that state (Gemini, verified against
the helper source) found three more defects, fixed here. The
helper's MRT encoder consumed a pass's clears without marking the
attachments load=true, so a mid-pass encoder break reopened with
DontCare and discarded tile contents, and nextSubpass copied
attachment.load() onto later subpasses the same way; both now
load attachments an earlier encoder already wrote. The
descriptor-skip cache was one flat table indexed by bindingIndex,
so buffer and texture pushes at the same index evicted each
other every draw; it is partitioned by resource kind. And the
closePass gate fired the encoder end + event sync after every
pass with a layout, because registerPass marked every targeted
attachment in the cleared mask whether or not it carried a
clear; the handle now tracks hasClear (a descriptor clear value
or an applied pending clear) and only clear passes pay the
boundary. The perf line also gains cpuMs/submitMs/presentMs
averages (game+encode, commit+in-flight wait, drawable
acquisition+present encode) so the ~10ms between GPU time and
frame interval is attributed in one device test.

Mohamed then device-tested that build (Intel #26, 5ecb835):
sky and clouds still blink and performance is unchanged. His
log proves the MTLEvent signal+wait really executed at the
sky/clouds clear-pass boundaries (the armed line is present,
the hasClear gate passed), so an in-buffer barrier is not the
missing ordering. Sky and clouds are the only framegraph-
internal pooled sampled targets -- same physical texture
written every frame, then read sampled later in the frame --
so the strongest remaining hypothesis is a cross-frame
write-after-read hazard with three submits in flight and
hazard tracking unknown inside libmetallum: frame N+1's
sky/clouds write can land while frame N's sampled reads are
still executing. The event therefore moves across the submit
boundary: signal at the end of every committed command buffer
(beforeCommit, hooked immediately before commitWithSignal, so
the empty second submit per frame never signals and no signal
is encoded on an already-committed buffer), and wait before
the next Sky/Clouds pass writes (registerPass, identified by
the exact descriptor labels "Sky"/"Clouds" from 26.4's
LevelRenderer, encoded once per command buffer, no wait on
the first frame, failure logged once and never fatal). The
closePass encoder end at clear boundaries stays; only the
in-buffer signal+wait pair goes.

Two more defects from the same log analysis. MetalFence
.awaitCompletion divided its nanosecond timeout by 1_000_000
unconditionally, so a negative wait-indefinitely timeout
became a negative millisecond count that awaitSubmitCompletion
clamped to a zero-timeout poll, and awaitSubmitCompletion
threw IllegalStateException when asked about the current
submit with a nonzero timeout; a negative timeout now waits
5000ms (helper fenceTimeoutMs) and the current-submit case
returns false. And the perf counters were off by a factor of
two: submit() runs twice per frame (the second early-returns
on a null command buffer) and both were counted as frames, so
cpuMs/submitMs/presentMs all read half their true value.
Frames are now counted once at presentEnd, presentMs divides
by the present count, cpu/submit totals only accumulate for
submits that reached the commit, and the perf line gains
clearPasses/frame and crossFrameWaits/frame.

Mohamed's build #69 log (latestlog-39cc02eb.txt, DIAG v2) then
settled the sky/clouds blink's shape: Sky (37 passes) and Clouds
(38) wrote the same physical textures every frame with
hazardTrackingMode=1 (Untracked), load/store/clear all true with
correct clear colours, and blitSky/blitClouds sampled them later
in the same command buffer after a pass boundary with
skippedByDescCache=false; the blink also survived one submit in
flight with crossFrameWaits=1.0. Cross-frame races, framegraph
pool rotation, the descriptor skip cache and clear/store actions
are all ruled out. The one missing link was useResource: nothing
in the backend or the helper ever declared the consuming
encoder's read of an untracked render target written by an
earlier encoder in the same command buffer, which is exactly
what MTLRenderCommandEncoder useResource:usage:stages: is for.
pushDescriptor now declares MTLResourceUsageRead in the
binding's stages before every sampled-image bind the skip cache
does not suppress (failure logged once, never fatal), the DIAG
v2 logging is removed, and submits go back to three in flight
(patch_encoder_in_flight also upgrades a cached jar still
carrying the diagnostic one-in-flight constants).
Mohamed's build #70 test (latestlog-19cc910c.txt) then showed
clouds still blinking in the normal version with useResource
alone. Declaring residency does not order the producer encoder's
tile store before the sampled read on an untracked target;
memoryBarrierWithResources:count:afterStages:beforeStages: is
the intra-command-buffer ordering primitive for that, so
declareSampledRead now also encodes it, scoped to the tracked
Sky/Clouds attachment handles recorded at registerPass.
"""

import struct
import sys
import zipfile

TARGET_CLASS = "com/metallum/agent/MetallumAgent$20.class"
AGENT_CLASS = "com/metallum/agent/MetallumAgent.class"
BRIDGE_NAME = "com.metallum.client.metal.render.bridge.MetalNativeBridge"
SPVC_NAME = "org.lwjgl.util.spvc.Spvc"
EMBEDDED_IOS_NATIVES = {
    "natives/ios/libspvc.dylib",
    "natives/ios/libmetallum.dylib",
    "natives/ir1/libspvc.dylib",
    "natives/ir1/libmetallum.dylib",
}
OLD = b"26.1"
NEW = b"26."


def patch_class(data: bytes) -> bytes:
    """Replace the UTF8 constant '26.1' with '26.' in one class file."""
    if data[:4] != b"\xca\xfe\xba\xbe":
        raise SystemExit("patch-metallum-agent: not a class file")
    cp_count = struct.unpack(">H", data[8:10])[0]
    out = bytearray(data[:10])
    i = 10
    idx = 1
    replaced = 0
    already = 0
    while idx < cp_count:
        tag = data[i]
        i += 1
        if tag == 1:  # Utf8
            length = struct.unpack(">H", data[i : i + 2])[0]
            i += 2
            value = data[i : i + length]
            i += length
            if value == OLD:
                value = NEW
                replaced += 1
            elif value == NEW:
                already += 1
            out.append(tag)
            out += struct.pack(">H", len(value))
            out += value
        elif tag in (7, 8, 16, 19, 20):
            out.append(tag)
            out += data[i : i + 2]
            i += 2
        elif tag in (9, 10, 11, 12, 17, 18):
            out.append(tag)
            out += data[i : i + 4]
            i += 4
        elif tag in (3, 4):
            out.append(tag)
            out += data[i : i + 4]
            i += 4
        elif tag in (5, 6):
            out.append(tag)
            out += data[i : i + 8]
            i += 8
            idx += 1
        elif tag == 15:
            out.append(tag)
            out += data[i : i + 3]
            i += 3
        else:
            raise SystemExit(f"patch-metallum-agent: unknown constant tag {tag}")
        idx += 1
    out += data[i:]
    if replaced == 0 and already == 0:
        raise SystemExit(
            "patch-metallum-agent: '26.1' version check not found in "
            f"{TARGET_CLASS}; upstream agent changed, refusing to ship it unpatched"
        )
    if replaced > 1:
        raise SystemExit(
            f"patch-metallum-agent: expected one '26.1' constant, found {replaced}"
        )
    return bytes(out)


def _constant_pool(data: bytes):
    """Return (entries, offset_after_pool); entries[i] = (tag, payload)."""
    if data[:4] != b"\xca\xfe\xba\xbe":
        raise SystemExit("patch-metallum-agent: not a class file")
    cp_count = struct.unpack(">H", data[8:10])[0]
    entries = [None] * cp_count
    i = 10
    idx = 1
    while idx < cp_count:
        tag = data[i]
        i += 1
        if tag == 1:  # Utf8
            length = struct.unpack(">H", data[i : i + 2])[0]
            i += 2
            entries[idx] = (tag, data[i : i + length])
            i += length
        elif tag in (7, 8, 16, 19, 20):
            entries[idx] = (tag, struct.unpack(">H", data[i : i + 2])[0])
            i += 2
        elif tag in (9, 10, 11, 12, 17, 18):
            entries[idx] = (tag, struct.unpack(">HH", data[i : i + 4]))
            i += 4
        elif tag in (3, 4):
            entries[idx] = (tag, data[i : i + 4])
            i += 4
        elif tag in (5, 6):
            entries[idx] = (tag, data[i : i + 8])
            i += 8
            idx += 1
        elif tag == 15:
            entries[idx] = (tag, data[i : i + 3])
            i += 3
        else:
            raise SystemExit(f"patch-metallum-agent: unknown constant tag {tag}")
        idx += 1
    return entries, i


def _string_constant_index(entries, value: str):
    """Index of the String constant wrapping `value`, or None."""
    for idx, entry in enumerate(entries):
        if entry and entry[0] == 8:  # String
            utf = entries[entry[1]]
            if utf and utf[0] == 1 and utf[1] == value.encode():
                return idx
    return None


def patch_premain(data: bytes) -> bytes:
    """Skip premain's reflective ensureSpvcLibraryConfigured() call.

    In premain the call starts with ldc_w of the bridge class name,
    immediately followed by invokestatic Class.forName (which is what
    initialises the agent's copy) and astore_2, and ends right before
    the ldc_w of the Spvc class name that starts the loadable check.
    NOP the whole call out in place -- no new branch, because the
    Spvc check is a fall-through target with no stack-map frame and
    a goto to it fails verification (build #40) -- but keep the
    astore_2, fed by an aconst_null, so local 2 stays assigned for
    the exception-handler frame that follows. Idempotent, and a
    cached jar carrying the old goto patch is converted too.
    """
    entries, i = _constant_pool(data)
    bridge_idx = _string_constant_index(entries, BRIDGE_NAME)
    spvc_idx = _string_constant_index(entries, SPVC_NAME)
    if bridge_idx is None or spvc_idx is None:
        raise SystemExit(
            "patch-metallum-agent: premain bridge/Spvc constants not found in "
            f"{AGENT_CLASS}; upstream agent changed, refusing to ship it unpatched"
        )

    def utf(idx):
        entry = entries[idx]
        return entry[1].decode() if entry and entry[0] == 1 else None

    # access_flags, this_class, super_class, interfaces
    i += 6
    i += 2 + 2 * struct.unpack(">H", data[i : i + 2])[0]
    # fields
    field_count = struct.unpack(">H", data[i : i + 2])[0]
    i += 2
    for _ in range(field_count):
        attr_count = struct.unpack(">H", data[i + 6 : i + 8])[0]
        i += 8
        for _ in range(attr_count):
            i += 6 + struct.unpack(">I", data[i + 2 : i + 6])[0]
    # methods: find premain's Code attribute
    method_count = struct.unpack(">H", data[i : i + 2])[0]
    i += 2
    code_start = code_len = None
    for _ in range(method_count):
        name = utf(struct.unpack(">H", data[i + 2 : i + 4])[0])
        attr_count = struct.unpack(">H", data[i + 6 : i + 8])[0]
        i += 8
        for _ in range(attr_count):
            attr_name = utf(struct.unpack(">H", data[i : i + 2])[0])
            attr_len = struct.unpack(">I", data[i + 2 : i + 6])[0]
            if name == "premain" and attr_name == "Code":
                code_len = struct.unpack(">I", data[i + 10 : i + 14])[0]
                code_start = i + 14
            i += 6 + attr_len
    if code_start is None:
        raise SystemExit(
            f"patch-metallum-agent: premain Code not found in {AGENT_CLASS}"
        )
    code = data[code_start : code_start + code_len]
    bridge_ldc = b"\x13" + struct.pack(">H", bridge_idx)
    spvc_ldc = b"\x13" + struct.pack(">H", spvc_idx)
    start = code.find(bridge_ldc)
    target = code.find(spvc_ldc)
    if target < 0:
        raise SystemExit(
            "patch-metallum-agent: Spvc loadable check not found in premain"
        )
    if start < 0:
        # No bridge ldc_w: either already NOP-patched, or a cached jar
        # carrying the old goto patch (build #40), which must be
        # converted because its branch target has no stack-map frame.
        for pc in range(target):
            if (
                code[pc] == 0x01  # aconst_null
                and pc + 6 < target
                and code[pc + 6] == 0x4D  # astore_2
                and all(
                    code[q] == 0x00
                    for q in range(pc + 1, target)
                    if q != pc + 6
                )
            ):
                return data  # already NOP-patched
            if (
                code[pc] == 0xA7  # goto
                and pc + 3 <= target
                and pc + struct.unpack(">h", code[pc + 1 : pc + 3])[0] == target
            ):
                start = pc
                break
        if start < 0:
            raise SystemExit(
                "patch-metallum-agent: premain bridge call not found; "
                "upstream agent changed, refusing to ship it unpatched"
            )
    if start > target:
        raise SystemExit("patch-metallum-agent: premain bridge call after Spvc check")
    # The call is ldc_w / invokestatic Class.forName / astore_2 / ...;
    # refuse to NOP anything that does not have that shape.
    if (
        start + 6 >= target
        or code[start + 6] != 0x4D  # astore_2
        or (code[start] == 0x13 and code[start + 3] != 0xB8)  # invokestatic
    ):
        raise SystemExit(
            "patch-metallum-agent: premain bridge call shape changed; "
            "upstream agent changed, refusing to ship it unpatched"
        )
    out = bytearray(data)
    for pc in range(start, target):
        out[code_start + pc] = 0x00  # nop
    out[code_start + start] = 0x01  # aconst_null
    out[code_start + start + 6] = 0x4D  # astore_2, kept
    return bytes(out)


DEVICE_CLASS = "classes264/com/metallum/client/metal/render/MetalDevice.class"
ENCODER_CLASS = "classes264/com/metallum/client/metal/render/MetalCommandEncoder.class"
COMPILER_CLASS = (
    "classes264/com/metallum/client/metal/render/"
    "MetalCrossShaderCompiler.class"
)
PIXEL_FORMAT_CLASS = (
    "classes264/com/metallum/client/metal/render/mtl/MTLPixelFormat.class"
)
TRANSIENT_CLASS = (
    "classes264/com/metallum/client/metal/render/MetalTransientMemory.class"
)
MTL_COMMAND_BUFFER_CLASS = (
    "classes264/com/metallum/client/metal/render/mtl/MTLCommandBuffer.class"
)
MTL_RENDER_ENCODER_CLASS = (
    "classes264/com/metallum/client/metal/render/mtl/"
    "MTLRenderCommandEncoder.class"
)

# Instruction lengths by opcode (0 = variable / wide / switch).
_OPLEN = [1] * 256
for _op in (
    0x10, 0x12, 0x15, 0x16, 0x17, 0x18, 0x19, 0x36, 0x37, 0x38, 0x39, 0x3A,
    0xA9, 0xBC,
):
    _OPLEN[_op] = 2
for _op in (
    0x11, 0x13, 0x14, 0x84, 0x99, 0x9A, 0x9B, 0x9C, 0x9D, 0x9E, 0x9F,
    0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8, 0xB2, 0xB3,
    0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xBB, 0xBD, 0xC0, 0xC1, 0xC6, 0xC7,
):
    _OPLEN[_op] = 3
_OPLEN[0xC5] = 4  # multianewarray
_OPLEN[0xB9] = _OPLEN[0xBA] = 5  # invokeinterface / invokedynamic
_OPLEN[0xC8] = _OPLEN[0xC9] = 5  # goto_w / jsr_w
_BRANCH2 = set(range(0x99, 0xA9)) | {0xC6, 0xC7}


def _utf(entries, idx):
    entry = entries[idx]
    return entry[1].decode() if entry and entry[0] == 1 else None


def _append_cp(data, new_entries):
    """Append constant-pool entries; return (data, first_new_index)."""
    entries, rest = _constant_pool(data)
    first = len(entries)
    out = bytearray(data[:8])
    out += struct.pack(">H", first + len(new_entries))
    out += data[10:rest]
    for tag, payload in new_entries:
        out.append(tag)
        if tag == 1:
            out += struct.pack(">H", len(payload)) + payload
        elif tag in (7, 8, 16, 19, 20):
            out += struct.pack(">H", payload)
        elif tag == 3:  # Integer
            out += struct.pack(">i", payload)
        else:
            out += struct.pack(">HH", *payload)
    out += data[rest:]
    return bytes(out), first


def _method_code(data, entries, method_name):
    """(code_attr_offset, code_start, code_len) for a method's Code."""
    _, i = _constant_pool(data)
    i += 6
    i += 2 + 2 * struct.unpack(">H", data[i : i + 2])[0]
    field_count = struct.unpack(">H", data[i : i + 2])[0]
    i += 2
    for _ in range(field_count):
        attr_count = struct.unpack(">H", data[i + 6 : i + 8])[0]
        i += 8
        for _ in range(attr_count):
            i += 6 + struct.unpack(">I", data[i + 2 : i + 6])[0]
    method_count = struct.unpack(">H", data[i : i + 2])[0]
    i += 2
    for _ in range(method_count):
        name = _utf(entries, struct.unpack(">H", data[i + 2 : i + 4])[0])
        attr_count = struct.unpack(">H", data[i + 6 : i + 8])[0]
        i += 8
        for _ in range(attr_count):
            attr_name = _utf(entries, struct.unpack(">H", data[i : i + 2])[0])
            attr_len = struct.unpack(">I", data[i + 2 : i + 6])[0]
            if name == method_name and attr_name == "Code":
                return i, i + 14, struct.unpack(">I", data[i + 10 : i + 14])[0]
            i += 6 + attr_len
    raise SystemExit(f"patch-metallum-agent: {method_name} Code not found")


def _adjust_stackmap(body, pc, delta):
    """Shift stack-map frames after an insertion at pc by delta bytes."""
    count = struct.unpack(">H", body[:2])[0]
    out = bytearray(body[:2])
    i = 2
    absolute = -1
    shifted = False
    for _ in range(count):
        frame_type = body[i]
        i += 1
        if frame_type < 64:  # same
            offset_delta, payload = frame_type, b""
        elif frame_type < 128:  # same_locals_1_stack_item
            offset_delta = frame_type - 64
            vtype = body[i]
            size = 3 if vtype in (7, 8) else 1
            payload = body[i : i + size]
            i += size
        elif frame_type == 247:  # same_locals_1_stack_item_extended
            offset_delta = struct.unpack(">H", body[i : i + 2])[0]
            vtype = body[i + 2]
            size = 3 if vtype in (7, 8) else 1
            payload = body[i + 2 : i + 2 + size]
            i += 2 + size
        elif 248 <= frame_type <= 254:  # chop / same_extended / append
            offset_delta = struct.unpack(">H", body[i : i + 2])[0]
            i += 2
            payload = b""
            if frame_type >= 252:  # append: frame_type - 251 locals
                for _ in range(frame_type - 251):
                    vtype = body[i]
                    size = 3 if vtype in (7, 8) else 1
                    payload += body[i : i + size]
                    i += size
        elif frame_type == 255:  # full
            offset_delta = struct.unpack(">H", body[i : i + 2])[0]
            i += 2
            start = i
            for _ in range(2):
                n = struct.unpack(">H", body[i : i + 2])[0]
                i += 2
                for _ in range(n):
                    size = 3 if body[i] in (7, 8) else 1
                    i += size
            payload = body[start:i]
        else:
            raise SystemExit(f"patch-metallum-agent: bad stack frame {frame_type}")
        absolute += offset_delta + 1
        if absolute > pc and not shifted:
            offset_delta += delta
            shifted = True
        if frame_type < 64:
            if offset_delta < 64:
                out.append(offset_delta)
            else:
                out.append(251)  # same_extended
                out += struct.pack(">H", offset_delta)
        elif frame_type < 128:
            if offset_delta < 64:
                out.append(64 + offset_delta)
                out += payload
            else:
                out.append(247)
                out += struct.pack(">H", offset_delta) + payload
        elif frame_type == 247:
            out.append(247)
            out += struct.pack(">H", offset_delta) + payload
        elif 248 <= frame_type <= 254:
            out.append(frame_type)
            out += struct.pack(">H", offset_delta) + payload
        else:
            out.append(255)
            out += struct.pack(">H", offset_delta) + payload
    out += body[i:]
    return bytes(out)


def _insert_code(data, method_name, pc, insertion, max_stack_delta=0):
    """Insert bytecode at pc in one method, fixing branches and tables."""
    entries, _ = _constant_pool(data)
    attr_off, code_start, code_len = _method_code(data, entries, method_name)
    code = bytearray(data[code_start : code_start + code_len])
    # Fix branch offsets that cross the insertion point.
    p = 0
    while p < len(code):
        op = code[p]
        if op in (0xAA, 0xAB, 0xC4):  # switch / wide: not in these methods
            raise SystemExit("patch-metallum-agent: switch/wide in patched method")
        if op in _BRANCH2:
            offset = struct.unpack(">h", code[p + 1 : p + 3])[0]
            target = p + offset
            if p < pc < target:
                offset += len(insertion)
            elif target < pc <= p:
                offset -= len(insertion)
            code[p + 1 : p + 3] = struct.pack(">h", offset)
        p += _OPLEN[op]
    if p != len(code):
        raise SystemExit("patch-metallum-agent: bytecode decode overran method")
    code[pc:pc] = insertion
    out = bytearray(data)
    # Code attribute: max_stack, code_length, code, exception table, attrs.
    if max_stack_delta:
        max_stack = struct.unpack(">H", out[attr_off + 6 : attr_off + 8])[0]
        out[attr_off + 6 : attr_off + 8] = struct.pack(
            ">H", max_stack + max_stack_delta
        )
    out[attr_off + 10 : attr_off + 14] = struct.pack(">I", len(code))
    tail = code_start + code_len
    out[code_start:tail] = code
    shift = len(insertion)
    # Exception table follows the code.
    i = code_start + len(code)
    exc_count = struct.unpack(">H", out[i : i + 2])[0]
    i += 2
    for _ in range(exc_count):
        for field in range(3):  # start_pc, end_pc, handler_pc
            value = struct.unpack(">H", out[i + 2 * field : i + 2 * field + 2])[0]
            if value > pc or (field == 1 and value == pc):
                out[i + 2 * field : i + 2 * field + 2] = struct.pack(
                    ">H", value + shift
                )
        i += 8
    # Nested attributes (LineNumberTable, StackMapTable, locals).
    attr_count = struct.unpack(">H", out[i : i + 2])[0]
    i += 2
    for _ in range(attr_count):
        attr_name = _utf(entries, struct.unpack(">H", out[i : i + 2])[0])
        attr_len = struct.unpack(">I", out[i + 2 : i + 6])[0]
        body = bytes(out[i + 6 : i + 6 + attr_len])
        if attr_name == "LineNumberTable":
            body = bytearray(body)
            for q in range(2, len(body), 4):
                start = struct.unpack(">H", body[q : q + 2])[0]
                if start >= pc:
                    body[q : q + 2] = struct.pack(">H", start + shift)
            body = bytes(body)
        elif attr_name in ("LocalVariableTable", "LocalVariableTypeTable"):
            body = bytearray(body)
            for q in range(2, len(body), 10):
                start = struct.unpack(">H", body[q : q + 2])[0]
                length = struct.unpack(">H", body[q + 2 : q + 4])[0]
                if start >= pc:
                    body[q : q + 2] = struct.pack(">H", start + shift)
                elif start < pc < start + length:
                    body[q + 2 : q + 4] = struct.pack(">H", length + shift)
            body = bytes(body)
        elif attr_name == "StackMapTable":
            body = _adjust_stackmap(body, pc, shift)
        out[i + 2 : i + 6] = struct.pack(">I", len(body))
        out[i + 6 : i + 6 + attr_len] = body
        i += 6 + len(body)
    # The Code attribute itself grew by the insertion (plus any stack-map
    # re-encoding growth, already reflected in i).
    out[attr_off + 2 : attr_off + 6] = struct.pack(">I", i - attr_off - 6)
    return bytes(out)


def _find_ref(entries, owner, name, descriptor=None):
    for idx, entry in enumerate(entries):
        if not entry or entry[0] not in (9, 10, 11):
            continue
        cls = entries[entry[1][0]]
        nat = entries[entry[1][1]]
        if not cls or cls[0] != 7 or not nat or nat[0] != 12:
            continue
        if (
            _utf(entries, cls[1]) == owner
            and _utf(entries, nat[1][0]) == name
            and (descriptor is None or _utf(entries, nat[1][1]) == descriptor)
        ):
            return idx
    return None


def patch_device_features(data: bytes) -> bytes:
    """classes264 MetalDevice: DeviceFeatures grew a 9th boolean in 26.4.

    The game jar's record is (ZZZZZZZZZ)V -- dxgiSurface, wireframe,
    shaderDrawParameters, multiDrawDirectInterleaved/Separate/Indirect,
    drawIndirect, nonZeroFirstInstance, persistentMapping -- while
    metallum still calls the 8-boolean constructor, so createDevice
    dies with NoSuchMethodError after the GPU is already recognised
    (Apple A18 Pro GPU in Mohamed's log). Append persistentMapping=false
    (Metal buffers here are not persistently mapped) before the call.
    """
    entries, _ = _constant_pool(data)
    ref = _find_ref(
        entries,
        "com/mojang/renderpearl/api/device/DeviceFeatures",
        "<init>",
    )
    if ref is None:
        raise SystemExit("patch-metallum-agent: DeviceFeatures ctor ref missing")
    nat = entries[entries[ref][1][1]]
    descriptor = _utf(entries, nat[1][1])
    if descriptor == "(ZZZZZZZZZ)V":
        return data  # already patched
    if descriptor != "(ZZZZZZZZ)V":
        raise SystemExit(
            f"patch-metallum-agent: unexpected DeviceFeatures ctor {descriptor}"
        )
    # Point the NameAndType at a new 9-boolean descriptor constant.
    data, first = _append_cp(data, [(1, b"(ZZZZZZZZZ)V")])
    entries, cp_end = _constant_pool(data)
    # Rewrite the NameAndType entry in place (same size).
    out = bytearray(data)
    # Locate the NameAndType payload by scanning the pool bytes again.
    i = 10
    idx = 1
    while idx < len(entries):
        tag = out[i]
        i += 1
        if tag == 1:
            i += 2 + struct.unpack(">H", out[i : i + 2])[0]
        elif tag in (7, 8, 16, 19, 20):
            i += 2
        elif tag in (9, 10, 11, 12, 17, 18):
            if idx == entries[ref][1][1]:
                out[i + 2 : i + 4] = struct.pack(">H", first)
            i += 4
        elif tag in (3, 4):
            i += 4
        elif tag in (5, 6):
            i += 8
            idx += 1
        elif tag == 15:
            i += 3
        idx += 1
    data = bytes(out)
    entries, _ = _constant_pool(data)
    _, code_start, code_len = _method_code(data, entries, "buildDeviceInfo")
    code = data[code_start : code_start + code_len]
    call = b"\xb7" + struct.pack(">H", ref)  # invokespecial
    pc = code.find(call)
    if pc < 0 or code.find(call, pc + 1) >= 0:
        raise SystemExit("patch-metallum-agent: DeviceFeatures call not unique")
    return _insert_code(data, "buildDeviceInfo", pc, b"\x03", max_stack_delta=1)


def patch_device_limits(data: bytes) -> bytes:
    """classes264 MetalDevice: maxTexelBufferElements is reported as 0.

    DeviceLimits gained a seventh component, maxTexelBufferElements,
    in 26.3; metallum's classes263/264 sets fill it with iconst_0.
    SectionRenderDispatcher sizes both the chunk staging buffer and
    the terrain vertex uber-buffer heap from it --
    min(maxTexelBufferElements * TERRAIN_VERTEX_TEXEL_FORMAT
    .blockSize(), 64 MiB) -- so both come out 0 bytes. With clouds
    turned off (build #44, Mohamed's log) the game booted, joined a
    world and died batching the first sections:
    "Cannot fit allocation of size 9440 into staging buffer of
    size 0" in StagingBuffer.tryAppend. The OpenGL/Vulkan backends
    report the real driver limit (GL_MAX_TEXTURE_BUFFER_SIZE /
    VkPhysicalDeviceLimits.maxTexelBufferElements, typically
    2^27) and the game caps the result at 64 MiB either way, so
    report 2^27 here too. Only SectionRenderDispatcher reads the
    value in the shipped 26.4 jar.
    """
    entries, _ = _constant_pool(data)
    ref = _find_ref(
        entries,
        "com/mojang/renderpearl/api/device/DeviceLimits",
        "<init>",
        "(IIIJIII)V",
    )
    if ref is None:
        raise SystemExit("patch-metallum-agent: DeviceLimits ctor ref missing")
    _, code_start, code_len = _method_code(data, entries, "buildDeviceInfo")
    code = data[code_start : code_start + code_len]
    call = b"\xb7" + struct.pack(">H", ref)  # invokespecial
    pc = code.find(call)
    if pc < 0 or code.find(call, pc + 1) >= 0:
        raise SystemExit("patch-metallum-agent: DeviceLimits call not unique")
    # The three int arguments before the call are
    # maxMultiDrawDirectInterleavedDrawCount, maxDrawIndirectDrawCount
    # and maxTexelBufferElements, pushed as iconst_0/iconst_1/iconst_0.
    if code[pc - 3] == 0x13:  # ldc_w: already patched
        idx = struct.unpack(">H", code[pc - 2 : pc])[0]
        entry = entries[idx]
        if entry and entry[0] == 3 and struct.unpack(">i", entry[1])[0] == (
            134217728
        ):
            return data
        raise SystemExit(
            "patch-metallum-agent: unexpected ldc_w before DeviceLimits"
        )
    if code[pc - 3 : pc] != b"\x03\x04\x03":
        raise SystemExit(
            "patch-metallum-agent: unexpected DeviceLimits arguments "
            f"{code[pc - 3 : pc].hex()}"
        )
    # No branch may land on the call itself: the insertion below
    # grows the last iconst_0 into an ldc_w, and a branch to the
    # call would land inside that instruction.
    for bpc, op, _ in _scan_code(code):
        if op in _BRANCH2:
            target = bpc + struct.unpack(">h", code[bpc + 1 : bpc + 3])[0]
            if target == pc:
                raise SystemExit(
                    "patch-metallum-agent: branch lands on DeviceLimits call"
                )
    data, first = _append_cp(data, [(3, 134217728)])
    entries, _ = _constant_pool(data)
    _, code_start, code_len = _method_code(data, entries, "buildDeviceInfo")
    out = bytearray(data)
    out[code_start + pc - 1] = 0x13  # iconst_0 -> ldc_w
    data = _insert_code(
        bytes(out), "buildDeviceInfo", pc, struct.pack(">H", first)
    )
    return data


def patch_device_debug_labels(data: bytes) -> bytes:
    """classes264 MetalDevice: GpuDebugOptions.useLabels() is gone in 26.4.1.

    26.4's GpuDebugOptions record is (logLevel, synchronousLogs,
    useLabels, useValidationLayers, shaderDebug, strictValidation);
    26.4.1 removed the useLabels component outright (the OpenGL and
    Vulkan debug helpers lost their labels boolean in the same
    change), so MetalDevice.useLabels() and isDebuggingEnabled()
    die with NoSuchMethodError inside createDevice and the game
    reports "No supported graphics backend was found" (Mohamed's
    26.4.1 log, 2026-12-17). A full reference audit of the patched
    classes264 against the official 26.4.1 client jar found this
    as the only new missing reference versus 26.4.

    useLabels only ever carried the --renderDebugLabels game flag,
    so answering false matches 26.4.1's semantics and normal 26.4
    play; debug labels stay off on 26.4 even if the flag is set.
    Each invokevirtual (3 bytes, reference in, boolean out) becomes
    pop/iconst_0/nop in place: same length, same stack height, no
    branch or stack-map frame moves. A branch landing on a call
    site would arrive without the reference the pop expects, so
    that shape fails loudly instead of patching.
    """
    entries, _ = _constant_pool(data)
    ref = _find_ref(
        entries,
        "com/mojang/renderpearl/api/device/GpuDebugOptions",
        "useLabels",
        "()Z",
    )
    if ref is None:
        raise SystemExit(
            "patch-metallum-agent: GpuDebugOptions.useLabels ref missing"
        )
    call = b"\xb6" + struct.pack(">H", ref)  # invokevirtual
    out = bytearray(data)
    sites = 0
    for _name, _desc, code_start, code_len in _method_codes(data):
        code = data[code_start : code_start + code_len]
        targets = set()
        for pc, op, _length in _scan_code(code):
            if op in _BRANCH2:
                targets.add(
                    pc + struct.unpack(">h", code[pc + 1 : pc + 3])[0]
                )
            elif op in (0xC8, 0xC9):  # goto_w / jsr_w
                targets.add(
                    pc + struct.unpack(">i", code[pc + 1 : pc + 5])[0]
                )
        for pc, op, _length in _scan_code(code):
            if op != 0xB6 or code[pc : pc + 3] != call:
                continue
            if pc in targets:
                raise SystemExit(
                    "patch-metallum-agent: branch lands on "
                    "GpuDebugOptions.useLabels call"
                )
            out[code_start + pc : code_start + pc + 3] = b"\x57\x03\x00"
            sites += 1
    if sites == 0:
        return data  # already patched; the ref stays in the pool
    if sites != 2:
        raise SystemExit(
            f"patch-metallum-agent: expected 2 useLabels calls, got {sites}"
        )
    return bytes(out)


def patch_device_explicit_depth(data: bytes) -> bytes:
    """classes264 MetalDevice: ask for explicit-depth invariance.

    HintsAndWorkarounds.isExplicitDepthRequired is Mojang's own
    Apple-GPU workaround: the Vulkan backend sets it exactly when
    PlatformUtil.isAppleSiliconMac(deviceName), and GlslCompiler
    then defines RENDERPEARL_EXPLICIT_DEPTH_INVARIANCE, which makes
    the OIT transmittance/accumulate shaders write
    gl_FragDepth = deviceDepth. Metallum reports all four hints
    false, so on Mohamed's A18 Pro the same geometry drawn again in
    the transmittance and accumulate stages does not reproduce the
    depth the bounds/cull stages wrote into the main depth target,
    and fragments fail the depth test in a regular stipple: white
    and orange dots over the player suit (the terrain behind shows
    through where accumulate was rejected) and clouds blinking in
    and out, unchanged across the pending-clear, explicit-clear and
    depth-store builds (#49/#53/#119) because none of those touched
    depth reproduction between stages. Flip the third constructor
    argument (writeToBufferIsSlow, anisotropyHasKnownIssues,
    isExplicitDepthRequired, multiDrawIndirectHasKnownIssues) to
    true, matching what Mojang does on Apple GPUs.
    """
    entries, _ = _constant_pool(data)
    ref = _find_ref(
        entries,
        "com/mojang/renderpearl/api/device/HintsAndWorkarounds",
        "<init>",
        "(ZZZZ)V",
    )
    if ref is None:
        raise SystemExit(
            "patch-metallum-agent: HintsAndWorkarounds ctor ref missing"
        )
    _, code_start, code_len = _method_code(data, entries, "buildDeviceInfo")
    code = data[code_start : code_start + code_len]
    call = b"\xb7" + struct.pack(">H", ref)  # invokespecial
    pc = code.find(call)
    if pc < 0 or code.find(call, pc + 1) >= 0:
        raise SystemExit(
            "patch-metallum-agent: HintsAndWorkarounds call not unique"
        )
    # The four boolean arguments are pushed as iconst_0 x4 directly
    # before the call; the third is isExplicitDepthRequired.
    args = code[pc - 4 : pc]
    if args == b"\x03\x03\x04\x03":
        return data  # already patched
    if args != b"\x03\x03\x03\x03":
        raise SystemExit(
            "patch-metallum-agent: unexpected HintsAndWorkarounds "
            f"arguments {args.hex()}"
        )
    out = bytearray(data)
    out[code_start + pc - 2] = 0x04  # iconst_0 -> iconst_1
    return bytes(out)


def patch_device_multidraw_indirect(data: bytes) -> bytes:
    """classes264 MetalDevice: unlock multi-draw-indirect terrain.

    Mohamed's Intel #25 log (de60bb4) counters settle where the
    frame goes: ~372k draws/s and ~386k descriptor pushes/s at
    Fabulous/RD32, ~8,700 draws per frame at his 42.7 FPS, with
    the descriptor-skip cache skipping only ~1% -- every draw
    pushes a different ChunkSection slice (a dynamic-UBO offset
    per section), so there is nothing to skip. The terrain is
    decomposed into one Java draw per section because metallum
    reports multiDrawIndirect=false, nonZeroFirstInstance=false
    and maxDrawIndirectDrawCount=1: RenderSystem
    .isMultidrawIndirectAvailable() requires
    maxDrawIndirectDrawCount > 0, nonZeroFirstInstance and no
    multiDrawIndirectHasKnownIssues hint, so the game takes the
    DrawSeparate path and FrontendRenderPass.drawMultipleIndexed
    loops in Java, setUniform + backend drawIndexed per section,
    two FFM downcalls each. The indirect path instead uploads
    chunk-section infos as an instanced vertex buffer plus a
    command buffer and issues one drawIndexedIndirect per draw
    group; metallum already implements that call (bindDrawState
    once, one native downcall, 20-byte Vk-layout commands whose
    field order matches MTLDrawIndexedPrimitivesIndirectArguments)
    and PerInstance vertex step, and Metal supports baseInstance
    in indirect commands, so reporting the features is honest.
    Flip multiDrawIndirect (6th) and nonZeroFirstInstance (8th)
    in the 9-boolean DeviceFeatures (after patch_device_features
    appended persistentMapping) and grow maxDrawIndirectDrawCount
    from iconst_1 to 65536, the same ldc_w growth
    patch_device_limits uses for maxTexelBufferElements. Runs
    after both of those patches; each half is idempotent.
    """
    entries, _ = _constant_pool(data)
    ref = _find_ref(
        entries,
        "com/mojang/renderpearl/api/device/DeviceFeatures",
        "<init>",
        "(ZZZZZZZZZ)V",
    )
    if ref is None:
        raise SystemExit(
            "patch-metallum-agent: 9-boolean DeviceFeatures ref missing"
        )
    _, code_start, code_len = _method_code(data, entries, "buildDeviceInfo")
    code = data[code_start : code_start + code_len]
    call = b"\xb7" + struct.pack(">H", ref)  # invokespecial
    pc = code.find(call)
    if pc < 0 or code.find(call, pc + 1) >= 0:
        raise SystemExit("patch-metallum-agent: DeviceFeatures call not unique")
    args = code[pc - 9 : pc]
    if args == b"\x03\x03\x04\x04\x04\x03\x04\x03\x03":
        out = bytearray(data)
        out[code_start + pc - 4] = 0x04  # multiDrawIndirect
        out[code_start + pc - 2] = 0x04  # nonZeroFirstInstance
        data = bytes(out)
    elif args != b"\x03\x03\x04\x04\x04\x04\x04\x04\x03":
        raise SystemExit(
            "patch-metallum-agent: unexpected DeviceFeatures "
            f"arguments {args.hex()}"
        )
    entries, _ = _constant_pool(data)
    ref = _find_ref(
        entries,
        "com/mojang/renderpearl/api/device/DeviceLimits",
        "<init>",
        "(IIIJIII)V",
    )
    if ref is None:
        raise SystemExit("patch-metallum-agent: DeviceLimits ctor ref missing")
    _, code_start, code_len = _method_code(data, entries, "buildDeviceInfo")
    code = data[code_start : code_start + code_len]
    call = b"\xb7" + struct.pack(">H", ref)  # invokespecial
    pc = code.find(call)
    if pc < 0 or code.find(call, pc + 1) >= 0:
        raise SystemExit("patch-metallum-agent: DeviceLimits call not unique")
    # After patch_device_limits the three int arguments are
    # iconst_0 (maxMultiDrawDirectInterleavedDrawCount), iconst_1
    # (maxDrawIndirectDrawCount), ldc_w 134217728
    # (maxTexelBufferElements). Already patched here they are
    # iconst_0, ldc_w 65536, ldc_w 134217728.
    if (
        code[pc - 7] == 0x03
        and code[pc - 6] == 0x13
        and code[pc - 3] == 0x13
    ):
        idx = struct.unpack(">H", code[pc - 5 : pc - 3])[0]
        entry = entries[idx]
        if entry and entry[0] == 3 and struct.unpack(">i", entry[1])[0] == 65536:
            return data
        raise SystemExit(
            "patch-metallum-agent: unexpected ldc_w maxDrawIndirectDrawCount"
        )
    if code[pc - 5 : pc - 2] != b"\x03\x04\x13":
        raise SystemExit(
            "patch-metallum-agent: unexpected DeviceLimits tail "
            f"{code[pc - 7 : pc].hex()}"
        )
    # Growing the iconst_1 into an ldc_w inserts two bytes at the
    # texel ldc_w; a branch landing exactly there would land on
    # the inserted index instead of the moved instruction.
    for bpc, op, _ in _scan_code(code):
        if op in _BRANCH2:
            target = bpc + struct.unpack(">h", code[bpc + 1 : bpc + 3])[0]
            if target == pc - 3:
                raise SystemExit(
                    "patch-metallum-agent: branch lands on DeviceLimits tail"
                )
    data, first = _append_cp(data, [(3, 65536)])
    entries, _ = _constant_pool(data)
    _, code_start, code_len = _method_code(data, entries, "buildDeviceInfo")
    out = bytearray(data)
    out[code_start + pc - 4] = 0x13  # iconst_1 -> ldc_w
    return _insert_code(
        bytes(out), "buildDeviceInfo", pc - 3, struct.pack(">H", first)
    )


def patch_clear_value(data: bytes) -> bytes:
    """classes264 MetalCommandEncoder: Attachment.clearValue changed in 26.4.

    Metallum expects clearValue()Ljava/lang/Object; holding an
    Optional<Vector4fc> for colour and an OptionalDouble for depth.
    The 26.4 game jar returns a ClearValue record (color, depth,
    stencil) or null, so the first render pass would die with
    NoSuchMethodError once DeviceFeatures is fixed. Convert at the
    two call sites: colour becomes Optional.ofNullable(clear.color()),
    depth becomes OptionalDouble.of(clear.depth()).
    """
    entries, _ = _constant_pool(data)
    ref = _find_ref(
        entries,
        "com/mojang/renderpearl/api/commands/RenderPassDescriptor$Attachment",
        "clearValue",
    )
    if ref is None:
        raise SystemExit("patch-metallum-agent: clearValue ref missing")
    nat = entries[entries[ref][1][1]]
    descriptor = _utf(entries, nat[1][1])
    clear_desc = (
        "()Lcom/mojang/renderpearl/api/commands/"
        "RenderPassDescriptor$Attachment$ClearValue;"
    )
    if descriptor == clear_desc:
        return data  # already patched
    if descriptor != "()Ljava/lang/Object;":
        raise SystemExit(f"patch-metallum-agent: unexpected clearValue {descriptor}")
    # Append constants: new descriptor, ClearValue.color/depth refs,
    # Optional.ofNullable and OptionalDouble.of refs.
    clear_cls = (
        "com/mojang/renderpearl/api/commands/"
        "RenderPassDescriptor$Attachment$ClearValue"
    )
    new = [
        (1, clear_desc.encode()),  # 0 descriptor
        (1, clear_cls.encode()),  # 1
        (7, 0),  # 2 class, patched below
        (1, b"color"),  # 3
        (1, b"()Lorg/joml/Vector4fc;"),  # 4
        (12, (0, 0)),  # 5 nameandtype color
        (10, (0, 0)),  # 6 methodref color
        (1, b"depth"),  # 7
        (1, b"()F"),  # 8
        (12, (0, 0)),  # 9 nameandtype depth
        (10, (0, 0)),  # 10 methodref depth
        (1, b"java/util/Optional"),  # 11
        (7, 0),  # 12
        (1, b"ofNullable"),  # 13
        (1, b"(Ljava/lang/Object;)Ljava/util/Optional;"),  # 14
        (12, (0, 0)),  # 15
        (10, (0, 0)),  # 16
        (1, b"java/util/OptionalDouble"),  # 17
        (7, 0),  # 18
        (1, b"of"),  # 19
        (1, b"(D)Ljava/util/OptionalDouble;"),  # 20
        (12, (0, 0)),  # 21
        (10, (0, 0)),  # 22
    ]
    data, first = _append_cp(data, new)
    # Fill in the placeholder indices now that `first` is known.
    entries, _ = _constant_pool(data)
    fixes = {
        first + 2: (7, first + 1),
        first + 5: (12, (first + 3, first + 4)),
        first + 6: (10, (first + 2, first + 5)),
        first + 9: (12, (first + 7, first + 8)),
        first + 10: (10, (first + 2, first + 9)),
        first + 12: (7, first + 11),
        first + 15: (12, (first + 13, first + 14)),
        first + 16: (10, (first + 12, first + 15)),
        first + 18: (7, first + 17),
        first + 21: (12, (first + 19, first + 20)),
        first + 22: (10, (first + 18, first + 21)),
    }
    out = bytearray(data)
    i = 10
    idx = 1
    while idx < len(entries):
        tag = out[i]
        start = i
        i += 1
        if tag == 1:
            i += 2 + struct.unpack(">H", out[i : i + 2])[0]
        elif tag in (7, 8, 16, 19, 20):
            if idx in fixes:
                out[i : i + 2] = struct.pack(">H", fixes[idx][1])
            i += 2
        elif tag in (9, 10, 11, 12, 17, 18):
            if idx == entries[ref][1][1]:
                out[i + 2 : i + 4] = struct.pack(">H", first)
            if idx in fixes:
                out[i : i + 4] = struct.pack(">HH", *fixes[idx][1])
            i += 4
        elif tag in (3, 4):
            i += 4
        elif tag in (5, 6):
            i += 8
            idx += 1
        elif tag == 15:
            i += 3
        idx += 1
    data = bytes(out)
    entries, _ = _constant_pool(data)
    _, code_start, code_len = _method_code(data, entries, "createRenderPass")
    code = data[code_start : code_start + code_len]
    # The two checkcasts after clearValue(): Optional, then OptionalDouble.
    optional_cls = None
    optional_double_cls = None
    for idx, entry in enumerate(entries):
        if entry and entry[0] == 7:
            name = _utf(entries, entry[1])
            if name == "java/util/Optional" and optional_cls is None:
                optional_cls = idx
            elif name == "java/util/OptionalDouble" and optional_double_cls is None:
                optional_double_cls = idx
    colour_pc = code.find(b"\xc0" + struct.pack(">H", optional_cls))
    depth_pc = code.find(b"\xc0" + struct.pack(">H", optional_double_cls))
    if colour_pc < 0 or depth_pc < 0 or colour_pc > depth_pc:
        raise SystemExit("patch-metallum-agent: clearValue checkcasts not found")
    # Depth first so the colour insertion does not move its pc.
    out = bytearray(data)
    _, cs, _ = _method_code(bytes(out), entries, "createRenderPass")
    out[cs + depth_pc : cs + depth_pc + 3] = b"\xb8" + struct.pack(
        ">H", first + 22
    )
    data = _insert_code(
        bytes(out),
        "createRenderPass",
        depth_pc,
        b"\xb6" + struct.pack(">H", first + 10) + b"\x8d",  # depth(); f2d
    )
    out = bytearray(data)
    entries, _ = _constant_pool(data)
    _, cs, _ = _method_code(data, entries, "createRenderPass")
    out[cs + colour_pc : cs + colour_pc + 3] = b"\xb8" + struct.pack(
        ">H", first + 16
    )
    data = _insert_code(
        bytes(out),
        "createRenderPass",
        colour_pc,
        b"\xb6" + struct.pack(">H", first + 6),  # color()
    )
    return data


# ---------------------------------------------------------------------------
# Minecraft 26.4 audit fixes.
#
# Metallum's classes264 set was built against an earlier 26.4 snapshot.
# Auditing every classes264 class against the shipped 26.4 client jar
# (interface implementations, method/field references and class
# references) found, beyond DeviceFeatures/clearValue above:
#
#   * GpuDevice.createSurface gained a boolean DXGI flag, so MetalDevice
#     died with AbstractMethodError at Minecraft.<init> (Mohamed's
#     build #42 log) even though Metal and the GPU were recognised.
#   * GpuSurface.isDXGI() is new; MetalSurface does not implement it.
#   * CommandEncoder.clearStencilTexture(GpuTexture, byte) is new;
#     MetalCommandEncoder does not implement it.
#   * RenderPass gained layout(), activeSubpass(), nextSubpass(),
#     setViewport(int,int,int,int), setUniform(String, GpuTextureView)
#     (input attachments) and a drawMultipleIndexed(Collection,
#     Collection, Object) without index-buffer parameters;
#     MetalRenderPassHandle implements none of them, and the old
#     5-argument drawMultipleIndexed reads Draw.slot()/vertexBuffer()/
#     indexBuffer()/indexType(), which no longer exist.
#   * RenderPassBackend gained nextSubpass() and setViewport(...);
#     MetalRenderPass implements neither.
#   * RenderPassDescriptor.colorAttachments()/depthAttachment() are
#     gone; the descriptor carries one attachments list aligned with
#     its RenderPassLayout, so createRenderPass would have died with
#     NoSuchMethodError on the first render pass.
#   * MetalRenderPass.<clinit> reads SharedConstants.IS_RUNNING_IN_IDE,
#     which no longer exists (it only feeds the VALIDATION flag).
#   * MetalCompiledRenderPipeline hardcoded the pipeline colour
#     format to RGBA8Unorm (the format moved to the subpass layout
#     in 26.4) and both blend operations to Add, so the R32_FLOAT
#     water-mask pipeline failed to create and BlendFunction.MAX
#     summed instead of taking the max.
#
# The fixes add the missing methods/fields/interface to the metallum
# classes at build time. Anything with real logic delegates to a small
# helper class, AmethystMetal264Compat, compiled against the 26.4
# client jar and embedded below as base64; the agent collects
# classes264 entries by scanning the jar, so the extra class is
# defined into the game classloader with the rest of the set. Added
# methods are straight-line delegations (no branches), so they need
# no StackMapTable. Every step is idempotent so cached jars can be
# patched again safely, and each step fails loudly if the expected
# shape is not found.

SURFACE_CLASS = "classes264/com/metallum/client/metal/render/MetalSurface.class"
RENDER_PASS_CLASS = (
    "classes264/com/metallum/client/metal/render/MetalRenderPass.class"
)
HANDLE_CLASS = (
    "classes264/com/metallum/client/metal/render/"
    "MetalCommandEncoder$MetalRenderPassHandle.class"
)
FENCE_CLASS = (
    "classes264/com/metallum/client/metal/render/MetalFence.class"
)
PIPELINE_CLASS = (
    "classes264/com/metallum/client/metal/render/"
    "MetalCompiledRenderPipeline.class"
)
HELPER_CLASS = (
    "classes264/com/metallum/client/metal/render/AmethystMetal264Compat.class"
)
HELPER_NAME = "com/metallum/client/metal/render/AmethystMetal264Compat"
# AmethystMetal264Compat.class (Java 25, compiled against the official
# 26.4.1 client jar and the patched classes264 set).
HELPER_B64 = (
    "yv66vgAAAEUGFwoAAgADBwAEDAAFAAYBABBqYXZhL2xhbmcvT2JqZWN0AQAGPGluaXQ+AQADKClW"
    "CgAIAAkHAAoMAAsADAEAOWNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL2JyaWRnZS9N"
    "ZXRhbE5hdGl2ZUJyaWRnZQEADGlzTnVsbEhhbmRsZQEAJChMamF2YS9sYW5nL2ZvcmVpZ24vTWVt"
    "b3J5U2VnbWVudDspWggADgEAFG1heGltdW1EcmF3YWJsZUNvdW50CgAQABEHABIMABMAFAEAN2Nv"
    "bS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL0FtZXRoeXN0TWV0YWwyNjRDb21wYXQBAAhz"
    "ZWxlY3RvcgEANShMamF2YS9sYW5nL1N0cmluZzspTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNl"
    "Z21lbnQ7CgAQABYMABcAGAEAC21zZ1NlbmRMb25nAQBFKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1v"
    "cnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OylKBQAAAAAAAAADCAAc"
    "AQAYc2V0TWF4aW11bURyYXdhYmxlQ291bnQ6CgAQAB4MAB8AIAEAD21zZ1NlbmRWb2lkTG9uZwEA"
    "RihMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMamF2YS9sYW5nL2ZvcmVpZ24vTWVt"
    "b3J5U2VnbWVudDtKKVYJACIAIwcAJAwAJQAmAQAQamF2YS9sYW5nL1N5c3RlbQEAA2VycgEAFUxq"
    "YXZhL2lvL1ByaW50U3RyZWFtOxIAAAAoDAApACoBABdtYWtlQ29uY2F0V2l0aENvbnN0YW50cwEA"
    "FihKSilMamF2YS9sYW5nL1N0cmluZzsKACwALQcALgwALwAwAQATamF2YS9pby9QcmludFN0cmVh"
    "bQEAB3ByaW50bG4BABUoTGphdmEvbGFuZy9TdHJpbmc7KVYHADIBABNqYXZhL2xhbmcvVGhyb3dh"
    "YmxlCgA0ADUHADYMADcAOAEAEGphdmEvbGFuZy9TdHJpbmcBAAd2YWx1ZU9mAQAmKExqYXZhL2xh"
    "bmcvT2JqZWN0OylMamF2YS9sYW5nL1N0cmluZzsSAAEAOgwAKQA7AQAmKExqYXZhL2xhbmcvU3Ry"
    "aW5nOylMamF2YS9sYW5nL1N0cmluZzsHAD0BACJqYXZhL2xhbmcvSWxsZWdhbEFyZ3VtZW50RXhj"
    "ZXB0aW9uCAA/AQAlTWV0YWwgZG9lcyBub3Qgc3VwcG9ydCBhIERYR0kgc3VyZmFjZQoAPABBDAAF"
    "ADAKAEMARAcARQwARgBHAQAsY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxE"
    "ZXZpY2UBAA1jcmVhdGVTdXJmYWNlAQBVKEpMamF2YS91dGlsL2Z1bmN0aW9uL0Jvb2xlYW5TdXBw"
    "bGllcjspTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2RldmljZS9HcHVTdXJmYWNlOwoASQBK"
    "BwBLDABMAE0BADhjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQYXNz"
    "RGVzY3JpcHRvcgEAC2F0dGFjaG1lbnRzAQASKClMamF2YS91dGlsL0xpc3Q7CwBPAFAHAFEMAFIA"
    "UwEADmphdmEvdXRpbC9MaXN0AQAHaXNFbXB0eQEAAygpWgsATwBVDABWAE0BAAJvZgoASQBYDABZ"
    "AFoBAAZsYXlvdXQBADgoKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9SZW5k"
    "ZXJQYXNzTGF5b3V0OwoAXABdBwBeDABfAE0BADRjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9w"
    "aXBlbGluZS9SZW5kZXJQYXNzTGF5b3V0AQAJc3VicGFzc2VzCgBcAGEMAGIAYwEAB3N1YnBhc3MB"
    "AEEoSSlMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvUmVuZGVyUGFzc0xheW91"
    "dCRTdWJwYXNzOwoAZQBmBwBnDABoAGkBADxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBl"
    "bGluZS9SZW5kZXJQYXNzTGF5b3V0JFN1YnBhc3MBABBjb2xvckF0dGFjaG1lbnRzAQAoKClMaXQv"
    "dW5pbWkvZHNpL2Zhc3R1dGlsL2J5dGVzL0J5dGVMaXN0OwcAawEAE2phdmEvdXRpbC9BcnJheUxp"
    "c3QKAGoAAwsAbgBvBwBwDABxAHIBACRpdC91bmltaS9kc2kvZmFzdHV0aWwvYnl0ZXMvQnl0ZUxp"
    "c3QBAARzaXplAQADKClJCwBuAHQMAHUAdgEAB2dldEJ5dGUBAAQoSSlCCwBPAG8LAE8AeQwAegB7"
    "AQADZ2V0AQAVKEkpTGphdmEvbGFuZy9PYmplY3Q7BwB9AQBDY29tL21vamFuZy9yZW5kZXJwZWFy"
    "bC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0b3IkQXR0YWNobWVudAsATwB/DACAAIEB"
    "AANhZGQBABUoTGphdmEvbGFuZy9PYmplY3Q7KVoKAFwAgwwAhABNAQARYXR0YWNobWVudEZvcm1h"
    "dHMHAIYBACRjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9HcHVGb3JtYXQKAIUAiAwAiQBTAQAO"
    "aGFzQ29sb3JBc3BlY3QKABAAiwwAjACNAQAPZGVwdGhBdHRhY2htZW50AQCBKExjb20vbW9qYW5n"
    "L3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQYXNzRGVzY3JpcHRvcjspTGNvbS9tb2ph"
    "bmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yJEF0dGFjaG1l"
    "bnQ7CgB8AI8MAJAAkQEAC3RleHR1cmVWaWV3AQA2KClMY29tL21vamFuZy9yZW5kZXJwZWFybC9h"
    "cGkvdGV4dHVyZXMvR3B1VGV4dHVyZVZpZXc7CgB8AJMMAJQAUwEABGxvYWQKAHwAlgwAlwBTAQAF"
    "c3RvcmUKAHwAmQwABQCaAQCJKExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9H"
    "cHVUZXh0dXJlVmlldztaWkxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5k"
    "ZXJQYXNzRGVzY3JpcHRvciRBdHRhY2htZW50JENsZWFyVmFsdWU7KVYKAGUAnAwAnQByAQAWZGVw"
    "dGhTdGVuY2lsQXR0YWNobWVudAoAhQCfDACgAFMBAA5oYXNEZXB0aEFzcGVjdAsAbgCiDACjAKQB"
    "AAhjb250YWlucwEABChCKVoKAGUApgwApwBpAQAQaW5wdXRBdHRhY2htZW50cwoAEACpDACqAKsB"
    "AAl1c2VkTGF0ZXIBADsoTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL1JlbmRl"
    "clBhc3NMYXlvdXQ7SUkpWgoAEACtDACuAK8BABNtYXliZUNyb3NzRnJhbWVXYWl0AQCJKExjb20v"
    "bWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbW1hbmRFbmNvZGVyJE1ldGFsUmVu"
    "ZGVyUGFzc0hhbmRsZTtMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVy"
    "UGFzc0Rlc2NyaXB0b3I7KVYKABAAsQwAsgCzAQAVdHJhY2tTa3lDbG91ZHNUYXJnZXRzAQA9KExj"
    "b20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQYXNzRGVzY3JpcHRvcjsp"
    "VgkAtQC2BwC3DAC4ALkBAEpjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENv"
    "bW1hbmRFbmNvZGVyJE1ldGFsUmVuZGVyUGFzc0hhbmRsZQEACmRlc2NyaXB0b3IBADpMY29tL21v"
    "amFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0b3I7CQC1ALsM"
    "AFkAvAEANkxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9SZW5kZXJQYXNzTGF5"
    "b3V0OwkAtQC+DAC/AMABABNjdXJyZW50U3VicGFzc0luZGV4AQABSQkAtQDCDADDAMQBABBjbGVh"
    "cmVkQ29sb3JNYXNrAQABSgkAtQDGDADHAMgBAAxkZXB0aENsZWFyZWQBAAFaCQC1AMoMAMsAyAEA"
    "CGhhc0NsZWFyCwBPAM0MAM4AzwEACGl0ZXJhdG9yAQAWKClMamF2YS91dGlsL0l0ZXJhdG9yOwsA"
    "0QDSBwDTDADUAFMBABJqYXZhL3V0aWwvSXRlcmF0b3IBAAdoYXNOZXh0CwDRANYMANcA2AEABG5l"
    "eHQBABQoKUxqYXZhL2xhbmcvT2JqZWN0OwoAfADaDADbANwBAApjbGVhclZhbHVlAQBSKClMY29t"
    "L21vamFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0b3IkQXR0"
    "YWNobWVudCRDbGVhclZhbHVlOwkAtQDeDADfAOABAAhkZWxlZ2F0ZQEAMkxjb20vbWV0YWxsdW0v"
    "Y2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFJlbmRlclBhc3M7CQDiAOMHAOQMAOUA5gEAMGNvbS9t"
    "ZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFzcwEAEnNlY29uZENvbG9y"
    "VGV4dHVyZQEANExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJl"
    "VmlldzsJAOIA6AwA6QDqAQALY2xlYXJDb2xvcjIBABRMb3JnL2pvbWwvVmVjdG9yNGZjOwkA4gDs"
    "DADtAMgBABJhbWV0aHlzdENvbG91cmxlc3MJAOIA7wwA8ADIAQAJY29sb3JMb2FkCQDiAPIMAPMA"
    "yAEACmNvbG9yU3RvcmUJAOIA9QwA9gDIAQAJZGVwdGhMb2FkCQDiAPgMAPkAyAEACmRlcHRoU3Rv"
    "cmUKABAA+wwA/AD9AQASYXBwbHlQZW5kaW5nQ2xlYXJzAQA1KExjb20vbWV0YWxsdW0vY2xpZW50"
    "L21ldGFsL3JlbmRlci9NZXRhbFJlbmRlclBhc3M7KVYJAOIA/wwBAADqAQAKY2xlYXJDb2xvcgkA"
    "4gECDAEDAMgBABFjbGVhckRlcHRoRW5hYmxlZAkA4gEFDAEGAOYBAAxjb2xvclRleHR1cmUJAOIB"
    "CAwBCQDmAQAMZGVwdGhUZXh0dXJlCgAQAQsMAQwBDQEADmVmZmVjdGl2ZVN0b3JlAQCAKExjb20v"
    "bW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9SZW5kZXJQYXNzTGF5b3V0O0lJTGNvbS9t"
    "b2phbmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yJEF0dGFj"
    "aG1lbnQ7KVoJAOIBDwwBEADIAQAKc2Vjb25kTG9hZAkA4gESDAETAMgBAAtzZWNvbmRTdG9yZQoB"
    "FQEWBwEXDAEYARkBAE5jb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQ"
    "YXNzRGVzY3JpcHRvciRBdHRhY2htZW50JENsZWFyVmFsdWUBAAVjb2xvcgEAFigpTG9yZy9qb21s"
    "L1ZlY3RvcjRmYzsLAG4AUAkA4gEcDAEdAR4BAA5jb21tYW5kRW5jb2RlcgEANkxjb20vbWV0YWxs"
    "dW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbW1hbmRFbmNvZGVyOwkBIAEhBwEiDAEjASQB"
    "ADRjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbW1hbmRFbmNvZGVyAQAS"
    "cGVuZGluZ0NvbG9yQ2xlYXJzAQAPTGphdmEvdXRpbC9NYXA7CwEmAScHASgMASkBKgEAMmNvbS9t"
    "b2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVRleHR1cmVWaWV3AQAHdGV4dHVyZQEA"
    "MigpTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVRleHR1cmU7CwEsAS0H"
    "AS4MAS8BMAEADWphdmEvdXRpbC9NYXABAAZyZW1vdmUBACYoTGphdmEvbGFuZy9PYmplY3Q7KUxq"
    "YXZhL2xhbmcvT2JqZWN0OwcBMgEAEm9yZy9qb21sL1ZlY3RvcjRmYwkBIAE0DAE1ASQBABJwZW5k"
    "aW5nRGVwdGhDbGVhcnMHATcBABBqYXZhL2xhbmcvRG91YmxlCgE2ATkMAToBOwEAC2RvdWJsZVZh"
    "bHVlAQADKClECQDiAT0MAT4BPwEAD2NsZWFyRGVwdGhWYWx1ZQEAAUQJAUEBQgcBQwwBRAFFAQA1"
    "Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxUcmFuc2llbnRNZW1vcnkBABFj"
    "cHVCbG9ja0FsbG9jYXRvcgEAPUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2JhY2tlbmQvdXRpbC9U"
    "cmFuc2llbnRCbG9ja0FsbG9jYXRvcjsKAUcBSAcBSQwBSgFLAQA7Y29tL21vamFuZy9yZW5kZXJw"
    "ZWFybC9iYWNrZW5kL3V0aWwvVHJhbnNpZW50QmxvY2tBbGxvY2F0b3IBAAZyb3RhdGUBABYoKUxq"
    "YXZhL2xhbmcvUnVubmFibGU7CQFBAU0MAU4BRQEAEWdwdUJsb2NrQWxsb2NhdG9yCQFBAVAMAVEB"
    "HgEAB2VuY29kZXIJASABUwwBVAFVAQAMZGVzdHJveVF1ZXVlAQA4TGNvbS9tZXRhbGx1bS9jbGll"
    "bnQvbWV0YWwvcmVuZGVyL01ldGFsRGVzdHJ1Y3Rpb25RdWV1ZTsKAVcBWAcBWQwAgAFaAQA2Y29t"
    "L21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxEZXN0cnVjdGlvblF1ZXVlAQAXKExq"
    "YXZhL2xhbmcvUnVubmFibGU7KVYKAVwBXQcBXgwBXwFgAQAOamF2YS9sYW5nL01hdGgBAANtaW4B"
    "AAUoSUkpSQoBXAFiDAFjAWABAANtYXgKABABZQwBZgD9AQAXbWF0ZXJpYWxpemVQZW5kaW5nQ2xl"
    "YXIJABABaAwBaQDIAQAWZXh0cmFBdHRhY2htZW50c0xvZ2dlZBIAAgFrDAApAWwBABUoSSlMamF2"
    "YS9sYW5nL1N0cmluZzsKARUBbgwBbwFwAQAFZGVwdGgBAAMoKUYKASABcgwBcwAGAQAKZW5kRW5j"
    "b2RlcgkBdQF2BwF3DAF4AXkBAB9qYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50AQAETlVM"
    "TAEAIUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwkBIAF7DAF8AXkBAB1hbWV0aHlz"
    "dFNlY29uZENvbG9yQXR0YWNobWVudAoA4gF+DAF/AAYBABZpbnZhbGlkYXRlRW5jb2RlclN0YXRl"
    "CgDiAYEMAYIBgwEAC2JpbmRUZXh0dXJlAQB5KExqYXZhL2xhbmcvU3RyaW5nO0xjb20vbW9qYW5n"
    "L3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlVmlldztMY29tL21vamFuZy9yZW5k"
    "ZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1U2FtcGxlcjspVgkAEAGFDAGGASQBAA5JTlBVVF9TQU1Q"
    "TEVSUwkA4gGIDAGJAYoBAAZkZXZpY2UBAC5MY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5k"
    "ZXIvTWV0YWxEZXZpY2U7EgADAYwMAY0BjgEABWFwcGx5AQAfKClMamF2YS91dGlsL2Z1bmN0aW9u"
    "L0Z1bmN0aW9uOwsBLAGQDAGRAZIBAA9jb21wdXRlSWZBYnNlbnQBAEMoTGphdmEvbGFuZy9PYmpl"
    "Y3Q7TGphdmEvdXRpbC9mdW5jdGlvbi9GdW5jdGlvbjspTGphdmEvbGFuZy9PYmplY3Q7BwGUAQAu"
    "Y29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1U2FtcGxlcgsBlgDNBwGXAQAU"
    "amF2YS91dGlsL0NvbGxlY3Rpb24HAZkBADNjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21t"
    "YW5kcy9SZW5kZXJQYXNzJERyYXcKAZgBmwwBnAGdAQAXdW5pZm9ybVVwbG9hZGVyQ29uc3VtZXIB"
    "ACEoKUxqYXZhL3V0aWwvZnVuY3Rpb24vQmlDb25zdW1lcjsLAZ8BoAcBoQwBogGjAQAdamF2YS91"
    "dGlsL2Z1bmN0aW9uL0JpQ29uc3VtZXIBAAZhY2NlcHQBACcoTGphdmEvbGFuZy9PYmplY3Q7TGph"
    "dmEvbGFuZy9PYmplY3Q7KVYKAZgBpQwBpgByAQAKaW5kZXhDb3VudAoBmAGoDAGpAHIBAApmaXJz"
    "dEluZGV4CgGYAasMAawAcgEACmJhc2VWZXJ0ZXgKAOIBrgwBrwGwAQALZHJhd0luZGV4ZWQBAAgo"
    "SUlJSUkpVgkA4gGyDAGzAbQBAAh1bmlmb3JtcwEAE0xqYXZhL3V0aWwvSGFzaE1hcDsKAbYBtwcB"
    "uAwBuQG6AQBMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxDb21waWxlZFJl"
    "bmRlclBpcGVsaW5lJFJlc291cmNlQmluZGluZwEABG5hbWUBABQoKUxqYXZhL2xhbmcvU3RyaW5n"
    "OwoBvAG9BwG+DAB6ATABABFqYXZhL3V0aWwvSGFzaE1hcAcBwAEAMWNvbS9tb2phbmcvcmVuZGVy"
    "cGVhcmwvYXBpL2J1ZmZlcnMvR3B1QnVmZmVyU2xpY2UHAcIBAB9qYXZhL2xhbmcvSWxsZWdhbFN0"
    "YXRlRXhjZXB0aW9uEgAEADoKAcEAQQoBtgHGDAHHAcgBABF0ZXhlbEJ1ZmZlckZvcm1hdAEAKCgp"
    "TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL0dwdUZvcm1hdDsSAAUAOgoBvwHLDAHMAc0BAAZi"
    "dWZmZXIBADAoKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9idWZmZXJzL0dwdUJ1ZmZlcjsH"
    "Ac8BAC9jb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbEdwdUJ1ZmZlcgoB0QHS"
    "BwHTDAHUAdUBADNjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUGl4ZWxG"
    "b3JtYXQBAARmcm9tAQBdKExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9HcHVGb3JtYXQ7KUxj"
    "b20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUGl4ZWxGb3JtYXQ7CQHRAdcM"
    "AdgAxAEABXZhbHVlCgCFAdoMAdsAcgEACWJsb2NrU2l6ZQoBvwHdDAHeAd8BAAZsZW5ndGgBAAMo"
    "KUoSAAYB4QwAKQHiAQA5KExqYXZhL2xhbmcvU3RyaW5nO0pMamF2YS9sYW5nL1N0cmluZzspTGph"
    "dmEvbGFuZy9TdHJpbmc7CgHOAeQMAeUB5gEADG5hdGl2ZUhhbmRsZQEAIygpTGphdmEvbGFuZy9m"
    "b3JlaWduL01lbW9yeVNlZ21lbnQ7CwF1AegMAekB3wEAB2FkZHJlc3MJABAB6wwB7AHtAQAPZmFz"
    "dFRleGVsQnVmZmVyAQAxTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsR3B1"
    "QnVmZmVyOwkAEAHvDAHwAMQBAA9mYXN0VGV4ZWxIYW5kbGUJABAB8gwB8wDEAQAUZmFzdFRleGVs"
    "UGl4ZWxGb3JtYXQKAb8B9QwB9gHfAQAGb2Zmc2V0CQAQAfgMAfkAxAEAD2Zhc3RUZXhlbE9mZnNl"
    "dAkAEAH7DAH8AMQBAA5mYXN0VGV4ZWxDb3VudAkAEAH+DAH/AXkBAA1mYXN0VGV4ZWxWaWV3CgG2"
    "AgEMAgIAcgEADGJpbmRpbmdJbmRleAoBtgIEDAIFAHIBAAlzdGFnZU1hc2sKABACBwwCCAIJAQAN"
    "ZGVzY1VuY2hhbmdlZAEAaShMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01U"
    "TFJlbmRlckNvbW1hbmRFbmNvZGVyO0lJSUxqYXZhL2xhbmcvT2JqZWN0O0xqYXZhL2xhbmcvT2Jq"
    "ZWN0O0opWgoCCwIMBwINDAIOAg8BADxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9t"
    "dGwvTVRMUmVuZGVyQ29tbWFuZEVuY29kZXIBAApzZXRUZXh0dXJlAQAmKExqYXZhL2xhbmcvZm9y"
    "ZWlnbi9NZW1vcnlTZWdtZW50O0pJKVYKAhECEgcCEwwANwIUAQAOamF2YS9sYW5nL0xvbmcBABMo"
    "SilMamF2YS9sYW5nL0xvbmc7CwBPAhYMAFYCFwEAWihMamF2YS9sYW5nL09iamVjdDtMamF2YS9s"
    "YW5nL09iamVjdDtMamF2YS9sYW5nL09iamVjdDtMamF2YS9sYW5nL09iamVjdDspTGphdmEvdXRp"
    "bC9MaXN0OwkAEAIZDAIaASQBAAtURVhFTF9WSUVXUxIABwGMBwIdAQAXamF2YS91dGlsL0xpbmtl"
    "ZEhhc2hNYXAKAhwBvQoACAIgDAIhAiIBACNtZXRhbGx1bV9jcmVhdGVfYnVmZmVyX3RleHR1cmVf"
    "dmlldwEASShMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtKSkpKSilMamF2YS9sYW5n"
    "L2ZvcmVpZ24vTWVtb3J5U2VnbWVudDsKAhwCJAwCJQImAQADcHV0AQA4KExqYXZhL2xhbmcvT2Jq"
    "ZWN0O0xqYXZhL2xhbmcvT2JqZWN0OylMamF2YS9sYW5nL09iamVjdDsJABACKAwCKQDAAQAOdGV4"
    "ZWxWaWV3Q291bnQKABACKwwCLAD9AQAPZXZpY3RUZXhlbFZpZXdzEgAIADoLASwCLwwCMAIxAQAI"
    "ZW50cnlTZXQBABEoKUxqYXZhL3V0aWwvU2V0OwsCMwDNBwI0AQANamF2YS91dGlsL1NldAcCNgEA"
    "E2phdmEvdXRpbC9NYXAkRW50cnkLAjUCOAwCOQDYAQAIZ2V0VmFsdWUKAhwCLwsA0QI8DAEvAAYS"
    "AAkCPgwCPwJAAQADcnVuAQA3KExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OylMamF2"
    "YS9sYW5nL1J1bm5hYmxlOwoBIAJCDAJDAVoBAA9xdWV1ZUZvckRlc3Ryb3kKAhwAUAkAEAJGDAJH"
    "AMgBABJzdGVuY2lsQ2xlYXJMb2dnZWQIAkkBAFdbQW1ldGh5c3RdIE1ldGFsIGNsZWFyU3RlbmNp"
    "bFRleHR1cmUgaWdub3JlZCAobm8gc3RlbmNpbCBjbGVhciBpbiBtZXRhbGx1bSBuYXRpdmUgcGF0"
    "aCkJABACSwwCTADIAQAOdmlld3BvcnRMb2dnZWQSAAoCTgwAKQJPAQAYKElJSUkpTGphdmEvbGFu"
    "Zy9TdHJpbmc7CgAQAlEMAlICUwEACmVuY29kZXJGb3IBAHIoTGNvbS9tZXRhbGx1bS9jbGllbnQv"
    "bWV0YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFzczspTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwv"
    "cmVuZGVyL210bC9NVExSZW5kZXJDb21tYW5kRW5jb2RlcjsJABACVQwCVgDEAQAPcGVyZkNsZWFy"
    "UGFzc2VzCQEgAlgMAlkAwAEAEWFtZXRoeXN0U3RvcmVNYXNrCQAQAlsMAlwA4AEACGZhc3RQYXNz"
    "CQAQAl4MAl8CYAEAC2Zhc3RFbmNvZGVyAQA+TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL210bC9NVExSZW5kZXJDb21tYW5kRW5jb2RlcjsJABACYgwCYwF5AQAJc3luY0V2ZW50CAGJ"
    "CgAQAmYMAmcCaAEACW1zZ1NlbmRJZAEAZShMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVu"
    "dDtMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDspTGphdmEvbGFuZy9mb3JlaWduL01l"
    "bW9yeVNlZ21lbnQ7CAJqAQAIbmV3RXZlbnQIAmwBACBNVExEZXZpY2UgbmV3RXZlbnQgcmV0dXJu"
    "ZWQgbnVsbAgCbgEABnJldGFpbgkAEAJwDAJxAMgBAA1zdWJtaXRXYXNSZWFsCQAQAnMMAnQAyAEA"
    "D3N5bmNFdmVudEZhaWxlZAkBIAJ2DAJ3AngBAA1jb21tYW5kQnVmZmVyAQA3TGNvbS9tZXRhbGx1"
    "bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExDb21tYW5kQnVmZmVyOwkAEAJ6DAJ7AnwBABJs"
    "YXN0U2lnbmFsZWRCdWZmZXIBABJMamF2YS9sYW5nL09iamVjdDsKAn4CfwcCgAwCgQHmAQA1Y29t"
    "L21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTENvbW1hbmRCdWZmZXIBAAZoYW5k"
    "bGUJABACgwwChADEAQAOc3luY0V2ZW50VmFsdWUIAoYBABhlbmNvZGVTaWduYWxFdmVudDp2YWx1"
    "ZToKABACiAwCiQKKAQAPZW5zdXJlU3luY0V2ZW50AQBEKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1v"
    "cnlTZWdtZW50OylMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDsKABACjAwCjQKOAQAR"
    "bXNnU2VuZFZvaWRJZExvbmcBAGcoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGph"
    "dmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNl"
    "Z21lbnQ7SilWCQAQApAMApEAxAEAEHBlbmRpbmdXYWl0VmFsdWUSAAsAOgkAEAKUDAKVAMgBABF1"
    "c2VSZXNvdXJjZUZhaWxlZAoCCwJ/CAKYAQAZdXNlUmVzb3VyY2U6dXNhZ2U6c3RhZ2VzOgoAEAKa"
    "DAKbApwBABVtc2dTZW5kVm9pZElkTG9uZ0xvbmcBAGgoTGphdmEvbGFuZy9mb3JlaWduL01lbW9y"
    "eVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3Jl"
    "aWduL01lbW9yeVNlZ21lbnQ7SkopVgoAEAKeDAKfAAwBABFpc1NreUNsb3Vkc1RhcmdldAsCoQKi"
    "BwKjDAKkAqUBABdqYXZhL2xhbmcvZm9yZWlnbi9BcmVuYQEACm9mQ29uZmluZWQBABsoKUxqYXZh"
    "L2xhbmcvZm9yZWlnbi9BcmVuYTsJAqcCqAcCqQwCqgKrAQAdamF2YS9sYW5nL2ZvcmVpZ24vVmFs"
    "dWVMYXlvdXQBAAdBRERSRVNTAQAhTGphdmEvbGFuZy9mb3JlaWduL0FkZHJlc3NMYXlvdXQ7CwKh"
    "Aq0MAq4CrwEACGFsbG9jYXRlAQBDKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlMYXlvdXQ7KUxq"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwsBdQKxDAKyArMBAANzZXQBAEYoTGphdmEv"
    "bGFuZy9mb3JlaWduL0FkZHJlc3NMYXlvdXQ7SkxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdt"
    "ZW50OylWCAK1AQA6bWVtb3J5QmFycmllcldpdGhSZXNvdXJjZXM6Y291bnQ6YWZ0ZXJTdGFnZXM6"
    "YmVmb3JlU3RhZ2VzOgoAEAK3DAK4ArkBABltc2dTZW5kVm9pZElkTG9uZ0xvbmdMb25nAQBpKExq"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlT"
    "ZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0pKSilWCwKhArsMArwABgEA"
    "BWNsb3NlCgAxAr4MAr8CwAEADWFkZFN1cHByZXNzZWQBABgoTGphdmEvbGFuZy9UaHJvd2FibGU7"
    "KVYSAAwAOgoASQLDDALEAsUBAAVsYWJlbAEAHygpTGphdmEvdXRpbC9mdW5jdGlvbi9TdXBwbGll"
    "cjsLAscCyAcCyQwAegDYAQAbamF2YS91dGlsL2Z1bmN0aW9uL1N1cHBsaWVyCALLAQADU2t5CgA0"
    "As0MAs4AgQEABmVxdWFscwgC0AEABkNsb3VkcwcC0gEANGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0"
    "YWwvcmVuZGVyL01ldGFsR3B1VGV4dHVyZVZpZXcKAtEB5AkAEALVDALWAtcBABJTS1lfQ0xPVURT"
    "X1RBUkdFVFMBAA9MamF2YS91dGlsL1NldDsLAjMAfwsCMwBQCwIzAtsMAKMAgQoBIALdDAJ3At4B"
    "ADkoKUxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQ29tbWFuZEJ1ZmZl"
    "cjsJABAC4AwC4QJ8AQAObGFzdFdhaXRCdWZmZXIJABAC4wwC5ADEAQANbGFzdFdhaXRWYWx1ZQkB"
    "IALmDALnAugBAA5jdXJyZW50RW5jb2RlcgEAOExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3Jl"
    "bmRlci9tdGwvTVRMQ29tbWFuZEVuY29kZXI7CALqAQAZZW5jb2RlV2FpdEZvckV2ZW50OnZhbHVl"
    "OgkAEALsDALtAMQBABNwZXJmQ3Jvc3NGcmFtZVdhaXRzCQAQAu8MAvAAyAEAD3N5bmNFdmVudExv"
    "Z2dlZAgC8gEAXltBbWV0aHlzdF0gTWV0YWwgY3Jvc3MtZnJhbWUgZXZlbnQgc3luYyBhcm1lZCAo"
    "c2lnbmFsIGF0IHN1Ym1pdCwgd2FpdCBiZWZvcmUgc2t5L2Nsb3VkcyB3cml0ZSkFAAAAAAAAE4gF"
    "AAAAAAAPQkAHAvgBADpjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQmxp"
    "dENvbW1hbmRFbmNvZGVyCgJ+AvoMAvsC/AEAFm1ha2VCbGl0Q29tbWFuZEVuY29kZXIBAD4oKUxj"
    "b20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQmxpdENvbW1hbmRFbmNvZGVy"
    "OwkBIAL+DAL/AXkBAAVmZW5jZQoC9wMBDAMCAwMBAAx3YWl0Rm9yRmVuY2UBACQoTGphdmEvbGFu"
    "Zy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KVYKACIDBQwDBgHfAQAIbmFub1RpbWUJABADCAwDCQDE"
    "AQAQc3VibWl0U3RhcnROYW5vcwkAEAMLDAMMAMQBABFsYXN0UmVhbFN1Ym1pdEVuZAkAEAMODAMP"
    "AMQBAA5zdWJtaXRHYXBOYW5vcwkAEAMRDAMSAMQBAA9wZXJmU3VibWl0TmFub3MJABADFAwDFQDE"
    "AQAMcGVyZkNwdU5hbm9zCgAQAxcMAxgDGQEACnBlcmZSZXBvcnQBAAQoSilWCQAQAxsMAxwAxAEA"
    "EXByZXNlbnRTdGFydE5hbm9zCQAQAx4MAx8AxAEAEHBlcmZQcmVzZW50TmFub3MJABADIQwDIgDE"
    "AQAMcGVyZlByZXNlbnRzCQAQAyQMAyUAxAEACnBlcmZGcmFtZXMJABADJwwDKADEAQAJcGVyZkRy"
    "YXdzBQAAAAAAAA//CQAQAywMAy0AxAEAD3BlcmZXaW5kb3dTdGFydAUAAAAAO5rKAAoBXAMxDAFj"
    "AzIBAAUoSkopSgkAEAM0DAM1AMQBAAxwZXJmRW5jb2RlcnMJABADNwwDOADEAQAMcGVyZkRlc2NQ"
    "dXNoCQAQAzoMAzsAxAEADHBlcmZEZXNjU2tpcAUAAAAAAAGGoAUAAAAAAAAAChIADQNBDAApA0IB"
    "ACIoSkpKSkpKSkpKSkpKSkopTGphdmEvbGFuZy9TdHJpbmc7CQDiA0QMA0UDRgEAEGNvbXBpbGVk"
    "UGlwZWxpbmUBAD5MY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxDb21waWxl"
    "ZFJlbmRlclBpcGVsaW5lOwoAEANIDANJAAYBAAhwZXJmVGljawkAEANLDANMAmABAAtkZXNjRW5j"
    "b2RlcgkAEANODANPA1ABAAlkZXNjVmFsdWUBABRbW0xqYXZhL2xhbmcvT2JqZWN0OwoDUgNTBwNU"
    "DANVA1YBABBqYXZhL3V0aWwvQXJyYXlzAQAEZmlsbAEAKChbTGphdmEvbGFuZy9PYmplY3Q7TGph"
    "dmEvbGFuZy9PYmplY3Q7KVYJABADWAwDWQNQAQAKZGVzY1ZhbHVlMgoDUgNbDANcA10BAAZjb3B5"
    "T2YBACkoW0xqYXZhL2xhbmcvT2JqZWN0O0kpW0xqYXZhL2xhbmcvT2JqZWN0OwkAEANfDANgA2EB"
    "AApkZXNjT2Zmc2V0AQADW1tKCgNSA2MMA1wDZAEAByhbSkkpW0oJABADZgwDZwNoAQAJZGVzY1N0"
    "YWdlAQADW1tJCgNSA2oMA1wDawEAByhbSUkpW0kKAbYDbQwDbgNvAQAEa2luZAEATSgpTGNvbS9t"
    "ZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tcGlsZWRSZW5kZXJQaXBlbGluZSRS"
    "ZXNvdXJjZUtpbmQ7CQNxA3IHA3MMA3QDdQEASWNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL01ldGFsQ29tcGlsZWRSZW5kZXJQaXBlbGluZSRSZXNvdXJjZUtpbmQBAA1TQU1QTEVEX0lN"
    "QUdFAQBLTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tcGlsZWRSZW5k"
    "ZXJQaXBlbGluZSRSZXNvdXJjZUtpbmQ7CQDiA3cMA3gBtAEACHNhbXBsZXJzBwN6AQBGY29tL21l"
    "dGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNzJFRleHR1cmVWaWV3QW5k"
    "U2FtcGxlchIADgA6CgN5AI8KA3kDfgwDfwOAAQAHc2FtcGxlcgEAMigpTGNvbS9tb2phbmcvcmVu"
    "ZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVNhbXBsZXI7CgAQA4IMA4MDhAEAEmRlY2xhcmVTYW1w"
    "bGVkUmVhZAEAYyhMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRl"
    "ckNvbW1hbmRFbmNvZGVyO0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0kpVgcDhgEA"
    "MGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsR3B1U2FtcGxlcgoDhQHkCgIL"
    "A4kMA4oDiwEAFHNldFRleHR1cmVBbmRTYW1wbGVyAQBHKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1v"
    "cnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0pJKVYJA3EDjQwDjgN1"
    "AQAMVEVYRUxfQlVGRkVSCgAQA5AMA5EDkgEAGXB1c2hUZXhlbEJ1ZmZlckRlc2NyaXB0b3IBAMEo"
    "TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFzcztMY29tL21l"
    "dGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlckNvbW1hbmRFbmNvZGVyO0xj"
    "b20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbXBpbGVkUmVuZGVyUGlwZWxp"
    "bmUkUmVzb3VyY2VCaW5kaW5nOylWEgAPADoKAgsDlQwDlgOXAQAJc2V0QnVmZmVyAQAnKExqYXZh"
    "L2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0pKSSlWCgAQA5kMA5oDmwEACmNvbG91cmxlc3MB"
    "ADUoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFzczspWgoA"
    "EAOdDAOeA58BAAptcnRFbmNvZGVyAQBzKExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRl"
    "ci9NZXRhbFJlbmRlclBhc3M7WilMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRs"
    "L01UTFJlbmRlckNvbW1hbmRFbmNvZGVyOwsBdQLNCgAQA6IMA6MDpAEACXN0b3JlTWFzawEANShM"
    "Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNzOylJCwEmA6YM"
    "A6cDqAEACGdldFdpZHRoAQAEKEkpSQsBJgOqDAOrA6gBAAlnZXRIZWlnaHQLATEDrQwDrgFwAQAB"
    "eAsBMQOwDAOxAXABAAF5CwExA7MMA7QBcAEAAXoLATEDtgwDtwFwAQABdwoBIAO5DAO6A7sBABRy"
    "ZW5kZXJDb21tYW5kRW5jb2RlcgEAtShMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIv"
    "TWV0YWxHcHVUZXh0dXJlVmlldztMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0"
    "YWxHcHVUZXh0dXJlVmlldztJSVpGRkZGWkQpTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL210bC9NVExSZW5kZXJDb21tYW5kRW5jb2RlcjsIA70BABFOU0F1dG9yZWxlYXNlUG9vbAoA"
    "EAO/DAPAABQBAAlvYmpjQ2xhc3MIA8IBAAVhbGxvYwgDxAEABGluaXQIA8YBABdNVExSZW5kZXJQ"
    "YXNzRGVzY3JpcHRvcggDyAEAFHJlbmRlclBhc3NEZXNjcmlwdG9yCABoCAPLAQAZb2JqZWN0QXRJ"
    "bmRleGVkU3Vic2NyaXB0OgoAEAPNDAPOA88BAA1tc2dTZW5kSWRMb25nAQBmKExqYXZhL2xhbmcv"
    "Zm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0op"
    "TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7CgAQA9EMA9ID0wEAE2NvbmZpZ3VyZUF0"
    "dGFjaG1lbnQBAFsoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9m"
    "b3JlaWduL01lbW9yeVNlZ21lbnQ7TG9yZy9qb21sL1ZlY3RvcjRmYztaWilWCACMCAPWAQALc2V0"
    "VGV4dHVyZToKABAD2AwD2QPaAQANbXNnU2VuZFZvaWRJZAEAZihMamF2YS9sYW5nL2ZvcmVpZ24v"
    "TWVtb3J5U2VnbWVudDtMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMamF2YS9sYW5n"
    "L2ZvcmVpZ24vTWVtb3J5U2VnbWVudDspVggD3AEADnNldExvYWRBY3Rpb246BQAAAAAAAAACCAPg"
    "AQAPc2V0U3RvcmVBY3Rpb246CAPiAQAOc2V0Q2xlYXJEZXB0aDoKABAD5AwD5QPmAQARbXNnU2Vu"
    "ZFZvaWREb3VibGUBAEYoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFu"
    "Zy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7RClWCAPoAQAjcmVuZGVyQ29tbWFuZEVuY29kZXJXaXRo"
    "RGVzY3JpcHRvcjoKABAD6gwD6wPsAQALbXNnU2VuZElkSWQBAIYoTGphdmEvbGFuZy9mb3JlaWdu"
    "L01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFu"
    "Zy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50"
    "OwgD7gEAL3JlbmRlckNvbW1hbmRFbmNvZGVyV2l0aERlc2NyaXB0b3IgcmV0dXJuZWQgbmlsCgIL"
    "A/AMAAUDAwkD8gPzBwP0DAP1A/YBADRjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9t"
    "dGwvTVRMUmVuZGVyU3RhZ2VzAQARVmVydGV4QW5kRnJhZ21lbnQBADZMY29tL21ldGFsbHVtL2Ns"
    "aWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlclN0YWdlczsKAgsD+AwDAgP5AQBaKExqYXZh"
    "L2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3Jl"
    "bmRlci9tdGwvTVRMUmVuZGVyU3RhZ2VzOylWCAP7AQAMc2V0Vmlld3BvcnQ6CgAQA/0MA/4D/wEA"
    "E21zZ1NlbmRWb2lkVmlld3BvcnQBAEsoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7"
    "TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7REREREREKVYJASAEAQwEAgF5AQAVcmVu"
    "ZGVyQ29sb3JBdHRhY2htZW50CQEgBAQMBAUBeQEAFXJlbmRlckRlcHRoQXR0YWNobWVudAgEBwEA"
    "BWRyYWluCgAQBAkMBAoECwEAC21zZ1NlbmRWb2lkAQBFKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1v"
    "cnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OylWCAQNAQALZW5kRW5j"
    "b2RpbmcIBA8BAAdyZWxlYXNlCQAQBBEMBBIAyAEAEG1ydEVuY29kZXJMb2dnZWQSABAAOggEFQEA"
    "DnNldENsZWFyQ29sb3I6CgAQBBcMBBgEGQEAFW1zZ1NlbmRWb2lkQ2xlYXJDb2xvcgEASShMamF2"
    "YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2Vn"
    "bWVudDtEREREKVYKBBsEHAcEHQwAYgQeAQBFY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlw"
    "ZWxpbmUvQ29tcGlsZWRSZW5kZXJQaXBlbGluZSRDcmVhdGVJbmZvAQBAKClMY29tL21vamFuZy9y"
    "ZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvUmVuZGVyUGFzc0xheW91dCRTdWJwYXNzOwoAZQQgDAQh"
    "AFoBABByZW5kZXJQYXNzTGF5b3V0CAQjAQAPc2V0UGl4ZWxGb3JtYXQ6CgQbBCUMBCYATQEAEWNv"
    "bG9yVGFyZ2V0U3RhdGVzBwQoAQA0Y29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUv"
    "Q29sb3JUYXJnZXRTdGF0ZQgEKgEADXNldFdyaXRlTWFzazoJBCwELQcELgwELwQwAQA2Y29tL21l"
    "dGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTENvbG9yV3JpdGVNYXNrAQADQWxsAQA4"
    "TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExDb2xvcldyaXRlTWFzazsJ"
    "BCwB1woEJwQzDAQ0AHIBAAl3cml0ZU1hc2sKBCwENgwB1AQ3AQAEKEkpSgoEJwQ5DAQ6BDsBAA1i"
    "bGVuZEZ1bmN0aW9uAQAWKClMamF2YS91dGlsL09wdGlvbmFsOwoEPQQ+BwQ/DARAATABABJqYXZh"
    "L3V0aWwvT3B0aW9uYWwBAAZvckVsc2UHBEIBADFjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9w"
    "aXBlbGluZS9CbGVuZEZ1bmN0aW9uCAREAQATc2V0QmxlbmRpbmdFbmFibGVkOggERgEAFXNldFJn"
    "YkJsZW5kT3BlcmF0aW9uOgoESARJBwRKDARLBEwBADZjb20vbWV0YWxsdW0vY2xpZW50L21ldGFs"
    "L3JlbmRlci9tdGwvTVRMQmxlbmRPcGVyYXRpb24BAAZ2YWx1ZXMBADsoKVtMY29tL21ldGFsbHVt"
    "L2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTEJsZW5kT3BlcmF0aW9uOwoEQQRODAEYBE8BADUo"
    "KUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZEVxdWF0aW9uOwoEUQRS"
    "BwRTDARUBFUBADFjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZEVxdWF0"
    "aW9uAQACb3ABAC8oKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZE9w"
    "OwoEVwRYBwRZDARaAHIBACtjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVu"
    "ZE9wAQAHb3JkaW5hbAkESAHXCARdAQAXc2V0QWxwaGFCbGVuZE9wZXJhdGlvbjoKBEEEXwwEYARP"
    "AQAFYWxwaGEIBGIBABhzZXRTb3VyY2VSR0JCbGVuZEZhY3RvcjoKBFEEZAwEZQRmAQAMc291cmNl"
    "RmFjdG9yAQAzKClMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQmxlbmRGYWN0"
    "b3I7CgRoBGkHBGoMAdQEawEAM2NvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9N"
    "VExCbGVuZEZhY3RvcgEAaChMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQmxl"
    "bmRGYWN0b3I7KUxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQmxlbmRG"
    "YWN0b3I7CQRoAdcIBG4BAB1zZXREZXN0aW5hdGlvblJHQkJsZW5kRmFjdG9yOgoEUQRwDARxBGYB"
    "AApkZXN0RmFjdG9yCARzAQAac2V0U291cmNlQWxwaGFCbGVuZEZhY3RvcjoIBHUBAB9zZXREZXN0"
    "aW5hdGlvbkFscGhhQmxlbmRGYWN0b3I6CQAQBHcMBHgAyAEAEW1ydFBpcGVsaW5lTG9nZ2VkEgAR"
    "ADoIBHsBAA9saWJvYmpjLkEuZHlsaWILAqEEfQwEfgKlAQAGZ2xvYmFsCwSABIEHBIIMBIMEhAEA"
    "HmphdmEvbGFuZy9mb3JlaWduL1N5bWJvbExvb2t1cAEADWxpYnJhcnlMb29rdXABAE0oTGphdmEv"
    "bGFuZy9TdHJpbmc7TGphdmEvbGFuZy9mb3JlaWduL0FyZW5hOylMamF2YS9sYW5nL2ZvcmVpZ24v"
    "U3ltYm9sTG9va3VwOwsEgASGDASHBIgBAAxsb2FkZXJMb29rdXABACIoKUxqYXZhL2xhbmcvZm9y"
    "ZWlnbi9TeW1ib2xMb29rdXA7CgAQBIoMBIsEiAEACm9iamNMb29rdXALBIAEjQwEjgSPAQAEZmlu"
    "ZAEAKChMamF2YS9sYW5nL1N0cmluZzspTGphdmEvdXRpbC9PcHRpb25hbDsSABIEkQwAegSSAQAx"
    "KExqYXZhL2xhbmcvU3RyaW5nOylMamF2YS91dGlsL2Z1bmN0aW9uL1N1cHBsaWVyOwoEPQSUDASV"
    "BJYBAAtvckVsc2VUaHJvdwEAMShMamF2YS91dGlsL2Z1bmN0aW9uL1N1cHBsaWVyOylMamF2YS9s"
    "YW5nL09iamVjdDsJABAEmAwEmQSaAQAGTElOS0VSAQAaTGphdmEvbGFuZy9mb3JlaWduL0xpbmtl"
    "cjsHBJwBAB9qYXZhL2xhbmcvZm9yZWlnbi9MaW5rZXIkT3B0aW9uCwSbBJ4MBJ8EoAEACGNyaXRp"
    "Y2FsAQAkKFopTGphdmEvbGFuZy9mb3JlaWduL0xpbmtlciRPcHRpb247CwSiBKMHBKQMBKUEpgEA"
    "GGphdmEvbGFuZy9mb3JlaWduL0xpbmtlcgEADmRvd25jYWxsSGFuZGxlAQCKKExqYXZhL2xhbmcv"
    "Zm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9GdW5jdGlvbkRlc2NyaXB0"
    "b3I7W0xqYXZhL2xhbmcvZm9yZWlnbi9MaW5rZXIkT3B0aW9uOylMamF2YS9sYW5nL2ludm9rZS9N"
    "ZXRob2RIYW5kbGU7CQAQBKgMBKkBJAEACVNFTEVDVE9SUwsBLAG9CQAQBKwMBK0ErgEAEnJlZ2lz"
    "dGVyTmFtZUhhbmRsZQEAH0xqYXZhL2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZTsIBLABABBzZWxf"
    "cmVnaXN0ZXJOYW1lBwSyAQAeamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0CwS0BLUHBLYM"
    "AFYEtwEAJGphdmEvbGFuZy9mb3JlaWduL0Z1bmN0aW9uRGVzY3JpcHRvcgEAaShMamF2YS9sYW5n"
    "L2ZvcmVpZ24vTWVtb3J5TGF5b3V0O1tMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0OylM"
    "amF2YS9sYW5nL2ZvcmVpZ24vRnVuY3Rpb25EZXNjcmlwdG9yOwoAEAS5DAS6BLsBAAhkb3duY2Fs"
    "bAEAWShMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL2ZvcmVpZ24vRnVuY3Rpb25EZXNjcmlw"
    "dG9yOylMamF2YS9sYW5nL2ludm9rZS9NZXRob2RIYW5kbGU7CwKhBL0MBL4AFAEADGFsbG9jYXRl"
    "RnJvbQoEwATBBwTCDATDAooBAB1qYXZhL2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZQEAC2ludm9r"
    "ZUV4YWN0CwEsAiQJABAExgwExwEkAQAHQ0xBU1NFUwkAEATJDATKBK4BAA5nZXRDbGFzc0hhbmRs"
    "ZQgEzAEADW9iamNfZ2V0Q2xhc3MSABMAOgkAEATPDATQBK4BAA9tc2dTZW5kSWRIYW5kbGUIBNIB"
    "AAxvYmpjX21zZ1NlbmQKBMAE1AwEwwJoCQAQBNYMBNcErgEAEW1zZ1NlbmRJZElkSGFuZGxlCgTA"
    "BNkMBMMD7AkAEATbDATcBK4BABNtc2dTZW5kSWRMb25nSGFuZGxlCQKnBN4MBN8E4AEACUpBVkFf"
    "TE9ORwEAJkxqYXZhL2xhbmcvZm9yZWlnbi9WYWx1ZUxheW91dCRPZkxvbmc7CgTABOIMBMMDzwkA"
    "EATkDATlBK4BABFtc2dTZW5kVm9pZEhhbmRsZQsEtATnDAToBOkBAAZvZlZvaWQBAEkoW0xqYXZh"
    "L2xhbmcvZm9yZWlnbi9NZW1vcnlMYXlvdXQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9GdW5jdGlvbkRl"
    "c2NyaXB0b3I7CgTABOsMBMMECwkAEATtDATuBK4BABNtc2dTZW5kVm9pZElkSGFuZGxlCgTABPAM"
    "BMMD2gkAEATyDATzBK4BABVtc2dTZW5kVm9pZExvbmdIYW5kbGUKBMAE9QwEwwAgCQAQBPcMBPgE"
    "rgEAF21zZ1NlbmRWb2lkSWRMb25nSGFuZGxlCgTABPoMBMMCjgkAEAT8DAT9BK4BABttc2dTZW5k"
    "Vm9pZElkTG9uZ0xvbmdIYW5kbGUKBMAE/wwEwwKcCQAQBQEMBQIErgEAH21zZ1NlbmRWb2lkSWRM"
    "b25nTG9uZ0xvbmdIYW5kbGUKBMAFBAwEwwK5CQAQBQYMBQcErgEAF21zZ1NlbmRWb2lkRG91Ymxl"
    "SGFuZGxlCQKnBQkMBQoFCwEAC0pBVkFfRE9VQkxFAQAoTGphdmEvbGFuZy9mb3JlaWduL1ZhbHVl"
    "TGF5b3V0JE9mRG91YmxlOwoEwAUNDATDA+YJABAFDwwFEASuAQAbbXNnU2VuZFZvaWRDbGVhckNv"
    "bG9ySGFuZGxlCQAQBRIMBRMFFAEAC0NMRUFSX0NPTE9SAQAgTGphdmEvbGFuZy9mb3JlaWduL01l"
    "bW9yeUxheW91dDsLAXUFFgwCsgUXAQAtKExqYXZhL2xhbmcvZm9yZWlnbi9WYWx1ZUxheW91dCRP"
    "ZkRvdWJsZTtKRClWBQAAAAAAAAAIBQAAAAAAAAAQBQAAAAAAAAAYCQAQBR8MBSAErgEAGW1zZ1Nl"
    "bmRWb2lkVmlld3BvcnRIYW5kbGUJABAFIgwFIwUUAQAIVklFV1BPUlQFAAAAAAAAACAFAAAAAAAA"
    "ACgJABAFKQwFKgSuAQARbXNnU2VuZExvbmdIYW5kbGUKBMAFLAwEwwAYEgAUADoKAAgFLwwFMAMD"
    "AQAXbWV0YWxsdW1fcmVsZWFzZV9vYmplY3QEP0AAAAoCHAUzDAAFBTQBAAYoSUZaKVYJBTYFNwcF"
    "OAwFOQU6AQAvY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvQWRkcmVzc01vZGUB"
    "AA1DTEFNUF9UT19FREdFAQAxTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0Fk"
    "ZHJlc3NNb2RlOwkFPAU9BwU+DAU/BUABAC5jb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0"
    "dXJlcy9GaWx0ZXJNb2RlAQAHTkVBUkVTVAEAMExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90"
    "ZXh0dXJlcy9GaWx0ZXJNb2RlOwoFQgVDBwVEDAVFBUYBABhqYXZhL3V0aWwvT3B0aW9uYWxEb3Vi"
    "bGUBAAVlbXB0eQEAHCgpTGphdmEvdXRpbC9PcHRpb25hbERvdWJsZTsKAEMFSAwFSQVKAQANY3Jl"
    "YXRlU2FtcGxlcgEBDyhMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvQWRkcmVz"
    "c01vZGU7TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0FkZHJlc3NNb2RlO0xj"
    "b20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9GaWx0ZXJNb2RlO0xjb20vbW9qYW5n"
    "L3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9GaWx0ZXJNb2RlO0lMamF2YS91dGlsL09wdGlvbmFs"
    "RG91YmxlOylMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1U2FtcGxlcjsH"
    "BUwBABVqYXZhL3V0aWwvV2Vha0hhc2hNYXAKBUsAAwoFTwVQBwVRDAVSBVMBABVqYXZhL3V0aWwv"
    "Q29sbGVjdGlvbnMBAA9zeW5jaHJvbml6ZWRNYXABACAoTGphdmEvdXRpbC9NYXA7KUxqYXZhL3V0"
    "aWwvTWFwOwgFVQEBkltBbWV0aHlzdF0gTWV0YWwgaGVscGVyOiBleHBsaWNpdC1kZXB0aCBpbnZh"
    "cmlhbmNlIG9uLCB0ZXhlbCBmYXN0IHBhdGgsIGRyYXdhYmxlIGNvdW50IDMsIGV4cGxpY2l0IHBh"
    "c3MgYm91bmRhcmllcywgZGVzY3JpcHRvciBza2lwLCBjcm9zcy1mcmFtZSBldmVudCBzeW5jIGJl"
    "Zm9yZSBza3kvY2xvdWRzLCBtdWx0aS1kcmF3IGluZGlyZWN0IHRlcnJhaW4sIGxvYWQtYWZ0ZXIt"
    "Y2xlYXIsIGRlc2NyaXB0b3Iga2luZCBjYWNoZSwgY3B1L3N1Ym1pdC9wcmVzZW50IHRpbWVycywg"
    "ZmVuY2UgbmVnYXRpdmUtdGltZW91dCB3YWl0LCBwZXJmIGZyYW1lIGNvdW50aW5nLCB1c2VSZXNv"
    "dXJjZSArIG1lbW9yeUJhcnJpZXIgb24gc2t5L2Nsb3VkcyBzYW1wbGVkIHJlYWRzLCB0aHJlZSBz"
    "dWJtaXRzIGluIGZsaWdodAcFVwEAGWphdmEvdXRpbC9JZGVudGl0eUhhc2hNYXAKBVYAAwoFWgVb"
    "BwVcDAVdBV4BACZqYXZhL3V0aWwvY29uY3VycmVudC9Db25jdXJyZW50SGFzaE1hcAEACW5ld0tl"
    "eVNldAEANSgpTGphdmEvdXRpbC9jb25jdXJyZW50L0NvbmN1cnJlbnRIYXNoTWFwJEtleVNldFZp"
    "ZXc7BwNQBwNhBwNoCwSiBWMMBWQFZQEADG5hdGl2ZUxpbmtlcgEAHCgpTGphdmEvbGFuZy9mb3Jl"
    "aWduL0xpbmtlcjsLBLEFZwwFaAVpAQAMc3RydWN0TGF5b3V0AQBDKFtMamF2YS9sYW5nL2ZvcmVp"
    "Z24vTWVtb3J5TGF5b3V0OylMamF2YS9sYW5nL2ZvcmVpZ24vU3RydWN0TGF5b3V0OwoFWgADAQAJ"
    "U2lnbmF0dXJlAQBvTGphdmEvdXRpbC9NYXA8TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL01ldGFsRGV2aWNlO0xjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVT"
    "YW1wbGVyOz47AQAPTUFYX1RFWEVMX1ZJRVdTAQANQ29uc3RhbnRWYWx1ZQMAAACAAQCgTGphdmEv"
    "dXRpbC9NYXA8TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsR3B1QnVmZmVy"
    "O0xqYXZhL3V0aWwvTGlua2VkSGFzaE1hcDxMamF2YS91dGlsL0xpc3Q8TGphdmEvbGFuZy9Mb25n"
    "Oz47TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7Pjs+OwEAIUxqYXZhL3V0aWwvU2V0"
    "PExqYXZhL2xhbmcvTG9uZzs+OwEAC0RFU0NfQlVGRkVSAwAAAAABAAxERVNDX1RFWFRVUkUDAAAA"
    "AQEADkxPQURfRE9OVF9DQVJFBQAAAAAAAAAAAQAETE9BRAUAAAAAAAAAAQEACkxPQURfQ0xFQVIB"
    "AAVTVE9SRQEAD1NUT1JFX0RPTlRfQ0FSRQEARExqYXZhL3V0aWwvTWFwPExqYXZhL2xhbmcvU3Ry"
    "aW5nO0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50Oz47AQAEQ29kZQEAD0xpbmVOdW1i"
    "ZXJUYWJsZQEAF3NldE1heGltdW1EcmF3YWJsZUNvdW50AQANU3RhY2tNYXBUYWJsZQEAhChMY29t"
    "L21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxEZXZpY2U7SkxqYXZhL3V0aWwvZnVu"
    "Y3Rpb24vQm9vbGVhblN1cHBsaWVyO1opTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2Rldmlj"
    "ZS9HcHVTdXJmYWNlOwEATChMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVu"
    "ZGVyUGFzc0Rlc2NyaXB0b3I7KUxqYXZhL3V0aWwvTGlzdDsBAJMoTGNvbS9tb2phbmcvcmVuZGVy"
    "cGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yOylMamF2YS91dGlsL0xpc3Q8"
    "TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9y"
    "JEF0dGFjaG1lbnQ7PjsBAAxyZWdpc3RlclBhc3MBAA9yb3RhdGVUcmFuc2llbnQBADooTGNvbS9t"
    "ZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsVHJhbnNpZW50TWVtb3J5OylWBwWLAQAS"
    "amF2YS9sYW5nL1J1bm5hYmxlAQANYWN0aXZlU3VicGFzcwEAjChMY29tL21ldGFsbHVtL2NsaWVu"
    "dC9tZXRhbC9yZW5kZXIvTWV0YWxDb21tYW5kRW5jb2RlciRNZXRhbFJlbmRlclBhc3NIYW5kbGU7"
    "KUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9SZW5kZXJQYXNzTGF5b3V0JFN1"
    "YnBhc3M7AQALbmV4dFN1YnBhc3MBAE8oTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVy"
    "L01ldGFsQ29tbWFuZEVuY29kZXIkTWV0YWxSZW5kZXJQYXNzSGFuZGxlOylWAQATYmluZElucHV0"
    "QXR0YWNobWVudAEAeyhMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5k"
    "ZXJQYXNzO0xqYXZhL2xhbmcvU3RyaW5nO0xjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0"
    "dXJlcy9HcHVUZXh0dXJlVmlldzspVgEAE2RyYXdNdWx0aXBsZUluZGV4ZWQBAI0oTGNvbS9tZXRh"
    "bGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tbWFuZEVuY29kZXIkTWV0YWxSZW5kZXJQ"
    "YXNzSGFuZGxlO0xqYXZhL3V0aWwvQ29sbGVjdGlvbjtMamF2YS91dGlsL0NvbGxlY3Rpb247TGph"
    "dmEvbGFuZy9PYmplY3Q7KVYBAAxjbGVhclN0ZW5jaWwBADQoTGNvbS9tb2phbmcvcmVuZGVycGVh"
    "cmwvYXBpL3RleHR1cmVzL0dwdVRleHR1cmU7QilWAQALc2V0Vmlld3BvcnQBADkoTGNvbS9tZXRh"
    "bGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFzcztJSUlJKVYBAAljbG9zZVBh"
    "c3MBAApFeGNlcHRpb25zAQAMYmVmb3JlQ29tbWl0AQA5KExjb20vbWV0YWxsdW0vY2xpZW50L21l"
    "dGFsL3JlbmRlci9NZXRhbENvbW1hbmRFbmNvZGVyOylWAQAOZmVuY2VUaW1lb3V0TXMBAAQoSilK"
    "AQALYmxpdEVuY29kZXIBAHQoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFs"
    "Q29tbWFuZEVuY29kZXI7KUxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRM"
    "QmxpdENvbW1hbmRFbmNvZGVyOwEAC3N1Ym1pdFN0YXJ0AQAJc3VibWl0RW5kAQAMcHJlc2VudFN0"
    "YXJ0AQAKcHJlc2VudEVuZAEADXJlbmRlckVuY29kZXIBAA5wdXNoRGVzY3JpcHRvcgEACnNhbWVI"
    "YW5kbGUBAEUoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3Jl"
    "aWduL01lbW9yeVNlZ21lbnQ7KVoBABRjb25maWd1cmVNcnRQaXBlbGluZQEAayhMamF2YS9sYW5n"
    "L2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxp"
    "bmUvQ29tcGlsZWRSZW5kZXJQaXBlbGluZSRDcmVhdGVJbmZvOylWAQARbGFtYmRhJGRvd25jYWxs"
    "JDABADUoTGphdmEvbGFuZy9TdHJpbmc7KUxqYXZhL2xhbmcvSWxsZWdhbFN0YXRlRXhjZXB0aW9u"
    "OwEAGGxhbWJkYSRldmljdFRleGVsVmlld3MkMAEAImxhbWJkYSRwdXNoVGV4ZWxCdWZmZXJEZXNj"
    "cmlwdG9yJDABAEwoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsR3B1QnVm"
    "ZmVyOylMamF2YS91dGlsL0xpbmtlZEhhc2hNYXA7AQAcbGFtYmRhJGJpbmRJbnB1dEF0dGFjaG1l"
    "bnQkMAEAYChMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxEZXZpY2U7KUxj"
    "b20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVTYW1wbGVyOwEACDxjbGluaXQ+"
    "AQAKU291cmNlRmlsZQEAG0FtZXRoeXN0TWV0YWwyNjRDb21wYXQuamF2YQEAEEJvb3RzdHJhcE1l"
    "dGhvZHMIBbYBACxbQW1ldGh5c3RdIE1ldGFsIG1heGltdW1EcmF3YWJsZUNvdW50IAEgLT4gAQgF"
    "uAEAL1tBbWV0aHlzdF0gTWV0YWwgbWF4aW11bURyYXdhYmxlQ291bnQgZmFpbGVkOiABCAW6AQBS"
    "W0FtZXRoeXN0XSBNZXRhbCBzdWJwYXNzIGhhcyABIGNvbG91ciBhdHRhY2htZW50czsgb25seSB0"
    "aGUgZmlyc3QgdHdvIGFyZSByZW5kZXJlZBABMA8GBb0KABAFvgwFrwWwEAWwCAXBAQAWTWlzc2lu"
    "ZyB0ZXhlbCBidWZmZXIgAQgFwwEAIlRleGVsIGJ1ZmZlciABIGlzIG1pc3NpbmcgYSBmb3JtYXQI"
    "BcUBAC5UZXhlbCBidWZmZXIgASBsZW5ndGggASBpcyBub3QgYSB2YWxpZCABIHJhbmdlDwYFxwoA"
    "EAXIDAWtBa4QBa4IBcsBADFGYWlsZWQgdG8gY3JlYXRlIE1ldGFsIHRleGVsIGJ1ZmZlciB0ZXh0"
    "dXJlIGZvciABEAAGDwYFzgoAEAXPDAWsAwMIBdEBAFtbQW1ldGh5c3RdIE1ldGFsIHNldFZpZXdw"
    "b3J0KAEsIAEsIAEsIAEpIGlnbm9yZWQgKG5vIHNldFZpZXdwb3J0IGluIG1ldGFsbHVtIG5hdGl2"
    "ZSBicmlkZ2UpCAXTAQBIW0FtZXRoeXN0XSBNZXRhbCBjcm9zcy1mcmFtZSBldmVudCBzeW5jIGZh"
    "aWxlZCwgY29udGludWluZyB3aXRob3V0IGl0OiABCAXVAQBOW0FtZXRoeXN0XSBNZXRhbCB1c2VS"
    "ZXNvdXJjZSByZWFkIGRlY2xhcmF0aW9uIGZhaWxlZCwgY29udGludWluZyB3aXRob3V0IGl0OiAB"
    "CAXXAQCbW0FtZXRoeXN0XSBNZXRhbCBwZXJmIGRyYXdzL3M9ASBlbmNvZGVycy9zPQEgZGVzY1B1"
    "c2gvcz0BIGRlc2NTa2lwL3M9ASBjcHVNcz0BLgEgc3VibWl0TXM9AS4BIHByZXNlbnRNcz0BLgEg"
    "Y2xlYXJQYXNzZXMvZnJhbWU9AS4BIGNyb3NzRnJhbWVXYWl0cy9mcmFtZT0BLgEIBdkBABFNaXNz"
    "aW5nIHNhbXBsZXIgAQgF2wEAEU1pc3NpbmcgdW5pZm9ybSABCAXdAQAmW0FtZXRoeXN0XSBNZXRh"
    "bCBNUlQgZW5jb2RlciBmYWlsZWQ6IAEIBd8BADhbQW1ldGh5c3RdIE1ldGFsIE1SVCBwaXBlbGlu"
    "ZSBkZXNjcmlwdG9yIHNldHVwIGZhaWxlZDogARAA2A8GBeIKABAF4wwFqgWrEAXlAQAjKClMamF2"
    "YS9sYW5nL0lsbGVnYWxTdGF0ZUV4Y2VwdGlvbjsIBecBAB1PYmplY3RpdmUtQyBjbGFzcyABIG5v"
    "dCBmb3VuZAgF6QEAFgEgbm90IGZvdW5kIGluIGxpYm9iamMPBgXrCgXsBe0HBe4MACkF7wEAJGph"
    "dmEvbGFuZy9pbnZva2UvU3RyaW5nQ29uY2F0RmFjdG9yeQEAmChMamF2YS9sYW5nL2ludm9rZS9N"
    "ZXRob2RIYW5kbGVzJExvb2t1cDtMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL2ludm9rZS9N"
    "ZXRob2RUeXBlO0xqYXZhL2xhbmcvU3RyaW5nO1tMamF2YS9sYW5nL09iamVjdDspTGphdmEvbGFu"
    "Zy9pbnZva2UvQ2FsbFNpdGU7DwYF8QoF8gXzBwX0DAX1BfYBACJqYXZhL2xhbmcvaW52b2tlL0xh"
    "bWJkYU1ldGFmYWN0b3J5AQALbWV0YWZhY3RvcnkBAMwoTGphdmEvbGFuZy9pbnZva2UvTWV0aG9k"
    "SGFuZGxlcyRMb29rdXA7TGphdmEvbGFuZy9TdHJpbmc7TGphdmEvbGFuZy9pbnZva2UvTWV0aG9k"
    "VHlwZTtMamF2YS9sYW5nL2ludm9rZS9NZXRob2RUeXBlO0xqYXZhL2xhbmcvaW52b2tlL01ldGhv"
    "ZEhhbmRsZTtMamF2YS9sYW5nL2ludm9rZS9NZXRob2RUeXBlOylMamF2YS9sYW5nL2ludm9rZS9D"
    "YWxsU2l0ZTsBAAxJbm5lckNsYXNzZXMBAAdTdWJwYXNzAQAKQXR0YWNobWVudAEACkNsZWFyVmFs"
    "dWUBABVNZXRhbFJlbmRlclBhc3NIYW5kbGUHBf0BAC5jb20vbW9qYW5nL3JlbmRlcnBlYXJsL2Fw"
    "aS9jb21tYW5kcy9SZW5kZXJQYXNzAQAERHJhdwcGAAEAPGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0"
    "YWwvcmVuZGVyL01ldGFsQ29tcGlsZWRSZW5kZXJQaXBlbGluZQEAD1Jlc291cmNlQmluZGluZwEA"
    "BUVudHJ5AQAMUmVzb3VyY2VLaW5kAQAVVGV4dHVyZVZpZXdBbmRTYW1wbGVyBwYGAQA6Y29tL21v"
    "amFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQ29tcGlsZWRSZW5kZXJQaXBlbGluZQEACkNy"
    "ZWF0ZUluZm8BAAZPcHRpb24HBgoBACRqYXZhL2xhbmcvZm9yZWlnbi9WYWx1ZUxheW91dCRPZkxv"
    "bmcBAAZPZkxvbmcHBg0BACZqYXZhL2xhbmcvZm9yZWlnbi9WYWx1ZUxheW91dCRPZkRvdWJsZQEA"
    "CE9mRG91YmxlBwYQAQAxamF2YS91dGlsL2NvbmN1cnJlbnQvQ29uY3VycmVudEhhc2hNYXAkS2V5"
    "U2V0VmlldwEACktleVNldFZpZXcHBhMBACVqYXZhL2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZXMk"
    "TG9va3VwBwYVAQAeamF2YS9sYW5nL2ludm9rZS9NZXRob2RIYW5kbGVzAQAGTG9va3VwADEAEAAC"
    "AAAATAAaAYYBJAABBWsAAAACBWwACgJHAMgAAAAKAkwAyAAAAAoEeADIAAAACgQSAMgAAAAKAWkA"
    "yAAAABoFbQDAAAEFbgAAAAIFbwAaAhoBJAABBWsAAAACBXAACgIpAMAAAAAKAewB7QAAAAoB8ADE"
    "AAAACgHzAMQAAAAKAfkAxAAAAAoB/ADEAAAACgH/AXkAAAAKAmMBeQAAAAoChADEAAAACgKRAMQA"
    "AAAKAnsCfAAAAAoC4QJ8AAAACgLkAMQAAAAKAnQAyAAAAAoC8ADIAAAACgKVAMgAAAAaAtYC1wAB"
    "BWsAAAACBXEACgJcAOAAAAAKAl8CYAAAAAoDLQDEAAAACgMoAMQAAAAKAzUAxAAAAAoDOADEAAAA"
    "CgM7AMQAAAAKAyUAxAAAAAoDIgDEAAAACgMVAMQAAAAKAxIAxAAAAAoDHwDEAAAACgJWAMQAAAAK"
    "Au0AxAAAAAoDDADEAAAACgMJAMQAAAAKAw8AxAAAAAoCcQDIAAAACgMcAMQAAAAaBXIAwAABBW4A"
    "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"
    "AOcACgDoABUA5wWDAAAABgADEANAAQAJBYcArwABBYAAAAPnAAYACgAAAk0qK7gArCu4ALAqK7UA"
    "tCortgBXtQC6KgO1AL0qCbUAwSoDtQDFKgO1AMkrtgBIuQDMAQBNLLkA0AEAmQAfLLkA1QEAwAB8"
    "Ti22ANnGAAsqBLUAyacABqf/3iq0AN1NLAG1AOEsAbUA5ywDtQDrLAS1AO4sBLUA8SwEtQD0LAS1"
    "APcsuAD6LLQA/scAESy0AOfHAAostAEBmQAIKgS1AMkrtgBXTi3GAA8ttgBbuQBOAQCZAGQrtgBI"
    "uQDMAQA6BBkEuQDQAQCZAE4ZBLkA1QEAwAB8OgUZBbYAjiy0AQSmABUsGQW2AJK1AO4sGQW2AJW1"
    "APEZBbYAjiy0AQemABUsGQW2AJK1APQsGQW2AJW1APen/66xK7YASDoELQO2AGA6BRkFtgBkOgYD"
    "NgcVBxkGuQBtAQCiAJoZBhUHuQBzAgA2CBUImwCEFQgZBLkAdwEAoQAGpwB1Klm0AMEKFQh5gbUA"
    "wRkEFQi5AHgCAMAAfDoJFQeaABwsGQm2AJK1AO4sLRUIAxkJuAEKtQDxpwA8FQcEoAA2LBkJtgCO"
    "tQDhLBkJtgCStQEOLC0VCAMZCbgBCrUBERkJtgDZxgAPLBkJtgDZtgEUtQDnhAcBp/9gGQW2AJs2"
    "BxUHmwA4FQcZBLkAdwEAogAsKgS1AMUZBBUHuQB4AgDAAHw6CCwZCLYAkrUA9CwtFQcDGQi4AQq1"
    "APcZBrkBGgEAmQAXLAS1AOssA7UA7iwDtQDxLAG1AP4suAD6LLQA/scAESy0AOfHAAostAEBmQAI"
    "KgS1AMmxAAAAAgWBAAABIgBIAAAA+wAFAPwACQD9AA4A/gAWAP8AGwEAACABAQAlAQgAKgEKAEcB"
    "CwBOAQwAUwENAFYBDwBZARAAXgERAGMBEgBoARYAbQEXAHIBGAB3ARkAfAEaAIEBGwCFARwAmgEe"
    "AJ8BIACkASEAtAElANUBJgDhAScA6gEoAPMBKgD/ASsBCAEsAREBLgEUAS8BFQExARYBMgEbATMB"
    "IgE0ASkBNQE4ATYBQwE3AVQBOAFXAToBZAE7AWgBPAFyAT0BdwE+AYABPwGQAUEBlgFCAZ8BQwGo"
    "AUQBtQFGAb0BRwHJATUBzwFLAdYBTAHnAU0B7AFOAfABTwH6AVACAwFeAhABYQIaAWYCHwFnAiQB"
    "aAIpAWkCLgFvAjIBcAJHAXICTAF0BYMAAABgABT8ADQHANEh+gAC/ABABwDiBPwAFAcAXPwACgcA"
    "0fwAMwcAfPoAHfoAAgD/ABYACAcAtQcASQcA4gcAXAcATwcAZQcAbgEAAPwAKgH8ADgHAHz5ADj6"
    "AAX8AEABHRgEAAoA/AD9AAEFgAAAAQEAAwADAAAAlSq0ARtMKrQBBMYAKSu0AR8qtAEEuQElAQC5"
    "ASsCAMABMU0sxgAPKrQA/scACCostQD+KrQA4cYAKSu0AR8qtADhuQElAQC5ASsCAMABMU0sxgAP"
    "KrQA58cACCostQDnKrQBB8YAMSu0ATMqtAEHuQElAQC5ASsCAMABNk0sxgAXKrQBAZoAECoEtQEB"
    "Kiy2ATi1ATyxAAAAAgWBAAAASgASAAABiwAFAYwADAGNABQBjgAiAY8ALQGQADIBkwA5AZQAQQGV"
    "AE8BlgBaAZcAXwGaAGYBmwBuAZwAfAGdAIcBngCMAZ8AlAGiBYMAAAAKAAP8ADIHASAsNAAJBYgF"
    "iQABBYAAAABxAAIAAwAAAC8qtAFAtgFGTCq0AUy2AUZNK8YADiq0AU+0AVIrtgFWLMYADiq0AU+0"
    "AVIstgFWsQAAAAIFgQAAAB4ABwAAAa8ACAGwABABsQAUAbIAHwG0ACMBtQAuAbcFgwAAAAwAAv0A"
    "HwcFigcFig4ACQWMBY0AAQWAAAAAcwADAAMAAAA0KrQAukwrxgAPK7YAW7kATgEAmQAFAbAqtAC9"
    "K7YAW7kAdwEABGS4AVs9KxwDuAFhtgBgsAAAAAIFgQAAAB4ABwAAAbsABQG8ABUBvQAXAb8AHAHA"
    "ACYBvwAqAcEFgwAAAAkAAvwAFQcAXAEACQWOBY8AAQWAAAAEtgAGAAwAAAJqKrQAukwqtAC0TSvG"
    "ABksxgAVKrQAvSu2AFu5AHcBAARkoQAEsSq0AN1OLbgBZCpZtAC9BGC1AL0rKrQAvbYAYDoELLYA"
    "SDoFGQS2AGQ6Bi0BtQDhLQG1AOcZBrkBGgEAmQAaLQG1AP4tBLUA6y0DtQDuLQO1APGnASgtA7UA"
    "6xkGuQBtAQAFpAAfsgFnmgAZBLMBZ7IAIRkGuQBtAQC6AWoAALYAKwM2BxUHGQa5AG0BAAW4AVui"
    "AOkZBhUHuQBzAgA2CBUImwDTFQgZBbkAdwEAoQAGpwDEGQUVCLkAeAIAwAB8OgkBOgoqtADBChUI"
    "eX8JlJkABwSnAAQDNgsZCbYA2cYAFxULmgASGQm2ANm2ARQ6CioEtQDJKlm0AMEKFQh5gbUAwRUH"
    "mgA7LRkJtgCOtQEELRkKtQD+LRULmgALGQm2AJKZAAcEpwAEA7UA7i0rFQgqtAC9GQm4AQq1APGn"
    "ADgtGQm2AI61AOEtGQq1AOctFQuaAAsZCbYAkpkABwSnAAQDtQEOLSsVCCq0AL0ZCbgBCrUBEYQH"
    "Aaf/DRkEtgCbNgcVB5sADxUHGQW5AHcBAKEAEC0BtQEHLQO1AQGnAHUZBRUHuQB4AgDAAHw6CC0Z"
    "CLYAjrUBBy0qtADFmgALGQi2AJKZAAcEpwAEA7UA9C0rFQcqtAC9GQi4AQq1APcZCLYA2cYAJCq0"
    "AMWaAB0tBLUBAS0ZCLYA2bYBbY21ATwqBLUAyacACC0DtQEBKgS1AMUtuAD6LbQA/scAES20AOfH"
    "AAottAEBmQAIKgS1AMkttAEbtgFxLbQBG7IBdLUBei22AX2xAAAAAgWBAAABGgBGAAABzgAFAc8A"
    "CgHQABcB0gAkAdMAJQHVACoB1gAuAdcAOAHYAD0B2QBCAdoAQwHbAEgB3ABPAd0AVAHeAFkB3wBj"
    "AeQAaAHlAG0B5gByAecAegHpAH8B6gCQAesAlAHsAJkB7QCjAewApgHwALkB8QDEAfIA1QHzANgB"
    "9QDcAfYA5gH3AOkB/QD+Af8BCwIAARUCAQEaAgMBJwIEASwCBQE1AgYBOwIHAVECCAFkAgsBbQIM"
    "AXMCDQGJAg4BmQHwAZ8CEwGmAhQBtwIVAbwCFgHEAhgByAIZAdICGgHbAhsB8wIcAgMCHgISAh8C"
    "FwIgAiQCIQIsAiMCMQIlAjYCKQI6AioCTwIsAlQCLgJbAi8CZQIxAmkCMgWDAAABGgAc/QAkBwBc"
    "BwBJAP8AVAAHBwC1BwBcBwBJBwDiBwBlBwBPBwBuAAAr/AACAfwALgH9ACIHAHwHATFAAfwAHQFu"
    "BwDiQwcA4v8AAAAMBwC1BwBcBwBJBwDiBwBlBwBPBwBuAQEHAHwHATEBAAIHAOIBFVwHAOJDBwDi"
    "/wAAAAwHALUHAFwHAEkHAOIHAGUHAE8HAG4BAQcAfAcBMQEAAgcA4gH/ABIACAcAtQcAXAcASQcA"
    "4gcAZQcATwcAbgEAAPoABfwAFwEM/wAmAAkHALUHAFwHAEkHAOIHAGUHAE8HAG4BBwB8AAEHAOJD"
    "BwDi/wAAAAkHALUHAFwHAEkHAOIHAGUHAE8HAG4BBwB8AAIHAOIBOwT6AAQYBAAJBZAFkQABBYAA"
    "AABeAAQABAAAACksxwALKisBAbYBgLGyAYQqtAGHugGLAAC5AY8DAMABk04qKywttgGAsQAAAAIF"
    "gQAAABoABgAAAjYABAI3AAsCOAAMAjoAIQI+ACgCPwWDAAAAAwABDAAJBZIFkwABBYAAAAC8AAYA"
    "CAAAAFMruQGVAQA6BBkEuQDQAQCZAEMZBLkA1QEAOgUZBcABmDoGGQa2AZo6BxkHxgAMGQctKrkB"
    "ngMAKrQA3RkGtgGkBBkGtgGnGQa2AaoDtgGtp/+5sQAAAAIFgQAAACoACgAAAkUAGwJGACICRwAp"
    "AkgALgJJADcCSwBDAkwATAJLAE8CTQBSAk4FgwAAACcAA/wACAcA0f4ALgcAAgcBmAcBn/8AGgAE"
    "BwC1BwGWBwGWBwACAAAACQORA5IAAQWAAAADwwALABQAAAH3KrQBsSy2AbW2AbvAAb9OLccAFLsB"
    "wVkstgG1ugHDAAC3AcS/LLYBxToEGQTHABS7AcFZLLYBtboByQAAtwHEvy22AcrAAc46BRkEuAHQ"
    "tAHWNwYZBLYB2TYILbYB3DcJFgkJlJ4ADhYJFQiFcQmUmQAbuwHBWSy2AbUWCRkEuAAzugHgAAC3"
    "AcS/FgkVCIVtNwsZBbYB47kB5wEANw0ZBbIB6qYAXhYNsgHulJoAVRYGsgHxlJoATC22AfSyAfeU"
    "mgBBFguyAfqUmgA4sgH9xgAysgH9uAAHmgApKwQstgIALLYCA7IB/QEJuAIGmgATK7IB/Sy2AgCF"
    "LLYCA7YCCrEWDbgCEBYGuAIQLbYB9LgCEBYLuAIQuAIVOg+yAhhZOhHCsgIYGQW6AhsAALkBjwMA"
    "wAIcOhIZEhkPtgIewAF1OhAZEMYACxkQuAAHmQA/GQW2AeMWBi22AfQWCwoWCbgCHzoQGRC4AAea"
    "ACIZEhkPGRC2AiNXsgInBGCzAieyAicRAICkAAcquAIqGRHDpwALOhMZEcMZE78ZELgAB5kAFLsB"
    "wVkstgG1ugItAAC3AcS/GQWzAeoWDbMB7hYGswHxLbYB9LMB9xYLswH6GRCzAf0rBCy2AgAstgID"
    "GRABCbgCBpoAEisZECy2AgCFLLYCA7YCCrEAAgEjAY8BkgAAAZIBlwGSAAAAAgWBAAAA9gA9AAAC"
    "dgAPAncAEwJ4ABgCeQAkAnsAKgJ8AC8CfQA0An4AQAKAAEkCgQBTAoIAWgKDAGAChAByAoUAdwKG"
    "AIoCiQCSAooAngKLALkCjgDVApEA2wKSAN4CkwDqApIA8AKVAPoClgD9ApUBAAKYAQECmgEIApsB"
    "FwKaARwCnQEjAp4BLQKfATcCoQFDAqIBUAKjAVICpQFYAqYBYAKkAWUCqAFtAqkBdwKqAX8CqwGI"
    "AqwBjAKwAZoCsQGiArIBpwK0AbMCtgG4ArcBvQK4AcICuQHJAroBzgK7AdMCvAHaAr0B4QK8AecC"
    "vgHwAr8B8wK+AfYCwQWDAAAArgAM/AAkBwG//AAbBwCF/wAxAAkHAOIHAgsHAbYHAb8HAIUHAc4E"
    "AQQAABf9AHUEBAD/AE4ADwcA4gcCCwcBtgcBvwcAhQcBzgQBBAQEBwBPBwF1BwACBwIcAAD6ADv/"
    "AAUADgcA4gcCCwcBtgcBvwcAhQcBzgQBBAQEBwBPAAcAAgABBwAx/wAHAA0HAOIHAgsHAbYHAb8H"
    "AIUHAc4EAQQEBAcATwcBdQAAGPsAQgAKAiwA/QABBYAAAAEtAAIABgAAAKwQQDyyAhi5Ai4BALkC"
    "MgEATbICJxukAJYsuQDQAQCZAI0suQDVAQDAAjVOLbkCNwEAwAIctgI6uQIyAQA6BLICJxukAFEZ"
    "BLkA0AEAmQBHGQS5ANUBAMACNbkCNwEAwAF1OgUZBLkCOwEAsgInBGSzAicZBbIB/aYACwGzAeoB"
    "swH9KrQBGxkFugI9AAC2AkGn/64tuQI3AQDAAhy2AkSZAAksuQI7AQCn/2mxAAAAAgWBAAAASgAS"
    "AAACxgADAscAEQLIACECyQArAsoAPgLLAE8CzABjAs0AagLOAHICzwB6AtAAfgLRAIIC0wCQAtYA"
    "kwLXAKIC2ACoAtoAqwLbBYMAAAAfAAb9ABEBBwDR/QAsBwI1BwDR/ABDBwF1+gAQ+QAUAgAJBZQF"
    "lQABBYAAAABBAAIAAgAAABSyAkWaABAEswJFsgAhEwJItgArsQAAAAIFgQAAABIABAAAAt4ABgLf"
    "AAoC4AATAuMFgwAAAAMAARMACQWWBZcAAQWAAAAASAAFAAUAAAAbsgJKmgAXBLMCSrIAIRscHRUE"
    "ugJNAAC2ACuxAAAAAgWBAAAAEgAEAAAC5wAGAugACgLpABoC7QWDAAAAAwABGgAJAWYA/QABBYAA"
    "AABFAAEAAQAAABsqtAD+xwARKrQA58cACiq0AQGZAAgquAJQV7EAAAACBYEAAAAOAAMAAAL1ABUC"
    "9wAaAvkFgwAAAAQAAhUEAAkFmAWPAAEFgAAAAHwABAACAAAANyq0AN24AWQqtADJmQArsgJUCmGz"
    "AlQqtADdtAEbTCu2AXErsgF0tQF6KwO1AlcBswJaAbMCXbEAAAACBYEAAAAqAAoAAAMJAAcDGAAO"
    "AxkAFgMaAB4DHAAiAx0AKQMfAC4DIAAyAyEANgMrBYMAAAADAAE2AAoCiQKKAAIFgAAAAKIAAwAD"
    "AAAARbICYccAPioTAmS4AA+4AmVMKxMCabgAD7gCZU0sxgAKLLgAB5kADrsBwVkTAmu3AcS/LBMC"
    "bbgAD7gCZVcsswJhsgJhsAAAAAIFgQAAADYADQAAA1cABgNYAAoDWQANA1gAEQNaABUDWwAYA1oA"
    "HANcACEDXQAnA14AMgNhAD0DYgBBA2QFgwAAAA8AA/0AJwcBdQcBdQr5AA4FmQAAAAQAAQAxAAkF"
    "mgWbAAEFgAAAARYABQAFAAAAaQSzAm+yAnKZAASxKrQCdUwrxgAKK7ICeaYABLEqtAJ1tgJ9TSzG"
    "AAosuAAHmQAEsbICggphXLMCgkIsEwKFuAAPLLgChyG4AosrswJ5IbMCj6cAF0wEswJysgAhK7gA"
    "M7oCkgAAtgArsQADAAsAGwBUADEAHAAvAFQAMQAwAFEAVAAxAAIFgQAAAF4AFwAAA3QABAN1AAoD"
    "dgALA3kAEAN6ABsDewAcA30AIAN+ACQDfwApA4AALwOBADADgwA6A4QAPgOFAEIDhgBGA4QASQOH"
    "AE0DiABRA40AVAOJAFUDigBZA4sAaAOOBYMAAAAfAAcL/AAPBwACAPwAEgcBdQD/ACMAAQcBIAAB"
    "BwAxEwAKA4MDhAABBYAAAAGIAAkABwAAAK2yApOaAA4rxgAKK7gAB5kABLEqtgKWTi3GAAotuAAH"
    "mQAEsS0TApe4AA8rChyFuAKZK7gCnZkAXrgCoDoEGQSyAqa5AqwCADoFGQWyAqYJK7kCsAUALRMC"
    "tLgADxkFChQAGRyFuAK2GQTGACoZBLkCugEApwAgOgUZBMYAFhkEuQK6AQCnAAw6BhkFGQa2Ar0Z"
    "Bb+nABk6BASzApOyACEZBLgAM7oCwQAAtgArsQADAD0AZwB2ADEAfQCEAIcAMQAjAJMAlgAxAAIF"
    "gQAAAGYAGQAAA64ACwOvABEDsAASA7IAFwOzABwDtAAiA7UAIwO4ACcDuQAuA7gAMQPFADgDxgA9"
    "A8cAQgPIAEkDyQBVA8oAWQPLAGQDygBnA9AAdgPGAJMD1wCWA9IAmAPTAJwD1ACsA9gFgwAAAEUA"
    "ChEA/AAPBwF1AP8AUgAFBwILBwF1AQcBdQcCoQABBwAx/wAQAAYHAgsHAXUBBwF1BwKhBwAxAAEH"
    "ADEI+QACQgcAMRUACgCyALMAAQWAAAABEwADAAYAAACPKrYCwscABwGnAA8qtgLCuQLGAQDAADRM"
    "pwAFTbETAsortgLMmgAOEwLPK7YCzJoABLEqtgBIuQDMAQBNLLkA0AEAmQBMLLkA1QEAwAB8Ti22"
    "AI46BRkFwQLRmQAxGQXAAtE6BBkEtgLTOgUZBcYAHhkFuAAHmgAWsgLUGQW5AecBALgCELkC2AIA"
    "V6f/sbEAAQAAABgAGwAxAAIFgQAAAEYAEQAAA+YABwPnABgD6gAbA+gAHAPpAB0D6wAxA+wAMgPv"
    "AE8D8QBQA/AAXQPxAGQD8gBrA/MAcgP0AHgD9QCLA/gAjgP5BYMAAAAeAAgLSwcANEMHADH8AAEH"
    "ADQU/AAJBwDR+wBO+gACAAoCnwAMAAEFgAAAAFAAAwABAAAAJbIC1LkC2QEAmgAbsgLUKrkB5wEA"
    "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"
    "BWkAigVsAJAFbQCRBW8AoAVwAKQFcQCpBXIAtQV0ALwFdQDFBXYAyAV0AM4FdwDPBXkA0QV6ANsF"
    "ewDkBXwA5wV5AOoFfQWDAAAAFwAG/AAuBwN5/AAdAfkAMxD8ACMHAb8ZAAoDowOkAAEFgAAAAIQA"
    "AgACAAAAQQM8KrQBBMYADiq0APGZAAcbBIA8KrQA4cYADiq0ARGZAAcbBYA8KrQBB8YAFSq0APea"
    "AAoqtAEBmQAHGweAPBusAAAAAgWBAAAAIgAIAAAFgQACBYIAEAWDABQFhQAiBYYAJgWIADsFigA/"
    "BYwFgwAAAAkABPwAFAERFAMACgOaA5sAAQWAAAAANwABAAEAAAAUKrQA65kADiq0AQfGAAcEpwAE"
    "A6wAAAACBYEAAAAGAAEAAAWTBYMAAAAFAAISQAEACgJSAlMAAQWAAAADYAANAAgAAAFIKrgDmDwb"
    "mgBXKrQA4ccAUCq0AP7HAEkqtADnxwBCKrQBAZoAOyq0AO6aAAoqtAD+xgAtKrQBB8YAESq0APSa"
    "AAoqtAEBmQAYKrQA8ZkAESq0AQfGABAqtAD3mgAJKhu4A5ywKrQBG00stALlxgApLLQBesYAEiy0"
    "AXqyAXS5A6ACAJkAEyy0AlcquAOhfiq4A6GfAA4stgFxLLIBdLUBeiq0AQTAAtFOKrQBB8cABwGn"
    "AAoqtAEHwALROgQqtAD+OgUqtAEBNgYsLRkEKrQBBAO5A6UCACq0AQQDuQOpAgAZBcYABwSnAAQD"
    "GQXHAAcLpwAKGQW5A6wBABkFxwAHC6cAChkFuQOvAQAZBccABwunAAoZBbkDsgEAGQXHAAcLpwAK"
    "GQW5A7UBABUGKrQBPLYDuDoHLBAHtQJXKgG1AP4qA7UBARkHsAAAAAIFgQAAAG4AGwAABZcABQWn"
    "AF0FtgBjBbgAaAW5AH0FvACKBb0AjwW+AJUFwgCZBcMAoAXFAKgFxwCzBcgAvAXJAMIFygDIBcsA"
    "0QXMANsFzQDqBc4A+gXPAQoF0AEaBdEBMAXLATUF0wE7BdQBQAXVAUUF1gWDAAABkgAT/AAzARQU"
    "BfwAIQcBIA8K/AASBwLRRgcC0f8ALgAHBwDiAQcBIAcC0QcC0QcBMQEABQcBIAcC0QcC0QEB/wAA"
    "AAcHAOIBBwEgBwLRBwLRBwExAQAGBwEgBwLRBwLRAQEB/wAIAAcHAOIBBwEgBwLRBwLRBwExAQAG"
    "BwEgBwLRBwLRAQEB/wAGAAcHAOIBBwEgBwLRBwLRBwExAQAHBwEgBwLRBwLRAQEBAv8ACAAHBwDi"
    "AQcBIAcC0QcC0QcBMQEABwcBIAcC0QcC0QEBAQL/AAYABwcA4gEHASAHAtEHAtEHATEBAAgHASAH"
    "AtEHAtEBAQECAv8ACAAHBwDiAQcBIAcC0QcC0QcBMQEACAcBIAcC0QcC0QEBAQIC/wAGAAcHAOIB"
    "BwEgBwLRBwLRBwExAQAJBwEgBwLRBwLRAQEBAgIC/wAIAAcHAOIBBwEgBwLRBwLRBwExAQAJBwEg"
    "BwLRBwLRAQEBAgIC/wAGAAcHAOIBBwEgBwLRBwLRBwExAQAKBwEgBwLRBwLRAQEBAgICAgAKA54D"
    "nwABBYAAAAfhAA4AFQAAAxgqtAEbTRuZAAmyAXSnAA0qtAEEwALRtgLTTiq0AOHHAAmyAXSnAA0q"
    "tADhwALRtgLTOgQqtAEHxwAJsgF0pwANKrQBB8AC0bYC0zoFsgMzCmGzAzMstgFxLLIBdLUBehuZ"
    "AAoqtAEHpwAHKrQBBDoGGQYDuQOlAgA2BxkGA7kDqQIANggBOgkBOgoDNgsDNgwTA7y4A74TA8G4"
    "AA+4AmUTA8O4AA+4AmU6CRMDxbgDvhMDx7gAD7gCZToNGQ0TA8m4AA+4AmU6DhuaAB8ZDhMDyrgA"
    "Dwm4A8wtKrQA/iq0AO4qtADxuAPQGQSyAXS5A6ACAJoAIBkOEwPKuAAPCrgDzBkEKrQA5yq0AQ4q"
    "tAERuAPQGQWyAXS5A6ACAJoAdRkNEwPUuAAPuAJlOg8ZDxMD1bgADxkFuAPXGQ8TA9u4AA8qtAEB"
    "mQAJFAPdpwAPKrQA9JkABwqnAAQJuAAdGQ8TA9+4AA8qtAD3mgAKKrQBAZkABwqnAAQJuAAdKrQB"
    "AZkAEhkPEwPhuAAPKrQBPLgD4yy2Aty2An06DxkPEwPnuAAPGQ24A+k6ChkKxgAQGQqyAXS5A6AC"
    "AJkADrsBwVkTA+23AcS/GQoTAm24AA+4AmVXBDYLuwILWRkKtwPvOhAZECy0Av2yA/G2A/cZChMD"
    "+rgADw4OFQeHFQiHDg+4A/wsGRC1AuUsKrgDobUCVywttQQALBkFtQQDLBkEtQF6BDYMKgG1AP4q"
    "AbUA5yoDtQEBG5oACCoEtQDuGQSyAXS5A6ACAJoACCoEtQEOGQWyAXS5A6ACAJoACCoEtQD0GRA6"
    "ERkJxgAgGQmyAXS5A6ACAJoAExkJEwQGuAAPuAQIpwAFOhIZEbA6DRULmQAjFQyaAB4ZChMEDLgA"
    "D7gECBkKEwQOuAAPuAQIpwAFOg6yBBCaABcEswQQsgAhGQ24ADO6BBMAALYAKwE6DhkJxgAgGQmy"
    "AXS5A6ACAJoAExkJEwQGuAAPuAQIpwAFOg8ZDrA6ExkJxgAgGQmyAXS5A6ACAJoAExkJEwQGuAAP"
    "uAQIpwAFOhQZE78ACAJ1AoACgwAxAJACYwKIADEClAKqAq0AMQLeAukC7AAxAJACYwLxAAACiALM"
    "AvEAAAMFAxADEwAxAvEC8wLxAAAAAgWBAAABxgBxAAAF4gAFBeMADwXkABoF5QAhBeYAJwXoADMF"
    "6QA6BeoAQAXrAEwF9QBUBfYAWAX3AF8F+ABjBfkAcAX6AHoF+wCEBfwAhwX9AIoF/gCNBf8AkAYB"
    "AJkGAgCcBgEAogYCAKUGAQCqBgMArQYEALMGBQC2BgMAuwYGAMAGBwDDBgYAyAYIAMwGCQDRBgsA"
    "1QYKAOUGCQDoBg8A9QYQAPoGEgD+BhEBDwYQARIGFgEfBhcBJAYYAScGFwEsBhkBOQYbAUEGHAFO"
    "Bh0BWgYbAV0GIgFiBiMBZQYkAXMGJQF4BiIBewYmAYIGJwGHBigBjgYnAZEGLAGSBi0BmgYuAZ8G"
    "LwGkBi4BqQYxAbsGMgHGBj8B0gZAAdUGQQHgBkMB7AZFAgEGRwIHBkgCDwZJAhQGSgIaBksCIAZM"
    "AiMGTQIoBk4CLQZPAjIGVgI2BlcCOwZZAkgGWgJNBlwCWgZdAl8GXwJjBnICdQZ0AoAGdgKDBnUC"
    "hQZfAogGYAKKBmEClAZmAp8GZwKqBmkCrQZoAq8GawK1BmwCuQZtAskGcALMBnIC3gZ0AukGdgLs"
    "BnUC7gZwAvEGcgMFBnQDEAZ2AxMGdQMVBngFgwAAAqsAIfwADwcBIEkHAXX8AA0HAXVJBwF1/AAO"
    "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"
    "uga6AMgGuwDKBrwAzQa7ANAGuQDTBr0A3Aa+AOoGvwDvBsAA9AbBAPgGwAD+BsMBAwbEAQcGwwEK"
    "BsUBDwbGARIGxwEXBsgBJAbFAScGyQEsBsoBLwbLATQGzAFBBskBRAbNAUkGzgFOBtABVAbPAVoG"
    "zQFdBtEBYgbSAWcG1AFtBtMBcwbRAXYG1QF7BtYBgAbYAYYG1wGMBtUBjwbZAZQG2gGZBtwBnwbb"
    "AaUG2QGoBqoBrgblAbEG3wGyBuABuAbhAbwG4gHLBuYFgwAAAKcADwj8ABIHAG7+ABYHAFwHAXUB"
    "/AAqAf0AUQcBdQcAhUAHBCf/ABcACgcBdQcEGwcAbgcAXAcBdQEBBwF1BwCFBwQnAAIHAXUHAXX/"
    "AAcACgcBdQcEGwcAbgcAXAcBdQEBBwF1BwCFBwQnAAMHAXUHAXUEC0sHBEH8ABUHBEH/AKkABgcB"
    "dQcEGwcAbgcAXAcBdQEAAP8ABQACBwF1BwQbAABCBwAxGQAKBIsEiAABBYAAAABLAAIAAQAAAA8T"
    "BHq4BHy4BH+wS7gEhbAAAQAAAAkACgAxAAIFgQAAABYABQAABw8AAwcQAAYHDwAKBxEACwcSBYMA"
    "AAAGAAFKBwAxAAoEugS7AAEFgAAAAFQABwADAAAALLgEiSq5BIwCACq6BJAAALYEk8ABdU2yBJcs"
    "KwS9BJtZAwO4BJ1TuQShBACwAAAAAQWBAAAAFgAFAAAHGAAPBxkAFgcbACIHHAAmBxsACgATABQA"
    "AgWAAAAAngAGAAMAAABPsgSnKrkEqgIAwAF1TCvGAAUrsLIEq8cAHBMEr7ICpgS9BLFZA7ICplO4"
    "BLO4BLizBKuyBKu4BHwquQS8AgC2BL9NsgSnKiy5BMQDAFcssAAAAAIFgQAAAC4ACwAAByAADQch"
    "ABEHIgATByQAGQclACkHJgAsByUAMgcpADUHKgBCBysATQcsBYMAAAAJAAL8ABMHAXUeBZkAAAAE"
    "AAEAMQAKA8AAFAACBYAAAADLAAYAAwAAAG2yBMUquQSqAgDAAXVMK8YABSuwsgTIxwAcEwTLsgKm"
    "BL0EsVkDsgKmU7gEs7gEuLMEyLIEyLgEfCq5BLwCALYEv00sxgAPLLIBdLkDoAIAmQARuwHBWSq6"
    "BM0AALcBxL+yBMUqLLkExAMAVyywAAAAAgWBAAAANgANAAAHMAANBzEAEQcyABMHNAAZBzUAKQc2"
    "ACwHNQAyBzkANQc6AEIHOwBSBzwAYAc/AGsHQAWDAAAAEAAE/AATBwF1HvwAHwcBdQ0FmQAAAAQA"
    "AQAxAAoCZwJoAAIFgAAAAF8ABgACAAAALrIEzscAIhME0bICpgW9BLFZA7ICplNZBLICplO4BLO4"
    "BLizBM6yBM4qK7YE07AAAAACBYEAAAAWAAUAAAdFAAYHRgAcB0cAHwdGACUHSgWDAAAAAwABJQWZ"
    "AAAABAABADEACgPrA+wAAgWAAAAAZgAGAAMAAAA1sgTVxwAoEwTRsgKmBr0EsVkDsgKmU1kEsgKm"
    "U1kFsgKmU7gEs7gEuLME1bIE1SorLLYE2LAAAAACBYEAAAAWAAUAAAdPAAYHUAAiB1EAJQdQACsH"
    "VQWDAAAAAwABKwWZAAAABAABADEACgPOA88AAgWAAAAAZgAGAAQAAAA1sgTaxwAoEwTRsgKmBr0E"
    "sVkDsgKmU1kEsgKmU1kFsgTdU7gEs7gEuLME2rIE2iorILYE4bAAAAACBYEAAAAWAAUAAAdbAAYH"
    "XAAiB10AJQdcACsHYQWDAAAAAwABKwWZAAAABAABADEACgQKBAsAAgWAAAAAYAAFAAIAAAArsgTj"
    "xwAfEwTRBb0EsVkDsgKmU1kEsgKmU7gE5rgEuLME47IE4yortgTqsQAAAAIFgQAAABoABgAAB2cA"
    "BgdoABkHaQAcB2gAIgdsACoHbQWDAAAAAwABIgWZAAAABAABADEACgPZA9oAAgWAAAAAZwAFAAMA"
    "AAAysgTsxwAlEwTRBr0EsVkDsgKmU1kEsgKmU1kFsgKmU7gE5rgEuLME7LIE7CorLLYE77EAAAAC"
    "BYEAAAAaAAYAAAdxAAYHcgAfB3MAIgdyACgHdgAxB3cFgwAAAAMAASgFmQAAAAQAAQAxAAoAHwAg"
    "AAIFgAAAAGcABQAEAAAAMrIE8ccAJRME0Qa9BLFZA7ICplNZBLICplNZBbIE3VO4BOa4BLizBPGy"
    "BPEqKyC2BPSxAAAAAgWBAAAAGgAGAAAHewAGB3wAHwd9ACIHfAAoB4AAMQeBBYMAAAADAAEoBZkA"
    "AAAEAAEAMQAKAo0CjgACBYAAAABuAAYABQAAADmyBPbHACsTBNEHvQSxWQOyAqZTWQSyAqZTWQWy"
    "AqZTWQayBN1TuATmuAS4swT2sgT2KissIbYE+bEAAAACBYEAAAAaAAYAAAeGAAYHhwAlB4gAKAeH"
    "AC4HjAA4B44FgwAAAAMAAS4FmQAAAAQAAQAxAAoCmwKcAAIFgAAAAHYACAAHAAAAQbIE+8cAMRME"
    "0Qi9BLFZA7ICplNZBLICplNZBbICplNZBrIE3VNZB7IE3VO4BOa4BLizBPuyBPsqKywhFgW2BP6x"
    "AAAAAgWBAAAAGgAGAAAHkwAGB5QAKweVAC4HlAA0B5kAQAebBYMAAAADAAE0BZkAAAAEAAEAMQAK"
    "ArgCuQACBYAAAAB/AAoACQAAAEqyBQDHADgTBNEQBr0EsVkDsgKmU1kEsgKmU1kFsgKmU1kGsgTd"
    "U1kHsgTdU1kIsgTdU7gE5rgEuLMFALIFACorLCEWBRYHtgUDsQAAAAIFgQAAABoABgAAB6AABgeh"
    "ADIHogA1B6EAOwenAEkHqQWDAAAAAwABOwWZAAAABAABADEACgPlA+YAAgWAAAAAZwAFAAQAAAAy"
    "sgUFxwAlEwTRBr0EsVkDsgKmU1kEsgKmU1kFsgUIU7gE5rgEuLMFBbIFBSorKLYFDLEAAAACBYEA"
    "AAAaAAYAAAetAAYHrgAfB68AIgeuACgHsgAxB7MFgwAAAAMAASgFmQAAAAQAAQAxAAoEGAQZAAIF"
    "gAAAAUMABgANAAAAqbIFDscAJRME0Qa9BLFZA7ICplNZBLICplNZBbIFEVO4BOa4BLizBQ64AqA6"
    "ChkKsgURuQKsAgA6CxkLsgUICSi5BRUGABkLsgUIFAUYGAS5BRUGABkLsgUIFAUaGAa5BRUGABkL"
    "sgUIFAUcGAi5BRUGALIFDiorGQu2BO8ZCsYAKhkKuQK6AQCnACA6CxkKxgAWGQq5AroBAKcADDoM"
    "GQsZDLYCvRkLv7EAAgAtAHwAiwAxAJIAmQCcADEAAgWBAAAAOgAOAAAHuAAGB7kAHwe6ACIHuQAo"
    "B70ALQe+ADkHvwBFB8AAVAfBAGMHwgByB8MAfAfEAIsHvQCoB8UFgwAAADgABSj/AGIABwcBdQcB"
    "dQMDAwMHAqEAAQcAMf8AEAAIBwF1BwF1AwMDAwcCoQcAMQABBwAxCPkAAgWZAAAABAABADEACgP+"
    "A/8AAgWAAAABbQAGABEAAADHsgUexwAlEwTRBr0EsVkDsgKmU1kEsgKmU1kFsgUhU7gE5rgEuLMF"
    "HrgCoDoOGQ6yBSG5AqwCADoPGQ+yBQgJKLkFFQYAGQ+yBQgUBRgYBLkFFQYAGQ+yBQgUBRoYBrkF"
    "FQYAGQ+yBQgUBRwYCLkFFQYAGQ+yBQgUBSQYCrkFFQYAGQ+yBQgUBSYYDLkFFQYAsgUeKisZD7YE"
    "7xkOxgAqGQ65AroBAKcAIDoPGQ7GABYZDrkCugEApwAMOhAZDxkQtgK9GQ+/sQACAC0AmgCpADEA"
    "sAC3ALoAMQACBYEAAABCABAAAAfKAAYHywAfB8wAIgfLACgHzwAtB9AAOQfRAEUH0gBUB9MAYwfU"
    "AHIH1QCBB9YAkAfXAJoH2QCpB88AxgfaBYMAAAA8AAUo/wCAAAkHAXUHAXUDAwMDAwMHAqEAAQcA"
    "Mf8AEAAKBwF1BwF1AwMDAwMDBwKhBwAxAAEHADEI+QACBZkAAAAEAAEAMQAKABcAGAACBYAAAABf"
    "AAYAAgAAAC6yBSjHACITBNGyBN0FvQSxWQOyAqZTWQSyAqZTuASzuAS4swUosgUoKiu2BSutAAAA"
    "AgWBAAAAFgAFAAAH3gAGB98AHAfgAB8H3wAlB+MFgwAAAAMAASUFmQAAAAQAAQAxEAoFqgWrAAEF"
    "gAAAACYAAwABAAAADrsBwVkqugUtAAC3AcSwAAAAAQWBAAAABgABAAAHGRAKBawDAwABBYAAAAAl"
    "AAEAAQAAAAUquAUusQAAAAEFgQAAAA4AAwAAAtQAAQLVAAQC1BAKBa0FrgABBYAAAAAmAAUAAQAA"
    "AA67AhxZEBATBTEEtwUysAAAAAEFgQAAAAYAAQAAAqAQCgWvBbAAAQWAAAAANQAHAAEAAAAVKrIF"
    "NbIFNbIFO7IFOwS4BUG2BUewAAAAAQWBAAAADgADAAACOwAOAj0AEQI7AAgFsQAGAAEFgAAAAQoA"
    "BAAAAAAAvrsFS1m3BU24BU6zAYSyACETBVS2ACu7BVZZtwVYswIYuAVZswLUBREAgMUFXwKzA00F"
    "EQCAxQVfArMDVwURAIDFBWACswNeBREAgMUFYQKzA2W4BWKzBJcHvQSxWQOyBQhTWQSyBQhTWQWy"
    "BQhTWQayBQhTuAVmswUREAa9BLFZA7IFCFNZBLIFCFNZBbIFCFNZBrIFCFNZB7IFCFNZCLIFCFO4"
    "BWazBSG7BVpZtwVqswSnuwVaWbcFarMExbEAAAABBYEAAAA6AA4AAABDAAcARAANAE8AFgJhACAD"
    "4AAmBRkAMQUaADwFGwBHBRwAUgbxAFgG8gB6BvUAqQb5ALMG+wADBbIAAAACBbMFtAAAAJAAFQXq"
    "AAEFtQXqAAEFtwXqAAEFuQXwAAMFuwW8Bb8F6gABBcAF6gABBcIF6gABBcQF8AADBbsFxgXJBeoA"
    "AQXKBfAAAwXMBc0FzAXqAAEF0AXqAAEF0gXqAAEF1AXqAAEF1gXqAAEF2AXqAAEF2gXqAAEF3AXq"
    "AAEF3gXwAAMF4AXhBeQF6gABBeYF6gABBegF9wAAAHoADwBlAFwF+AAJAHwASQX5ABkBFQB8BfoA"
    "GQC1ASAF+wAYAZgF/AX+ABkBtgX/BgEAGAI1ASwGAgYJA3EF/wYDQBgDeQDiBgQAGAQbBgUGBwAZ"
    "BJsEogYIBgkGCQKnBgsGCQYMAqcGDgYJBg8FWgYRABkGEgYUBhYAGQ=="
)


def _structure(data):
    """Offsets of the interfaces/fields/methods tables in a class file."""
    entries, i = _constant_pool(data)
    i += 6  # access, this, super
    interfaces_off = i
    i += 2 + 2 * struct.unpack(">H", data[i : i + 2])[0]
    fields_off = i
    field_count = struct.unpack(">H", data[i : i + 2])[0]
    i += 2
    for _ in range(field_count):
        attr_count = struct.unpack(">H", data[i + 6 : i + 8])[0]
        i += 8
        for _ in range(attr_count):
            i += 6 + struct.unpack(">I", data[i + 2 : i + 6])[0]
    methods_off = i
    method_count = struct.unpack(">H", data[i : i + 2])[0]
    i += 2
    for _ in range(method_count):
        attr_count = struct.unpack(">H", data[i + 6 : i + 8])[0]
        i += 8
        for _ in range(attr_count):
            i += 6 + struct.unpack(">I", data[i + 2 : i + 6])[0]
    return {
        "entries": entries,
        "interfaces_off": interfaces_off,
        "fields_off": fields_off,
        "methods_off": methods_off,
        "methods_end": i,
    }


def _members(data, kind):
    """[(access, name, descriptor, offset)] for fields or methods."""
    st = _structure(data)
    entries = st["entries"]
    i = st["fields_off"] if kind == "fields" else st["methods_off"]
    count = struct.unpack(">H", data[i : i + 2])[0]
    i += 2
    out = []
    for _ in range(count):
        access, name_idx, desc_idx = struct.unpack(">HHH", data[i : i + 6])
        out.append((access, _utf(entries, name_idx), _utf(entries, desc_idx), i))
        attr_count = struct.unpack(">H", data[i + 6 : i + 8])[0]
        i += 8
        for _ in range(attr_count):
            i += 6 + struct.unpack(">I", data[i + 2 : i + 6])[0]
    return out


def _has_member(data, kind, name, descriptor):
    return any(
        m[1] == name and m[2] == descriptor for m in _members(data, kind)
    )


def _cp_fix(data, fixes):
    """Rewrite constant-pool payloads in place (same sizes)."""
    entries, _ = _constant_pool(data)
    out = bytearray(data)
    i = 10
    idx = 1
    while idx < len(entries):
        tag = out[i]
        i += 1
        if tag == 1:
            i += 2 + struct.unpack(">H", out[i : i + 2])[0]
        elif tag in (7, 8, 16, 19, 20):
            if idx in fixes:
                out[i : i + 2] = struct.pack(">H", fixes[idx])
            i += 2
        elif tag in (9, 10, 11, 12, 17, 18):
            if idx in fixes:
                out[i : i + 4] = struct.pack(">HH", *fixes[idx])
            i += 4
        elif tag in (3, 4):
            i += 4
        elif tag in (5, 6):
            i += 8
            idx += 1
        elif tag == 15:
            i += 3
        idx += 1
    return bytes(out)


def _ref_entries(first, owner, name, descriptor, tag=10):
    """CP entries for a method/field reference; returns (entries, ref_idx).

    The entries are appended starting at index `first`; placeholder
    indices inside them must be fixed with _cp_fix using _ref_fixes.
    """
    entries = [
        (1, owner.encode()),
        (7, 0),
        (1, name.encode()),
        (1, descriptor.encode()),
        (12, (0, 0)),
        (tag, (0, 0)),
    ]
    return entries, first + 5


def _ref_fixes(first):
    return {
        first + 1: first,
        first + 4: (first + 2, first + 3),
        first + 5: (first + 1, first + 4),
    }


def _add_method(data, access, name, descriptor, build):
    """Append a method; build(first) -> (ref_entries, fixes, code,
    max_stack, max_locals), where `first` is the index the appended
    constant-pool entries will start at. build may return a sixth
    element, a StackMapTable body, when the new code branches."""
    if _has_member(data, "methods", name, descriptor):
        return data
    entries, _ = _constant_pool(data)
    first = len(entries)
    built = build(first)
    ref_entries, fixes, code, max_stack, max_locals = built[:5]
    stackmap = built[5] if len(built) > 5 else None
    appended = ref_entries + [
        (1, name.encode()),
        (1, descriptor.encode()),
        (1, b"Code"),
    ]
    if stackmap is not None:
        appended.append((1, b"StackMapTable"))
    data, appended_first = _append_cp(data, appended)
    if appended_first != first:
        raise SystemExit("patch-metallum-agent: constant pool moved")
    data = _cp_fix(data, fixes)
    name_idx = first + len(ref_entries)
    nested = b""
    if stackmap is not None:
        nested = (
            struct.pack(">HI", name_idx + 3, len(stackmap)) + stackmap
        )
    code_attr = (
        struct.pack(">HIHHI", name_idx + 2,
                    12 + len(code) + len(nested),
                    max_stack, max_locals, len(code))
        + code
        # no exceptions; nested attributes only for the stack map
        + struct.pack(">HH", 0, 1 if stackmap is not None else 0)
        + nested
    )
    method_info = (
        struct.pack(">HHHH", access, name_idx, name_idx + 1, 1) + code_attr
    )
    st = _structure(data)
    out = bytearray(data)
    count = struct.unpack(">H", out[st["methods_off"] : st["methods_off"] + 2])[0]
    out[st["methods_off"] : st["methods_off"] + 2] = struct.pack(">H", count + 1)
    out[st["methods_end"] : st["methods_end"]] = method_info
    return bytes(out)


def _add_field(data, access, name, descriptor):
    if _has_member(data, "fields", name, descriptor):
        return data
    entries, _ = _constant_pool(data)
    first = len(entries)
    data, _ = _append_cp(data, [(1, name.encode()), (1, descriptor.encode())])
    st = _structure(data)
    out = bytearray(data)
    count = struct.unpack(">H", out[st["fields_off"] : st["fields_off"] + 2])[0]
    out[st["fields_off"] : st["fields_off"] + 2] = struct.pack(">H", count + 1)
    # Fields end where the methods table begins.
    out[st["methods_off"] : st["methods_off"]] = struct.pack(
        ">HHHH", access, first, first + 1, 0
    )
    return bytes(out)


def _add_interface(data, interface_name):
    entries, _ = _constant_pool(data)
    st = _structure(data)
    count = struct.unpack(
        ">H", data[st["interfaces_off"] : st["interfaces_off"] + 2]
    )[0]
    for k in range(count):
        idx = struct.unpack(
            ">H",
            data[st["interfaces_off"] + 2 + 2 * k : st["interfaces_off"] + 4 + 2 * k],
        )[0]
        entry = entries[idx]
        if entry and entry[0] == 7 and _utf(entries, entry[1]) == interface_name:
            return data
    first = len(entries)
    data, _ = _append_cp(data, [(1, interface_name.encode()), (7, first)])
    st = _structure(data)
    out = bytearray(data)
    out[st["interfaces_off"] : st["interfaces_off"] + 2] = struct.pack(
        ">H", count + 1
    )
    insert_at = st["interfaces_off"] + 2 + 2 * count
    out[insert_at:insert_at] = struct.pack(">H", first + 1)
    return bytes(out)


def _make_package_private(data, kind, name, descriptor):
    """Clear the private bit so the helper (same package) can use it."""
    for access, m_name, m_desc, offset in _members(data, kind):
        if m_name == name and m_desc == descriptor:
            if not access & 0x0002:
                return data
            out = bytearray(data)
            out[offset : offset + 2] = struct.pack(">H", access & ~0x0002)
            return bytes(out)
    raise SystemExit(
        f"patch-metallum-agent: {kind[:-1]} {name}{descriptor} not found"
    )


def _make_inner_package_private(data, inner_name):
    """Clear the private bit on an InnerClasses entry (helper access)."""
    st = _structure(data)
    entries = st["entries"]
    i = st["methods_end"]
    attr_count = struct.unpack(">H", data[i : i + 2])[0]
    i += 2
    out = bytearray(data)
    for _ in range(attr_count):
        attr_name = _utf(entries, struct.unpack(">H", data[i : i + 2])[0])
        attr_len = struct.unpack(">I", data[i + 2 : i + 6])[0]
        if attr_name == "InnerClasses":
            count = struct.unpack(">H", data[i + 6 : i + 8])[0]
            for k in range(count):
                base = i + 8 + 8 * k
                inner_idx, outer_idx, name_idx, access = struct.unpack(
                    ">HHHH", data[base : base + 8]
                )
                entry = entries[inner_idx]
                if (
                    entry and entry[0] == 7
                    and _utf(entries, entry[1]) == inner_name
                    and access & 0x0002
                ):
                    out[base + 6 : base + 8] = struct.pack(
                        ">H", access & ~0x0002
                    )
        i += 6 + attr_len
    return bytes(out)


def _scan_code(code):
    """Yield (pc, opcode, length) for each instruction."""
    pc = 0
    while pc < len(code):
        op = code[pc]
        if op in (0xAA, 0xAB):  # tableswitch / lookupswitch
            pad = (4 - (pc + 1) % 4) % 4
            base = pc + 1 + pad
            if op == 0xAA:
                low, high = struct.unpack(">ii", code[base + 4 : base + 12])
                length = 1 + pad + 12 + 4 * (high - low + 1)
            else:
                pairs = struct.unpack(">i", code[base + 4 : base + 8])[0]
                length = 1 + pad + 8 + 8 * pairs
        elif op == 0xC4:  # wide
            length = 6 if code[pc + 1] == 0x84 else 4
        else:
            length = _OPLEN[op]
        yield pc, op, length
        pc += length
    if pc != len(code):
        raise SystemExit("patch-metallum-agent: bytecode decode overran method")



def _set_access(data, kind, name, descriptor, clear=0, set_bits=0):
    """Clear/set access bits on one field or method (idempotent)."""
    for access, m_name, m_desc, offset in _members(data, kind):
        if m_name == name and m_desc == descriptor:
            new_access = (access & ~clear) | set_bits
            if new_access == access:
                return data
            out = bytearray(data)
            out[offset : offset + 2] = struct.pack(">H", new_access)
            return bytes(out)
    raise SystemExit(
        f"patch-metallum-agent: {kind[:-1]} {name}{descriptor} not found"
    )


def _method_codes(data):
    """[(name, descriptor, code_start, code_len)] for every method."""
    st = _structure(data)
    entries = st["entries"]
    i = st["methods_off"]
    count = struct.unpack(">H", data[i : i + 2])[0]
    i += 2
    out = []
    for _ in range(count):
        name = _utf(entries, struct.unpack(">H", data[i + 2 : i + 4])[0])
        desc = _utf(entries, struct.unpack(">H", data[i + 4 : i + 6])[0])
        attr_count = struct.unpack(">H", data[i + 6 : i + 8])[0]
        i += 8
        for _ in range(attr_count):
            attr_name = _utf(entries, struct.unpack(">H", data[i : i + 2])[0])
            attr_len = struct.unpack(">I", data[i + 2 : i + 6])[0]
            if attr_name == "Code":
                out.append((
                    name, desc, i + 14,
                    struct.unpack(">I", data[i + 10 : i + 14])[0],
                ))
            i += 6 + attr_len
    return out


def _method_invokes(data, name, descriptor, owner, method, method_desc):
    entries, _ = _constant_pool(data)
    ref = _find_ref(entries, owner, method, method_desc)
    if ref is None:
        return False
    for m_name, m_desc, cs, cl in _method_codes(data):
        if m_name != name or m_desc != descriptor:
            continue
        code = data[cs : cs + cl]
        return any(
            op in (0xB6, 0xB8, 0xB9)
            and struct.unpack(">H", code[pc + 1 : pc + 3])[0] == ref
            for pc, op, _ in _scan_code(code)
        )
    return False


def _silence_prints(data, method_names):
    """NOP out PrintStream.print/println calls in the named methods.

    The metallum backend's sampled debug traces (bindDrawState, push,
    setPipeline, submit/present counters, MSL dumps, ...) still ran
    tens of thousands of times in Mohamed's two-minute build #47 log
    and every line goes through the game's log4j LoggedPrintStream on
    the render thread. Replacing the invokevirtual with pops keeps
    the stack shape and every branch/stack-map offset identical.
    Failure diagnostics outside these methods are untouched.
    """
    entries, _ = _constant_pool(data)
    print_refs = {}
    for idx, entry in enumerate(entries):
        if not entry or entry[0] != 10:
            continue
        cls = entries[entry[1][0]]
        nat = entries[entry[1][1]]
        if not cls or cls[0] != 7 or not nat or nat[0] != 12:
            continue
        if _utf(entries, cls[1]) != "java/io/PrintStream":
            continue
        name = _utf(entries, nat[1][0])
        if name in ("print", "println"):
            print_refs[idx] = _utf(entries, nat[1][1])
    if not print_refs:
        return data
    out = bytearray(data)
    seen = set()
    for name, desc, cs, cl in _method_codes(data):
        if name not in method_names:
            continue
        seen.add(name)
        code = data[cs : cs + cl]
        for pc, op, _ in _scan_code(code):
            if op != 0xB6:
                continue
            ref = struct.unpack(">H", code[pc + 1 : pc + 3])[0]
            if ref not in print_refs:
                continue
            arg = print_refs[ref][1:].split(")")[0]
            if not arg:
                replacement = b"\x57\x00\x00"  # pop, nop, nop
            elif arg in ("J", "D"):
                replacement = b"\x58\x57\x00"  # pop2, pop, nop
            else:
                replacement = b"\x57\x57\x00"  # pop, pop, nop
            out[cs + pc : cs + pc + 3] = replacement
    missing = set(method_names) - seen
    if missing:
        raise SystemExit(
            "patch-metallum-agent: silence target methods missing: "
            + ", ".join(sorted(missing))
        )
    return bytes(out)


def patch_agent_level_extractor_probe(data: bytes) -> bytes:
    """Skip the agent's LevelExtractor probe patch entirely.

    patchLevelExtractor263 injects a System.out.println of the method
    name/descriptor at the entry of every LevelExtractor method except
    <init>/close. setSectionDirty runs per section per frame, so
    Mohamed's build #47 log holds 1,526,401 copies of that one line
    (plus 4,695 extract lines) in under two minutes -- the render
    thread spent its frame budget formatting and logging probe lines,
    which is the lag he reported. The probe is pure diagnostics; the
    transformer now returns the class bytes unchanged: the method
    body is replaced with aload_0/areturn. (Merely overwriting the
    first two bytes would leave the third byte of the original
    `new` instruction as an illegal opcode in unreachable code,
    which the verifier rejects.)
    """
    entries, _ = _constant_pool(data)
    _, cs, cl = _method_code(data, entries, "patchLevelExtractor263")
    code = data[cs : cs + cl]
    if code == b"\x2a\xb0":
        return data
    if code[0] != 0xBB and code[:2] != b"\x2a\xb0":
        raise SystemExit(
            "patch-metallum-agent: patchLevelExtractor263 shape changed"
        )
    return _replace_method_code(
        data, "patchLevelExtractor263", "([B)[B",
        lambda first: ([], {}, b"\x2a\xb0", 1, 1),
    )


def _rewrite_invoke(data, method_name, old, new):
    """Point one invoke in a method at a new reference.

    old/new are (owner, name, descriptor); the new call is always
    invokestatic to the helper with the same stack shape.
    """
    entries, _ = _constant_pool(data)
    old_ref = _find_ref(entries, *old)
    new_ref = _find_ref(entries, *new)
    if old_ref is not None:
        # The old reference stays in the constant pool after rewriting;
        # only an actual call site counts.
        _, cs, cl = _method_code(data, entries, method_name)
        code0 = data[cs : cs + cl]
        calls = [
            pc for pc, op, _ in _scan_code(code0)
            if op in (0xB6, 0xB8, 0xB9)
            and struct.unpack(">H", code0[pc + 1 : pc + 3])[0] == old_ref
        ]
        if not calls and new_ref is not None:
            return data  # already rewritten
    if old_ref is None:
        if new_ref is not None:
            return data  # already rewritten
        raise SystemExit(
            f"patch-metallum-agent: {old[1]} reference missing in {method_name}"
        )
    first = len(entries)
    ref_entries, new_idx = _ref_entries(first, *new)
    data, _ = _append_cp(data, ref_entries)
    data = _cp_fix(data, _ref_fixes(first))
    entries, _ = _constant_pool(data)
    _, code_start, code_len = _method_code(data, entries, method_name)
    code = data[code_start : code_start + code_len]
    hits = [
        pc
        for pc, op, _ in _scan_code(code)
        if op in (0xB6, 0xB8, 0xB9)
        and struct.unpack(">H", code[pc + 1 : pc + 3])[0] == old_ref
    ]
    if len(hits) != 1:
        raise SystemExit(
            f"patch-metallum-agent: expected one {old[1]} call in "
            f"{method_name}, found {len(hits)}"
        )
    out = bytearray(data)
    out[code_start + hits[0]] = 0xB8  # invokestatic
    out[code_start + hits[0] + 1 : code_start + hits[0] + 3] = struct.pack(
        ">H", new_idx
    )
    return bytes(out)


def _replace_method_code(data, name, descriptor, build):
    """Replace a method's Code attribute body.

    build(first) returns (ref_entries, fixes, code, max_stack,
    max_locals) for straight-line code, or those plus a StackMapTable
    body (number_of_entries + frames) when the new code branches.
    """
    entries, _ = _constant_pool(data)
    first = len(entries)
    built = build(first)
    ref_entries, fixes, code, max_stack, max_locals = built[:5]
    stackmap = built[5] if len(built) > 5 else None
    extra = [(1, b"Code")]
    if stackmap is not None:
        extra.append((1, b"StackMapTable"))
    data, _ = _append_cp(data, ref_entries + extra)
    data = _cp_fix(data, fixes)
    code_name_idx = first + len(ref_entries)
    # Locate the method and its Code attribute.
    st = _structure(data)
    entries = st["entries"]
    i = st["methods_off"] + 2
    method_count = struct.unpack(
        ">H", data[st["methods_off"] : st["methods_off"] + 2]
    )[0]
    for _ in range(method_count):
        m_name = _utf(entries, struct.unpack(">H", data[i + 2 : i + 4])[0])
        m_desc = _utf(entries, struct.unpack(">H", data[i + 4 : i + 6])[0])
        attr_count = struct.unpack(">H", data[i + 6 : i + 8])[0]
        i += 8
        for _ in range(attr_count):
            attr_name = _utf(entries, struct.unpack(">H", data[i : i + 2])[0])
            attr_len = struct.unpack(">I", data[i + 2 : i + 6])[0]
            if m_name == name and m_desc == descriptor and attr_name == "Code":
                nested = b""
                if stackmap is not None:
                    nested = (
                        struct.pack(
                            ">HI", code_name_idx + 1, len(stackmap)
                        )
                        + stackmap
                    )
                new_attr = (
                    struct.pack(
                        ">HIHHI", code_name_idx,
                        12 + len(code) + len(nested),
                        max_stack, max_locals, len(code),
                    )
                    + code
                    + struct.pack(">HH", 0, 1 if stackmap is not None else 0)
                    + nested
                )
                return data[:i] + new_attr + data[i + 6 + attr_len :]
            i += 6 + attr_len
    raise SystemExit(f"patch-metallum-agent: {name}{descriptor} Code not found")


def _delegate_build(owner, name, descriptor, prefix, suffix=b"\xb1"):
    """build() for _add_method: prefix bytes, invokestatic, suffix."""

    def build(first):
        ref_entries, ref_idx = _ref_entries(first, owner, name, descriptor)
        code = prefix + b"\xb8" + struct.pack(">H", ref_idx) + suffix
        return ref_entries, _ref_fixes(first), code, 8, 8

    return build


def patch_device_create_surface(data: bytes) -> bytes:
    """classes264 MetalDevice: add createSurface(long, supplier, dxgi)."""
    descriptor = (
        "(JLjava/util/function/BooleanSupplier;Z)"
        "Lcom/mojang/renderpearl/api/device/GpuSurface;"
    )
    return _add_method(
        data, 0x0001, "createSurface", descriptor,
        _delegate_build(
            HELPER_NAME, "createSurface",
            "(Lcom/metallum/client/metal/render/MetalDevice;"
            "JLjava/util/function/BooleanSupplier;Z)"
            "Lcom/mojang/renderpearl/api/device/GpuSurface;",
            # aload_0, lload_1, aload_3, iload 4
            b"\x2a\x1f\x2d\x15\x04",
            b"\xb0",  # areturn
        ),
    )


def patch_surface_is_dxgi(data: bytes) -> bytes:
    """classes264 MetalSurface: add isDXGI() -> false."""
    return _add_method(
        data, 0x0001, "isDXGI", "()Z",
        lambda first: ([], {}, b"\x03\xac", 1, 1),  # iconst_0, ireturn
    )


def _method_code_bytes(data, name, descriptor):
    for m_name, m_desc, code_start, code_len in _method_codes(data):
        if m_name == name and m_desc == descriptor:
            return data[code_start : code_start + code_len]
    return None


def patch_encoder_blit_reuse(data: bytes) -> bytes:
    """classes264 MetalCommandEncoder: reuse the blit encoder.

    blitCommandEncoder() unconditionally ended the current encoder,
    created a fresh blit encoder and waited on the fence, and every
    copy method ended the encoder again afterwards. Consecutive
    uploads (chunk sections, atlases) therefore serialised on fence
    waits, and a copy between draws forced the next draw into a
    fresh render encoder with a full tile store+reload. Delegate
    creation to the helper, which returns the open blit encoder
    when there is one, and drop the trailing endEncoder() in the
    copy methods: the next render encoder, present, or submit ends
    the blit encoder through the usual path, which also
    invalidates render-pass state.
    """
    existing = _method_code_bytes(
        data, "blitCommandEncoder",
        "()Lcom/metallum/client/metal/render/mtl/"
        "MTLBlitCommandEncoder;",
    )
    if existing is not None and len(existing) == 5 and existing[0] == 0x2A:
        pass  # already delegated
    else:
        data = _replace_method_code(
        data, "blitCommandEncoder",
            "()Lcom/metallum/client/metal/render/mtl/"
            "MTLBlitCommandEncoder;",
            _delegate_build(
                HELPER_NAME, "blitEncoder",
                "(Lcom/metallum/client/metal/render/"
                "MetalCommandEncoder;)"
                "Lcom/metallum/client/metal/render/mtl/"
                "MTLBlitCommandEncoder;",
                b"\x2a",  # aload_0
                b"\xb0",  # areturn
            ),
        )
    copy_methods = {
        "writeToBuffer", "copyToBuffer", "writeToTextureImpl",
        "copyBufferToTexture", "copyTextureToBuffer",
        "copyTextureToTexture",
    }
    entries, _ = _constant_pool(data)
    end_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/MetalCommandEncoder",
        "endEncoder", "()V",
    )
    if end_ref is None:
        raise SystemExit("patch-metallum-agent: endEncoder ref missing")
    for name, descriptor, code_start, code_len in _method_codes(data):
        if name not in copy_methods:
            continue
        code = data[code_start : code_start + code_len]
        out = bytearray(code)
        changed = False
        for pc, op, _ in _scan_code(bytes(out)):
            if op != 0xB6:  # invokevirtual
                continue
            if struct.unpack(">H", out[pc + 1 : pc + 3])[0] != end_ref:
                continue
            out[pc] = 0x57  # pop the receiver
            out[pc + 1] = 0x00  # nop
            out[pc + 2] = 0x00  # nop
            changed = True
        if changed:
            buf = bytearray(data)
            buf[code_start : code_start + len(code)] = out
            data = bytes(buf)
    return data


def patch_surface_diag(data: bytes) -> bytes:
    """classes264 MetalSurface: no per-frame diagnostics.

    slog() built its string even with prints silenced. Replace the
    body with a plain return. (The encoder's dumpNativeDiagFile /
    readBackUploadProbe are handled in patch_encoder_diag.)
    """
    for name, descriptor in (
        ("slog", "(Ljava/lang/String;)V"),
    ):
        if _method_code_bytes(data, name, descriptor) == b"\xb1":
            continue  # already a plain return
        data = _replace_method_code(
            data, name, descriptor,
            lambda first: ([], {}, b"\xb1", 0, 8),  # return
        )
    return data


def patch_encoder_diag(data: bytes) -> bytes:
    """classes264 MetalCommandEncoder: no per-frame diagnostics.

    presentTexture() called dumpNativeDiagFile() (system property
    plus three File.exists() stats) and readBackUploadProbe()
    every frame. Replace both bodies with a plain return.
    """
    for name, descriptor in (
        ("dumpNativeDiagFile", "()V"),
        ("readBackUploadProbe", "()V"),
    ):
        if _method_code_bytes(data, name, descriptor) == b"\xb1":
            continue  # already a plain return
        data = _replace_method_code(
            data, name, descriptor,
            lambda first: ([], {}, b"\xb1", 0, 8),  # return
        )
    return data


def _append_same_frame(data, method_name, target_pc):
    """Append a same_frame StackMapTable entry at target_pc."""
    entries, _ = _constant_pool(data)
    attr_off, code_start, code_len = _method_code(
        data, entries, method_name
    )
    i = code_start + code_len
    exc_count = struct.unpack(">H", data[i : i + 2])[0]
    i += 2 + 8 * exc_count
    attr_count = struct.unpack(">H", data[i : i + 2])[0]
    i += 2
    for _ in range(attr_count):
        attr_name = _utf(
            entries, struct.unpack(">H", data[i : i + 2])[0]
        )
        attr_len = struct.unpack(">I", data[i + 2 : i + 6])[0]
        if attr_name != "StackMapTable":
            i += 6 + attr_len
            continue
        body = data[i + 6 : i + 6 + attr_len]
        count = struct.unpack(">H", body[:2])[0]
        # Walk frames to find the last absolute offset, reusing the
        # decoder in _adjust_stackmap by shifting nothing and
        # re-reading: simpler to decode inline here.
        j = 2
        absolute = -1
        for _ in range(count):
            frame_type = body[j]
            j += 1
            if frame_type < 64:
                offset_delta = frame_type
            elif frame_type < 128:
                offset_delta = frame_type - 64
                j += 3 if body[j] in (7, 8) else 1
            elif frame_type == 247:
                offset_delta = struct.unpack(">H", body[j : j + 2])[0]
                j += 2 + (3 if body[j + 2] in (7, 8) else 1)
            elif 248 <= frame_type <= 254:
                offset_delta = struct.unpack(">H", body[j : j + 2])[0]
                j += 2
                if frame_type >= 252:
                    for _ in range(frame_type - 251):
                        j += 3 if body[j] in (7, 8) else 1
            elif frame_type == 255:
                offset_delta = struct.unpack(">H", body[j : j + 2])[0]
                j += 2
                for _ in range(2):
                    n = struct.unpack(">H", body[j : j + 2])[0]
                    j += 2
                    for _ in range(n):
                        j += 3 if body[j] in (7, 8) else 1
            else:
                raise SystemExit(
                    "patch-metallum-agent: bad stack frame "
                    f"{frame_type}"
                )
            absolute += offset_delta + 1
            if absolute == target_pc:
                return data
        if target_pc <= absolute:
            raise SystemExit(
                "patch-metallum-agent: stack frame target not last"
            )
        delta = target_pc - absolute - 1
        if delta < 64:
            frame = bytes([delta])
        else:
            frame = b"\xfb" + struct.pack(">H", delta)
        new_body = (
            struct.pack(">H", count + 1) + body[2:] + frame
        )
        out = bytearray(data)
        out[i + 2 : i + 6] = struct.pack(">I", len(new_body))
        out[i + 6 : i + 6 + attr_len] = new_body
        code_attr_len = struct.unpack(
            ">I", out[attr_off + 2 : attr_off + 6]
        )[0]
        out[attr_off + 2 : attr_off + 6] = struct.pack(
            ">I", code_attr_len + len(frame)
        )
        return bytes(out)
    raise SystemExit(
        f"patch-metallum-agent: {method_name} StackMapTable missing"
    )


def patch_encoder_latent(data: bytes) -> bytes:
    """classes264 MetalCommandEncoder: two latent corruptions.

    flushPendingClear materialised a clear in a fresh encoder with
    a 1x1 viewport and left it current without updating the
    attachment fields, so a following pass on the same target could
    reuse it and draw into 1x1. End that encoder immediately; the
    clear is in its load action and stores on endEncoding.

    submit() with no command buffer (present called twice, or
    submit before present) still incremented the submit index and
    rotated the transient/destruction queues, releasing resources
    a frame early. Return instead.
    """
    entries, _ = _constant_pool(data)
    end_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/MetalCommandEncoder",
        "endEncoder", "()V",
    )
    code = _method_code_bytes(
        data, "flushPendingClear",
        "(Lcom/metallum/client/metal/render/MetalGpuTexture;)V",
    )
    if code is None or end_ref is None:
        raise SystemExit("patch-metallum-agent: flushPendingClear missing")
    tail = b"\x2a\xb6" + struct.pack(">H", end_ref) + b"\xb1"
    if not code.endswith(tail):
        if code[-1] != 0xB1:
            raise SystemExit(
                "patch-metallum-agent: flushPendingClear does not "
                "end in return"
            )
        data = _insert_code(
            data, "flushPendingClear", len(code) - 1,
            b"\x2a\xb6" + struct.pack(">H", end_ref),
        )
    entries, _ = _constant_pool(data)
    cb_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/MetalCommandEncoder",
        "commandBuffer",
        "Lcom/metallum/client/metal/render/mtl/MTLCommandBuffer;",
    )
    code = _method_code_bytes(data, "submit", "()V")
    if code is None or cb_ref is None:
        raise SystemExit("patch-metallum-agent: submit missing")
    # A jar already carrying the frame timers starts with the
    # submitStart call and ends with submitEnd before the return;
    # the early return must land on submitEnd so it still runs.
    prefix = 0
    start_ref = _find_ref(entries, HELPER_NAME, "submitStart", "()V")
    if start_ref is not None and code[:3] == (
        b"\xb8" + struct.pack(">H", start_ref)
    ):
        prefix = 3
    end_ref = _find_ref(entries, HELPER_NAME, "submitEnd", "()V")
    suffix = 3 if end_ref is not None and code[-4:-1] == (
        b"\xb8" + struct.pack(">H", end_ref)
    ) else 0
    # aconst_null; astore_1; aload_0; getfield commandBuffer; ifnull
    head = b"\x01\x4c\x2a\xb4" + struct.pack(">H", cb_ref) + b"\xc6"
    if code[prefix : prefix + len(head)] != head:
        raise SystemExit(
            "patch-metallum-agent: submit does not start with the "
            "command-buffer null check"
        )
    branch_pc = prefix + 6
    target = branch_pc + struct.unpack(
        ">h", code[prefix + 7 : prefix + 9]
    )[0]
    desired = len(code) - 1 - suffix
    if target != desired:
        out = bytearray(data)
        for name, descriptor, code_start, code_len in _method_codes(data):
            if name == "submit" and descriptor == "()V":
                offset = desired - branch_pc
                out[code_start + prefix + 7 :
                    code_start + prefix + 9] = struct.pack(
                    ">h", offset
                )
                break
        data = bytes(out)
    return _append_same_frame(data, "submit", desired)


def patch_surface_drawable_count(data: bytes) -> bytes:
    """classes264 MetalSurface: raise maximumDrawableCount to 3.

    configure() hands the layer to metallum_configure_layer and
    nothing ever sets CAMetalLayer.maximumDrawableCount, so it stays
    at the default 2 while the encoder keeps three submits in
    flight: present acquires the drawable inside the native encode
    at the end of the frame and the render thread stalls there
    whenever display and GPU are a frame behind. That is part of
    build #119's 23.40ms frame against 13.20ms GPU. Call the helper
    right after metallum_configure_layer so a native reset inside
    configure cannot undo the raise; the helper logs the old and
    new count for Mohamed's test log.
    """
    entries, _ = _constant_pool(data)
    layer_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/MetalSurface",
        "metalLayer",
        "Ljava/lang/foreign/MemorySegment;",
    )
    configure_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/bridge/MetalNativeBridge",
        "metallum_configure_layer",
        "(Ljava/lang/foreign/MemorySegment;DDI)V",
    )
    if layer_ref is None or configure_ref is None:
        raise SystemExit(
            "patch-metallum-agent: configure layer refs missing"
        )
    if _find_ref(
        entries, HELPER_NAME, "setMaximumDrawableCount",
        "(Ljava/lang/foreign/MemorySegment;)V",
    ) is not None:
        return data  # already patched
    _, code_start, code_len = _method_code(data, entries, "configure")
    code = data[code_start : code_start + code_len]
    call = b"\xb8" + struct.pack(">H", configure_ref)  # invokestatic
    pc = code.find(call)
    if pc < 0 or code.find(call, pc + 1) >= 0:
        raise SystemExit(
            "patch-metallum-agent: metallum_configure_layer call "
            "not unique"
        )
    # Append: Utf8 helper name, Class, Utf8 method, Utf8 descriptor,
    # NameAndType, Methodref.
    entries, _ = _constant_pool(data)
    first = len(entries)
    data, first = _append_cp(data, [
        (1, HELPER_NAME.encode()),
        (7, first),
        (1, b"setMaximumDrawableCount"),
        (1, b"(Ljava/lang/foreign/MemorySegment;)V"),
        (12, (first + 2, first + 3)),
        (10, (first + 1, first + 4)),
    ])
    helper_ref = first + 5
    insertion = (
        b"\x2a"  # aload_0
        + b"\xb4" + struct.pack(">H", layer_ref)  # getfield metalLayer
        + b"\xb8" + struct.pack(">H", helper_ref)  # invokestatic helper
    )
    return _insert_code(
        data, "configure", pc + len(call), insertion, max_stack_delta=1
    )


def patch_surface_present(data: bytes) -> bytes:
    """classes264 MetalSurface: clear pendingPresentEncoder.

    present() submitted but kept the encoder, so a second present
    submitted again (see patch_encoder_latent). Null it after the
    submit.
    """
    entries, _ = _constant_pool(data)
    field_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/MetalSurface",
        "pendingPresentEncoder",
        "Lcom/metallum/client/metal/render/MetalCommandEncoder;",
    )
    code = _method_code_bytes(data, "present", "()V")
    if code is None or field_ref is None:
        raise SystemExit("patch-metallum-agent: present missing")
    put = b"\xb5" + struct.pack(">H", field_ref)
    if put in code:
        return data
    if code[-1] != 0xB1:
        raise SystemExit(
            "patch-metallum-agent: present does not end in return"
        )
    return _insert_code(
        data, "present", len(code) - 1,
        b"\x2a\x01" + put,  # aload_0, aconst_null, putfield
    )


def patch_encoder_264(data: bytes) -> bytes:
    """classes264 MetalCommandEncoder: descriptor attachments moved,
    clearStencilTexture is new, and the render-pass handle needs the
    descriptor's layout for layout()/activeSubpass()."""
    data = _make_inner_package_private(
        data,
        "com/metallum/client/metal/render/"
        "MetalCommandEncoder$MetalRenderPassHandle",
    )
    # The compat helper drives subpass retargeting and the MRT encoder,
    # so it needs the encoder state the native single-attachment path
    # tracks, plus somewhere to remember the second colour attachment
    # of an MRT encoder it created itself.
    for field_name, field_desc in (
        ("currentEncoder",
         "Lcom/metallum/client/metal/render/mtl/MTLCommandEncoder;"),
        ("renderColorAttachment", "Ljava/lang/foreign/MemorySegment;"),
        ("renderDepthAttachment", "Ljava/lang/foreign/MemorySegment;"),
        ("fence", "Ljava/lang/foreign/MemorySegment;"),
        # beforeCommit reads the field directly: it must signal
        # the buffer submit() is about to commit, never create a
        # fresh one through commandBuffer().
        ("commandBuffer",
         "Lcom/metallum/client/metal/render/mtl/MTLCommandBuffer;"),
        # The helper consumes queued clears and queues transient
        # frees through the destruction queue (see registerPass /
        # rotateTransient in the helper).
        ("pendingColorClears", "Ljava/util/Map;"),
        ("pendingDepthClears", "Ljava/util/Map;"),
        ("destroyQueue",
         "Lcom/metallum/client/metal/render/MetalDestructionQueue;"),
    ):
        data = _make_package_private(data, "fields", field_name, field_desc)
    data = _add_field(
        data, 0x0000, "amethystSecondColorAttachment",
        "Ljava/lang/foreign/MemorySegment;",
    )
    # Store-action mask (colour/second/depth) of the encoder the
    # helper last created, so encoder reuse never drops a pass's
    # output through a dontStore encoder.
    data = _add_field(data, 0x0000, "amethystStoreMask", "I")
    data = _silence_prints(data, {
        "commandBuffer", "renderCommandEncoder", "submit",
        "presentTextureToDrawable", "presentTexture",
        "writeToTextureImpl", "copyBufferToTexture",
        "clearColorAndDepthTextures",
    })
    descriptor_owner = "com/mojang/renderpearl/api/commands/RenderPassDescriptor"
    attachment = (
        "Lcom/mojang/renderpearl/api/commands/RenderPassDescriptor$Attachment;"
    )
    data = _rewrite_invoke(
        data, "createRenderPass",
        (descriptor_owner, "colorAttachments", "()Ljava/util/List;"),
        (HELPER_NAME, "colorAttachments",
         f"(L{descriptor_owner};)Ljava/util/List;"),
    )
    data = _rewrite_invoke(
        data, "createRenderPass",
        (descriptor_owner, "depthAttachment", f"(){attachment}"),
        (HELPER_NAME, "depthAttachment", f"(L{descriptor_owner};){attachment}"),
    )
    # Store descriptor.layout() into the handle before returning it:
    # dup, aload_1, invokevirtual layout(), putfield handle.layout.
    entries, _ = _constant_pool(data)
    handle_owner = (
        "com/metallum/client/metal/render/"
        "MetalCommandEncoder$MetalRenderPassHandle"
    )
    layout_desc = "()Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout;"
    if _find_ref(entries, handle_owner, "layout",
                 "Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout;") is None:
        first = len(entries)
        ref_entries, layout_idx = _ref_entries(
            first, descriptor_owner, "layout", layout_desc
        )
        field_entries, field_idx = _ref_entries(
            first + len(ref_entries), handle_owner, "layout",
            "Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout;", tag=9,
        )
        data, _ = _append_cp(data, ref_entries + field_entries)
        data = _cp_fix(data, _ref_fixes(first))
        data = _cp_fix(data, _ref_fixes(first + len(ref_entries)))
        entries, _ = _constant_pool(data)
        _, code_start, code_len = _method_code(data, entries, "createRenderPass")
        code = data[code_start : code_start + code_len]
        if code[-1] != 0xB0:  # areturn
            raise SystemExit(
                "patch-metallum-agent: createRenderPass does not end in areturn"
            )
        insertion = (
            b"\x59\x2b"  # dup, aload_1
            + b"\xb6" + struct.pack(">H", layout_idx)
            + b"\xb5" + struct.pack(">H", field_idx)  # putfield
        )
        data = _insert_code(
            data, "createRenderPass", code_len - 1, insertion, max_stack_delta=2
        )
    # Hand the whole descriptor to the helper before returning the
    # handle: nextSubpass resolves each subpass's attachments from it.
    # dup, aload_1, invokestatic registerPass(handle, descriptor).
    register_desc = (
        f"(L{handle_owner};L{descriptor_owner};)V"
    )
    if not _method_invokes(
        data, "createRenderPass",
        f"(L{descriptor_owner};)"
        "Lcom/mojang/renderpearl/api/commands/RenderPass;",
        HELPER_NAME, "registerPass", register_desc,
    ):
        entries, _ = _constant_pool(data)
        first = len(entries)
        ref_entries, register_idx = _ref_entries(
            first, HELPER_NAME, "registerPass", register_desc
        )
        data, _ = _append_cp(data, ref_entries)
        data = _cp_fix(data, _ref_fixes(first))
        entries, _ = _constant_pool(data)
        _, code_start, code_len = _method_code(data, entries, "createRenderPass")
        code = data[code_start : code_start + code_len]
        if code[-1] != 0xB0:  # areturn
            raise SystemExit(
                "patch-metallum-agent: createRenderPass does not end in areturn"
            )
        insertion = (
            b"\x59\x2b"  # dup, aload_1
            + b"\xb8" + struct.pack(">H", register_idx)  # invokestatic
        )
        data = _insert_code(
            data, "createRenderPass", code_len - 1, insertion, max_stack_delta=2
        )
    data = _add_method(
        data, 0x0001, "clearStencilTexture",
        "(Lcom/mojang/renderpearl/api/textures/GpuTexture;B)V",
        _delegate_build(
            HELPER_NAME, "clearStencil",
            "(Lcom/mojang/renderpearl/api/textures/GpuTexture;B)V",
            b"\x2b\x1c",  # aload_1, iload_2
        ),
    )
    return patch_encoder_cross_frame(patch_encoder_fence_guard(
        patch_encoder_timers(patch_encoder_latent(
        patch_encoder_diag(
            patch_encoder_blit_reuse(
                patch_encoder_in_flight(
                    patch_encoder_depth_clear(data)
                )
            )
        )
    ))))


def patch_encoder_cross_frame(data: bytes) -> bytes:
    """classes264 MetalCommandEncoder: cross-frame event signal.

    Hook the helper's beforeCommit immediately before the
    commitWithSignal call in submit(): the signal is then encoded
    after every sampled read of the frame (sky/clouds included)
    and before the commit, exactly once per command buffer. The
    empty second submit() per frame early-returns on a null
    command buffer and never reaches the commit, so it never
    signals; the helper additionally tracks buffer identity so a
    signal can never be encoded twice on one buffer or on an
    already-committed one. The insertion is aload_0 +
    invokestatic on top of the two commit arguments, stack-neutral
    overall, so no stack-map frame changes shape.
    """
    encoder_desc = (
        "Lcom/metallum/client/metal/render/MetalCommandEncoder;"
    )
    if _method_invokes(
        data, "submit", "()V",
        HELPER_NAME, "beforeCommit", f"({encoder_desc})V",
    ):
        return data  # already patched
    entries, _ = _constant_pool(data)
    commit_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/mtl/MTLCommandBuffer",
        "commitWithSignal", "(Ljava/lang/foreign/MemorySegment;)V",
    )
    code = _method_code_bytes(data, "submit", "()V")
    if code is None or commit_ref is None:
        raise SystemExit(
            "patch-metallum-agent: submit/commitWithSignal missing"
        )
    sites = [
        pc for pc, op, _ in _scan_code(code)
        if op == 0xB6  # invokevirtual
        and struct.unpack(">H", code[pc + 1 : pc + 3])[0] == commit_ref
    ]
    if len(sites) != 1:
        raise SystemExit(
            "patch-metallum-agent: expected one commitWithSignal "
            f"in submit, found {len(sites)}"
        )
    entries, _ = _constant_pool(data)
    first = len(entries)
    ref_entries, ref_idx = _ref_entries(
        first, HELPER_NAME, "beforeCommit", f"({encoder_desc})V"
    )
    data, _ = _append_cp(data, ref_entries)
    data = _cp_fix(data, _ref_fixes(first))
    insertion = (
        b"\x2a"  # aload_0
        + b"\xb8" + struct.pack(">H", ref_idx)  # invokestatic
    )
    return _insert_code(
        data, "submit", sites[0], insertion, max_stack_delta=1
    )


def patch_encoder_fence_guard(data: bytes) -> bytes:
    """classes264 MetalCommandEncoder: awaitSubmitCompletion guard.

    Asked about the current (not yet submitted) index with a
    nonzero timeout it threw IllegalStateException ("Cannot wait
    on a fence for the current submit"); with a zero timeout it
    returned false. A fence for the current submit is a normal
    thing to poll or wait on before submit() runs, so return
    false in both cases: NOP out the ifne that jumps to the throw
    (lcmp; ifne +5; iconst_0; ireturn), same length, no branch or
    stack-map change.
    """
    code = _method_code_bytes(
        data, "awaitSubmitCompletion", "(JJ)Z"
    )
    if code is None:
        raise SystemExit(
            "patch-metallum-agent: awaitSubmitCompletion missing"
        )
    patched = [
        pc for pc, op, _ in _scan_code(code)
        if op == 0x94  # lcmp
        and code[pc + 1 : pc + 7] == b"\x00\x00\x00\x03\xac\xbb"
    ]
    if patched:
        return data  # already patched
    sites = [
        pc for pc, op, _ in _scan_code(code)
        if op == 0x9A  # ifne
        and struct.unpack(">h", code[pc + 1 : pc + 3])[0] == 5
        and code[pc - 1] == 0x94  # lcmp
        and code[pc + 3] == 0x03  # iconst_0
        and code[pc + 4] == 0xAC  # ireturn
    ]
    if len(sites) != 1:
        raise SystemExit(
            "patch-metallum-agent: expected one current-submit "
            f"throw branch in awaitSubmitCompletion, found {len(sites)}"
        )
    entries, _ = _constant_pool(data)
    _, code_start, _ = _method_code(data, entries, "awaitSubmitCompletion")
    out = bytearray(data)
    out[code_start + sites[0] : code_start + sites[0] + 3] = (
        b"\x00\x00\x00"  # nop, nop, nop
    )
    return bytes(out)


def patch_fence_264(data: bytes) -> bytes:
    """classes264 MetalFence: negative timeout must actually wait.

    awaitCompletion(timeoutNanos) converted with timeout /
    1_000_000 unconditionally, so a negative wait-indefinitely
    timeout became a negative millisecond count, which
    awaitSubmitCompletion clamped to a zero-timeout poll. Route
    the conversion through the helper (negative -> 5000ms, the
    bound submit() itself uses): lload_1; ldc2_w; ldiv (5 bytes)
    becomes lload_1; invokestatic fenceTimeoutMs; nop, same
    length and stack shape.
    """
    if _method_invokes(
        data, "awaitCompletion", "(J)Z",
        HELPER_NAME, "fenceTimeoutMs", "(J)J",
    ):
        return data  # already patched
    code = _method_code_bytes(data, "awaitCompletion", "(J)Z")
    if code is None:
        raise SystemExit(
            "patch-metallum-agent: MetalFence.awaitCompletion missing"
        )
    sites = [
        pc for pc, op, _ in _scan_code(code)
        if op == 0x1F  # lload_1
        and code[pc + 1] == 0x14  # ldc2_w
        and code[pc + 4] == 0x6D  # ldiv
    ]
    if len(sites) != 1:
        raise SystemExit(
            "patch-metallum-agent: expected one timeout division "
            f"in awaitCompletion, found {len(sites)}"
        )
    entries, _ = _constant_pool(data)
    first = len(entries)
    ref_entries, ref_idx = _ref_entries(
        first, HELPER_NAME, "fenceTimeoutMs", "(J)J"
    )
    data, _ = _append_cp(data, ref_entries)
    data = _cp_fix(data, _ref_fixes(first))
    entries, _ = _constant_pool(data)
    _, code_start, _ = _method_code(data, entries, "awaitCompletion")
    out = bytearray(data)
    pc = sites[0]
    out[code_start + pc + 1 : code_start + pc + 5] = (
        b"\xb8" + struct.pack(">H", ref_idx) + b"\x00"
    )  # invokestatic fenceTimeoutMs; nop
    return bytes(out)


def patch_encoder_timers(data: bytes) -> bytes:
    """classes264 MetalCommandEncoder: frame-time split timers.

    Frame interval (23.40ms) against GPU time (13.20ms) on
    Mohamed's #119 leaves ~10ms unattributed, and draw counters
    cannot say whether it is CPU encode work or waiting. Bracket
    submit() and presentTextureToDrawable() with helper calls;
    the helper averages cpuMs (previous submit end to this
    submit start: game + encode), submitMs (inside submit:
    commit plus the in-flight completion wait) and presentMs
    (inside presentTextureToDrawable: drawable acquisition plus
    present encode) into the one-second perf line. Insertions
    are plain invokestatic at method entry and before the final
    return, so early returns jump onto the end call and no
    stack-map frame changes shape.
    """
    entries, _ = _constant_pool(data)
    if _find_ref(entries, HELPER_NAME, "submitStart", "()V") is not None:
        return data  # already patched
    refs = {}
    for name in ("submitStart", "submitEnd",
                 "presentStart", "presentEnd"):
        entries, _ = _constant_pool(data)
        first = len(entries)
        ref_entries, ref_idx = _ref_entries(
            first, HELPER_NAME, name, "()V"
        )
        data, _ = _append_cp(data, ref_entries)
        data = _cp_fix(data, _ref_fixes(first))
        refs[name] = ref_idx
    for method, start_name, end_name in (
        ("submit", "submitStart", "submitEnd"),
        ("presentTextureToDrawable", "presentStart", "presentEnd"),
    ):
        entries, _ = _constant_pool(data)
        _, _, code_len = _method_code(data, entries, method)
        code = _method_code_bytes(
            data, method,
            "()V" if method == "submit" else
            "(Ljava/lang/foreign/MemorySegment;"
            "Lcom/mojang/renderpearl/api/textures/GpuTextureView;)V",
        )
        if code is None or code[-1] != 0xB1:
            raise SystemExit(
                f"patch-metallum-agent: {method} does not end in return"
            )
        # End call first so the entry insertion cannot shift it.
        data = _insert_code(
            data, method, code_len - 1,
            b"\xb8" + struct.pack(">H", refs[end_name]),
        )
        data = _insert_code(
            data, method, 0,
            b"\xb8" + struct.pack(">H", refs[start_name]),
        )
    return data


def patch_encoder_depth_clear(data: bytes) -> bytes:
    """classes264 MetalCommandEncoder: pending depth clears dropped.

    createRenderPass applies a pending colour clear to the first
    colour attachment, but for the depth attachment it only removed
    the pendingDepthClears entry and threw the value away, so the
    pass loaded whatever depth the previous frame left. That is
    build #49's blinking clouds, speckled skin and arm clipped by
    the water surface: the game clears main depth to 0 every frame
    (and again before the hand pass) through the pending-clear API,
    and none of those clears ever landed. Turn that one remove into
    a get so the entry survives until the helper's registerPass /
    nextSubpass applies it to the pass before the first draw.
    """
    entries, _ = _constant_pool(data)
    pending_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/MetalCommandEncoder",
        "pendingDepthClears", "Ljava/util/Map;",
    )
    remove_ref = _find_ref(
        entries, "java/util/Map", "remove",
        "(Ljava/lang/Object;)Ljava/lang/Object;",
    )
    if pending_ref is None or remove_ref is None:
        raise SystemExit(
            "patch-metallum-agent: pendingDepthClears/Map.remove missing"
        )
    _, code_start, code_len = _method_code(data, entries, "createRenderPass")
    code = data[code_start : code_start + code_len]
    # getfield pendingDepthClears; aload <depth texture local>;
    # invokeinterface Map.remove -- the depth one is the only
    # pendingDepthClears read in createRenderPass.
    hits = []
    for pc, op, _ in _scan_code(code):
        if op != 0xB4 or struct.unpack(
            ">H", code[pc + 1 : pc + 3]
        )[0] != pending_ref:
            continue
        following = [
            (p, o) for p, o, _ in _scan_code(code[pc:])
        ]
        if len(following) < 3:
            continue
        invoke_pc, invoke_op = following[2]
        if invoke_op == 0xB9:
            hits.append(pc + invoke_pc)
    if len(hits) != 1:
        raise SystemExit(
            "patch-metallum-agent: expected one pendingDepthClears "
            f"invoke in createRenderPass, found {len(hits)}"
        )
    invoke_pc = hits[0]
    called = struct.unpack(">H", code[invoke_pc + 1 : invoke_pc + 3])[0]
    get_ref = _find_ref(
        entries, "java/util/Map", "get",
        "(Ljava/lang/Object;)Ljava/lang/Object;",
    )
    if get_ref is not None and called == get_ref:
        return data  # already patched
    if called != remove_ref:
        raise SystemExit(
            "patch-metallum-agent: pendingDepthClears invoke is not "
            "Map.remove"
        )
    if get_ref is None:
        first = len(entries)
        ref_entries, get_ref = _ref_entries(
            first, "java/util/Map", "get",
            "(Ljava/lang/Object;)Ljava/lang/Object;", tag=11,
        )
        data, _ = _append_cp(data, ref_entries)
        data = _cp_fix(data, _ref_fixes(first))
        entries, _ = _constant_pool(data)
        _, code_start, _ = _method_code(data, entries, "createRenderPass")
    out = bytearray(data)
    out[code_start + invoke_pc + 1 : code_start + invoke_pc + 3] = (
        struct.pack(">H", get_ref)
    )
    return bytes(out)


def patch_encoder_in_flight(data: bytes) -> bytes:
    """classes264 MetalCommandEncoder: three submits in flight.

    MAX_SUBMITS_IN_FLIGHT was 1 and submit() awaited the command
    buffer it had just committed, serialising CPU encoding and GPU
    execution every frame -- part of build #49's bad performance
    (36.78 FPS, 21.41 ms GPU, 27.19 ms frame interval at render
    distance 32). Upstream MetalUniversal runs three submits in
    flight; match it: grow the in-flight/semaphore arrays to 3,
    take the slot modulo 3, and wait for the submit three frames
    back instead of the current one. Each slot's semaphore is then
    still signalled once and waited once, and the replaced
    in-flight occupant (frame N-3) is closed only after frame N-3
    completed. The destruction queue rotates over 4 slots: rotate()
    advances then runs a slot, so a runnable queued during frame N
    runs at submit N+3, after frame N's completion has been awaited
    (submit N+3 waits for N); MetalTransientMemory.rotate
    queues its CPU staging free there too (patch_transient_264).
    Handles both the original jar (1) and jars patched by the
    earlier two-in-flight version of this patch.
    """
    entries, _ = _constant_pool(data)
    _, code_start, code_len = _method_code(data, entries, "<init>")
    code = bytearray(data[code_start : code_start + code_len])
    changed = False
    for pc, op, _ in list(_scan_code(bytes(code))):
        if op not in (0x04, 0x05, 0x06):  # iconst_1/2/3
            continue
        nxt = pc + 1
        if nxt >= len(code):
            continue
        if code[nxt] == 0xBD:  # anewarray
            cls_idx = struct.unpack(">H", code[nxt + 1 : nxt + 3])[0]
            cls = entries[cls_idx]
            name = _utf(entries, cls[1]) if cls and cls[0] == 7 else ""
            if name.endswith("MetalCommandEncoder$InFlight") or name == (
                "java/lang/foreign/MemorySegment"
            ):
                if code[pc] in (0x04, 0x05):
                    code[pc] = 0x06  # iconst_3
                    changed = True
                elif code[pc] != 0x06:
                    raise SystemExit(
                        "patch-metallum-agent: unexpected in-flight "
                        "array size"
                    )
        elif code[nxt] == 0xB7:  # invokespecial
            ref = struct.unpack(">H", code[nxt + 1 : nxt + 3])[0]
            entry = entries[ref]
            if entry and entry[0] == 10:
                owner = _utf(entries, entries[entry[1][0]][1])
                if owner.endswith("MetalDestructionQueue"):
                    if code[pc] in (0x04, 0x05, 0x06):
                        code[pc] = 0x07  # iconst_4
                        changed = True
                    elif code[pc] != 0x07:
                        raise SystemExit(
                            "patch-metallum-agent: unexpected "
                            "destruction queue size"
                        )
        elif (
            pc > 0 and code[pc - 1] == 0x1C  # iload_2
            and code[nxt] == 0xA2  # if_icmpge (semaphore loop bound)
        ):
            if code[pc] in (0x04, 0x05):
                code[pc] = 0x06
                changed = True
            elif code[pc] != 0x06:
                raise SystemExit(
                    "patch-metallum-agent: unexpected semaphore loop "
                    "bound"
                )
    if changed:
        out = bytearray(data)
        out[code_start : code_start + code_len] = code
        data = bytes(out)
    # submit(): slot = currentSubmitIndex % 1 and the post-commit
    # wait for currentSubmitIndex - 1 both become 3. There is no
    # lconst_3, so lconst_1 becomes iconst_3 + i2l; jars patched by
    # the two-in-flight version carry iconst_2 + i2l instead, and
    # jars patched by the removed sky/clouds diagnostic (builds
    # #68/#69, one submit in flight) carry iconst_1 + i2l, which
    # must also upgrade or a cached diagnostic jar would silently
    # stay serialised.
    entries, _ = _constant_pool(data)
    index_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/MetalCommandEncoder",
        "currentSubmitIndex", "J",
    )
    if index_ref is None:
        raise SystemExit(
            "patch-metallum-agent: currentSubmitIndex ref missing"
        )
    _, code_start, code_len = _method_code(data, entries, "submit")
    code = data[code_start : code_start + code_len]
    targets = []
    upgrade = []
    for pc, op, _ in _scan_code(code):
        if op != 0xB4 or struct.unpack(
            ">H", code[pc + 1 : pc + 3]
        )[0] != index_ref:
            continue
        # getfield currentSubmitIndex; <const>; lrem/lsub
        const_pc = pc + 3
        if const_pc + 1 >= len(code):
            continue
        if code[const_pc] == 0x0A and code[const_pc + 1] in (0x71, 0x65):
            targets.append(const_pc)
        elif (
            code[const_pc] in (0x04, 0x05) and code[const_pc + 1] == 0x85
            and code[const_pc + 2] in (0x71, 0x65)
        ):
            upgrade.append(const_pc)
        elif (
            code[const_pc] == 0x06 and code[const_pc + 1] == 0x85
            and code[const_pc + 2] in (0x71, 0x65)
        ):
            pass  # already patched
    if targets or upgrade:
        if len(targets) + len(upgrade) != 2:
            raise SystemExit(
                "patch-metallum-agent: expected slot and wait "
                f"constants in submit, found {len(targets) + len(upgrade)}"
            )
        out = bytearray(data)
        for const_pc in targets + upgrade:
            out[code_start + const_pc] = 0x06  # iconst_3
        data = bytes(out)
        for const_pc in sorted(targets, reverse=True):
            data = _insert_code(data, "submit", const_pc + 1, b"\x85")
    return data


def patch_transient_264(data: bytes) -> bytes:
    """classes264 MetalTransientMemory: defer the CPU staging free.

    rotate() ran the CPU block allocator's free runnable immediately
    and queued only the GPU one. With three submits in flight the
    next frame could then overwrite staging blocks whose blit the
    GPU has not executed yet. The helper's rotateTransient queues
    both frees through the destruction queue instead.
    """
    for field_name, field_desc in (
        ("cpuBlockAllocator",
         "Lcom/mojang/renderpearl/backend/util/"
         "TransientBlockAllocator;"),
        ("gpuBlockAllocator",
         "Lcom/mojang/renderpearl/backend/util/"
         "TransientBlockAllocator;"),
        ("encoder",
         "Lcom/metallum/client/metal/render/MetalCommandEncoder;"),
    ):
        data = _make_package_private(data, "fields", field_name, field_desc)
    pass_desc = (
        "Lcom/metallum/client/metal/render/MetalTransientMemory;"
    )
    if not _method_invokes(
        data, "rotate", "()V",
        HELPER_NAME, "rotateTransient", f"({pass_desc})V",
    ):
        data = _replace_method_code(
            data, "rotate", "()V",
            _delegate_build(
                HELPER_NAME, "rotateTransient",
                f"({pass_desc})V", b"\x2a",
            ),
        )
    return data


def patch_render_pass_264(data: bytes) -> bytes:
    """classes264 MetalRenderPass: nextSubpass/setViewport are new on
    RenderPassBackend, and IS_RUNNING_IN_IDE no longer exists."""
    data = _make_package_private(
        data, "fields", "device",
        "Lcom/metallum/client/metal/render/MetalDevice;",
    )
    # Subpass retargeting rewrites the delegate's targets between
    # subpasses, so the target/clear fields can no longer be private
    # final, and the helper needs the encoder/pipeline/render area.
    for field_name, field_desc in (
        ("commandEncoder",
         "Lcom/metallum/client/metal/render/MetalCommandEncoder;"),
        ("colorTexture",
         "Lcom/mojang/renderpearl/api/textures/GpuTextureView;"),
        ("depthTexture",
         "Lcom/mojang/renderpearl/api/textures/GpuTextureView;"),
        ("renderArea", "Lcom/metallum/shims/RenderArea;"),
        ("clearColor", "Lorg/joml/Vector4fc;"),
        ("clearDepthEnabled", "Z"),
        ("clearDepthValue", "D"),
        ("compiledPipeline",
         "Lcom/metallum/client/metal/render/MetalCompiledRenderPipeline;"),
    ):
        data = _make_package_private(data, "fields", field_name, field_desc)
    for field_name, field_desc in (
        ("colorTexture",
         "Lcom/mojang/renderpearl/api/textures/GpuTextureView;"),
        ("depthTexture",
         "Lcom/mojang/renderpearl/api/textures/GpuTextureView;"),
        ("clearDepthValue", "D"),
    ):
        data = _set_access(
            data, "fields", field_name, field_desc, clear=0x0010
        )
    # Second colour attachment for MRT subpasses (OIT transmittance
    # writes both transmittance bins), its pending clear, and the
    # load/store flags the Objective-C encoder descriptor needs.
    data = _add_field(
        data, 0x0000, "secondColorTexture",
        "Lcom/mojang/renderpearl/api/textures/GpuTextureView;",
    )
    data = _add_field(data, 0x0000, "clearColor2", "Lorg/joml/Vector4fc;")
    for flag in (
        "colorLoad", "colorStore", "secondLoad", "secondStore",
        "depthLoad", "depthStore", "amethystColourless",
    ):
        data = _add_field(data, 0x0000, flag, "Z")
    data = _make_package_private(
        data, "fields", "uniforms", "Ljava/util/HashMap;"
    )
    data = _make_package_private(
        data, "fields", "samplers", "Ljava/util/HashMap;"
    )
    # Texel buffer views are cached in the helper (upstream
    # MetalUniversal's getOrCreateTexelView) instead of allocating a
    # native texture view per draw.
    texel_desc = (
        "(Lcom/metallum/client/metal/render/MetalRenderPass;"
        "Lcom/metallum/client/metal/render/mtl/MTLRenderCommandEncoder;"
        "Lcom/metallum/client/metal/render/"
        "MetalCompiledRenderPipeline$ResourceBinding;)V"
    )
    if not _method_invokes(
        data, "pushTexelBufferDescriptor",
        "(Lcom/metallum/client/metal/render/mtl/MTLRenderCommandEncoder;"
        "Lcom/metallum/client/metal/render/"
        "MetalCompiledRenderPipeline$ResourceBinding;)V",
        HELPER_NAME, "pushTexelBufferDescriptor", texel_desc,
    ):
        data = _replace_method_code(
            data, "pushTexelBufferDescriptor",
            "(Lcom/metallum/client/metal/render/mtl/"
            "MTLRenderCommandEncoder;"
            "Lcom/metallum/client/metal/render/"
            "MetalCompiledRenderPipeline$ResourceBinding;)V",
            _delegate_build(
                HELPER_NAME, "pushTexelBufferDescriptor", texel_desc,
                b"\x2a\x2b\x2c",  # aload_0, aload_1, aload_2
            ),
        )
    # pushDescriptor moves to the helper: it skips the native
    # downcall when the same slice/view is already bound at the
    # same index+stage on the same encoder (globals/fog/atlas/input
    # attachments repeat for long terrain runs, and bindDrawState
    # re-pushes every dirty descriptor on every draw).
    if not _method_invokes(
        data, "pushDescriptor",
        "(Lcom/metallum/client/metal/render/mtl/MTLRenderCommandEncoder;"
        "Lcom/metallum/client/metal/render/"
        "MetalCompiledRenderPipeline$ResourceBinding;)V",
        HELPER_NAME, "pushDescriptor", texel_desc,
    ):
        data = _replace_method_code(
            data, "pushDescriptor",
            "(Lcom/metallum/client/metal/render/mtl/"
            "MTLRenderCommandEncoder;"
            "Lcom/metallum/client/metal/render/"
            "MetalCompiledRenderPipeline$ResourceBinding;)V",
            _delegate_build(
                HELPER_NAME, "pushDescriptor", texel_desc,
                b"\x2a\x2b\x2c",  # aload_0, aload_1, aload_2
            ),
        )
    data = _silence_prints(data, {"bindDrawState", "setPipeline"})
    entries, _ = _constant_pool(data)
    ide_ref = _find_ref(
        entries, "net/minecraft/SharedConstants", "IS_RUNNING_IN_IDE", "Z"
    )
    if ide_ref is not None:
        _, code_start, code_len = _method_code(data, entries, "<clinit>")
        code = data[code_start : code_start + code_len]
        getstatic = b"\xb2" + struct.pack(">H", ide_ref)
        pc = code.find(getstatic)
        if pc < 0:
            pass  # already replaced; the reference stays in the pool
        elif code.find(getstatic, pc + 1) >= 0:
            raise SystemExit(
                "patch-metallum-agent: IS_RUNNING_IN_IDE read not unique"
            )
        if pc >= 0:
            out = bytearray(data)
            # iconst_0, nop, nop -- VALIDATION stays false, same length.
            out[code_start + pc : code_start + pc + 3] = b"\x03\x00\x00"
            data = bytes(out)
    data = _add_method(
        data, 0x0001, "nextSubpass", "()V",
        lambda first: ([], {}, b"\xb1", 0, 1),  # return
    )
    # renderEncoder()/materializePendingClear() move to the helper: it
    # creates the MRT encoder when the active subpass has two colour
    # attachments and materialises pending clears even when no
    # pipeline is bound yet (the original renderEncoder returned null
    # then, silently dropping the clear of a subpass with no draws).
    pass_desc = "Lcom/metallum/client/metal/render/MetalRenderPass;"
    if not _method_invokes(
        data, "materializePendingClear", "()V",
        HELPER_NAME, "materializePendingClear", f"({pass_desc})V",
    ):
        data = _replace_method_code(
            data, "materializePendingClear", "()V",
            _delegate_build(
                HELPER_NAME, "materializePendingClear",
                f"({pass_desc})V", b"\x2a",
            ),
        )
    encoder_desc = (
        "()Lcom/metallum/client/metal/render/mtl/MTLRenderCommandEncoder;"
    )
    if not _method_invokes(
        data, "renderEncoder", encoder_desc,
        HELPER_NAME, "renderEncoder", f"({pass_desc}){encoder_desc[2:]}",
    ):
        data = _replace_method_code(
            data, "renderEncoder", encoder_desc,
            _delegate_build(
                HELPER_NAME, "renderEncoder",
                f"({pass_desc}){encoder_desc[2:]}", b"\x2a", b"\xb0",
            ),
        )
    return _add_method(
        data, 0x0001, "setViewport", "(IIII)V",
        _delegate_build(
            HELPER_NAME, "setViewport",
            "(Lcom/metallum/client/metal/render/MetalRenderPass;IIII)V",
            b"\x2a\x1b\x1c\x1d\x15\x04",  # aload_0, iload_1..iload 4
        ),
    )


def patch_handle_264(data: bytes) -> bytes:
    """classes264 MetalRenderPassHandle: implement the 26.4 RenderPass
    additions and UniformUploader, and retire the old
    drawMultipleIndexed that reads Draw accessors 26.4 removed."""
    handle_desc = (
        "Lcom/metallum/client/metal/render/"
        "MetalCommandEncoder$MetalRenderPassHandle;"
    )
    data = _make_inner_package_private(
        data,
        "com/metallum/client/metal/render/"
        "MetalCommandEncoder$MetalRenderPassHandle",
    )
    data = _make_package_private(
        data, "fields", "delegate",
        "Lcom/metallum/client/metal/render/MetalRenderPass;",
    )
    data = _add_field(
        data, 0x0000, "layout",
        "Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout;",
    )
    data = _add_field(data, 0x0000, "currentSubpassIndex", "I")
    # The full descriptor (every subpass's attachments and clears) and
    # which attachments have already had their clear applied, so a
    # shared attachment is cleared once, at its first subpass.
    data = _add_field(
        data, 0x0000, "descriptor",
        "Lcom/mojang/renderpearl/api/commands/RenderPassDescriptor;",
    )
    data = _add_field(data, 0x0000, "clearedColorMask", "J")
    data = _add_field(data, 0x0000, "depthCleared", "Z")
    # Whether the pass actually carries a clear (descriptor clear
    # value or applied pending clear), as opposed to merely
    # targeting attachments: closePass gates its explicit encoder
    # end on this, so non-clear passes keep
    # reusing the open encoder.
    data = _add_field(data, 0x0000, "hasClear", "Z")
    data = _add_interface(
        data, "com/mojang/renderpearl/api/commands/RenderPass$UniformUploader"
    )

    def field_build(field_name, field_desc, suffix):
        def build(first):
            ref_entries, ref_idx = _ref_entries(
                first,
                "com/metallum/client/metal/render/"
                "MetalCommandEncoder$MetalRenderPassHandle",
                field_name, field_desc, tag=9,
            )
            code = b"\x2a\xb4" + struct.pack(">H", ref_idx) + suffix
            return ref_entries, _ref_fixes(first), code, 1, 1

        return build

    data = _add_method(
        data, 0x0001, "layout",
        "()Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout;",
        field_build(
            "layout",
            "Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout;",
            b"\xb0",
        ),
    )
    data = _add_method(
        data, 0x0001, "activeSubpass",
        "()Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout$Subpass;",
        _delegate_build(
            HELPER_NAME, "activeSubpass",
            f"({handle_desc})"
            "Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout$Subpass;",
            b"\x2a", b"\xb0",
        ),
    )
    data = _add_method(
        data, 0x0001, "nextSubpass", "()V",
        _delegate_build(
            HELPER_NAME, "nextSubpass", f"({handle_desc})V", b"\x2a"
        ),
    )
    # setViewport delegates to the backend pass.
    def viewport_build(first):
        ref_entries, ref_idx = _ref_entries(
            first, "com/metallum/client/metal/render/MetalRenderPass",
            "setViewport", "(IIII)V",
        )
        field_entries, field_idx = _ref_entries(
            first + len(ref_entries),
            "com/metallum/client/metal/render/"
            "MetalCommandEncoder$MetalRenderPassHandle",
            "delegate",
            "Lcom/metallum/client/metal/render/MetalRenderPass;", tag=9,
        )
        code = (
            b"\x2a\xb4" + struct.pack(">H", field_idx)
            + b"\x1b\x1c\x1d\x15\x04"
            + b"\xb6" + struct.pack(">H", ref_idx)
            + b"\xb1"
        )
        fixes = _ref_fixes(first)
        fixes.update(_ref_fixes(first + len(ref_entries)))
        return ref_entries + field_entries, fixes, code, 5, 5

    data = _add_method(data, 0x0001, "setViewport", "(IIII)V", viewport_build)
    # setUniform(String, GpuTextureView): input attachment binding.
    def uniform_build(first):
        ref_entries, ref_idx = _ref_entries(
            first, HELPER_NAME, "bindInputAttachment",
            "(Lcom/metallum/client/metal/render/MetalRenderPass;"
            "Ljava/lang/String;"
            "Lcom/mojang/renderpearl/api/textures/GpuTextureView;)V",
        )
        field_entries, field_idx = _ref_entries(
            first + len(ref_entries),
            "com/metallum/client/metal/render/"
            "MetalCommandEncoder$MetalRenderPassHandle",
            "delegate",
            "Lcom/metallum/client/metal/render/MetalRenderPass;", tag=9,
        )
        code = (
            b"\x2a\xb4" + struct.pack(">H", field_idx)
            + b"\x2b\x2c"
            + b"\xb8" + struct.pack(">H", ref_idx)
            + b"\xb1"
        )
        fixes = _ref_fixes(first)
        fixes.update(_ref_fixes(first + len(ref_entries)))
        return ref_entries + field_entries, fixes, code, 3, 3

    data = _add_method(
        data, 0x0001, "setUniform",
        "(Ljava/lang/String;"
        "Lcom/mojang/renderpearl/api/textures/GpuTextureView;)V",
        uniform_build,
    )
    data = _add_method(
        data, 0x0001, "drawMultipleIndexed",
        "(Ljava/util/Collection;Ljava/util/Collection;Ljava/lang/Object;)V",
        _delegate_build(
            HELPER_NAME, "drawMultipleIndexed",
            f"({handle_desc}Ljava/util/Collection;"
            "Ljava/util/Collection;Ljava/lang/Object;)V",
            b"\x2a\x2b\x2c\x2d",
        ),
    )
    # The old 5-argument drawMultipleIndexed reads Draw.slot() etc.,
    # which 26.4 removed; forward it to the new signature instead.
    entries, _ = _constant_pool(data)
    slot_ref = _find_ref(
        entries, "com/mojang/renderpearl/api/commands/RenderPass$Draw",
        "slot", "()I",
    )
    slot_used = False
    if slot_ref is not None:
        # _method_code finds by name; the old 5-argument method is the
        # first drawMultipleIndexed in the class.
        _, cs, cl = _method_code(data, entries, "drawMultipleIndexed")
        code0 = data[cs : cs + cl]
        slot_used = any(
            op in (0xB6, 0xB8, 0xB9)
            and struct.unpack(">H", code0[pc + 1 : pc + 3])[0] == slot_ref
            for pc, op, _ in _scan_code(code0)
        )
    if slot_used:
        def forward_build(first):
            ref_entries, ref_idx = _ref_entries(
                first,
                "com/metallum/client/metal/render/"
                "MetalCommandEncoder$MetalRenderPassHandle",
                "drawMultipleIndexed",
                "(Ljava/util/Collection;Ljava/util/Collection;"
                "Ljava/lang/Object;)V",
            )
            # aload_0, aload_1, aload 4, aload 5, invokevirtual, return
            code = (
                b"\x2a\x2b\x19\x04\x19\x05"
                + b"\xb6" + struct.pack(">H", ref_idx)
                + b"\xb1"
            )
            return ref_entries, _ref_fixes(first), code, 4, 6

        data = _replace_method_code(
            data, "drawMultipleIndexed",
            "(Ljava/util/Collection;"
            "Lcom/mojang/renderpearl/api/buffers/GpuBuffer;"
            "Lcom/mojang/renderpearl/api/pipeline/IndexType;"
            "Ljava/util/Collection;Ljava/lang/Object;)V",
            forward_build,
        )
    # close() is a no-op upstream, so a pass with zero draws never
    # lands its descriptor clear and the pooled target keeps last
    # frame's contents (stale clouds/sky/outline). Route it to the
    # helper, which materializes any clear still pending; after
    # draws the clear fields are already nulled, so it is a no-op.
    if not _method_invokes(
        data, "close", "()V",
        HELPER_NAME, "closePass", f"({handle_desc})V",
    ):
        data = _replace_method_code(
            data, "close", "()V",
            _delegate_build(
                HELPER_NAME, "closePass", f"({handle_desc})V", b"\x2a"
            ),
        )
    return data


def patch_pipeline_264(data: bytes) -> bytes:
    """classes264 MetalCompiledRenderPipeline: derive the pipeline
    colour format and blend operations instead of hardcoding them.

    The constructor stored MTLPixelFormat.RGBA8Unorm as the colour
    attachment format of every pipeline. classes262 derived it from
    the colour target, but in 26.4 ColorTargetState no longer carries
    a format -- it lives in the subpass layout's attachmentFormats,
    indexed by the subpass's colour attachments -- and the 264 port
    dropped the derivation. The water-mask pipeline therefore failed
    to create on Mohamed's build #44 log ("fragment shader color
    output does not have enough components"): rendertype_water_mask
    writes one float into an R32_FLOAT attachment, but the pipeline
    descriptor claimed RGBA8Unorm, so its draws were skipped and the
    boat water mask was never written. OIT pipelines likewise got
    RGBA8Unorm descriptors for RGBA16/32Float attachments.

    createPipeline also passed MTLBlendOperation.Add for both the
    colour and alpha equations, ignoring BlendEquation.op();
    classes262's MTLBlendOperation.from(BlendOp) was deleted in the
    264 set. Vanilla's BlendFunction.MAX (water mask, one OIT
    depth-bounds pipeline) summed depths instead of taking the max.

    Two private static helpers are added to the pipeline class and
    the three hardcoded getstatics are rewired to them. A subpass
    with no colour attachments (depth-only pass) gets
    MTLPixelFormat.Invalid, matching the colourless encoder the
    helper builds for it; the old RGBA8Unorm fallback mismatched
    that encoder and depth-only passes threw in createRenderPass
    before even reaching pipeline creation.

    The native descriptor still only expresses colour attachment 0,
    so createPipeline additionally hands the descriptor to the
    compat helper before making the pipeline state; for an MRT
    subpass (Fabulous/OIT transmittance writes two bins) it sets
    attachment 1+'s pixel format, blend state and write mask through
    the Objective-C runtime. Without that the transmittance pipeline
    had no second output and the bins stayed at their clear value.
    """
    owner = "com/metallum/client/metal/render/MetalCompiledRenderPipeline"
    create_info = (
        "com/mojang/renderpearl/api/pipeline/"
        "CompiledRenderPipeline$CreateInfo"
    )
    subpass = "com/mojang/renderpearl/api/pipeline/RenderPassLayout$Subpass"
    layout = "com/mojang/renderpearl/api/pipeline/RenderPassLayout"
    byte_list = "it/unimi/dsi/fastutil/bytes/ByteList"
    pixel_format = "com/metallum/client/metal/render/mtl/MTLPixelFormat"
    pixel_desc = f"L{pixel_format};"
    blend_op = "com/mojang/renderpearl/api/pipeline/BlendOp"
    blend_operation = "com/metallum/client/metal/render/mtl/MTLBlendOperation"
    blend_operation_desc = f"L{blend_operation};"
    color_format_desc = f"(L{create_info};){pixel_desc}"
    blend_desc = f"(L{blend_op};){blend_operation_desc}"

    def compose(first, specs):
        entries = []
        fixes = {}
        refs = []
        for spec_owner, name, descriptor, tag in specs:
            segment, ref = _ref_entries(
                first + len(entries), spec_owner, name, descriptor, tag=tag
            )
            fixes.update(_ref_fixes(first + len(entries)))
            entries += segment
            refs.append(ref)
        return entries, fixes, refs

    def color_format_build(first):
        specs = [
            (create_info, "subpass", f"()L{subpass};", 10),
            (subpass, "colorAttachments", f"()L{byte_list};", 10),
            (byte_list, "isEmpty", "()Z", 11),
            (pixel_format, "Invalid", pixel_desc, 9),
            (subpass, "renderPassLayout", f"()L{layout};", 10),
            (layout, "attachmentFormats", "()Ljava/util/List;", 10),
            (byte_list, "getByte", "(I)B", 11),
            ("java/util/List", "get", "(I)Ljava/lang/Object;", 11),
            (
                pixel_format, "from",
                f"(Lcom/mojang/renderpearl/api/GpuFormat;){pixel_desc}", 10,
            ),
        ]
        entries, fixes, refs = compose(first, specs)
        # Class entry for the checkcast, after the reference segments.
        cast_idx = first + len(entries) + 1
        entries += [
            (1, b"com/mojang/renderpearl/api/GpuFormat"),
            (7, first + len(entries)),
        ]
        code = (
            b"\x2a"  # aload_0 (CreateInfo)
            + b"\xb6" + struct.pack(">H", refs[0])  # subpass()
            + b"\x4c"  # astore_1
            + b"\x2b"  # aload_1
            + b"\xb6" + struct.pack(">H", refs[1])  # colorAttachments()
            + b"\x4d"  # astore_2
            + b"\x2c"  # aload_2
            + b"\xb9" + struct.pack(">H", refs[2]) + b"\x01\x00"  # isEmpty()
            + b"\x99\x00\x07"  # ifeq -> derive (pc 23)
            + b"\xb2" + struct.pack(">H", refs[3])  # RGBA8Unorm fallback
            + b"\xb0"  # areturn
            # pc 23: MTLPixelFormat.from(layout.attachmentFormats()
            #     .get(colorAttachments.getByte(0)))
            + b"\x2b"
            + b"\xb6" + struct.pack(">H", refs[4])  # renderPassLayout()
            + b"\xb6" + struct.pack(">H", refs[5])  # attachmentFormats()
            + b"\x2c\x03"  # aload_2, iconst_0
            + b"\xb9" + struct.pack(">H", refs[6]) + b"\x02\x00"  # getByte(0)
            + b"\xb9" + struct.pack(">H", refs[7]) + b"\x02\x00"  # List.get
            + b"\xc0" + struct.pack(">H", cast_idx)  # checkcast GpuFormat
            + b"\xb8" + struct.pack(">H", refs[8])  # MTLPixelFormat.from
            + b"\xb0"  # areturn
        )
        # One full frame at pc 23: locals CreateInfo, Subpass, ByteList
        # (the class entries of the first three reference segments),
        # empty stack. First-frame offset_delta is the pc itself.
        stackmap = (
            struct.pack(">HBH", 1, 255, 23)
            + struct.pack(">H", 3)
            + b"\x07" + struct.pack(">H", first + 1)
            + b"\x07" + struct.pack(">H", first + 7)
            + b"\x07" + struct.pack(">H", first + 13)
            + struct.pack(">H", 0)
        )
        return entries, fixes, code, 3, 3, stackmap

    def blend_operation_build(first):
        # MTLBlendOperation declares Add, Subtract, ReverseSubtract,
        # Min, Max in the same order as BlendOp's ADD, SUBTRACT,
        # REVERSE_SUBTRACT, MIN, MAX (verified against both jars), so
        # the conversion is values()[op.ordinal()].
        specs = [
            (blend_operation, "values", f"()[{blend_operation_desc}", 10),
            ("java/lang/Enum", "ordinal", "()I", 10),
        ]
        entries, fixes, refs = compose(first, specs)
        code = (
            b"\xb8" + struct.pack(">H", refs[0])  # values()
            + b"\x2a"  # aload_0 (BlendOp)
            + b"\xb6" + struct.pack(">H", refs[1])  # ordinal()
            + b"\x32"  # aaload
            + b"\xb0"  # areturn
        )
        return entries, fixes, code, 2, 1

    data = _add_method(
        data, 0x000A, "amethystColorFormat", color_format_desc,
        color_format_build,
    )
    data = _add_method(
        data, 0x000A, "amethystBlendOperation", blend_desc,
        blend_operation_build,
    )
    # Cached jars patched by older scripts carry amethystColorFormat
    # with the RGBA8Unorm depth-only fallback; migrate it to Invalid.
    entries, _ = _constant_pool(data)
    rgba_fallback = _find_ref(entries, pixel_format, "RGBA8Unorm",
                              pixel_desc)
    if rgba_fallback is not None:
        _, cs, cl = _method_code(data, entries, "amethystColorFormat")
        code = data[cs : cs + cl]
        hits = [
            pc for pc, op, _ in _scan_code(code)
            if op == 0xB2
            and struct.unpack(">H", code[pc + 1 : pc + 3])[0]
            == rgba_fallback
        ]
        if hits:
            if len(hits) != 1:
                raise SystemExit(
                    "patch-metallum-agent: expected one RGBA8Unorm "
                    "fallback in amethystColorFormat"
                )
            invalid_ref = _find_ref(entries, pixel_format, "Invalid",
                                    pixel_desc)
            if invalid_ref is None:
                first = len(entries)
                ref_entries, invalid_ref = _ref_entries(
                    first, pixel_format, "Invalid", pixel_desc, tag=9
                )
                data, _ = _append_cp(data, ref_entries)
                data = _cp_fix(data, _ref_fixes(first))
                entries, _ = _constant_pool(data)
                _, cs, _ = _method_code(
                    data, entries, "amethystColorFormat"
                )
            out = bytearray(data)
            out[cs + hits[0] + 1 : cs + hits[0] + 3] = struct.pack(
                ">H", invalid_ref
            )
            data = bytes(out)

    def getstatic_hits(data, method_name, ref):
        entries, _ = _constant_pool(data)
        _, code_start, code_len = _method_code(data, entries, method_name)
        code = data[code_start : code_start + code_len]
        return [
            pc for pc, op, _ in _scan_code(code)
            if op == 0xB2
            and struct.unpack(">H", code[pc + 1 : pc + 3])[0] == ref
        ]

    def invoke_hits(data, method_name, ref):
        entries, _ = _constant_pool(data)
        _, code_start, code_len = _method_code(data, entries, method_name)
        code = data[code_start : code_start + code_len]
        return [
            pc for pc, op, _ in _scan_code(code)
            if op == 0xB8
            and struct.unpack(">H", code[pc + 1 : pc + 3])[0] == ref
        ]

    # Constructor: getstatic RGBA8Unorm -> amethystColorFormat(info),
    # where the CreateInfo is local 2.
    entries, _ = _constant_pool(data)
    rgba_ref = _find_ref(entries, pixel_format, "RGBA8Unorm", pixel_desc)
    if rgba_ref is None:
        raise SystemExit("patch-metallum-agent: RGBA8Unorm ref missing")
    hits = getstatic_hits(data, "<init>", rgba_ref)
    if hits:
        if len(hits) != 1:
            raise SystemExit(
                "patch-metallum-agent: expected one RGBA8Unorm read in "
                f"pipeline constructor, found {len(hits)}"
            )
        first = len(entries)
        ref_entries, new_idx = _ref_entries(
            first, owner, "amethystColorFormat", color_format_desc
        )
        data, _ = _append_cp(data, ref_entries)
        data = _cp_fix(data, _ref_fixes(first))
        entries, _ = _constant_pool(data)
        _, code_start, _ = _method_code(data, entries, "<init>")
        out = bytearray(data)
        out[code_start + hits[0]] = 0xB8  # invokestatic
        out[code_start + hits[0] + 1 : code_start + hits[0] + 3] = (
            struct.pack(">H", new_idx)
        )
        data = _insert_code(bytes(out), "<init>", hits[0], b"\x2c")
    else:
        ref = _find_ref(entries, owner, "amethystColorFormat",
                        color_format_desc)
        if ref is None or len(invoke_hits(data, "<init>", ref)) != 1:
            raise SystemExit(
                "patch-metallum-agent: pipeline colour format neither "
                "hardcoded nor derived"
            )

    # createPipeline: both getstatic Add reads become
    # amethystBlendOperation(blendFunction.color()/alpha().op()),
    # where the BlendFunction is local 14.
    entries, _ = _constant_pool(data)
    add_ref = _find_ref(
        entries, blend_operation, "Add", blend_operation_desc
    )
    if add_ref is None:
        raise SystemExit("patch-metallum-agent: MTLBlendOperation.Add missing")
    hits = getstatic_hits(data, "createPipeline", add_ref)
    if hits:
        if len(hits) != 2:
            raise SystemExit(
                "patch-metallum-agent: expected two Add reads in "
                f"createPipeline, found {len(hits)}"
            )
        blend_function = "com/mojang/renderpearl/api/pipeline/BlendFunction"
        blend_equation = "com/mojang/renderpearl/api/pipeline/BlendEquation"
        color_ref = _find_ref(
            entries, blend_function, "color", f"()L{blend_equation};"
        )
        alpha_ref = _find_ref(
            entries, blend_function, "alpha", f"()L{blend_equation};"
        )
        if color_ref is None or alpha_ref is None:
            raise SystemExit(
                "patch-metallum-agent: BlendFunction colour/alpha missing"
            )
        first = len(entries)
        specs = [
            (owner, "amethystBlendOperation", blend_desc, 10),
            (blend_equation, "op", f"()L{blend_op};", 10),
        ]
        ref_entries, fixes, refs = compose(first, specs)
        data, _ = _append_cp(data, ref_entries)
        data = _cp_fix(data, fixes)
        # Second site first so the first site's pc does not move.
        for pc, equation_ref in ((hits[1], alpha_ref), (hits[0], color_ref)):
            entries, _ = _constant_pool(data)
            _, code_start, _ = _method_code(data, entries, "createPipeline")
            out = bytearray(data)
            out[code_start + pc] = 0xB8  # invokestatic
            out[code_start + pc + 1 : code_start + pc + 3] = struct.pack(
                ">H", refs[0]
            )
            insertion = (
                b"\x19\x0e"  # aload 14 (BlendFunction)
                + b"\xb6" + struct.pack(">H", equation_ref)  # color()/alpha()
                + b"\xb6" + struct.pack(">H", refs[1])  # op()
            )
            data = _insert_code(
                bytes(out), "createPipeline", pc, insertion
            )
    else:
        ref = _find_ref(entries, owner, "amethystBlendOperation", blend_desc)
        if ref is None or len(invoke_hits(data, "createPipeline", ref)) != 2:
            raise SystemExit(
                "patch-metallum-agent: pipeline blend operation neither "
                "hardcoded nor derived"
            )

    # MRT: configure colour attachments 1+ on the descriptor (local
    # 13) from the CreateInfo (local 1) right before the pipeline
    # state is made. The insertion point is the aload_0 that starts
    # device.metalDeviceHandle() feeding the bridge call.
    create_pipeline_desc = (
        "(Lcom/metallum/client/metal/render/MetalDevice;"
        f"L{create_info};Ljava/lang/foreign/MemorySegment;"
        "Ljava/lang/foreign/MemorySegment;"
        "Lcom/metallum/client/metal/render/mtl/MTLVertexDescriptor;"
        f"{pixel_desc}{pixel_desc}Ljava/lang/String;Ljava/lang/String;)"
        "Ljava/lang/foreign/MemorySegment;"
    )
    configure_desc = (
        f"(Ljava/lang/foreign/MemorySegment;L{create_info};)V"
    )
    if not _method_invokes(
        data, "createPipeline", create_pipeline_desc,
        HELPER_NAME, "configureMrtPipeline", configure_desc,
    ):
        entries, _ = _constant_pool(data)
        bridge_ref = _find_ref(
            entries,
            "com/metallum/client/metal/render/bridge/MetalNativeBridge",
            "metallum_MTLDevice_makeRenderPipelineState",
        )
        descriptor_owner = (
            "com/metallum/client/metal/render/mtl/"
            "MTLRenderPipelineDescriptor"
        )
        handle_ref = _find_ref(
            entries, descriptor_owner, "handle",
            "()Ljava/lang/foreign/MemorySegment;",
        )
        if bridge_ref is None or handle_ref is None:
            raise SystemExit(
                "patch-metallum-agent: pipeline-state creation shape changed"
            )
        _, code_start, code_len = _method_code(data, entries, "createPipeline")
        code = data[code_start : code_start + code_len]
        bridge_hits = [
            pc for pc, op, _ in _scan_code(code)
            if op == 0xB8
            and struct.unpack(">H", code[pc + 1 : pc + 3])[0] == bridge_ref
        ]
        if len(bridge_hits) != 1:
            raise SystemExit(
                "patch-metallum-agent: expected one pipeline-state "
                f"creation in createPipeline, found {len(bridge_hits)}"
            )
        # Walk back over: aload_0, invokevirtual metalDeviceHandle,
        # aload 13, invokevirtual handle -- 1+3+2+3 bytes.
        insert_pc = bridge_hits[0] - 9
        if code[insert_pc] != 0x2A or code[insert_pc + 4] != 0x19:
            raise SystemExit(
                "patch-metallum-agent: pipeline-state argument shape changed"
            )
        first = len(entries)
        ref_entries, configure_idx = _ref_entries(
            first, HELPER_NAME, "configureMrtPipeline", configure_desc
        )
        data, _ = _append_cp(data, ref_entries)
        data = _cp_fix(data, _ref_fixes(first))
        insertion = (
            b"\x19\x0d"  # aload 13 (descriptor)
            + b"\xb6" + struct.pack(">H", handle_ref)  # handle()
            + b"\x2b"  # aload_1 (CreateInfo)
            + b"\xb8" + struct.pack(">H", configure_idx)  # invokestatic
        )
        data = _insert_code(
            data, "createPipeline", insert_pc, insertion, max_stack_delta=2
        )
    return data


# GpuFormat constants in shipped-26.4 ordinal order, each with the
# MTLPixelFormat metallum's classes262 set mapped it to (that set's
# from() covers every format; classes263/264 truncated it, see
# patch_pixel_format_264). 26.4 added the RGB* formats, which Metal
# has no pixel format for, and RGB10A2_UINT, which this enum has no
# entry for; those fall back to the RGBA/RGB10A2 format of the same
# component type, as the old default arm did for everything unknown.
_GPU_FORMAT_264 = [
    ("R8_UNORM", "R8Unorm"),
    ("R8_SNORM", "R8Snorm"),
    ("RG8_UNORM", "RG8Unorm"),
    ("RG8_SNORM", "RG8Snorm"),
    ("RGB8_UNORM", "RGBA8Unorm"),
    ("RGB8_SNORM", "RGBA8Snorm"),
    ("RGBA8_UNORM", "RGBA8Unorm"),
    ("RGBA8_SNORM", "RGBA8Snorm"),
    ("R16_UNORM", "R16Unorm"),
    ("R16_SNORM", "R16Snorm"),
    ("RG16_UNORM", "RG16Unorm"),
    ("RG16_SNORM", "RG16Snorm"),
    ("RGB16_UNORM", "RGBA16Unorm"),
    ("RGB16_SNORM", "RGBA16Snorm"),
    ("RGBA16_UNORM", "RGBA16Unorm"),
    ("RGBA16_SNORM", "RGBA16Snorm"),
    ("R8_UINT", "R8Uint"),
    ("R8_SINT", "R8Sint"),
    ("RG8_UINT", "RG8Uint"),
    ("RG8_SINT", "RG8Sint"),
    ("RGB8_UINT", "RGBA8Uint"),
    ("RGB8_SINT", "RGBA8Sint"),
    ("RGBA8_UINT", "RGBA8Uint"),
    ("RGBA8_SINT", "RGBA8Sint"),
    ("R16_UINT", "R16Uint"),
    ("R16_SINT", "R16Sint"),
    ("RG16_UINT", "RG16Uint"),
    ("RG16_SINT", "RG16Sint"),
    ("RGB16_UINT", "RGBA16Uint"),
    ("RGB16_SINT", "RGBA16Sint"),
    ("RGBA16_UINT", "RGBA16Uint"),
    ("RGBA16_SINT", "RGBA16Sint"),
    ("R32_UINT", "R32Uint"),
    ("R32_SINT", "R32Sint"),
    ("RG32_UINT", "RG32Uint"),
    ("RG32_SINT", "RG32Sint"),
    ("RGB32_UINT", "RGBA32Uint"),
    ("RGB32_SINT", "RGBA32Sint"),
    ("RGBA32_UINT", "RGBA32Uint"),
    ("RGBA32_SINT", "RGBA32Sint"),
    ("R16_FLOAT", "R16Float"),
    ("RG16_FLOAT", "RG16Float"),
    ("RGB16_FLOAT", "RGBA16Float"),
    ("RGBA16_FLOAT", "RGBA16Float"),
    ("R32_FLOAT", "R32Float"),
    ("RG32_FLOAT", "RG32Float"),
    ("RGB32_FLOAT", "RGBA32Float"),
    ("RGBA32_FLOAT", "RGBA32Float"),
    ("RGB10A2_UNORM", "RGB10A2Unorm"),
    ("RGB10A2_UINT", "RGB10A2Unorm"),
    ("RG11B10_FLOAT", "RG11B10Float"),
    ("D32_FLOAT", "Depth32Float"),
    ("D32_FLOAT_S8_UINT", "Depth32Float_Stencil8"),
    ("D24_UNORM_S8_UINT", "Depth24Unorm_Stencil8"),
    ("D16_UNORM", "Depth16Unorm"),
    ("S8_UINT", "Stencil8"),
]


def patch_pixel_format_264(data: bytes) -> bytes:
    """classes264 MTLPixelFormat.from: restore the full format map.

    Build #44 booted to the title screen and died joining a world
    (Mohamed's log): IllegalStateException "Failed to create Metal
    texel buffer texture for CloudFaces" in
    MetalRenderPass.pushTexelBufferDescriptor, i.e. the native
    buffer-texture-view creation returned null. CloudFaces is a
    TEXEL_BUFFER with format R8_SINT (BindGroupLayouts.CLOUD_INFO in
    the shipped 26.4 jar), but classes264's from() only maps
    RGBA8_UNORM, R8_UNORM, R8_UINT and D32_FLOAT and defaults
    everything else to RGBA8Unorm. The texel count is the buffer
    length in bytes (1 byte per R8_SINT texel), so the native side
    was asked for an RGBA8 texture four times wider than the buffer
    backing it and refused. classes262's from() maps every format
    (R8_SINT -> R8Sint, RGBA32_UINT -> RGBA32Uint for the terrain
    vertex texel buffer, R32_FLOAT -> R32Float, ...); the 263/264
    sets truncated it to four entries. This restores the full map
    for the shared 26.3 and 26.4 GpuFormat ordinal order, keeping
    RGBA8Unorm as the default for anything out of range.
    """
    owner = "com/metallum/client/metal/render/mtl/MTLPixelFormat"
    entries, _ = _constant_pool(data)
    _, cs, cl = _method_code(data, entries, "from")
    code0 = data[cs : cs + cl]
    # Already patched iff from() loads R8Sint (through any of the
    # duplicate field references the constant pool may hold).
    for pc, op, _ in _scan_code(code0):
        if op != 0xB2:
            continue
        ref = struct.unpack(">H", code0[pc + 1 : pc + 3])[0]
        entry = entries[ref] if ref < len(entries) else None
        if not entry or entry[0] != 9:
            continue
        cls = entries[entry[1][0]]
        nat = entries[entry[1][1]]
        if (
            cls and cls[0] == 7 and _utf(entries, cls[1]) == owner
            and nat and nat[0] == 12
            and _utf(entries, nat[1][0]) == "R8Sint"
        ):
            return data

    def build(first):
        ref_entries = []
        fixes = {}

        def add_ref(ref_owner, name, descriptor, tag=10):
            base = first + len(ref_entries)
            new_entries, ref_idx = _ref_entries(
                base, ref_owner, name, descriptor, tag
            )
            ref_entries.extend(new_entries)
            fixes.update(_ref_fixes(base))
            return ref_idx

        def add_class(name):
            base = first + len(ref_entries)
            ref_entries.extend([(1, name.encode()), (7, 0)])
            fixes[base + 1] = base
            return base + 1

        ordinal_ref = add_ref(
            "com/mojang/renderpearl/api/GpuFormat", "ordinal", "()I"
        )
        field_refs = {}
        for _, mtl_name in _GPU_FORMAT_264:
            if mtl_name not in field_refs:
                field_refs[mtl_name] = add_ref(
                    owner, mtl_name, f"L{owner};", tag=9
                )
        gpu_class = add_class("com/mojang/renderpearl/api/GpuFormat")
        mtl_class = add_class(owner)

        count = len(_GPU_FORMAT_264)
        # aload_0; invokevirtual ordinal; tableswitch 0..count-1
        switch_pc = 4
        pad = (4 - (switch_pc + 1) % 4) % 4
        arms_pc = switch_pc + 1 + pad + 12 + 4 * count
        arm_len = 6  # getstatic; goto join
        default_pc = arms_pc + arm_len * count
        join_pc = default_pc + 4  # getstatic RGBA8Unorm; areturn
        code = bytearray()
        code += b"\x2a"  # aload_0
        code += b"\xb6" + struct.pack(">H", ordinal_ref)
        code += b"\xaa" + b"\x00" * pad
        code += struct.pack(">iii", default_pc - switch_pc, 0, count - 1)
        for k in range(count):
            code += struct.pack(">i", arms_pc + arm_len * k - switch_pc)
        for _, mtl_name in _GPU_FORMAT_264:
            arm_pc = len(code)
            code += b"\xb2" + struct.pack(">H", field_refs[mtl_name])
            code += b"\xa7" + struct.pack(">h", join_pc - (arm_pc + 3))
        code += b"\xb2" + struct.pack(">H", field_refs["RGBA8Unorm"])
        code += b"\xb0"  # areturn (default arm)
        code += b"\xb0"  # areturn (join)
        if len(code) != join_pc + 1:
            raise SystemExit("patch-metallum-agent: from() layout drifted")

        # Full frames: arms/default see locals=[GpuFormat], empty
        # stack; the join also has the MTLPixelFormat on the stack.
        targets = [arms_pc + arm_len * k for k in range(count)]
        targets.append(default_pc)
        frames = bytearray(struct.pack(">H", len(targets) + 1))
        previous = -1
        for target in targets:
            frames += struct.pack(
                ">BHHBH", 255, target - previous - 1, 1, 7, gpu_class
            )
            frames += struct.pack(">H", 0)
            previous = target
        frames += struct.pack(
            ">BHHBH", 255, join_pc - previous - 1, 1, 7, gpu_class
        )
        frames += struct.pack(">HBH", 1, 7, mtl_class)
        return ref_entries, fixes, bytes(code), 1, 1, bytes(frames)

    return _replace_method_code(
        data, "from",
        "(Lcom/mojang/renderpearl/api/GpuFormat;)"
        "Lcom/metallum/client/metal/render/mtl/MTLPixelFormat;",
        build,
    )


def patch_render_pass_hot_path(data: bytes) -> bytes:
    """classes264 MetalRenderPass: drop per-draw diagnostic work.

    Build #119 runs 42.73 FPS with GPU 13.20ms but a 23.40ms frame:
    the frame is CPU-encode and present bound, not GPU bound, and
    setPipeline/bindDrawState run thousands of times per frame at
    render distance 32. setPipeline still stringifies the pipeline
    (String.valueOf on a record-like object), writes it to the
    volatile LAST_PIPELINE field, and bumps two sampled-log counters
    on every call even though _silence_prints removed the prints --
    the concat string is still built before the pops. bindDrawState
    bumps an AtomicLong (a CAS) on every draw. None of it feeds
    rendering. NOP the setPipeline prologue and the null-pipeline
    log block out in place (same length, no new branch, stack stays
    empty at every stack-map frame in the skipped range -- a goto
    over NOPs leaves dead code after an unconditional branch with
    no stack-map frame and fails verification at class load, build
    #56, the same trap as build #40), and NOP the AtomicLong
    increment in place. A jar already carrying the goto version is
    converted too.
    """
    entries, _ = _constant_pool(data)
    _, code_start, code_len = _method_code(data, entries, "setPipeline")
    code = data[code_start : code_start + code_len]
    out = bytearray(data)
    if code[:54] == b"\x00" * 54:  # already NOP-patched
        pass
    elif code[:54] == b"\xa7\x00\x36" + b"\x00" * 51:
        # goto version from build #56: convert to plain NOPs
        out[code_start : code_start + 54] = b"\x00" * 54
    elif (
        code[0] == 0x2B  # aload_1
        and code[1] == 0xB8  # invokestatic String.valueOf
        and code[4] == 0xB3  # putstatic LAST_PIPELINE
        and code[7] == 0xB2  # getstatic pipelineSetLogs
        and code[16] == 0x10  # bipush 8
        and code[18] == 0xA1  # if_icmplt
        and code[54] == 0x2B  # aload_1 (instanceof check)
    ):
        out[code_start : code_start + 54] = b"\x00" * 54
    else:
        raise SystemExit(
            "patch-metallum-agent: setPipeline prologue shape changed "
            f"{code[:20].hex()}"
        )
    code = bytes(out[code_start : code_start + code_len])
    if code[76:120] == b"\x00" * 44:  # already NOP-patched
        pass
    elif code[76:120] == b"\xa7\x00\x2c" + b"\x00" * 41:
        # goto version from build #56: convert to plain NOPs
        out[code_start + 76 : code_start + 120] = b"\x00" * 44
    elif (
        code[72] == 0x2C  # aload_2
        and code[73] == 0xC7  # ifnonnull
        and struct.unpack(">h", code[74:76])[0] == 120 - 73
        and code[76] == 0xB2  # getstatic pipelineNullLogs
        and code[120] == 0x2A  # aload_0
    ):
        out[code_start + 76 : code_start + 120] = b"\x00" * 44
    else:
        raise SystemExit(
            "patch-metallum-agent: setPipeline null-log shape changed "
            f"{code[72:92].hex()}"
        )
    data = bytes(out)
    entries, _ = _constant_pool(data)
    count_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/MetalRenderPass",
        "DRAW_COUNT",
        "Ljava/util/concurrent/atomic/AtomicLong;",
    )
    incr_ref = _find_ref(
        entries,
        "java/util/concurrent/atomic/AtomicLong",
        "incrementAndGet",
        "()J",
    )
    if count_ref is None or incr_ref is None:
        raise SystemExit(
            "patch-metallum-agent: DRAW_COUNT refs missing"
        )
    _, code_start, code_len = _method_code(data, entries, "bindDrawState")
    code = data[code_start : code_start + code_len]
    seq = (
        b"\xb2" + struct.pack(">H", count_ref)
        + b"\xb6" + struct.pack(">H", incr_ref)
        + b"\x58"  # pop2
    )
    pc = code.find(seq)
    if pc >= 0:
        if code.find(seq, pc + 1) >= 0:
            raise SystemExit(
                "patch-metallum-agent: DRAW_COUNT increment not unique"
            )
        out = bytearray(data)
        out[code_start + pc : code_start + pc + len(seq)] = (
            b"\x00" * len(seq)
        )
        data = bytes(out)
    # BIND_TRACE_COUNTER: bindDrawState bumps a static long, takes
    # it modulo 300 and builds a silenced concat on every draw with
    # a dirty descriptor. Replace the counter arithmetic with
    # iconst_1 + NOPs so the existing ifne lands on iconst_0 and
    # the trace flag is always false; branch targets and stack
    # shapes at 352/353 are unchanged, no new branch is introduced.
    entries, _ = _constant_pool(data)
    trace_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/MetalRenderPass",
        "BIND_TRACE_COUNTER", "J",
    )
    if trace_ref is None:
        raise SystemExit(
            "patch-metallum-agent: BIND_TRACE_COUNTER ref missing"
        )
    _, code_start, code_len = _method_code(data, entries, "bindDrawState")
    code = data[code_start : code_start + code_len]
    getstatic = b"\xb2" + struct.pack(">H", trace_ref)
    pc = code.find(getstatic)
    if pc < 0:
        return data  # already NOPed; the ref stays in the pool
    # getstatic; lconst_1; ladd; dup2; putstatic; ldc2_w 300; lrem;
    # lconst_1; lcmp; ifne +7 -- 18 bytes up to and including ifne.
    if code[pc + 3] != 0x0A or code[pc + 15] != 0x9A:
        raise SystemExit(
            "patch-metallum-agent: BIND_TRACE shape changed "
            f"{code[pc:pc + 18].hex()}"
        )
    out = bytearray(data)
    out[code_start + pc] = 0x04  # iconst_1
    out[code_start + pc + 1 : code_start + pc + 15] = b"\x00" * 14
    return bytes(out)


def patch_render_pass_texel_264(data: bytes) -> bytes:
    """classes264 MetalRenderPass: texel count uses blockSize again.

    Same crash as patch_pixel_format_264, second half:
    pushTexelBufferDescriptor computed the texel count as
    length / componentType().byteSize(). For a multi-component
    format that overcounts by the component count -- the terrain
    vertex texel buffer is RGBA32_UINT (16-byte texels), so with
    the correct RGBA32Uint pixel format the native side would be
    asked for a texture four times wider than its buffer, the same
    null-view failure CloudFaces hit. classes262 divides by
    GpuFormat.blockSize() (byteSize * componentCount); restore
    that, in place: the two invokes become one blockSize() call
    plus nops, so no branch target or stack-map frame moves.
    """
    # The helper replacement (patch_render_pass_264) already divides
    # by blockSize(); nothing to do once the delegate is in place.
    if _method_invokes(
        data, "pushTexelBufferDescriptor",
        "(Lcom/metallum/client/metal/render/mtl/MTLRenderCommandEncoder;"
        "Lcom/metallum/client/metal/render/"
        "MetalCompiledRenderPipeline$ResourceBinding;)V",
        HELPER_NAME, "pushTexelBufferDescriptor",
        "(Lcom/metallum/client/metal/render/MetalRenderPass;"
        "Lcom/metallum/client/metal/render/mtl/MTLRenderCommandEncoder;"
        "Lcom/metallum/client/metal/render/"
        "MetalCompiledRenderPipeline$ResourceBinding;)V",
    ):
        return data
    entries, _ = _constant_pool(data)
    comp_ref = _find_ref(
        entries, "com/mojang/renderpearl/api/GpuFormat", "componentType",
        "()Lcom/mojang/renderpearl/api/GpuFormat$ComponentType;",
    )
    byte_ref = _find_ref(
        entries, "com/mojang/renderpearl/api/GpuFormat$ComponentType",
        "byteSize", "()I",
    )
    block_ref = _find_ref(
        entries, "com/mojang/renderpearl/api/GpuFormat", "blockSize",
        "()I",
    )
    _, cs, cl = _method_code(data, entries, "pushTexelBufferDescriptor")
    code = data[cs : cs + cl]
    if block_ref is not None and any(
        op == 0xB6
        and struct.unpack(">H", code[pc + 1 : pc + 3])[0] == block_ref
        for pc, op, _ in _scan_code(code)
    ):
        return data  # already patched
    if comp_ref is None or byte_ref is None:
        raise SystemExit(
            "patch-metallum-agent: componentType/byteSize reference "
            "missing in pushTexelBufferDescriptor"
        )
    hits = [
        pc for pc, op, _ in _scan_code(code)
        if op == 0xB6
        and struct.unpack(">H", code[pc + 1 : pc + 3])[0] == comp_ref
        and code[pc + 3] == 0xB6
        and struct.unpack(">H", code[pc + 4 : pc + 6])[0] == byte_ref
    ]
    if len(hits) != 1:
        raise SystemExit(
            "patch-metallum-agent: expected one componentType()."
            f"byteSize() call in pushTexelBufferDescriptor, "
            f"found {len(hits)}"
        )
    first = len(entries)
    ref_entries, new_idx = _ref_entries(
        first, "com/mojang/renderpearl/api/GpuFormat", "blockSize", "()I"
    )
    data, _ = _append_cp(data, ref_entries)
    data = _cp_fix(data, _ref_fixes(first))
    entries, _ = _constant_pool(data)
    _, cs, cl = _method_code(data, entries, "pushTexelBufferDescriptor")
    out = bytearray(data)
    pc = hits[0]
    out[cs + pc + 1 : cs + pc + 3] = struct.pack(">H", new_idx)
    out[cs + pc + 3 : cs + pc + 6] = b"\x00\x00\x00"  # nop x3
    return bytes(out)


def patch_compiler_264(data: bytes) -> bytes:
    """classes264 MetalCrossShaderCompiler: two 26.4 shader crashes.

    Build #43 (Mohamed's log) got past device/surface creation and
    compiled pipelines until Pre render, then died with a bare
    MatchException in collectLayoutEntries. That method switches
    exhaustively over UniformType, and shipped 26.4 added a fourth
    constant, INPUT_ATTACHMENT (for the new RenderPass
    setUniform(String, GpuTextureView) input attachments), which the
    switch does not know, so it falls into the MatchException
    default. An input attachment is bound as a sampled texture --
    the compat helper already binds it with a nearest/clamp sampler
    -- so the default arm now yields ResourceKind.SAMPLED_IMAGE
    instead of throwing. The replacement is the same length as the
    throw it replaces (getstatic, dup/pop padding, goto), so no
    branch target or stack-map frame moves; the goto lands on the
    same join the other arms use, with the same stack shape.

    The same log shows clouds_flat failing to compile its MSL:
    SPIRV-Cross emitted a helper function literally named `vertex`
    (from the 26.4 clouds shader), and `vertex` is a reserved MSL
    keyword, so Metal rejected the whole library. spirvToMsl now
    runs its result through amethystFixMsl, which renames
    vertex/fragment/kernel when used as a function name (followed
    by '('); the `vertex main0_out main0(` entry point is untouched
    because there the keyword is followed by the return type.
    """
    entries, _ = _constant_pool(data)
    sampled_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/"
        "MetalCompiledRenderPipeline$ResourceKind",
        "SAMPLED_IMAGE",
    )
    match_ref = _find_ref(entries, "java/lang/MatchException", "<init>")
    if sampled_ref is None or match_ref is None:
        raise SystemExit(
            "patch-metallum-agent: SAMPLED_IMAGE/MatchException "
            "reference missing in MetalCrossShaderCompiler"
        )
    _, cs, cl = _method_code(data, entries, "collectLayoutEntries")
    code = data[cs : cs + cl]
    # The default arm: new MatchException; dup; aconst_null;
    # aconst_null; invokespecial <init>; athrow  (10 bytes), reached
    # from the tableswitch default. The join right after the three
    # known arms is where each arm's goto lands; find it from the
    # SAMPLED_IMAGE arm (getstatic; goto join).
    join = None
    for pc, op, _ in _scan_code(code):
        if (
            op == 0xB2
            and struct.unpack(">H", code[pc + 1 : pc + 3])[0] == sampled_ref
            and code[pc + 3] == 0xA7
        ):
            join = pc + 3 + struct.unpack(">h", code[pc + 4 : pc + 6])[0]
            break
    if join is None:
        raise SystemExit(
            "patch-metallum-agent: SAMPLED_IMAGE arm not found in "
            "collectLayoutEntries"
        )
    # Locate the throw sequence (new .. athrow) if still present.
    new_ref = None
    for idx, entry in enumerate(entries):
        if entry and entry[0] == 7 and _utf(entries, entry[1]) == (
            "java/lang/MatchException"
        ):
            new_ref = idx
            break
    out = bytearray(data)
    patched_default = False
    for pc, op, _ in _scan_code(code):
        if (
            op == 0xBB
            and struct.unpack(">H", code[pc + 1 : pc + 3])[0] == new_ref
        ):
            # Expect: bb idx, 59, 01, 01, b7 match_ref, bf
            seq = code[pc : pc + 10]
            if (
                len(seq) == 10
                and seq[3] == 0x59
                and seq[4] == 0x01
                and seq[5] == 0x01
                and seq[6] == 0xB7
                and struct.unpack(">H", seq[7:9])[0] == match_ref
                and seq[9] == 0xBF
            ):
                # getstatic; dup; pop; dup; pop; goto join -- exactly
                # the throw's 10 bytes, no unreachable padding (the
                # verifier demands a stack-map frame for that).
                replacement = (
                    b"\xb2" + struct.pack(">H", sampled_ref)
                    + b"\x59\x57\x59\x57"
                    + b"\xa7" + struct.pack(">h", join - (pc + 7))
                )
                out[cs + pc : cs + pc + 10] = replacement
                patched_default = True
            break
    if not patched_default:
        # Already patched: the default arm is getstatic SAMPLED_IMAGE
        # at the tableswitch default target. Verify some arm other
        # than the known one loads SAMPLED_IMAGE, else fail loudly.
        loads = [
            pc for pc, op, _ in _scan_code(code)
            if op == 0xB2
            and struct.unpack(">H", code[pc + 1 : pc + 3])[0]
            == sampled_ref
        ]
        if len(loads) < 2:
            raise SystemExit(
                "patch-metallum-agent: MatchException default arm "
                "not found in collectLayoutEntries"
            )
        data = bytes(out)
    else:
        data = bytes(out)

    return patch_msl_keywords(data)


def patch_fabric_261(data: bytes) -> bytes:
    """26.1 has an agent backend but no bundled MetalUniversal mod."""
    owner = "com/metallum/agent/MetallumAgent"
    entries, _ = _constant_pool(data)
    fabric = _find_ref(entries, owner, "isFabricLoaderPresent", "()Z")
    legacy = _find_ref(entries, owner, "is261", "()Z")
    if not fabric or not legacy:
        raise SystemExit("patch-metallum-agent: missing Fabric/version checks")

    def build(first):
        # isFabricLoaderPresent() & !is261(). The agent's existing 26.3
        # exception and the 26.2 Fabric mod handoff remain unchanged.
        code = struct.pack(">BHBH", 0xB8, fabric, 0xB8, legacy)
        return [], {}, code + b"\x04\x82\x7e\xac", 3, 0

    name = "amethystCheckFabricMod"
    data = _add_method(data, 0x000A, name, "()Z", build)
    return _rewrite_invoke(data, "premain",
                           (owner, "isFabricLoaderPresent", "()Z"),
                           (owner, name, "()Z"))


def patch_cloud_format_261(data: bytes) -> bytes:
    """RED8I stores signed cell offsets for isamplerBuffer CloudFaces."""
    entries, _ = _constant_pool(data)
    owner = "com/metallum/client/metal/render/mtl/MTLPixelFormat"
    unsigned = _find_ref(entries, owner, "R8Uint")
    signed = _find_ref(entries, owner, "R8Sint")
    _, start, size = _method_code(data, entries, "from")
    code = data[start:start + size]
    # Only change the RED8I switch arm, never the enum's own initialization.
    if unsigned and signed and code[52] == 0xB2:
        ref = struct.unpack_from(">H", code, 53)[0]
        if ref in (unsigned, signed):
            return data[:start+53] + struct.pack(">H", signed) + data[start+55:]
    raise SystemExit("patch-metallum-agent: unexpected 26.1 RED8I mapping")


def patch_msl_keywords(data: bytes) -> bytes:
    """Rename reserved MSL function names in both RenderPearl cloud shaders."""
    def fix_build(first):
        regex = rb"\b(vertex|fragment|kernel)(\s*)\("
        repl = rb"$1_compat$2("
        ref_entries = [
            (1, regex),
            (8, 0),
            (1, repl),
            (8, 0),
            (1, b"java/lang/String"),
            (7, 0),
            (1, b"replaceAll"),
            (1, b"(Ljava/lang/String;Ljava/lang/String;)"
                b"Ljava/lang/String;"),
            (12, (0, 0)),
            (10, (0, 0)),
        ]
        fixes = {
            first + 1: first,
            first + 3: first + 2,
            first + 5: first + 4,
            first + 8: (first + 6, first + 7),
            first + 9: (first + 5, first + 8),
        }
        code = (
            b"\x2a"  # aload_0
            + b"\x13" + struct.pack(">H", first + 1)  # ldc_w regex
            + b"\x13" + struct.pack(">H", first + 3)  # ldc_w repl
            + b"\xb6" + struct.pack(">H", first + 9)  # invokevirtual
            + b"\xb0"  # areturn
        )
        return ref_entries, fixes, code, 3, 1

    data = _add_method(
        data, 0x000A, "amethystFixMsl",
        "(Ljava/lang/String;)Ljava/lang/String;", fix_build,
    )

    # Route spirvToMsl's memUTF8 result through amethystFixMsl.
    entries, _ = _constant_pool(data)
    mem_ref = _find_ref(entries, "org/lwjgl/system/MemoryUtil", "memUTF8")
    fix_ref = _find_ref(
        entries,
        "com/metallum/client/metal/render/MetalCrossShaderCompiler",
        "amethystFixMsl",
        "(Ljava/lang/String;)Ljava/lang/String;",
    )
    _, cs, cl = _method_code(data, entries, "spirvToMsl")
    code = data[cs : cs + cl]
    if fix_ref is not None and any(
        op == 0xB8
        and struct.unpack(">H", code[pc + 1 : pc + 3])[0] == fix_ref
        for pc, op, _ in _scan_code(code)
    ):
        return data  # already routed
    if mem_ref is None:
        raise SystemExit(
            "patch-metallum-agent: memUTF8 reference missing in "
            "spirvToMsl"
        )
    hits = [
        pc for pc, op, _ in _scan_code(code)
        if op == 0xB8
        and struct.unpack(">H", code[pc + 1 : pc + 3])[0] == mem_ref
    ]
    if len(hits) != 1:
        raise SystemExit(
            "patch-metallum-agent: expected one memUTF8 call in "
            f"spirvToMsl, found {len(hits)}"
        )
    first = len(entries)
    ref_entries, new_idx = _ref_entries(
        first,
        "com/metallum/client/metal/render/MetalCrossShaderCompiler",
        "amethystFixMsl",
        "(Ljava/lang/String;)Ljava/lang/String;",
    )
    data, _ = _append_cp(data, ref_entries)
    data = _cp_fix(data, _ref_fixes(first))
    insertion = b"\xb8" + struct.pack(">H", new_idx)  # invokestatic
    return _insert_code(data, "spirvToMsl", hits[0] + 3, insertion)


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: patch-metallum-agent.py <metallum_agent.jar>")
    jar_path = sys.argv[1]
    with zipfile.ZipFile(jar_path, "r") as zin:
        entries = [(info, zin.read(info.filename)) for info in zin.infolist()]
    names = [info.filename for info, _ in entries]
    if TARGET_CLASS not in names:
        raise SystemExit(f"patch-metallum-agent: {TARGET_CLASS} missing from jar")
    if AGENT_CLASS not in names:
        raise SystemExit(f"patch-metallum-agent: {AGENT_CLASS} missing from jar")
    import base64

    helper_data = base64.b64decode(HELPER_B64)
    if HELPER_CLASS not in names:
        entries.append((zipfile.ZipInfo(HELPER_CLASS), helper_data))
    tmp_path = jar_path + ".patched"
    with zipfile.ZipFile(tmp_path, "w", zipfile.ZIP_DEFLATED) as zout:
        stripped = 0
        for info, data in entries:
            if info.filename in EMBEDDED_IOS_NATIVES:
                stripped += 1
                continue
            if info.filename == TARGET_CLASS:
                data = patch_class(data)
            if info.filename == AGENT_CLASS:
                data = patch_agent_level_extractor_probe(
                    patch_fabric_261(patch_premain(data))
                )
            if info.filename == DEVICE_CLASS:
                data = _silence_prints(
                    patch_device_create_surface(
                        patch_device_multidraw_indirect(
                            patch_device_explicit_depth(
                                patch_device_debug_labels(
                                    patch_device_limits(
                                        patch_device_features(data)
                                    )
                                )
                            )
                        )
                    ),
                    {"createCommandEncoder", "createTexture"},
                )
            if info.filename == ENCODER_CLASS:
                data = patch_encoder_264(patch_clear_value(data))
            if info.filename == SURFACE_CLASS:
                data = patch_surface_drawable_count(
                    patch_surface_present(
                        patch_surface_diag(patch_surface_is_dxgi(data))
                    )
                )
            if info.filename == RENDER_PASS_CLASS:
                data = patch_render_pass_hot_path(
                    patch_render_pass_texel_264(
                        patch_render_pass_264(data)
                    )
                )
            if info.filename == PIXEL_FORMAT_CLASS.replace("classes264/", "classes261/"):
                data = patch_cloud_format_261(data)
            # 26.3 and 26.4 share the GpuFormat ordinal layout and the
            # signed R8 CloudFaces buffer. Keep 26.4-only pass changes out
            # of the 26.3 backend, including Fabric 26.3's agent route.
            if info.filename == COMPILER_CLASS.replace("classes264/", "classes263/"):
                data = patch_msl_keywords(data)
            if info.filename == RENDER_PASS_CLASS.replace("classes264/", "classes263/"):
                data = patch_render_pass_texel_264(data)
            if info.filename in (PIXEL_FORMAT_CLASS, PIXEL_FORMAT_CLASS.replace("classes264/", "classes263/")):
                data = patch_pixel_format_264(data)
            if info.filename == PIPELINE_CLASS:
                data = patch_pipeline_264(data)
            if info.filename == HANDLE_CLASS:
                data = patch_handle_264(data)
            if info.filename == FENCE_CLASS:
                data = patch_fence_264(data)
            if info.filename == COMPILER_CLASS:
                data = _silence_prints(
                    patch_compiler_264(data), {"compile"}
                )
            if info.filename == TRANSIENT_CLASS:
                data = patch_transient_264(
                    _silence_prints(data, {"multiUpload"})
                )
            if info.filename == MTL_COMMAND_BUFFER_CLASS:
                # The helper creates the MRT encoder on the command
                # buffer through the Objective-C runtime.
                data = _set_access(
                    data, "methods", "handle",
                    "()Ljava/lang/foreign/MemorySegment;",
                    clear=0x0002, set_bits=0x0001,
                )
            if info.filename == MTL_RENDER_ENCODER_CLASS:
                # ... and wraps the resulting encoder segment.
                data = _set_access(
                    data, "methods", "<init>",
                    "(Ljava/lang/foreign/MemorySegment;)V",
                    clear=0x0002, set_bits=0x0001,
                )
            if info.filename == HELPER_CLASS:
                data = helper_data
            # Preserve the original entry metadata (name, date, attrs).
            new_info = zipfile.ZipInfo(info.filename, date_time=info.date_time)
            new_info.compress_type = zipfile.ZIP_DEFLATED
            new_info.external_attr = info.external_attr
            new_info.create_system = info.create_system
            zout.writestr(new_info, data)
    # Atomic replace so a failed patch never leaves a half-written jar.
    import os

    os.replace(tmp_path, jar_path)
    print(
        "[Amethyst] metallum agent patched for 26.2 (RenderSystem rewrite "
        f"skipped on 26.x, {stripped} embedded iOS natives stripped so "
        "Frameworks copies load instead of tmp extraction, premain no "
        "longer initialises the agent copy of MetalNativeBridge, "
        "classes264 audited and patched for the shipped 26.4 jar, "
        "LevelExtractor probe and per-draw debug prints silenced, "
        "OIT subpasses retargeted with MRT transmittance, pending "
        "depth clears applied, three submits in flight, OIT "
        "load/store DontCare, depth-only passes, texel-view cache, "
        "blit encoder reuse, GpuDebugOptions.useLabels removed for "
        "26.4.1, descriptor clears expressed on the Objective-C "
        "encoder, explicit-depth invariance hint on for Apple GPUs, "
        "maximumDrawableCount raised to 3, explicit pass-boundary "
        "encoder end for clear passes, no MRT encoder reuse, "
        "descriptor skip cache, per-draw diagnostic work "
        "dropped, texel-view fast path, multi-draw-indirect "
        "terrain features reported, cross-frame MTLEvent sync "
        "(signal at submit, wait before sky/clouds), "
        "load-after-clear, descriptor kind cache, hasClear pass "
        "gate, cpu/submit/present timers, fence negative-timeout "
        "wait, perf frame counting, useResource + memoryBarrier "
        "on sky/clouds sampled reads, three submits in flight)"
    )


if __name__ == "__main__":
    main()
