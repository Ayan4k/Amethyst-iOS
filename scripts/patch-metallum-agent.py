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
    "yv66vgAAAEUErQoAAgADBwAEDAAFAAYBABBqYXZhL2xhbmcvT2JqZWN0AQAGPGluaXQ+AQADKClW"
    "BwAIAQAiamF2YS9sYW5nL0lsbGVnYWxBcmd1bWVudEV4Y2VwdGlvbggACgEAJU1ldGFsIGRvZXMg"
    "bm90IHN1cHBvcnQgYSBEWEdJIHN1cmZhY2UKAAcADAwABQANAQAVKExqYXZhL2xhbmcvU3RyaW5n"
    "OylWCgAPABAHABEMABIAEwEALGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFs"
    "RGV2aWNlAQANY3JlYXRlU3VyZmFjZQEAVShKTGphdmEvdXRpbC9mdW5jdGlvbi9Cb29sZWFuU3Vw"
    "cGxpZXI7KUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9kZXZpY2UvR3B1U3VyZmFjZTsKABUA"
    "FgcAFwwAGAAZAQA4Y29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFz"
    "c0Rlc2NyaXB0b3IBAAthdHRhY2htZW50cwEAEigpTGphdmEvdXRpbC9MaXN0OwsAGwAcBwAdDAAe"
    "AB8BAA5qYXZhL3V0aWwvTGlzdAEAB2lzRW1wdHkBAAMoKVoLABsAIQwAIgAZAQACb2YKABUAJAwA"
    "JQAmAQAGbGF5b3V0AQA4KClMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvUmVu"
    "ZGVyUGFzc0xheW91dDsKACgAKQcAKgwAKwAZAQA0Y29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkv"
    "cGlwZWxpbmUvUmVuZGVyUGFzc0xheW91dAEACXN1YnBhc3NlcwoAKAAtDAAuAC8BAAdzdWJwYXNz"
    "AQBBKEkpTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL1JlbmRlclBhc3NMYXlv"
    "dXQkU3VicGFzczsKADEAMgcAMwwANAA1AQA8Y29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlw"
    "ZWxpbmUvUmVuZGVyUGFzc0xheW91dCRTdWJwYXNzAQAQY29sb3JBdHRhY2htZW50cwEAKCgpTGl0"
    "L3VuaW1pL2RzaS9mYXN0dXRpbC9ieXRlcy9CeXRlTGlzdDsHADcBABNqYXZhL3V0aWwvQXJyYXlM"
    "aXN0CgA2AAMLADoAOwcAPAwAPQA+AQAkaXQvdW5pbWkvZHNpL2Zhc3R1dGlsL2J5dGVzL0J5dGVM"
    "aXN0AQAEc2l6ZQEAAygpSQsAOgBADABBAEIBAAdnZXRCeXRlAQAEKEkpQgsAGwA7CwAbAEUMAEYA"
    "RwEAA2dldAEAFShJKUxqYXZhL2xhbmcvT2JqZWN0OwcASQEAQ2NvbS9tb2phbmcvcmVuZGVycGVh"
    "cmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yJEF0dGFjaG1lbnQLABsASwwATABN"
    "AQADYWRkAQAVKExqYXZhL2xhbmcvT2JqZWN0OylaCgAoAE8MAFAAGQEAEWF0dGFjaG1lbnRGb3Jt"
    "YXRzBwBSAQAkY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvR3B1Rm9ybWF0CgBRAFQMAFUAHwEA"
    "Dmhhc0NvbG9yQXNwZWN0CgBXAFgHAFkMAFoAWwEAN2NvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwv"
    "cmVuZGVyL0FtZXRoeXN0TWV0YWwyNjRDb21wYXQBAA9kZXB0aEF0dGFjaG1lbnQBAIEoTGNvbS9t"
    "b2phbmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yOylMY29t"
    "L21vamFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0b3IkQXR0"
    "YWNobWVudDsKAEgAXQwAXgBfAQALdGV4dHVyZVZpZXcBADYoKUxjb20vbW9qYW5nL3JlbmRlcnBl"
    "YXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlVmlldzsKAEgAYQwAYgAfAQAEbG9hZAoASABkDABl"
    "AB8BAAVzdG9yZQoASABnDAAFAGgBAIkoTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1"
    "cmVzL0dwdVRleHR1cmVWaWV3O1paTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRz"
    "L1JlbmRlclBhc3NEZXNjcmlwdG9yJEF0dGFjaG1lbnQkQ2xlYXJWYWx1ZTspVgoAMQBqDABrAD4B"
    "ABZkZXB0aFN0ZW5jaWxBdHRhY2htZW50CgBRAG0MAG4AHwEADmhhc0RlcHRoQXNwZWN0CwA6AHAM"
    "AHEAcgEACGNvbnRhaW5zAQAEKEIpWgoAMQB0DAB1ADUBABBpbnB1dEF0dGFjaG1lbnRzCgBXAHcM"
    "AHgAeQEACXVzZWRMYXRlcgEAOyhMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUv"
    "UmVuZGVyUGFzc0xheW91dDtJSSlaCQB7AHwHAH0MAH4AfwEASmNvbS9tZXRhbGx1bS9jbGllbnQv"
    "bWV0YWwvcmVuZGVyL01ldGFsQ29tbWFuZEVuY29kZXIkTWV0YWxSZW5kZXJQYXNzSGFuZGxlAQAK"
    "ZGVzY3JpcHRvcgEAOkxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQ"
    "YXNzRGVzY3JpcHRvcjsJAHsAgQwAJQCCAQA2TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3Bp"
    "cGVsaW5lL1JlbmRlclBhc3NMYXlvdXQ7CQB7AIQMAIUAhgEAE2N1cnJlbnRTdWJwYXNzSW5kZXgB"
    "AAFJCQB7AIgMAIkAigEAEGNsZWFyZWRDb2xvck1hc2sBAAFKCQB7AIwMAI0AjgEADGRlcHRoQ2xl"
    "YXJlZAEAAVoJAHsAkAwAkQCSAQAIZGVsZWdhdGUBADJMY29tL21ldGFsbHVtL2NsaWVudC9tZXRh"
    "bC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNzOwkAlACVBwCWDACXAJgBADBjb20vbWV0YWxsdW0vY2xp"
    "ZW50L21ldGFsL3JlbmRlci9NZXRhbFJlbmRlclBhc3MBABJzZWNvbmRDb2xvclRleHR1cmUBADRM"
    "Y29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1VGV4dHVyZVZpZXc7CQCUAJoM"
    "AJsAnAEAC2NsZWFyQ29sb3IyAQAUTG9yZy9qb21sL1ZlY3RvcjRmYzsJAJQAngwAnwCOAQASYW1l"
    "dGh5c3RDb2xvdXJsZXNzCQCUAKEMAKIAjgEACWNvbG9yTG9hZAkAlACkDAClAI4BAApjb2xvclN0"
    "b3JlCQCUAKcMAKgAjgEACWRlcHRoTG9hZAkAlACqDACrAI4BAApkZXB0aFN0b3JlCgBXAK0MAK4A"
    "rwEAEmFwcGx5UGVuZGluZ0NsZWFycwEANShMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5k"
    "ZXIvTWV0YWxSZW5kZXJQYXNzOylWCwAbALEMALIAswEACGl0ZXJhdG9yAQAWKClMamF2YS91dGls"
    "L0l0ZXJhdG9yOwsAtQC2BwC3DAC4AB8BABJqYXZhL3V0aWwvSXRlcmF0b3IBAAdoYXNOZXh0CwC1"
    "ALoMALsAvAEABG5leHQBABQoKUxqYXZhL2xhbmcvT2JqZWN0OwkAlAC+DAC/AJgBAAxjb2xvclRl"
    "eHR1cmUJAJQAwQwAwgCYAQAMZGVwdGhUZXh0dXJlCgBXAMQMAMUAxgEADmVmZmVjdGl2ZVN0b3Jl"
    "AQCAKExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9SZW5kZXJQYXNzTGF5b3V0"
    "O0lJTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlw"
    "dG9yJEF0dGFjaG1lbnQ7KVoJAJQAyAwAyQCOAQAKc2Vjb25kTG9hZAkAlADLDADMAI4BAAtzZWNv"
    "bmRTdG9yZQoASADODADPANABAApjbGVhclZhbHVlAQBSKClMY29tL21vamFuZy9yZW5kZXJwZWFy"
    "bC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0b3IkQXR0YWNobWVudCRDbGVhclZhbHVl"
    "OwoA0gDTBwDUDADVANYBAE5jb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5k"
    "ZXJQYXNzRGVzY3JpcHRvciRBdHRhY2htZW50JENsZWFyVmFsdWUBAAVjb2xvcgEAFigpTG9yZy9q"
    "b21sL1ZlY3RvcjRmYzsLADoAHAkAlADZDADaAJwBAApjbGVhckNvbG9yCQCUANwMAN0A3gEADmNv"
    "bW1hbmRFbmNvZGVyAQA2TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29t"
    "bWFuZEVuY29kZXI7CQDgAOEHAOIMAOMA5AEANGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL01ldGFsQ29tbWFuZEVuY29kZXIBABJwZW5kaW5nQ29sb3JDbGVhcnMBAA9MamF2YS91dGls"
    "L01hcDsLAOYA5wcA6AwA6QDqAQAyY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMv"
    "R3B1VGV4dHVyZVZpZXcBAAd0ZXh0dXJlAQAyKClMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkv"
    "dGV4dHVyZXMvR3B1VGV4dHVyZTsLAOwA7QcA7gwA7wDwAQANamF2YS91dGlsL01hcAEABnJlbW92"
    "ZQEAJihMamF2YS9sYW5nL09iamVjdDspTGphdmEvbGFuZy9PYmplY3Q7BwDyAQASb3JnL2pvbWwv"
    "VmVjdG9yNGZjCQDgAPQMAPUA5AEAEnBlbmRpbmdEZXB0aENsZWFycwcA9wEAEGphdmEvbGFuZy9E"
    "b3VibGUJAJQA+QwA+gCOAQARY2xlYXJEZXB0aEVuYWJsZWQKAPYA/AwA/QD+AQALZG91YmxlVmFs"
    "dWUBAAMoKUQJAJQBAAwBAQECAQAPY2xlYXJEZXB0aFZhbHVlAQABRAkBBAEFBwEGDAEHAQgBADVj"
    "b20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFRyYW5zaWVudE1lbW9yeQEAEWNw"
    "dUJsb2NrQWxsb2NhdG9yAQA9TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYmFja2VuZC91dGlsL1Ry"
    "YW5zaWVudEJsb2NrQWxsb2NhdG9yOwoBCgELBwEMDAENAQ4BADtjb20vbW9qYW5nL3JlbmRlcnBl"
    "YXJsL2JhY2tlbmQvdXRpbC9UcmFuc2llbnRCbG9ja0FsbG9jYXRvcgEABnJvdGF0ZQEAFigpTGph"
    "dmEvbGFuZy9SdW5uYWJsZTsJAQQBEAwBEQEIAQARZ3B1QmxvY2tBbGxvY2F0b3IJAQQBEwwBFADe"
    "AQAHZW5jb2RlcgkA4AEWDAEXARgBAAxkZXN0cm95UXVldWUBADhMY29tL21ldGFsbHVtL2NsaWVu"
    "dC9tZXRhbC9yZW5kZXIvTWV0YWxEZXN0cnVjdGlvblF1ZXVlOwoBGgEbBwEcDABMAR0BADZjb20v"
    "bWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbERlc3RydWN0aW9uUXVldWUBABcoTGph"
    "dmEvbGFuZy9SdW5uYWJsZTspVgoBHwEgBwEhDAEiASMBAA5qYXZhL2xhbmcvTWF0aAEAA21pbgEA"
    "BShJSSlJCgEfASUMASYBIwEAA21heAoAVwEoDAEpAK8BABdtYXRlcmlhbGl6ZVBlbmRpbmdDbGVh"
    "cgkAVwErDAEsAI4BABZleHRyYUF0dGFjaG1lbnRzTG9nZ2VkCQEuAS8HATAMATEBMgEAEGphdmEv"
    "bGFuZy9TeXN0ZW0BAANlcnIBABVMamF2YS9pby9QcmludFN0cmVhbTsSAAABNAwBNQE2AQAXbWFr"
    "ZUNvbmNhdFdpdGhDb25zdGFudHMBABUoSSlMamF2YS9sYW5nL1N0cmluZzsKATgBOQcBOgwBOwAN"
    "AQATamF2YS9pby9QcmludFN0cmVhbQEAB3ByaW50bG4KANIBPQwBPgE/AQAFZGVwdGgBAAMoKUYK"
    "AOABQQwBQgAGAQAKZW5kRW5jb2RlcgkBRAFFBwFGDAFHAUgBAB9qYXZhL2xhbmcvZm9yZWlnbi9N"
    "ZW1vcnlTZWdtZW50AQAETlVMTAEAIUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwkA"
    "4AFKDAFLAUgBAB1hbWV0aHlzdFNlY29uZENvbG9yQXR0YWNobWVudAoAlAFNDAFOAAYBABZpbnZh"
    "bGlkYXRlRW5jb2RlclN0YXRlCgCUAVAMAVEBUgEAC2JpbmRUZXh0dXJlAQB5KExqYXZhL2xhbmcv"
    "U3RyaW5nO0xjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlVmll"
    "dztMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1U2FtcGxlcjspVgkAVwFU"
    "DAFVAOQBAA5JTlBVVF9TQU1QTEVSUwkAlAFXDAFYAVkBAAZkZXZpY2UBAC5MY29tL21ldGFsbHVt"
    "L2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxEZXZpY2U7EgABAVsMAVwBXQEABWFwcGx5AQAfKClM"
    "amF2YS91dGlsL2Z1bmN0aW9uL0Z1bmN0aW9uOwsA7AFfDAFgAWEBAA9jb21wdXRlSWZBYnNlbnQB"
    "AEMoTGphdmEvbGFuZy9PYmplY3Q7TGphdmEvdXRpbC9mdW5jdGlvbi9GdW5jdGlvbjspTGphdmEv"
    "bGFuZy9PYmplY3Q7BwFjAQAuY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1"
    "U2FtcGxlcgsBZQCxBwFmAQAUamF2YS91dGlsL0NvbGxlY3Rpb24HAWgBADNjb20vbW9qYW5nL3Jl"
    "bmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQYXNzJERyYXcKAWcBagwBawFsAQAXdW5pZm9y"
    "bVVwbG9hZGVyQ29uc3VtZXIBACEoKUxqYXZhL3V0aWwvZnVuY3Rpb24vQmlDb25zdW1lcjsLAW4B"
    "bwcBcAwBcQFyAQAdamF2YS91dGlsL2Z1bmN0aW9uL0JpQ29uc3VtZXIBAAZhY2NlcHQBACcoTGph"
    "dmEvbGFuZy9PYmplY3Q7TGphdmEvbGFuZy9PYmplY3Q7KVYKAWcBdAwBdQA+AQAKaW5kZXhDb3Vu"
    "dAoBZwF3DAF4AD4BAApmaXJzdEluZGV4CgFnAXoMAXsAPgEACmJhc2VWZXJ0ZXgKAJQBfQwBfgF/"
    "AQALZHJhd0luZGV4ZWQBAAgoSUlJSUkpVgkAlAGBDAGCAYMBAAh1bmlmb3JtcwEAE0xqYXZhL3V0"
    "aWwvSGFzaE1hcDsKAYUBhgcBhwwBiAGJAQBMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5k"
    "ZXIvTWV0YWxDb21waWxlZFJlbmRlclBpcGVsaW5lJFJlc291cmNlQmluZGluZwEABG5hbWUBABQo"
    "KUxqYXZhL2xhbmcvU3RyaW5nOwoBiwGMBwGNDABGAPABABFqYXZhL3V0aWwvSGFzaE1hcAcBjwEA"
    "MWNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2J1ZmZlcnMvR3B1QnVmZmVyU2xpY2UHAZEBAB9q"
    "YXZhL2xhbmcvSWxsZWdhbFN0YXRlRXhjZXB0aW9uEgACAZMMATUBlAEAJihMamF2YS9sYW5nL1N0"
    "cmluZzspTGphdmEvbGFuZy9TdHJpbmc7CgGQAAwKAYUBlwwBmAGZAQARdGV4ZWxCdWZmZXJGb3Jt"
    "YXQBACgoKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9HcHVGb3JtYXQ7EgADAZMKAY4BnAwB"
    "nQGeAQAGYnVmZmVyAQAwKClMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvYnVmZmVycy9HcHVC"
    "dWZmZXI7BwGgAQAvY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxHcHVCdWZm"
    "ZXIKAaIBowcBpAwBpQGmAQAzY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01U"
    "TFBpeGVsRm9ybWF0AQAEZnJvbQEAXShMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvR3B1Rm9y"
    "bWF0OylMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFBpeGVsRm9ybWF0"
    "OwkBogGoDAGpAIoBAAV2YWx1ZQoAUQGrDAGsAD4BAAlibG9ja1NpemUKAY4BrgwBrwGwAQAGbGVu"
    "Z3RoAQADKClKCgGyAbMHAbQMAbUBtgEAEGphdmEvbGFuZy9TdHJpbmcBAAd2YWx1ZU9mAQAmKExq"
    "YXZhL2xhbmcvT2JqZWN0OylMamF2YS9sYW5nL1N0cmluZzsSAAQBuAwBNQG5AQA5KExqYXZhL2xh"
    "bmcvU3RyaW5nO0pMamF2YS9sYW5nL1N0cmluZzspTGphdmEvbGFuZy9TdHJpbmc7CgGfAbsMAbwB"
    "vQEADG5hdGl2ZUhhbmRsZQEAIygpTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7CwFE"
    "Ab8MAcABsAEAB2FkZHJlc3MKAcIBwwcBxAwBtQHFAQAOamF2YS9sYW5nL0xvbmcBABMoSilMamF2"
    "YS9sYW5nL0xvbmc7CgGOAccMAcgBsAEABm9mZnNldAsAGwHKDAAiAcsBAFooTGphdmEvbGFuZy9P"
    "YmplY3Q7TGphdmEvbGFuZy9PYmplY3Q7TGphdmEvbGFuZy9PYmplY3Q7TGphdmEvbGFuZy9PYmpl"
    "Y3Q7KUxqYXZhL3V0aWwvTGlzdDsJAFcBzQwBzgDkAQALVEVYRUxfVklFV1MSAAUBWwcB0QEAF2ph"
    "dmEvdXRpbC9MaW5rZWRIYXNoTWFwCgHQAYwKAdQB1QcB1gwB1wHYAQA5Y29tL21ldGFsbHVtL2Ns"
    "aWVudC9tZXRhbC9yZW5kZXIvYnJpZGdlL01ldGFsTmF0aXZlQnJpZGdlAQAMaXNOdWxsSGFuZGxl"
    "AQAkKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OylaCgHUAdoMAdsB3AEAI21ldGFs"
    "bHVtX2NyZWF0ZV9idWZmZXJfdGV4dHVyZV92aWV3AQBJKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1v"
    "cnlTZWdtZW50O0pKSkpKKUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwoB0AHeDAHf"
    "AeABAANwdXQBADgoTGphdmEvbGFuZy9PYmplY3Q7TGphdmEvbGFuZy9PYmplY3Q7KUxqYXZhL2xh"
    "bmcvT2JqZWN0OwkAVwHiDAHjAIYBAA50ZXhlbFZpZXdDb3VudAoAVwHlDAHmAK8BAA9ldmljdFRl"
    "eGVsVmlld3MSAAYBkwoBhQHpDAHqAD4BAAxiaW5kaW5nSW5kZXgKAYUB7AwB7QA+AQAJc3RhZ2VN"
    "YXNrCgHvAfAHAfEMAfIB8wEAPGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9N"
    "VExSZW5kZXJDb21tYW5kRW5jb2RlcgEACnNldFRleHR1cmUBACYoTGphdmEvbGFuZy9mb3JlaWdu"
    "L01lbW9yeVNlZ21lbnQ7SkkpVgsA7AH1DAH2AfcBAAhlbnRyeVNldAEAESgpTGphdmEvdXRpbC9T"
    "ZXQ7CwH5ALEHAfoBAA1qYXZhL3V0aWwvU2V0BwH8AQATamF2YS91dGlsL01hcCRFbnRyeQsB+wH+"
    "DAH/ALwBAAhnZXRWYWx1ZQoB0AH1CwC1AgIMAO8ABhIABwIEDAIFAgYBAANydW4BADcoTGphdmEv"
    "bGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KUxqYXZhL2xhbmcvUnVubmFibGU7CgDgAggMAgkB"
    "HQEAD3F1ZXVlRm9yRGVzdHJveQoB0AAcCQBXAgwMAg0AjgEAEnN0ZW5jaWxDbGVhckxvZ2dlZAgC"
    "DwEAV1tBbWV0aHlzdF0gTWV0YWwgY2xlYXJTdGVuY2lsVGV4dHVyZSBpZ25vcmVkIChubyBzdGVu"
    "Y2lsIGNsZWFyIGluIG1ldGFsbHVtIG5hdGl2ZSBwYXRoKQkAVwIRDAISAI4BAA52aWV3cG9ydExv"
    "Z2dlZBIACAIUDAE1AhUBABgoSUlJSSlMamF2YS9sYW5nL1N0cmluZzsKAFcCFwwCGAIZAQAKZW5j"
    "b2RlckZvcgEAcihMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQ"
    "YXNzOylMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlckNvbW1h"
    "bmRFbmNvZGVyOwkA4AIbDAIcAh0BAA5jdXJyZW50RW5jb2RlcgEAOExjb20vbWV0YWxsdW0vY2xp"
    "ZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQ29tbWFuZEVuY29kZXI7BwIfAQA6Y29tL21ldGFsbHVt"
    "L2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTEJsaXRDb21tYW5kRW5jb2RlcgoA4AIhDAIiAiMB"
    "AA1jb21tYW5kQnVmZmVyAQA5KClMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRs"
    "L01UTENvbW1hbmRCdWZmZXI7CgIlAiYHAicMAigCKQEANWNvbS9tZXRhbGx1bS9jbGllbnQvbWV0"
    "YWwvcmVuZGVyL210bC9NVExDb21tYW5kQnVmZmVyAQAWbWFrZUJsaXRDb21tYW5kRW5jb2RlcgEA"
    "PigpTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExCbGl0Q29tbWFuZEVu"
    "Y29kZXI7CQDgAisMAiwBSAEABWZlbmNlCgIeAi4MAi8CMAEADHdhaXRGb3JGZW5jZQEAJChMamF2"
    "YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDspVgkA4AIyDAIzAIYBABFhbWV0aHlzdFN0b3Jl"
    "TWFzawkAlAI1DAI2AjcBABBjb21waWxlZFBpcGVsaW5lAQA+TGNvbS9tZXRhbGx1bS9jbGllbnQv"
    "bWV0YWwvcmVuZGVyL01ldGFsQ29tcGlsZWRSZW5kZXJQaXBlbGluZTsKAFcCOQwCOgI7AQAKY29s"
    "b3VybGVzcwEANShMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQ"
    "YXNzOylaCgBXAj0MAj4CPwEACm1ydEVuY29kZXIBAHMoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0"
    "YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFzcztaKUxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3Jl"
    "bmRlci9tdGwvTVRMUmVuZGVyQ29tbWFuZEVuY29kZXI7CwFEAkEMAkIATQEABmVxdWFscwoAVwJE"
    "DAJFAkYBAAlzdG9yZU1hc2sBADUoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01l"
    "dGFsUmVuZGVyUGFzczspSQcCSAEANGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01l"
    "dGFsR3B1VGV4dHVyZVZpZXcLAOYCSgwCSwJMAQAIZ2V0V2lkdGgBAAQoSSlJCwDmAk4MAk8CTAEA"
    "CWdldEhlaWdodAsA8QJRDAJSAT8BAAF4CwDxAlQMAlUBPwEAAXkLAPECVwwCWAE/AQABegsA8QJa"
    "DAJbAT8BAAF3CgDgAl0MAl4CXwEAFHJlbmRlckNvbW1hbmRFbmNvZGVyAQC1KExjb20vbWV0YWxs"
    "dW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbEdwdVRleHR1cmVWaWV3O0xjb20vbWV0YWxsdW0v"
    "Y2xpZW50L21ldGFsL3JlbmRlci9NZXRhbEdwdVRleHR1cmVWaWV3O0lJWkZGRkZaRClMY29tL21l"
    "dGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlckNvbW1hbmRFbmNvZGVyOwoC"
    "RwG7CQDgAmIMAmMBSAEAFXJlbmRlckNvbG9yQXR0YWNobWVudAoAVwJlDAJmAmcBAApzYW1lSGFu"
    "ZGxlAQBFKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWln"
    "bi9NZW1vcnlTZWdtZW50OylaCQDgAmkMAmoBSAEAFXJlbmRlckRlcHRoQXR0YWNobWVudAgCbAEA"
    "EU5TQXV0b3JlbGVhc2VQb29sCgBXAm4MAm8CcAEACW9iamNDbGFzcwEANShMamF2YS9sYW5nL1N0"
    "cmluZzspTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7CAJyAQAFYWxsb2MKAFcCdAwC"
    "dQJwAQAIc2VsZWN0b3IKAFcCdwwCeAJ5AQAJbXNnU2VuZElkAQBlKExqYXZhL2xhbmcvZm9yZWln"
    "bi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OylMamF2YS9s"
    "YW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDsIAnsBAARpbml0CAJ9AQAXTVRMUmVuZGVyUGFzc0Rl"
    "c2NyaXB0b3IIAn8BABRyZW5kZXJQYXNzRGVzY3JpcHRvcggANAgCggEAGW9iamVjdEF0SW5kZXhl"
    "ZFN1YnNjcmlwdDoKAFcChAwChQKGAQANbXNnU2VuZElkTG9uZwEAZihMamF2YS9sYW5nL2ZvcmVp"
    "Z24vTWVtb3J5U2VnbWVudDtMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtKKUxqYXZh"
    "L2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwoAVwKIDAKJAooBABNjb25maWd1cmVBdHRhY2ht"
    "ZW50AQBbKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWln"
    "bi9NZW1vcnlTZWdtZW50O0xvcmcvam9tbC9WZWN0b3I0ZmM7WlopVggAWggCjQEAC3NldFRleHR1"
    "cmU6CgBXAo8MApACkQEADW1zZ1NlbmRWb2lkSWQBAGYoTGphdmEvbGFuZy9mb3JlaWduL01lbW9y"
    "eVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3Jl"
    "aWduL01lbW9yeVNlZ21lbnQ7KVYIApMBAA5zZXRMb2FkQWN0aW9uOgUAAAAAAAAAAgoAVwKXDAKY"
    "ApkBAA9tc2dTZW5kVm9pZExvbmcBAEYoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7"
    "TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7SilWCAKbAQAPc2V0U3RvcmVBY3Rpb246"
    "CAKdAQAOc2V0Q2xlYXJEZXB0aDoKAFcCnwwCoAKhAQARbXNnU2VuZFZvaWREb3VibGUBAEYoTGph"
    "dmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNl"
    "Z21lbnQ7RClWCgIlAqMMAqQBvQEABmhhbmRsZQgCpgEAI3JlbmRlckNvbW1hbmRFbmNvZGVyV2l0"
    "aERlc2NyaXB0b3I6CgBXAqgMAqkCqgEAC21zZ1NlbmRJZElkAQCGKExqYXZhL2xhbmcvZm9yZWln"
    "bi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xh"
    "bmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OylMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVu"
    "dDsIAqwBAC9yZW5kZXJDb21tYW5kRW5jb2RlcldpdGhEZXNjcmlwdG9yIHJldHVybmVkIG5pbAgC"
    "rgEABnJldGFpbgoB7wKwDAAFAjAJArICswcCtAwCtQK2AQA0Y29tL21ldGFsbHVtL2NsaWVudC9t"
    "ZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlclN0YWdlcwEAEVZlcnRleEFuZEZyYWdtZW50AQA2TGNv"
    "bS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExSZW5kZXJTdGFnZXM7CgHvArgM"
    "Ai8CuQEAWihMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMY29tL21ldGFsbHVtL2Ns"
    "aWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRlclN0YWdlczspVggCuwEADHNldFZpZXdwb3J0"
    "OgoAVwK9DAK+Ar8BABNtc2dTZW5kVm9pZFZpZXdwb3J0AQBLKExqYXZhL2xhbmcvZm9yZWlnbi9N"
    "ZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0RERERERClWCALB"
    "AQAFZHJhaW4KAFcCwwwCxALFAQALbXNnU2VuZFZvaWQBAEUoTGphdmEvbGFuZy9mb3JlaWduL01l"
    "bW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KVYHAscBABNqYXZh"
    "L2xhbmcvVGhyb3dhYmxlCALJAQALZW5kRW5jb2RpbmcIAssBAAdyZWxlYXNlCQBXAs0MAs4AjgEA"
    "EG1ydEVuY29kZXJMb2dnZWQSAAkBkwgC0QEADnNldENsZWFyQ29sb3I6CgBXAtMMAtQC1QEAFW1z"
    "Z1NlbmRWb2lkQ2xlYXJDb2xvcgEASShMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtM"
    "amF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtEREREKVYKAtcC2AcC2QwALgLaAQBFY29t"
    "L21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQ29tcGlsZWRSZW5kZXJQaXBlbGluZSRD"
    "cmVhdGVJbmZvAQBAKClMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvUmVuZGVy"
    "UGFzc0xheW91dCRTdWJwYXNzOwoAMQLcDALdACYBABByZW5kZXJQYXNzTGF5b3V0CALfAQAPc2V0"
    "UGl4ZWxGb3JtYXQ6CgLXAuEMAuIAGQEAEWNvbG9yVGFyZ2V0U3RhdGVzBwLkAQA0Y29tL21vamFu"
    "Zy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQ29sb3JUYXJnZXRTdGF0ZQgC5gEADXNldFdyaXRl"
    "TWFzazoJAugC6QcC6gwC6wLsAQA2Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRs"
    "L01UTENvbG9yV3JpdGVNYXNrAQADQWxsAQA4TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVu"
    "ZGVyL210bC9NVExDb2xvcldyaXRlTWFzazsJAugBqAoC4wLvDALwAD4BAAl3cml0ZU1hc2sKAugC"
    "8gwBpQLzAQAEKEkpSgoC4wL1DAL2AvcBAA1ibGVuZEZ1bmN0aW9uAQAWKClMamF2YS91dGlsL09w"
    "dGlvbmFsOwoC+QL6BwL7DAL8APABABJqYXZhL3V0aWwvT3B0aW9uYWwBAAZvckVsc2UHAv4BADFj"
    "b20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZEZ1bmN0aW9uCAMAAQATc2V0"
    "QmxlbmRpbmdFbmFibGVkOggDAgEAFXNldFJnYkJsZW5kT3BlcmF0aW9uOgoDBAMFBwMGDAMHAwgB"
    "ADZjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQmxlbmRPcGVyYXRpb24B"
    "AAZ2YWx1ZXMBADsoKVtMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTEJs"
    "ZW5kT3BlcmF0aW9uOwoC/QMKDADVAwsBADUoKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9w"
    "aXBlbGluZS9CbGVuZEVxdWF0aW9uOwoDDQMOBwMPDAMQAxEBADFjb20vbW9qYW5nL3JlbmRlcnBl"
    "YXJsL2FwaS9waXBlbGluZS9CbGVuZEVxdWF0aW9uAQACb3ABAC8oKUxjb20vbW9qYW5nL3JlbmRl"
    "cnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZE9wOwoDEwMUBwMVDAMWAD4BACtjb20vbW9qYW5nL3Jl"
    "bmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZE9wAQAHb3JkaW5hbAkDBAGoCAMZAQAXc2V0QWxw"
    "aGFCbGVuZE9wZXJhdGlvbjoKAv0DGwwDHAMLAQAFYWxwaGEIAx4BABhzZXRTb3VyY2VSR0JCbGVu"
    "ZEZhY3RvcjoKAw0DIAwDIQMiAQAMc291cmNlRmFjdG9yAQAzKClMY29tL21vamFuZy9yZW5kZXJw"
    "ZWFybC9hcGkvcGlwZWxpbmUvQmxlbmRGYWN0b3I7CgMkAyUHAyYMAaUDJwEAM2NvbS9tZXRhbGx1"
    "bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExCbGVuZEZhY3RvcgEAaChMY29tL21vamFuZy9y"
    "ZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQmxlbmRGYWN0b3I7KUxjb20vbWV0YWxsdW0vY2xpZW50"
    "L21ldGFsL3JlbmRlci9tdGwvTVRMQmxlbmRGYWN0b3I7CQMkAagIAyoBAB1zZXREZXN0aW5hdGlv"
    "blJHQkJsZW5kRmFjdG9yOgoDDQMsDAMtAyIBAApkZXN0RmFjdG9yCAMvAQAac2V0U291cmNlQWxw"
    "aGFCbGVuZEZhY3RvcjoIAzEBAB9zZXREZXN0aW5hdGlvbkFscGhhQmxlbmRGYWN0b3I6CQBXAzMM"
    "AzQAjgEAEW1ydFBpcGVsaW5lTG9nZ2VkEgAKAZMIAzcBAA9saWJvYmpjLkEuZHlsaWILAzkDOgcD"
    "OwwDPAM9AQAXamF2YS9sYW5nL2ZvcmVpZ24vQXJlbmEBAAZnbG9iYWwBABsoKUxqYXZhL2xhbmcv"
    "Zm9yZWlnbi9BcmVuYTsLAz8DQAcDQQwDQgNDAQAeamF2YS9sYW5nL2ZvcmVpZ24vU3ltYm9sTG9v"
    "a3VwAQANbGlicmFyeUxvb2t1cAEATShMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL2ZvcmVp"
    "Z24vQXJlbmE7KUxqYXZhL2xhbmcvZm9yZWlnbi9TeW1ib2xMb29rdXA7CwM/A0UMA0YDRwEADGxv"
    "YWRlckxvb2t1cAEAIigpTGphdmEvbGFuZy9mb3JlaWduL1N5bWJvbExvb2t1cDsKAFcDSQwDSgNH"
    "AQAKb2JqY0xvb2t1cAsDPwNMDANNA04BAARmaW5kAQAoKExqYXZhL2xhbmcvU3RyaW5nOylMamF2"
    "YS91dGlsL09wdGlvbmFsOxIACwNQDABGA1EBADEoTGphdmEvbGFuZy9TdHJpbmc7KUxqYXZhL3V0"
    "aWwvZnVuY3Rpb24vU3VwcGxpZXI7CgL5A1MMA1QDVQEAC29yRWxzZVRocm93AQAxKExqYXZhL3V0"
    "aWwvZnVuY3Rpb24vU3VwcGxpZXI7KUxqYXZhL2xhbmcvT2JqZWN0OwkAVwNXDANYA1kBAAZMSU5L"
    "RVIBABpMamF2YS9sYW5nL2ZvcmVpZ24vTGlua2VyOwcDWwEAH2phdmEvbGFuZy9mb3JlaWduL0xp"
    "bmtlciRPcHRpb24LA1oDXQwDXgNfAQAIY3JpdGljYWwBACQoWilMamF2YS9sYW5nL2ZvcmVpZ24v"
    "TGlua2VyJE9wdGlvbjsLA2EDYgcDYwwDZANlAQAYamF2YS9sYW5nL2ZvcmVpZ24vTGlua2VyAQAO"
    "ZG93bmNhbGxIYW5kbGUBAIooTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEv"
    "bGFuZy9mb3JlaWduL0Z1bmN0aW9uRGVzY3JpcHRvcjtbTGphdmEvbGFuZy9mb3JlaWduL0xpbmtl"
    "ciRPcHRpb247KUxqYXZhL2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZTsJAFcDZwwDaADkAQAJU0VM"
    "RUNUT1JTCwDsAYwJAFcDawwDbANtAQAScmVnaXN0ZXJOYW1lSGFuZGxlAQAfTGphdmEvbGFuZy9p"
    "bnZva2UvTWV0aG9kSGFuZGxlOwgDbwEAEHNlbF9yZWdpc3Rlck5hbWUJA3EDcgcDcwwDdAN1AQAd"
    "amF2YS9sYW5nL2ZvcmVpZ24vVmFsdWVMYXlvdXQBAAdBRERSRVNTAQAhTGphdmEvbGFuZy9mb3Jl"
    "aWduL0FkZHJlc3NMYXlvdXQ7BwN3AQAeamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0CwN5"
    "A3oHA3sMACIDfAEAJGphdmEvbGFuZy9mb3JlaWduL0Z1bmN0aW9uRGVzY3JpcHRvcgEAaShMamF2"
    "YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0O1tMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5"
    "b3V0OylMamF2YS9sYW5nL2ZvcmVpZ24vRnVuY3Rpb25EZXNjcmlwdG9yOwoAVwN+DAN/A4ABAAhk"
    "b3duY2FsbAEAWShMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL2ZvcmVpZ24vRnVuY3Rpb25E"
    "ZXNjcmlwdG9yOylMamF2YS9sYW5nL2ludm9rZS9NZXRob2RIYW5kbGU7CwM5A4IMA4MCcAEADGFs"
    "bG9jYXRlRnJvbQoDhQOGBwOHDAOIA4kBAB1qYXZhL2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZQEA"
    "C2ludm9rZUV4YWN0AQBEKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OylMamF2YS9s"
    "YW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDsLAOwB3gkAVwOMDAONAOQBAAdDTEFTU0VTCQBXA48M"
    "A5ADbQEADmdldENsYXNzSGFuZGxlCAOSAQANb2JqY19nZXRDbGFzcxIADAGTCQBXA5UMA5YDbQEA"
    "D21zZ1NlbmRJZEhhbmRsZQgDmAEADG9iamNfbXNnU2VuZAoDhQOaDAOIAnkJAFcDnAwDnQNtAQAR"
    "bXNnU2VuZElkSWRIYW5kbGUKA4UDnwwDiAKqCQBXA6EMA6IDbQEAE21zZ1NlbmRJZExvbmdIYW5k"
    "bGUJA3EDpAwDpQOmAQAJSkFWQV9MT05HAQAmTGphdmEvbGFuZy9mb3JlaWduL1ZhbHVlTGF5b3V0"
    "JE9mTG9uZzsKA4UDqAwDiAKGCQBXA6oMA6sDbQEAEW1zZ1NlbmRWb2lkSGFuZGxlCwN5A60MA64D"
    "rwEABm9mVm9pZAEASShbTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeUxheW91dDspTGphdmEvbGFu"
    "Zy9mb3JlaWduL0Z1bmN0aW9uRGVzY3JpcHRvcjsKA4UDsQwDiALFCQBXA7MMA7QDbQEAE21zZ1Nl"
    "bmRWb2lkSWRIYW5kbGUKA4UDtgwDiAKRCQBXA7gMA7kDbQEAFW1zZ1NlbmRWb2lkTG9uZ0hhbmRs"
    "ZQoDhQO7DAOIApkJAFcDvQwDvgNtAQAXbXNnU2VuZFZvaWREb3VibGVIYW5kbGUJA3EDwAwDwQPC"
    "AQALSkFWQV9ET1VCTEUBAChMamF2YS9sYW5nL2ZvcmVpZ24vVmFsdWVMYXlvdXQkT2ZEb3VibGU7"
    "CgOFA8QMA4gCoQkAVwPGDAPHA20BABttc2dTZW5kVm9pZENsZWFyQ29sb3JIYW5kbGUJAFcDyQwD"
    "ygPLAQALQ0xFQVJfQ09MT1IBACBMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0OwsDOQPN"
    "DAPOAz0BAApvZkNvbmZpbmVkCwM5A9AMA9ED0gEACGFsbG9jYXRlAQBDKExqYXZhL2xhbmcvZm9y"
    "ZWlnbi9NZW1vcnlMYXlvdXQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwsBRAPU"
    "DAPVA9YBAANzZXQBAC0oTGphdmEvbGFuZy9mb3JlaWduL1ZhbHVlTGF5b3V0JE9mRG91YmxlO0pE"
    "KVYFAAAAAAAAAAgFAAAAAAAAABAFAAAAAAAAABgLAzkD3gwD3wAGAQAFY2xvc2UKAsYD4QwD4gPj"
    "AQANYWRkU3VwcHJlc3NlZAEAGChMamF2YS9sYW5nL1Rocm93YWJsZTspVgkAVwPlDAPmA20BABlt"
    "c2dTZW5kVm9pZFZpZXdwb3J0SGFuZGxlCQBXA+gMA+kDywEACFZJRVdQT1JUBQAAAAAAAAAgBQAA"
    "AAAAAAAoEgANAZMKAdQD8AwD8QIwAQAXbWV0YWxsdW1fcmVsZWFzZV9vYmplY3QEP0AAAAoB0AP0"
    "DAAFA/UBAAYoSUZaKVYJA/cD+AcD+QwD+gP7AQAvY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkv"
    "dGV4dHVyZXMvQWRkcmVzc01vZGUBAA1DTEFNUF9UT19FREdFAQAxTGNvbS9tb2phbmcvcmVuZGVy"
    "cGVhcmwvYXBpL3RleHR1cmVzL0FkZHJlc3NNb2RlOwkD/QP+BwP/DAQABAEBAC5jb20vbW9qYW5n"
    "L3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9GaWx0ZXJNb2RlAQAHTkVBUkVTVAEAMExjb20vbW9q"
    "YW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9GaWx0ZXJNb2RlOwoEAwQEBwQFDAQGBAcBABhq"
    "YXZhL3V0aWwvT3B0aW9uYWxEb3VibGUBAAVlbXB0eQEAHCgpTGphdmEvdXRpbC9PcHRpb25hbERv"
    "dWJsZTsKAA8ECQwECgQLAQANY3JlYXRlU2FtcGxlcgEBDyhMY29tL21vamFuZy9yZW5kZXJwZWFy"
    "bC9hcGkvdGV4dHVyZXMvQWRkcmVzc01vZGU7TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3Rl"
    "eHR1cmVzL0FkZHJlc3NNb2RlO0xjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9G"
    "aWx0ZXJNb2RlO0xjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9GaWx0ZXJNb2Rl"
    "O0lMamF2YS91dGlsL09wdGlvbmFsRG91YmxlOylMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkv"
    "dGV4dHVyZXMvR3B1U2FtcGxlcjsHBA0BABVqYXZhL3V0aWwvV2Vha0hhc2hNYXAKBAwAAwoEEAQR"
    "BwQSDAQTBBQBABVqYXZhL3V0aWwvQ29sbGVjdGlvbnMBAA9zeW5jaHJvbml6ZWRNYXABACAoTGph"
    "dmEvdXRpbC9NYXA7KUxqYXZhL3V0aWwvTWFwOwcEFgEAGWphdmEvdXRpbC9JZGVudGl0eUhhc2hN"
    "YXAKBBUAAwsDYQQZDAQaBBsBAAxuYXRpdmVMaW5rZXIBABwoKUxqYXZhL2xhbmcvZm9yZWlnbi9M"
    "aW5rZXI7CwN2BB0MBB4EHwEADHN0cnVjdExheW91dAEAQyhbTGphdmEvbGFuZy9mb3JlaWduL01l"
    "bW9yeUxheW91dDspTGphdmEvbGFuZy9mb3JlaWduL1N0cnVjdExheW91dDsHBCEBACZqYXZhL3V0"
    "aWwvY29uY3VycmVudC9Db25jdXJyZW50SGFzaE1hcAoEIAADAQAJU2lnbmF0dXJlAQBvTGphdmEv"
    "dXRpbC9NYXA8TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsRGV2aWNlO0xj"
    "b20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVTYW1wbGVyOz47AQAPTUFYX1RF"
    "WEVMX1ZJRVdTAQANQ29uc3RhbnRWYWx1ZQMAAACAAQCgTGphdmEvdXRpbC9NYXA8TGNvbS9tZXRh"
    "bGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsR3B1QnVmZmVyO0xqYXZhL3V0aWwvTGlua2Vk"
    "SGFzaE1hcDxMamF2YS91dGlsL0xpc3Q8TGphdmEvbGFuZy9Mb25nOz47TGphdmEvbGFuZy9mb3Jl"
    "aWduL01lbW9yeVNlZ21lbnQ7Pjs+OwEADkxPQURfRE9OVF9DQVJFBQAAAAAAAAAAAQAETE9BRAUA"
    "AAAAAAAAAQEACkxPQURfQ0xFQVIBAAVTVE9SRQEAD1NUT1JFX0RPTlRfQ0FSRQEARExqYXZhL3V0"
    "aWwvTWFwPExqYXZhL2xhbmcvU3RyaW5nO0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50"
    "Oz47AQAEQ29kZQEAD0xpbmVOdW1iZXJUYWJsZQEAhChMY29tL21ldGFsbHVtL2NsaWVudC9tZXRh"
    "bC9yZW5kZXIvTWV0YWxEZXZpY2U7SkxqYXZhL3V0aWwvZnVuY3Rpb24vQm9vbGVhblN1cHBsaWVy"
    "O1opTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2RldmljZS9HcHVTdXJmYWNlOwEADVN0YWNr"
    "TWFwVGFibGUBAEwoTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBh"
    "c3NEZXNjcmlwdG9yOylMamF2YS91dGlsL0xpc3Q7AQCTKExjb20vbW9qYW5nL3JlbmRlcnBlYXJs"
    "L2FwaS9jb21tYW5kcy9SZW5kZXJQYXNzRGVzY3JpcHRvcjspTGphdmEvdXRpbC9MaXN0PExjb20v"
    "bW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQYXNzRGVzY3JpcHRvciRBdHRh"
    "Y2htZW50Oz47AQAMcmVnaXN0ZXJQYXNzAQCJKExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3Jl"
    "bmRlci9NZXRhbENvbW1hbmRFbmNvZGVyJE1ldGFsUmVuZGVyUGFzc0hhbmRsZTtMY29tL21vamFu"
    "Zy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0b3I7KVYBAA9yb3Rh"
    "dGVUcmFuc2llbnQBADooTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsVHJh"
    "bnNpZW50TWVtb3J5OylWBwQ+AQASamF2YS9sYW5nL1J1bm5hYmxlAQANYWN0aXZlU3VicGFzcwEA"
    "jChMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxDb21tYW5kRW5jb2RlciRN"
    "ZXRhbFJlbmRlclBhc3NIYW5kbGU7KUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGlu"
    "ZS9SZW5kZXJQYXNzTGF5b3V0JFN1YnBhc3M7AQALbmV4dFN1YnBhc3MBAE8oTGNvbS9tZXRhbGx1"
    "bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tbWFuZEVuY29kZXIkTWV0YWxSZW5kZXJQYXNz"
    "SGFuZGxlOylWAQATYmluZElucHV0QXR0YWNobWVudAEAeyhMY29tL21ldGFsbHVtL2NsaWVudC9t"
    "ZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNzO0xqYXZhL2xhbmcvU3RyaW5nO0xjb20vbW9qYW5n"
    "L3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlVmlldzspVgEAE2RyYXdNdWx0aXBs"
    "ZUluZGV4ZWQBAI0oTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tbWFu"
    "ZEVuY29kZXIkTWV0YWxSZW5kZXJQYXNzSGFuZGxlO0xqYXZhL3V0aWwvQ29sbGVjdGlvbjtMamF2"
    "YS91dGlsL0NvbGxlY3Rpb247TGphdmEvbGFuZy9PYmplY3Q7KVYBABlwdXNoVGV4ZWxCdWZmZXJE"
    "ZXNjcmlwdG9yAQDBKExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFJlbmRl"
    "clBhc3M7TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExSZW5kZXJDb21t"
    "YW5kRW5jb2RlcjtMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxDb21waWxl"
    "ZFJlbmRlclBpcGVsaW5lJFJlc291cmNlQmluZGluZzspVgEADGNsZWFyU3RlbmNpbAEANChMY29t"
    "L21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1VGV4dHVyZTtCKVYBAAtzZXRWaWV3"
    "cG9ydAEAOShMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxSZW5kZXJQYXNz"
    "O0lJSUkpVgEAC2JsaXRFbmNvZGVyAQB0KExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRl"
    "ci9NZXRhbENvbW1hbmRFbmNvZGVyOylMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIv"
    "bXRsL01UTEJsaXRDb21tYW5kRW5jb2RlcjsBAA1yZW5kZXJFbmNvZGVyAQAKRXhjZXB0aW9ucwEA"
    "FGNvbmZpZ3VyZU1ydFBpcGVsaW5lAQBrKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50"
    "O0xjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9Db21waWxlZFJlbmRlclBpcGVs"
    "aW5lJENyZWF0ZUluZm87KVYBABFsYW1iZGEkZG93bmNhbGwkMAEANShMamF2YS9sYW5nL1N0cmlu"
    "ZzspTGphdmEvbGFuZy9JbGxlZ2FsU3RhdGVFeGNlcHRpb247AQAYbGFtYmRhJGV2aWN0VGV4ZWxW"
    "aWV3cyQwAQAibGFtYmRhJHB1c2hUZXhlbEJ1ZmZlckRlc2NyaXB0b3IkMAEATChMY29tL21ldGFs"
    "bHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxHcHVCdWZmZXI7KUxqYXZhL3V0aWwvTGlua2Vk"
    "SGFzaE1hcDsBABxsYW1iZGEkYmluZElucHV0QXR0YWNobWVudCQwAQBgKExjb20vbWV0YWxsdW0v"
    "Y2xpZW50L21ldGFsL3JlbmRlci9NZXRhbERldmljZTspTGNvbS9tb2phbmcvcmVuZGVycGVhcmwv"
    "YXBpL3RleHR1cmVzL0dwdVNhbXBsZXI7AQAIPGNsaW5pdD4BAApTb3VyY2VGaWxlAQAbQW1ldGh5"
    "c3RNZXRhbDI2NENvbXBhdC5qYXZhAQAQQm9vdHN0cmFwTWV0aG9kcwgEXwEAUltBbWV0aHlzdF0g"
    "TWV0YWwgc3VicGFzcyBoYXMgASBjb2xvdXIgYXR0YWNobWVudHM7IG9ubHkgdGhlIGZpcnN0IHR3"
    "byBhcmUgcmVuZGVyZWQQAPAPBgRiCgBXBGMMBFgEWRAEWQgEZgEAFk1pc3NpbmcgdGV4ZWwgYnVm"
    "ZmVyIAEIBGgBACJUZXhlbCBidWZmZXIgASBpcyBtaXNzaW5nIGEgZm9ybWF0CARqAQAuVGV4ZWwg"
    "YnVmZmVyIAEgbGVuZ3RoIAEgaXMgbm90IGEgdmFsaWQgASByYW5nZQ8GBGwKAFcEbQwEVgRXEARX"
    "CARwAQAxRmFpbGVkIHRvIGNyZWF0ZSBNZXRhbCB0ZXhlbCBidWZmZXIgdGV4dHVyZSBmb3IgARAA"
    "Bg8GBHMKAFcEdAwEVQIwCAR2AQBbW0FtZXRoeXN0XSBNZXRhbCBzZXRWaWV3cG9ydCgBLCABLCAB"
    "LCABKSBpZ25vcmVkIChubyBzZXRWaWV3cG9ydCBpbiBtZXRhbGx1bSBuYXRpdmUgYnJpZGdlKQgE"
    "eAEAJltBbWV0aHlzdF0gTWV0YWwgTVJUIGVuY29kZXIgZmFpbGVkOiABCAR6AQA4W0FtZXRoeXN0"
    "XSBNZXRhbCBNUlQgcGlwZWxpbmUgZGVzY3JpcHRvciBzZXR1cCBmYWlsZWQ6IAEQALwPBgR9CgBX"
    "BH4MBFMEVBAEgAEAIygpTGphdmEvbGFuZy9JbGxlZ2FsU3RhdGVFeGNlcHRpb247CASCAQAdT2Jq"
    "ZWN0aXZlLUMgY2xhc3MgASBub3QgZm91bmQIBIQBABYBIG5vdCBmb3VuZCBpbiBsaWJvYmpjDwYE"
    "hgoEhwSIBwSJDAE1BIoBACRqYXZhL2xhbmcvaW52b2tlL1N0cmluZ0NvbmNhdEZhY3RvcnkBAJgo"
    "TGphdmEvbGFuZy9pbnZva2UvTWV0aG9kSGFuZGxlcyRMb29rdXA7TGphdmEvbGFuZy9TdHJpbmc7"
    "TGphdmEvbGFuZy9pbnZva2UvTWV0aG9kVHlwZTtMamF2YS9sYW5nL1N0cmluZztbTGphdmEvbGFu"
    "Zy9PYmplY3Q7KUxqYXZhL2xhbmcvaW52b2tlL0NhbGxTaXRlOw8GBIwKBI0EjgcEjwwEkASRAQAi"
    "amF2YS9sYW5nL2ludm9rZS9MYW1iZGFNZXRhZmFjdG9yeQEAC21ldGFmYWN0b3J5AQDMKExqYXZh"
    "L2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZXMkTG9va3VwO0xqYXZhL2xhbmcvU3RyaW5nO0xqYXZh"
    "L2xhbmcvaW52b2tlL01ldGhvZFR5cGU7TGphdmEvbGFuZy9pbnZva2UvTWV0aG9kVHlwZTtMamF2"
    "YS9sYW5nL2ludm9rZS9NZXRob2RIYW5kbGU7TGphdmEvbGFuZy9pbnZva2UvTWV0aG9kVHlwZTsp"
    "TGphdmEvbGFuZy9pbnZva2UvQ2FsbFNpdGU7AQAMSW5uZXJDbGFzc2VzAQAHU3VicGFzcwEACkF0"
    "dGFjaG1lbnQBAApDbGVhclZhbHVlAQAVTWV0YWxSZW5kZXJQYXNzSGFuZGxlBwSYAQAuY29tL21v"
    "amFuZy9yZW5kZXJwZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzcwEABERyYXcHBJsBADxjb20v"
    "bWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbENvbXBpbGVkUmVuZGVyUGlwZWxpbmUB"
    "AA9SZXNvdXJjZUJpbmRpbmcBAAVFbnRyeQcEnwEAOmNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBp"
    "L3BpcGVsaW5lL0NvbXBpbGVkUmVuZGVyUGlwZWxpbmUBAApDcmVhdGVJbmZvAQAGT3B0aW9uBwSj"
    "AQAkamF2YS9sYW5nL2ZvcmVpZ24vVmFsdWVMYXlvdXQkT2ZMb25nAQAGT2ZMb25nBwSmAQAmamF2"
    "YS9sYW5nL2ZvcmVpZ24vVmFsdWVMYXlvdXQkT2ZEb3VibGUBAAhPZkRvdWJsZQcEqQEAJWphdmEv"
    "bGFuZy9pbnZva2UvTWV0aG9kSGFuZGxlcyRMb29rdXAHBKsBAB5qYXZhL2xhbmcvaW52b2tlL01l"
    "dGhvZEhhbmRsZXMBAAZMb29rdXAAMQBXAAIAAAAeABoBVQDkAAEEIwAAAAIEJAAKAg0AjgAAAAoC"
    "EgCOAAAACgM0AI4AAAAKAs4AjgAAAAoBLACOAAAAGgQlAIYAAQQmAAAAAgQnABoBzgDkAAEEIwAA"
    "AAIEKAAKAeMAhgAAABoEKQCKAAEEJgAAAAIEKgAaBCwAigABBCYAAAACBC0AGgQvAIoAAQQmAAAA"
    "AgKUABoEMACKAAEEJgAAAAIELQAaBDEAigABBCYAAAACBCoAGgNYA1kAAAAaA8oDywAAABoD6QPL"
    "AAAAGgNoAOQAAQQjAAAAAgQyABoDjQDkAAEEIwAAAAIEMgBKA5ADbQAAAEoDbANtAAAASgOWA20A"
    "AABKA50DbQAAAEoDogNtAAAASgOrA20AAABKA7QDbQAAAEoDuQNtAAAASgO+A20AAABKA8cDbQAA"
    "AEoD5gNtAAAALQACAAUABgABBDMAAAAhAAEAAQAAAAUqtwABsQAAAAEENAAAAAoAAgAAAEsABABM"
    "AAkAEgQ1AAEEMwAAAD8ABAAFAAAAFhUEmQANuwAHWRIJtwALvyofLbYADrAAAAACBDQAAAAOAAMA"
    "AABQAAUAUQAPAFQENgAAAAMAAQ8ACQA0BDcAAgQzAAAB7gAHAAcAAAEeKrYAFEwrxgAMK7kAGgEA"
    "mQAHuAAgsCq2ACNNLMYAbyy2ACe5ABoBAJoAYywDtgAstgAwTrsANlm3ADg6BAM2BRUFLbkAOQEA"
    "ogA2LRUFuQA/AgA2BhUGmwAhFQYruQBDAQCiABYZBCsVBrkARAIAwABIuQBKAgBXhAUBp//FGQS5"
    "ABoBAJoABhkEsLsANlm3ADhOLMcABwGnAAcstgBOOgQDNgUVBSu5AEMBAKIAPhkExgAhFQUZBLkA"
    "QwEAogAVGQQVBbkARAIAwABRtgBTmQAVLSsVBbkARAIAwABIuQBKAgBXhAUBp/+9LbkAGgEAmQAs"
    "KrgAVjoFGQXGACEtuwBIWRkFtgBcGQW2AGAZBbYAYwG3AGa5AEoCAFctsAAAAAIENAAAAHoAHgAA"
    "AFkAAQBaAAUAWwASAFwAFgBeABsAXwArAGAANABhAD0AYgBLAGMAVQBkAGUAZQB4AGIAfgBoAIgA"
    "aQCLAGwAkwBuAKEAbwCvAHAAxABxANIAcgDkAG8A6gB1APMAfQD0AH4A+QB/AP4AgAEFAIEBFgCA"
    "ARwAhQQ2AAAAPgAN/AASBwAbA/8AKQAGBwAVBwAbBwAoBwA6BwAbAQAAN/oABfkADPwADwcAG0MH"
    "ABv9AAQHABsBLRH6AAUxBCMAAAACBDgACQBaAFsAAQQzAAABJQACAAUAAACgKrYAFEwrxgAMK7kA"
    "GgEAmQAFAbAqtgAjTSzGADcstgAnuQAaAQCaACssA7YALLYAaT4dmwAYHSu5AEMBAKIADisduQBE"
    "AgDAAEiwHZwABQGwLMcABwGnAAcstgBOTi3GAD8DNgQVBCu5AEMBAKIAMRUELbkAQwEAogAmLRUE"
    "uQBEAgDAAFG2AGyZAA8rFQS5AEQCAMAASLCEBAGn/8oBsAAAAAIENAAAAEoAEgAAAIoAAQCLAAUA"
    "jAASAI0AFACPABkAkAApAJEAMgCSAEAAkwBLAJUATwCWAFEAmgBeAJsAYgCcAHsAnQCMAJ4AmACc"
    "AJ4AogQ2AAAAIwAJ/AASBwAbAf0ANgcAKAH6AAUHQwcAG/0ABwcAGwEy+gAFAAoAeAB5AAEEMwAA"
    "AJUAAgAFAAAASRwEYD4dKrYAJ7kAQwEAogA5Kh22ACw6BBkEtgBpG58AIRkEtgAwG5G5AG8CAJoA"
    "EhkEtgBzG5G5AG8CAJkABQSshAMBp//AA6wAAAACBDQAAAAiAAgAAACoABEAqQAYAKoAIwCrADIA"
    "rAA/AK0AQQCoAEcAsAQ2AAAAEgAE/AAEAfwAOgcAMfoAAfoABQAKAMUAxgABBDMAAABCAAMABAAA"
    "ABYttgBjmgAMKhscuAB2mQAHBKcABAOsAAAAAgQ0AAAADgADAAAAtwAKALgAFQC3BDYAAAAGAAMQ"
    "A0ABAAkEOQQ6AAEEMwAAAzYABgAKAAAB3CortQB6Kiu2ACO1AIAqA7UAgyoJtQCHKgO1AIsqtACP"
    "TSwBtQCTLAG1AJksA7UAnSwEtQCgLAS1AKMsBLUApiwEtQCpLLgArCu2ACNOLcYADy22ACe5ABoB"
    "AJkAZCu2ABS5ALABADoEGQS5ALQBAJkAThkEuQC5AQDAAEg6BRkFtgBcLLQAvaYAFSwZBbYAYLUA"
    "oCwZBbYAY7UAoxkFtgBcLLQAwKYAFSwZBbYAYLUApiwZBbYAY7UAqaf/rrErtgAUOgQtA7YALDoF"
    "GQW2ADA6BgM2BxUHGQa5ADkBAKIAmhkGFQe5AD8CADYIFQibAIQVCBkEuQBDAQChAAanAHUqWbQA"
    "hwoVCHmBtQCHGQQVCLkARAIAwABIOgkVB5oAHCwZCbYAYLUAoCwtFQgDGQm4AMO1AKOnADwVBwSg"
    "ADYsGQm2AFy1AJMsGQm2AGC1AMcsLRUIAxkJuADDtQDKGQm2AM3GAA8sGQm2AM22ANG1AJmEBwGn"
    "/2AZBbYAaTYHFQebADgVBxkEuQBDAQCiACwqBLUAixkEFQe5AEQCAMAASDoILBkItgBgtQCmLC0V"
    "BwMZCLgAw7UAqRkGuQDXAQCZABcsBLUAnSwDtQCgLAO1AKMsAbUA2Cy4AKyxAAAAAgQ0AAAA8gA8"
    "AAAAxQAFAMYADQDHABIAyAAXAMkAHADKACEAywAmAMwAKwDQADAA0QA1ANIAOgDTAD8A1ABEANUA"
    "SADWAE0A1wBdANsAfgDcAIoA3QCTAN4AnADgAKgA4QCxAOIAugDkAL0A5QC+AOcAvwDoAMQA6QDL"
    "AOoA0gDrAOEA7ADsAO0A/QDuAQAA8AENAPEBEQDyARsA8wEgAPQBKQD1ATkA9wE/APgBSAD5AVEA"
    "+gFeAPwBZgD9AXIA6wF4AQEBfwECAZABAwGVAQQBmQEFAaMBBgGsARQBuQEXAcMBHAHIAR0BzQEe"
    "AdIBHwHXASUB2wEmBDYAAABQAA39AF0HAJQHACj8AAoHALX8ADMHAEj6AB36AAIA/wAWAAgHAHsH"
    "ABUHAJQHACgHABsHADEHADoBAAD8ACoB/AA4BwBI+QA4+gAF/ABAAR0ACgCuAK8AAQQzAAABAQAD"
    "AAMAAACVKrQA20wqtAC9xgApK7QA3yq0AL25AOUBALkA6wIAwADxTSzGAA8qtADYxwAIKiy1ANgq"
    "tACTxgApK7QA3yq0AJO5AOUBALkA6wIAwADxTSzGAA8qtACZxwAIKiy1AJkqtADAxgAxK7QA8yq0"
    "AMC5AOUBALkA6wIAwAD2TSzGABcqtAD4mgAQKgS1APgqLLYA+7UA/7EAAAACBDQAAABKABIAAAE9"
    "AAUBPgAMAT8AFAFAACIBQQAtAUIAMgFFADkBRgBBAUcATwFIAFoBSQBfAUwAZgFNAG4BTgB8AU8A"
    "hwFQAIwBUQCUAVQENgAAAAoAA/wAMgcA4Cw0AAkEOwQ8AAEEMwAAAHEAAgADAAAALyq0AQO2AQlM"
    "KrQBD7YBCU0rxgAOKrQBErQBFSu2ARksxgAOKrQBErQBFSy2ARmxAAAAAgQ0AAAAHgAHAAABYQAI"
    "AWIAEAFjABQBZAAfAWYAIwFnAC4BaQQ2AAAADAAC/QAfBwQ9BwQ9DgAJBD8EQAABBDMAAABzAAMA"
    "AwAAADQqtACATCvGAA8rtgAnuQAaAQCZAAUBsCq0AIMrtgAnuQBDAQAEZLgBHj0rHAO4ASS2ACyw"
    "AAAAAgQ0AAAAHgAHAAABbQAFAW4AFQFvABcBcQAcAXIAJgFxACoBcwQ2AAAACQAC/AAVBwAoAQAJ"
    "BEEEQgABBDMAAAN/AAYACwAAAhEqtACATCq0AHpNK8YAGSzGABUqtACDK7YAJ7kAQwEABGShAASx"
    "KrQAj04tuAEnKlm0AIMEYLUAgysqtACDtgAsOgQstgAUOgUZBLYAMDoGLQG1AJMtAbUAmRkGuQDX"
    "AQCZABotAbUA2C0EtQCdLQO1AKAtA7UAo6cA/S0DtQCdGQa5ADkBAAWkAB+yASqaABkEswEqsgEt"
    "GQa5ADkBALoBMwAAtgE3AzYHFQcZBrkAOQEABbgBHqIAvhkGFQe5AD8CADYIFQibAKgVCBkFuQBD"
    "AQChAAanAJkZBRUIuQBEAgDAAEg6CQE6ChkJtgDNxgAbKrQAhwoVCHl/CZSaAA0ZCbYAzbYA0ToK"
    "Klm0AIcKFQh5gbUAhxUHmgAuLRkJtgBctQC9LRkKtQDYLRkJtgBgtQCgLSsVCCq0AIMZCbgAw7UA"
    "o6cAKy0ZCbYAXLUAky0ZCrUAmS0ZCbYAYLUAxy0rFQgqtACDGQm4AMO1AMqEBwGn/zgZBLYAaTYH"
    "FQebAA8VBxkFuQBDAQChABAtAbUAwC0DtQD4pwBhGQUVB7kARAIAwABIOggtGQi2AFy1AMAtGQi2"
    "AGC1AKYtKxUHKrQAgxkIuADDtQCpGQi2AM3GAB8qtACLmgAYLQS1APgtGQi2AM22ATyNtQD/pwAI"
    "LQO1APgqBLUAiy24AKwttADbtgFALbQA27IBQ7UBSS22AUyxAAAAAgQ0AAABBgBBAAABgAAFAYEA"
    "CgGCABcBhAAkAYUAJQGHACoBiAAuAYkAOAGKAD0BiwBCAYwAQwGNAEgBjgBPAY8AVAGQAFkBkQBj"
    "AZYAaAGXAG0BmAByAZkAegGbAH8BnACQAZ0AlAGeAJkBnwCjAZ4ApgGiALkBowDEAaQA1QGlANgB"
    "pwDcAagA5gGpAOkBqgD/AawBCQGuARYBrwEbAbABJAGxASoBsgEzAbMBRgG2AU8BtwFVAbgBXgG5"
    "AW4BogF0Ab4BewG/AYwBwAGRAcEBmQHDAZ0BxAGnAcUBsAHGAbkBxwHJAckB2AHKAd0BywHtAc0B"
    "8gHPAfcB0wH7AdQCAgHVAgwB1wIQAdgENgAAAFAAD/0AJAcAKAcAFQD/AFQABwcAewcAKAcAFQcA"
    "lAcAMQcAGwcAOgAAK/wAAgH8AC4B/QAwBwBIBwDxPPgAJ/oABfwAFwEM/ABTBwBIBPoABAAJBEME"
    "RAABBDMAAABeAAQABAAAACksxwALKisBAbYBT7GyAVMqtAFWugFaAAC5AV4DAMABYk4qKywttgFP"
    "sQAAAAIENAAAABoABgAAAdwABAHdAAsB3gAMAeAAIQHkACgB5QQ2AAAAAwABDAAJBEUERgABBDMA"
    "AAC8AAYACAAAAFMruQFkAQA6BBkEuQC0AQCZAEMZBLkAuQEAOgUZBcABZzoGGQa2AWk6BxkHxgAM"
    "GQctKrkBbQMAKrQAjxkGtgFzBBkGtgF2GQa2AXkDtgF8p/+5sQAAAAIENAAAACoACgAAAesAGwHs"
    "ACIB7QApAe4ALgHvADcB8QBDAfIATAHxAE8B8wBSAfQENgAAACcAA/wACAcAtf4ALgcAAgcBZwcB"
    "bv8AGgAEBwB7BwFlBwFlBwACAAAACQRHBEgAAQQzAAACzAALABIAAAFcKrQBgCy2AYS2AYrAAY5O"
    "LccAFLsBkFkstgGEugGSAAC3AZW/LLYBljoEGQTHABS7AZBZLLYBhLoBmgAAtwGVvy22AZvAAZ86"
    "BRkEuAGhtAGnNwYZBLYBqjYILbYBrTcJFgkJlJ4ADhYJFQiFcQmUmQAbuwGQWSy2AYQWCRkEuAGx"
    "ugG3AAC3AZW/FgkVCIVtNwsZBbYBurkBvgEAuAHBFga4AcEttgHGuAHBFgu4AcG4Ack6DbIBzFk6"
    "D8KyAcwZBboBzwAAuQFeAwDAAdA6EBkQGQ22AdLAAUQ6DhkOxgALGQ64AdOZAD8ZBbYBuhYGLbYB"
    "xhYLChYJuAHZOg4ZDrgB05oAIhkQGQ0ZDrYB3VeyAeEEYLMB4bIB4REAgKQAByq4AeQZD8OnAAs6"
    "ERkPwxkRvxkOuAHTmQAUuwGQWSy2AYS6AecAALcBlb8rGQ4stgHohSy2Aeu2Ae6xAAIAvAEoASsA"
    "AAErATABKwAAAAIENAAAAKYAKQAAAg8ADwIQABMCEQAYAhIAJAIUACoCFQAvAhYANAIXAEACGQBJ"
    "AhoAUwIbAFoCHABgAh0AcgIeAHcCHwCKAiIAkgIjAKECJACwAiMAtQImALwCJwDGAigA0AIqANwC"
    "KwDpAiwA6wIuAPECLwD5Ai0A/gIxAQYCMgEQAjMBGAI0ASECNQElAjkBMwI6ATsCOwFAAj0BTAI/"
    "AVUCQAFYAj8BWwJBBDYAAACiAAn8ACQHAY78ABsHAFH/ADEACQcAlAcB7wcBhQcBjgcAUQcBnwQB"
    "BAAAF/8AXgAOBwCUBwHvBwGFBwGOBwBRBwGfBAEEBAcAGwcBRAcAAgcB0AAA+gA7/wAFAA0HAJQH"
    "Ae8HAYUHAY4HAFEHAZ8EAQQEBwAbAAcAAgABBwLG/wAHAAwHAJQHAe8HAYUHAY4HAFEHAZ8EAQQE"
    "BwAbBwFEAAAYAAoB5gCvAAEEMwAAAQsAAgAGAAAAnBBAPLIBzLkB9AEAuQH4AQBNsgHhG6QAhiy5"
    "ALQBAJkAfSy5ALkBAMAB+04tuQH9AQDAAdC2AgC5AfgBADoEsgHhG6QAQRkEuQC0AQCZADcZBLkA"
    "uQEAwAH7uQH9AQDAAUQ6BRkEuQIBAQCyAeEEZLMB4Sq0ANsZBboCAwAAtgIHp/++LbkB/QEAwAHQ"
    "tgIKmQAJLLkCAQEAp/95sQAAAAIENAAAAD4ADwAAAkYAAwJHABECSAAhAkkAKwJKAD4CSwBPAkwA"
    "YwJNAGoCTgByAk8AgAJSAIMCUwCSAlQAmAJWAJsCVwQ2AAAAGQAF/QARAQcAtf0ALAcB+wcAtfsA"
    "RPkAFAIACQRJBEoAAQQzAAAAQQACAAIAAAAUsgILmgAQBLMCC7IBLRMCDrYBN7EAAAACBDQAAAAS"
    "AAQAAAJaAAYCWwAKAlwAEwJfBDYAAAADAAETAAkESwRMAAEEMwAAAEgABQAFAAAAG7ICEJoAFwSz"
    "AhCyAS0bHB0VBLoCEwAAtgE3sQAAAAIENAAAABIABAAAAmMABgJkAAoCZQAaAmkENgAAAAMAARoA"
    "CQEpAK8AAQQzAAAARQABAAEAAAAbKrQA2McAESq0AJnHAAoqtAD4mQAIKrgCFlexAAAAAgQ0AAAA"
    "DgADAAACcQAVAnMAGgJ1BDYAAAAEAAIVBAAJBE0ETgABBDMAAAB/AAIAAwAAADoqtAIaTSzBAh6Z"
    "AAoswAIeTCuwKrYBQCq2AiC2AiRMKyq0Aiq2Ai0qK7UCGioDtQIxKrIBQ7UBSSuwAAAAAgQ0AAAA"
    "KgAKAAAChgARAocAEwKJABcCigAYAosAHwKMACcCjQAsAo4AMQKPADgCkAQ2AAAAAwABEwAJBE8C"
    "GQABBDMAAAA3AAEAAQAAAA4qtAI0xwAFAbAquAIWsAAAAAIENAAAAA4AAwAAApQABwKVAAkClwQ2"
    "AAAAAwABCQAKAkUCRgABBDMAAACEAAIAAgAAAEEDPCq0AL3GAA4qtACjmQAHGwSAPCq0AJPGAA4q"
    "tADKmQAHGwWAPCq0AMDGABUqtACpmgAKKrQA+JkABxsHgDwbrAAAAAIENAAAACIACAAAApwAAgKd"
    "ABACngAUAqAAIgKhACYCowA7AqUAPwKnBDYAAAAJAAT8ABQBERQDAAoCOgI7AAEEMwAAADcAAQAB"
    "AAAAFCq0AJ2ZAA4qtADAxgAHBKcABAOsAAAAAgQ0AAAABgABAAACrgQ2AAAABQACEkABAAoCGAIZ"
    "AAEEMwAAA2AADQAIAAABSCq4Ajg8G5oAVyq0AJPHAFAqtADYxwBJKrQAmccAQiq0APiaADsqtACg"
    "mgAKKrQA2MYALSq0AMDGABEqtACmmgAKKrQA+JkAGCq0AKOZABEqtADAxgAQKrQAqZoACSobuAI8"
    "sCq0ANtNLLQCGsYAKSy0AUnGABIstAFJsgFDuQJAAgCZABMstAIxKrgCQ34quAJDnwAOLLYBQCyy"
    "AUO1AUkqtAC9wAJHTiq0AMDHAAcBpwAKKrQAwMACRzoEKrQA2DoFKrQA+DYGLC0ZBCq0AL0DuQJJ"
    "AgAqtAC9A7kCTQIAGQXGAAcEpwAEAxkFxwAHC6cAChkFuQJQAQAZBccABwunAAoZBbkCUwEAGQXH"
    "AAcLpwAKGQW5AlYBABkFxwAHC6cAChkFuQJZAQAVBiq0AP+2Alw6BywQB7UCMSoBtQDYKgO1APgZ"
    "B7AAAAACBDQAAABuABsAAAKyAAUCwgBdAtEAYwLTAGgC1AB9AtcAigLYAI8C2QCVAt0AmQLeAKAC"
    "4ACoAuIAswLjALwC5ADCAuUAyALmANEC5wDbAugA6gLpAPoC6gEKAusBGgLsATAC5gE1Au4BOwLv"
    "AUAC8AFFAvEENgAAAZIAE/wAMwEUFAX8ACEHAOAPCvwAEgcCR0YHAkf/AC4ABwcAlAEHAOAHAkcH"
    "AkcHAPEBAAUHAOAHAkcHAkcBAf8AAAAHBwCUAQcA4AcCRwcCRwcA8QEABgcA4AcCRwcCRwEBAf8A"
    "CAAHBwCUAQcA4AcCRwcCRwcA8QEABgcA4AcCRwcCRwEBAf8ABgAHBwCUAQcA4AcCRwcCRwcA8QEA"
    "BwcA4AcCRwcCRwEBAQL/AAgABwcAlAEHAOAHAkcHAkcHAPEBAAcHAOAHAkcHAkcBAQEC/wAGAAcH"
    "AJQBBwDgBwJHBwJHBwDxAQAIBwDgBwJHBwJHAQEBAgL/AAgABwcAlAEHAOAHAkcHAkcHAPEBAAgH"
    "AOAHAkcHAkcBAQECAv8ABgAHBwCUAQcA4AcCRwcCRwcA8QEACQcA4AcCRwcCRwEBAQICAv8ACAAH"
    "BwCUAQcA4AcCRwcCRwcA8QEACQcA4AcCRwcCRwEBAQICAv8ABgAHBwCUAQcA4AcCRwcCRwcA8QEA"
    "CgcA4AcCRwcCRwEBAQICAgIACgI+Aj8AAQQzAAAIIwAOABYAAANJKrQA200bmQAJsgFDpwANKrQA"
    "vcACR7YCYE4qtACTxwAJsgFDpwANKrQAk8ACR7YCYDoEKrQAwMcACbIBQ6cADSq0AMDAAke2AmA6"
    "BSq0ANjHABEqtACZxwAKKrQA+JkABwSnAAQDNgYVBpoASCy0AhrBAe+ZAD4stAJhLbgCZJkAMyy0"
    "AmgZBbgCZJkAJyy0AUkZBLgCZJkAGyy0AjEquAJDfiq4AkOgAAsstAIawAHvsCy2AUAssgFDtQFJ"
    "G5kACiq0AMCnAAcqtAC9OgcZBwO5AkkCADYIGQcDuQJNAgA2CQE6CgE6CwM2DAM2DRMCa7gCbRMC"
    "cbgCc7gCdhMCergCc7gCdjoKEwJ8uAJtEwJ+uAJzuAJ2Og4ZDhMCgLgCc7gCdjoPG5oAHxkPEwKB"
    "uAJzCbgCgy0qtADYKrQAoCq0AKO4AocZBLIBQ7kCQAIAmgAgGQ8TAoG4AnMKuAKDGQQqtACZKrQA"
    "xyq0AMq4AocZBbIBQ7kCQAIAmgB1GQ4TAou4AnO4AnY6EBkQEwKMuAJzGQW4Ao4ZEBMCkrgCcyq0"
    "APiZAAkUApSnAA8qtACmmQAHCqcABAm4ApYZEBMCmrgCcyq0AKmaAAoqtAD4mQAHCqcABAm4ApYq"
    "tAD4mQASGRATApy4AnMqtAD/uAKeLLYCILYCojoQGRATAqW4AnMZDrgCpzoLGQvGABAZC7IBQ7kC"
    "QAIAmQAOuwGQWRMCq7cBlb8ZCxMCrbgCc7gCdlcENgy7Ae9ZGQu3Aq86ERkRLLQCKrICsbYCtxkL"
    "EwK6uAJzDg4VCIcVCYcOD7gCvCwZEbUCGiwquAJDtQIxLC21AmEsGQW1AmgsGQS1AUkENg0qAbUA"
    "2CoBtQCZKgO1APgZEToSGQrGACAZCrIBQ7kCQAIAmgATGQoTAsC4AnO4AsKnAAU6ExkSsDoOFQyZ"
    "ACMVDZoAHhkLEwLIuAJzuALCGQsTAsq4AnO4AsKnAAU6D7ICzJoAFwSzAsyyAS0ZDrgBsboCzwAA"
    "tgE3AToPGQrGACAZCrIBQ7kCQAIAmgATGQoTAsC4AnO4AsKnAAU6EBkPsDoUGQrGACAZCrIBQ7kC"
    "QAIAmgATGQoTAsC4AnO4AsKnAAU6FRkUvwAIAqYCsQK0AsYA7gKUArkCxgLFAtsC3gLGAw8DGgMd"
    "AsYA7gKUAyIAAAK5Av0DIgAAAzYDQQNEAsYDIgMkAyIAAAACBDQAAAHKAHIAAAL9AAUC/gAPAv8A"
    "GgMAACEDAQAnAwMAMwMEADoDBQBAAwYATAMHAGgDCQB8AwsAiAMMAJQDDQCfAw8ApAMQAKoDEQCy"
    "AxMAtgMUAL0DFQDBAxYAzgMXANgDGADiAxkA5QMaAOgDGwDrAxwA7gMeAPcDHwD6Ax4BAAMfAQMD"
    "HgEIAyABCwMhAREDIgEUAyABGQMjAR4DJAEhAyMBJgMlASoDJgEvAygBMwMnAUMDJgFGAywBUwMt"
    "AVgDLwFcAy4BbQMtAXADMwF9AzQBggM1AYUDNAGKAzYBlwM4AZ8DOQGsAzoBuAM4AbsDPwHAA0AB"
    "wwNBAdEDQgHWAz8B2QNDAeADRAHlA0UB7ANEAe8DSQHwA0oB+ANLAf0DTAICA0sCBwNOAhkDTwIk"
    "A1wCMANdAjMDXgI+A2ACSgNiAl8DZAJlA2UCbQNmAnIDZwJ4A2gCfgNpAoEDagKGA2sCiwNsApAD"
    "bQKUA4ACpgOCArEDhAK0A4MCtgNtArkDbgK7A28CxQN0AtADdQLbA3cC3gN2AuADeQLmA3oC6gN7"
    "AvoDfgL9A4ADDwOCAxoDhAMdA4MDHwN+AyIDgAM2A4IDQQOEA0QDgwNGA4YENgAAArgAIvwADwcA"
    "4EkHAUT8AA0HAURJBwFE/AAOBwFESQcBRPwAFgcBRANAAfwASwEVQwcA5v8AeQAQBwCUAQcA4AcB"
    "RAcBRAcBRAEHAOYBAQcBRAcBRAEBBwFEBwFEAAAp/wA7ABEHAJQBBwDgBwFEBwFEBwFEAQcA5gEB"
    "BwFEBwFEAQEHAUQHAUQHAUQAAgcBRAcBRP8ACgARBwCUAQcA4AcBRAcBRAcBRAEHAOYBAQcBRAcB"
    "RAEBBwFEBwFEBwFEAAIHAUQHAUT/AAAAEQcAlAEHAOAHAUQHAUQHAUQBBwDmAQEHAUQHAUQBAQcB"
    "RAcBRAcBRAADBwFEBwFEBP8AGAARBwCUAQcA4AcBRAcBRAcBRAEHAOYBAQcBRAcBRAEBBwFEBwFE"
    "BwFEAAIHAUQHAUT/AAMAEQcAlAEHAOAHAUQHAUQHAUQBBwDmAQEHAUQHAUQBAQcBRAcBRAcBRAAC"
    "BwFEBwFE/wAAABEHAJQBBwDgBwFEBwFEBwFEAQcA5gEBBwFEBwFEAQEHAUQHAUQHAUQAAwcBRAcB"
    "RAT6ABj8ACkHAUQK/wCPABMHAJQBBwDgBwFEBwFEBwFEAQcA5gEBBwFEBwFEAQEHAUQHAUQHAUQH"
    "Ae8HAe8AAQcCxgH/AAIADgcAlAEHAOAHAUQHAUQHAUQBBwDmAQEHAUQHAUQBAQABBwLG/wAkAA8H"
    "AJQBBwDgBwFEBwFEBwFEAQcA5gEBBwFEBwFEAQEHAsYAAQcCxgEZ/wAiABAHAJQBBwDgBwFEBwFE"
    "BwFEAQcA5gEBBwFEBwFEAQEHAsYHAe8AAQcCxgH/AAIADgcAlAEHAOAHAUQHAUQHAUQBBwDmAQEH"
    "AUQHAUQBAQABBwLG/wAhABUHAJQBBwDgBwFEBwFEBwFEAQcA5gEBBwFEBwFEAQEAAAAAAAAHAsYA"
    "AQcCxgEACgKJAooAAgQzAAABMgAKAAUAAABnKhMCjLgCcyu4Ao4qEwKSuAJzLMYACRQClKcADB2Z"
    "AAcKpwAECbgClioTApq4AnMVBJkABwqnAAQJuAKWLMYAKSoTAtC4AnMsuQJQAQCNLLkCUwEAjSy5"
    "AlYBAI0suQJZAQCNuALSsQAAAAIENAAAADYADQAAA4wACwOTABIDlAAcA5UAJQOTACgDlgAvA5cA"
    "OQOWADwDmABAA5kASAOaAGMDmQBmA5wENgAAAH0ABv8AHAAFBwFEBwFEBwDxAQEAAgcBRAcBRP8A"
    "BwAFBwFEBwFEBwDxAQEAAgcBRAcBRP8AAAAFBwFEBwFEBwDxAQEAAwcBRAcBRAT/ABIABQcBRAcB"
    "RAcA8QEBAAIHAUQHAUT/AAAABQcBRAcBRAcA8QEBAAMHAUQHAUQELARQAAAABAABAsYACgJmAmcA"
    "AQQzAAAAWQAEAAIAAAApKsYAByvHAA4qK6YABwSnAAQDrCq5Ab4BACu5Ab4BAJSaAAcEpwAEA6wA"
    "AAACBDQAAAAOAAMAAAOfAAgDoAATA6IENgAAAAoABggIQAEAE0ABAAkEUQRSAAEEMwAAA9UABAAL"
    "AAABzCu2AtbHAASxK7YC1rYAME0suQA5AQAFogAEsSu2Ata2AttOKhMCgLgCc7gCdjoEBDYFFQUs"
    "uQA5AQCiAXQsFQW5AD8CADYGFQabAV8VBi22AE65AEMBAKEABqcBThkEEwKBuAJzFQWFuAKDOgct"
    "tgBOFQa5AEQCAMAAUToIGQcTAt64AnMZCLgBobQBp7gClhUFK7YC4LkAQwEAogAUK7YC4BUFuQBE"
    "AgDAAuOnAAQBOgkZBxMC5bgCcxkJxwAMsgLntALtpwALGQm2Au64AvG4ApYZCccABwGnAA8ZCbYC"
    "9AG2AvjAAv06ChkKxwASGQcTAv+4AnMJuAKWpwCtGQcTAv+4AnMKuAKWGQcTAwG4AnO4AwMZCrYD"
    "CbYDDLYDEjK0Axe4ApYZBxMDGLgCc7gDAxkKtgMatgMMtgMSMrQDF7gClhkHEwMduAJzGQq2Awm2"
    "Ax+4AyO0Ayi4ApYZBxMDKbgCcxkKtgMJtgMruAMjtAMouAKWGQcTAy64AnMZCrYDGrYDH7gDI7QD"
    "KLgClhkHEwMwuAJzGQq2Axq2Ayu4AyO0Ayi4ApaEBQGn/oenAB1NsgMymgAWBLMDMrIBLSy4AbG6"
    "AzUAALYBN7EAAwAAAAcBsQLGAAgAGgGxAsYAGwGuAbECxgACBDQAAAEyAEwAAAOuAAcDrwAIA7EA"
    "EAOyABoDswAbA7UAIwO2ACcDtwAqA7YALwO4AD0DuQBHA7oATwO7AFoDvABdA74AYgO/AGgDvgBt"
    "A8AAfQPBAIcDwgCNA8EAkAPEAJ4DxQCvA8YAsgPHALoDyADIA8kAygPKAM0DyQDQA8cA0wPLANwD"
    "zADqA80A7wPOAPQDzwD4A84A/gPRAQMD0gEHA9EBCgPTAQ8D1AESA9UBFwPWASQD0wEnA9cBLAPY"
    "AS8D2QE0A9oBQQPXAUQD2wFJA9wBTgPeAVQD3QFaA9sBXQPfAWID4AFnA+IBbQPhAXMD3wF2A+MB"
    "ewPkAYAD5gGGA+UBjAPjAY8D5wGUA+gBmQPqAZ8D6QGlA+cBqAO4Aa4D8wGxA+0BsgPuAbgD7wG8"
    "A/ABywP0BDYAAACnAA8I/AASBwA6/gAWBwAoBwFEAfwAKgH9AFEHAUQHAFFABwLj/wAXAAoHAUQH"
    "AtcHADoHACgHAUQBAQcBRAcAUQcC4wACBwFEBwFE/wAHAAoHAUQHAtcHADoHACgHAUQBAQcBRAcA"
    "UQcC4wADBwFEBwFEBAtLBwL9/AAVBwL9/wCpAAYHAUQHAtcHADoHACgHAUQBAAD/AAUAAgcBRAcC"
    "1wAAQgcCxhkACgNKA0cAAQQzAAAASwACAAEAAAAPEwM2uAM4uAM+sEu4A0SwAAEAAAAJAAoCxgAC"
    "BDQAAAAWAAUAAAQZAAMEGgAGBBkACgQbAAsEHAQ2AAAABgABSgcCxgAKA38DgAABBDMAAABUAAcA"
    "AwAAACy4A0gquQNLAgAqugNPAAC2A1LAAURNsgNWLCsEvQNaWQMDuANcU7kDYAQAsAAAAAEENAAA"
    "ABYABQAABCIADwQjABYEJQAiBCYAJgQlAAoCdQJwAAIEMwAAAJ4ABgADAAAAT7IDZiq5A2kCAMAB"
    "REwrxgAFK7CyA2rHABwTA26yA3AEvQN2WQOyA3BTuAN4uAN9swNqsgNquAM4KrkDgQIAtgOETbID"
    "ZiosuQOKAwBXLLAAAAACBDQAAAAuAAsAAAQqAA0EKwARBCwAEwQuABkELwApBDAALAQvADIEMwA1"
    "BDQAQgQ1AE0ENgQ2AAAACQAC/AATBwFEHgRQAAAABAABAsYACgJvAnAAAgQzAAAAywAGAAMAAABt"
    "sgOLKrkDaQIAwAFETCvGAAUrsLIDjscAHBMDkbIDcAS9A3ZZA7IDcFO4A3i4A32zA46yA464Azgq"
    "uQOBAgC2A4RNLMYADyyyAUO5AkACAJkAEbsBkFkqugOTAAC3AZW/sgOLKiy5A4oDAFcssAAAAAIE"
    "NAAAADYADQAABDoADQQ7ABEEPAATBD4AGQQ/ACkEQAAsBD8AMgRDADUERABCBEUAUgRGAGAESQBr"
    "BEoENgAAABAABPwAEwcBRB78AB8HAUQNBFAAAAAEAAECxgAKAngCeQACBDMAAABfAAYAAgAAAC6y"
    "A5THACITA5eyA3AFvQN2WQOyA3BTWQSyA3BTuAN4uAN9swOUsgOUKiu2A5mwAAAAAgQ0AAAAFgAF"
    "AAAETwAGBFAAHARRAB8EUAAlBFQENgAAAAMAASUEUAAAAAQAAQLGAAoCqQKqAAIEMwAAAGYABgAD"
    "AAAANbIDm8cAKBMDl7IDcAa9A3ZZA7IDcFNZBLIDcFNZBbIDcFO4A3i4A32zA5uyA5sqKyy2A56w"
    "AAAAAgQ0AAAAFgAFAAAEWQAGBFoAIgRbACUEWgArBF8ENgAAAAMAASsEUAAAAAQAAQLGAAoChQKG"
    "AAIEMwAAAGYABgAEAAAANbIDoMcAKBMDl7IDcAa9A3ZZA7IDcFNZBLIDcFNZBbIDo1O4A3i4A32z"
    "A6CyA6AqKyC2A6ewAAAAAgQ0AAAAFgAFAAAEZQAGBGYAIgRnACUEZgArBGsENgAAAAMAASsEUAAA"
    "AAQAAQLGAAoCxALFAAIEMwAAAGAABQACAAAAK7IDqccAHxMDlwW9A3ZZA7IDcFNZBLIDcFO4A6y4"
    "A32zA6myA6kqK7YDsLEAAAACBDQAAAAaAAYAAARxAAYEcgAZBHMAHARyACIEdgAqBHcENgAAAAMA"
    "ASIEUAAAAAQAAQLGAAoCkAKRAAIEMwAAAGcABQADAAAAMrIDsscAJRMDlwa9A3ZZA7IDcFNZBLID"
    "cFNZBbIDcFO4A6y4A32zA7KyA7IqKyy2A7WxAAAAAgQ0AAAAGgAGAAAEewAGBHwAHwR9ACIEfAAo"
    "BIAAMQSBBDYAAAADAAEoBFAAAAAEAAECxgAKApgCmQACBDMAAABnAAUABAAAADKyA7fHACUTA5cG"
    "vQN2WQOyA3BTWQSyA3BTWQWyA6NTuAOsuAN9swO3sgO3KisgtgO6sQAAAAIENAAAABoABgAABIUA"
    "BgSGAB8EhwAiBIYAKASKADEEiwQ2AAAAAwABKARQAAAABAABAsYACgKgAqEAAgQzAAAAZwAFAAQA"
    "AAAysgO8xwAlEwOXBr0DdlkDsgNwU1kEsgNwU1kFsgO/U7gDrLgDfbMDvLIDvCorKLYDw7EAAAAC"
    "BDQAAAAaAAYAAASPAAYEkAAfBJEAIgSQACgElAAxBJUENgAAAAMAASgEUAAAAAQAAQLGAAoC1ALV"
    "AAIEMwAAAUMABgANAAAAqbIDxccAJRMDlwa9A3ZZA7IDcFNZBLIDcFNZBbIDyFO4A6y4A32zA8W4"
    "A8w6ChkKsgPIuQPPAgA6CxkLsgO/CSi5A9MGABkLsgO/FAPXGAS5A9MGABkLsgO/FAPZGAa5A9MG"
    "ABkLsgO/FAPbGAi5A9MGALIDxSorGQu2A7UZCsYAKhkKuQPdAQCnACA6CxkKxgAWGQq5A90BAKcA"
    "DDoMGQsZDLYD4BkLv7EAAgAtAHwAiwLGAJIAmQCcAsYAAgQ0AAAAOgAOAAAEmgAGBJsAHwScACIE"
    "mwAoBJ8ALQSgADkEoQBFBKIAVASjAGMEpAByBKUAfASmAIsEnwCoBKcENgAAADgABSj/AGIABwcB"
    "RAcBRAMDAwMHAzkAAQcCxv8AEAAIBwFEBwFEAwMDAwcDOQcCxgABBwLGCPkAAgRQAAAABAABAsYA"
    "CgK+Ar8AAgQzAAABbQAGABEAAADHsgPkxwAlEwOXBr0DdlkDsgNwU1kEsgNwU1kFsgPnU7gDrLgD"
    "fbMD5LgDzDoOGQ6yA+e5A88CADoPGQ+yA78JKLkD0wYAGQ+yA78UA9cYBLkD0wYAGQ+yA78UA9kY"
    "BrkD0wYAGQ+yA78UA9sYCLkD0wYAGQ+yA78UA+oYCrkD0wYAGQ+yA78UA+wYDLkD0wYAsgPkKisZ"
    "D7YDtRkOxgAqGQ65A90BAKcAIDoPGQ7GABYZDrkD3QEApwAMOhAZDxkQtgPgGQ+/sQACAC0AmgCp"
    "AsYAsAC3ALoCxgACBDQAAABCABAAAASsAAYErQAfBK4AIgStACgEsQAtBLIAOQSzAEUEtABUBLUA"
    "YwS2AHIEtwCBBLgAkAS5AJoEuwCpBLEAxgS8BDYAAAA8AAUo/wCAAAkHAUQHAUQDAwMDAwMHAzkA"
    "AQcCxv8AEAAKBwFEBwFEAwMDAwMDBwM5BwLGAAEHAsYI+QACBFAAAAAEAAECxhAKBFMEVAABBDMA"
    "AAAmAAMAAQAAAA67AZBZKroD7gAAtwGVsAAAAAEENAAAAAYAAQAABCMQCgRVAjAAAQQzAAAAJQAB"
    "AAEAAAAFKrgD77EAAAABBDQAAAAOAAMAAAJQAAECUQAEAlAQCgRWBFcAAQQzAAAAJgAFAAEAAAAO"
    "uwHQWRAQEwPyBLcD87AAAAABBDQAAAAGAAEAAAIpEAoEWARZAAEEMwAAADUABwABAAAAFSqyA/ay"
    "A/ayA/yyA/wEuAQCtgQIsAAAAAEENAAAAA4AAwAAAeEADgHjABEB4QAIBFoABgABBDMAAAC3AAQA"
    "AAAAAIO7BAxZtwQOuAQPswFTuwQVWbcEF7MBzLgEGLMDVge9A3ZZA7IDv1NZBLIDv1NZBbIDv1NZ"
    "BrIDv1O4BByzA8gQBr0DdlkDsgO/U1kEsgO/U1kFsgO/U1kGsgO/U1kHsgO/U1kIsgO/U7gEHLMD"
    "57sEIFm3BCKzA2a7BCBZtwQiswOLsQAAAAEENAAAACIACAAAAEMABwBEAA0CBwAXA/8AHQQAAD8E"
    "AwBuBAcAeAQJAAMEWwAAAAIEXARdAAAAZgAOBIUAAQReBIsAAwRgBGEEZASFAAEEZQSFAAEEZwSF"
    "AAEEaQSLAAMEYARrBG4EhQABBG8EiwADBHEEcgRxBIUAAQR1BIUAAQR3BIUAAQR5BIsAAwR7BHwE"
    "fwSFAAEEgQSFAAEEgwSSAAAAYgAMADEAKASTAAkASAAVBJQAGQDSAEgElQAZAHsA4ASWABgBZwSX"
    "BJkAGQGFBJoEnAAYAfsA7ASdBgkC1wSeBKAAGQNaA2EEoQYJBKIDcQSkBgkEpQNxBKcGCQSoBKoE"
    "rAAZ"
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
                        patch_device_debug_labels(
                            patch_device_limits(patch_device_features(data))
                        )
                    ),
                    {"createCommandEncoder", "createTexture"},
                )
            if info.filename == ENCODER_CLASS:
                data = patch_encoder_264(patch_clear_value(data))
            if info.filename == SURFACE_CLASS:
                data = patch_surface_present(
                    patch_surface_diag(patch_surface_is_dxgi(data))
                )
            if info.filename == RENDER_PASS_CLASS:
                data = patch_render_pass_texel_264(
                    patch_render_pass_264(data)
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
        "encoder)"
    )


if __name__ == "__main__":
    main()
