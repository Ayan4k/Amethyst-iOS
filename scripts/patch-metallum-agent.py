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
    "yv66vgAAAEUFUQoAAgADBwAEDAAFAAYBABBqYXZhL2xhbmcvT2JqZWN0AQAGPGluaXQ+AQADKClW"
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
    "clBhc3NMYXlvdXQ7SUkpWgkArQCuBwCvDACwALEBAEpjb20vbWV0YWxsdW0vY2xpZW50L21ldGFs"
    "L3JlbmRlci9NZXRhbENvbW1hbmRFbmNvZGVyJE1ldGFsUmVuZGVyUGFzc0hhbmRsZQEACmRlc2Ny"
    "aXB0b3IBADpMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rl"
    "c2NyaXB0b3I7CQCtALMMAFkAtAEANkxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGlu"
    "ZS9SZW5kZXJQYXNzTGF5b3V0OwkArQC2DAC3ALgBABNjdXJyZW50U3VicGFzc0luZGV4AQABSQkA"
    "rQC6DAC7ALwBABBjbGVhcmVkQ29sb3JNYXNrAQABSgkArQC+DAC/AMABAAxkZXB0aENsZWFyZWQB"
    "AAFaCQCtAMIMAMMAxAEACGRlbGVnYXRlAQAyTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL01ldGFsUmVuZGVyUGFzczsJAMYAxwcAyAwAyQDKAQAwY29tL21ldGFsbHVtL2NsaWVudC9t"
    "ZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNzAQASc2Vjb25kQ29sb3JUZXh0dXJlAQA0TGNvbS9t"
    "b2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVRleHR1cmVWaWV3OwkAxgDMDADNAM4B"
    "AAtjbGVhckNvbG9yMgEAFExvcmcvam9tbC9WZWN0b3I0ZmM7CQDGANAMANEAwAEAEmFtZXRoeXN0"
    "Q29sb3VybGVzcwkAxgDTDADUAMABAAljb2xvckxvYWQJAMYA1gwA1wDAAQAKY29sb3JTdG9yZQkA"
    "xgDZDADaAMABAAlkZXB0aExvYWQJAMYA3AwA3QDAAQAKZGVwdGhTdG9yZQoAEADfDADgAOEBABJh"
    "cHBseVBlbmRpbmdDbGVhcnMBADUoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01l"
    "dGFsUmVuZGVyUGFzczspVgsATwDjDADkAOUBAAhpdGVyYXRvcgEAFigpTGphdmEvdXRpbC9JdGVy"
    "YXRvcjsLAOcA6AcA6QwA6gBTAQASamF2YS91dGlsL0l0ZXJhdG9yAQAHaGFzTmV4dAsA5wDsDADt"
    "AO4BAARuZXh0AQAUKClMamF2YS9sYW5nL09iamVjdDsJAMYA8AwA8QDKAQAMY29sb3JUZXh0dXJl"
    "CQDGAPMMAPQAygEADGRlcHRoVGV4dHVyZQoAEAD2DAD3APgBAA5lZmZlY3RpdmVTdG9yZQEAgChM"
    "Y29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvUmVuZGVyUGFzc0xheW91dDtJSUxj"
    "b20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQYXNzRGVzY3JpcHRvciRB"
    "dHRhY2htZW50OylaCQDGAPoMAPsAwAEACnNlY29uZExvYWQJAMYA/QwA/gDAAQALc2Vjb25kU3Rv"
    "cmUKAHwBAAwBAQECAQAKY2xlYXJWYWx1ZQEAUigpTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBp"
    "L2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yJEF0dGFjaG1lbnQkQ2xlYXJWYWx1ZTsKAQQB"
    "BQcBBgwBBwEIAQBOY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFz"
    "c0Rlc2NyaXB0b3IkQXR0YWNobWVudCRDbGVhclZhbHVlAQAFY29sb3IBABYoKUxvcmcvam9tbC9W"
    "ZWN0b3I0ZmM7CwBuAFAJAMYBCwwBDADOAQAKY2xlYXJDb2xvcgkAxgEODAEPARABAA5jb21tYW5k"
    "RW5jb2RlcgEANkxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbW1hbmRF"
    "bmNvZGVyOwkBEgETBwEUDAEVARYBADRjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9N"
    "ZXRhbENvbW1hbmRFbmNvZGVyAQAScGVuZGluZ0NvbG9yQ2xlYXJzAQAPTGphdmEvdXRpbC9NYXA7"
    "CwEYARkHARoMARsBHAEAMmNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVRl"
    "eHR1cmVWaWV3AQAHdGV4dHVyZQEAMigpTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1"
    "cmVzL0dwdVRleHR1cmU7CwEeAR8HASAMASEBIgEADWphdmEvdXRpbC9NYXABAAZyZW1vdmUBACYo"
    "TGphdmEvbGFuZy9PYmplY3Q7KUxqYXZhL2xhbmcvT2JqZWN0OwcBJAEAEm9yZy9qb21sL1ZlY3Rv"
    "cjRmYwkBEgEmDAEnARYBABJwZW5kaW5nRGVwdGhDbGVhcnMHASkBABBqYXZhL2xhbmcvRG91Ymxl"
    "CQDGASsMASwAwAEAEWNsZWFyRGVwdGhFbmFibGVkCgEoAS4MAS8BMAEAC2RvdWJsZVZhbHVlAQAD"
    "KClECQDGATIMATMBNAEAD2NsZWFyRGVwdGhWYWx1ZQEAAUQJATYBNwcBOAwBOQE6AQA1Y29tL21l"
    "dGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxUcmFuc2llbnRNZW1vcnkBABFjcHVCbG9j"
    "a0FsbG9jYXRvcgEAPUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2JhY2tlbmQvdXRpbC9UcmFuc2ll"
    "bnRCbG9ja0FsbG9jYXRvcjsKATwBPQcBPgwBPwFAAQA7Y29tL21vamFuZy9yZW5kZXJwZWFybC9i"
    "YWNrZW5kL3V0aWwvVHJhbnNpZW50QmxvY2tBbGxvY2F0b3IBAAZyb3RhdGUBABYoKUxqYXZhL2xh"
    "bmcvUnVubmFibGU7CQE2AUIMAUMBOgEAEWdwdUJsb2NrQWxsb2NhdG9yCQE2AUUMAUYBEAEAB2Vu"
    "Y29kZXIJARIBSAwBSQFKAQAMZGVzdHJveVF1ZXVlAQA4TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0"
    "YWwvcmVuZGVyL01ldGFsRGVzdHJ1Y3Rpb25RdWV1ZTsKAUwBTQcBTgwAgAFPAQA2Y29tL21ldGFs"
    "bHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxEZXN0cnVjdGlvblF1ZXVlAQAXKExqYXZhL2xh"
    "bmcvUnVubmFibGU7KVYKAVEBUgcBUwwBVAFVAQAOamF2YS9sYW5nL01hdGgBAANtaW4BAAUoSUkp"
    "SQoBUQFXDAFYAVUBAANtYXgKABABWgwBWwDhAQAXbWF0ZXJpYWxpemVQZW5kaW5nQ2xlYXIJABAB"
    "XQwBXgDAAQAWZXh0cmFBdHRhY2htZW50c0xvZ2dlZBIAAgFgDAApAWEBABUoSSlMamF2YS9sYW5n"
    "L1N0cmluZzsKAQQBYwwBZAFlAQAFZGVwdGgBAAMoKUYKARIBZwwBaAAGAQAKZW5kRW5jb2RlcgkB"
    "agFrBwFsDAFtAW4BAB9qYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50AQAETlVMTAEAIUxq"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwkBEgFwDAFxAW4BAB1hbWV0aHlzdFNlY29u"
    "ZENvbG9yQXR0YWNobWVudAoAxgFzDAF0AAYBABZpbnZhbGlkYXRlRW5jb2RlclN0YXRlCgDGAXYM"
    "AXcBeAEAC2JpbmRUZXh0dXJlAQB5KExqYXZhL2xhbmcvU3RyaW5nO0xjb20vbW9qYW5nL3JlbmRl"
    "cnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlVmlldztMY29tL21vamFuZy9yZW5kZXJwZWFy"
    "bC9hcGkvdGV4dHVyZXMvR3B1U2FtcGxlcjspVgkAEAF6DAF7ARYBAA5JTlBVVF9TQU1QTEVSUwkA"
    "xgF9DAF+AX8BAAZkZXZpY2UBAC5MY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0"
    "YWxEZXZpY2U7EgADAYEMAYIBgwEABWFwcGx5AQAfKClMamF2YS91dGlsL2Z1bmN0aW9uL0Z1bmN0"
    "aW9uOwsBHgGFDAGGAYcBAA9jb21wdXRlSWZBYnNlbnQBAEMoTGphdmEvbGFuZy9PYmplY3Q7TGph"
    "dmEvdXRpbC9mdW5jdGlvbi9GdW5jdGlvbjspTGphdmEvbGFuZy9PYmplY3Q7BwGJAQAuY29tL21v"
    "amFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1U2FtcGxlcgsBiwDjBwGMAQAUamF2YS91"
    "dGlsL0NvbGxlY3Rpb24HAY4BADNjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9S"
    "ZW5kZXJQYXNzJERyYXcKAY0BkAwBkQGSAQAXdW5pZm9ybVVwbG9hZGVyQ29uc3VtZXIBACEoKUxq"
    "YXZhL3V0aWwvZnVuY3Rpb24vQmlDb25zdW1lcjsLAZQBlQcBlgwBlwGYAQAdamF2YS91dGlsL2Z1"
    "bmN0aW9uL0JpQ29uc3VtZXIBAAZhY2NlcHQBACcoTGphdmEvbGFuZy9PYmplY3Q7TGphdmEvbGFu"
    "Zy9PYmplY3Q7KVYKAY0BmgwBmwByAQAKaW5kZXhDb3VudAoBjQGdDAGeAHIBAApmaXJzdEluZGV4"
    "CgGNAaAMAaEAcgEACmJhc2VWZXJ0ZXgKAMYBowwBpAGlAQALZHJhd0luZGV4ZWQBAAgoSUlJSUkp"
    "VgkAxgGnDAGoAakBAAh1bmlmb3JtcwEAE0xqYXZhL3V0aWwvSGFzaE1hcDsKAasBrAcBrQwBrgGv"
    "AQBMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxDb21waWxlZFJlbmRlclBp"
    "cGVsaW5lJFJlc291cmNlQmluZGluZwEABG5hbWUBABQoKUxqYXZhL2xhbmcvU3RyaW5nOwoBsQGy"
    "BwGzDAB6ASIBABFqYXZhL3V0aWwvSGFzaE1hcAcBtQEAMWNvbS9tb2phbmcvcmVuZGVycGVhcmwv"
    "YXBpL2J1ZmZlcnMvR3B1QnVmZmVyU2xpY2UHAbcBAB9qYXZhL2xhbmcvSWxsZWdhbFN0YXRlRXhj"
    "ZXB0aW9uEgAEADoKAbYAQQoBqwG7DAG8Ab0BABF0ZXhlbEJ1ZmZlckZvcm1hdAEAKCgpTGNvbS9t"
    "b2phbmcvcmVuZGVycGVhcmwvYXBpL0dwdUZvcm1hdDsSAAUAOgoBtAHADAHBAcIBAAZidWZmZXIB"
    "ADAoKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9idWZmZXJzL0dwdUJ1ZmZlcjsHAcQBAC9j"
    "b20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbEdwdUJ1ZmZlcgoBxgHHBwHIDAHJ"
    "AcoBADNjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUGl4ZWxGb3JtYXQB"
    "AARmcm9tAQBdKExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9HcHVGb3JtYXQ7KUxjb20vbWV0"
    "YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUGl4ZWxGb3JtYXQ7CQHGAcwMAc0AvAEA"
    "BXZhbHVlCgCFAc8MAdAAcgEACWJsb2NrU2l6ZQoBtAHSDAHTAdQBAAZsZW5ndGgBAAMoKUoSAAYB"
    "1gwAKQHXAQA5KExqYXZhL2xhbmcvU3RyaW5nO0pMamF2YS9sYW5nL1N0cmluZzspTGphdmEvbGFu"
    "Zy9TdHJpbmc7CgHDAdkMAdoB2wEADG5hdGl2ZUhhbmRsZQEAIygpTGphdmEvbGFuZy9mb3JlaWdu"
    "L01lbW9yeVNlZ21lbnQ7CwFqAd0MAd4B1AEAB2FkZHJlc3MJABAB4AwB4QHiAQAPZmFzdFRleGVs"
    "QnVmZmVyAQAxTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsR3B1QnVmZmVy"
    "OwkAEAHkDAHlALwBAA9mYXN0VGV4ZWxIYW5kbGUJABAB5wwB6AC8AQAUZmFzdFRleGVsUGl4ZWxG"
    "b3JtYXQKAbQB6gwB6wHUAQAGb2Zmc2V0CQAQAe0MAe4AvAEAD2Zhc3RUZXhlbE9mZnNldAkAEAHw"
    "DAHxALwBAA5mYXN0VGV4ZWxDb3VudAkAEAHzDAH0AW4BAA1mYXN0VGV4ZWxWaWV3CgGrAfYMAfcA"
    "cgEADGJpbmRpbmdJbmRleAoBqwH5DAH6AHIBAAlzdGFnZU1hc2sKABAB/AwB/QH+AQANZGVzY1Vu"
    "Y2hhbmdlZAEAaChMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRl"
    "ckNvbW1hbmRFbmNvZGVyO0lJTGphdmEvbGFuZy9PYmplY3Q7TGphdmEvbGFuZy9PYmplY3Q7Sila"
    "CgIAAgEHAgIMAgMCBAEAPGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExS"
    "ZW5kZXJDb21tYW5kRW5jb2RlcgEACnNldFRleHR1cmUBACYoTGphdmEvbGFuZy9mb3JlaWduL01l"
    "bW9yeVNlZ21lbnQ7SkkpVgoCBgIHBwIIDAA3AgkBAA5qYXZhL2xhbmcvTG9uZwEAEyhKKUxqYXZh"
    "L2xhbmcvTG9uZzsLAE8CCwwAVgIMAQBaKExqYXZhL2xhbmcvT2JqZWN0O0xqYXZhL2xhbmcvT2Jq"
    "ZWN0O0xqYXZhL2xhbmcvT2JqZWN0O0xqYXZhL2xhbmcvT2JqZWN0OylMamF2YS91dGlsL0xpc3Q7"
    "CQAQAg4MAg8BFgEAC1RFWEVMX1ZJRVdTEgAHAYEHAhIBABdqYXZhL3V0aWwvTGlua2VkSGFzaE1h"
    "cAoCEQGyCgAIAhUMAhYCFwEAI21ldGFsbHVtX2NyZWF0ZV9idWZmZXJfdGV4dHVyZV92aWV3AQBJ"
    "KExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0pKSkpKKUxqYXZhL2xhbmcvZm9yZWln"
    "bi9NZW1vcnlTZWdtZW50OwoCEQIZDAIaAhsBAANwdXQBADgoTGphdmEvbGFuZy9PYmplY3Q7TGph"
    "dmEvbGFuZy9PYmplY3Q7KUxqYXZhL2xhbmcvT2JqZWN0OwkAEAIdDAIeALgBAA50ZXhlbFZpZXdD"
    "b3VudAoAEAIgDAIhAOEBAA9ldmljdFRleGVsVmlld3MSAAgAOgsBHgIkDAIlAiYBAAhlbnRyeVNl"
    "dAEAESgpTGphdmEvdXRpbC9TZXQ7CwIoAOMHAikBAA1qYXZhL3V0aWwvU2V0BwIrAQATamF2YS91"
    "dGlsL01hcCRFbnRyeQsCKgItDAIuAO4BAAhnZXRWYWx1ZQoCEQIkCwDnAjEMASEABhIACQIzDAI0"
    "AjUBAANydW4BADcoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KUxqYXZhL2xhbmcv"
    "UnVubmFibGU7CgESAjcMAjgBTwEAD3F1ZXVlRm9yRGVzdHJveQoCEQBQCQAQAjsMAjwAwAEAEnN0"
    "ZW5jaWxDbGVhckxvZ2dlZAgCPgEAV1tBbWV0aHlzdF0gTWV0YWwgY2xlYXJTdGVuY2lsVGV4dHVy"
    "ZSBpZ25vcmVkIChubyBzdGVuY2lsIGNsZWFyIGluIG1ldGFsbHVtIG5hdGl2ZSBwYXRoKQkAEAJA"
    "DAJBAMABAA52aWV3cG9ydExvZ2dlZBIACgJDDAApAkQBABgoSUlJSSlMamF2YS9sYW5nL1N0cmlu"
    "ZzsKABACRgwCRwJIAQAKZW5jb2RlckZvcgEAcihMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9y"
    "ZW5kZXIvTWV0YWxSZW5kZXJQYXNzOylMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIv"
    "bXRsL01UTFJlbmRlckNvbW1hbmRFbmNvZGVyOwkBEgJKDAJLALgBABFhbWV0aHlzdFN0b3JlTWFz"
    "awkAEAJNDAJOAMQBAAhmYXN0UGFzcwkAEAJQDAJRAlIBAAtmYXN0RW5jb2RlcgEAPkxjb20vbWV0"
    "YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUmVuZGVyQ29tbWFuZEVuY29kZXI7CQES"
    "AlQMAlUCVgEADmN1cnJlbnRFbmNvZGVyAQA4TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL210bC9NVExDb21tYW5kRW5jb2RlcjsHAlgBADpjb20vbWV0YWxsdW0vY2xpZW50L21ldGFs"
    "L3JlbmRlci9tdGwvTVRMQmxpdENvbW1hbmRFbmNvZGVyCgESAloMAlsCXAEADWNvbW1hbmRCdWZm"
    "ZXIBADkoKUxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQ29tbWFuZEJ1"
    "ZmZlcjsKAl4CXwcCYAwCYQJiAQA1Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRs"
    "L01UTENvbW1hbmRCdWZmZXIBABZtYWtlQmxpdENvbW1hbmRFbmNvZGVyAQA+KClMY29tL21ldGFs"
    "bHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTEJsaXRDb21tYW5kRW5jb2RlcjsJARICZAwC"
    "ZQFuAQAFZmVuY2UKAlcCZwwCaAJpAQAMd2FpdEZvckZlbmNlAQAkKExqYXZhL2xhbmcvZm9yZWln"
    "bi9NZW1vcnlTZWdtZW50OylWCQAQAmsMAmwAvAEACXBlcmZEcmF3cwUAAAAAAAAP/woAIgJwDAJx"
    "AdQBAAhuYW5vVGltZQkAEAJzDAJ0ALwBAA9wZXJmV2luZG93U3RhcnQFAAAAADuaygAJABACeAwC"
    "eQC8AQAMcGVyZkVuY29kZXJzCQAQAnsMAnwAvAEADHBlcmZEZXNjUHVzaAkAEAJ+DAJ/ALwBAAxw"
    "ZXJmRGVzY1NraXASAAsCgQwAKQKCAQAYKEpKSkopTGphdmEvbGFuZy9TdHJpbmc7CQDGAoQMAoUC"
    "hgEAEGNvbXBpbGVkUGlwZWxpbmUBAD5MY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIv"
    "TWV0YWxDb21waWxlZFJlbmRlclBpcGVsaW5lOwoAEAKIDAKJAAYBAAhwZXJmVGljawkAEAKLDAKM"
    "AlIBAAtkZXNjRW5jb2RlcgkAEAKODAKPApABAAlkZXNjVmFsdWUBABNbTGphdmEvbGFuZy9PYmpl"
    "Y3Q7CgKSApMHApQMApUClgEAEGphdmEvdXRpbC9BcnJheXMBAARmaWxsAQAoKFtMamF2YS9sYW5n"
    "L09iamVjdDtMamF2YS9sYW5nL09iamVjdDspVgkAEAKYDAKZApABAApkZXNjVmFsdWUyCgKSApsM"
    "ApwCnQEABmNvcHlPZgEAKShbTGphdmEvbGFuZy9PYmplY3Q7SSlbTGphdmEvbGFuZy9PYmplY3Q7"
    "CQAQAp8MAqACoQEACmRlc2NPZmZzZXQBAAJbSgoCkgKjDAKcAqQBAAcoW0pJKVtKCQAQAqYMAqcC"
    "qAEACWRlc2NTdGFnZQEAAltJCgKSAqoMApwCqwEAByhbSUkpW0kKAasCrQwCrgKvAQAEa2luZAEA"
    "TSgpTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tcGlsZWRSZW5kZXJQ"
    "aXBlbGluZSRSZXNvdXJjZUtpbmQ7CQKxArIHArMMArQCtQEASWNvbS9tZXRhbGx1bS9jbGllbnQv"
    "bWV0YWwvcmVuZGVyL01ldGFsQ29tcGlsZWRSZW5kZXJQaXBlbGluZSRSZXNvdXJjZUtpbmQBAA1T"
    "QU1QTEVEX0lNQUdFAQBLTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29t"
    "cGlsZWRSZW5kZXJQaXBlbGluZSRSZXNvdXJjZUtpbmQ7CQDGArcMArgBqQEACHNhbXBsZXJzBwK6"
    "AQBGY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNzJFRleHR1"
    "cmVWaWV3QW5kU2FtcGxlchIADAA6CgK5AI8KArkCvgwCvwLAAQAHc2FtcGxlcgEAMigpTGNvbS9t"
    "b2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVNhbXBsZXI7BwLCAQA0Y29tL21ldGFs"
    "bHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxHcHVUZXh0dXJlVmlldwoCwQHZBwLFAQAwY29t"
    "L21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxHcHVTYW1wbGVyCgLEAdkKAgACyAwC"
    "yQLKAQAUc2V0VGV4dHVyZUFuZFNhbXBsZXIBAEcoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNl"
    "Z21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7SkkpVgkCsQLMDALNArUBAAxU"
    "RVhFTF9CVUZGRVIKABACzwwC0ALRAQAZcHVzaFRleGVsQnVmZmVyRGVzY3JpcHRvcgEAwShMY29t"
    "L21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNzO0xjb20vbWV0YWxs"
    "dW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUmVuZGVyQ29tbWFuZEVuY29kZXI7TGNvbS9t"
    "ZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tcGlsZWRSZW5kZXJQaXBlbGluZSRS"
    "ZXNvdXJjZUJpbmRpbmc7KVYSAA0AOgoCAALUDALVAtYBAAlzZXRCdWZmZXIBACcoTGphdmEvbGFu"
    "Zy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7SkpJKVYKABAC2AwC2QLaAQAKY29sb3VybGVzcwEANShM"
    "Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNzOylaCgAQAtwM"
    "At0C3gEACm1ydEVuY29kZXIBAHMoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01l"
    "dGFsUmVuZGVyUGFzcztaKUxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRM"
    "UmVuZGVyQ29tbWFuZEVuY29kZXI7CwFqAuAMAuEAgQEABmVxdWFscwoAEALjDALkAuUBAAlzdG9y"
    "ZU1hc2sBADUoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFz"
    "czspSQsBGALnDALoAukBAAhnZXRXaWR0aAEABChJKUkLARgC6wwC7ALpAQAJZ2V0SGVpZ2h0CwEj"
    "Au4MAu8BZQEAAXgLASMC8QwC8gFlAQABeQsBIwL0DAL1AWUBAAF6CwEjAvcMAvgBZQEAAXcKARIC"
    "+gwC+wL8AQAUcmVuZGVyQ29tbWFuZEVuY29kZXIBALUoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0"
    "YWwvcmVuZGVyL01ldGFsR3B1VGV4dHVyZVZpZXc7TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwv"
    "cmVuZGVyL01ldGFsR3B1VGV4dHVyZVZpZXc7SUlaRkZGRlpEKUxjb20vbWV0YWxsdW0vY2xpZW50"
    "L21ldGFsL3JlbmRlci9tdGwvTVRMUmVuZGVyQ29tbWFuZEVuY29kZXI7CAL+AQARTlNBdXRvcmVs"
    "ZWFzZVBvb2wKABADAAwDAQAUAQAJb2JqY0NsYXNzCAMDAQAFYWxsb2MKABADBQwDBgMHAQAJbXNn"
    "U2VuZElkAQBlKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9y"
    "ZWlnbi9NZW1vcnlTZWdtZW50OylMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDsIAwkB"
    "AARpbml0CAMLAQAXTVRMUmVuZGVyUGFzc0Rlc2NyaXB0b3IIAw0BABRyZW5kZXJQYXNzRGVzY3Jp"
    "cHRvcggAaAgDEAEAGW9iamVjdEF0SW5kZXhlZFN1YnNjcmlwdDoKABADEgwDEwMUAQANbXNnU2Vu"
    "ZElkTG9uZwEAZihMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMamF2YS9sYW5nL2Zv"
    "cmVpZ24vTWVtb3J5U2VnbWVudDtKKUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwoA"
    "EAMWDAMXAxgBABNjb25maWd1cmVBdHRhY2htZW50AQBbKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1v"
    "cnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xvcmcvam9tbC9WZWN0"
    "b3I0ZmM7WlopVggAjAgDGwEAC3NldFRleHR1cmU6CgAQAx0MAx4DHwEADW1zZ1NlbmRWb2lkSWQB"
    "AGYoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01l"
    "bW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KVYIAyEBAA5zZXRM"
    "b2FkQWN0aW9uOgUAAAAAAAAAAggDJQEAD3NldFN0b3JlQWN0aW9uOggDJwEADnNldENsZWFyRGVw"
    "dGg6CgAQAykMAyoDKwEAEW1zZ1NlbmRWb2lkRG91YmxlAQBGKExqYXZhL2xhbmcvZm9yZWlnbi9N"
    "ZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0QpVgoCXgMtDAMu"
    "AdsBAAZoYW5kbGUIAzABACNyZW5kZXJDb21tYW5kRW5jb2RlcldpdGhEZXNjcmlwdG9yOgoAEAMy"
    "DAMzAzQBAAttc2dTZW5kSWRJZAEAhihMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtM"
    "amF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5"
    "U2VnbWVudDspTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7CAM2AQAvcmVuZGVyQ29t"
    "bWFuZEVuY29kZXJXaXRoRGVzY3JpcHRvciByZXR1cm5lZCBuaWwIAzgBAAZyZXRhaW4KAgADOgwA"
    "BQJpCQM8Az0HAz4MAz8DQAEANGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9N"
    "VExSZW5kZXJTdGFnZXMBABFWZXJ0ZXhBbmRGcmFnbWVudAEANkxjb20vbWV0YWxsdW0vY2xpZW50"
    "L21ldGFsL3JlbmRlci9tdGwvTVRMUmVuZGVyU3RhZ2VzOwoCAANCDAJoA0MBAFooTGphdmEvbGFu"
    "Zy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVy"
    "L210bC9NVExSZW5kZXJTdGFnZXM7KVYIA0UBAAxzZXRWaWV3cG9ydDoKABADRwwDSANJAQATbXNn"
    "U2VuZFZvaWRWaWV3cG9ydAEASyhMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMamF2"
    "YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtEREREREQpVgkBEgNLDANMAW4BABVyZW5kZXJD"
    "b2xvckF0dGFjaG1lbnQJARIDTgwDTwFuAQAVcmVuZGVyRGVwdGhBdHRhY2htZW50CANRAQAFZHJh"
    "aW4KABADUwwDVANVAQALbXNnU2VuZFZvaWQBAEUoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNl"
    "Z21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KVYIA1cBAAtlbmRFbmNvZGlu"
    "ZwgDWQEAB3JlbGVhc2UJABADWwwDXADAAQAQbXJ0RW5jb2RlckxvZ2dlZBIADgA6CANfAQAOc2V0"
    "Q2xlYXJDb2xvcjoKABADYQwDYgNjAQAVbXNnU2VuZFZvaWRDbGVhckNvbG9yAQBJKExqYXZhL2xh"
    "bmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50"
    "O0REREQpVgoDZQNmBwNnDABiA2gBAEVjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGlu"
    "ZS9Db21waWxlZFJlbmRlclBpcGVsaW5lJENyZWF0ZUluZm8BAEAoKUxjb20vbW9qYW5nL3JlbmRl"
    "cnBlYXJsL2FwaS9waXBlbGluZS9SZW5kZXJQYXNzTGF5b3V0JFN1YnBhc3M7CgBlA2oMA2sAWgEA"
    "EHJlbmRlclBhc3NMYXlvdXQIA20BAA9zZXRQaXhlbEZvcm1hdDoKA2UDbwwDcABNAQARY29sb3JU"
    "YXJnZXRTdGF0ZXMHA3IBADRjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9Db2xv"
    "clRhcmdldFN0YXRlCAN0AQANc2V0V3JpdGVNYXNrOgkDdgN3BwN4DAN5A3oBADZjb20vbWV0YWxs"
    "dW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQ29sb3JXcml0ZU1hc2sBAANBbGwBADhMY29t"
    "L21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTENvbG9yV3JpdGVNYXNrOwkDdgHM"
    "CgNxA30MA34AcgEACXdyaXRlTWFzawoDdgOADAHJA4EBAAQoSSlKCgNxA4MMA4QDhQEADWJsZW5k"
    "RnVuY3Rpb24BABYoKUxqYXZhL3V0aWwvT3B0aW9uYWw7CgOHA4gHA4kMA4oBIgEAEmphdmEvdXRp"
    "bC9PcHRpb25hbAEABm9yRWxzZQcDjAEAMWNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVs"
    "aW5lL0JsZW5kRnVuY3Rpb24IA44BABNzZXRCbGVuZGluZ0VuYWJsZWQ6CAOQAQAVc2V0UmdiQmxl"
    "bmRPcGVyYXRpb246CgOSA5MHA5QMA5UDlgEANmNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL210bC9NVExCbGVuZE9wZXJhdGlvbgEABnZhbHVlcwEAOygpW0xjb20vbWV0YWxsdW0vY2xp"
    "ZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQmxlbmRPcGVyYXRpb247CgOLA5gMAQcDmQEANSgpTGNv"
    "bS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL0JsZW5kRXF1YXRpb247CgObA5wHA50M"
    "A54DnwEAMWNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL0JsZW5kRXF1YXRpb24B"
    "AAJvcAEALygpTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL0JsZW5kT3A7CgOh"
    "A6IHA6MMA6QAcgEAK2NvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL0JsZW5kT3AB"
    "AAdvcmRpbmFsCQOSAcwIA6cBABdzZXRBbHBoYUJsZW5kT3BlcmF0aW9uOgoDiwOpDAOqA5kBAAVh"
    "bHBoYQgDrAEAGHNldFNvdXJjZVJHQkJsZW5kRmFjdG9yOgoDmwOuDAOvA7ABAAxzb3VyY2VGYWN0"
    "b3IBADMoKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZEZhY3RvcjsK"
    "A7IDswcDtAwByQO1AQAzY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTEJs"
    "ZW5kRmFjdG9yAQBoKExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZEZh"
    "Y3RvcjspTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExCbGVuZEZhY3Rv"
    "cjsJA7IBzAgDuAEAHXNldERlc3RpbmF0aW9uUkdCQmxlbmRGYWN0b3I6CgObA7oMA7sDsAEACmRl"
    "c3RGYWN0b3IIA70BABpzZXRTb3VyY2VBbHBoYUJsZW5kRmFjdG9yOggDvwEAH3NldERlc3RpbmF0"
    "aW9uQWxwaGFCbGVuZEZhY3RvcjoJABADwQwDwgDAAQARbXJ0UGlwZWxpbmVMb2dnZWQSAA8AOggD"
    "xQEAD2xpYm9iamMuQS5keWxpYgsDxwPIBwPJDAPKA8sBABdqYXZhL2xhbmcvZm9yZWlnbi9BcmVu"
    "YQEABmdsb2JhbAEAGygpTGphdmEvbGFuZy9mb3JlaWduL0FyZW5hOwsDzQPOBwPPDAPQA9EBAB5q"
    "YXZhL2xhbmcvZm9yZWlnbi9TeW1ib2xMb29rdXABAA1saWJyYXJ5TG9va3VwAQBNKExqYXZhL2xh"
    "bmcvU3RyaW5nO0xqYXZhL2xhbmcvZm9yZWlnbi9BcmVuYTspTGphdmEvbGFuZy9mb3JlaWduL1N5"
    "bWJvbExvb2t1cDsLA80D0wwD1APVAQAMbG9hZGVyTG9va3VwAQAiKClMamF2YS9sYW5nL2ZvcmVp"
    "Z24vU3ltYm9sTG9va3VwOwoAEAPXDAPYA9UBAApvYmpjTG9va3VwCwPNA9oMA9sD3AEABGZpbmQB"
    "ACgoTGphdmEvbGFuZy9TdHJpbmc7KUxqYXZhL3V0aWwvT3B0aW9uYWw7EgAQA94MAHoD3wEAMShM"
    "amF2YS9sYW5nL1N0cmluZzspTGphdmEvdXRpbC9mdW5jdGlvbi9TdXBwbGllcjsKA4cD4QwD4gPj"
    "AQALb3JFbHNlVGhyb3cBADEoTGphdmEvdXRpbC9mdW5jdGlvbi9TdXBwbGllcjspTGphdmEvbGFu"
    "Zy9PYmplY3Q7CQAQA+UMA+YD5wEABkxJTktFUgEAGkxqYXZhL2xhbmcvZm9yZWlnbi9MaW5rZXI7"
    "BwPpAQAfamF2YS9sYW5nL2ZvcmVpZ24vTGlua2VyJE9wdGlvbgsD6APrDAPsA+0BAAhjcml0aWNh"
    "bAEAJChaKUxqYXZhL2xhbmcvZm9yZWlnbi9MaW5rZXIkT3B0aW9uOwsD7wPwBwPxDAPyA/MBABhq"
    "YXZhL2xhbmcvZm9yZWlnbi9MaW5rZXIBAA5kb3duY2FsbEhhbmRsZQEAiihMamF2YS9sYW5nL2Zv"
    "cmVpZ24vTWVtb3J5U2VnbWVudDtMamF2YS9sYW5nL2ZvcmVpZ24vRnVuY3Rpb25EZXNjcmlwdG9y"
    "O1tMamF2YS9sYW5nL2ZvcmVpZ24vTGlua2VyJE9wdGlvbjspTGphdmEvbGFuZy9pbnZva2UvTWV0"
    "aG9kSGFuZGxlOwkAEAP1DAP2ARYBAAlTRUxFQ1RPUlMLAR4BsgkAEAP5DAP6A/sBABJyZWdpc3Rl"
    "ck5hbWVIYW5kbGUBAB9MamF2YS9sYW5nL2ludm9rZS9NZXRob2RIYW5kbGU7CAP9AQAQc2VsX3Jl"
    "Z2lzdGVyTmFtZQkD/wQABwQBDAQCBAMBAB1qYXZhL2xhbmcvZm9yZWlnbi9WYWx1ZUxheW91dAEA"
    "B0FERFJFU1MBACFMamF2YS9sYW5nL2ZvcmVpZ24vQWRkcmVzc0xheW91dDsHBAUBAB5qYXZhL2xh"
    "bmcvZm9yZWlnbi9NZW1vcnlMYXlvdXQLBAcECAcECQwAVgQKAQAkamF2YS9sYW5nL2ZvcmVpZ24v"
    "RnVuY3Rpb25EZXNjcmlwdG9yAQBpKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlMYXlvdXQ7W0xq"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlMYXlvdXQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9GdW5jdGlv"
    "bkRlc2NyaXB0b3I7CgAQBAwMBA0EDgEACGRvd25jYWxsAQBZKExqYXZhL2xhbmcvU3RyaW5nO0xq"
    "YXZhL2xhbmcvZm9yZWlnbi9GdW5jdGlvbkRlc2NyaXB0b3I7KUxqYXZhL2xhbmcvaW52b2tlL01l"
    "dGhvZEhhbmRsZTsLA8cEEAwEEQAUAQAMYWxsb2NhdGVGcm9tCgQTBBQHBBUMBBYEFwEAHWphdmEv"
    "bGFuZy9pbnZva2UvTWV0aG9kSGFuZGxlAQALaW52b2tlRXhhY3QBAEQoTGphdmEvbGFuZy9mb3Jl"
    "aWduL01lbW9yeVNlZ21lbnQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwsBHgIZ"
    "CQAQBBoMBBsBFgEAB0NMQVNTRVMJABAEHQwEHgP7AQAOZ2V0Q2xhc3NIYW5kbGUIBCABAA1vYmpj"
    "X2dldENsYXNzEgARADoJABAEIwwEJAP7AQAPbXNnU2VuZElkSGFuZGxlCAQmAQAMb2JqY19tc2dT"
    "ZW5kCgQTBCgMBBYDBwkAEAQqDAQrA/sBABFtc2dTZW5kSWRJZEhhbmRsZQoEEwQtDAQWAzQJABAE"
    "LwwEMAP7AQATbXNnU2VuZElkTG9uZ0hhbmRsZQkD/wQyDAQzBDQBAAlKQVZBX0xPTkcBACZMamF2"
    "YS9sYW5nL2ZvcmVpZ24vVmFsdWVMYXlvdXQkT2ZMb25nOwoEEwQ2DAQWAxQJABAEOAwEOQP7AQAR"
    "bXNnU2VuZFZvaWRIYW5kbGULBAcEOwwEPAQ9AQAGb2ZWb2lkAQBJKFtMamF2YS9sYW5nL2ZvcmVp"
    "Z24vTWVtb3J5TGF5b3V0OylMamF2YS9sYW5nL2ZvcmVpZ24vRnVuY3Rpb25EZXNjcmlwdG9yOwoE"
    "EwQ/DAQWA1UJABAEQQwEQgP7AQATbXNnU2VuZFZvaWRJZEhhbmRsZQoEEwREDAQWAx8JABAERgwE"
    "RwP7AQAVbXNnU2VuZFZvaWRMb25nSGFuZGxlCgQTBEkMBBYAIAkAEARLDARMA/sBABdtc2dTZW5k"
    "Vm9pZERvdWJsZUhhbmRsZQkD/wRODARPBFABAAtKQVZBX0RPVUJMRQEAKExqYXZhL2xhbmcvZm9y"
    "ZWlnbi9WYWx1ZUxheW91dCRPZkRvdWJsZTsKBBMEUgwEFgMrCQAQBFQMBFUD+wEAG21zZ1NlbmRW"
    "b2lkQ2xlYXJDb2xvckhhbmRsZQkAEARXDARYBFkBAAtDTEVBUl9DT0xPUgEAIExqYXZhL2xhbmcv"
    "Zm9yZWlnbi9NZW1vcnlMYXlvdXQ7CwPHBFsMBFwDywEACm9mQ29uZmluZWQLA8cEXgwEXwRgAQAI"
    "YWxsb2NhdGUBAEMoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeUxheW91dDspTGphdmEvbGFuZy9m"
    "b3JlaWduL01lbW9yeVNlZ21lbnQ7CwFqBGIMBGMEZAEAA3NldAEALShMamF2YS9sYW5nL2ZvcmVp"
    "Z24vVmFsdWVMYXlvdXQkT2ZEb3VibGU7SkQpVgUAAAAAAAAACAUAAAAAAAAAEAUAAAAAAAAAGAsD"
    "xwRsDARtAAYBAAVjbG9zZQoAMQRvDARwBHEBAA1hZGRTdXBwcmVzc2VkAQAYKExqYXZhL2xhbmcv"
    "VGhyb3dhYmxlOylWCQAQBHMMBHQD+wEAGW1zZ1NlbmRWb2lkVmlld3BvcnRIYW5kbGUJABAEdgwE"
    "dwRZAQAIVklFV1BPUlQFAAAAAAAAACAFAAAAAAAAACgJABAEfQwEfgP7AQARbXNnU2VuZExvbmdI"
    "YW5kbGUKBBMEgAwEFgAYEgASADoKAAgEgwwEhAJpAQAXbWV0YWxsdW1fcmVsZWFzZV9vYmplY3QE"
    "P0AAAAoCEQSHDAAFBIgBAAYoSUZaKVYJBIoEiwcEjAwEjQSOAQAvY29tL21vamFuZy9yZW5kZXJw"
    "ZWFybC9hcGkvdGV4dHVyZXMvQWRkcmVzc01vZGUBAA1DTEFNUF9UT19FREdFAQAxTGNvbS9tb2ph"
    "bmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0FkZHJlc3NNb2RlOwkEkASRBwSSDASTBJQBAC5j"
    "b20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9GaWx0ZXJNb2RlAQAHTkVBUkVTVAEA"
    "MExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9GaWx0ZXJNb2RlOwoElgSXBwSY"
    "DASZBJoBABhqYXZhL3V0aWwvT3B0aW9uYWxEb3VibGUBAAVlbXB0eQEAHCgpTGphdmEvdXRpbC9P"
    "cHRpb25hbERvdWJsZTsKAEMEnAwEnQSeAQANY3JlYXRlU2FtcGxlcgEBDyhMY29tL21vamFuZy9y"
    "ZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvQWRkcmVzc01vZGU7TGNvbS9tb2phbmcvcmVuZGVycGVh"
    "cmwvYXBpL3RleHR1cmVzL0FkZHJlc3NNb2RlO0xjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90"
    "ZXh0dXJlcy9GaWx0ZXJNb2RlO0xjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9G"
    "aWx0ZXJNb2RlO0lMamF2YS91dGlsL09wdGlvbmFsRG91YmxlOylMY29tL21vamFuZy9yZW5kZXJw"
    "ZWFybC9hcGkvdGV4dHVyZXMvR3B1U2FtcGxlcjsHBKABABVqYXZhL3V0aWwvV2Vha0hhc2hNYXAK"
    "BJ8AAwoEowSkBwSlDASmBKcBABVqYXZhL3V0aWwvQ29sbGVjdGlvbnMBAA9zeW5jaHJvbml6ZWRN"
    "YXABACAoTGphdmEvdXRpbC9NYXA7KUxqYXZhL3V0aWwvTWFwOwgEqQEAg1tBbWV0aHlzdF0gTWV0"
    "YWwgaGVscGVyOiBleHBsaWNpdC1kZXB0aCBpbnZhcmlhbmNlIG9uLCB0ZXhlbCBmYXN0IHBhdGgs"
    "IGRyYXdhYmxlIGNvdW50IDMsIGV4cGxpY2l0IHBhc3MgYm91bmRhcmllcywgZGVzY3JpcHRvciBz"
    "a2lwBwSrAQAZamF2YS91dGlsL0lkZW50aXR5SGFzaE1hcAoEqgADCwPvBK4MBK8EsAEADG5hdGl2"
    "ZUxpbmtlcgEAHCgpTGphdmEvbGFuZy9mb3JlaWduL0xpbmtlcjsLBAQEsgwEswS0AQAMc3RydWN0"
    "TGF5b3V0AQBDKFtMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0OylMamF2YS9sYW5nL2Zv"
    "cmVpZ24vU3RydWN0TGF5b3V0OwcEtgEAJmphdmEvdXRpbC9jb25jdXJyZW50L0NvbmN1cnJlbnRI"
    "YXNoTWFwCgS1AAMBAAlTaWduYXR1cmUBAG9MamF2YS91dGlsL01hcDxMY29tL21ldGFsbHVtL2Ns"
    "aWVudC9tZXRhbC9yZW5kZXIvTWV0YWxEZXZpY2U7TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBp"
    "L3RleHR1cmVzL0dwdVNhbXBsZXI7PjsBAA9NQVhfVEVYRUxfVklFV1MBAA1Db25zdGFudFZhbHVl"
    "AwAAAIABAKBMamF2YS91dGlsL01hcDxMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIv"
    "TWV0YWxHcHVCdWZmZXI7TGphdmEvdXRpbC9MaW5rZWRIYXNoTWFwPExqYXZhL3V0aWwvTGlzdDxM"
    "amF2YS9sYW5nL0xvbmc7PjtMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDs+Oz47AQAO"
    "TE9BRF9ET05UX0NBUkUFAAAAAAAAAAABAARMT0FEBQAAAAAAAAABAQAKTE9BRF9DTEVBUgEABVNU"
    "T1JFAQAPU1RPUkVfRE9OVF9DQVJFAQBETGphdmEvdXRpbC9NYXA8TGphdmEvbGFuZy9TdHJpbmc7"
    "TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7PjsBAARDb2RlAQAPTGluZU51bWJlclRh"
    "YmxlAQAXc2V0TWF4aW11bURyYXdhYmxlQ291bnQBAA1TdGFja01hcFRhYmxlAQCEKExjb20vbWV0"
    "YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbERldmljZTtKTGphdmEvdXRpbC9mdW5jdGlv"
    "bi9Cb29sZWFuU3VwcGxpZXI7WilMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvZGV2aWNlL0dw"
    "dVN1cmZhY2U7AQBMKExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQ"
    "YXNzRGVzY3JpcHRvcjspTGphdmEvdXRpbC9MaXN0OwEAkyhMY29tL21vamFuZy9yZW5kZXJwZWFy"
    "bC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0b3I7KUxqYXZhL3V0aWwvTGlzdDxMY29t"
    "L21vamFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0b3IkQXR0"
    "YWNobWVudDs+OwEADHJlZ2lzdGVyUGFzcwEAiShMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9y"
    "ZW5kZXIvTWV0YWxDb21tYW5kRW5jb2RlciRNZXRhbFJlbmRlclBhc3NIYW5kbGU7TGNvbS9tb2ph"
    "bmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yOylWAQAPcm90"
    "YXRlVHJhbnNpZW50AQA6KExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFRy"
    "YW5zaWVudE1lbW9yeTspVgcE1AEAEmphdmEvbGFuZy9SdW5uYWJsZQEADWFjdGl2ZVN1YnBhc3MB"
    "AIwoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tbWFuZEVuY29kZXIk"
    "TWV0YWxSZW5kZXJQYXNzSGFuZGxlOylMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxp"
    "bmUvUmVuZGVyUGFzc0xheW91dCRTdWJwYXNzOwEAC25leHRTdWJwYXNzAQBPKExjb20vbWV0YWxs"
    "dW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbW1hbmRFbmNvZGVyJE1ldGFsUmVuZGVyUGFz"
    "c0hhbmRsZTspVgEAE2JpbmRJbnB1dEF0dGFjaG1lbnQBAHsoTGNvbS9tZXRhbGx1bS9jbGllbnQv"
    "bWV0YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFzcztMamF2YS9sYW5nL1N0cmluZztMY29tL21vamFu"
    "Zy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1VGV4dHVyZVZpZXc7KVYBABNkcmF3TXVsdGlw"
    "bGVJbmRleGVkAQCNKExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbW1h"
    "bmRFbmNvZGVyJE1ldGFsUmVuZGVyUGFzc0hhbmRsZTtMamF2YS91dGlsL0NvbGxlY3Rpb247TGph"
    "dmEvdXRpbC9Db2xsZWN0aW9uO0xqYXZhL2xhbmcvT2JqZWN0OylWAQAMY2xlYXJTdGVuY2lsAQA0"
    "KExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlO0IpVgEAC3Nl"
    "dFZpZXdwb3J0AQA5KExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFJlbmRl"
    "clBhc3M7SUlJSSlWAQAJY2xvc2VQYXNzAQALYmxpdEVuY29kZXIBAHQoTGNvbS9tZXRhbGx1bS9j"
    "bGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tbWFuZEVuY29kZXI7KUxjb20vbWV0YWxsdW0vY2xp"
    "ZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQmxpdENvbW1hbmRFbmNvZGVyOwEADXJlbmRlckVuY29k"
    "ZXIBAA5wdXNoRGVzY3JpcHRvcgEACkV4Y2VwdGlvbnMBAApzYW1lSGFuZGxlAQBFKExqYXZhL2xh"
    "bmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50"
    "OylaAQAUY29uZmlndXJlTXJ0UGlwZWxpbmUBAGsoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNl"
    "Z21lbnQ7TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL0NvbXBpbGVkUmVuZGVy"
    "UGlwZWxpbmUkQ3JlYXRlSW5mbzspVgEAEWxhbWJkYSRkb3duY2FsbCQwAQA1KExqYXZhL2xhbmcv"
    "U3RyaW5nOylMamF2YS9sYW5nL0lsbGVnYWxTdGF0ZUV4Y2VwdGlvbjsBABhsYW1iZGEkZXZpY3RU"
    "ZXhlbFZpZXdzJDABACJsYW1iZGEkcHVzaFRleGVsQnVmZmVyRGVzY3JpcHRvciQwAQBMKExjb20v"
    "bWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbEdwdUJ1ZmZlcjspTGphdmEvdXRpbC9M"
    "aW5rZWRIYXNoTWFwOwEAHGxhbWJkYSRiaW5kSW5wdXRBdHRhY2htZW50JDABAGAoTGNvbS9tZXRh"
    "bGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsRGV2aWNlOylMY29tL21vamFuZy9yZW5kZXJw"
    "ZWFybC9hcGkvdGV4dHVyZXMvR3B1U2FtcGxlcjsBAAg8Y2xpbml0PgEAClNvdXJjZUZpbGUBABtB"
    "bWV0aHlzdE1ldGFsMjY0Q29tcGF0LmphdmEBABBCb290c3RyYXBNZXRob2RzCAT3AQAsW0FtZXRo"
    "eXN0XSBNZXRhbCBtYXhpbXVtRHJhd2FibGVDb3VudCABIC0+IAEIBPkBAC9bQW1ldGh5c3RdIE1l"
    "dGFsIG1heGltdW1EcmF3YWJsZUNvdW50IGZhaWxlZDogAQgE+wEAUltBbWV0aHlzdF0gTWV0YWwg"
    "c3VicGFzcyBoYXMgASBjb2xvdXIgYXR0YWNobWVudHM7IG9ubHkgdGhlIGZpcnN0IHR3byBhcmUg"
    "cmVuZGVyZWQQASIPBgT+CgAQBP8MBPAE8RAE8QgFAgEAFk1pc3NpbmcgdGV4ZWwgYnVmZmVyIAEI"
    "BQQBACJUZXhlbCBidWZmZXIgASBpcyBtaXNzaW5nIGEgZm9ybWF0CAUGAQAuVGV4ZWwgYnVmZmVy"
    "IAEgbGVuZ3RoIAEgaXMgbm90IGEgdmFsaWQgASByYW5nZQ8GBQgKABAFCQwE7gTvEATvCAUMAQAx"
    "RmFpbGVkIHRvIGNyZWF0ZSBNZXRhbCB0ZXhlbCBidWZmZXIgdGV4dHVyZSBmb3IgARAABg8GBQ8K"
    "ABAFEAwE7QJpCAUSAQBbW0FtZXRoeXN0XSBNZXRhbCBzZXRWaWV3cG9ydCgBLCABLCABLCABKSBp"
    "Z25vcmVkIChubyBzZXRWaWV3cG9ydCBpbiBtZXRhbGx1bSBuYXRpdmUgYnJpZGdlKQgFFAEARltB"
    "bWV0aHlzdF0gTWV0YWwgcGVyZiBkcmF3cy9zPQEgZW5jb2RlcnMvcz0BIGRlc2NQdXNoL3M9ASBk"
    "ZXNjU2tpcC9zPQEIBRYBABFNaXNzaW5nIHNhbXBsZXIgAQgFGAEAEU1pc3NpbmcgdW5pZm9ybSAB"
    "CAUaAQAmW0FtZXRoeXN0XSBNZXRhbCBNUlQgZW5jb2RlciBmYWlsZWQ6IAEIBRwBADhbQW1ldGh5"
    "c3RdIE1ldGFsIE1SVCBwaXBlbGluZSBkZXNjcmlwdG9yIHNldHVwIGZhaWxlZDogARAA7g8GBR8K"
    "ABAFIAwE6wTsEAUiAQAjKClMamF2YS9sYW5nL0lsbGVnYWxTdGF0ZUV4Y2VwdGlvbjsIBSQBAB1P"
    "YmplY3RpdmUtQyBjbGFzcyABIG5vdCBmb3VuZAgFJgEAFgEgbm90IGZvdW5kIGluIGxpYm9iamMP"
    "BgUoCgUpBSoHBSsMACkFLAEAJGphdmEvbGFuZy9pbnZva2UvU3RyaW5nQ29uY2F0RmFjdG9yeQEA"
    "mChMamF2YS9sYW5nL2ludm9rZS9NZXRob2RIYW5kbGVzJExvb2t1cDtMamF2YS9sYW5nL1N0cmlu"
    "ZztMamF2YS9sYW5nL2ludm9rZS9NZXRob2RUeXBlO0xqYXZhL2xhbmcvU3RyaW5nO1tMamF2YS9s"
    "YW5nL09iamVjdDspTGphdmEvbGFuZy9pbnZva2UvQ2FsbFNpdGU7DwYFLgoFLwUwBwUxDAUyBTMB"
    "ACJqYXZhL2xhbmcvaW52b2tlL0xhbWJkYU1ldGFmYWN0b3J5AQALbWV0YWZhY3RvcnkBAMwoTGph"
    "dmEvbGFuZy9pbnZva2UvTWV0aG9kSGFuZGxlcyRMb29rdXA7TGphdmEvbGFuZy9TdHJpbmc7TGph"
    "dmEvbGFuZy9pbnZva2UvTWV0aG9kVHlwZTtMamF2YS9sYW5nL2ludm9rZS9NZXRob2RUeXBlO0xq"
    "YXZhL2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZTtMamF2YS9sYW5nL2ludm9rZS9NZXRob2RUeXBl"
    "OylMamF2YS9sYW5nL2ludm9rZS9DYWxsU2l0ZTsBAAxJbm5lckNsYXNzZXMBAAdTdWJwYXNzAQAK"
    "QXR0YWNobWVudAEACkNsZWFyVmFsdWUBABVNZXRhbFJlbmRlclBhc3NIYW5kbGUHBToBAC5jb20v"
    "bW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQYXNzAQAERHJhdwcFPQEAPGNv"
    "bS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tcGlsZWRSZW5kZXJQaXBlbGlu"
    "ZQEAD1Jlc291cmNlQmluZGluZwEABUVudHJ5AQAMUmVzb3VyY2VLaW5kAQAVVGV4dHVyZVZpZXdB"
    "bmRTYW1wbGVyBwVDAQA6Y29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQ29tcGls"
    "ZWRSZW5kZXJQaXBlbGluZQEACkNyZWF0ZUluZm8BAAZPcHRpb24HBUcBACRqYXZhL2xhbmcvZm9y"
    "ZWlnbi9WYWx1ZUxheW91dCRPZkxvbmcBAAZPZkxvbmcHBUoBACZqYXZhL2xhbmcvZm9yZWlnbi9W"
    "YWx1ZUxheW91dCRPZkRvdWJsZQEACE9mRG91YmxlBwVNAQAlamF2YS9sYW5nL2ludm9rZS9NZXRo"
    "b2RIYW5kbGVzJExvb2t1cAcFTwEAHmphdmEvbGFuZy9pbnZva2UvTWV0aG9kSGFuZGxlcwEABkxv"
    "b2t1cAAxABAAAgAAADEAGgF7ARYAAQS4AAAAAgS5AAoCPADAAAAACgJBAMAAAAAKA8IAwAAAAAoD"
    "XADAAAAACgFeAMAAAAAaBLoAuAABBLsAAAACBLwAGgIPARYAAQS4AAAAAgS9AAoCHgC4AAAACgHh"
    "AeIAAAAKAeUAvAAAAAoB6AC8AAAACgHuALwAAAAKAfEAvAAAAAoB9AFuAAAACgJOAMQAAAAKAlEC"
    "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"
    "AAoA4gAVAOEEywAAAAYAAxADQAEACQTPBNAAAQTIAAADNgAGAAoAAAHcKiu1AKwqK7YAV7UAsioD"
    "tQC1Kgm1ALkqA7UAvSq0AMFNLAG1AMUsAbUAyywDtQDPLAS1ANIsBLUA1SwEtQDYLAS1ANssuADe"
    "K7YAV04txgAPLbYAW7kATgEAmQBkK7YASLkA4gEAOgQZBLkA5gEAmQBOGQS5AOsBAMAAfDoFGQW2"
    "AI4stADvpgAVLBkFtgCStQDSLBkFtgCVtQDVGQW2AI4stADypgAVLBkFtgCStQDYLBkFtgCVtQDb"
    "p/+usSu2AEg6BC0DtgBgOgUZBbYAZDoGAzYHFQcZBrkAbQEAogCaGQYVB7kAcwIANggVCJsAhBUI"
    "GQS5AHcBAKEABqcAdSpZtAC5ChUIeYG1ALkZBBUIuQB4AgDAAHw6CRUHmgAcLBkJtgCStQDSLC0V"
    "CAMZCbgA9bUA1acAPBUHBKAANiwZCbYAjrUAxSwZCbYAkrUA+SwtFQgDGQm4APW1APwZCbYA/8YA"
    "DywZCbYA/7YBA7UAy4QHAaf/YBkFtgCbNgcVB5sAOBUHGQS5AHcBAKIALCoEtQC9GQQVB7kAeAIA"
    "wAB8OggsGQi2AJK1ANgsLRUHAxkIuAD1tQDbGQa5AQkBAJkAFywEtQDPLAO1ANIsA7UA1SwBtQEK"
    "LLgA3rEAAAACBMkAAADyADwAAADvAAUA8AANAPEAEgDyABcA8wAcAPQAIQD1ACYA9gArAPoAMAD7"
    "ADUA/AA6AP0APwD+AEQA/wBIAQAATQEBAF0BBQB+AQYAigEHAJMBCACcAQoAqAELALEBDAC6AQ4A"
    "vQEPAL4BEQC/ARIAxAETAMsBFADSARUA4QEWAOwBFwD9ARgBAAEaAQ0BGwERARwBGwEdASABHgEp"
    "AR8BOQEhAT8BIgFIASMBUQEkAV4BJgFmAScBcgEVAXgBKwF/ASwBkAEtAZUBLgGZAS8BowEwAawB"
    "PgG5AUEBwwFGAcgBRwHNAUgB0gFJAdcBTwHbAVAEywAAAFAADf0AXQcAxgcAXPwACgcA5/wAMwcA"
    "fPoAHfoAAgD/ABYACAcArQcASQcAxgcAXAcATwcAZQcAbgEAAPwAKgH8ADgHAHz5ADj6AAX8AEAB"
    "HQAKAOAA4QABBMgAAAEBAAMAAwAAAJUqtAENTCq0AO/GACkrtAERKrQA77kBFwEAuQEdAgDAASNN"
    "LMYADyq0AQrHAAgqLLUBCiq0AMXGACkrtAERKrQAxbkBFwEAuQEdAgDAASNNLMYADyq0AMvHAAgq"
    "LLUAyyq0APLGADErtAElKrQA8rkBFwEAuQEdAgDAAShNLMYAFyq0ASqaABAqBLUBKiostgEttQEx"
    "sQAAAAIEyQAAAEoAEgAAAWcABQFoAAwBaQAUAWoAIgFrAC0BbAAyAW8AOQFwAEEBcQBPAXIAWgFz"
    "AF8BdgBmAXcAbgF4AHwBeQCHAXoAjAF7AJQBfgTLAAAACgAD/AAyBwESLDQACQTRBNIAAQTIAAAA"
    "cQACAAMAAAAvKrQBNbYBO0wqtAFBtgE7TSvGAA4qtAFEtAFHK7YBSyzGAA4qtAFEtAFHLLYBS7EA"
    "AAACBMkAAAAeAAcAAAGLAAgBjAAQAY0AFAGOAB8BkAAjAZEALgGTBMsAAAAMAAL9AB8HBNMHBNMO"
    "AAkE1QTWAAEEyAAAAHMAAwADAAAANCq0ALJMK8YADyu2AFu5AE4BAJkABQGwKrQAtSu2AFu5AHcB"
    "AARkuAFQPSscA7gBVrYAYLAAAAACBMkAAAAeAAcAAAGXAAUBmAAVAZkAFwGbABwBnAAmAZsAKgGd"
    "BMsAAAAJAAL8ABUHAFwBAAkE1wTYAAEEyAAAA38ABgALAAACESq0ALJMKrQArE0rxgAZLMYAFSq0"
    "ALUrtgBbuQB3AQAEZKEABLEqtADBTi24AVkqWbQAtQRgtQC1Kyq0ALW2AGA6BCy2AEg6BRkEtgBk"
    "OgYtAbUAxS0BtQDLGQa5AQkBAJkAGi0BtQEKLQS1AM8tA7UA0i0DtQDVpwD9LQO1AM8ZBrkAbQEA"
    "BaQAH7IBXJoAGQSzAVyyACEZBrkAbQEAugFfAAC2ACsDNgcVBxkGuQBtAQAFuAFQogC+GQYVB7kA"
    "cwIANggVCJsAqBUIGQW5AHcBAKEABqcAmRkFFQi5AHgCAMAAfDoJAToKGQm2AP/GABsqtAC5ChUI"
    "eX8JlJoADRkJtgD/tgEDOgoqWbQAuQoVCHmBtQC5FQeaAC4tGQm2AI61AO8tGQq1AQotGQm2AJK1"
    "ANItKxUIKrQAtRkJuAD1tQDVpwArLRkJtgCOtQDFLRkKtQDLLRkJtgCStQD5LSsVCCq0ALUZCbgA"
    "9bUA/IQHAaf/OBkEtgCbNgcVB5sADxUHGQW5AHcBAKEAEC0BtQDyLQO1ASqnAGEZBRUHuQB4AgDA"
    "AHw6CC0ZCLYAjrUA8i0ZCLYAkrUA2C0rFQcqtAC1GQi4APW1ANsZCLYA/8YAHyq0AL2aABgtBLUB"
    "Ki0ZCLYA/7YBYo21ATGnAAgtA7UBKioEtQC9LbgA3i20AQ22AWYttAENsgFptQFvLbYBcrEAAAAC"
    "BMkAAAEGAEEAAAGqAAUBqwAKAawAFwGuACQBrwAlAbEAKgGyAC4BswA4AbQAPQG1AEIBtgBDAbcA"
    "SAG4AE8BuQBUAboAWQG7AGMBwABoAcEAbQHCAHIBwwB6AcUAfwHGAJABxwCUAcgAmQHJAKMByACm"
    "AcwAuQHNAMQBzgDVAc8A2AHRANwB0gDmAdMA6QHUAP8B1gEJAdgBFgHZARsB2gEkAdsBKgHcATMB"
    "3QFGAeABTwHhAVUB4gFeAeMBbgHMAXQB6AF7AekBjAHqAZEB6wGZAe0BnQHuAacB7wGwAfABuQHx"
    "AckB8wHYAfQB3QH1Ae0B9wHyAfkB9wH9AfsB/gICAf8CDAIBAhACAgTLAAAAUAAP/QAkBwBcBwBJ"
    "AP8AVAAHBwCtBwBcBwBJBwDGBwBlBwBPBwBuAAAr/AACAfwALgH9ADAHAHwHASM8+AAn+gAF/AAX"
    "AQz8AFMHAHwE+gAEAAkE2QTaAAEEyAAAAF4ABAAEAAAAKSzHAAsqKwEBtgF1sbIBeSq0AXy6AYAA"
    "ALkBhAMAwAGITiorLC22AXWxAAAAAgTJAAAAGgAGAAACBgAEAgcACwIIAAwCCgAhAg4AKAIPBMsA"
    "AAADAAEMAAkE2wTcAAEEyAAAALwABgAIAAAAUyu5AYoBADoEGQS5AOYBAJkAQxkEuQDrAQA6BRkF"
    "wAGNOgYZBrYBjzoHGQfGAAwZBy0quQGTAwAqtADBGQa2AZkEGQa2AZwZBrYBnwO2AaKn/7mxAAAA"
    "AgTJAAAAKgAKAAACFQAbAhYAIgIXACkCGAAuAhkANwIbAEMCHABMAhsATwIdAFICHgTLAAAAJwAD"
    "/AAIBwDn/gAuBwACBwGNBwGU/wAaAAQHAK0HAYsHAYsHAAIAAAAJAtAC0QABBMgAAAPBAAsAFAAA"
    "AfUqtAGmLLYBqrYBsMABtE4txwAUuwG2WSy2Aaq6AbgAALcBub8stgG6OgQZBMcAFLsBtlkstgGq"
    "ugG+AAC3Abm/LbYBv8ABwzoFGQS4AcW0Acs3BhkEtgHONggttgHRNwkWCQmUngAOFgkVCIVxCZSZ"
    "ABu7AbZZLLYBqhYJGQS4ADO6AdUAALcBub8WCRUIhW03CxkFtgHYuQHcAQA3DRkFsgHfpgBdFg2y"
    "AeOUmgBUFgayAeaUmgBLLbYB6bIB7JSaAEAWC7IB75SaADeyAfLGADGyAfK4AAeaACgrLLYB9Sy2"
    "AfiyAfIBCbgB+5oAEyuyAfIstgH1hSy2Afi2Af+xFg24AgUWBrgCBS22Aem4AgUWC7gCBbgCCjoP"
    "sgINWToRwrICDRkFugIQAAC5AYQDAMACEToSGRIZD7YCE8ABajoQGRDGAAsZELgAB5kAPxkFtgHY"
    "FgYttgHpFgsKFgm4AhQ6EBkQuAAHmgAiGRIZDxkQtgIYV7ICHARgswIcsgIcEQCApAAHKrgCHxkR"
    "w6cACzoTGRHDGRO/GRC4AAeZABS7AbZZLLYBqroCIgAAtwG5vxkFswHfFg2zAeMWBrMB5i22Aemz"
    "AewWC7MB7xkQswHyKyy2AfUstgH4GRABCbgB+5oAEisZECy2AfWFLLYB+LYB/7EAAgEiAY4BkQAA"
    "AZEBlgGRAAAAAgTJAAAA9gA9AAACRgAPAkcAEwJIABgCSQAkAksAKgJMAC8CTQA0Ak4AQAJQAEkC"
    "UQBTAlIAWgJTAGACVAByAlUAdwJWAIoCWQCSAloAngJbALkCXgDVAmEA2wJiAOECYwDpAmIA7wJk"
    "APkCZQD8AmQA/wJnAQACaQEHAmoBFgJpARsCbAEiAm0BLAJuATYCcAFCAnEBTwJyAVECdAFXAnUB"
    "XwJzAWQCdwFsAngBdgJ5AX4CegGHAnsBiwJ/AZkCgAGhAoEBpgKDAbIChQG3AoYBvAKHAcECiAHI"
    "AokBzQKKAdICiwHYAowB3wKLAeUCjQHuAo4B8QKNAfQCkATLAAAArgAM/AAkBwG0/AAbBwCF/wAx"
    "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"
    "uAMEOg0ZDRMDDrgAD7gDBDoOG5oAHxkOEwMPuAAPCbgDES0qtAEKKrQA0iq0ANW4AxUZBLIBabkC"
    "3wIAmgAgGQ4TAw+4AA8KuAMRGQQqtADLKrQA+Sq0APy4AxUZBbIBabkC3wIAmgB1GQ0TAxm4AA+4"
    "AwQ6DxkPEwMauAAPGQW4AxwZDxMDILgADyq0ASqZAAkUAyKnAA8qtADYmQAHCqcABAm4AB0ZDxMD"
    "JLgADyq0ANuaAAoqtAEqmQAHCqcABAm4AB0qtAEqmQASGQ8TAya4AA8qtAExuAMoLLYCWbYDLDoP"
    "GQ8TAy+4AA8ZDbgDMToKGQrGABAZCrIBabkC3wIAmQAOuwG2WRMDNbcBub8ZChMDN7gAD7gDBFcE"
    "Ngu7AgBZGQq3Azk6EBkQLLQCY7IDO7YDQRkKEwNEuAAPDg4VB4cVCIcOD7gDRiwZELUCUywquALi"
    "tQJJLC21A0osGQW1A00sGQS1AW8ENgwqAbUBCioBtQDLKgO1ASoZEDoRGQnGACAZCbIBabkC3wIA"
    "mgATGQkTA1C4AA+4A1KnAAU6EhkRsDoNFQuZACMVDJoAHhkKEwNWuAAPuANSGQoTA1i4AA+4A1Kn"
    "AAU6DrIDWpoAFwSzA1qyACEZDbgAM7oDXQAAtgArAToOGQnGACAZCbIBabkC3wIAmgATGQkTA1C4"
    "AA+4A1KnAAU6DxkOsDoTGQnGACAZCbIBabkC3wIAmgATGQkTA1C4AA+4A1KnAAU6FBkTvwAIAkgC"
    "UwJWADEAkAI2AlsAMQJnAn0CgAAxArECvAK/ADEAkAI2AsQAAAJbAp8CxAAAAtgC4wLmADECxALG"
    "AsQAAAACBMkAAAGuAGsAAAQZAAUEGgAPBBsAGgQcACEEHQAnBB8AMwQgADoEIQBABCIATAQsAFQE"
    "LQBYBC4AXwQvAGMEMABwBDEAegQyAIQEMwCHBDQAigQ1AI0ENgCQBDgAmQQ5AJwEOACiBDkApQQ4"
    "AKoEOgCtBDsAswQ8ALYEOgC7BD0AwAQ+AMMEPQDIBD8AzARAANEEQgDVBEEA5QRAAOgERgD1BEcA"
    "+gRJAP4ESAEPBEcBEgRNAR8ETgEkBE8BJwROASwEUAE5BFIBQQRTAU4EVAFaBFIBXQRZAWIEWgFl"
    "BFsBcwRcAXgEWQF7BF0BggReAYcEXwGOBF4BkQRjAZIEZAGaBGUBnwRmAaQEZQGpBGgBuwRpAcYE"
    "dgHSBHcB1QR4AeAEegHsBHwCAQR+AgcEfwIPBIACFASBAhoEggIgBIMCIwSEAigEhQItBIYCMgSH"
    "AjYEmgJIBJwCUwSeAlYEnQJYBIcCWwSIAl0EiQJnBI4CcgSPAn0EkQKABJACggSTAogElAKMBJUC"
    "nASYAp8EmgKxBJwCvASeAr8EnQLBBJgCxASaAtgEnALjBJ4C5gSdAugEoATLAAACowAe/AAPBwES"
    "SQcBavwADQcBakkHAWr8AA4HAWpJBwFq/AAfBwFqQwcBGP8AeQAPBwDGAQcBEgcBagcBagcBagcB"
    "GAEBBwFqBwFqAQEHAWoHAWoAACn/ADsAEAcAxgEHARIHAWoHAWoHAWoHARgBAQcBagcBagEBBwFq"
    "BwFqBwFqAAIHAWoHAWr/AAoAEAcAxgEHARIHAWoHAWoHAWoHARgBAQcBagcBagEBBwFqBwFqBwFq"
    "AAIHAWoHAWr/AAAAEAcAxgEHARIHAWoHAWoHAWoHARgBAQcBagcBagEBBwFqBwFqBwFqAAMHAWoH"
    "AWoE/wAYABAHAMYBBwESBwFqBwFqBwFqBwEYAQEHAWoHAWoBAQcBagcBagcBagACBwFqBwFq/wAD"
    "ABAHAMYBBwESBwFqBwFqBwFqBwEYAQEHAWoHAWoBAQcBagcBagcBagACBwFqBwFq/wAAABAHAMYB"
    "BwESBwFqBwFqBwFqBwEYAQEHAWoHAWoBAQcBagcBagcBagADBwFqBwFqBPoAGPwAKQcBagr/AI8A"
    "EgcAxgEHARIHAWoHAWoHAWoHARgBAQcBagcBagEBBwFqBwFqBwFqBwIABwIAAAEHADEB/wACAA0H"
    "AMYBBwESBwFqBwFqBwFqBwEYAQEHAWoHAWoBAQABBwAx/wAkAA4HAMYBBwESBwFqBwFqBwFqBwEY"
    "AQEHAWoHAWoBAQcAMQABBwAxARn/ACIADwcAxgEHARIHAWoHAWoHAWoHARgBAQcBagcBagEBBwAx"
    "BwIAAAEHADEB/wACAA0HAMYBBwESBwFqBwFqBwFqBwEYAQEHAWoHAWoBAQABBwAx/wAhABQHAMYB"
    "BwESBwFqBwFqBwFqBwEYAQEHAWoHAWoBAQAAAAAAAAcAMQABBwAxAQAKAxcDGAACBMgAAAEyAAoA"
    "BQAAAGcqEwMauAAPK7gDHCoTAyC4AA8sxgAJFAMipwAMHZkABwqnAAQJuAAdKhMDJLgADxUEmQAH"
    "CqcABAm4AB0sxgApKhMDXrgADyy5Au0BAI0suQLwAQCNLLkC8wEAjSy5AvYBAI24A2CxAAAAAgTJ"
    "AAAANgANAAAEpgALBK0AEgSuABwErwAlBK0AKASwAC8EsQA5BLAAPASyAEAEswBIBLQAYwSzAGYE"
    "tgTLAAAAfQAG/wAcAAUHAWoHAWoHASMBAQACBwFqBwFq/wAHAAUHAWoHAWoHASMBAQACBwFqBwFq"
    "/wAAAAUHAWoHAWoHASMBAQADBwFqBwFqBP8AEgAFBwFqBwFqBwEjAQEAAgcBagcBav8AAAAFBwFq"
    "BwFqBwEjAQEAAwcBagcBagQsBOYAAAAEAAEAMQAKBOcE6AABBMgAAABZAAQAAgAAACkqxgAHK8cA"
    "DiorpgAHBKcABAOsKrkB3AEAK7kB3AEAlJoABwSnAAQDrAAAAAIEyQAAAA4AAwAABLkACAS6ABME"
    "vATLAAAACgAGCAhAAQATQAEACQTpBOoAAQTIAAAD1QAEAAsAAAHMK7YDZMcABLErtgNktgBkTSy5"
    "AG0BAAWiAASxK7YDZLYDaU4qEwMOuAAPuAMEOgQENgUVBSy5AG0BAKIBdCwVBbkAcwIANgYVBpsB"
    "XxUGLbYAgrkAdwEAoQAGpwFOGQQTAw+4AA8VBYW4AxE6By22AIIVBrkAeAIAwACFOggZBxMDbLgA"
    "DxkIuAHFtAHLuAAdFQUrtgNuuQB3AQCiABQrtgNuFQW5AHgCAMADcacABAE6CRkHEwNzuAAPGQnH"
    "AAyyA3W0A3unAAsZCbYDfLgDf7gAHRkJxwAHAacADxkJtgOCAbYDhsADizoKGQrHABIZBxMDjbgA"
    "Dwm4AB2nAK0ZBxMDjbgADwq4AB0ZBxMDj7gAD7gDkRkKtgOXtgOatgOgMrQDpbgAHRkHEwOmuAAP"
    "uAORGQq2A6i2A5q2A6AytAOluAAdGQcTA6u4AA8ZCrYDl7YDrbgDsbQDtrgAHRkHEwO3uAAPGQq2"
    "A5e2A7m4A7G0A7a4AB0ZBxMDvLgADxkKtgOotgOtuAOxtAO2uAAdGQcTA764AA8ZCrYDqLYDubgD"
    "sbQDtrgAHYQFAaf+h6cAHU2yA8CaABYEswPAsgAhLLgAM7oDwwAAtgArsQADAAAABwGxADEACAAa"
    "AbEAMQAbAa4BsQAxAAIEyQAAATIATAAABMgABwTJAAgEywAQBMwAGgTNABsEzwAjBNAAJwTRACoE"
    "0AAvBNIAPQTTAEcE1ABPBNUAWgTWAF0E2ABiBNkAaATYAG0E2gB9BNsAhwTcAI0E2wCQBN4AngTf"
    "AK8E4ACyBOEAugTiAMgE4wDKBOQAzQTjANAE4QDTBOUA3ATmAOoE5wDvBOgA9ATpAPgE6AD+BOsB"
    "AwTsAQcE6wEKBO0BDwTuARIE7wEXBPABJATtAScE8QEsBPIBLwTzATQE9AFBBPEBRAT1AUkE9gFO"
    "BPgBVAT3AVoE9QFdBPkBYgT6AWcE/AFtBPsBcwT5AXYE/QF7BP4BgAUAAYYE/wGMBP0BjwUBAZQF"
    "AgGZBQQBnwUDAaUFAQGoBNIBrgUNAbEFBwGyBQgBuAUJAbwFCgHLBQ4EywAAAKcADwj8ABIHAG7+"
    "ABYHAFwHAWoB/AAqAf0AUQcBagcAhUAHA3H/ABcACgcBagcDZQcAbgcAXAcBagEBBwFqBwCFBwNx"
    "AAIHAWoHAWr/AAcACgcBagcDZQcAbgcAXAcBagEBBwFqBwCFBwNxAAMHAWoHAWoEC0sHA4v8ABUH"
    "A4v/AKkABgcBagcDZQcAbgcAXAcBagEAAP8ABQACBwFqBwNlAABCBwAxGQAKA9gD1QABBMgAAABL"
    "AAIAAQAAAA8TA8S4A8a4A8ywS7gD0rAAAQAAAAkACgAxAAIEyQAAABYABQAABTQAAwU1AAYFNAAK"
    "BTYACwU3BMsAAAAGAAFKBwAxAAoEDQQOAAEEyAAAAFQABwADAAAALLgD1iq5A9kCACq6A90AALYD"
    "4MABak2yA+QsKwS9A+hZAwO4A+pTuQPuBACwAAAAAQTJAAAAFgAFAAAFPQAPBT4AFgVAACIFQQAm"
    "BUAACgATABQAAgTIAAAAngAGAAMAAABPsgP0KrkD9wIAwAFqTCvGAAUrsLID+McAHBMD/LID/gS9"
    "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"
    "D7IETRQEeBgKuQRhBgAZD7IETRQEehgMuQRhBgCyBHIqKxkPtgRDGQ7GACoZDrkEawEApwAgOg8Z"
    "DsYAFhkOuQRrAQCnAAw6EBkPGRC2BG4ZD7+xAAIALQCaAKkAMQCwALcAugAxAAIEyQAAAEIAEAAA"
    "BccABgXIAB8FyQAiBcgAKAXMAC0FzQA5Bc4ARQXPAFQF0ABjBdEAcgXSAIEF0wCQBdQAmgXWAKkF"
    "zADGBdcEywAAADwABSj/AIAACQcBagcBagMDAwMDAwcDxwABBwAx/wAQAAoHAWoHAWoDAwMDAwMH"
    "A8cHADEAAQcAMQj5AAIE5gAAAAQAAQAxAAoAFwAYAAIEyAAAAF8ABgACAAAALrIEfMcAIhMEJbIE"
    "MQW9BARZA7ID/lNZBLID/lO4BAa4BAuzBHyyBHwqK7YEf60AAAACBMkAAAAWAAUAAAXbAAYF3AAc"
    "Bd0AHwXcACUF4ATLAAAAAwABJQTmAAAABAABADEQCgTrBOwAAQTIAAAAJgADAAEAAAAOuwG2WSq6"
    "BIEAALcBubAAAAABBMkAAAAGAAEAAAU+EAoE7QJpAAEEyAAAACUAAQABAAAABSq4BIKxAAAAAQTJ"
    "AAAADgADAAACowABAqQABAKjEAoE7gTvAAEEyAAAACYABQABAAAADrsCEVkQEBMEhQS3BIawAAAA"
    "AQTJAAAABgABAAACbxAKBPAE8QABBMgAAAA1AAcAAQAAABUqsgSJsgSJsgSPsgSPBLgElbYEm7AA"
    "AAABBMkAAAAOAAMAAAILAA4CDQARAgsACATyAAYAAQTIAAAA9gAEAAAAAACuuwSfWbcEobgEorMB"
    "ebIAIRMEqLYAK7sEqlm3BKyzAg0RAIC9AAKzAo0RAIC9AAKzApcRAIC8C7MCnhEAgLwKswKluASt"
    "swPkB70EBFkDsgRNU1kEsgRNU1kFsgRNU1kGsgRNU7gEsbMEVhAGvQQEWQOyBE1TWQSyBE1TWQWy"
    "BE1TWQayBE1TWQeyBE1TWQiyBE1TuASxswR1uwS1WbcEt7MD9LsEtVm3BLezBBmxAAAAAQTJAAAA"
    "NgANAAAAQwAHAEQADQBPABYCMQAgA10AKQNeADIDXwA6A2AAQgUZAEgFGgBqBR0AmQUhAKMFIwAD"
    "BPMAAAACBPQE9QAAAIQAEwUnAAEE9gUnAAEE+AUnAAEE+gUtAAME/AT9BQAFJwABBQEFJwABBQMF"
    "JwABBQUFLQADBPwFBwUKBScAAQULBS0AAwUNBQ4FDQUnAAEFEQUnAAEFEwUnAAEFFQUnAAEFFwUn"
    "AAEFGQUnAAEFGwUtAAMFHQUeBSEFJwABBSMFJwABBSUFNAAAAHIADgBlAFwFNQAJAHwASQU2ABkB"
    "BAB8BTcAGQCtARIFOAAYAY0FOQU7ABkBqwU8BT4AGAIqAR4FPwYJArEFPAVAQBgCuQDGBUEAGANl"
    "BUIFRAAZA+gD7wVFBgkFRgP/BUgGCQVJA/8FSwYJBUwFTgVQABk="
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
    # aconst_null; astore_1; aload_0; getfield commandBuffer; ifnull
    head = b"\x01\x4c\x2a\xb4" + struct.pack(">H", cb_ref) + b"\xc6"
    if not code.startswith(head):
        raise SystemExit(
            "patch-metallum-agent: submit does not start with the "
            "command-buffer null check"
        )
    target = 6 + struct.unpack(">h", code[7:9])[0]
    if target != len(code) - 1:
        out = bytearray(data)
        for name, descriptor, code_start, code_len in _method_codes(data):
            if name == "submit" and descriptor == "()V":
                offset = (code_len - 1) - 6
                out[code_start + 7 : code_start + 9] = struct.pack(
                    ">h", offset
                )
                break
        data = bytes(out)
    return _append_same_frame(data, "submit", len(code) - 1)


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
    return patch_encoder_latent(patch_encoder_diag(
        patch_encoder_blit_reuse(
            patch_encoder_in_flight(patch_encoder_depth_clear(data))
        )
    ))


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
                        patch_device_explicit_depth(
                            patch_device_debug_labels(
                                patch_device_limits(
                                    patch_device_features(data)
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
        "dropped, texel-view fast path)"
    )


if __name__ == "__main__":
    main()
