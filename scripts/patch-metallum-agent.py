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
    "yv66vgAAAEUF8goAAgADBwAEDAAFAAYBABBqYXZhL2xhbmcvT2JqZWN0AQAGPGluaXQ+AQADKClW"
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
    "UGFzc0Rlc2NyaXB0b3I7KVYJALEAsgcAswwAtAC1AQBKY29tL21ldGFsbHVtL2NsaWVudC9tZXRh"
    "bC9yZW5kZXIvTWV0YWxDb21tYW5kRW5jb2RlciRNZXRhbFJlbmRlclBhc3NIYW5kbGUBAApkZXNj"
    "cmlwdG9yAQA6TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NE"
    "ZXNjcmlwdG9yOwkAsQC3DABZALgBADZMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxp"
    "bmUvUmVuZGVyUGFzc0xheW91dDsJALEAugwAuwC8AQATY3VycmVudFN1YnBhc3NJbmRleAEAAUkJ"
    "ALEAvgwAvwDAAQAQY2xlYXJlZENvbG9yTWFzawEAAUoJALEAwgwAwwDEAQAMZGVwdGhDbGVhcmVk"
    "AQABWgkAsQDGDADHAMQBAAhoYXNDbGVhcgsATwDJDADKAMsBAAhpdGVyYXRvcgEAFigpTGphdmEv"
    "dXRpbC9JdGVyYXRvcjsLAM0AzgcAzwwA0ABTAQASamF2YS91dGlsL0l0ZXJhdG9yAQAHaGFzTmV4"
    "dAsAzQDSDADTANQBAARuZXh0AQAUKClMamF2YS9sYW5nL09iamVjdDsKAHwA1gwA1wDYAQAKY2xl"
    "YXJWYWx1ZQEAUigpTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBh"
    "c3NEZXNjcmlwdG9yJEF0dGFjaG1lbnQkQ2xlYXJWYWx1ZTsJALEA2gwA2wDcAQAIZGVsZWdhdGUB"
    "ADJMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNzOwkA3gDf"
    "BwDgDADhAOIBADBjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFJlbmRlclBh"
    "c3MBABJzZWNvbmRDb2xvclRleHR1cmUBADRMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4"
    "dHVyZXMvR3B1VGV4dHVyZVZpZXc7CQDeAOQMAOUA5gEAC2NsZWFyQ29sb3IyAQAUTG9yZy9qb21s"
    "L1ZlY3RvcjRmYzsJAN4A6AwA6QDEAQASYW1ldGh5c3RDb2xvdXJsZXNzCQDeAOsMAOwAxAEACWNv"
    "bG9yTG9hZAkA3gDuDADvAMQBAApjb2xvclN0b3JlCQDeAPEMAPIAxAEACWRlcHRoTG9hZAkA3gD0"
    "DAD1AMQBAApkZXB0aFN0b3JlCgAQAPcMAPgA+QEAEmFwcGx5UGVuZGluZ0NsZWFycwEANShMY29t"
    "L21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNzOylWCQDeAPsMAPwA"
    "5gEACmNsZWFyQ29sb3IJAN4A/gwA/wDEAQARY2xlYXJEZXB0aEVuYWJsZWQJAN4BAQwBAgDiAQAM"
    "Y29sb3JUZXh0dXJlCQDeAQQMAQUA4gEADGRlcHRoVGV4dHVyZQoAEAEHDAEIAQkBAA5lZmZlY3Rp"
    "dmVTdG9yZQEAgChMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvUmVuZGVyUGFz"
    "c0xheW91dDtJSUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQYXNz"
    "RGVzY3JpcHRvciRBdHRhY2htZW50OylaCQDeAQsMAQwAxAEACnNlY29uZExvYWQJAN4BDgwBDwDE"
    "AQALc2Vjb25kU3RvcmUKAREBEgcBEwwBFAEVAQBOY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkv"
    "Y29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0b3IkQXR0YWNobWVudCRDbGVhclZhbHVlAQAFY29s"
    "b3IBABYoKUxvcmcvam9tbC9WZWN0b3I0ZmM7CwBuAFAJAN4BGAwBGQEaAQAOY29tbWFuZEVuY29k"
    "ZXIBADZMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxDb21tYW5kRW5jb2Rl"
    "cjsJARwBHQcBHgwBHwEgAQA0Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxD"
    "b21tYW5kRW5jb2RlcgEAEnBlbmRpbmdDb2xvckNsZWFycwEAD0xqYXZhL3V0aWwvTWFwOwsBIgEj"
    "BwEkDAElASYBADJjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJl"
    "VmlldwEAB3RleHR1cmUBADIoKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9H"
    "cHVUZXh0dXJlOwsBKAEpBwEqDAErASwBAA1qYXZhL3V0aWwvTWFwAQAGcmVtb3ZlAQAmKExqYXZh"
    "L2xhbmcvT2JqZWN0OylMamF2YS9sYW5nL09iamVjdDsHAS4BABJvcmcvam9tbC9WZWN0b3I0ZmMJ"
    "ARwBMAwBMQEgAQAScGVuZGluZ0RlcHRoQ2xlYXJzBwEzAQAQamF2YS9sYW5nL0RvdWJsZQoBMgE1"
    "DAE2ATcBAAtkb3VibGVWYWx1ZQEAAygpRAkA3gE5DAE6ATsBAA9jbGVhckRlcHRoVmFsdWUBAAFE"
    "CQE9AT4HAT8MAUABQQEANWNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsVHJh"
    "bnNpZW50TWVtb3J5AQARY3B1QmxvY2tBbGxvY2F0b3IBAD1MY29tL21vamFuZy9yZW5kZXJwZWFy"
    "bC9iYWNrZW5kL3V0aWwvVHJhbnNpZW50QmxvY2tBbGxvY2F0b3I7CgFDAUQHAUUMAUYBRwEAO2Nv"
    "bS9tb2phbmcvcmVuZGVycGVhcmwvYmFja2VuZC91dGlsL1RyYW5zaWVudEJsb2NrQWxsb2NhdG9y"
    "AQAGcm90YXRlAQAWKClMamF2YS9sYW5nL1J1bm5hYmxlOwkBPQFJDAFKAUEBABFncHVCbG9ja0Fs"
    "bG9jYXRvcgkBPQFMDAFNARoBAAdlbmNvZGVyCQEcAU8MAVABUQEADGRlc3Ryb3lRdWV1ZQEAOExj"
    "b20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbERlc3RydWN0aW9uUXVldWU7CgFT"
    "AVQHAVUMAIABVgEANmNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsRGVzdHJ1"
    "Y3Rpb25RdWV1ZQEAFyhMamF2YS9sYW5nL1J1bm5hYmxlOylWCgFYAVkHAVoMAVsBXAEADmphdmEv"
    "bGFuZy9NYXRoAQADbWluAQAFKElJKUkKAVgBXgwBXwFcAQADbWF4CgAQAWEMAWIA+QEAF21hdGVy"
    "aWFsaXplUGVuZGluZ0NsZWFyCQAQAWQMAWUAxAEAFmV4dHJhQXR0YWNobWVudHNMb2dnZWQSAAIB"
    "ZwwAKQFoAQAVKEkpTGphdmEvbGFuZy9TdHJpbmc7CgERAWoMAWsBbAEABWRlcHRoAQADKClGCgEc"
    "AW4MAW8ABgEACmVuZEVuY29kZXIJAXEBcgcBcwwBdAF1AQAfamF2YS9sYW5nL2ZvcmVpZ24vTWVt"
    "b3J5U2VnbWVudAEABE5VTEwBACFMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDsJARwB"
    "dwwBeAF1AQAdYW1ldGh5c3RTZWNvbmRDb2xvckF0dGFjaG1lbnQKAN4BegwBewAGAQAWaW52YWxp"
    "ZGF0ZUVuY29kZXJTdGF0ZQoA3gF9DAF+AX8BAAtiaW5kVGV4dHVyZQEAeShMamF2YS9sYW5nL1N0"
    "cmluZztMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1VGV4dHVyZVZpZXc7"
    "TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVNhbXBsZXI7KVYJABABgQwB"
    "ggEgAQAOSU5QVVRfU0FNUExFUlMJAN4BhAwBhQGGAQAGZGV2aWNlAQAuTGNvbS9tZXRhbGx1bS9j"
    "bGllbnQvbWV0YWwvcmVuZGVyL01ldGFsRGV2aWNlOxIAAwGIDAGJAYoBAAVhcHBseQEAHygpTGph"
    "dmEvdXRpbC9mdW5jdGlvbi9GdW5jdGlvbjsLASgBjAwBjQGOAQAPY29tcHV0ZUlmQWJzZW50AQBD"
    "KExqYXZhL2xhbmcvT2JqZWN0O0xqYXZhL3V0aWwvZnVuY3Rpb24vRnVuY3Rpb247KUxqYXZhL2xh"
    "bmcvT2JqZWN0OwcBkAEALmNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVNh"
    "bXBsZXILAZIAyQcBkwEAFGphdmEvdXRpbC9Db2xsZWN0aW9uBwGVAQAzY29tL21vamFuZy9yZW5k"
    "ZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzcyREcmF3CgGUAZcMAZgBmQEAF3VuaWZvcm1V"
    "cGxvYWRlckNvbnN1bWVyAQAhKClMamF2YS91dGlsL2Z1bmN0aW9uL0JpQ29uc3VtZXI7CwGbAZwH"
    "AZ0MAZ4BnwEAHWphdmEvdXRpbC9mdW5jdGlvbi9CaUNvbnN1bWVyAQAGYWNjZXB0AQAnKExqYXZh"
    "L2xhbmcvT2JqZWN0O0xqYXZhL2xhbmcvT2JqZWN0OylWCgGUAaEMAaIAcgEACmluZGV4Q291bnQK"
    "AZQBpAwBpQByAQAKZmlyc3RJbmRleAoBlAGnDAGoAHIBAApiYXNlVmVydGV4CgDeAaoMAasBrAEA"
    "C2RyYXdJbmRleGVkAQAIKElJSUlJKVYJAN4BrgwBrwGwAQAIdW5pZm9ybXMBABNMamF2YS91dGls"
    "L0hhc2hNYXA7CgGyAbMHAbQMAbUBtgEATGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVy"
    "L01ldGFsQ29tcGlsZWRSZW5kZXJQaXBlbGluZSRSZXNvdXJjZUJpbmRpbmcBAARuYW1lAQAUKClM"
    "amF2YS9sYW5nL1N0cmluZzsKAbgBuQcBugwAegEsAQARamF2YS91dGlsL0hhc2hNYXAHAbwBADFj"
    "b20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9idWZmZXJzL0dwdUJ1ZmZlclNsaWNlBwG+AQAfamF2"
    "YS9sYW5nL0lsbGVnYWxTdGF0ZUV4Y2VwdGlvbhIABAA6CgG9AEEKAbIBwgwBwwHEAQARdGV4ZWxC"
    "dWZmZXJGb3JtYXQBACgoKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9HcHVGb3JtYXQ7EgAF"
    "ADoKAbsBxwwByAHJAQAGYnVmZmVyAQAwKClMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvYnVm"
    "ZmVycy9HcHVCdWZmZXI7BwHLAQAvY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0"
    "YWxHcHVCdWZmZXIKAc0BzgcBzwwB0AHRAQAzY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5k"
    "ZXIvbXRsL01UTFBpeGVsRm9ybWF0AQAEZnJvbQEAXShMY29tL21vamFuZy9yZW5kZXJwZWFybC9h"
    "cGkvR3B1Rm9ybWF0OylMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFBp"
    "eGVsRm9ybWF0OwkBzQHTDAHUAMABAAV2YWx1ZQoAhQHWDAHXAHIBAAlibG9ja1NpemUKAbsB2QwB"
    "2gHbAQAGbGVuZ3RoAQADKClKEgAGAd0MACkB3gEAOShMamF2YS9sYW5nL1N0cmluZztKTGphdmEv"
    "bGFuZy9TdHJpbmc7KUxqYXZhL2xhbmcvU3RyaW5nOwoBygHgDAHhAeIBAAxuYXRpdmVIYW5kbGUB"
    "ACMoKUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwsBcQHkDAHlAdsBAAdhZGRyZXNz"
    "CQAQAecMAegB6QEAD2Zhc3RUZXhlbEJ1ZmZlcgEAMUxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFs"
    "L3JlbmRlci9NZXRhbEdwdUJ1ZmZlcjsJABAB6wwB7ADAAQAPZmFzdFRleGVsSGFuZGxlCQAQAe4M"
    "Ae8AwAEAFGZhc3RUZXhlbFBpeGVsRm9ybWF0CgG7AfEMAfIB2wEABm9mZnNldAkAEAH0DAH1AMAB"
    "AA9mYXN0VGV4ZWxPZmZzZXQJABAB9wwB+ADAAQAOZmFzdFRleGVsQ291bnQJABAB+gwB+wF1AQAN"
    "ZmFzdFRleGVsVmlldwoBsgH9DAH+AHIBAAxiaW5kaW5nSW5kZXgKAbICAAwCAQByAQAJc3RhZ2VN"
    "YXNrCgAQAgMMAgQCBQEADWRlc2NVbmNoYW5nZWQBAGkoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0"
    "YWwvcmVuZGVyL210bC9NVExSZW5kZXJDb21tYW5kRW5jb2RlcjtJSUlMamF2YS9sYW5nL09iamVj"
    "dDtMamF2YS9sYW5nL09iamVjdDtKKVoKAgcCCAcCCQwCCgILAQA8Y29tL21ldGFsbHVtL2NsaWVu"
    "dC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlckNvbW1hbmRFbmNvZGVyAQAKc2V0VGV4dHVyZQEA"
    "JihMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtKSSlWCgINAg4HAg8MADcCEAEADmph"
    "dmEvbGFuZy9Mb25nAQATKEopTGphdmEvbGFuZy9Mb25nOwsATwISDABWAhMBAFooTGphdmEvbGFu"
    "Zy9PYmplY3Q7TGphdmEvbGFuZy9PYmplY3Q7TGphdmEvbGFuZy9PYmplY3Q7TGphdmEvbGFuZy9P"
    "YmplY3Q7KUxqYXZhL3V0aWwvTGlzdDsJABACFQwCFgEgAQALVEVYRUxfVklFV1MSAAcBiAcCGQEA"
    "F2phdmEvdXRpbC9MaW5rZWRIYXNoTWFwCgIYAbkKAAgCHAwCHQIeAQAjbWV0YWxsdW1fY3JlYXRl"
    "X2J1ZmZlcl90ZXh0dXJlX3ZpZXcBAEkoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7"
    "SkpKSkopTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7CgIYAiAMAiECIgEAA3B1dAEA"
    "OChMamF2YS9sYW5nL09iamVjdDtMamF2YS9sYW5nL09iamVjdDspTGphdmEvbGFuZy9PYmplY3Q7"
    "CQAQAiQMAiUAvAEADnRleGVsVmlld0NvdW50CgAQAicMAigA+QEAD2V2aWN0VGV4ZWxWaWV3cxIA"
    "CAA6CwEoAisMAiwCLQEACGVudHJ5U2V0AQARKClMamF2YS91dGlsL1NldDsLAi8AyQcCMAEADWph"
    "dmEvdXRpbC9TZXQHAjIBABNqYXZhL3V0aWwvTWFwJEVudHJ5CwIxAjQMAjUA1AEACGdldFZhbHVl"
    "CgIYAisLAM0COAwBKwAGEgAJAjoMAjsCPAEAA3J1bgEANyhMamF2YS9sYW5nL2ZvcmVpZ24vTWVt"
    "b3J5U2VnbWVudDspTGphdmEvbGFuZy9SdW5uYWJsZTsKARwCPgwCPwFWAQAPcXVldWVGb3JEZXN0"
    "cm95CgIYAFAJABACQgwCQwDEAQASc3RlbmNpbENsZWFyTG9nZ2VkCAJFAQBXW0FtZXRoeXN0XSBN"
    "ZXRhbCBjbGVhclN0ZW5jaWxUZXh0dXJlIGlnbm9yZWQgKG5vIHN0ZW5jaWwgY2xlYXIgaW4gbWV0"
    "YWxsdW0gbmF0aXZlIHBhdGgpCQAQAkcMAkgAxAEADnZpZXdwb3J0TG9nZ2VkEgAKAkoMACkCSwEA"
    "GChJSUlJKUxqYXZhL2xhbmcvU3RyaW5nOwoAEAJNDAJOAk8BAAplbmNvZGVyRm9yAQByKExjb20v"
    "bWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFJlbmRlclBhc3M7KUxjb20vbWV0YWxs"
    "dW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUmVuZGVyQ29tbWFuZEVuY29kZXI7CQAQAlEM"
    "AlIAwAEAD3BlcmZDbGVhclBhc3NlcwkBHAJUDAJVALwBABFhbWV0aHlzdFN0b3JlTWFzawkAEAJX"
    "DAJYANwBAAhmYXN0UGFzcwkAEAJaDAJbAlwBAAtmYXN0RW5jb2RlcgEAPkxjb20vbWV0YWxsdW0v"
    "Y2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUmVuZGVyQ29tbWFuZEVuY29kZXI7CQAQAl4MAl8B"
    "dQEACXN5bmNFdmVudAgBhQoAEAJiDAJjAmQBAAltc2dTZW5kSWQBAGUoTGphdmEvbGFuZy9mb3Jl"
    "aWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KUxqYXZh"
    "L2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwgCZgEACG5ld0V2ZW50CAJoAQAgTVRMRGV2aWNl"
    "IG5ld0V2ZW50IHJldHVybmVkIG51bGwIAmoBAAZyZXRhaW4JABACbAwCbQDEAQANc3VibWl0V2Fz"
    "UmVhbAkAEAJvDAJwAMQBAA9zeW5jRXZlbnRGYWlsZWQJARwCcgwCcwJ0AQANY29tbWFuZEJ1ZmZl"
    "cgEAN0xjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQ29tbWFuZEJ1ZmZl"
    "cjsJABACdgwCdwJ4AQASbGFzdFNpZ25hbGVkQnVmZmVyAQASTGphdmEvbGFuZy9PYmplY3Q7CgJ6"
    "AnsHAnwMAn0B4gEANWNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExDb21t"
    "YW5kQnVmZmVyAQAGaGFuZGxlCQAQAn8MAoAAwAEADnN5bmNFdmVudFZhbHVlCAKCAQAYZW5jb2Rl"
    "U2lnbmFsRXZlbnQ6dmFsdWU6CgAQAoQMAoUChgEAD2Vuc3VyZVN5bmNFdmVudAEARChMamF2YS9s"
    "YW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDspTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21l"
    "bnQ7CgAQAogMAokCigEAEW1zZ1NlbmRWb2lkSWRMb25nAQBnKExqYXZhL2xhbmcvZm9yZWlnbi9N"
    "ZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcv"
    "Zm9yZWlnbi9NZW1vcnlTZWdtZW50O0opVgkAEAKMDAKNAMABABBwZW5kaW5nV2FpdFZhbHVlEgAL"
    "ADoJABACkAwCkQDEAQARdXNlUmVzb3VyY2VGYWlsZWQKAgcCewgClAEAGXVzZVJlc291cmNlOnVz"
    "YWdlOnN0YWdlczoKABAClgwClwKYAQAVbXNnU2VuZFZvaWRJZExvbmdMb25nAQBoKExqYXZhL2xh"
    "bmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50"
    "O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0pKKVYSAAwAOgoASQKbDAKcAp0BAAVs"
    "YWJlbAEAHygpTGphdmEvdXRpbC9mdW5jdGlvbi9TdXBwbGllcjsLAp8CoAcCoQwAegDUAQAbamF2"
    "YS91dGlsL2Z1bmN0aW9uL1N1cHBsaWVyCAKjAQADU2t5CgA0AqUMAqYAgQEABmVxdWFscwgCqAEA"
    "BkNsb3VkcwoBHAKqDAJzAqsBADkoKUxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9t"
    "dGwvTVRMQ29tbWFuZEJ1ZmZlcjsJABACrQwCrgJ4AQAObGFzdFdhaXRCdWZmZXIJABACsAwCsQDA"
    "AQANbGFzdFdhaXRWYWx1ZQkBHAKzDAK0ArUBAA5jdXJyZW50RW5jb2RlcgEAOExjb20vbWV0YWxs"
    "dW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQ29tbWFuZEVuY29kZXI7CAK3AQAZZW5jb2Rl"
    "V2FpdEZvckV2ZW50OnZhbHVlOgkAEAK5DAK6AMABABNwZXJmQ3Jvc3NGcmFtZVdhaXRzCQAQArwM"
    "Ar0AxAEAD3N5bmNFdmVudExvZ2dlZAgCvwEAXltBbWV0aHlzdF0gTWV0YWwgY3Jvc3MtZnJhbWUg"
    "ZXZlbnQgc3luYyBhcm1lZCAoc2lnbmFsIGF0IHN1Ym1pdCwgd2FpdCBiZWZvcmUgc2t5L2Nsb3Vk"
    "cyB3cml0ZSkFAAAAAAAAE4gFAAAAAAAPQkAHAsUBADpjb20vbWV0YWxsdW0vY2xpZW50L21ldGFs"
    "L3JlbmRlci9tdGwvTVRMQmxpdENvbW1hbmRFbmNvZGVyCgJ6AscMAsgCyQEAFm1ha2VCbGl0Q29t"
    "bWFuZEVuY29kZXIBAD4oKUxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRM"
    "QmxpdENvbW1hbmRFbmNvZGVyOwkBHALLDALMAXUBAAVmZW5jZQoCxALODALPAtABAAx3YWl0Rm9y"
    "RmVuY2UBACQoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KVYKACIC0gwC0wHbAQAI"
    "bmFub1RpbWUJABAC1QwC1gDAAQAQc3VibWl0U3RhcnROYW5vcwkAEALYDALZAMABABFsYXN0UmVh"
    "bFN1Ym1pdEVuZAkAEALbDALcAMABAA5zdWJtaXRHYXBOYW5vcwkAEALeDALfAMABAA9wZXJmU3Vi"
    "bWl0TmFub3MJABAC4QwC4gDAAQAMcGVyZkNwdU5hbm9zCgAQAuQMAuUC5gEACnBlcmZSZXBvcnQB"
    "AAQoSilWCQAQAugMAukAwAEAEXByZXNlbnRTdGFydE5hbm9zCQAQAusMAuwAwAEAEHBlcmZQcmVz"
    "ZW50TmFub3MJABAC7gwC7wDAAQAMcGVyZlByZXNlbnRzCQAQAvEMAvIAwAEACnBlcmZGcmFtZXMJ"
    "ABAC9AwC9QDAAQAJcGVyZkRyYXdzBQAAAAAAAA//CQAQAvkMAvoAwAEAD3BlcmZXaW5kb3dTdGFy"
    "dAUAAAAAO5rKAAoBWAL+DAFfAv8BAAUoSkopSgkAEAMBDAMCAMABAAxwZXJmRW5jb2RlcnMJABAD"
    "BAwDBQDAAQAMcGVyZkRlc2NQdXNoCQAQAwcMAwgAwAEADHBlcmZEZXNjU2tpcAUAAAAAAAGGoAUA"
    "AAAAAAAAChIADQMODAApAw8BACIoSkpKSkpKSkpKSkpKSkopTGphdmEvbGFuZy9TdHJpbmc7CQDe"
    "AxEMAxIDEwEAEGNvbXBpbGVkUGlwZWxpbmUBAD5MY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9y"
    "ZW5kZXIvTWV0YWxDb21waWxlZFJlbmRlclBpcGVsaW5lOwoAEAMVDAMWAAYBAAhwZXJmVGljawkA"
    "EAMYDAMZAlwBAAtkZXNjRW5jb2RlcgkAEAMbDAMcAx0BAAlkZXNjVmFsdWUBABRbW0xqYXZhL2xh"
    "bmcvT2JqZWN0OwoDHwMgBwMhDAMiAyMBABBqYXZhL3V0aWwvQXJyYXlzAQAEZmlsbAEAKChbTGph"
    "dmEvbGFuZy9PYmplY3Q7TGphdmEvbGFuZy9PYmplY3Q7KVYJABADJQwDJgMdAQAKZGVzY1ZhbHVl"
    "MgoDHwMoDAMpAyoBAAZjb3B5T2YBACkoW0xqYXZhL2xhbmcvT2JqZWN0O0kpW0xqYXZhL2xhbmcv"
    "T2JqZWN0OwkAEAMsDAMtAy4BAApkZXNjT2Zmc2V0AQADW1tKCgMfAzAMAykDMQEAByhbSkkpW0oJ"
    "ABADMwwDNAM1AQAJZGVzY1N0YWdlAQADW1tJCgMfAzcMAykDOAEAByhbSUkpW0kKAbIDOgwDOwM8"
    "AQAEa2luZAEATSgpTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tcGls"
    "ZWRSZW5kZXJQaXBlbGluZSRSZXNvdXJjZUtpbmQ7CQM+Az8HA0AMA0EDQgEASWNvbS9tZXRhbGx1"
    "bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tcGlsZWRSZW5kZXJQaXBlbGluZSRSZXNvdXJj"
    "ZUtpbmQBAA1TQU1QTEVEX0lNQUdFAQBLTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVy"
    "L01ldGFsQ29tcGlsZWRSZW5kZXJQaXBlbGluZSRSZXNvdXJjZUtpbmQ7CQDeA0QMA0UBsAEACHNh"
    "bXBsZXJzBwNHAQBGY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQ"
    "YXNzJFRleHR1cmVWaWV3QW5kU2FtcGxlchIADgA6CgNGAI8KA0YDSwwDTANNAQAHc2FtcGxlcgEA"
    "MigpTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVNhbXBsZXI7BwNPAQA0"
    "Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxHcHVUZXh0dXJlVmlldwoDTgHg"
    "CgAQA1IMA1MDVAEAEmRlY2xhcmVTYW1wbGVkUmVhZAEAYyhMY29tL21ldGFsbHVtL2NsaWVudC9t"
    "ZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlckNvbW1hbmRFbmNvZGVyO0xqYXZhL2xhbmcvZm9yZWln"
    "bi9NZW1vcnlTZWdtZW50O0kpVgcDVgEAMGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVy"
    "L01ldGFsR3B1U2FtcGxlcgoDVQHgCgIHA1kMA1oDWwEAFHNldFRleHR1cmVBbmRTYW1wbGVyAQBH"
    "KExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1v"
    "cnlTZWdtZW50O0pJKVYJAz4DXQwDXgNCAQAMVEVYRUxfQlVGRkVSCgAQA2AMA2EDYgEAGXB1c2hU"
    "ZXhlbEJ1ZmZlckRlc2NyaXB0b3IBAMEoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVy"
    "L01ldGFsUmVuZGVyUGFzcztMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01U"
    "TFJlbmRlckNvbW1hbmRFbmNvZGVyO0xjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9N"
    "ZXRhbENvbXBpbGVkUmVuZGVyUGlwZWxpbmUkUmVzb3VyY2VCaW5kaW5nOylWEgAPADoKAgcDZQwD"
    "ZgNnAQAJc2V0QnVmZmVyAQAnKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0pKSSlW"
    "CgAQA2kMA2oDawEACmNvbG91cmxlc3MBADUoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL01ldGFsUmVuZGVyUGFzczspWgoAEANtDANuA28BAAptcnRFbmNvZGVyAQBzKExjb20vbWV0"
    "YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFJlbmRlclBhc3M7WilMY29tL21ldGFsbHVt"
    "L2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlckNvbW1hbmRFbmNvZGVyOwsBcQKlCgAQ"
    "A3IMA3MDdAEACXN0b3JlTWFzawEANShMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIv"
    "TWV0YWxSZW5kZXJQYXNzOylJCwEiA3YMA3cDeAEACGdldFdpZHRoAQAEKEkpSQsBIgN6DAN7A3gB"
    "AAlnZXRIZWlnaHQLAS0DfQwDfgFsAQABeAsBLQOADAOBAWwBAAF5CwEtA4MMA4QBbAEAAXoLAS0D"
    "hgwDhwFsAQABdwoBHAOJDAOKA4sBABRyZW5kZXJDb21tYW5kRW5jb2RlcgEAtShMY29tL21ldGFs"
    "bHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxHcHVUZXh0dXJlVmlldztMY29tL21ldGFsbHVt"
    "L2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxHcHVUZXh0dXJlVmlldztJSVpGRkZGWkQpTGNvbS9t"
    "ZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExSZW5kZXJDb21tYW5kRW5jb2RlcjsI"
    "A40BABFOU0F1dG9yZWxlYXNlUG9vbAoAEAOPDAOQABQBAAlvYmpjQ2xhc3MIA5IBAAVhbGxvYwgD"
    "lAEABGluaXQIA5YBABdNVExSZW5kZXJQYXNzRGVzY3JpcHRvcggDmAEAFHJlbmRlclBhc3NEZXNj"
    "cmlwdG9yCABoCAObAQAZb2JqZWN0QXRJbmRleGVkU3Vic2NyaXB0OgoAEAOdDAOeA58BAA1tc2dT"
    "ZW5kSWRMb25nAQBmKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcv"
    "Zm9yZWlnbi9NZW1vcnlTZWdtZW50O0opTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7"
    "CgAQA6EMA6IDowEAE2NvbmZpZ3VyZUF0dGFjaG1lbnQBAFsoTGphdmEvbGFuZy9mb3JlaWduL01l"
    "bW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TG9yZy9qb21sL1Zl"
    "Y3RvcjRmYztaWilWCACMCAOmAQALc2V0VGV4dHVyZToKABADqAwDqQOqAQANbXNnU2VuZFZvaWRJ"
    "ZAEAZihMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMamF2YS9sYW5nL2ZvcmVpZ24v"
    "TWVtb3J5U2VnbWVudDtMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDspVggDrAEADnNl"
    "dExvYWRBY3Rpb246BQAAAAAAAAACCAOwAQAPc2V0U3RvcmVBY3Rpb246CAOyAQAOc2V0Q2xlYXJE"
    "ZXB0aDoKABADtAwDtQO2AQARbXNnU2VuZFZvaWREb3VibGUBAEYoTGphdmEvbGFuZy9mb3JlaWdu"
    "L01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7RClWCAO4AQAj"
    "cmVuZGVyQ29tbWFuZEVuY29kZXJXaXRoRGVzY3JpcHRvcjoKABADugwDuwO8AQALbXNnU2VuZElk"
    "SWQBAIYoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWdu"
    "L01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KUxqYXZhL2xh"
    "bmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwgDvgEAL3JlbmRlckNvbW1hbmRFbmNvZGVyV2l0aERl"
    "c2NyaXB0b3IgcmV0dXJuZWQgbmlsCgIHA8AMAAUC0AkDwgPDBwPEDAPFA8YBADRjb20vbWV0YWxs"
    "dW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUmVuZGVyU3RhZ2VzAQARVmVydGV4QW5kRnJh"
    "Z21lbnQBADZMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlclN0"
    "YWdlczsKAgcDyAwCzwPJAQBaKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xjb20v"
    "bWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUmVuZGVyU3RhZ2VzOylWCAPLAQAM"
    "c2V0Vmlld3BvcnQ6CgAQA80MA84DzwEAE21zZ1NlbmRWb2lkVmlld3BvcnQBAEsoTGphdmEvbGFu"
    "Zy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7"
    "REREREREKVYJARwD0QwD0gF1AQAVcmVuZGVyQ29sb3JBdHRhY2htZW50CQEcA9QMA9UBdQEAFXJl"
    "bmRlckRlcHRoQXR0YWNobWVudAgD1wEABWRyYWluCgAQA9kMA9oD2wEAC21zZ1NlbmRWb2lkAQBF"
    "KExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1v"
    "cnlTZWdtZW50OylWCAPdAQALZW5kRW5jb2RpbmcIA98BAAdyZWxlYXNlCQAQA+EMA+IAxAEAEG1y"
    "dEVuY29kZXJMb2dnZWQSABAAOggD5QEADnNldENsZWFyQ29sb3I6CgAQA+cMA+gD6QEAFW1zZ1Nl"
    "bmRWb2lkQ2xlYXJDb2xvcgEASShMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMamF2"
    "YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtEREREKVYKA+sD7AcD7QwAYgPuAQBFY29tL21v"
    "amFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQ29tcGlsZWRSZW5kZXJQaXBlbGluZSRDcmVh"
    "dGVJbmZvAQBAKClMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvUmVuZGVyUGFz"
    "c0xheW91dCRTdWJwYXNzOwoAZQPwDAPxAFoBABByZW5kZXJQYXNzTGF5b3V0CAPzAQAPc2V0UGl4"
    "ZWxGb3JtYXQ6CgPrA/UMA/YATQEAEWNvbG9yVGFyZ2V0U3RhdGVzBwP4AQA0Y29tL21vamFuZy9y"
    "ZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQ29sb3JUYXJnZXRTdGF0ZQgD+gEADXNldFdyaXRlTWFz"
    "azoJA/wD/QcD/gwD/wQAAQA2Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01U"
    "TENvbG9yV3JpdGVNYXNrAQADQWxsAQA4TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVy"
    "L210bC9NVExDb2xvcldyaXRlTWFzazsJA/wB0woD9wQDDAQEAHIBAAl3cml0ZU1hc2sKA/wEBgwB"
    "0AQHAQAEKEkpSgoD9wQJDAQKBAsBAA1ibGVuZEZ1bmN0aW9uAQAWKClMamF2YS91dGlsL09wdGlv"
    "bmFsOwoEDQQOBwQPDAQQASwBABJqYXZhL3V0aWwvT3B0aW9uYWwBAAZvckVsc2UHBBIBADFjb20v"
    "bW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZEZ1bmN0aW9uCAQUAQATc2V0Qmxl"
    "bmRpbmdFbmFibGVkOggEFgEAFXNldFJnYkJsZW5kT3BlcmF0aW9uOgoEGAQZBwQaDAQbBBwBADZj"
    "b20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQmxlbmRPcGVyYXRpb24BAAZ2"
    "YWx1ZXMBADsoKVtMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTEJsZW5k"
    "T3BlcmF0aW9uOwoEEQQeDAEUBB8BADUoKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBl"
    "bGluZS9CbGVuZEVxdWF0aW9uOwoEIQQiBwQjDAQkBCUBADFjb20vbW9qYW5nL3JlbmRlcnBlYXJs"
    "L2FwaS9waXBlbGluZS9CbGVuZEVxdWF0aW9uAQACb3ABAC8oKUxjb20vbW9qYW5nL3JlbmRlcnBl"
    "YXJsL2FwaS9waXBlbGluZS9CbGVuZE9wOwoEJwQoBwQpDAQqAHIBACtjb20vbW9qYW5nL3JlbmRl"
    "cnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZE9wAQAHb3JkaW5hbAkEGAHTCAQtAQAXc2V0QWxwaGFC"
    "bGVuZE9wZXJhdGlvbjoKBBEELwwEMAQfAQAFYWxwaGEIBDIBABhzZXRTb3VyY2VSR0JCbGVuZEZh"
    "Y3RvcjoKBCEENAwENQQ2AQAMc291cmNlRmFjdG9yAQAzKClMY29tL21vamFuZy9yZW5kZXJwZWFy"
    "bC9hcGkvcGlwZWxpbmUvQmxlbmRGYWN0b3I7CgQ4BDkHBDoMAdAEOwEAM2NvbS9tZXRhbGx1bS9j"
    "bGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExCbGVuZEZhY3RvcgEAaChMY29tL21vamFuZy9yZW5k"
    "ZXJwZWFybC9hcGkvcGlwZWxpbmUvQmxlbmRGYWN0b3I7KUxjb20vbWV0YWxsdW0vY2xpZW50L21l"
    "dGFsL3JlbmRlci9tdGwvTVRMQmxlbmRGYWN0b3I7CQQ4AdMIBD4BAB1zZXREZXN0aW5hdGlvblJH"
    "QkJsZW5kRmFjdG9yOgoEIQRADARBBDYBAApkZXN0RmFjdG9yCARDAQAac2V0U291cmNlQWxwaGFC"
    "bGVuZEZhY3RvcjoIBEUBAB9zZXREZXN0aW5hdGlvbkFscGhhQmxlbmRGYWN0b3I6CQAQBEcMBEgA"
    "xAEAEW1ydFBpcGVsaW5lTG9nZ2VkEgARADoIBEsBAA9saWJvYmpjLkEuZHlsaWILBE0ETgcETwwE"
    "UARRAQAXamF2YS9sYW5nL2ZvcmVpZ24vQXJlbmEBAAZnbG9iYWwBABsoKUxqYXZhL2xhbmcvZm9y"
    "ZWlnbi9BcmVuYTsLBFMEVAcEVQwEVgRXAQAeamF2YS9sYW5nL2ZvcmVpZ24vU3ltYm9sTG9va3Vw"
    "AQANbGlicmFyeUxvb2t1cAEATShMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL2ZvcmVpZ24v"
    "QXJlbmE7KUxqYXZhL2xhbmcvZm9yZWlnbi9TeW1ib2xMb29rdXA7CwRTBFkMBFoEWwEADGxvYWRl"
    "ckxvb2t1cAEAIigpTGphdmEvbGFuZy9mb3JlaWduL1N5bWJvbExvb2t1cDsKABAEXQwEXgRbAQAK"
    "b2JqY0xvb2t1cAsEUwRgDARhBGIBAARmaW5kAQAoKExqYXZhL2xhbmcvU3RyaW5nOylMamF2YS91"
    "dGlsL09wdGlvbmFsOxIAEgRkDAB6BGUBADEoTGphdmEvbGFuZy9TdHJpbmc7KUxqYXZhL3V0aWwv"
    "ZnVuY3Rpb24vU3VwcGxpZXI7CgQNBGcMBGgEaQEAC29yRWxzZVRocm93AQAxKExqYXZhL3V0aWwv"
    "ZnVuY3Rpb24vU3VwcGxpZXI7KUxqYXZhL2xhbmcvT2JqZWN0OwkAEARrDARsBG0BAAZMSU5LRVIB"
    "ABpMamF2YS9sYW5nL2ZvcmVpZ24vTGlua2VyOwcEbwEAH2phdmEvbGFuZy9mb3JlaWduL0xpbmtl"
    "ciRPcHRpb24LBG4EcQwEcgRzAQAIY3JpdGljYWwBACQoWilMamF2YS9sYW5nL2ZvcmVpZ24vTGlu"
    "a2VyJE9wdGlvbjsLBHUEdgcEdwwEeAR5AQAYamF2YS9sYW5nL2ZvcmVpZ24vTGlua2VyAQAOZG93"
    "bmNhbGxIYW5kbGUBAIooTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFu"
    "Zy9mb3JlaWduL0Z1bmN0aW9uRGVzY3JpcHRvcjtbTGphdmEvbGFuZy9mb3JlaWduL0xpbmtlciRP"
    "cHRpb247KUxqYXZhL2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZTsJABAEewwEfAEgAQAJU0VMRUNU"
    "T1JTCwEoAbkJABAEfwwEgASBAQAScmVnaXN0ZXJOYW1lSGFuZGxlAQAfTGphdmEvbGFuZy9pbnZv"
    "a2UvTWV0aG9kSGFuZGxlOwgEgwEAEHNlbF9yZWdpc3Rlck5hbWUJBIUEhgcEhwwEiASJAQAdamF2"
    "YS9sYW5nL2ZvcmVpZ24vVmFsdWVMYXlvdXQBAAdBRERSRVNTAQAhTGphdmEvbGFuZy9mb3JlaWdu"
    "L0FkZHJlc3NMYXlvdXQ7BwSLAQAeamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0CwSNBI4H"
    "BI8MAFYEkAEAJGphdmEvbGFuZy9mb3JlaWduL0Z1bmN0aW9uRGVzY3JpcHRvcgEAaShMamF2YS9s"
    "YW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0O1tMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0"
    "OylMamF2YS9sYW5nL2ZvcmVpZ24vRnVuY3Rpb25EZXNjcmlwdG9yOwoAEASSDASTBJQBAAhkb3du"
    "Y2FsbAEAWShMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL2ZvcmVpZ24vRnVuY3Rpb25EZXNj"
    "cmlwdG9yOylMamF2YS9sYW5nL2ludm9rZS9NZXRob2RIYW5kbGU7CwRNBJYMBJcAFAEADGFsbG9j"
    "YXRlRnJvbQoEmQSaBwSbDAScAoYBAB1qYXZhL2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZQEAC2lu"
    "dm9rZUV4YWN0CwEoAiAJABAEnwwEoAEgAQAHQ0xBU1NFUwkAEASiDASjBIEBAA5nZXRDbGFzc0hh"
    "bmRsZQgEpQEADW9iamNfZ2V0Q2xhc3MSABMAOgkAEASoDASpBIEBAA9tc2dTZW5kSWRIYW5kbGUI"
    "BKsBAAxvYmpjX21zZ1NlbmQKBJkErQwEnAJkCQAQBK8MBLAEgQEAEW1zZ1NlbmRJZElkSGFuZGxl"
    "CgSZBLIMBJwDvAkAEAS0DAS1BIEBABNtc2dTZW5kSWRMb25nSGFuZGxlCQSFBLcMBLgEuQEACUpB"
    "VkFfTE9ORwEAJkxqYXZhL2xhbmcvZm9yZWlnbi9WYWx1ZUxheW91dCRPZkxvbmc7CgSZBLsMBJwD"
    "nwkAEAS9DAS+BIEBABFtc2dTZW5kVm9pZEhhbmRsZQsEjQTADATBBMIBAAZvZlZvaWQBAEkoW0xq"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlMYXlvdXQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9GdW5jdGlv"
    "bkRlc2NyaXB0b3I7CgSZBMQMBJwD2wkAEATGDATHBIEBABNtc2dTZW5kVm9pZElkSGFuZGxlCgSZ"
    "BMkMBJwDqgkAEATLDATMBIEBABVtc2dTZW5kVm9pZExvbmdIYW5kbGUKBJkEzgwEnAAgCQAQBNAM"
    "BNEEgQEAF21zZ1NlbmRWb2lkSWRMb25nSGFuZGxlCgSZBNMMBJwCigkAEATVDATWBIEBABttc2dT"
    "ZW5kVm9pZElkTG9uZ0xvbmdIYW5kbGUKBJkE2AwEnAKYCQAQBNoMBNsEgQEAF21zZ1NlbmRWb2lk"
    "RG91YmxlSGFuZGxlCQSFBN0MBN4E3wEAC0pBVkFfRE9VQkxFAQAoTGphdmEvbGFuZy9mb3JlaWdu"
    "L1ZhbHVlTGF5b3V0JE9mRG91YmxlOwoEmQThDAScA7YJABAE4wwE5ASBAQAbbXNnU2VuZFZvaWRD"
    "bGVhckNvbG9ySGFuZGxlCQAQBOYMBOcE6AEAC0NMRUFSX0NPTE9SAQAgTGphdmEvbGFuZy9mb3Jl"
    "aWduL01lbW9yeUxheW91dDsLBE0E6gwE6wRRAQAKb2ZDb25maW5lZAsETQTtDATuBO8BAAhhbGxv"
    "Y2F0ZQEAQyhMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0OylMamF2YS9sYW5nL2ZvcmVp"
    "Z24vTWVtb3J5U2VnbWVudDsLAXEE8QwE8gTzAQADc2V0AQAtKExqYXZhL2xhbmcvZm9yZWlnbi9W"
    "YWx1ZUxheW91dCRPZkRvdWJsZTtKRClWBQAAAAAAAAAIBQAAAAAAAAAQBQAAAAAAAAAYCwRNBPsM"
    "BPwABgEABWNsb3NlCgAxBP4MBP8FAAEADWFkZFN1cHByZXNzZWQBABgoTGphdmEvbGFuZy9UaHJv"
    "d2FibGU7KVYJABAFAgwFAwSBAQAZbXNnU2VuZFZvaWRWaWV3cG9ydEhhbmRsZQkAEAUFDAUGBOgB"
    "AAhWSUVXUE9SVAUAAAAAAAAAIAUAAAAAAAAAKAkAEAUMDAUNBIEBABFtc2dTZW5kTG9uZ0hhbmRs"
    "ZQoEmQUPDAScABgSABQAOgoACAUSDAUTAtABABdtZXRhbGx1bV9yZWxlYXNlX29iamVjdAQ/QAAA"
    "CgIYBRYMAAUFFwEABihJRlopVgkFGQUaBwUbDAUcBR0BAC9jb20vbW9qYW5nL3JlbmRlcnBlYXJs"
    "L2FwaS90ZXh0dXJlcy9BZGRyZXNzTW9kZQEADUNMQU1QX1RPX0VER0UBADFMY29tL21vamFuZy9y"
    "ZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvQWRkcmVzc01vZGU7CQUfBSAHBSEMBSIFIwEALmNvbS9t"
    "b2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0ZpbHRlck1vZGUBAAdORUFSRVNUAQAwTGNv"
    "bS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0ZpbHRlck1vZGU7CgUlBSYHBScMBSgF"
    "KQEAGGphdmEvdXRpbC9PcHRpb25hbERvdWJsZQEABWVtcHR5AQAcKClMamF2YS91dGlsL09wdGlv"
    "bmFsRG91YmxlOwoAQwUrDAUsBS0BAA1jcmVhdGVTYW1wbGVyAQEPKExjb20vbW9qYW5nL3JlbmRl"
    "cnBlYXJsL2FwaS90ZXh0dXJlcy9BZGRyZXNzTW9kZTtMY29tL21vamFuZy9yZW5kZXJwZWFybC9h"
    "cGkvdGV4dHVyZXMvQWRkcmVzc01vZGU7TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1"
    "cmVzL0ZpbHRlck1vZGU7TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0ZpbHRl"
    "ck1vZGU7SUxqYXZhL3V0aWwvT3B0aW9uYWxEb3VibGU7KUxjb20vbW9qYW5nL3JlbmRlcnBlYXJs"
    "L2FwaS90ZXh0dXJlcy9HcHVTYW1wbGVyOwcFLwEAFWphdmEvdXRpbC9XZWFrSGFzaE1hcAoFLgAD"
    "CgUyBTMHBTQMBTUFNgEAFWphdmEvdXRpbC9Db2xsZWN0aW9ucwEAD3N5bmNocm9uaXplZE1hcAEA"
    "IChMamF2YS91dGlsL01hcDspTGphdmEvdXRpbC9NYXA7CAU4AQGIW0FtZXRoeXN0XSBNZXRhbCBo"
    "ZWxwZXI6IGV4cGxpY2l0LWRlcHRoIGludmFyaWFuY2Ugb24sIHRleGVsIGZhc3QgcGF0aCwgZHJh"
    "d2FibGUgY291bnQgMywgZXhwbGljaXQgcGFzcyBib3VuZGFyaWVzLCBkZXNjcmlwdG9yIHNraXAs"
    "IGNyb3NzLWZyYW1lIGV2ZW50IHN5bmMgYmVmb3JlIHNreS9jbG91ZHMsIG11bHRpLWRyYXcgaW5k"
    "aXJlY3QgdGVycmFpbiwgbG9hZC1hZnRlci1jbGVhciwgZGVzY3JpcHRvciBraW5kIGNhY2hlLCBj"
    "cHUvc3VibWl0L3ByZXNlbnQgdGltZXJzLCBmZW5jZSBuZWdhdGl2ZS10aW1lb3V0IHdhaXQsIHBl"
    "cmYgZnJhbWUgY291bnRpbmcsIHVzZVJlc291cmNlIHJlYWQgZGVjbGFyYXRpb24gb24gc2FtcGxl"
    "ZCBiaW5kcywgdGhyZWUgc3VibWl0cyBpbiBmbGlnaHQHBToBABlqYXZhL3V0aWwvSWRlbnRpdHlI"
    "YXNoTWFwCgU5AAMHAx0HAy4HAzULBHUFQAwFQQVCAQAMbmF0aXZlTGlua2VyAQAcKClMamF2YS9s"
    "YW5nL2ZvcmVpZ24vTGlua2VyOwsEigVEDAVFBUYBAAxzdHJ1Y3RMYXlvdXQBAEMoW0xqYXZhL2xh"
    "bmcvZm9yZWlnbi9NZW1vcnlMYXlvdXQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9TdHJ1Y3RMYXlvdXQ7"
    "BwVIAQAmamF2YS91dGlsL2NvbmN1cnJlbnQvQ29uY3VycmVudEhhc2hNYXAKBUcAAwEACVNpZ25h"
    "dHVyZQEAb0xqYXZhL3V0aWwvTWFwPExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9N"
    "ZXRhbERldmljZTtMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1U2FtcGxl"
    "cjs+OwEAD01BWF9URVhFTF9WSUVXUwEADUNvbnN0YW50VmFsdWUDAAAAgAEAoExqYXZhL3V0aWwv"
    "TWFwPExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbEdwdUJ1ZmZlcjtMamF2"
    "YS91dGlsL0xpbmtlZEhhc2hNYXA8TGphdmEvdXRpbC9MaXN0PExqYXZhL2xhbmcvTG9uZzs+O0xq"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50Oz47PjsBAAtERVNDX0JVRkZFUgMAAAAAAQAM"
    "REVTQ19URVhUVVJFAwAAAAEBAA5MT0FEX0RPTlRfQ0FSRQUAAAAAAAAAAAEABExPQUQFAAAAAAAA"
    "AAEBAApMT0FEX0NMRUFSAQAFU1RPUkUBAA9TVE9SRV9ET05UX0NBUkUBAERMamF2YS91dGlsL01h"
    "cDxMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDs+OwEA"
    "BENvZGUBAA9MaW5lTnVtYmVyVGFibGUBABdzZXRNYXhpbXVtRHJhd2FibGVDb3VudAEADVN0YWNr"
    "TWFwVGFibGUBAIQoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsRGV2aWNl"
    "O0pMamF2YS91dGlsL2Z1bmN0aW9uL0Jvb2xlYW5TdXBwbGllcjtaKUxjb20vbW9qYW5nL3JlbmRl"
    "cnBlYXJsL2FwaS9kZXZpY2UvR3B1U3VyZmFjZTsBAEwoTGNvbS9tb2phbmcvcmVuZGVycGVhcmwv"
    "YXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yOylMamF2YS91dGlsL0xpc3Q7AQCTKExj"
    "b20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQYXNzRGVzY3JpcHRvcjsp"
    "TGphdmEvdXRpbC9MaXN0PExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5k"
    "ZXJQYXNzRGVzY3JpcHRvciRBdHRhY2htZW50Oz47AQAMcmVnaXN0ZXJQYXNzAQAPcm90YXRlVHJh"
    "bnNpZW50AQA6KExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFRyYW5zaWVu"
    "dE1lbW9yeTspVgcFaQEAEmphdmEvbGFuZy9SdW5uYWJsZQEADWFjdGl2ZVN1YnBhc3MBAIwoTGNv"
    "bS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tbWFuZEVuY29kZXIkTWV0YWxS"
    "ZW5kZXJQYXNzSGFuZGxlOylMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvUmVu"
    "ZGVyUGFzc0xheW91dCRTdWJwYXNzOwEAC25leHRTdWJwYXNzAQBPKExjb20vbWV0YWxsdW0vY2xp"
    "ZW50L21ldGFsL3JlbmRlci9NZXRhbENvbW1hbmRFbmNvZGVyJE1ldGFsUmVuZGVyUGFzc0hhbmRs"
    "ZTspVgEAE2JpbmRJbnB1dEF0dGFjaG1lbnQBAHsoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwv"
    "cmVuZGVyL01ldGFsUmVuZGVyUGFzcztMamF2YS9sYW5nL1N0cmluZztMY29tL21vamFuZy9yZW5k"
    "ZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1VGV4dHVyZVZpZXc7KVYBABNkcmF3TXVsdGlwbGVJbmRl"
    "eGVkAQCNKExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbW1hbmRFbmNv"
    "ZGVyJE1ldGFsUmVuZGVyUGFzc0hhbmRsZTtMamF2YS91dGlsL0NvbGxlY3Rpb247TGphdmEvdXRp"
    "bC9Db2xsZWN0aW9uO0xqYXZhL2xhbmcvT2JqZWN0OylWAQAMY2xlYXJTdGVuY2lsAQA0KExjb20v"
    "bW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlO0IpVgEAC3NldFZpZXdw"
    "b3J0AQA5KExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFJlbmRlclBhc3M7"
    "SUlJSSlWAQAJY2xvc2VQYXNzAQAKRXhjZXB0aW9ucwEADGJlZm9yZUNvbW1pdAEAOShMY29tL21l"
    "dGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxDb21tYW5kRW5jb2RlcjspVgEADmZlbmNl"
    "VGltZW91dE1zAQAEKEopSgEAC2JsaXRFbmNvZGVyAQB0KExjb20vbWV0YWxsdW0vY2xpZW50L21l"
    "dGFsL3JlbmRlci9NZXRhbENvbW1hbmRFbmNvZGVyOylMY29tL21ldGFsbHVtL2NsaWVudC9tZXRh"
    "bC9yZW5kZXIvbXRsL01UTEJsaXRDb21tYW5kRW5jb2RlcjsBAAtzdWJtaXRTdGFydAEACXN1Ym1p"
    "dEVuZAEADHByZXNlbnRTdGFydAEACnByZXNlbnRFbmQBAA1yZW5kZXJFbmNvZGVyAQAOcHVzaERl"
    "c2NyaXB0b3IBAApzYW1lSGFuZGxlAQBFKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50"
    "O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OylaAQAUY29uZmlndXJlTXJ0UGlwZWxp"
    "bmUBAGsoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGNvbS9tb2phbmcvcmVuZGVy"
    "cGVhcmwvYXBpL3BpcGVsaW5lL0NvbXBpbGVkUmVuZGVyUGlwZWxpbmUkQ3JlYXRlSW5mbzspVgEA"
    "EWxhbWJkYSRkb3duY2FsbCQwAQA1KExqYXZhL2xhbmcvU3RyaW5nOylMamF2YS9sYW5nL0lsbGVn"
    "YWxTdGF0ZUV4Y2VwdGlvbjsBABhsYW1iZGEkZXZpY3RUZXhlbFZpZXdzJDABACJsYW1iZGEkcHVz"
    "aFRleGVsQnVmZmVyRGVzY3JpcHRvciQwAQBMKExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3Jl"
    "bmRlci9NZXRhbEdwdUJ1ZmZlcjspTGphdmEvdXRpbC9MaW5rZWRIYXNoTWFwOwEAHGxhbWJkYSRi"
    "aW5kSW5wdXRBdHRhY2htZW50JDABAGAoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVy"
    "L01ldGFsRGV2aWNlOylMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1U2Ft"
    "cGxlcjsBAAg8Y2xpbml0PgEAClNvdXJjZUZpbGUBABtBbWV0aHlzdE1ldGFsMjY0Q29tcGF0Lmph"
    "dmEBABBCb290c3RyYXBNZXRob2RzCAWUAQAsW0FtZXRoeXN0XSBNZXRhbCBtYXhpbXVtRHJhd2Fi"
    "bGVDb3VudCABIC0+IAEIBZYBAC9bQW1ldGh5c3RdIE1ldGFsIG1heGltdW1EcmF3YWJsZUNvdW50"
    "IGZhaWxlZDogAQgFmAEAUltBbWV0aHlzdF0gTWV0YWwgc3VicGFzcyBoYXMgASBjb2xvdXIgYXR0"
    "YWNobWVudHM7IG9ubHkgdGhlIGZpcnN0IHR3byBhcmUgcmVuZGVyZWQQASwPBgWbCgAQBZwMBY0F"
    "jhAFjggFnwEAFk1pc3NpbmcgdGV4ZWwgYnVmZmVyIAEIBaEBACJUZXhlbCBidWZmZXIgASBpcyBt"
    "aXNzaW5nIGEgZm9ybWF0CAWjAQAuVGV4ZWwgYnVmZmVyIAEgbGVuZ3RoIAEgaXMgbm90IGEgdmFs"
    "aWQgASByYW5nZQ8GBaUKABAFpgwFiwWMEAWMCAWpAQAxRmFpbGVkIHRvIGNyZWF0ZSBNZXRhbCB0"
    "ZXhlbCBidWZmZXIgdGV4dHVyZSBmb3IgARAABg8GBawKABAFrQwFigLQCAWvAQBbW0FtZXRoeXN0"
    "XSBNZXRhbCBzZXRWaWV3cG9ydCgBLCABLCABLCABKSBpZ25vcmVkIChubyBzZXRWaWV3cG9ydCBp"
    "biBtZXRhbGx1bSBuYXRpdmUgYnJpZGdlKQgFsQEASFtBbWV0aHlzdF0gTWV0YWwgY3Jvc3MtZnJh"
    "bWUgZXZlbnQgc3luYyBmYWlsZWQsIGNvbnRpbnVpbmcgd2l0aG91dCBpdDogAQgFswEATltBbWV0"
    "aHlzdF0gTWV0YWwgdXNlUmVzb3VyY2UgcmVhZCBkZWNsYXJhdGlvbiBmYWlsZWQsIGNvbnRpbnVp"
    "bmcgd2l0aG91dCBpdDogAQgFtQEAm1tBbWV0aHlzdF0gTWV0YWwgcGVyZiBkcmF3cy9zPQEgZW5j"
    "b2RlcnMvcz0BIGRlc2NQdXNoL3M9ASBkZXNjU2tpcC9zPQEgY3B1TXM9AS4BIHN1Ym1pdE1zPQEu"
    "ASBwcmVzZW50TXM9AS4BIGNsZWFyUGFzc2VzL2ZyYW1lPQEuASBjcm9zc0ZyYW1lV2FpdHMvZnJh"
    "bWU9AS4BCAW3AQARTWlzc2luZyBzYW1wbGVyIAEIBbkBABFNaXNzaW5nIHVuaWZvcm0gAQgFuwEA"
    "JltBbWV0aHlzdF0gTWV0YWwgTVJUIGVuY29kZXIgZmFpbGVkOiABCAW9AQA4W0FtZXRoeXN0XSBN"
    "ZXRhbCBNUlQgcGlwZWxpbmUgZGVzY3JpcHRvciBzZXR1cCBmYWlsZWQ6IAEQANQPBgXACgAQBcEM"
    "BYgFiRAFwwEAIygpTGphdmEvbGFuZy9JbGxlZ2FsU3RhdGVFeGNlcHRpb247CAXFAQAdT2JqZWN0"
    "aXZlLUMgY2xhc3MgASBub3QgZm91bmQIBccBABYBIG5vdCBmb3VuZCBpbiBsaWJvYmpjDwYFyQoF"
    "ygXLBwXMDAApBc0BACRqYXZhL2xhbmcvaW52b2tlL1N0cmluZ0NvbmNhdEZhY3RvcnkBAJgoTGph"
    "dmEvbGFuZy9pbnZva2UvTWV0aG9kSGFuZGxlcyRMb29rdXA7TGphdmEvbGFuZy9TdHJpbmc7TGph"
    "dmEvbGFuZy9pbnZva2UvTWV0aG9kVHlwZTtMamF2YS9sYW5nL1N0cmluZztbTGphdmEvbGFuZy9P"
    "YmplY3Q7KUxqYXZhL2xhbmcvaW52b2tlL0NhbGxTaXRlOw8GBc8KBdAF0QcF0gwF0wXUAQAiamF2"
    "YS9sYW5nL2ludm9rZS9MYW1iZGFNZXRhZmFjdG9yeQEAC21ldGFmYWN0b3J5AQDMKExqYXZhL2xh"
    "bmcvaW52b2tlL01ldGhvZEhhbmRsZXMkTG9va3VwO0xqYXZhL2xhbmcvU3RyaW5nO0xqYXZhL2xh"
    "bmcvaW52b2tlL01ldGhvZFR5cGU7TGphdmEvbGFuZy9pbnZva2UvTWV0aG9kVHlwZTtMamF2YS9s"
    "YW5nL2ludm9rZS9NZXRob2RIYW5kbGU7TGphdmEvbGFuZy9pbnZva2UvTWV0aG9kVHlwZTspTGph"
    "dmEvbGFuZy9pbnZva2UvQ2FsbFNpdGU7AQAMSW5uZXJDbGFzc2VzAQAHU3VicGFzcwEACkF0dGFj"
    "aG1lbnQBAApDbGVhclZhbHVlAQAVTWV0YWxSZW5kZXJQYXNzSGFuZGxlBwXbAQAuY29tL21vamFu"
    "Zy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzcwEABERyYXcHBd4BADxjb20vbWV0"
    "YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbXBpbGVkUmVuZGVyUGlwZWxpbmUBAA9S"
    "ZXNvdXJjZUJpbmRpbmcBAAVFbnRyeQEADFJlc291cmNlS2luZAEAFVRleHR1cmVWaWV3QW5kU2Ft"
    "cGxlcgcF5AEAOmNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL0NvbXBpbGVkUmVu"
    "ZGVyUGlwZWxpbmUBAApDcmVhdGVJbmZvAQAGT3B0aW9uBwXoAQAkamF2YS9sYW5nL2ZvcmVpZ24v"
    "VmFsdWVMYXlvdXQkT2ZMb25nAQAGT2ZMb25nBwXrAQAmamF2YS9sYW5nL2ZvcmVpZ24vVmFsdWVM"
    "YXlvdXQkT2ZEb3VibGUBAAhPZkRvdWJsZQcF7gEAJWphdmEvbGFuZy9pbnZva2UvTWV0aG9kSGFu"
    "ZGxlcyRMb29rdXAHBfABAB5qYXZhL2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZXMBAAZMb29rdXAA"
    "MQAQAAIAAABKABoBggEgAAEFSgAAAAIFSwAKAkMAxAAAAAoCSADEAAAACgRIAMQAAAAKA+IAxAAA"
    "AAoBZQDEAAAAGgVMALwAAQVNAAAAAgVOABoCFgEgAAEFSgAAAAIFTwAKAiUAvAAAAAoB6AHpAAAA"
    "CgHsAMAAAAAKAe8AwAAAAAoB9QDAAAAACgH4AMAAAAAKAfsBdQAAAAoCXwF1AAAACgKAAMAAAAAK"
    "Ao0AwAAAAAoCdwJ4AAAACgKuAngAAAAKArEAwAAAAAoCcADEAAAACgK9AMQAAAAKApEAxAAAAAoC"
    "WADcAAAACgJbAlwAAAAKAvoAwAAAAAoC9QDAAAAACgMCAMAAAAAKAwUAwAAAAAoDCADAAAAACgLy"
    "AMAAAAAKAu8AwAAAAAoC4gDAAAAACgLfAMAAAAAKAuwAwAAAAAoCUgDAAAAACgK6AMAAAAAKAtkA"
    "wAAAAAoC1gDAAAAACgLcAMAAAAAKAm0AxAAAAAoC6QDAAAAAGgVQALwAAQVNAAAAAgVRABoFUgC8"
    "AAEFTQAAAAIFUwAKAxkCXAAAAAoDHAMdAAAACgMmAx0AAAAKAy0DLgAAAAoDNAM1AAAAGgVUAMAA"
    "AQVNAAAAAgVVABoFVwDAAAEFTQAAAAIFWAAaBVoAwAABBU0AAAACA60AGgVbAMAAAQVNAAAAAgVY"
    "ABoFXADAAAEFTQAAAAIFVQAaBGwEbQAAABoE5wToAAAAGgUGBOgAAAAaBHwBIAABBUoAAAACBV0A"
    "GgSgASAAAQVKAAAAAgVdAEoEowSBAAAASgSABIEAAABKBKkEgQAAAEoEsASBAAAASgS1BIEAAABK"
    "BL4EgQAAAEoExwSBAAAASgTMBIEAAABKBNEEgQAAAEoE1gSBAAAASgTbBIEAAABKBOQEgQAAAEoF"
    "AwSBAAAASgUNBIEAAAA/AAIABQAGAAEFXgAAACEAAQABAAAABSq3AAGxAAAAAQVfAAAACgACAAAA"
    "WgAEAFsACQVgAtAAAQVeAAAA0QAFAAUAAABVKsYACiq4AAeZAASxKhINuAAPuAAVQB8UABmUmQAP"
    "KhIbuAAPFAAZuAAdKhINuAAPuAAVQrIAIR8hugAnAAC2ACunABNMsgAhK7gAM7oAOQAAtgArsQAB"
    "AAwAQQBEADEAAgVfAAAARgARAAAAagALAGsADABuAA8AbwASAG4AFgBwAB4AcQAhAHIAJwBxACoA"
    "dAAtAHUAMAB0ADQAdgBBAHsARAB4AEUAeQBUAHwFYQAAABYABQsA/AAdBP8AGQABBwFxAAEHADEP"
    "AAkARgViAAEFXgAAAD8ABAAFAAAAFhUEmQANuwA8WRI+twBAvyofLbYAQrAAAAACBV8AAAAOAAMA"
    "AACAAAUAgQAPAIQFYQAAAAMAAQ8ACQBoBWMAAgVeAAAB7gAHAAcAAAEeKrYASEwrxgAMK7kATgEA"
    "mQAHuABUsCq2AFdNLMYAbyy2AFu5AE4BAJoAYywDtgBgtgBkTrsAalm3AGw6BAM2BRUFLbkAbQEA"
    "ogA2LRUFuQBzAgA2BhUGmwAhFQYruQB3AQCiABYZBCsVBrkAeAIAwAB8uQB+AgBXhAUBp//FGQS5"
    "AE4BAJoABhkEsLsAalm3AGxOLMcABwGnAAcstgCCOgQDNgUVBSu5AHcBAKIAPhkExgAhFQUZBLkA"
    "dwEAogAVGQQVBbkAeAIAwACFtgCHmQAVLSsVBbkAeAIAwAB8uQB+AgBXhAUBp/+9LbkATgEAmQAs"
    "KrgAijoFGQXGACEtuwB8WRkFtgCOGQW2AJIZBbYAlQG3AJi5AH4CAFctsAAAAAIFXwAAAHoAHgAA"
    "AIkAAQCKAAUAiwASAIwAFgCOABsAjwArAJAANACRAD0AkgBLAJMAVQCUAGUAlQB4AJIAfgCYAIgA"
    "mQCLAJwAkwCeAKEAnwCvAKAAxAChANIAogDkAJ8A6gClAPMArQD0AK4A+QCvAP4AsAEFALEBFgCw"
    "ARwAtQVhAAAAPgAN/AASBwBPA/8AKQAGBwBJBwBPBwBcBwBuBwBPAQAAN/oABfkADPwADwcAT0MH"
    "AE/9AAQHAE8BLRH6AAUxBUoAAAACBWQACQCMAI0AAQVeAAABJQACAAUAAACgKrYASEwrxgAMK7kA"
    "TgEAmQAFAbAqtgBXTSzGADcstgBbuQBOAQCaACssA7YAYLYAmz4dmwAYHSu5AHcBAKIADisduQB4"
    "AgDAAHywHZwABQGwLMcABwGnAAcstgCCTi3GAD8DNgQVBCu5AHcBAKIAMRUELbkAdwEAogAmLRUE"
    "uQB4AgDAAIW2AJ6ZAA8rFQS5AHgCAMAAfLCEBAGn/8oBsAAAAAIFXwAAAEoAEgAAALoAAQC7AAUA"
    "vAASAL0AFAC/ABkAwAApAMEAMgDCAEAAwwBLAMUATwDGAFEAygBeAMsAYgDMAHsAzQCMAM4AmADM"
    "AJ4A0gVhAAAAIwAJ/AASBwBPAf0ANgcAXAH6AAUHQwcAT/0ABwcATwEy+gAFAAoAqgCrAAEFXgAA"
    "AJUAAgAFAAAASRwEYD4dKrYAW7kAdwEAogA5Kh22AGA6BBkEtgCbG58AIRkEtgBkG5G5AKECAJoA"
    "EhkEtgClG5G5AKECAJkABQSshAMBp//AA6wAAAACBV8AAAAiAAgAAADYABEA2QAYANoAIwDbADIA"
    "3AA/AN0AQQDYAEcA4AVhAAAAEgAE/AAEAfwAOgcAZfoAAfoABQAKAQgBCQABBV4AAABCAAMABAAA"
    "ABYttgCVmgAMKhscuAComQAHBKcABAOsAAAAAgVfAAAADgADAAAA5wAKAOgAFQDnBWEAAAAGAAMQ"
    "A0ABAAkFZQCvAAEFXgAAA98ABgAKAAACSSoruACsKiu1ALAqK7YAV7UAtioDtQC5Kgm1AL0qA7UA"
    "wSoDtQDFK7YASLkAyAEATSy5AMwBAJkAHyy5ANEBAMAAfE4ttgDVxgALKgS1AMWnAAan/94qtADZ"
    "TSwBtQDdLAG1AOMsA7UA5ywEtQDqLAS1AO0sBLUA8CwEtQDzLLgA9iy0APrHABEstADjxwAKLLQA"
    "/ZkACCoEtQDFK7YAV04txgAPLbYAW7kATgEAmQBkK7YASLkAyAEAOgQZBLkAzAEAmQBOGQS5ANEB"
    "AMAAfDoFGQW2AI4stAEApgAVLBkFtgCStQDqLBkFtgCVtQDtGQW2AI4stAEDpgAVLBkFtgCStQDw"
    "LBkFtgCVtQDzp/+usSu2AEg6BC0DtgBgOgUZBbYAZDoGAzYHFQcZBrkAbQEAogCaGQYVB7kAcwIA"
    "NggVCJsAhBUIGQS5AHcBAKEABqcAdSpZtAC9ChUIeYG1AL0ZBBUIuQB4AgDAAHw6CRUHmgAcLBkJ"
    "tgCStQDqLC0VCAMZCbgBBrUA7acAPBUHBKAANiwZCbYAjrUA3SwZCbYAkrUBCiwtFQgDGQm4AQa1"
    "AQ0ZCbYA1cYADywZCbYA1bYBELUA44QHAaf/YBkFtgCbNgcVB5sAOBUHGQS5AHcBAKIALCoEtQDB"
    "GQQVB7kAeAIAwAB8OggsGQi2AJK1APAsLRUHAxkIuAEGtQDzGQa5ARYBAJkAFywEtQDnLAO1AOos"
    "A7UA7SwBtQD6LLgA9iy0APrHABEstADjxwAKLLQA/ZkACCoEtQDFsQAAAAIFXwAAAR4ARwAAAPsA"
    "BQD8AAoA/QASAP4AFwD/ABwBAAAhAQcAJgEJAEMBCgBKAQsATwEMAFIBDgBVAQ8AWgEQAF8BEQBk"
    "ARUAaQEWAG4BFwBzARgAeAEZAH0BGgCBARsAlgEdAJsBHwCgASAAsAEkANEBJQDdASYA5gEnAO8B"
    "KQD7ASoBBAErAQ0BLQEQAS4BEQEwARIBMQEXATIBHgEzASUBNAE0ATUBPwE2AVABNwFTATkBYAE6"
    "AWQBOwFuATwBcwE9AXwBPgGMAUABkgFBAZsBQgGkAUMBsQFFAbkBRgHFATQBywFKAdIBSwHjAUwB"
    "6AFNAewBTgH2AU8B/wFdAgwBYAIWAWUCGwFmAiABZwIlAWgCKgFuAi4BbwJDAXECSAFzBWEAAABg"
    "ABT8ADAHAM0h+gAC/ABABwDeBPwAFAcAXPwACgcAzfwAMwcAfPoAHfoAAgD/ABYACAcAsQcASQcA"
    "3gcAXAcATwcAZQcAbgEAAPwAKgH8ADgHAHz5ADj6AAX8AEABHRgEAAoA+AD5AAEFXgAAAQEAAwAD"
    "AAAAlSq0ARdMKrQBAMYAKSu0ARsqtAEAuQEhAQC5AScCAMABLU0sxgAPKrQA+scACCostQD6KrQA"
    "3cYAKSu0ARsqtADduQEhAQC5AScCAMABLU0sxgAPKrQA48cACCostQDjKrQBA8YAMSu0AS8qtAED"
    "uQEhAQC5AScCAMABMk0sxgAXKrQA/ZoAECoEtQD9Kiy2ATS1ATixAAAAAgVfAAAASgASAAABigAF"
    "AYsADAGMABQBjQAiAY4ALQGPADIBkgA5AZMAQQGUAE8BlQBaAZYAXwGZAGYBmgBuAZsAfAGcAIcB"
    "nQCMAZ4AlAGhBWEAAAAKAAP8ADIHARwsNAAJBWYFZwABBV4AAABxAAIAAwAAAC8qtAE8tgFCTCq0"
    "AUi2AUJNK8YADiq0AUu0AU4rtgFSLMYADiq0AUu0AU4stgFSsQAAAAIFXwAAAB4ABwAAAa4ACAGv"
    "ABABsAAUAbEAHwGzACMBtAAuAbYFYQAAAAwAAv0AHwcFaAcFaA4ACQVqBWsAAQVeAAAAcwADAAMA"
    "AAA0KrQAtkwrxgAPK7YAW7kATgEAmQAFAbAqtAC5K7YAW7kAdwEABGS4AVc9KxwDuAFdtgBgsAAA"
    "AAIFXwAAAB4ABwAAAboABQG7ABUBvAAXAb4AHAG/ACYBvgAqAcAFYQAAAAkAAvwAFQcAXAEACQVs"
    "BW0AAQVeAAAEtgAGAAwAAAJqKrQAtkwqtACwTSvGABksxgAVKrQAuSu2AFu5AHcBAARkoQAEsSq0"
    "ANlOLbgBYCpZtAC5BGC1ALkrKrQAubYAYDoELLYASDoFGQS2AGQ6Bi0BtQDdLQG1AOMZBrkBFgEA"
    "mQAaLQG1APotBLUA5y0DtQDqLQO1AO2nASgtA7UA5xkGuQBtAQAFpAAfsgFjmgAZBLMBY7IAIRkG"
    "uQBtAQC6AWYAALYAKwM2BxUHGQa5AG0BAAW4AVeiAOkZBhUHuQBzAgA2CBUImwDTFQgZBbkAdwEA"
    "oQAGpwDEGQUVCLkAeAIAwAB8OgkBOgoqtAC9ChUIeX8JlJkABwSnAAQDNgsZCbYA1cYAFxULmgAS"
    "GQm2ANW2ARA6CioEtQDFKlm0AL0KFQh5gbUAvRUHmgA7LRkJtgCOtQEALRkKtQD6LRULmgALGQm2"
    "AJKZAAcEpwAEA7UA6i0rFQgqtAC5GQm4AQa1AO2nADgtGQm2AI61AN0tGQq1AOMtFQuaAAsZCbYA"
    "kpkABwSnAAQDtQEKLSsVCCq0ALkZCbgBBrUBDYQHAaf/DRkEtgCbNgcVB5sADxUHGQW5AHcBAKEA"
    "EC0BtQEDLQO1AP2nAHUZBRUHuQB4AgDAAHw6CC0ZCLYAjrUBAy0qtADBmgALGQi2AJKZAAcEpwAE"
    "A7UA8C0rFQcqtAC5GQi4AQa1APMZCLYA1cYAJCq0AMGaAB0tBLUA/S0ZCLYA1bYBaY21ATgqBLUA"
    "xacACC0DtQD9KgS1AMEtuAD2LbQA+scAES20AOPHAAottAD9mQAIKgS1AMUttAEXtgFtLbQBF7IB"
    "cLUBdi22AXmxAAAAAgVfAAABGgBGAAABzQAFAc4ACgHPABcB0QAkAdIAJQHUACoB1QAuAdYAOAHX"
    "AD0B2ABCAdkAQwHaAEgB2wBPAdwAVAHdAFkB3gBjAeMAaAHkAG0B5QByAeYAegHoAH8B6QCQAeoA"
    "lAHrAJkB7ACjAesApgHvALkB8ADEAfEA1QHyANgB9ADcAfUA5gH2AOkB/AD+Af4BCwH/ARUCAAEa"
    "AgIBJwIDASwCBAE1AgUBOwIGAVECBwFkAgoBbQILAXMCDAGJAg0BmQHvAZ8CEgGmAhMBtwIUAbwC"
    "FQHEAhcByAIYAdICGQHbAhoB8wIbAgMCHQISAh4CFwIfAiQCIAIsAiICMQIkAjYCKAI6AikCTwIr"
    "AlQCLQJbAi4CZQIwAmkCMQVhAAABGgAc/QAkBwBcBwBJAP8AVAAHBwCxBwBcBwBJBwDeBwBlBwBP"
    "BwBuAAAr/AACAfwALgH9ACIHAHwHAS1AAfwAHQFuBwDeQwcA3v8AAAAMBwCxBwBcBwBJBwDeBwBl"
    "BwBPBwBuAQEHAHwHAS0BAAIHAN4BFVwHAN5DBwDe/wAAAAwHALEHAFwHAEkHAN4HAGUHAE8HAG4B"
    "AQcAfAcBLQEAAgcA3gH/ABIACAcAsQcAXAcASQcA3gcAZQcATwcAbgEAAPoABfwAFwEM/wAmAAkH"
    "ALEHAFwHAEkHAN4HAGUHAE8HAG4BBwB8AAEHAN5DBwDe/wAAAAkHALEHAFwHAEkHAN4HAGUHAE8H"
    "AG4BBwB8AAIHAN4BOwT6AAQYBAAJBW4FbwABBV4AAABeAAQABAAAACksxwALKisBAbYBfLGyAYAq"
    "tAGDugGHAAC5AYsDAMABj04qKywttgF8sQAAAAIFXwAAABoABgAAAjUABAI2AAsCNwAMAjkAIQI9"
    "ACgCPgVhAAAAAwABDAAJBXAFcQABBV4AAAC8AAYACAAAAFMruQGRAQA6BBkEuQDMAQCZAEMZBLkA"
    "0QEAOgUZBcABlDoGGQa2AZY6BxkHxgAMGQctKrkBmgMAKrQA2RkGtgGgBBkGtgGjGQa2AaYDtgGp"
    "p/+5sQAAAAIFXwAAACoACgAAAkQAGwJFACICRgApAkcALgJIADcCSgBDAksATAJKAE8CTABSAk0F"
    "YQAAACcAA/wACAcAzf4ALgcAAgcBlAcBm/8AGgAEBwCxBwGSBwGSBwACAAAACQNhA2IAAQVeAAAD"
    "wwALABQAAAH3KrQBrSy2AbG2AbfAAbtOLccAFLsBvVkstgGxugG/AAC3AcC/LLYBwToEGQTHABS7"
    "Ab1ZLLYBsboBxQAAtwHAvy22AcbAAco6BRkEuAHMtAHSNwYZBLYB1TYILbYB2DcJFgkJlJ4ADhYJ"
    "FQiFcQmUmQAbuwG9WSy2AbEWCRkEuAAzugHcAAC3AcC/FgkVCIVtNwsZBbYB37kB4wEANw0ZBbIB"
    "5qYAXhYNsgHqlJoAVRYGsgHtlJoATC22AfCyAfOUmgBBFguyAfaUmgA4sgH5xgAysgH5uAAHmgAp"
    "KwQstgH8LLYB/7IB+QEJuAICmgATK7IB+Sy2AfyFLLYB/7YCBrEWDbgCDBYGuAIMLbYB8LgCDBYL"
    "uAIMuAIROg+yAhRZOhHCsgIUGQW6AhcAALkBiwMAwAIYOhIZEhkPtgIawAFxOhAZEMYACxkQuAAH"
    "mQA/GQW2Ad8WBi22AfAWCwoWCbgCGzoQGRC4AAeaACIZEhkPGRC2Ah9XsgIjBGCzAiOyAiMRAICk"
    "AAcquAImGRHDpwALOhMZEcMZE78ZELgAB5kAFLsBvVkstgGxugIpAAC3AcC/GQWzAeYWDbMB6hYG"
    "swHtLbYB8LMB8xYLswH2GRCzAfkrBCy2AfwstgH/GRABCbgCApoAEisZECy2AfyFLLYB/7YCBrEA"
    "AgEjAY8BkgAAAZIBlwGSAAAAAgVfAAAA9gA9AAACdQAPAnYAEwJ3ABgCeAAkAnoAKgJ7AC8CfAA0"
    "An0AQAJ/AEkCgABTAoEAWgKCAGACgwByAoQAdwKFAIoCiACSAokAngKKALkCjQDVApAA2wKRAN4C"
    "kgDqApEA8AKUAPoClQD9ApQBAAKXAQECmQEIApoBFwKZARwCnAEjAp0BLQKeATcCoAFDAqEBUAKi"
    "AVICpAFYAqUBYAKjAWUCpwFtAqgBdwKpAX8CqgGIAqsBjAKvAZoCsAGiArEBpwKzAbMCtQG4ArYB"
    "vQK3AcICuAHJArkBzgK6AdMCuwHaArwB4QK7AecCvQHwAr4B8wK9AfYCwAVhAAAArgAM/AAkBwG7"
    "/AAbBwCF/wAxAAkHAN4HAgcHAbIHAbsHAIUHAcoEAQQAABf9AHUEBAD/AE4ADwcA3gcCBwcBsgcB"
    "uwcAhQcBygQBBAQEBwBPBwFxBwACBwIYAAD6ADv/AAUADgcA3gcCBwcBsgcBuwcAhQcBygQBBAQE"
    "BwBPAAcAAgABBwAx/wAHAA0HAN4HAgcHAbIHAbsHAIUHAcoEAQQEBAcATwcBcQAAGPsAQgAKAigA"
    "+QABBV4AAAEtAAIABgAAAKwQQDyyAhS5AioBALkCLgEATbICIxukAJYsuQDMAQCZAI0suQDRAQDA"
    "AjFOLbkCMwEAwAIYtgI2uQIuAQA6BLICIxukAFEZBLkAzAEAmQBHGQS5ANEBAMACMbkCMwEAwAFx"
    "OgUZBLkCNwEAsgIjBGSzAiMZBbIB+aYACwGzAeYBswH5KrQBFxkFugI5AAC2Aj2n/64tuQIzAQDA"
    "Ahi2AkCZAAksuQI3AQCn/2mxAAAAAgVfAAAASgASAAACxQADAsYAEQLHACECyAArAskAPgLKAE8C"
    "ywBjAswAagLNAHICzgB6As8AfgLQAIIC0gCQAtUAkwLWAKIC1wCoAtkAqwLaBWEAAAAfAAb9ABEB"
    "BwDN/QAsBwIxBwDN/ABDBwFx+gAQ+QAUAgAJBXIFcwABBV4AAABBAAIAAgAAABSyAkGaABAEswJB"
    "sgAhEwJEtgArsQAAAAIFXwAAABIABAAAAt0ABgLeAAoC3wATAuIFYQAAAAMAARMACQV0BXUAAQVe"
    "AAAASAAFAAUAAAAbsgJGmgAXBLMCRrIAIRscHRUEugJJAAC2ACuxAAAAAgVfAAAAEgAEAAAC5gAG"
    "AucACgLoABoC7AVhAAAAAwABGgAJAWIA+QABBV4AAABFAAEAAQAAABsqtAD6xwARKrQA48cACiq0"
    "AP2ZAAgquAJMV7EAAAACBV8AAAAOAAMAAAL0ABUC9gAaAvgFYQAAAAQAAhUEAAkFdgVtAAEFXgAA"
    "AHwABAACAAAANyq0ANm4AWAqtADFmQArsgJQCmGzAlAqtADZtAEXTCu2AW0rsgFwtQF2KwO1AlMB"
    "swJWAbMCWbEAAAACBV8AAAAqAAoAAAMIAAcDFwAOAxgAFgMZAB4DGwAiAxwAKQMeAC4DHwAyAyAA"
    "NgMqBWEAAAADAAE2AAoChQKGAAIFXgAAAKIAAwADAAAARbICXccAPioTAmC4AA+4AmFMKxMCZbgA"
    "D7gCYU0sxgAKLLgAB5kADrsBvVkTAme3AcC/LBMCabgAD7gCYVcsswJdsgJdsAAAAAIFXwAAADYA"
    "DQAAA1YABgNXAAoDWAANA1cAEQNZABUDWgAYA1kAHANbACEDXAAnA10AMgNgAD0DYQBBA2MFYQAA"
    "AA8AA/0AJwcBcQcBcQr5AA4FdwAAAAQAAQAxAAkFeAV5AAEFXgAAARYABQAFAAAAaQSzAmuyAm6Z"
    "AASxKrQCcUwrxgAKK7ICdaYABLEqtAJxtgJ5TSzGAAosuAAHmQAEsbICfgphXLMCfkIsEwKBuAAP"
    "LLgCgyG4AocrswJ1IbMCi6cAF0wEswJusgAhK7gAM7oCjgAAtgArsQADAAsAGwBUADEAHAAvAFQA"
    "MQAwAFEAVAAxAAIFXwAAAF4AFwAAA3MABAN0AAoDdQALA3gAEAN5ABsDegAcA3wAIAN9ACQDfgAp"
    "A38ALwOAADADggA6A4MAPgOEAEIDhQBGA4MASQOGAE0DhwBRA4wAVAOIAFUDiQBZA4oAaAONBWEA"
    "AAAfAAcL/AAPBwACAPwAEgcBcQD/ACMAAQcBHAABBwAxEwAKA1MDVAABBV4AAAC5AAcABQAAAEuy"
    "Ao+aAA4rxgAKK7gAB5kABLEqtgKSTi3GAAotuAAHmQAEsS0TApO4AA8rChyFuAKVpwAZOgQEswKP"
    "sgAhGQS4ADO6ApkAALYAK7EAAQAjADEANAAxAAIFXwAAAD4ADwAAA60ACwOuABEDrwASA7EAFwOy"
    "ABwDswAiA7QAIwO3ACcDuAAuA7cAMQPAADQDuwA2A7wAOgO9AEoDwQVhAAAAEAAGEQD8AA8HAXEA"
    "UAcAMRUACgCuAK8AAQVeAAAB7AAFAAYAAADpsgJumgALsgKLCZSaAASxK7YCmscABwGnAA8rtgKa"
    "uQKeAQDAADRNpwAFTrETAqIstgKkmgAOEwKnLLYCpJoABLEqtADZtAEXTi22Aqk6BBkEsgKspgAO"
    "sgKvsgKLlJsABLEttAKyxgAbLbYBbS2yAXC1AXYtA7UCUwGzAlYBswJZLbQCcbYCeToFGQXGAAsZ"
    "BbgAB5kABLEZBRMCtrgADxkFuAKDsgKLuAKHGQSzAqyyAouzAq+yArgKYbMCuLICu5oAEASzAruy"
    "ACETAr62ACunABdOBLMCbrIAIS24ADO6Ao4AALYAK7EABAAPACcAKgAxAEEAYQDUADEAYgCXANQA"
    "MQCYANEA1AAxAAIFXwAAAJ4AJwAAA8YADgPHAA8DywAWA8wAJwPPACoDzQArA84ALAPQAEAD0QBB"
    "A9QASQPWAE8D1wBhA9kAYgPfAGkD4ABtA+EAdAPjAHkD5AB9A+UAgQPnAIUD6ACKA+kAkQPqAJcD"
    "6wCYA+0AnQPuAKID7wCoA+0AqwPwALAD8QC2A/IAvgPzAMQD9ADIA/UA0QP9ANQD+QDVA/oA2QP7"
    "AOgD/gVhAAAALQAODgAKSwcANEMHADH8AAEHADQU/QAgBwEcBwACHvwAFQcBcQD4ADhCBwAxEwAJ"
    "BXoFewABBV4AAAA1AAQAAgAAABIeCZScAAkUAsCnAAgeFALCba0AAAACBV8AAAAGAAEAAAQLBWEA"
    "AAAFAAIMRAQACQV8BX0AAQVeAAAAfwACAAMAAAA6KrQCsk0swQLEmQAKLMACxEwrsCq2AW0qtgKp"
    "tgLGTCsqtALKtgLNKiu1ArIqA7UCUyqyAXC1AXYrsAAAAAIFXwAAACoACgAABB0AEQQeABMEIAAX"
    "BCEAGAQiAB8EIwAnBCQALAQlADEEJgA4BCcFYQAAAAMAARMACQV+AAYAAQVeAAAAVAAEAAAAAAAh"
    "uALRswLUsgLXCZSaAAcJpwAKsgLUsgLXZbMC2gOzAmuxAAAAAgVfAAAAFgAFAAAEZAAGBGUADgRm"
    "ABwEZwAgBGgFYQAAAAUAAhJGBAAJBX8ABgABBV4AAAB9AAYAAgAAADm4AtE/sgLUCZSZACOyAmuZ"
    "AB2yAt0esgLUZWGzAt2yAuCyAtphswLgHrMC1wmzAtQDswJrHrgC47EAAAACBV8AAAAmAAkAAARr"
    "AAQEbAASBG0AHgRuACgEbwAsBHEAMARyADQEcwA4BHQFYQAAAAYAAfwALAQACQWAAAYAAQVeAAAA"
    "IwACAAAAAAAHuALRswLnsQAAAAEFXwAAAAoAAgAABHcABgR4AAkFgQAGAAEFXgAAAGAABgAAAAAA"
    "K7IC5wmUmQAlsgLquALRsgLnZWGzAuoJswLnsgLtCmGzAu2yAvAKYbMC8LEAAAACBV8AAAAaAAYA"
    "AAR7AAgEfAAWBH0AGgR+ACIEfwAqBIEFYQAAAAMAASoACgMWAAYAAQVeAAAATQAEAAAAAAAcsgLz"
    "CmGzAvOyAvMUAvZ/CZSZAASxuALRuALjsQAAAAIFXwAAABYABQAABIQACASFABQEhgAVBIgAGwSJ"
    "BWEAAAADAAEVAAoC5QLmAAEFXgAAAYIAHwAIAAABDbIC+AmUmgAIHrMC+LEesgL4ZUEgFAL7lJsA"
    "9LIC8Aq4Av03BLIC7Qq4Av03BrIAIbIC8xQC+2kgbbIDABQC+2kgbbIDAxQC+2kgbbIDBhQC+2kg"
    "bbIC4BYEbRQCwm2yAuAWBG0UAwltFAMLcbIC3RYEbRQCwm2yAt0WBG0UAwltFAMLcbIC6hYGbRQC"
    "wm2yAuoWBm0UAwltFAMLcbICUBQDC2kWBG0UAwttsgJQFAMLaRYEbRQDC3GyArgUAwtpFgRtFAML"
    "bbICuBQDC2kWBG0UAwtxugMNAAC2ACseswL4CbMC8wmzAwAJswMDCbMDBgmzAvAJswLtCbMC4Amz"
    "At0JswLqCbMCUAmzArixAAAAAgVfAAAAVgAVAAAEjAAIBI0ADASOAA0EkAATBJEAGwSSACQEkwAt"
    "BJQA3ASqAOAEqwDkBKwA6AStAOwErgDwBK8A9ASwAPgEsQD8BLIBAASzAQQEtAEIBLUBDAS3BWEA"
    "AAAHAAIN/AD+BAAJBYICTwABBV4AAACQAAIAAgAAAE4qtAMQxwAFAbC4AxQqsgJWpgAvsgJZxgAp"
    "KrQA+scAIiq0AOPHABsqtAD9mgAUKrQBF7QCsrICWaYAB7ICWbAquAJMTCqzAlYrswJZK7AAAAAC"
    "BV8AAAAmAAkAAAS6AAcEuwAJBL0ADAS+ADsEwgA/BMQARATFAEgExgBMBMcFYQAAAAQAAgk1AAoC"
    "BAIFAAEFXgAAAXUABAAJAAAA9yqyAxelACsqswMXsgMaAzIBuAMesgMaBDIBuAMesgMkAzIBuAMe"
    "sgMkBDIBuAMeHJwABQOsHLIDGhsyvqEATxwEYLIDGhsyvgVouAFdNgiyAxobsgMaGzIVCLgDJ1Oy"
    "AyQbsgMkGzIVCLgDJ1OyAysbsgMrGzIVCLgDL1OyAzIbsgMyGzIVCLgDNlOyAxobMhwyGQSmADay"
    "AyQbMhwyGQWmACqyAysbMhwvFgaUmgAdsgMyGzIcLh2gABIZBMYADbIDBgphswMGBKyyAxobMhwZ"
    "BFOyAyQbMhwZBVOyAysbMhwWBlCyAzIbMhwdT7IDAwphswMDA6wAAAACBV8AAABeABcAAATkAAcE"
    "5QALBOYAFATnAB0E6AAmBOkALwTrADME7AA1BO4APwTvAE8E8ABeBPIAbQT0AHwE9gCLBPkAwAT+"
    "AMgE/wDKBQEA0wUCANwFAwDlBQQA7QUFAPUFBgVhAAAACAAELwX7AFU+AAkFgwNiAAEFXgAAAcQA"
    "CAAFAAAA6yy2AzmyAz2mAHkqtANDLLYBsbYBt8ADRk4txwAUuwG9WSy2AbG6A0gAALcBwL8rBCy2"
    "AfwstgH/LbYDSS22A0oJuAICNgQVBJkABLErLbYDScADTrYDUCy2Af+4A1ErLbYDScADTrYDUC22"
    "A0rAA1W2A1cstgH8hSy2Af+2A1ixLLYDObIDXKYACiorLLgDX7EqtAGtLLYBsbYBt8ABu04txwAU"
    "uwG9WSy2AbG6A2MAALcBwL8rAyy2AfwstgH/LbYBxgEttgHwuAICmQAEsSsttgHGwAHKtgHfLbYB"
    "8Cy2AfyFLLYB/7YDZLEAAAACBV8AAACqACoAAAUSAAoFFQAPBRYAGQUXAB0FGAAiBRkALgUbADEF"
    "HAA5BR0AQQUbAEYFHgBLBR8ATAUhAE4FIgBUBSMAWAUkAFsFIQBeBSUAYAUmAGYFJwBqBSgAdAUp"
    "AHwFJQB/BSoAgAUsAIoFLwCQBTAAkQUyAKAFMwCkBTQAqQU1ALUFNwC8BTgAxQU5AMgFNwDOBToA"
    "zwU8ANEFPQDbBT4A5AU/AOcFPADqBUAFYQAAABcABvwALgcDRvwAHQH5ADMQ/AAjBwG7GQAKA3MD"
    "dAABBV4AAACEAAIAAgAAAEEDPCq0AQDGAA4qtADtmQAHGwSAPCq0AN3GAA4qtAENmQAHGwWAPCq0"
    "AQPGABUqtADzmgAKKrQA/ZkABxsHgDwbrAAAAAIFXwAAACIACAAABUQAAgVFABAFRgAUBUgAIgVJ"
    "ACYFSwA7BU0APwVPBWEAAAAJAAT8ABQBERQDAAoDagNrAAEFXgAAADcAAQABAAAAFCq0AOeZAA4q"
    "tAEDxgAHBKcABAOsAAAAAgVfAAAABgABAAAFVgVhAAAABQACEkABAAoCTgJPAAEFXgAAA2AADQAI"
    "AAABSCq4A2g8G5oAVyq0AN3HAFAqtAD6xwBJKrQA48cAQiq0AP2aADsqtADqmgAKKrQA+sYALSq0"
    "AQPGABEqtADwmgAKKrQA/ZkAGCq0AO2ZABEqtAEDxgAQKrQA85oACSobuANssCq0ARdNLLQCssYA"
    "KSy0AXbGABIstAF2sgFwuQNwAgCZABMstAJTKrgDcX4quANxnwAOLLYBbSyyAXC1AXYqtAEAwANO"
    "Tiq0AQPHAAcBpwAKKrQBA8ADTjoEKrQA+joFKrQA/TYGLC0ZBCq0AQADuQN1AgAqtAEAA7kDeQIA"
    "GQXGAAcEpwAEAxkFxwAHC6cAChkFuQN8AQAZBccABwunAAoZBbkDfwEAGQXHAAcLpwAKGQW5A4IB"
    "ABkFxwAHC6cAChkFuQOFAQAVBiq0ATi2A4g6BywQB7UCUyoBtQD6KgO1AP0ZB7AAAAACBV8AAABu"
    "ABsAAAVaAAUFagBdBXkAYwV7AGgFfAB9BX8AigWAAI8FgQCVBYUAmQWGAKAFiACoBYoAswWLALwF"
    "jADCBY0AyAWOANEFjwDbBZAA6gWRAPoFkgEKBZMBGgWUATAFjgE1BZYBOwWXAUAFmAFFBZkFYQAA"
    "AZIAE/wAMwEUFAX8ACEHARwPCvwAEgcDTkYHA07/AC4ABwcA3gEHARwHA04HA04HAS0BAAUHARwH"
    "A04HA04BAf8AAAAHBwDeAQcBHAcDTgcDTgcBLQEABgcBHAcDTgcDTgEBAf8ACAAHBwDeAQcBHAcD"
    "TgcDTgcBLQEABgcBHAcDTgcDTgEBAf8ABgAHBwDeAQcBHAcDTgcDTgcBLQEABwcBHAcDTgcDTgEB"
    "AQL/AAgABwcA3gEHARwHA04HA04HAS0BAAcHARwHA04HA04BAQEC/wAGAAcHAN4BBwEcBwNOBwNO"
    "BwEtAQAIBwEcBwNOBwNOAQEBAgL/AAgABwcA3gEHARwHA04HA04HAS0BAAgHARwHA04HA04BAQEC"
    "Av8ABgAHBwDeAQcBHAcDTgcDTgcBLQEACQcBHAcDTgcDTgEBAQICAv8ACAAHBwDeAQcBHAcDTgcD"
    "TgcBLQEACQcBHAcDTgcDTgEBAQICAv8ABgAHBwDeAQcBHAcDTgcDTgcBLQEACgcBHAcDTgcDTgEB"
    "AQICAgIACgNuA28AAQVeAAAH4QAOABUAAAMYKrQBF00bmQAJsgFwpwANKrQBAMADTrYDUE4qtADd"
    "xwAJsgFwpwANKrQA3cADTrYDUDoEKrQBA8cACbIBcKcADSq0AQPAA062A1A6BbIDAAphswMALLYB"
    "bSyyAXC1AXYbmQAKKrQBA6cAByq0AQA6BhkGA7kDdQIANgcZBgO5A3kCADYIAToJAToKAzYLAzYM"
    "EwOMuAOOEwORuAAPuAJhEwOTuAAPuAJhOgkTA5W4A44TA5e4AA+4AmE6DRkNEwOZuAAPuAJhOg4b"
    "mgAfGQ4TA5q4AA8JuAOcLSq0APoqtADqKrQA7bgDoBkEsgFwuQNwAgCaACAZDhMDmrgADwq4A5wZ"
    "BCq0AOMqtAEKKrQBDbgDoBkFsgFwuQNwAgCaAHUZDRMDpLgAD7gCYToPGQ8TA6W4AA8ZBbgDpxkP"
    "EwOruAAPKrQA/ZkACRQDracADyq0APCZAAcKpwAECbgAHRkPEwOvuAAPKrQA85oACiq0AP2ZAAcK"
    "pwAECbgAHSq0AP2ZABIZDxMDsbgADyq0ATi4A7MstgKptgJ5Og8ZDxMDt7gADxkNuAO5OgoZCsYA"
    "EBkKsgFwuQNwAgCZAA67Ab1ZEwO9twHAvxkKEwJpuAAPuAJhVwQ2C7sCB1kZCrcDvzoQGRAstALK"
    "sgPBtgPHGQoTA8q4AA8ODhUHhxUIhw4PuAPMLBkQtQKyLCq4A3G1AlMsLbUD0CwZBbUD0ywZBLUB"
    "dgQ2DCoBtQD6KgG1AOMqA7UA/RuaAAgqBLUA6hkEsgFwuQNwAgCaAAgqBLUBChkFsgFwuQNwAgCa"
    "AAgqBLUA8BkQOhEZCcYAIBkJsgFwuQNwAgCaABMZCRMD1rgAD7gD2KcABToSGRGwOg0VC5kAIxUM"
    "mgAeGQoTA9y4AA+4A9gZChMD3rgAD7gD2KcABToOsgPgmgAXBLMD4LIAIRkNuAAzugPjAAC2ACsB"
    "Og4ZCcYAIBkJsgFwuQNwAgCaABMZCRMD1rgAD7gD2KcABToPGQ6wOhMZCcYAIBkJsgFwuQNwAgCa"
    "ABMZCRMD1rgAD7gD2KcABToUGRO/AAgCdQKAAoMAMQCQAmMCiAAxApQCqgKtADEC3gLpAuwAMQCQ"
    "AmMC8QAAAogCzALxAAADBQMQAxMAMQLxAvMC8QAAAAIFXwAAAcYAcQAABaUABQWmAA8FpwAaBagA"
    "IQWpACcFqwAzBawAOgWtAEAFrgBMBbgAVAW5AFgFugBfBbsAYwW8AHAFvQB6Bb4AhAW/AIcFwACK"
    "BcEAjQXCAJAFxACZBcUAnAXEAKIFxQClBcQAqgXGAK0FxwCzBcgAtgXGALsFyQDABcoAwwXJAMgF"
    "ywDMBcwA0QXOANUFzQDlBcwA6AXSAPUF0wD6BdUA/gXUAQ8F0wESBdkBHwXaASQF2wEnBdoBLAXc"
    "ATkF3gFBBd8BTgXgAVoF3gFdBeUBYgXmAWUF5wFzBegBeAXlAXsF6QGCBeoBhwXrAY4F6gGRBe8B"
    "kgXwAZoF8QGfBfIBpAXxAakF9AG7BfUBxgYCAdIGAwHVBgQB4AYGAewGCAIBBgoCBwYLAg8GDAIU"
    "Bg0CGgYOAiAGDwIjBhACKAYRAi0GEgIyBhkCNgYaAjsGHAJIBh0CTQYfAloGIAJfBiICYwY1AnUG"
    "NwKABjkCgwY4AoUGIgKIBiMCigYkApQGKQKfBioCqgYsAq0GKwKvBi4CtQYvArkGMALJBjMCzAY1"
    "At4GNwLpBjkC7AY4Au4GMwLxBjUDBQY3AxAGOQMTBjgDFQY7BWEAAAKrACH8AA8HARxJBwFx/AAN"
    "BwFxSQcBcfwADgcBcUkHAXH8AB8HAXFDBwEi/wB5AA8HAN4BBwEcBwFxBwFxBwFxBwEiAQEHAXEH"
    "AXEBAQcBcQcBcQAAKf8AOwAQBwDeAQcBHAcBcQcBcQcBcQcBIgEBBwFxBwFxAQEHAXEHAXEHAXEA"
    "AgcBcQcBcf8ACgAQBwDeAQcBHAcBcQcBcQcBcQcBIgEBBwFxBwFxAQEHAXEHAXEHAXEAAgcBcQcB"
    "cf8AAAAQBwDeAQcBHAcBcQcBcQcBcQcBIgEBBwFxBwFxAQEHAXEHAXEHAXEAAwcBcQcBcQT/ABgA"
    "EAcA3gEHARwHAXEHAXEHAXEHASIBAQcBcQcBcQEBBwFxBwFxBwFxAAIHAXEHAXH/AAMAEAcA3gEH"
    "ARwHAXEHAXEHAXEHASIBAQcBcQcBcQEBBwFxBwFxBwFxAAIHAXEHAXH/AAAAEAcA3gEHARwHAXEH"
    "AXEHAXEHASIBAQcBcQcBcQEBBwFxBwFxBwFxAAMHAXEHAXEE+gAY/AApBwFxCvwAdAcCBxER/wAj"
    "ABIHAN4BBwEcBwFxBwFxBwFxBwEiAQEHAXEHAXEBAQcBcQcBcQcBcQcCBwcCBwABBwAxAf8AAgAN"
    "BwDeAQcBHAcBcQcBcQcBcQcBIgEBBwFxBwFxAQEAAQcAMf8AJAAOBwDeAQcBHAcBcQcBcQcBcQcB"
    "IgEBBwFxBwFxAQEHADEAAQcAMQEZ/wAiAA8HAN4BBwEcBwFxBwFxBwFxBwEiAQEHAXEHAXEBAQcA"
    "MQcCBwABBwAxAf8AAgANBwDeAQcBHAcBcQcBcQcBcQcBIgEBBwFxBwFxAQEAAQcAMf8AIQAUBwDe"
    "AQcBHAcBcQcBcQcBcQcBIgEBBwFxBwFxAQEAAAAAAAAHADEAAQcAMQEACgOiA6MAAgVeAAABMgAK"
    "AAUAAABnKhMDpbgADyu4A6cqEwOruAAPLMYACRQDracADB2ZAAcKpwAECbgAHSoTA6+4AA8VBJkA"
    "BwqnAAQJuAAdLMYAKSoTA+S4AA8suQN8AQCNLLkDfwEAjSy5A4IBAI0suQOFAQCNuAPmsQAAAAIF"
    "XwAAADYADQAABkEACwZIABIGSQAcBkoAJQZIACgGSwAvBkwAOQZLADwGTQBABk4ASAZPAGMGTgBm"
    "BlEFYQAAAH0ABv8AHAAFBwFxBwFxBwEtAQEAAgcBcQcBcf8ABwAFBwFxBwFxBwEtAQEAAgcBcQcB"
    "cf8AAAAFBwFxBwFxBwEtAQEAAwcBcQcBcQT/ABIABQcBcQcBcQcBLQEBAAIHAXEHAXH/AAAABQcB"
    "cQcBcQcBLQEBAAMHAXEHAXEELAV3AAAABAABADEACgWEBYUAAQVeAAAAWQAEAAIAAAApKsYAByvH"
    "AA4qK6YABwSnAAQDrCq5AeMBACu5AeMBAJSaAAcEpwAEA6wAAAACBV8AAAAOAAMAAAZUAAgGVQAT"
    "BlcFYQAAAAoABggIQAEAE0ABAAkFhgWHAAEFXgAAA9UABAALAAABzCu2A+rHAASxK7YD6rYAZE0s"
    "uQBtAQAFogAEsSu2A+q2A+9OKhMDmbgAD7gCYToEBDYFFQUsuQBtAQCiAXQsFQW5AHMCADYGFQab"
    "AV8VBi22AIK5AHcBAKEABqcBThkEEwOauAAPFQWFuAOcOgcttgCCFQa5AHgCAMAAhToIGQcTA/K4"
    "AA8ZCLgBzLQB0rgAHRUFK7YD9LkAdwEAogAUK7YD9BUFuQB4AgDAA/enAAQBOgkZBxMD+bgADxkJ"
    "xwAMsgP7tAQBpwALGQm2BAK4BAW4AB0ZCccABwGnAA8ZCbYECAG2BAzABBE6ChkKxwASGQcTBBO4"
    "AA8JuAAdpwCtGQcTBBO4AA8KuAAdGQcTBBW4AA+4BBcZCrYEHbYEILYEJjK0BCu4AB0ZBxMELLgA"
    "D7gEFxkKtgQutgQgtgQmMrQEK7gAHRkHEwQxuAAPGQq2BB22BDO4BDe0BDy4AB0ZBxMEPbgADxkK"
    "tgQdtgQ/uAQ3tAQ8uAAdGQcTBEK4AA8ZCrYELrYEM7gEN7QEPLgAHRkHEwREuAAPGQq2BC62BD+4"
    "BDe0BDy4AB2EBQGn/oenAB1NsgRGmgAWBLMERrIAISy4ADO6BEkAALYAK7EAAwAAAAcBsQAxAAgA"
    "GgGxADEAGwGuAbEAMQACBV8AAAEyAEwAAAZjAAcGZAAIBmYAEAZnABoGaAAbBmoAIwZrACcGbAAq"
    "BmsALwZtAD0GbgBHBm8ATwZwAFoGcQBdBnMAYgZ0AGgGcwBtBnUAfQZ2AIcGdwCNBnYAkAZ5AJ4G"
    "egCvBnsAsgZ8ALoGfQDIBn4AygZ/AM0GfgDQBnwA0waAANwGgQDqBoIA7waDAPQGhAD4BoMA/gaG"
    "AQMGhwEHBoYBCgaIAQ8GiQESBooBFwaLASQGiAEnBowBLAaNAS8GjgE0Bo8BQQaMAUQGkAFJBpEB"
    "TgaTAVQGkgFaBpABXQaUAWIGlQFnBpcBbQaWAXMGlAF2BpgBewaZAYAGmwGGBpoBjAaYAY8GnAGU"
    "Bp0BmQafAZ8GngGlBpwBqAZtAa4GqAGxBqIBsgajAbgGpAG8BqUBywapBWEAAACnAA8I/AASBwBu"
    "/gAWBwBcBwFxAfwAKgH9AFEHAXEHAIVABwP3/wAXAAoHAXEHA+sHAG4HAFwHAXEBAQcBcQcAhQcD"
    "9wACBwFxBwFx/wAHAAoHAXEHA+sHAG4HAFwHAXEBAQcBcQcAhQcD9wADBwFxBwFxBAtLBwQR/AAV"
    "BwQR/wCpAAYHAXEHA+sHAG4HAFwHAXEBAAD/AAUAAgcBcQcD6wAAQgcAMRkACgReBFsAAQVeAAAA"
    "SwACAAEAAAAPEwRKuARMuARSsEu4BFiwAAEAAAAJAAoAMQACBV8AAAAWAAUAAAbRAAMG0gAGBtEA"
    "CgbTAAsG1AVhAAAABgABSgcAMQAKBJMElAABBV4AAABUAAcAAwAAACy4BFwquQRfAgAqugRjAAC2"
    "BGbAAXFNsgRqLCsEvQRuWQMDuARwU7kEdAQAsAAAAAEFXwAAABYABQAABtoADwbbABYG3QAiBt4A"
    "JgbdAAoAEwAUAAIFXgAAAJ4ABgADAAAAT7IEeiq5BH0CAMABcUwrxgAFK7CyBH7HABwTBIKyBIQE"
    "vQSKWQOyBIRTuASMuASRswR+sgR+uARMKrkElQIAtgSYTbIEeiosuQSdAwBXLLAAAAACBV8AAAAu"
    "AAsAAAbiAA0G4wARBuQAEwbmABkG5wApBugALAbnADIG6wA1BuwAQgbtAE0G7gVhAAAACQAC/AAT"
    "BwFxHgV3AAAABAABADEACgOQABQAAgVeAAAAywAGAAMAAABtsgSeKrkEfQIAwAFxTCvGAAUrsLIE"
    "occAHBMEpLIEhAS9BIpZA7IEhFO4BIy4BJGzBKGyBKG4BEwquQSVAgC2BJhNLMYADyyyAXC5A3AC"
    "AJkAEbsBvVkqugSmAAC3AcC/sgSeKiy5BJ0DAFcssAAAAAIFXwAAADYADQAABvIADQbzABEG9AAT"
    "BvYAGQb3ACkG+AAsBvcAMgb7ADUG/ABCBv0AUgb+AGAHAQBrBwIFYQAAABAABPwAEwcBcR78AB8H"
    "AXENBXcAAAAEAAEAMQAKAmMCZAACBV4AAABfAAYAAgAAAC6yBKfHACITBKqyBIQFvQSKWQOyBIRT"
    "WQSyBIRTuASMuASRswSnsgSnKiu2BKywAAAAAgVfAAAAFgAFAAAHBwAGBwgAHAcJAB8HCAAlBwwF"
    "YQAAAAMAASUFdwAAAAQAAQAxAAoDuwO8AAIFXgAAAGYABgADAAAANbIErscAKBMEqrIEhAa9BIpZ"
    "A7IEhFNZBLIEhFNZBbIEhFO4BIy4BJGzBK6yBK4qKyy2BLGwAAAAAgVfAAAAFgAFAAAHEQAGBxIA"
    "IgcTACUHEgArBxcFYQAAAAMAASsFdwAAAAQAAQAxAAoDngOfAAIFXgAAAGYABgAEAAAANbIEs8cA"
    "KBMEqrIEhAa9BIpZA7IEhFNZBLIEhFNZBbIEtlO4BIy4BJGzBLOyBLMqKyC2BLqwAAAAAgVfAAAA"
    "FgAFAAAHHQAGBx4AIgcfACUHHgArByMFYQAAAAMAASsFdwAAAAQAAQAxAAoD2gPbAAIFXgAAAGAA"
    "BQACAAAAK7IEvMcAHxMEqgW9BIpZA7IEhFNZBLIEhFO4BL+4BJGzBLyyBLwqK7YEw7EAAAACBV8A"
    "AAAaAAYAAAcpAAYHKgAZBysAHAcqACIHLgAqBy8FYQAAAAMAASIFdwAAAAQAAQAxAAoDqQOqAAIF"
    "XgAAAGcABQADAAAAMrIExccAJRMEqga9BIpZA7IEhFNZBLIEhFNZBbIEhFO4BL+4BJGzBMWyBMUq"
    "Kyy2BMixAAAAAgVfAAAAGgAGAAAHMwAGBzQAHwc1ACIHNAAoBzgAMQc5BWEAAAADAAEoBXcAAAAE"
    "AAEAMQAKAB8AIAACBV4AAABnAAUABAAAADKyBMrHACUTBKoGvQSKWQOyBIRTWQSyBIRTWQWyBLZT"
    "uAS/uASRswTKsgTKKisgtgTNsQAAAAIFXwAAABoABgAABz0ABgc+AB8HPwAiBz4AKAdCADEHQwVh"
    "AAAAAwABKAV3AAAABAABADEACgKJAooAAgVeAAAAbgAGAAUAAAA5sgTPxwArEwSqB70EilkDsgSE"
    "U1kEsgSEU1kFsgSEU1kGsgS2U7gEv7gEkbMEz7IEzyorLCG2BNKxAAAAAgVfAAAAGgAGAAAHSAAG"
    "B0kAJQdKACgHSQAuB04AOAdQBWEAAAADAAEuBXcAAAAEAAEAMQAKApcCmAACBV4AAAB2AAgABwAA"
    "AEGyBNTHADETBKoIvQSKWQOyBIRTWQSyBIRTWQWyBIRTWQayBLZTWQeyBLZTuAS/uASRswTUsgTU"
    "KissIRYFtgTXsQAAAAIFXwAAABoABgAAB1UABgdWACsHVwAuB1YANAdbAEAHXQVhAAAAAwABNAV3"
    "AAAABAABADEACgO1A7YAAgVeAAAAZwAFAAQAAAAysgTZxwAlEwSqBr0EilkDsgSEU1kEsgSEU1kF"
    "sgTcU7gEv7gEkbME2bIE2SorKLYE4LEAAAACBV8AAAAaAAYAAAdhAAYHYgAfB2MAIgdiACgHZgAx"
    "B2cFYQAAAAMAASgFdwAAAAQAAQAxAAoD6APpAAIFXgAAAUMABgANAAAAqbIE4scAJRMEqga9BIpZ"
    "A7IEhFNZBLIEhFNZBbIE5VO4BL+4BJGzBOK4BOk6ChkKsgTluQTsAgA6CxkLsgTcCSi5BPAGABkL"
    "sgTcFAT0GAS5BPAGABkLsgTcFAT2GAa5BPAGABkLsgTcFAT4GAi5BPAGALIE4iorGQu2BMgZCsYA"
    "KhkKuQT6AQCnACA6CxkKxgAWGQq5BPoBAKcADDoMGQsZDLYE/RkLv7EAAgAtAHwAiwAxAJIAmQCc"
    "ADEAAgVfAAAAOgAOAAAHbAAGB20AHwduACIHbQAoB3EALQdyADkHcwBFB3QAVAd1AGMHdgByB3cA"
    "fAd4AIsHcQCoB3kFYQAAADgABSj/AGIABwcBcQcBcQMDAwMHBE0AAQcAMf8AEAAIBwFxBwFxAwMD"
    "AwcETQcAMQABBwAxCPkAAgV3AAAABAABADEACgPOA88AAgVeAAABbQAGABEAAADHsgUBxwAlEwSq"
    "Br0EilkDsgSEU1kEsgSEU1kFsgUEU7gEv7gEkbMFAbgE6ToOGQ6yBQS5BOwCADoPGQ+yBNwJKLkE"
    "8AYAGQ+yBNwUBPQYBLkE8AYAGQ+yBNwUBPYYBrkE8AYAGQ+yBNwUBPgYCLkE8AYAGQ+yBNwUBQcY"
    "CrkE8AYAGQ+yBNwUBQkYDLkE8AYAsgUBKisZD7YEyBkOxgAqGQ65BPoBAKcAIDoPGQ7GABYZDrkE"
    "+gEApwAMOhAZDxkQtgT9GQ+/sQACAC0AmgCpADEAsAC3ALoAMQACBV8AAABCABAAAAd+AAYHfwAf"
    "B4AAIgd/ACgHgwAtB4QAOQeFAEUHhgBUB4cAYweIAHIHiQCBB4oAkAeLAJoHjQCpB4MAxgeOBWEA"
    "AAA8AAUo/wCAAAkHAXEHAXEDAwMDAwMHBE0AAQcAMf8AEAAKBwFxBwFxAwMDAwMDBwRNBwAxAAEH"
    "ADEI+QACBXcAAAAEAAEAMQAKABcAGAACBV4AAABfAAYAAgAAAC6yBQvHACITBKqyBLYFvQSKWQOy"
    "BIRTWQSyBIRTuASMuASRswULsgULKiu2BQ6tAAAAAgVfAAAAFgAFAAAHkgAGB5MAHAeUAB8HkwAl"
    "B5cFYQAAAAMAASUFdwAAAAQAAQAxEAoFiAWJAAEFXgAAACYAAwABAAAADrsBvVkqugUQAAC3AcCw"
    "AAAAAQVfAAAABgABAAAG2xAKBYoC0AABBV4AAAAlAAEAAQAAAAUquAURsQAAAAEFXwAAAA4AAwAA"
    "AtMAAQLUAAQC0xAKBYsFjAABBV4AAAAmAAUAAQAAAA67AhhZEBATBRQEtwUVsAAAAAEFXwAAAAYA"
    "AQAAAp8QCgWNBY4AAQVeAAAANQAHAAEAAAAVKrIFGLIFGLIFHrIFHgS4BSS2BSqwAAAAAQVfAAAA"
    "DgADAAACOgAOAjwAEQI6AAgFjwAGAAEFXgAAAQAABAAAAAAAuLsFLlm3BTC4BTGzAYCyACETBTe2"
    "ACu7BTlZtwU7swIUBREAgMUFPAKzAxoFEQCAxQU8ArMDJAURAIDFBT0CswMrBREAgMUFPgKzAzK4"
    "BT+zBGoHvQSKWQOyBNxTWQSyBNxTWQWyBNxTWQayBNxTuAVDswTlEAa9BIpZA7IE3FNZBLIE3FNZ"
    "BbIE3FNZBrIE3FNZB7IE3FNZCLIE3FO4BUOzBQS7BUdZtwVJswR6uwVHWbcFSbMEnrEAAAABBV8A"
    "AAA2AA0AAABDAAcARAANAE8AFgJgACAE3AArBN0ANgTeAEEE3wBMBrQAUga1AHQGuACjBrwArQa+"
    "AAMFkAAAAAIFkQWSAAAAkAAVBcgAAQWTBcgAAQWVBcgAAQWXBc4AAwWZBZoFnQXIAAEFngXIAAEF"
    "oAXIAAEFogXOAAMFmQWkBacFyAABBagFzgADBaoFqwWqBcgAAQWuBcgAAQWwBcgAAQWyBcgAAQW0"
    "BcgAAQW2BcgAAQW4BcgAAQW6BcgAAQW8Bc4AAwW+Bb8FwgXIAAEFxAXIAAEFxgXVAAAAcgAOAGUA"
    "XAXWAAkAfABJBdcAGQERAHwF2AAZALEBHAXZABgBlAXaBdwAGQGyBd0F3wAYAjEBKAXgBgkDPgXd"
    "BeFAGANGAN4F4gAYA+sF4wXlABkEbgR1BeYGCQXnBIUF6QYJBeoEhQXsBgkF7QXvBfEAGQ=="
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
    for the shipped 26.4 GpuFormat ordinal order (verified against
    the client jar; classes264 only ever runs on 26.4), keeping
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

    # amethystFixMsl(String) -> String, straight-line replaceAll.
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
                    patch_premain(data)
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
            if info.filename == PIXEL_FORMAT_CLASS:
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
        "wait, perf frame counting, useResource read declaration "
        "on sampled binds, three submits in flight)"
    )


if __name__ == "__main__":
    main()
