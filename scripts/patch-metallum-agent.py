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
# 26.4 client jar and the patched classes264 set).
HELPER_B64 = (
    "yv66vgAAAEUGvAoAAgADBwAEDAAFAAYBABBqYXZhL2xhbmcvT2JqZWN0AQAGPGluaXQ+AQADKClW"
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
    "UGFzc0Rlc2NyaXB0b3I7KVYKABAAsQwAsgCvAQALZGlhZ1Bhc3NMb2cJALQAtQcAtgwAtwC4AQBK"
    "Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxDb21tYW5kRW5jb2RlciRNZXRh"
    "bFJlbmRlclBhc3NIYW5kbGUBAApkZXNjcmlwdG9yAQA6TGNvbS9tb2phbmcvcmVuZGVycGVhcmwv"
    "YXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yOwkAtAC6DABZALsBADZMY29tL21vamFu"
    "Zy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvUmVuZGVyUGFzc0xheW91dDsJALQAvQwAvgC/AQAT"
    "Y3VycmVudFN1YnBhc3NJbmRleAEAAUkJALQAwQwAwgDDAQAQY2xlYXJlZENvbG9yTWFzawEAAUoJ"
    "ALQAxQwAxgDHAQAMZGVwdGhDbGVhcmVkAQABWgkAtADJDADKAMcBAAhoYXNDbGVhcgsATwDMDADN"
    "AM4BAAhpdGVyYXRvcgEAFigpTGphdmEvdXRpbC9JdGVyYXRvcjsLANAA0QcA0gwA0wBTAQASamF2"
    "YS91dGlsL0l0ZXJhdG9yAQAHaGFzTmV4dAsA0ADVDADWANcBAARuZXh0AQAUKClMamF2YS9sYW5n"
    "L09iamVjdDsKAHwA2QwA2gDbAQAKY2xlYXJWYWx1ZQEAUigpTGNvbS9tb2phbmcvcmVuZGVycGVh"
    "cmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yJEF0dGFjaG1lbnQkQ2xlYXJWYWx1"
    "ZTsJALQA3QwA3gDfAQAIZGVsZWdhdGUBADJMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5k"
    "ZXIvTWV0YWxSZW5kZXJQYXNzOwkA4QDiBwDjDADkAOUBADBjb20vbWV0YWxsdW0vY2xpZW50L21l"
    "dGFsL3JlbmRlci9NZXRhbFJlbmRlclBhc3MBABJzZWNvbmRDb2xvclRleHR1cmUBADRMY29tL21v"
    "amFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1VGV4dHVyZVZpZXc7CQDhAOcMAOgA6QEA"
    "C2NsZWFyQ29sb3IyAQAUTG9yZy9qb21sL1ZlY3RvcjRmYzsJAOEA6wwA7ADHAQASYW1ldGh5c3RD"
    "b2xvdXJsZXNzCQDhAO4MAO8AxwEACWNvbG9yTG9hZAkA4QDxDADyAMcBAApjb2xvclN0b3JlCQDh"
    "APQMAPUAxwEACWRlcHRoTG9hZAkA4QD3DAD4AMcBAApkZXB0aFN0b3JlCgAQAPoMAPsA/AEAEmFw"
    "cGx5UGVuZGluZ0NsZWFycwEANShMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0"
    "YWxSZW5kZXJQYXNzOylWCQDhAP4MAP8A6QEACmNsZWFyQ29sb3IJAOEBAQwBAgDHAQARY2xlYXJE"
    "ZXB0aEVuYWJsZWQJAOEBBAwBBQDlAQAMY29sb3JUZXh0dXJlCQDhAQcMAQgA5QEADGRlcHRoVGV4"
    "dHVyZQoAEAEKDAELAQwBAA5lZmZlY3RpdmVTdG9yZQEAgChMY29tL21vamFuZy9yZW5kZXJwZWFy"
    "bC9hcGkvcGlwZWxpbmUvUmVuZGVyUGFzc0xheW91dDtJSUxjb20vbW9qYW5nL3JlbmRlcnBlYXJs"
    "L2FwaS9jb21tYW5kcy9SZW5kZXJQYXNzRGVzY3JpcHRvciRBdHRhY2htZW50OylaCQDhAQ4MAQ8A"
    "xwEACnNlY29uZExvYWQJAOEBEQwBEgDHAQALc2Vjb25kU3RvcmUKARQBFQcBFgwBFwEYAQBOY29t"
    "L21vamFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0b3IkQXR0"
    "YWNobWVudCRDbGVhclZhbHVlAQAFY29sb3IBABYoKUxvcmcvam9tbC9WZWN0b3I0ZmM7CwBuAFAJ"
    "AOEBGwwBHAEdAQAOY29tbWFuZEVuY29kZXIBADZMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9y"
    "ZW5kZXIvTWV0YWxDb21tYW5kRW5jb2RlcjsJAR8BIAcBIQwBIgEjAQA0Y29tL21ldGFsbHVtL2Ns"
    "aWVudC9tZXRhbC9yZW5kZXIvTWV0YWxDb21tYW5kRW5jb2RlcgEAEnBlbmRpbmdDb2xvckNsZWFy"
    "cwEAD0xqYXZhL3V0aWwvTWFwOwsBJQEmBwEnDAEoASkBADJjb20vbW9qYW5nL3JlbmRlcnBlYXJs"
    "L2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlVmlldwEAB3RleHR1cmUBADIoKUxjb20vbW9qYW5nL3Jl"
    "bmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlOwsBKwEsBwEtDAEuAS8BAA1qYXZhL3V0"
    "aWwvTWFwAQAGcmVtb3ZlAQAmKExqYXZhL2xhbmcvT2JqZWN0OylMamF2YS9sYW5nL09iamVjdDsH"
    "ATEBABJvcmcvam9tbC9WZWN0b3I0ZmMJAR8BMwwBNAEjAQAScGVuZGluZ0RlcHRoQ2xlYXJzBwE2"
    "AQAQamF2YS9sYW5nL0RvdWJsZQoBNQE4DAE5AToBAAtkb3VibGVWYWx1ZQEAAygpRAkA4QE8DAE9"
    "AT4BAA9jbGVhckRlcHRoVmFsdWUBAAFECQFAAUEHAUIMAUMBRAEANWNvbS9tZXRhbGx1bS9jbGll"
    "bnQvbWV0YWwvcmVuZGVyL01ldGFsVHJhbnNpZW50TWVtb3J5AQARY3B1QmxvY2tBbGxvY2F0b3IB"
    "AD1MY29tL21vamFuZy9yZW5kZXJwZWFybC9iYWNrZW5kL3V0aWwvVHJhbnNpZW50QmxvY2tBbGxv"
    "Y2F0b3I7CgFGAUcHAUgMAUkBSgEAO2NvbS9tb2phbmcvcmVuZGVycGVhcmwvYmFja2VuZC91dGls"
    "L1RyYW5zaWVudEJsb2NrQWxsb2NhdG9yAQAGcm90YXRlAQAWKClMamF2YS9sYW5nL1J1bm5hYmxl"
    "OwkBQAFMDAFNAUQBABFncHVCbG9ja0FsbG9jYXRvcgkBQAFPDAFQAR0BAAdlbmNvZGVyCQEfAVIM"
    "AVMBVAEADGRlc3Ryb3lRdWV1ZQEAOExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9N"
    "ZXRhbERlc3RydWN0aW9uUXVldWU7CgFWAVcHAVgMAIABWQEANmNvbS9tZXRhbGx1bS9jbGllbnQv"
    "bWV0YWwvcmVuZGVyL01ldGFsRGVzdHJ1Y3Rpb25RdWV1ZQEAFyhMamF2YS9sYW5nL1J1bm5hYmxl"
    "OylWCgFbAVwHAV0MAV4BXwEADmphdmEvbGFuZy9NYXRoAQADbWluAQAFKElJKUkKAVsBYQwBYgFf"
    "AQADbWF4CAFkAQALbmV4dFN1YnBhc3MKABABZgwBZwFoAQAMZGlhZ0JvdW5kYXJ5AQBhKExqYXZh"
    "L2xhbmcvU3RyaW5nO0xjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbW1h"
    "bmRFbmNvZGVyJE1ldGFsUmVuZGVyUGFzc0hhbmRsZTspVgoAEAFqDAFrAPwBABdtYXRlcmlhbGl6"
    "ZVBlbmRpbmdDbGVhcgkAEAFtDAFuAMcBABZleHRyYUF0dGFjaG1lbnRzTG9nZ2VkEgACAXAMACkB"
    "cQEAFShJKUxqYXZhL2xhbmcvU3RyaW5nOwoBFAFzDAF0AXUBAAVkZXB0aAEAAygpRgoBHwF3DAF4"
    "AAYBAAplbmRFbmNvZGVyCQF6AXsHAXwMAX0BfgEAH2phdmEvbGFuZy9mb3JlaWduL01lbW9yeVNl"
    "Z21lbnQBAAROVUxMAQAhTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7CQEfAYAMAYEB"
    "fgEAHWFtZXRoeXN0U2Vjb25kQ29sb3JBdHRhY2htZW50CgDhAYMMAYQABgEAFmludmFsaWRhdGVF"
    "bmNvZGVyU3RhdGUKAOEBhgwBhwGIAQALYmluZFRleHR1cmUBAHkoTGphdmEvbGFuZy9TdHJpbmc7"
    "TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVRleHR1cmVWaWV3O0xjb20v"
    "bW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVTYW1wbGVyOylWCQAQAYoMAYsBIwEA"
    "DklOUFVUX1NBTVBMRVJTCQDhAY0MAY4BjwEABmRldmljZQEALkxjb20vbWV0YWxsdW0vY2xpZW50"
    "L21ldGFsL3JlbmRlci9NZXRhbERldmljZTsSAAMBkQwBkgGTAQAFYXBwbHkBAB8oKUxqYXZhL3V0"
    "aWwvZnVuY3Rpb24vRnVuY3Rpb247CwErAZUMAZYBlwEAD2NvbXB1dGVJZkFic2VudAEAQyhMamF2"
    "YS9sYW5nL09iamVjdDtMamF2YS91dGlsL2Z1bmN0aW9uL0Z1bmN0aW9uOylMamF2YS9sYW5nL09i"
    "amVjdDsHAZkBAC5jb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVTYW1wbGVy"
    "CwGbAMwHAZwBABRqYXZhL3V0aWwvQ29sbGVjdGlvbgcBngEAM2NvbS9tb2phbmcvcmVuZGVycGVh"
    "cmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3MkRHJhdwoBnQGgDAGhAaIBABd1bmlmb3JtVXBsb2Fk"
    "ZXJDb25zdW1lcgEAISgpTGphdmEvdXRpbC9mdW5jdGlvbi9CaUNvbnN1bWVyOwsBpAGlBwGmDAGn"
    "AagBAB1qYXZhL3V0aWwvZnVuY3Rpb24vQmlDb25zdW1lcgEABmFjY2VwdAEAJyhMamF2YS9sYW5n"
    "L09iamVjdDtMamF2YS9sYW5nL09iamVjdDspVgoBnQGqDAGrAHIBAAppbmRleENvdW50CgGdAa0M"
    "Aa4AcgEACmZpcnN0SW5kZXgKAZ0BsAwBsQByAQAKYmFzZVZlcnRleAoA4QGzDAG0AbUBAAtkcmF3"
    "SW5kZXhlZAEACChJSUlJSSlWCQDhAbcMAbgBuQEACHVuaWZvcm1zAQATTGphdmEvdXRpbC9IYXNo"
    "TWFwOwoBuwG8BwG9DAG+Ab8BAExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRh"
    "bENvbXBpbGVkUmVuZGVyUGlwZWxpbmUkUmVzb3VyY2VCaW5kaW5nAQAEbmFtZQEAFCgpTGphdmEv"
    "bGFuZy9TdHJpbmc7CgHBAcIHAcMMAHoBLwEAEWphdmEvdXRpbC9IYXNoTWFwBwHFAQAxY29tL21v"
    "amFuZy9yZW5kZXJwZWFybC9hcGkvYnVmZmVycy9HcHVCdWZmZXJTbGljZQcBxwEAH2phdmEvbGFu"
    "Zy9JbGxlZ2FsU3RhdGVFeGNlcHRpb24SAAQAOgoBxgBBCgG7AcsMAcwBzQEAEXRleGVsQnVmZmVy"
    "Rm9ybWF0AQAoKClMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvR3B1Rm9ybWF0OxIABQA6CgHE"
    "AdAMAdEB0gEABmJ1ZmZlcgEAMCgpTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2J1ZmZlcnMv"
    "R3B1QnVmZmVyOwcB1AEAL2NvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsR3B1"
    "QnVmZmVyCgHWAdcHAdgMAdkB2gEAM2NvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210"
    "bC9NVExQaXhlbEZvcm1hdAEABGZyb20BAF0oTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL0dw"
    "dUZvcm1hdDspTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExQaXhlbEZv"
    "cm1hdDsJAdYB3AwB3QDDAQAFdmFsdWUKAIUB3wwB4AByAQAJYmxvY2tTaXplCgHEAeIMAeMB5AEA"
    "Bmxlbmd0aAEAAygpShIABgHmDAApAecBADkoTGphdmEvbGFuZy9TdHJpbmc7SkxqYXZhL2xhbmcv"
    "U3RyaW5nOylMamF2YS9sYW5nL1N0cmluZzsKAdMB6QwB6gHrAQAMbmF0aXZlSGFuZGxlAQAjKClM"
    "amF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDsLAXoB7QwB7gHkAQAHYWRkcmVzcwkAEAHw"
    "DAHxAfIBAA9mYXN0VGV4ZWxCdWZmZXIBADFMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5k"
    "ZXIvTWV0YWxHcHVCdWZmZXI7CQAQAfQMAfUAwwEAD2Zhc3RUZXhlbEhhbmRsZQkAEAH3DAH4AMMB"
    "ABRmYXN0VGV4ZWxQaXhlbEZvcm1hdAoBxAH6DAH7AeQBAAZvZmZzZXQJABAB/QwB/gDDAQAPZmFz"
    "dFRleGVsT2Zmc2V0CQAQAgAMAgEAwwEADmZhc3RUZXhlbENvdW50CQAQAgMMAgQBfgEADWZhc3RU"
    "ZXhlbFZpZXcKAbsCBgwCBwByAQAMYmluZGluZ0luZGV4CgG7AgkMAgoAcgEACXN0YWdlTWFzawoA"
    "EAIMDAINAg4BAA1kZXNjVW5jaGFuZ2VkAQBpKExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3Jl"
    "bmRlci9tdGwvTVRMUmVuZGVyQ29tbWFuZEVuY29kZXI7SUlJTGphdmEvbGFuZy9PYmplY3Q7TGph"
    "dmEvbGFuZy9PYmplY3Q7SilaCgIQAhEHAhIMAhMCFAEAPGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0"
    "YWwvcmVuZGVyL210bC9NVExSZW5kZXJDb21tYW5kRW5jb2RlcgEACnNldFRleHR1cmUBACYoTGph"
    "dmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7SkkpVgoCFgIXBwIYDAA3AhkBAA5qYXZhL2xh"
    "bmcvTG9uZwEAEyhKKUxqYXZhL2xhbmcvTG9uZzsLAE8CGwwAVgIcAQBaKExqYXZhL2xhbmcvT2Jq"
    "ZWN0O0xqYXZhL2xhbmcvT2JqZWN0O0xqYXZhL2xhbmcvT2JqZWN0O0xqYXZhL2xhbmcvT2JqZWN0"
    "OylMamF2YS91dGlsL0xpc3Q7CQAQAh4MAh8BIwEAC1RFWEVMX1ZJRVdTEgAHAZEHAiIBABdqYXZh"
    "L3V0aWwvTGlua2VkSGFzaE1hcAoCIQHCCgAIAiUMAiYCJwEAI21ldGFsbHVtX2NyZWF0ZV9idWZm"
    "ZXJfdGV4dHVyZV92aWV3AQBJKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0pKSkpK"
    "KUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwoCIQIpDAIqAisBAANwdXQBADgoTGph"
    "dmEvbGFuZy9PYmplY3Q7TGphdmEvbGFuZy9PYmplY3Q7KUxqYXZhL2xhbmcvT2JqZWN0OwkAEAIt"
    "DAIuAL8BAA50ZXhlbFZpZXdDb3VudAoAEAIwDAIxAPwBAA9ldmljdFRleGVsVmlld3MSAAgAOgsB"
    "KwI0DAI1AjYBAAhlbnRyeVNldAEAESgpTGphdmEvdXRpbC9TZXQ7CwI4AMwHAjkBAA1qYXZhL3V0"
    "aWwvU2V0BwI7AQATamF2YS91dGlsL01hcCRFbnRyeQsCOgI9DAI+ANcBAAhnZXRWYWx1ZQoCIQI0"
    "CwDQAkEMAS4ABhIACQJDDAJEAkUBAANydW4BADcoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNl"
    "Z21lbnQ7KUxqYXZhL2xhbmcvUnVubmFibGU7CgEfAkcMAkgBWQEAD3F1ZXVlRm9yRGVzdHJveQoC"
    "IQBQCQAQAksMAkwAxwEAEnN0ZW5jaWxDbGVhckxvZ2dlZAgCTgEAV1tBbWV0aHlzdF0gTWV0YWwg"
    "Y2xlYXJTdGVuY2lsVGV4dHVyZSBpZ25vcmVkIChubyBzdGVuY2lsIGNsZWFyIGluIG1ldGFsbHVt"
    "IG5hdGl2ZSBwYXRoKQkAEAJQDAJRAMcBAA52aWV3cG9ydExvZ2dlZBIACgJTDAApAlQBABgoSUlJ"
    "SSlMamF2YS9sYW5nL1N0cmluZzsKABACVgwCVwJYAQAKZW5jb2RlckZvcgEAcihMY29tL21ldGFs"
    "bHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNzOylMY29tL21ldGFsbHVtL2Ns"
    "aWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlckNvbW1hbmRFbmNvZGVyOwgCWgEACWNsb3Nl"
    "UGFzcwkAEAJcDAJdAMMBAA9wZXJmQ2xlYXJQYXNzZXMJAR8CXwwCYAC/AQARYW1ldGh5c3RTdG9y"
    "ZU1hc2sJABACYgwCYwDfAQAIZmFzdFBhc3MJABACZQwCZgJnAQALZmFzdEVuY29kZXIBAD5MY29t"
    "L21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlckNvbW1hbmRFbmNvZGVy"
    "OwkAEAJpDAJqAX4BAAlzeW5jRXZlbnQIAY4KABACbQwCbgJvAQAJbXNnU2VuZElkAQBlKExqYXZh"
    "L2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdt"
    "ZW50OylMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDsIAnEBAAhuZXdFdmVudAgCcwEA"
    "IE1UTERldmljZSBuZXdFdmVudCByZXR1cm5lZCBudWxsCAJ1AQAGcmV0YWluCQAQAncMAngAxwEA"
    "DXN1Ym1pdFdhc1JlYWwJABACegwCewDHAQAPc3luY0V2ZW50RmFpbGVkCQEfAn0MAn4CfwEADWNv"
    "bW1hbmRCdWZmZXIBADdMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTENv"
    "bW1hbmRCdWZmZXI7CQAQAoEMAoICgwEAEmxhc3RTaWduYWxlZEJ1ZmZlcgEAEkxqYXZhL2xhbmcv"
    "T2JqZWN0OwoChQKGBwKHDAKIAesBADVjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9t"
    "dGwvTVRMQ29tbWFuZEJ1ZmZlcgEABmhhbmRsZQkAEAKKDAKLAMMBAA5zeW5jRXZlbnRWYWx1ZQgC"
    "jQEAGGVuY29kZVNpZ25hbEV2ZW50OnZhbHVlOgoAEAKPDAKQApEBAA9lbnN1cmVTeW5jRXZlbnQB"
    "AEQoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9N"
    "ZW1vcnlTZWdtZW50OwoAEAKTDAKUApUBABFtc2dTZW5kVm9pZElkTG9uZwEAZyhMamF2YS9sYW5n"
    "L2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtM"
    "amF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtKKVYJABAClwwCmADDAQAQcGVuZGluZ1dh"
    "aXRWYWx1ZRIACwA6CgBJApsMApwCnQEABWxhYmVsAQAfKClMamF2YS91dGlsL2Z1bmN0aW9uL1N1"
    "cHBsaWVyOwsCnwKgBwKhDAB6ANcBABtqYXZhL3V0aWwvZnVuY3Rpb24vU3VwcGxpZXIHAqMBADRj"
    "b20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbEdwdVRleHR1cmVWaWV3CgKiAekJ"
    "ABACpgwCpwDDAQALZGlhZ1NreUFkZHIIAqkBAANza3kJABACqwwCrADDAQATZGlhZ0Nsb3Vkc0Nv"
    "bG9yQWRkcggCrgEAC2Nsb3Vkc0NvbG9yCQAQArAMArEAwwEAE2RpYWdDbG91ZHNEZXB0aEFkZHII"
    "ArMBAAtjbG91ZHNEZXB0aAgCtQEAA1NreQoANAK3DAK4AIEBAAZlcXVhbHMIAroBAAZDbG91ZHMJ"
    "ABACvAwCvQDHAQAJZGlhZ0FybWVkEgAMADoKABACwAwCwQLCAQAIZGlhZ0FkZHIBADcoTGNvbS9t"
    "b2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVRleHR1cmVWaWV3OylKCQAQAsQMAsUA"
    "wwEAB2RpYWdTZXEKAhYCxwwCyALJAQALdG9IZXhTdHJpbmcBABUoSilMamF2YS9sYW5nL1N0cmlu"
    "ZzsSAA0CywwAKQLMAQBLKEpMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL1N0cmluZztMamF2"
    "YS9sYW5nL1N0cmluZzspTGphdmEvbGFuZy9TdHJpbmc7CgAQAs4MAs8C0AEACWRpYWdMYWJlbAEA"
    "TihMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0"
    "b3I7KUxqYXZhL2xhbmcvU3RyaW5nOwoAEALSDALTAtQBAAlkaWFnVHJhY2sBAE8oTGphdmEvbGFu"
    "Zy9TdHJpbmc7TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NE"
    "ZXNjcmlwdG9yOylWCQAQAtYMAtcAwwEADmRpYWdQYXNzQnVkZ2V0BwLZAQAXamF2YS9sYW5nL1N0"
    "cmluZ0J1aWxkZXIKAtgAAwgC3AEAFFtBbWV0aHlzdF0gRElBRyBzZXE9CgLYAt4MAt8C4AEABmFw"
    "cGVuZAEALShMamF2YS9sYW5nL1N0cmluZzspTGphdmEvbGFuZy9TdHJpbmdCdWlsZGVyOwoC2ALi"
    "DALfAuMBABwoSilMamF2YS9sYW5nL1N0cmluZ0J1aWxkZXI7CALlAQAMIHBhc3MgbGFiZWw9CALn"
    "AQAIIGxheW91dD0KAFwBvAgC6gEAAS8KAtgC7AwC3wLtAQAcKEkpTGphdmEvbGFuZy9TdHJpbmdC"
    "dWlsZGVyOwgC7wEABCBjYj0KAR8C8QwCfgLyAQA5KClMY29tL21ldGFsbHVtL2NsaWVudC9tZXRh"
    "bC9yZW5kZXIvbXRsL01UTENvbW1hbmRCdWZmZXI7CgAiAvQMAvUC9gEAEGlkZW50aXR5SGFzaENv"
    "ZGUBABUoTGphdmEvbGFuZy9PYmplY3Q7KUkIAvgBAAkgb3BlbkVuYz0JAR8C+gwC+wL8AQAOY3Vy"
    "cmVudEVuY29kZXIBADhMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTENv"
    "bW1hbmRFbmNvZGVyOwgC/gEABG5vbmUKAAIDAAwDAQMCAQAIZ2V0Q2xhc3MBABMoKUxqYXZhL2xh"
    "bmcvQ2xhc3M7CgMEAwUHAwYMAwcBvwEAD2phdmEvbGFuZy9DbGFzcwEADWdldFNpbXBsZU5hbWUS"
    "AA4DCQwAKQMKAQAnKExqYXZhL2xhbmcvU3RyaW5nO0kpTGphdmEvbGFuZy9TdHJpbmc7Bf//////"
    "////CwF6Aw4MAw8DEAEACW9mQWRkcmVzcwEAJChKKUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlT"
    "ZWdtZW50OwgDEgEAEmhhemFyZFRyYWNraW5nTW9kZQgDFAEABCBhdHQIAxYBAAdbdGV4PTB4CAMY"
    "AQAJIHRyYWNrZWQ9CgAQAxoMAxsCyQEAC2RpYWdUcmFja2VkCAMdAQAIIGhhemFyZD0IAx8BAAYg"
    "bG9hZD0KAtgDIQwC3wMiAQAcKFopTGphdmEvbGFuZy9TdHJpbmdCdWlsZGVyOwgDJAEAByBzdG9y"
    "ZT0IAyYBAAcgY2xlYXI9CAMoAQAMIGNsZWFyQ29sb3I9CwEwAyoMAysBdQEAAXgLATADLQwDLgF1"
    "AQABeQsBMAMwDAMxAXUBAAF6CwEwAzMMAzQBdQEAAXcSAA8DNgwAKQM3AQAYKEZGRkYpTGphdmEv"
    "bGFuZy9TdHJpbmc7CAM5AQAMIGNsZWFyRGVwdGg9CgLYAzsMAt8DPAEAHChGKUxqYXZhL2xhbmcv"
    "U3RyaW5nQnVpbGRlcjsIAz4BAAUgZm10PQsDQANBBwNCDANDAc0BAC5jb20vbW9qYW5nL3JlbmRl"
    "cnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlAQAJZ2V0Rm9ybWF0CgLYA0UMAt8DRgEALShM"
    "amF2YS9sYW5nL09iamVjdDspTGphdmEvbGFuZy9TdHJpbmdCdWlsZGVyOwgDSAEAByB1c2FnZT0L"
    "A0ADSgwDSwByAQAFdXNhZ2UIA00BAAYgc2l6ZT0LASUDTwwDUANRAQAIZ2V0V2lkdGgBAAQoSSlJ"
    "CAMrCwElA1QMA1UDUQEACWdldEhlaWdodAgDVwEACCB2aWV3SWQ9CANZAQAHIHRleElkPQgDWwEA"
    "AV0KAtgDXQwDXgG/AQAIdG9TdHJpbmcSABAAOgkAEANhDANiAMMBABFkaWFnU2FtcGxlZEJ1ZGdl"
    "dAgDZAEACUluU2FtcGxlcggDZgEADkluRGVwdGhTYW1wbGVyCQAQA2gMA2kAwwEAFmRpYWdTYW1w"
    "bGVkT3RoZXJCdWRnZXQSABEDawwAKQNsAQB0KEpMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5n"
    "L1N0cmluZztMamF2YS9sYW5nL1N0cmluZztJSVpJTGphdmEvbGFuZy9TdHJpbmc7TGphdmEvbGFu"
    "Zy9TdHJpbmc7WilMamF2YS9sYW5nL1N0cmluZzsJABADbgwDbwDDAQARZGlhZ0VuY29kZXJCdWRn"
    "ZXQSABIDcQwAKQNyAQCdKEpMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL1N0cmluZztMamF2"
    "YS9sYW5nL1N0cmluZztaWlpMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL1N0cmluZztaWlpM"
    "amF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL1N0cmluZztaWlpaKUxqYXZhL2xhbmcvU3RyaW5n"
    "OwoDdAN1BwN2DAA3A3cBABFqYXZhL2xhbmcvSW50ZWdlcgEAFihJKUxqYXZhL2xhbmcvSW50ZWdl"
    "cjsSABMDeQwAKQN6AQCDKEpMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL1N0cmluZztMamF2"
    "YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL1N0cmluZztaSUxqYXZh"
    "L2xhbmcvU3RyaW5nOylMamF2YS9sYW5nL1N0cmluZzsJABADfAwDfQKDAQAObGFzdFdhaXRCdWZm"
    "ZXIJABADfwwDgADDAQANbGFzdFdhaXRWYWx1ZQgDggEAGWVuY29kZVdhaXRGb3JFdmVudDp2YWx1"
    "ZToJABADhAwDhQDDAQATcGVyZkNyb3NzRnJhbWVXYWl0cwkAEAOHDAOIAMcBAA9zeW5jRXZlbnRM"
    "b2dnZWQIA4oBAF5bQW1ldGh5c3RdIE1ldGFsIGNyb3NzLWZyYW1lIGV2ZW50IHN5bmMgYXJtZWQg"
    "KHNpZ25hbCBhdCBzdWJtaXQsIHdhaXQgYmVmb3JlIHNreS9jbG91ZHMgd3JpdGUpBQAAAAAAABOI"
    "BQAAAAAAD0JABwOQAQA6Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTEJs"
    "aXRDb21tYW5kRW5jb2RlcgoChQOSDAOTA5QBABZtYWtlQmxpdENvbW1hbmRFbmNvZGVyAQA+KClM"
    "Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTEJsaXRDb21tYW5kRW5jb2Rl"
    "cjsJAR8DlgwDlwF+AQAFZmVuY2UKA48DmQwDmgObAQAMd2FpdEZvckZlbmNlAQAkKExqYXZhL2xh"
    "bmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OylWCgAiA50MA54B5AEACG5hbm9UaW1lCQAQA6AMA6EA"
    "wwEAEHN1Ym1pdFN0YXJ0TmFub3MJABADowwDpADDAQARbGFzdFJlYWxTdWJtaXRFbmQJABADpgwD"
    "pwDDAQAOc3VibWl0R2FwTmFub3MJABADqQwDqgDDAQAPcGVyZlN1Ym1pdE5hbm9zCQAQA6wMA60A"
    "wwEADHBlcmZDcHVOYW5vcwoAEAOvDAOwA7EBAApwZXJmUmVwb3J0AQAEKEopVgkAEAOzDAO0AMMB"
    "ABFwcmVzZW50U3RhcnROYW5vcwkAEAO2DAO3AMMBABBwZXJmUHJlc2VudE5hbm9zCQAQA7kMA7oA"
    "wwEADHBlcmZQcmVzZW50cwkAEAO8DAO9AMMBAApwZXJmRnJhbWVzCQAQA78MA8AAwwEACXBlcmZE"
    "cmF3cwUAAAAAAAAP/wkAEAPEDAPFAMMBAA9wZXJmV2luZG93U3RhcnQFAAAAADuaygAKAVsDyQwB"
    "YgPKAQAFKEpKKUoJABADzAwDzQDDAQAMcGVyZkVuY29kZXJzCQAQA88MA9AAwwEADHBlcmZEZXNj"
    "UHVzaAkAEAPSDAPTAMMBAAxwZXJmRGVzY1NraXAFAAAAAAABhqAFAAAAAAAAAAoSABQD2QwAKQPa"
    "AQAiKEpKSkpKSkpKSkpKSkpKKUxqYXZhL2xhbmcvU3RyaW5nOwkA4QPcDAPdA94BABBjb21waWxl"
    "ZFBpcGVsaW5lAQA+TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tcGls"
    "ZWRSZW5kZXJQaXBlbGluZTsKABAD4AwD4QAGAQAIcGVyZlRpY2sJABAD4wwD5AJnAQALZGVzY0Vu"
    "Y29kZXIJABAD5gwD5wPoAQAJZGVzY1ZhbHVlAQAUW1tMamF2YS9sYW5nL09iamVjdDsKA+oD6wcD"
    "7AwD7QPuAQAQamF2YS91dGlsL0FycmF5cwEABGZpbGwBACgoW0xqYXZhL2xhbmcvT2JqZWN0O0xq"
    "YXZhL2xhbmcvT2JqZWN0OylWCQAQA/AMA/ED6AEACmRlc2NWYWx1ZTIKA+oD8wwD9AP1AQAGY29w"
    "eU9mAQApKFtMamF2YS9sYW5nL09iamVjdDtJKVtMamF2YS9sYW5nL09iamVjdDsJABAD9wwD+AP5"
    "AQAKZGVzY09mZnNldAEAA1tbSgoD6gP7DAP0A/wBAAcoW0pJKVtKCQAQA/4MA/8EAAEACWRlc2NT"
    "dGFnZQEAA1tbSQoD6gQCDAP0BAMBAAcoW0lJKVtJCgG7BAUMBAYEBwEABGtpbmQBAE0oKUxjb20v"
    "bWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbXBpbGVkUmVuZGVyUGlwZWxpbmUk"
    "UmVzb3VyY2VLaW5kOwkECQQKBwQLDAQMBA0BAEljb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3Jl"
    "bmRlci9NZXRhbENvbXBpbGVkUmVuZGVyUGlwZWxpbmUkUmVzb3VyY2VLaW5kAQANU0FNUExFRF9J"
    "TUFHRQEAS0xjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbXBpbGVkUmVu"
    "ZGVyUGlwZWxpbmUkUmVzb3VyY2VLaW5kOwkA4QQPDAQQAbkBAAhzYW1wbGVycwcEEgEARmNvbS9t"
    "ZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFzcyRUZXh0dXJlVmlld0Fu"
    "ZFNhbXBsZXISABUAOgoEEQCPCgQRBBYMBBcEGAEAB3NhbXBsZXIBADIoKUxjb20vbW9qYW5nL3Jl"
    "bmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVTYW1wbGVyOwoAEAQaDAQbBBwBAAtkaWFnU2FtcGxl"
    "ZAEA9ihMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNzO0xj"
    "b20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUmVuZGVyQ29tbWFuZEVuY29k"
    "ZXI7TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tcGlsZWRSZW5kZXJQ"
    "aXBlbGluZSRSZXNvdXJjZUJpbmRpbmc7TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1"
    "cmVzL0dwdVRleHR1cmVWaWV3O1opVgcEHgEAMGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL01ldGFsR3B1U2FtcGxlcgoEHQHpCgIQBCEMBCIEIwEAFHNldFRleHR1cmVBbmRTYW1wbGVy"
    "AQBHKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9N"
    "ZW1vcnlTZWdtZW50O0pJKVYJBAkEJQwEJgQNAQAMVEVYRUxfQlVGRkVSCgAQBCgMBCkEKgEAGXB1"
    "c2hUZXhlbEJ1ZmZlckRlc2NyaXB0b3IBAMEoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL01ldGFsUmVuZGVyUGFzcztMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRs"
    "L01UTFJlbmRlckNvbW1hbmRFbmNvZGVyO0xjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRl"
    "ci9NZXRhbENvbXBpbGVkUmVuZGVyUGlwZWxpbmUkUmVzb3VyY2VCaW5kaW5nOylWEgAWADoKAhAE"
    "LQwELgQvAQAJc2V0QnVmZmVyAQAnKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0pK"
    "SSlWCgAQBDEMBDIEMwEACmNvbG91cmxlc3MBADUoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwv"
    "cmVuZGVyL01ldGFsUmVuZGVyUGFzczspWgoAEAQ1DAQ2BDcBAAptcnRFbmNvZGVyAQBzKExjb20v"
    "bWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFJlbmRlclBhc3M7WilMY29tL21ldGFs"
    "bHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlckNvbW1hbmRFbmNvZGVyOwsBegK3"
    "CgAQBDoMBDsEPAEACXN0b3JlTWFzawEANShMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5k"
    "ZXIvTWV0YWxSZW5kZXJQYXNzOylJCAQ+AQAGbmF0aXZlCgAQBEAMBEEEQgEAC2RpYWdFbmNvZGVy"
    "AQBHKExqYXZhL2xhbmcvU3RyaW5nO0xjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9N"
    "ZXRhbFJlbmRlclBhc3M7KVYKAR8ERAwERQRGAQAUcmVuZGVyQ29tbWFuZEVuY29kZXIBALUoTGNv"
    "bS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsR3B1VGV4dHVyZVZpZXc7TGNvbS9t"
    "ZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsR3B1VGV4dHVyZVZpZXc7SUlaRkZGRlpE"
    "KUxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUmVuZGVyQ29tbWFuZEVu"
    "Y29kZXI7CARIAQADbXJ0CARKAQARTlNBdXRvcmVsZWFzZVBvb2wKABAETAwETQAUAQAJb2JqY0Ns"
    "YXNzCARPAQAFYWxsb2MIBFEBAARpbml0CARTAQAXTVRMUmVuZGVyUGFzc0Rlc2NyaXB0b3IIBFUB"
    "ABRyZW5kZXJQYXNzRGVzY3JpcHRvcggAaAgEWAEAGW9iamVjdEF0SW5kZXhlZFN1YnNjcmlwdDoK"
    "ABAEWgwEWwRcAQANbXNnU2VuZElkTG9uZwEAZihMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2Vn"
    "bWVudDtMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtKKUxqYXZhL2xhbmcvZm9yZWln"
    "bi9NZW1vcnlTZWdtZW50OwoAEAReDARfBGABABNjb25maWd1cmVBdHRhY2htZW50AQBbKExqYXZh"
    "L2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdt"
    "ZW50O0xvcmcvam9tbC9WZWN0b3I0ZmM7WlopVggAjAgEYwEAC3NldFRleHR1cmU6CgAQBGUMBGYE"
    "ZwEADW1zZ1NlbmRWb2lkSWQBAGYoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGph"
    "dmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNl"
    "Z21lbnQ7KVYIBGkBAA5zZXRMb2FkQWN0aW9uOgUAAAAAAAAAAggEbQEAD3NldFN0b3JlQWN0aW9u"
    "OggEbwEADnNldENsZWFyRGVwdGg6CgAQBHEMBHIEcwEAEW1zZ1NlbmRWb2lkRG91YmxlAQBGKExq"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlT"
    "ZWdtZW50O0QpVggEdQEAI3JlbmRlckNvbW1hbmRFbmNvZGVyV2l0aERlc2NyaXB0b3I6CgAQBHcM"
    "BHgEeQEAC21zZ1NlbmRJZElkAQCGKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xq"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlT"
    "ZWdtZW50OylMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDsIBHsBAC9yZW5kZXJDb21t"
    "YW5kRW5jb2RlcldpdGhEZXNjcmlwdG9yIHJldHVybmVkIG5pbAoCEAR9DAAFA5sJBH8EgAcEgQwE"
    "ggSDAQA0Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlclN0YWdl"
    "cwEAEVZlcnRleEFuZEZyYWdtZW50AQA2TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVy"
    "L210bC9NVExSZW5kZXJTdGFnZXM7CgIQBIUMA5oEhgEAWihMamF2YS9sYW5nL2ZvcmVpZ24vTWVt"
    "b3J5U2VnbWVudDtMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRl"
    "clN0YWdlczspVggEiAEADHNldFZpZXdwb3J0OgoAEASKDASLBIwBABNtc2dTZW5kVm9pZFZpZXdw"
    "b3J0AQBLKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWln"
    "bi9NZW1vcnlTZWdtZW50O0RERERERClWCQEfBI4MBI8BfgEAFXJlbmRlckNvbG9yQXR0YWNobWVu"
    "dAkBHwSRDASSAX4BABVyZW5kZXJEZXB0aEF0dGFjaG1lbnQIBJQBAAVkcmFpbgoAEASWDASXBJgB"
    "AAttc2dTZW5kVm9pZAEARShMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMamF2YS9s"
    "YW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDspVggEmgEAC2VuZEVuY29kaW5nCAScAQAHcmVsZWFz"
    "ZQkAEASeDASfAMcBABBtcnRFbmNvZGVyTG9nZ2VkEgAXADoIBKIBAA5zZXRDbGVhckNvbG9yOgoA"
    "EASkDASlBKYBABVtc2dTZW5kVm9pZENsZWFyQ29sb3IBAEkoTGphdmEvbGFuZy9mb3JlaWduL01l"
    "bW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7RERERClWCgSoBKkH"
    "BKoMAGIEqwEARWNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL0NvbXBpbGVkUmVu"
    "ZGVyUGlwZWxpbmUkQ3JlYXRlSW5mbwEAQCgpTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3Bp"
    "cGVsaW5lL1JlbmRlclBhc3NMYXlvdXQkU3VicGFzczsKAGUErQwErgBaAQAQcmVuZGVyUGFzc0xh"
    "eW91dAgEsAEAD3NldFBpeGVsRm9ybWF0OgoEqASyDASzAE0BABFjb2xvclRhcmdldFN0YXRlcwcE"
    "tQEANGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL0NvbG9yVGFyZ2V0U3RhdGUI"
    "BLcBAA1zZXRXcml0ZU1hc2s6CQS5BLoHBLsMBLwEvQEANmNvbS9tZXRhbGx1bS9jbGllbnQvbWV0"
    "YWwvcmVuZGVyL210bC9NVExDb2xvcldyaXRlTWFzawEAA0FsbAEAOExjb20vbWV0YWxsdW0vY2xp"
    "ZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQ29sb3JXcml0ZU1hc2s7CQS5AdwKBLQEwAwEwQByAQAJ"
    "d3JpdGVNYXNrCgS5BMMMAdkExAEABChJKUoKBLQExgwExwTIAQANYmxlbmRGdW5jdGlvbgEAFigp"
    "TGphdmEvdXRpbC9PcHRpb25hbDsKBMoEywcEzAwEzQEvAQASamF2YS91dGlsL09wdGlvbmFsAQAG"
    "b3JFbHNlBwTPAQAxY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQmxlbmRGdW5j"
    "dGlvbggE0QEAE3NldEJsZW5kaW5nRW5hYmxlZDoIBNMBABVzZXRSZ2JCbGVuZE9wZXJhdGlvbjoK"
    "BNUE1gcE1wwE2ATZAQA2Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTEJs"
    "ZW5kT3BlcmF0aW9uAQAGdmFsdWVzAQA7KClbTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL210bC9NVExCbGVuZE9wZXJhdGlvbjsKBM4E2wwBFwTcAQA1KClMY29tL21vamFuZy9yZW5k"
    "ZXJwZWFybC9hcGkvcGlwZWxpbmUvQmxlbmRFcXVhdGlvbjsKBN4E3wcE4AwE4QTiAQAxY29tL21v"
    "amFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQmxlbmRFcXVhdGlvbgEAAm9wAQAvKClMY29t"
    "L21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQmxlbmRPcDsKBOQE5QcE5gwE5wByAQAr"
    "Y29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQmxlbmRPcAEAB29yZGluYWwJBNUB"
    "3AgE6gEAF3NldEFscGhhQmxlbmRPcGVyYXRpb246CgTOBOwMBO0E3AEABWFscGhhCATvAQAYc2V0"
    "U291cmNlUkdCQmxlbmRGYWN0b3I6CgTeBPEMBPIE8wEADHNvdXJjZUZhY3RvcgEAMygpTGNvbS9t"
    "b2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL0JsZW5kRmFjdG9yOwoE9QT2BwT3DAHZBPgB"
    "ADNjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQmxlbmRGYWN0b3IBAGgo"
    "TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL0JsZW5kRmFjdG9yOylMY29tL21l"
    "dGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTEJsZW5kRmFjdG9yOwkE9QHcCAT7AQAd"
    "c2V0RGVzdGluYXRpb25SR0JCbGVuZEZhY3RvcjoKBN4E/QwE/gTzAQAKZGVzdEZhY3RvcggFAAEA"
    "GnNldFNvdXJjZUFscGhhQmxlbmRGYWN0b3I6CAUCAQAfc2V0RGVzdGluYXRpb25BbHBoYUJsZW5k"
    "RmFjdG9yOgkAEAUEDAUFAMcBABFtcnRQaXBlbGluZUxvZ2dlZBIAGAA6CAUIAQAPbGlib2JqYy5B"
    "LmR5bGliCwUKBQsHBQwMBQ0FDgEAF2phdmEvbGFuZy9mb3JlaWduL0FyZW5hAQAGZ2xvYmFsAQAb"
    "KClMamF2YS9sYW5nL2ZvcmVpZ24vQXJlbmE7CwUQBREHBRIMBRMFFAEAHmphdmEvbGFuZy9mb3Jl"
    "aWduL1N5bWJvbExvb2t1cAEADWxpYnJhcnlMb29rdXABAE0oTGphdmEvbGFuZy9TdHJpbmc7TGph"
    "dmEvbGFuZy9mb3JlaWduL0FyZW5hOylMamF2YS9sYW5nL2ZvcmVpZ24vU3ltYm9sTG9va3VwOwsF"
    "EAUWDAUXBRgBAAxsb2FkZXJMb29rdXABACIoKUxqYXZhL2xhbmcvZm9yZWlnbi9TeW1ib2xMb29r"
    "dXA7CgAQBRoMBRsFGAEACm9iamNMb29rdXALBRAFHQwFHgUfAQAEZmluZAEAKChMamF2YS9sYW5n"
    "L1N0cmluZzspTGphdmEvdXRpbC9PcHRpb25hbDsSABkFIQwAegUiAQAxKExqYXZhL2xhbmcvU3Ry"
    "aW5nOylMamF2YS91dGlsL2Z1bmN0aW9uL1N1cHBsaWVyOwoEygUkDAUlBSYBAAtvckVsc2VUaHJv"
    "dwEAMShMamF2YS91dGlsL2Z1bmN0aW9uL1N1cHBsaWVyOylMamF2YS9sYW5nL09iamVjdDsJABAF"
    "KAwFKQUqAQAGTElOS0VSAQAaTGphdmEvbGFuZy9mb3JlaWduL0xpbmtlcjsHBSwBAB9qYXZhL2xh"
    "bmcvZm9yZWlnbi9MaW5rZXIkT3B0aW9uCwUrBS4MBS8FMAEACGNyaXRpY2FsAQAkKFopTGphdmEv"
    "bGFuZy9mb3JlaWduL0xpbmtlciRPcHRpb247CwUyBTMHBTQMBTUFNgEAGGphdmEvbGFuZy9mb3Jl"
    "aWduL0xpbmtlcgEADmRvd25jYWxsSGFuZGxlAQCKKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlT"
    "ZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9GdW5jdGlvbkRlc2NyaXB0b3I7W0xqYXZhL2xhbmcv"
    "Zm9yZWlnbi9MaW5rZXIkT3B0aW9uOylMamF2YS9sYW5nL2ludm9rZS9NZXRob2RIYW5kbGU7CQAQ"
    "BTgMBTkBIwEACVNFTEVDVE9SUwsBKwHCCQAQBTwMBT0FPgEAEnJlZ2lzdGVyTmFtZUhhbmRsZQEA"
    "H0xqYXZhL2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZTsIBUABABBzZWxfcmVnaXN0ZXJOYW1lCQVC"
    "BUMHBUQMBUUFRgEAHWphdmEvbGFuZy9mb3JlaWduL1ZhbHVlTGF5b3V0AQAHQUREUkVTUwEAIUxq"
    "YXZhL2xhbmcvZm9yZWlnbi9BZGRyZXNzTGF5b3V0OwcFSAEAHmphdmEvbGFuZy9mb3JlaWduL01l"
    "bW9yeUxheW91dAsFSgVLBwVMDABWBU0BACRqYXZhL2xhbmcvZm9yZWlnbi9GdW5jdGlvbkRlc2Ny"
    "aXB0b3IBAGkoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeUxheW91dDtbTGphdmEvbGFuZy9mb3Jl"
    "aWduL01lbW9yeUxheW91dDspTGphdmEvbGFuZy9mb3JlaWduL0Z1bmN0aW9uRGVzY3JpcHRvcjsK"
    "ABAFTwwFUAVRAQAIZG93bmNhbGwBAFkoTGphdmEvbGFuZy9TdHJpbmc7TGphdmEvbGFuZy9mb3Jl"
    "aWduL0Z1bmN0aW9uRGVzY3JpcHRvcjspTGphdmEvbGFuZy9pbnZva2UvTWV0aG9kSGFuZGxlOwsF"
    "CgVTDAVUABQBAAxhbGxvY2F0ZUZyb20KBVYFVwcFWAwFWQKRAQAdamF2YS9sYW5nL2ludm9rZS9N"
    "ZXRob2RIYW5kbGUBAAtpbnZva2VFeGFjdAsBKwIpCQAQBVwMBV0BIwEAB0NMQVNTRVMJABAFXwwF"
    "YAU+AQAOZ2V0Q2xhc3NIYW5kbGUIBWIBAA1vYmpjX2dldENsYXNzEgAaADoJABAFZQwFZgU+AQAP"
    "bXNnU2VuZElkSGFuZGxlCAVoAQAMb2JqY19tc2dTZW5kCgVWBWoMBVkCbwkAEAVsDAVtBT4BABFt"
    "c2dTZW5kSWRJZEhhbmRsZQoFVgVvDAVZBHkJABAFcQwFcgU+AQATbXNnU2VuZElkTG9uZ0hhbmRs"
    "ZQkFQgV0DAV1BXYBAAlKQVZBX0xPTkcBACZMamF2YS9sYW5nL2ZvcmVpZ24vVmFsdWVMYXlvdXQk"
    "T2ZMb25nOwoFVgV4DAVZBFwJABAFegwFewU+AQARbXNnU2VuZFZvaWRIYW5kbGULBUoFfQwFfgV/"
    "AQAGb2ZWb2lkAQBJKFtMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0OylMamF2YS9sYW5n"
    "L2ZvcmVpZ24vRnVuY3Rpb25EZXNjcmlwdG9yOwoFVgWBDAVZBJgJABAFgwwFhAU+AQATbXNnU2Vu"
    "ZFZvaWRJZEhhbmRsZQoFVgWGDAVZBGcJABAFiAwFiQU+AQAVbXNnU2VuZFZvaWRMb25nSGFuZGxl"
    "CgVWBYsMBVkAIAkAEAWNDAWOBT4BABdtc2dTZW5kVm9pZElkTG9uZ0hhbmRsZQoFVgWQDAVZApUJ"
    "ABAFkgwFkwU+AQAXbXNnU2VuZFZvaWREb3VibGVIYW5kbGUJBUIFlQwFlgWXAQALSkFWQV9ET1VC"
    "TEUBAChMamF2YS9sYW5nL2ZvcmVpZ24vVmFsdWVMYXlvdXQkT2ZEb3VibGU7CgVWBZkMBVkEcwkA"
    "EAWbDAWcBT4BABttc2dTZW5kVm9pZENsZWFyQ29sb3JIYW5kbGUJABAFngwFnwWgAQALQ0xFQVJf"
    "Q09MT1IBACBMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0OwsFCgWiDAWjBQ4BAApvZkNv"
    "bmZpbmVkCwUKBaUMBaYFpwEACGFsbG9jYXRlAQBDKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlM"
    "YXlvdXQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwsBegWpDAWqBasBAANzZXQB"
    "AC0oTGphdmEvbGFuZy9mb3JlaWduL1ZhbHVlTGF5b3V0JE9mRG91YmxlO0pEKVYFAAAAAAAAAAgF"
    "AAAAAAAAABAFAAAAAAAAABgLBQoFswwFtAAGAQAFY2xvc2UKADEFtgwFtwW4AQANYWRkU3VwcHJl"
    "c3NlZAEAGChMamF2YS9sYW5nL1Rocm93YWJsZTspVgkAEAW6DAW7BT4BABltc2dTZW5kVm9pZFZp"
    "ZXdwb3J0SGFuZGxlCQAQBb0MBb4FoAEACFZJRVdQT1JUBQAAAAAAAAAgBQAAAAAAAAAoCQAQBcQM"
    "BcUFPgEAEW1zZ1NlbmRMb25nSGFuZGxlCgVWBccMBVkAGBIAGwA6CgAIBcoMBcsDmwEAF21ldGFs"
    "bHVtX3JlbGVhc2Vfb2JqZWN0BD9AAAAKAiEFzgwABQXPAQAGKElGWilWCQXRBdIHBdMMBdQF1QEA"
    "L2NvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0FkZHJlc3NNb2RlAQANQ0xBTVBf"
    "VE9fRURHRQEAMUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9BZGRyZXNzTW9k"
    "ZTsJBdcF2AcF2QwF2gXbAQAuY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvRmls"
    "dGVyTW9kZQEAB05FQVJFU1QBADBMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMv"
    "RmlsdGVyTW9kZTsKBd0F3gcF3wwF4AXhAQAYamF2YS91dGlsL09wdGlvbmFsRG91YmxlAQAFZW1w"
    "dHkBABwoKUxqYXZhL3V0aWwvT3B0aW9uYWxEb3VibGU7CgBDBeMMBeQF5QEADWNyZWF0ZVNhbXBs"
    "ZXIBAQ8oTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0FkZHJlc3NNb2RlO0xj"
    "b20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9BZGRyZXNzTW9kZTtMY29tL21vamFu"
    "Zy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvRmlsdGVyTW9kZTtMY29tL21vamFuZy9yZW5kZXJw"
    "ZWFybC9hcGkvdGV4dHVyZXMvRmlsdGVyTW9kZTtJTGphdmEvdXRpbC9PcHRpb25hbERvdWJsZTsp"
    "TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVNhbXBsZXI7BwXnAQAVamF2"
    "YS91dGlsL1dlYWtIYXNoTWFwCgXmAAMKBeoF6wcF7AwF7QXuAQAVamF2YS91dGlsL0NvbGxlY3Rp"
    "b25zAQAPc3luY2hyb25pemVkTWFwAQAgKExqYXZhL3V0aWwvTWFwOylMamF2YS91dGlsL01hcDsI"
    "BfABAXZbQW1ldGh5c3RdIE1ldGFsIGhlbHBlcjogZXhwbGljaXQtZGVwdGggaW52YXJpYW5jZSBv"
    "biwgdGV4ZWwgZmFzdCBwYXRoLCBkcmF3YWJsZSBjb3VudCAzLCBleHBsaWNpdCBwYXNzIGJvdW5k"
    "YXJpZXMsIGRlc2NyaXB0b3Igc2tpcCwgY3Jvc3MtZnJhbWUgZXZlbnQgc3luYyBiZWZvcmUgc2t5"
    "L2Nsb3VkcywgbXVsdGktZHJhdyBpbmRpcmVjdCB0ZXJyYWluLCBsb2FkLWFmdGVyLWNsZWFyLCBk"
    "ZXNjcmlwdG9yIGtpbmQgY2FjaGUsIGNwdS9zdWJtaXQvcHJlc2VudCB0aW1lcnMsIGZlbmNlIG5l"
    "Z2F0aXZlLXRpbWVvdXQgd2FpdCwgcGVyZiBmcmFtZSBjb3VudGluZywgRElBRyAxLXN1Ym1pdC1p"
    "bi1mbGlnaHQgKyB3b3JsZC1hcm1lZCBza3kvY2xvdWRzIGxvZwcF8gEAGWphdmEvdXRpbC9JZGVu"
    "dGl0eUhhc2hNYXAKBfEAAwUAAAAAAAAB9AUAAAAAAAABLAcD6AcD+QcEAAsFMgX8DAX9Bf4BAAxu"
    "YXRpdmVMaW5rZXIBABwoKUxqYXZhL2xhbmcvZm9yZWlnbi9MaW5rZXI7CwVHBgAMBgEGAgEADHN0"
    "cnVjdExheW91dAEAQyhbTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeUxheW91dDspTGphdmEvbGFu"
    "Zy9mb3JlaWduL1N0cnVjdExheW91dDsHBgQBACZqYXZhL3V0aWwvY29uY3VycmVudC9Db25jdXJy"
    "ZW50SGFzaE1hcAoGAwADAQAJU2lnbmF0dXJlAQBvTGphdmEvdXRpbC9NYXA8TGNvbS9tZXRhbGx1"
    "bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsRGV2aWNlO0xjb20vbW9qYW5nL3JlbmRlcnBlYXJs"
    "L2FwaS90ZXh0dXJlcy9HcHVTYW1wbGVyOz47AQAPTUFYX1RFWEVMX1ZJRVdTAQANQ29uc3RhbnRW"
    "YWx1ZQMAAACAAQCgTGphdmEvdXRpbC9NYXA8TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL01ldGFsR3B1QnVmZmVyO0xqYXZhL3V0aWwvTGlua2VkSGFzaE1hcDxMamF2YS91dGlsL0xp"
    "c3Q8TGphdmEvbGFuZy9Mb25nOz47TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7Pjs+"
    "OwEAC0RFU0NfQlVGRkVSAwAAAAABAAxERVNDX1RFWFRVUkUDAAAAAQEADkxPQURfRE9OVF9DQVJF"
    "BQAAAAAAAAAAAQAETE9BRAUAAAAAAAAAAQEACkxPQURfQ0xFQVIBAAVTVE9SRQEAD1NUT1JFX0RP"
    "TlRfQ0FSRQEARExqYXZhL3V0aWwvTWFwPExqYXZhL2xhbmcvU3RyaW5nO0xqYXZhL2xhbmcvZm9y"
    "ZWlnbi9NZW1vcnlTZWdtZW50Oz47AQAEQ29kZQEAD0xpbmVOdW1iZXJUYWJsZQEAF3NldE1heGlt"
    "dW1EcmF3YWJsZUNvdW50AQANU3RhY2tNYXBUYWJsZQEAhChMY29tL21ldGFsbHVtL2NsaWVudC9t"
    "ZXRhbC9yZW5kZXIvTWV0YWxEZXZpY2U7SkxqYXZhL3V0aWwvZnVuY3Rpb24vQm9vbGVhblN1cHBs"
    "aWVyO1opTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2RldmljZS9HcHVTdXJmYWNlOwEATChM"
    "Y29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0b3I7"
    "KUxqYXZhL3V0aWwvTGlzdDsBAJMoTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRz"
    "L1JlbmRlclBhc3NEZXNjcmlwdG9yOylMamF2YS91dGlsL0xpc3Q8TGNvbS9tb2phbmcvcmVuZGVy"
    "cGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yJEF0dGFjaG1lbnQ7PjsBAAxy"
    "ZWdpc3RlclBhc3MBAA9yb3RhdGVUcmFuc2llbnQBADooTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0"
    "YWwvcmVuZGVyL01ldGFsVHJhbnNpZW50TWVtb3J5OylWBwYlAQASamF2YS9sYW5nL1J1bm5hYmxl"
    "AQANYWN0aXZlU3VicGFzcwEAjChMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0"
    "YWxDb21tYW5kRW5jb2RlciRNZXRhbFJlbmRlclBhc3NIYW5kbGU7KUxjb20vbW9qYW5nL3JlbmRl"
    "cnBlYXJsL2FwaS9waXBlbGluZS9SZW5kZXJQYXNzTGF5b3V0JFN1YnBhc3M7AQBPKExjb20vbWV0"
    "YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbW1hbmRFbmNvZGVyJE1ldGFsUmVuZGVy"
    "UGFzc0hhbmRsZTspVgEAE2JpbmRJbnB1dEF0dGFjaG1lbnQBAHsoTGNvbS9tZXRhbGx1bS9jbGll"
    "bnQvbWV0YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFzcztMamF2YS9sYW5nL1N0cmluZztMY29tL21v"
    "amFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1VGV4dHVyZVZpZXc7KVYBABNkcmF3TXVs"
    "dGlwbGVJbmRleGVkAQCNKExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENv"
    "bW1hbmRFbmNvZGVyJE1ldGFsUmVuZGVyUGFzc0hhbmRsZTtMamF2YS91dGlsL0NvbGxlY3Rpb247"
    "TGphdmEvdXRpbC9Db2xsZWN0aW9uO0xqYXZhL2xhbmcvT2JqZWN0OylWAQAMY2xlYXJTdGVuY2ls"
    "AQA0KExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlO0IpVgEA"
    "C3NldFZpZXdwb3J0AQA5KExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFJl"
    "bmRlclBhc3M7SUlJSSlWAQAKRXhjZXB0aW9ucwEADGJlZm9yZUNvbW1pdAEAOShMY29tL21ldGFs"
    "bHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxDb21tYW5kRW5jb2RlcjspVgcGNQEAFGphdmEv"
    "aW8vU2VyaWFsaXphYmxlAQAOZmVuY2VUaW1lb3V0TXMBAAQoSilKAQALYmxpdEVuY29kZXIBAHQo"
    "TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tbWFuZEVuY29kZXI7KUxj"
    "b20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQmxpdENvbW1hbmRFbmNvZGVy"
    "OwEAC3N1Ym1pdFN0YXJ0AQAJc3VibWl0RW5kAQAMcHJlc2VudFN0YXJ0AQAKcHJlc2VudEVuZAEA"
    "DXJlbmRlckVuY29kZXIBAA5wdXNoRGVzY3JpcHRvcgEACnNhbWVIYW5kbGUBAEUoTGphdmEvbGFu"
    "Zy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7"
    "KVoBABRjb25maWd1cmVNcnRQaXBlbGluZQEAayhMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2Vn"
    "bWVudDtMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQ29tcGlsZWRSZW5kZXJQ"
    "aXBlbGluZSRDcmVhdGVJbmZvOylWAQARbGFtYmRhJGRvd25jYWxsJDABADUoTGphdmEvbGFuZy9T"
    "dHJpbmc7KUxqYXZhL2xhbmcvSWxsZWdhbFN0YXRlRXhjZXB0aW9uOwEAGGxhbWJkYSRldmljdFRl"
    "eGVsVmlld3MkMAEAImxhbWJkYSRwdXNoVGV4ZWxCdWZmZXJEZXNjcmlwdG9yJDABAEwoTGNvbS9t"
    "ZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsR3B1QnVmZmVyOylMamF2YS91dGlsL0xp"
    "bmtlZEhhc2hNYXA7AQAcbGFtYmRhJGJpbmRJbnB1dEF0dGFjaG1lbnQkMAEAYChMY29tL21ldGFs"
    "bHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxEZXZpY2U7KUxjb20vbW9qYW5nL3JlbmRlcnBl"
    "YXJsL2FwaS90ZXh0dXJlcy9HcHVTYW1wbGVyOwEACDxjbGluaXQ+AQAKU291cmNlRmlsZQEAG0Ft"
    "ZXRoeXN0TWV0YWwyNjRDb21wYXQuamF2YQEAEEJvb3RzdHJhcE1ldGhvZHMIBlABACxbQW1ldGh5"
    "c3RdIE1ldGFsIG1heGltdW1EcmF3YWJsZUNvdW50IAEgLT4gAQgGUgEAL1tBbWV0aHlzdF0gTWV0"
    "YWwgbWF4aW11bURyYXdhYmxlQ291bnQgZmFpbGVkOiABCAZUAQBSW0FtZXRoeXN0XSBNZXRhbCBz"
    "dWJwYXNzIGhhcyABIGNvbG91ciBhdHRhY2htZW50czsgb25seSB0aGUgZmlyc3QgdHdvIGFyZSBy"
    "ZW5kZXJlZBABLw8GBlcKABAGWAwGSQZKEAZKCAZbAQAWTWlzc2luZyB0ZXhlbCBidWZmZXIgAQgG"
    "XQEAIlRleGVsIGJ1ZmZlciABIGlzIG1pc3NpbmcgYSBmb3JtYXQIBl8BAC5UZXhlbCBidWZmZXIg"
    "ASBsZW5ndGggASBpcyBub3QgYSB2YWxpZCABIHJhbmdlDwYGYQoAEAZiDAZHBkgQBkgIBmUBADFG"
    "YWlsZWQgdG8gY3JlYXRlIE1ldGFsIHRleGVsIGJ1ZmZlciB0ZXh0dXJlIGZvciABEAAGDwYGaAoA"
    "EAZpDAZGA5sIBmsBAFtbQW1ldGh5c3RdIE1ldGFsIHNldFZpZXdwb3J0KAEsIAEsIAEsIAEpIGln"
    "bm9yZWQgKG5vIHNldFZpZXdwb3J0IGluIG1ldGFsbHVtIG5hdGl2ZSBicmlkZ2UpCAZtAQBIW0Ft"
    "ZXRoeXN0XSBNZXRhbCBjcm9zcy1mcmFtZSBldmVudCBzeW5jIGZhaWxlZCwgY29udGludWluZyB3"
    "aXRob3V0IGl0OiABCAZvAQBDW0FtZXRoeXN0XSBESUFHIGFybWVkIGF0IGZpcnN0IAEgcGFzcyAo"
    "d29ybGQgcGFzc2VzIG9ubHkgZnJvbSBoZXJlKQgGcQEAR1tBbWV0aHlzdF0gRElBRyBzZXE9ASB0"
    "cmFja2VkIAEgYWRkciBjaGFuZ2VkIDB4ASAtPiAweAEgKHBvb2wgcm90YXRpb24pCAZzAQADAUAB"
    "CAZ1AQAHASwBLAEsAQgGdwEAIltBbWV0aHlzdF0gRElBRyBwYXNzIGxvZyBmYWlsZWQ6IAEIBnkB"
    "AIJbQW1ldGh5c3RdIERJQUcgc2VxPQEgc2FtcGxlZCABIHRleD0weAEgbmFtZT0BIGluZGV4PQEg"
    "c3RhZ2U9ASBza2lwcGVkQnlEZXNjQ2FjaGU9ASBlbmM9ASBwYXNzQ29sb3I9MHgBIHBhc3NEZXB0"
    "aD0weAEgY29sb3VybGVzcz0BCAZ7AQC1W0FtZXRoeXN0XSBESUFHIHNlcT0BIGVuY29kZXIgASBj"
    "b2xvcj0weAEoASkgbG9hZD0BIHN0b3JlPQEgY2xlYXI9ASBzZWNvbmQ9MHgBKAEpIHNlY29uZExv"
    "YWQ9ASBzZWNvbmRTdG9yZT0BIGNsZWFyMj0BIGRlcHRoPTB4ASgBKSBkZXB0aExvYWQ9ASBkZXB0"
    "aFN0b3JlPQEgY2xlYXJEZXB0aD0BIGNvbG91cmxlc3M9AQgGfQEAWVtBbWV0aHlzdF0gRElBRyBz"
    "ZXE9ASBib3VuZGFyeSABIGNvbG9yPTB4ASgBKSBkZXB0aD0weAEoASkgaGFzQ2xlYXI9ASBzdWJw"
    "YXNzPQEgb3BlbkVuYz0BCAZ/AQCbW0FtZXRoeXN0XSBNZXRhbCBwZXJmIGRyYXdzL3M9ASBlbmNv"
    "ZGVycy9zPQEgZGVzY1B1c2gvcz0BIGRlc2NTa2lwL3M9ASBjcHVNcz0BLgEgc3VibWl0TXM9AS4B"
    "IHByZXNlbnRNcz0BLgEgY2xlYXJQYXNzZXMvZnJhbWU9AS4BIGNyb3NzRnJhbWVXYWl0cy9mcmFt"
    "ZT0BLgEIBoEBABFNaXNzaW5nIHNhbXBsZXIgAQgGgwEAEU1pc3NpbmcgdW5pZm9ybSABCAaFAQAm"
    "W0FtZXRoeXN0XSBNZXRhbCBNUlQgZW5jb2RlciBmYWlsZWQ6IAEIBocBADhbQW1ldGh5c3RdIE1l"
    "dGFsIE1SVCBwaXBlbGluZSBkZXNjcmlwdG9yIHNldHVwIGZhaWxlZDogARAA1w8GBooKABAGiwwG"
    "RAZFEAaNAQAjKClMamF2YS9sYW5nL0lsbGVnYWxTdGF0ZUV4Y2VwdGlvbjsIBo8BAB1PYmplY3Rp"
    "dmUtQyBjbGFzcyABIG5vdCBmb3VuZAgGkQEAFgEgbm90IGZvdW5kIGluIGxpYm9iamMPBgaTCgaU"
    "BpUHBpYMACkGlwEAJGphdmEvbGFuZy9pbnZva2UvU3RyaW5nQ29uY2F0RmFjdG9yeQEAmChMamF2"
    "YS9sYW5nL2ludm9rZS9NZXRob2RIYW5kbGVzJExvb2t1cDtMamF2YS9sYW5nL1N0cmluZztMamF2"
    "YS9sYW5nL2ludm9rZS9NZXRob2RUeXBlO0xqYXZhL2xhbmcvU3RyaW5nO1tMamF2YS9sYW5nL09i"
    "amVjdDspTGphdmEvbGFuZy9pbnZva2UvQ2FsbFNpdGU7DwYGmQoGmgabBwacDAadBp4BACJqYXZh"
    "L2xhbmcvaW52b2tlL0xhbWJkYU1ldGFmYWN0b3J5AQALbWV0YWZhY3RvcnkBAMwoTGphdmEvbGFu"
    "Zy9pbnZva2UvTWV0aG9kSGFuZGxlcyRMb29rdXA7TGphdmEvbGFuZy9TdHJpbmc7TGphdmEvbGFu"
    "Zy9pbnZva2UvTWV0aG9kVHlwZTtMamF2YS9sYW5nL2ludm9rZS9NZXRob2RUeXBlO0xqYXZhL2xh"
    "bmcvaW52b2tlL01ldGhvZEhhbmRsZTtMamF2YS9sYW5nL2ludm9rZS9NZXRob2RUeXBlOylMamF2"
    "YS9sYW5nL2ludm9rZS9DYWxsU2l0ZTsBAAxJbm5lckNsYXNzZXMBAAdTdWJwYXNzAQAKQXR0YWNo"
    "bWVudAEACkNsZWFyVmFsdWUBABVNZXRhbFJlbmRlclBhc3NIYW5kbGUHBqUBAC5jb20vbW9qYW5n"
    "L3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQYXNzAQAERHJhdwcGqAEAPGNvbS9tZXRh"
    "bGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tcGlsZWRSZW5kZXJQaXBlbGluZQEAD1Jl"
    "c291cmNlQmluZGluZwEABUVudHJ5AQAMUmVzb3VyY2VLaW5kAQAVVGV4dHVyZVZpZXdBbmRTYW1w"
    "bGVyBwauAQA6Y29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQ29tcGlsZWRSZW5k"
    "ZXJQaXBlbGluZQEACkNyZWF0ZUluZm8BAAZPcHRpb24HBrIBACRqYXZhL2xhbmcvZm9yZWlnbi9W"
    "YWx1ZUxheW91dCRPZkxvbmcBAAZPZkxvbmcHBrUBACZqYXZhL2xhbmcvZm9yZWlnbi9WYWx1ZUxh"
    "eW91dCRPZkRvdWJsZQEACE9mRG91YmxlBwa4AQAlamF2YS9sYW5nL2ludm9rZS9NZXRob2RIYW5k"
    "bGVzJExvb2t1cAcGugEAHmphdmEvbGFuZy9pbnZva2UvTWV0aG9kSGFuZGxlcwEABkxvb2t1cAAx"
    "ABAAAgAAAFEAGgGLASMAAQYGAAAAAgYHAAoCTADHAAAACgJRAMcAAAAKBQUAxwAAAAoEnwDHAAAA"
    "CgFuAMcAAAAaBggAvwABBgkAAAACBgoAGgIfASMAAQYGAAAAAgYLAAoCLgC/AAAACgHxAfIAAAAK"
    "AfUAwwAAAAoB+ADDAAAACgH+AMMAAAAKAgEAwwAAAAoCBAF+AAAACgJqAX4AAAAKAosAwwAAAAoC"
    "mADDAAAACgKCAoMAAAAKA30CgwAAAAoDgADDAAAACgJ7AMcAAAAKA4gAxwAAAAoCvQDHAAAACgLF"
    "AMMAAAAKAtcAwwAAAAoDYgDDAAAACgNpAMMAAAAKA28AwwAAAAoCpwDDAAAACgKsAMMAAAAKArEA"
    "wwAAAAoCYwDfAAAACgJmAmcAAAAKA8UAwwAAAAoDwADDAAAACgPNAMMAAAAKA9AAwwAAAAoD0wDD"
    "AAAACgO9AMMAAAAKA7oAwwAAAAoDrQDDAAAACgOqAMMAAAAKA7cAwwAAAAoCXQDDAAAACgOFAMMA"
    "AAAKA6QAwwAAAAoDoQDDAAAACgOnAMMAAAAKAngAxwAAAAoDtADDAAAAGgYMAL8AAQYJAAAAAgYN"
    "ABoGDgC/AAEGCQAAAAIGDwAKA+QCZwAAAAoD5wPoAAAACgPxA+gAAAAKA/gD+QAAAAoD/wQAAAAA"
    "GgYQAMMAAQYJAAAAAgYRABoGEwDDAAEGCQAAAAIGFAAaBhYAwwABBgkAAAACBGoAGgYXAMMAAQYJ"
    "AAAAAgYUABoGGADDAAEGCQAAAAIGEQAaBSkFKgAAABoFnwWgAAAAGgW+BaAAAAAaBTkBIwABBgYA"
    "AAACBhkAGgVdASMAAQYGAAAAAgYZAEoFYAU+AAAASgU9BT4AAABKBWYFPgAAAEoFbQU+AAAASgVy"
    "BT4AAABKBXsFPgAAAEoFhAU+AAAASgWJBT4AAABKBY4FPgAAAEoFkwU+AAAASgWcBT4AAABKBbsF"
    "PgAAAEoFxQU+AAAARQACAAUABgABBhoAAAAhAAEAAQAAAAUqtwABsQAAAAEGGwAAAAoAAgAAAFkA"
    "BABaAAkGHAObAAEGGgAAANEABQAFAAAAVSrGAAoquAAHmQAEsSoSDbgAD7gAFUAfFAAZlJkADyoS"
    "G7gADxQAGbgAHSoSDbgAD7gAFUKyACEfIboAJwAAtgArpwATTLIAISu4ADO6ADkAALYAK7EAAQAM"
    "AEEARAAxAAIGGwAAAEYAEQAAAGkACwBqAAwAbQAPAG4AEgBtABYAbwAeAHAAIQBxACcAcAAqAHMA"
    "LQB0ADAAcwA0AHUAQQB6AEQAdwBFAHgAVAB7Bh0AAAAWAAULAPwAHQT/ABkAAQcBegABBwAxDwAJ"
    "AEYGHgABBhoAAAA/AAQABQAAABYVBJkADbsAPFkSPrcAQL8qHy22AEKwAAAAAgYbAAAADgADAAAA"
    "fwAFAIAADwCDBh0AAAADAAEPAAkAaAYfAAIGGgAAAe4ABwAHAAABHiq2AEhMK8YADCu5AE4BAJkA"
    "B7gAVLAqtgBXTSzGAG8stgBbuQBOAQCaAGMsA7YAYLYAZE67AGpZtwBsOgQDNgUVBS25AG0BAKIA"
    "Ni0VBbkAcwIANgYVBpsAIRUGK7kAdwEAogAWGQQrFQa5AHgCAMAAfLkAfgIAV4QFAaf/xRkEuQBO"
    "AQCaAAYZBLC7AGpZtwBsTizHAAcBpwAHLLYAgjoEAzYFFQUruQB3AQCiAD4ZBMYAIRUFGQS5AHcB"
    "AKIAFRkEFQW5AHgCAMAAhbYAh5kAFS0rFQW5AHgCAMAAfLkAfgIAV4QFAaf/vS25AE4BAJkALCq4"
    "AIo6BRkFxgAhLbsAfFkZBbYAjhkFtgCSGQW2AJUBtwCYuQB+AgBXLbAAAAACBhsAAAB6AB4AAACI"
    "AAEAiQAFAIoAEgCLABYAjQAbAI4AKwCPADQAkAA9AJEASwCSAFUAkwBlAJQAeACRAH4AlwCIAJgA"
    "iwCbAJMAnQChAJ4ArwCfAMQAoADSAKEA5ACeAOoApADzAKwA9ACtAPkArgD+AK8BBQCwARYArwEc"
    "ALQGHQAAAD4ADfwAEgcATwP/ACkABgcASQcATwcAXAcAbgcATwEAADf6AAX5AAz8AA8HAE9DBwBP"
    "/QAEBwBPAS0R+gAFMQYGAAAAAgYgAAkAjACNAAEGGgAAASUAAgAFAAAAoCq2AEhMK8YADCu5AE4B"
    "AJkABQGwKrYAV00sxgA3LLYAW7kATgEAmgArLAO2AGC2AJs+HZsAGB0ruQB3AQCiAA4rHbkAeAIA"
    "wAB8sB2cAAUBsCzHAAcBpwAHLLYAgk4txgA/AzYEFQQruQB3AQCiADEVBC25AHcBAKIAJi0VBLkA"
    "eAIAwACFtgCemQAPKxUEuQB4AgDAAHywhAQBp//KAbAAAAACBhsAAABKABIAAAC5AAEAugAFALsA"
    "EgC8ABQAvgAZAL8AKQDAADIAwQBAAMIASwDEAE8AxQBRAMkAXgDKAGIAywB7AMwAjADNAJgAywCe"
    "ANEGHQAAACMACfwAEgcATwH9ADYHAFwB+gAFB0MHAE/9AAcHAE8BMvoABQAKAKoAqwABBhoAAACV"
    "AAIABQAAAEkcBGA+HSq2AFu5AHcBAKIAOSodtgBgOgQZBLYAmxufACEZBLYAZBuRuQChAgCaABIZ"
    "BLYApRuRuQChAgCZAAUErIQDAaf/wAOsAAAAAgYbAAAAIgAIAAAA1wARANgAGADZACMA2gAyANsA"
    "PwDcAEEA1wBHAN8GHQAAABIABPwABAH8ADoHAGX6AAH6AAUACgELAQwAAQYaAAAAQgADAAQAAAAW"
    "LbYAlZoADCobHLgAqJkABwSnAAQDrAAAAAIGGwAAAA4AAwAAAOYACgDnABUA5gYdAAAABgADEANA"
    "AQAJBiEArwABBhoAAAPoAAYACgAAAk4qK7gArCoruACwKiu1ALMqK7YAV7UAuSoDtQC8Kgm1AMAq"
    "A7UAxCoDtQDIK7YASLkAywEATSy5AM8BAJkAHyy5ANQBAMAAfE4ttgDYxgALKgS1AMinAAan/94q"
    "tADcTSwBtQDgLAG1AOYsA7UA6iwEtQDtLAS1APAsBLUA8ywEtQD2LLgA+Sy0AP3HABEstADmxwAK"
    "LLQBAJkACCoEtQDIK7YAV04txgAPLbYAW7kATgEAmQBkK7YASLkAywEAOgQZBLkAzwEAmQBOGQS5"
    "ANQBAMAAfDoFGQW2AI4stAEDpgAVLBkFtgCStQDtLBkFtgCVtQDwGQW2AI4stAEGpgAVLBkFtgCS"
    "tQDzLBkFtgCVtQD2p/+usSu2AEg6BC0DtgBgOgUZBbYAZDoGAzYHFQcZBrkAbQEAogCaGQYVB7kA"
    "cwIANggVCJsAhBUIGQS5AHcBAKEABqcAdSpZtADAChUIeYG1AMAZBBUIuQB4AgDAAHw6CRUHmgAc"
    "LBkJtgCStQDtLC0VCAMZCbgBCbUA8KcAPBUHBKAANiwZCbYAjrUA4CwZCbYAkrUBDSwtFQgDGQm4"
    "AQm1ARAZCbYA2MYADywZCbYA2LYBE7UA5oQHAaf/YBkFtgCbNgcVB5sAOBUHGQS5AHcBAKIALCoE"
    "tQDEGQQVB7kAeAIAwAB8OggsGQi2AJK1APMsLRUHAxkIuAEJtQD2GQa5ARkBAJkAFywEtQDqLAO1"
    "AO0sA7UA8CwBtQD9LLgA+Sy0AP3HABEstADmxwAKLLQBAJkACCoEtQDIsQAAAAIGGwAAASIASAAA"
    "APoABQD7AAoA/AAPAP0AFwD+ABwA/wAhAQAAJgEHACsBCQBIAQoATwELAFQBDABXAQ4AWgEPAF8B"
    "EABkAREAaQEVAG4BFgBzARcAeAEYAH0BGQCCARoAhgEbAJsBHQCgAR8ApQEgALUBJADWASUA4gEm"
    "AOsBJwD0ASkBAAEqAQkBKwESAS0BFQEuARYBMAEXATEBHAEyASMBMwEqATQBOQE1AUQBNgFVATcB"
    "WAE5AWUBOgFpATsBcwE8AXgBPQGBAT4BkQFAAZcBQQGgAUIBqQFDAbYBRQG+AUYBygE0AdABSgHX"
    "AUsB6AFMAe0BTQHxAU4B+wFPAgQBXQIRAWACGwFlAiABZgIlAWcCKgFoAi8BbgIzAW8CSAFxAk0B"
    "cwYdAAAAYAAU/AA1BwDQIfoAAvwAQAcA4QT8ABQHAFz8AAoHAND8ADMHAHz6AB36AAIA/wAWAAgH"
    "ALQHAEkHAOEHAFwHAE8HAGUHAG4BAAD8ACoB/AA4BwB8+QA4+gAF/ABAAR0YBAAKAPsA/AABBhoA"
    "AAEBAAMAAwAAAJUqtAEaTCq0AQPGACkrtAEeKrQBA7kBJAEAuQEqAgDAATBNLMYADyq0AP3HAAgq"
    "LLUA/Sq0AODGACkrtAEeKrQA4LkBJAEAuQEqAgDAATBNLMYADyq0AObHAAgqLLUA5iq0AQbGADEr"
    "tAEyKrQBBrkBJAEAuQEqAgDAATVNLMYAFyq0AQCaABAqBLUBACostgE3tQE7sQAAAAIGGwAAAEoA"
    "EgAAAYoABQGLAAwBjAAUAY0AIgGOAC0BjwAyAZIAOQGTAEEBlABPAZUAWgGWAF8BmQBmAZoAbgGb"
    "AHwBnACHAZ0AjAGeAJQBoQYdAAAACgAD/AAyBwEfLDQACQYiBiMAAQYaAAAAcQACAAMAAAAvKrQB"
    "P7YBRUwqtAFLtgFFTSvGAA4qtAFOtAFRK7YBVSzGAA4qtAFOtAFRLLYBVbEAAAACBhsAAAAeAAcA"
    "AAGuAAgBrwAQAbAAFAGxAB8BswAjAbQALgG2Bh0AAAAMAAL9AB8HBiQHBiQOAAkGJgYnAAEGGgAA"
    "AHMAAwADAAAANCq0ALlMK8YADyu2AFu5AE4BAJkABQGwKrQAvCu2AFu5AHcBAARkuAFaPSscA7gB"
    "YLYAYLAAAAACBhsAAAAeAAcAAAG6AAUBuwAVAbwAFwG+ABwBvwAmAb4AKgHABh0AAAAJAAL8ABUH"
    "AFwBAAkBZAYoAAEGGgAABMEABgAMAAACcSq0ALlMKrQAs00rxgAZLMYAFSq0ALwrtgBbuQB3AQAE"
    "ZKEABLEqtADcThMBYyq4AWUtuAFpKlm0ALwEYLUAvCsqtAC8tgBgOgQstgBIOgUZBLYAZDoGLQG1"
    "AOAtAbUA5hkGuQEZAQCZABotAbUA/S0EtQDqLQO1AO0tA7UA8KcBKC0DtQDqGQa5AG0BAAWkAB+y"
    "AWyaABkEswFssgAhGQa5AG0BALoBbwAAtgArAzYHFQcZBrkAbQEABbgBWqIA6RkGFQe5AHMCADYI"
    "FQibANMVCBkFuQB3AQChAAanAMQZBRUIuQB4AgDAAHw6CQE6Ciq0AMAKFQh5fwmUmQAHBKcABAM2"
    "CxkJtgDYxgAXFQuaABIZCbYA2LYBEzoKKgS1AMgqWbQAwAoVCHmBtQDAFQeaADstGQm2AI61AQMt"
    "GQq1AP0tFQuaAAsZCbYAkpkABwSnAAQDtQDtLSsVCCq0ALwZCbgBCbUA8KcAOC0ZCbYAjrUA4C0Z"
    "CrUA5i0VC5oACxkJtgCSmQAHBKcABAO1AQ0tKxUIKrQAvBkJuAEJtQEQhAcBp/8NGQS2AJs2BxUH"
    "mwAPFQcZBbkAdwEAoQAQLQG1AQYtA7UBAKcAdRkFFQe5AHgCAMAAfDoILRkItgCOtQEGLSq0AMSa"
    "AAsZCLYAkpkABwSnAAQDtQDzLSsVByq0ALwZCLgBCbUA9hkItgDYxgAkKrQAxJoAHS0EtQEALRkI"
    "tgDYtgFyjbUBOyoEtQDIpwAILQO1AQAqBLUAxC24APkttAD9xwARLbQA5scACi20AQCZAAgqBLUA"
    "yC20ARq2AXYttAEasgF5tQF/LbYBgrEAAAACBhsAAAEeAEcAAAHNAAUBzgAKAc8AFwHRACQB0gAl"
    "AdQAKgHVADEB1gA1AdcAPwHYAEQB2QBJAdoASgHbAE8B3ABWAd0AWwHeAGAB3wBqAeQAbwHlAHQB"
    "5gB5AecAgQHpAIYB6gCXAesAmwHsAKAB7QCqAewArQHwAMAB8QDLAfIA3AHzAN8B9QDjAfYA7QH3"
    "APAB/QEFAf8BEgIAARwCAQEhAgMBLgIEATMCBQE8AgYBQgIHAVgCCAFrAgsBdAIMAXoCDQGQAg4B"
    "oAHwAaYCEwGtAhQBvgIVAcMCFgHLAhgBzwIZAdkCGgHiAhsB+gIcAgoCHgIZAh8CHgIgAisCIQIz"
    "AiMCOAIlAj0CKQJBAioCVgIsAlsCLgJiAi8CbAIxAnACMgYdAAABGgAc/QAkBwBcBwBJAP8AWwAH"
    "BwC0BwBcBwBJBwDhBwBlBwBPBwBuAAAr/AACAfwALgH9ACIHAHwHATBAAfwAHQFuBwDhQwcA4f8A"
    "AAAMBwC0BwBcBwBJBwDhBwBlBwBPBwBuAQEHAHwHATABAAIHAOEBFVwHAOFDBwDh/wAAAAwHALQH"
    "AFwHAEkHAOEHAGUHAE8HAG4BAQcAfAcBMAEAAgcA4QH/ABIACAcAtAcAXAcASQcA4QcAZQcATwcA"
    "bgEAAPoABfwAFwEM/wAmAAkHALQHAFwHAEkHAOEHAGUHAE8HAG4BBwB8AAEHAOFDBwDh/wAAAAkH"
    "ALQHAFwHAEkHAOEHAGUHAE8HAG4BBwB8AAIHAOEBOwT6AAQYBAAJBikGKgABBhoAAABeAAQABAAA"
    "ACksxwALKisBAbYBhbGyAYkqtAGMugGQAAC5AZQDAMABmE4qKywttgGFsQAAAAIGGwAAABoABgAA"
    "AjYABAI3AAsCOAAMAjoAIQI+ACgCPwYdAAAAAwABDAAJBisGLAABBhoAAAC8AAYACAAAAFMruQGa"
    "AQA6BBkEuQDPAQCZAEMZBLkA1AEAOgUZBcABnToGGQa2AZ86BxkHxgAMGQctKrkBowMAKrQA3BkG"
    "tgGpBBkGtgGsGQa2Aa8DtgGyp/+5sQAAAAIGGwAAACoACgAAAkUAGwJGACICRwApAkgALgJJADcC"
    "SwBDAkwATAJLAE8CTQBSAk4GHQAAACcAA/wACAcA0P4ALgcAAgcBnQcBpP8AGgAEBwC0BwGbBwGb"
    "BwACAAAACQQpBCoAAQYaAAADwwALABQAAAH3KrQBtiy2Abq2AcDAAcROLccAFLsBxlkstgG6ugHI"
    "AAC3Acm/LLYByjoEGQTHABS7AcZZLLYBuroBzgAAtwHJvy22Ac/AAdM6BRkEuAHVtAHbNwYZBLYB"
    "3jYILbYB4TcJFgkJlJ4ADhYJFQiFcQmUmQAbuwHGWSy2AboWCRkEuAAzugHlAAC3Acm/FgkVCIVt"
    "NwsZBbYB6LkB7AEANw0ZBbIB76YAXhYNsgHzlJoAVRYGsgH2lJoATC22AfmyAfyUmgBBFguyAf+U"
    "mgA4sgICxgAysgICuAAHmgApKwQstgIFLLYCCLICAgEJuAILmgATK7ICAiy2AgWFLLYCCLYCD7EW"
    "DbgCFRYGuAIVLbYB+bgCFRYLuAIVuAIaOg+yAh1ZOhHCsgIdGQW6AiAAALkBlAMAwAIhOhIZEhkP"
    "tgIjwAF6OhAZEMYACxkQuAAHmQA/GQW2AegWBi22AfkWCwoWCbgCJDoQGRC4AAeaACIZEhkPGRC2"
    "AihXsgIsBGCzAiyyAiwRAICkAAcquAIvGRHDpwALOhMZEcMZE78ZELgAB5kAFLsBxlkstgG6ugIy"
    "AAC3Acm/GQWzAe8WDbMB8xYGswH2LbYB+bMB/BYLswH/GRCzAgIrBCy2AgUstgIIGRABCbgCC5oA"
    "EisZECy2AgWFLLYCCLYCD7EAAgEjAY8BkgAAAZIBlwGSAAAAAgYbAAAA9gA9AAACdgAPAncAEwJ4"
    "ABgCeQAkAnsAKgJ8AC8CfQA0An4AQAKAAEkCgQBTAoIAWgKDAGAChAByAoUAdwKGAIoCiQCSAooA"
    "ngKLALkCjgDVApEA2wKSAN4CkwDqApIA8AKVAPoClgD9ApUBAAKYAQECmgEIApsBFwKaARwCnQEj"
    "Ap4BLQKfATcCoQFDAqIBUAKjAVICpQFYAqYBYAKkAWUCqAFtAqkBdwKqAX8CqwGIAqwBjAKwAZoC"
    "sQGiArIBpwK0AbMCtgG4ArcBvQK4AcICuQHJAroBzgK7AdMCvAHaAr0B4QK8AecCvgHwAr8B8wK+"
    "AfYCwQYdAAAArgAM/AAkBwHE/AAbBwCF/wAxAAkHAOEHAhAHAbsHAcQHAIUHAdMEAQQAABf9AHUE"
    "BAD/AE4ADwcA4QcCEAcBuwcBxAcAhQcB0wQBBAQEBwBPBwF6BwACBwIhAAD6ADv/AAUADgcA4QcC"
    "EAcBuwcBxAcAhQcB0wQBBAQEBwBPAAcAAgABBwAx/wAHAA0HAOEHAhAHAbsHAcQHAIUHAdMEAQQE"
    "BAcATwcBegAAGPsAQgAKAjEA/AABBhoAAAEtAAIABgAAAKwQQDyyAh25AjMBALkCNwEATbICLBuk"
    "AJYsuQDPAQCZAI0suQDUAQDAAjpOLbkCPAEAwAIhtgI/uQI3AQA6BLICLBukAFEZBLkAzwEAmQBH"
    "GQS5ANQBAMACOrkCPAEAwAF6OgUZBLkCQAEAsgIsBGSzAiwZBbICAqYACwGzAe8BswICKrQBGhkF"
    "ugJCAAC2Akan/64tuQI8AQDAAiG2AkmZAAksuQJAAQCn/2mxAAAAAgYbAAAASgASAAACxgADAscA"
    "EQLIACECyQArAsoAPgLLAE8CzABjAs0AagLOAHICzwB6AtAAfgLRAIIC0wCQAtYAkwLXAKIC2ACo"
    "AtoAqwLbBh0AAAAfAAb9ABEBBwDQ/QAsBwI6BwDQ/ABDBwF6+gAQ+QAUAgAJBi0GLgABBhoAAABB"
    "AAIAAgAAABSyAkqaABAEswJKsgAhEwJNtgArsQAAAAIGGwAAABIABAAAAt4ABgLfAAoC4AATAuMG"
    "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"
    "BP8APgAFBwA0BwC0BwDhBAQACQcALAQHADQHADQHADQHADQHADQBAf8ADAAFBwA0BwC0BwDhBAQA"
    "CgcALAQHADQHADQHADQHADQHADQBAQcGNAAKAK4ArwABBhoAAAHsAAUABgAAAOmyAnmaAAuyApYJ"
    "lJoABLErtgKaxwAHAacADyu2Apq5Ap4BAMAANE2nAAVOsRMCtCy2AraaAA4TArkstgK2mgAEsSq0"
    "ANy0ARpOLbYC8DoEGQSyA3umAA6yA36yApaUmwAEsS20AvnGABsttgF2LbIBebUBfy0DtQJeAbMC"
    "YQGzAmQttAJ8tgKEOgUZBcYACxkFuAAHmQAEsRkFEwOBuAAPGQW4Ao6yApa4ApIZBLMDe7IClrMD"
    "frIDgwphswODsgOGmgAQBLMDhrIAIRMDibYAK6cAF04EswJ5sgAhLbgAM7oCmQAAtgArsQAEAA8A"
    "JwAqADEAQQBhANQAMQBiAJcA1AAxAJgA0QDUADEAAgYbAAAAngAnAAAEugAOBLsADwS/ABYEwAAn"
    "BMMAKgTBACsEwgAsBMQAQATFAEEEyABJBMoATwTLAGEEzQBiBNMAaQTUAG0E1QB0BNcAeQTYAH0E"
    "2QCBBNsAhQTcAIoE3QCRBN4AlwTfAJgE4QCdBOIAogTjAKgE4QCrBOQAsATlALYE5gC+BOcAxATo"
    "AMgE6QDRBPEA1ATtANUE7gDZBO8A6ATyBh0AAAAtAA4OAApLBwA0QwcAMfwAAQcANBT9ACAHAR8H"
    "AAIe/AAVBwF6APgAOEIHADETAAkGNgY3AAEGGgAAADUABAACAAAAEh4JlJwACRQDi6cACB4UA41t"
    "rQAAAAIGGwAAAAYAAQAABP8GHQAAAAUAAgxEBAAJBjgGOQABBhoAAAB/AAIAAwAAADoqtAL5TSzB"
    "A4+ZAAoswAOPTCuwKrYBdiq2AvC2A5FMKyq0A5W2A5gqK7UC+SoDtQJeKrIBebUBfyuwAAAAAgYb"
    "AAAAKgAKAAAFEQARBRIAEwUUABcFFQAYBRYAHwUXACcFGAAsBRkAMQUaADgFGwYdAAAAAwABEwAJ"
    "BjoABgABBhoAAABUAAQAAAAAACG4A5yzA5+yA6IJlJoABwmnAAqyA5+yA6JlswOlA7MCdrEAAAAC"
    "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"
    "BhcAeQYcAHoGHgCEBiEAigYiAIsGJACaBiUAngYmAKMGJwCvBikAtgYqAL8GKwDCBikAyAYsAMkG"
    "LgDLBi8A1QYwAN4GMQDhBi4A5AYyBh0AAAAXAAb8AC4HBBH8ACkB+QAhEPwAIwcBxBkACgQ7BDwA"
    "AQYaAAAAhAACAAIAAABBAzwqtAEDxgAOKrQA8JkABxsEgDwqtADgxgAOKrQBEJkABxsFgDwqtAEG"
    "xgAVKrQA9poACiq0AQCZAAcbB4A8G6wAAAACBhsAAAAiAAgAAAY2AAIGNwAQBjgAFAY6ACIGOwAm"
    "Bj0AOwY/AD8GQQYdAAAACQAE/AAUAREUAwAKBDIEMwABBhoAAAA3AAEAAQAAABQqtADqmQAOKrQB"
    "BsYABwSnAAQDrAAAAAIGGwAAAAYAAQAABkgGHQAAAAUAAhJAAQAKAlcCWAABBhoAAANrAA0ACAAA"
    "AU8quAQwPBuaAFcqtADgxwBQKrQA/ccASSq0AObHAEIqtAEAmgA7KrQA7ZoACiq0AP3GAC0qtAEG"
    "xgARKrQA85oACiq0AQCZABgqtADwmQARKrQBBsYAECq0APaaAAkqG7gENLAqtAEaTSy0AvnGACks"
    "tAF/xgASLLQBf7IBebkEOAIAmQATLLQCXiq4BDl+KrgEOZ8ADiy2AXYssgF5tQF/KrQBA8ACok4q"
    "tAEGxwAHAacACiq0AQbAAqI6BCq0AP06BSq0AQA2BhMEPSq4BD8sLRkEKrQBAwO5A04CACq0AQMD"
    "uQNTAgAZBcYABwSnAAQDGQXHAAcLpwAKGQW5AykBABkFxwAHC6cAChkFuQMsAQAZBccABwunAAoZ"
    "BbkDLwEAGQXHAAcLpwAKGQW5AzIBABUGKrQBO7YEQzoHLBAHtQJeKgG1AP0qA7UBABkHsAAAAAIG"
    "GwAAAHIAHAAABkwABQZcAF0GawBjBm0AaAZuAH0GcQCKBnIAjwZzAJUGdwCZBngAoAZ6AKgGfACz"
    "Bn0AvAZ+AMIGfwDIBoAAzwaBANgGggDiBoMA8QaEAQEGhQERBoYBIQaHATcGgQE8BokBQgaKAUcG"
    "iwFMBowGHQAAAZIAE/wAMwEUFAX8ACEHAR8PCvwAEgcCokYHAqL/ADUABwcA4QEHAR8HAqIHAqIH"
    "ATABAAUHAR8HAqIHAqIBAf8AAAAHBwDhAQcBHwcCogcCogcBMAEABgcBHwcCogcCogEBAf8ACAAH"
    "BwDhAQcBHwcCogcCogcBMAEABgcBHwcCogcCogEBAf8ABgAHBwDhAQcBHwcCogcCogcBMAEABwcB"
    "HwcCogcCogEBAQL/AAgABwcA4QEHAR8HAqIHAqIHATABAAcHAR8HAqIHAqIBAQEC/wAGAAcHAOEB"
    "BwEfBwKiBwKiBwEwAQAIBwEfBwKiBwKiAQEBAgL/AAgABwcA4QEHAR8HAqIHAqIHATABAAgHAR8H"
    "AqIHAqIBAQECAv8ABgAHBwDhAQcBHwcCogcCogcBMAEACQcBHwcCogcCogEBAQICAv8ACAAHBwDh"
    "AQcBHwcCogcCogcBMAEACQcBHwcCogcCogEBAQICAv8ABgAHBwDhAQcBHwcCogcCogcBMAEACgcB"
    "HwcCogcCogEBAQICAgIACgQ2BDcAAQYaAAAH7AAOABUAAAMfEwRHKrgEPyq0ARpNG5kACbIBeacA"
    "DSq0AQPAAqK2AqROKrQA4McACbIBeacADSq0AODAAqK2AqQ6BCq0AQbHAAmyAXmnAA0qtAEGwAKi"
    "tgKkOgWyA8sKYbMDyyy2AXYssgF5tQF/G5kACiq0AQanAAcqtAEDOgYZBgO5A04CADYHGQYDuQNT"
    "AgA2CAE6CQE6CgM2CwM2DBMESbgESxMETrgAD7gCbBMEULgAD7gCbDoJEwRSuARLEwRUuAAPuAJs"
    "Og0ZDRMEVrgAD7gCbDoOG5oAHxkOEwRXuAAPCbgEWS0qtAD9KrQA7Sq0APC4BF0ZBLIBebkEOAIA"
    "mgAgGQ4TBFe4AA8KuARZGQQqtADmKrQBDSq0ARC4BF0ZBbIBebkEOAIAmgB1GQ0TBGG4AA+4Amw6"
    "DxkPEwRiuAAPGQW4BGQZDxMEaLgADyq0AQCZAAkUBGqnAA8qtADzmQAHCqcABAm4AB0ZDxMEbLgA"
    "Dyq0APaaAAoqtAEAmQAHCqcABAm4AB0qtAEAmQASGQ8TBG64AA8qtAE7uARwLLYC8LYChDoPGQ8T"
    "BHS4AA8ZDbgEdjoKGQrGABAZCrIBebkEOAIAmQAOuwHGWRMEercByb8ZChMCdLgAD7gCbFcENgu7"
    "AhBZGQq3BHw6EBkQLLQDlbIEfrYEhBkKEwSHuAAPDg4VB4cVCIcOD7gEiSwZELUC+SwquAQ5tQJe"
    "LC21BI0sGQW1BJAsGQS1AX8ENgwqAbUA/SoBtQDmKgO1AQAbmgAIKgS1AO0ZBLIBebkEOAIAmgAI"
    "KgS1AQ0ZBbIBebkEOAIAmgAIKgS1APMZEDoRGQnGACAZCbIBebkEOAIAmgATGQkTBJO4AA+4BJWn"
    "AAU6EhkRsDoNFQuZACMVDJoAHhkKEwSZuAAPuASVGQoTBJu4AA+4BJWnAAU6DrIEnZoAFwSzBJ2y"
    "ACEZDbgAM7oEoAAAtgArAToOGQnGACAZCbIBebkEOAIAmgATGQkTBJO4AA+4BJWnAAU6DxkOsDoT"
    "GQnGACAZCbIBebkEOAIAmgATGQkTBJO4AA+4BJWnAAU6FBkTvwAIAnwChwKKADEAlwJqAo8AMQKb"
    "ArECtAAxAuUC8ALzADEAlwJqAvgAAAKPAtMC+AAAAwwDFwMaADEC+AL6AvgAAAACBhsAAAHKAHIA"
    "AAaYAAcGmQAMBpoAFgabACEGnAAoBp0ALgafADoGoABBBqEARwaiAFMGrABbBq0AXwauAGYGrwBq"
    "BrAAdwaxAIEGsgCLBrMAjga0AJEGtQCUBrYAlwa4AKAGuQCjBrgAqQa5AKwGuACxBroAtAa7ALoG"
    "vAC9BroAwga9AMcGvgDKBr0Azwa/ANMGwADYBsIA3AbBAOwGwADvBsYA/AbHAQEGyQEFBsgBFgbH"
    "ARkGzQEmBs4BKwbPAS4GzgEzBtABQAbSAUgG0wFVBtQBYQbSAWQG2QFpBtoBbAbbAXoG3AF/BtkB"
    "ggbdAYkG3gGOBt8BlQbeAZgG4wGZBuQBoQblAaYG5gGrBuUBsAboAcIG6QHNBvYB2Qb3AdwG+AHn"
    "BvoB8wb8AggG/gIOBv8CFgcAAhsHAQIhBwICJwcDAioHBAIvBwUCNAcGAjkHDQI9Bw4CQgcQAk8H"
    "EQJUBxMCYQcUAmYHFgJqBykCfAcrAocHLQKKBywCjAcWAo8HFwKRBxgCmwcdAqYHHgKxByACtAcf"
    "ArYHIgK8ByMCwAckAtAHJwLTBykC5QcrAvAHLQLzBywC9QcnAvgHKQMMBysDFwctAxoHLAMcBy8G"
    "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"
    "aQB9B2oAhwdrAI0HagCQB20AngduAK8HbwCyB3AAugdxAMgHcgDKB3MAzQdyANAHcADTB3QA3Ad1"
    "AOoHdgDvB3cA9Ad4APgHdwD+B3oBAwd7AQcHegEKB3wBDwd9ARIHfgEXB38BJAd8AScHgAEsB4EB"
    "LweCATQHgwFBB4ABRAeEAUkHhQFOB4cBVAeGAVoHhAFdB4gBYgeJAWcHiwFtB4oBcweIAXYHjAF7"
    "B40BgAePAYYHjgGMB4wBjweQAZQHkQGZB5MBnweSAaUHkAGoB2EBrgecAbEHlgGyB5cBuAeYAbwH"
    "mQHLB50GHQAAAKcADwj8ABIHAG7+ABYHAFwHAXoB/AAqAf0AUQcBegcAhUAHBLT/ABcACgcBegcE"
    "qAcAbgcAXAcBegEBBwF6BwCFBwS0AAIHAXoHAXr/AAcACgcBegcEqAcAbgcAXAcBegEBBwF6BwCF"
    "BwS0AAMHAXoHAXoEC0sHBM78ABUHBM7/AKkABgcBegcEqAcAbgcAXAcBegEAAP8ABQACBwF6BwSo"
    "AABCBwAxGQAKBRsFGAABBhoAAABLAAIAAQAAAA8TBQe4BQm4BQ+wS7gFFbAAAQAAAAkACgAxAAIG"
    "GwAAABYABQAAB8QAAwfFAAYHxAAKB8YACwfHBh0AAAAGAAFKBwAxAAoFUAVRAAEGGgAAAFQABwAD"
    "AAAALLgFGSq5BRwCACq6BSAAALYFI8ABek2yBScsKwS9BStZAwO4BS1TuQUxBACwAAAAAQYbAAAA"
    "FgAFAAAHzQAPB84AFgfQACIH0QAmB9AACgATABQAAgYaAAAAngAGAAMAAABPsgU3KrkFOgIAwAF6"
    "TCvGAAUrsLIFO8cAHBMFP7IFQQS9BUdZA7IFQVO4BUm4BU6zBTuyBTu4BQkquQVSAgC2BVVNsgU3"
    "Kiy5BVoDAFcssAAAAAIGGwAAAC4ACwAAB9UADQfWABEH1wATB9kAGQfaACkH2wAsB9oAMgfeADUH"
    "3wBCB+AATQfhBh0AAAAJAAL8ABMHAXoeBjEAAAAEAAEAMQAKBE0AFAACBhoAAADLAAYAAwAAAG2y"
    "BVsquQU6AgDAAXpMK8YABSuwsgVexwAcEwVhsgVBBL0FR1kDsgVBU7gFSbgFTrMFXrIFXrgFCSq5"
    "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"
    "GQ8ZELYFtRkPv7EAAgAtAJoAqQAxALAAtwC6ADEAAgYbAAAAQgAQAAAIZAAGCGUAHwhmACIIZQAo"
    "CGkALQhqADkIawBFCGwAVAhtAGMIbgByCG8AgQhwAJAIcQCaCHMAqQhpAMYIdAYdAAAAPAAFKP8A"
    "gAAJBwF6BwF6AwMDAwMDBwUKAAEHADH/ABAACgcBegcBegMDAwMDAwcFCgcAMQABBwAxCPkAAgYx"
    "AAAABAABADEACgAXABgAAgYaAAAAXwAGAAIAAAAusgXDxwAiEwVnsgVzBb0FR1kDsgVBU1kEsgVB"
    "U7gFSbgFTrMFw7IFwyortgXGrQAAAAIGGwAAABYABQAACHgABgh5ABwIegAfCHkAJQh9Bh0AAAAD"
    "AAElBjEAAAAEAAEAMRAKBkQGRQABBhoAAAAmAAMAAQAAAA67AcZZKroFyAAAtwHJsAAAAAEGGwAA"
    "AAYAAQAAB84QCgZGA5sAAQYaAAAAJQABAAEAAAAFKrgFybEAAAABBhsAAAAOAAMAAALUAAEC1QAE"
    "AtQQCgZHBkgAAQYaAAAAJgAFAAEAAAAOuwIhWRAQEwXMBLcFzbAAAAABBhsAAAAGAAEAAAKgEAoG"
    "SQZKAAEGGgAAADUABwABAAAAFSqyBdCyBdCyBdayBdYEuAXctgXisAAAAAEGGwAAAA4AAwAAAjsA"
    "DgI9ABECOwAIBksABgABBhoAAAEoAAQAAAAAANC7BeZZtwXouAXpswGJsgAhEwXvtgAruwXxWbcF"
    "87MCHRQF9LMC1RQF9rMDYBQFwbMDZxQF9rMDbQURAIDFBfgCswPlBREAgMUF+AKzA+8FEQCAxQX5"
    "ArMD9gURAIDFBfoCswP9uAX7swUnB70FR1kDsgWUU1kEsgWUU1kFsgWUU1kGsgWUU7gF/7MFnRAG"
    "vQVHWQOyBZRTWQSyBZRTWQWyBZRTWQayBZRTWQeyBZRTWQiyBZRTuAX/swW8uwYDWbcGBbMFN7sG"
    "A1m3BgWzBVuxAAAAAQYbAAAARgARAAAAQwAHAEQADQBPABYCYQAgA6YAJgOnACwDqAAyA6kAOAXQ"
    "AEMF0QBOBdIAWQXTAGQHqABqB6kAjAesALsHsADFB7IAAwZMAAAAAgZNBk4AAAC6ABwGkgABBk8G"
    "kgABBlEGkgABBlMGmAADBlUGVgZZBpIAAQZaBpIAAQZcBpIAAQZeBpgAAwZVBmAGYwaSAAEGZAaY"
    "AAMGZgZnBmYGkgABBmoGkgABBmwGkgABBm4GkgABBnAGkgABBnIGkgABBnQGkgABBnYGkgABBngG"
    "kgABBnoGkgABBnwGkgABBn4GkgABBoAGkgABBoIGkgABBoQGkgABBoYGmAADBogGiQaMBpIAAQaO"
    "BpIAAQaQBp8AAAByAA4AZQBcBqAACQB8AEkGoQAZARQAfAaiABkAtAEfBqMAGAGdBqQGpgAZAbsG"
    "pwapABgCOgErBqoGCQQJBqcGq0AYBBEA4QasABgEqAatBq8AGQUrBTIGsAYJBrEFQgazBgkGtAVC"
    "BrYGCQa3BrkGuwAZ"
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
                patch_encoder_one_in_flight_diag(
                    patch_encoder_in_flight(
                        patch_encoder_depth_clear(data)
                    )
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


def patch_encoder_one_in_flight_diag(data: bytes) -> bytes:
    """DIAGNOSTIC: force one submit in flight (sky/clouds blink).

    Mohamed's build #67 log proves the cross-frame MTLEvent wait
    runs (crossFrameWaits/frame=1.0) and the sky still blinks, so
    per Gemini's plan the next build serialises submits: slot and
    post-commit wait constants in submit() go from 3 back to 1, so
    submit() waits for the command buffer it just committed and no
    two frames ever overlap on the GPU. The in-flight arrays stay
    sized 3 (harmless; only slot 0 is used). If the blink survives
    this, cross-frame races are ruled out and the helper's DIAG
    log points inside the frame. Mohamed's #68 log
    (latestlog-91c3e7ae.txt) did exactly that -- blink survived
    one in flight (submitMs 35-50ms in world) -- but v1 of the
    log spent its 600 passes on the title screen (Animate/GUI/
    Cubemap only, no Sky/Clouds), so v2 arms on the first
    Sky/Clouds descriptor, logs the next 500 world passes with
    attachment identity/hazard/load/store/clear, tracks the
    sky/clouds native addresses (logging pool rotation), and
    logs sampled bindings of those addresses from pushDescriptor
    (the blitSky/blitClouds readers, including descriptor-skip
    suppression) plus encoder/boundary events touching them.
    Remove this wrapper to restore three in flight.
    """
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
    for pc, op, _ in _scan_code(code):
        if op != 0xB4 or struct.unpack(
            ">H", code[pc + 1 : pc + 3]
        )[0] != index_ref:
            continue
        const_pc = pc + 3
        if const_pc + 2 >= len(code):
            continue
        if code[const_pc] in (0x05, 0x06) and code[const_pc + 1] == 0x85 \
                and code[const_pc + 2] in (0x71, 0x65):
            targets.append(const_pc)
        elif code[const_pc] == 0x04 and code[const_pc + 1] == 0x85 \
                and code[const_pc + 2] in (0x71, 0x65):
            pass  # already one in flight
    if targets:
        if len(targets) != 2:
            raise SystemExit(
                "patch-metallum-agent: expected slot and wait "
                f"constants in submit, found {len(targets)}"
            )
        out = bytearray(data)
        for const_pc in targets:
            out[code_start + const_pc] = 0x04  # iconst_1
        data = bytes(out)
    return data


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
    # the two-in-flight version carry iconst_2 + i2l instead.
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
            code[const_pc] == 0x05 and code[const_pc + 1] == 0x85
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
        "wait, perf frame counting, DIAG one submit in flight + "
        "world-armed sky/clouds pass/sampled/encoder log)"
    )


if __name__ == "__main__":
    main()
