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
    "yv66vgAAAEUD6goAAgADBwAEDAAFAAYBABBqYXZhL2xhbmcvT2JqZWN0AQAGPGluaXQ+AQADKClW"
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
    "Dmhhc0NvbG9yQXNwZWN0CgAxAFcMAFgAPgEAFmRlcHRoU3RlbmNpbEF0dGFjaG1lbnQKAFEAWgwA"
    "WwAfAQAOaGFzRGVwdGhBc3BlY3QJAF0AXgcAXwwAYABhAQBKY29tL21ldGFsbHVtL2NsaWVudC9t"
    "ZXRhbC9yZW5kZXIvTWV0YWxDb21tYW5kRW5jb2RlciRNZXRhbFJlbmRlclBhc3NIYW5kbGUBAApk"
    "ZXNjcmlwdG9yAQA6TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBh"
    "c3NEZXNjcmlwdG9yOwkAXQBjDAAlAGQBADZMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlw"
    "ZWxpbmUvUmVuZGVyUGFzc0xheW91dDsJAF0AZgwAZwBoAQATY3VycmVudFN1YnBhc3NJbmRleAEA"
    "AUkJAF0AagwAawBsAQAQY2xlYXJlZENvbG9yTWFzawEAAUoJAF0AbgwAbwBwAQAMZGVwdGhDbGVh"
    "cmVkAQABWgkAXQByDABzAHQBAAhkZWxlZ2F0ZQEAMkxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFs"
    "L3JlbmRlci9NZXRhbFJlbmRlclBhc3M7CQB2AHcHAHgMAHkAegEAMGNvbS9tZXRhbGx1bS9jbGll"
    "bnQvbWV0YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFzcwEAEnNlY29uZENvbG9yVGV4dHVyZQEANExj"
    "b20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlVmlldzsJAHYAfAwA"
    "fQB+AQALY2xlYXJDb2xvcjIBABRMb3JnL2pvbWwvVmVjdG9yNGZjOwkAdgCADACBAHABAAljb2xv"
    "ckxvYWQJAHYAgwwAhABwAQAKY29sb3JTdG9yZQkAdgCGDACHAHABAAlkZXB0aExvYWQJAHYAiQwA"
    "igBwAQAKZGVwdGhTdG9yZQoAjACNBwCODACPAJABADdjb20vbWV0YWxsdW0vY2xpZW50L21ldGFs"
    "L3JlbmRlci9BbWV0aHlzdE1ldGFsMjY0Q29tcGF0AQASYXBwbHlQZW5kaW5nQ2xlYXJzAQA1KExj"
    "b20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbFJlbmRlclBhc3M7KVYKAEgAkgwA"
    "kwAfAQAEbG9hZAoASACVDACWAB8BAAVzdG9yZQoASACYDACZAJoBAAt0ZXh0dXJlVmlldwEANigp"
    "TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVRleHR1cmVWaWV3OwkAdgCc"
    "DACdAHABAApzZWNvbmRMb2FkCQB2AJ8MAKAAcAEAC3NlY29uZFN0b3JlCgBIAKIMAKMApAEACmNs"
    "ZWFyVmFsdWUBAFIoKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQ"
    "YXNzRGVzY3JpcHRvciRBdHRhY2htZW50JENsZWFyVmFsdWU7CgCmAKcHAKgMAKkAqgEATmNvbS9t"
    "b2phbmcvcmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yJEF0dGFj"
    "aG1lbnQkQ2xlYXJWYWx1ZQEABWNvbG9yAQAWKClMb3JnL2pvbWwvVmVjdG9yNGZjOwkAdgCsDACt"
    "AK4BAA5jb21tYW5kRW5jb2RlcgEANkxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9N"
    "ZXRhbENvbW1hbmRFbmNvZGVyOwkAdgCwDACxAHoBAAxjb2xvclRleHR1cmUJALMAtAcAtQwAtgC3"
    "AQA0Y29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxDb21tYW5kRW5jb2RlcgEA"
    "EnBlbmRpbmdDb2xvckNsZWFycwEAD0xqYXZhL3V0aWwvTWFwOwsAuQC6BwC7DAC8AL0BADJjb20v"
    "bW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlVmlldwEAB3RleHR1cmUB"
    "ADIoKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlOwsAvwDA"
    "BwDBDADCAMMBAA1qYXZhL3V0aWwvTWFwAQAGcmVtb3ZlAQAmKExqYXZhL2xhbmcvT2JqZWN0OylM"
    "amF2YS9sYW5nL09iamVjdDsHAMUBABJvcmcvam9tbC9WZWN0b3I0ZmMJAHYAxwwAyAB+AQAKY2xl"
    "YXJDb2xvcgkAdgDKDADLAHoBAAxkZXB0aFRleHR1cmUJALMAzQwAzgC3AQAScGVuZGluZ0RlcHRo"
    "Q2xlYXJzBwDQAQAQamF2YS9sYW5nL0RvdWJsZQkAdgDSDADTAHABABFjbGVhckRlcHRoRW5hYmxl"
    "ZAoAzwDVDADWANcBAAtkb3VibGVWYWx1ZQEAAygpRAkAdgDZDADaANsBAA9jbGVhckRlcHRoVmFs"
    "dWUBAAFECQDdAN4HAN8MAOAA4QEANWNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01l"
    "dGFsVHJhbnNpZW50TWVtb3J5AQARY3B1QmxvY2tBbGxvY2F0b3IBAD1MY29tL21vamFuZy9yZW5k"
    "ZXJwZWFybC9iYWNrZW5kL3V0aWwvVHJhbnNpZW50QmxvY2tBbGxvY2F0b3I7CgDjAOQHAOUMAOYA"
    "5wEAO2NvbS9tb2phbmcvcmVuZGVycGVhcmwvYmFja2VuZC91dGlsL1RyYW5zaWVudEJsb2NrQWxs"
    "b2NhdG9yAQAGcm90YXRlAQAWKClMamF2YS9sYW5nL1J1bm5hYmxlOwkA3QDpDADqAOEBABFncHVC"
    "bG9ja0FsbG9jYXRvcgkA3QDsDADtAK4BAAdlbmNvZGVyCQCzAO8MAPAA8QEADGRlc3Ryb3lRdWV1"
    "ZQEAOExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbERlc3RydWN0aW9uUXVl"
    "dWU7CgDzAPQHAPUMAEwA9gEANmNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFs"
    "RGVzdHJ1Y3Rpb25RdWV1ZQEAFyhMamF2YS9sYW5nL1J1bm5hYmxlOylWCgD4APkHAPoMAPsA/AEA"
    "DmphdmEvbGFuZy9NYXRoAQADbWluAQAFKElJKUkKAPgA/gwA/wD8AQADbWF4CgCMAQEMAQIAkAEA"
    "F21hdGVyaWFsaXplUGVuZGluZ0NsZWFyCwA6ABwJAIwBBQwBBgBwAQAWZXh0cmFBdHRhY2htZW50"
    "c0xvZ2dlZAkBCAEJBwEKDAELAQwBABBqYXZhL2xhbmcvU3lzdGVtAQADZXJyAQAVTGphdmEvaW8v"
    "UHJpbnRTdHJlYW07EgAAAQ4MAQ8BEAEAF21ha2VDb25jYXRXaXRoQ29uc3RhbnRzAQAVKEkpTGph"
    "dmEvbGFuZy9TdHJpbmc7CgESARMHARQMARUADQEAE2phdmEvaW8vUHJpbnRTdHJlYW0BAAdwcmlu"
    "dGxuCgCmARcMARgBGQEABWRlcHRoAQADKClGCgCzARsMARwABgEACmVuZEVuY29kZXIJAR4BHwcB"
    "IAwBIQEiAQAfamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudAEABE5VTEwBACFMamF2YS9s"
    "YW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDsJALMBJAwBJQEiAQAdYW1ldGh5c3RTZWNvbmRDb2xv"
    "ckF0dGFjaG1lbnQKAHYBJwwBKAAGAQAWaW52YWxpZGF0ZUVuY29kZXJTdGF0ZQoAdgEqDAErASwB"
    "AAtiaW5kVGV4dHVyZQEAeShMamF2YS9sYW5nL1N0cmluZztMY29tL21vamFuZy9yZW5kZXJwZWFy"
    "bC9hcGkvdGV4dHVyZXMvR3B1VGV4dHVyZVZpZXc7TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBp"
    "L3RleHR1cmVzL0dwdVNhbXBsZXI7KVYJAIwBLgwBLwC3AQAOSU5QVVRfU0FNUExFUlMJAHYBMQwB"
    "MgEzAQAGZGV2aWNlAQAuTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsRGV2"
    "aWNlOxIAAQE1DAE2ATcBAAVhcHBseQEAHygpTGphdmEvdXRpbC9mdW5jdGlvbi9GdW5jdGlvbjsL"
    "AL8BOQwBOgE7AQAPY29tcHV0ZUlmQWJzZW50AQBDKExqYXZhL2xhbmcvT2JqZWN0O0xqYXZhL3V0"
    "aWwvZnVuY3Rpb24vRnVuY3Rpb247KUxqYXZhL2xhbmcvT2JqZWN0OwcBPQEALmNvbS9tb2phbmcv"
    "cmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVNhbXBsZXILAT8BQAcBQQwBQgFDAQAUamF2YS91"
    "dGlsL0NvbGxlY3Rpb24BAAhpdGVyYXRvcgEAFigpTGphdmEvdXRpbC9JdGVyYXRvcjsLAUUBRgcB"
    "RwwBSAAfAQASamF2YS91dGlsL0l0ZXJhdG9yAQAHaGFzTmV4dAsBRQFKDAFLAUwBAARuZXh0AQAU"
    "KClMamF2YS9sYW5nL09iamVjdDsHAU4BADNjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21t"
    "YW5kcy9SZW5kZXJQYXNzJERyYXcKAU0BUAwBUQFSAQAXdW5pZm9ybVVwbG9hZGVyQ29uc3VtZXIB"
    "ACEoKUxqYXZhL3V0aWwvZnVuY3Rpb24vQmlDb25zdW1lcjsLAVQBVQcBVgwBVwFYAQAdamF2YS91"
    "dGlsL2Z1bmN0aW9uL0JpQ29uc3VtZXIBAAZhY2NlcHQBACcoTGphdmEvbGFuZy9PYmplY3Q7TGph"
    "dmEvbGFuZy9PYmplY3Q7KVYKAU0BWgwBWwA+AQAKaW5kZXhDb3VudAoBTQFdDAFeAD4BAApmaXJz"
    "dEluZGV4CgFNAWAMAWEAPgEACmJhc2VWZXJ0ZXgKAHYBYwwBZAFlAQALZHJhd0luZGV4ZWQBAAgo"
    "SUlJSUkpVgkAjAFnDAFoAHABABJzdGVuY2lsQ2xlYXJMb2dnZWQIAWoBAFdbQW1ldGh5c3RdIE1l"
    "dGFsIGNsZWFyU3RlbmNpbFRleHR1cmUgaWdub3JlZCAobm8gc3RlbmNpbCBjbGVhciBpbiBtZXRh"
    "bGx1bSBuYXRpdmUgcGF0aCkJAIwBbAwBbQBwAQAOdmlld3BvcnRMb2dnZWQSAAIBbwwBDwFwAQAY"
    "KElJSUkpTGphdmEvbGFuZy9TdHJpbmc7CgCMAXIMAXMBdAEACmVuY29kZXJGb3IBAHIoTGNvbS9t"
    "ZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFzczspTGNvbS9tZXRhbGx1"
    "bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExSZW5kZXJDb21tYW5kRW5jb2RlcjsJAHYBdgwB"
    "dwF4AQAQY29tcGlsZWRQaXBlbGluZQEAPkxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRl"
    "ci9NZXRhbENvbXBpbGVkUmVuZGVyUGlwZWxpbmU7CgCMAXoMAXsBdAEACm1ydEVuY29kZXIJALMB"
    "fQwBfgF/AQAOY3VycmVudEVuY29kZXIBADhMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5k"
    "ZXIvbXRsL01UTENvbW1hbmRFbmNvZGVyOwsBHgGBDAGCAE0BAAZlcXVhbHMHAYQBADRjb20vbWV0"
    "YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRhbEdwdVRleHR1cmVWaWV3CwC5AYYMAYcBiAEA"
    "CGdldFdpZHRoAQAEKEkpSQsAuQGKDAGLAYgBAAlnZXRIZWlnaHQLAMQBjQwBjgEZAQABeAsAxAGQ"
    "DAGRARkBAAF5CwDEAZMMAZQBGQEAAXoLAMQBlgwBlwEZAQABdwoAswGZDAGaAZsBABRyZW5kZXJD"
    "b21tYW5kRW5jb2RlcgEAtShMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxH"
    "cHVUZXh0dXJlVmlldztMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxHcHVU"
    "ZXh0dXJlVmlldztJSVpGRkZGWkQpTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210"
    "bC9NVExSZW5kZXJDb21tYW5kRW5jb2RlcjsKAYMBnQwBngGfAQAMbmF0aXZlSGFuZGxlAQAjKClM"
    "amF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDsHAaEBADxjb20vbWV0YWxsdW0vY2xpZW50"
    "L21ldGFsL3JlbmRlci9tdGwvTVRMUmVuZGVyQ29tbWFuZEVuY29kZXIJALMBowwBpAEiAQAVcmVu"
    "ZGVyQ29sb3JBdHRhY2htZW50CgCMAaYMAacBqAEACnNhbWVIYW5kbGUBAEUoTGphdmEvbGFuZy9m"
    "b3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KVoJ"
    "ALMBqgwBqwEiAQAVcmVuZGVyRGVwdGhBdHRhY2htZW50CAGtAQARTlNBdXRvcmVsZWFzZVBvb2wK"
    "AIwBrwwBsAGxAQAJb2JqY0NsYXNzAQA1KExqYXZhL2xhbmcvU3RyaW5nOylMamF2YS9sYW5nL2Zv"
    "cmVpZ24vTWVtb3J5U2VnbWVudDsIAbMBAAVhbGxvYwoAjAG1DAG2AbEBAAhzZWxlY3RvcgoAjAG4"
    "DAG5AboBAAltc2dTZW5kSWQBAGUoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGph"
    "dmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlT"
    "ZWdtZW50OwgBvAEABGluaXQIAb4BABdNVExSZW5kZXJQYXNzRGVzY3JpcHRvcggBwAEAFHJlbmRl"
    "clBhc3NEZXNjcmlwdG9yCAA0CAHDAQAZb2JqZWN0QXRJbmRleGVkU3Vic2NyaXB0OgoAjAHFDAHG"
    "AccBAA1tc2dTZW5kSWRMb25nAQBmKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xq"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0opTGphdmEvbGFuZy9mb3JlaWduL01lbW9y"
    "eVNlZ21lbnQ7CgCMAckMAcoBywEAE2NvbmZpZ3VyZUF0dGFjaG1lbnQBAFooTGphdmEvbGFuZy9m"
    "b3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TG9y"
    "Zy9qb21sL1ZlY3RvcjRmYztaKVYIAc0BAA9kZXB0aEF0dGFjaG1lbnQIAc8BAAtzZXRUZXh0dXJl"
    "OgoAjAHRDAHSAdMBAA1tc2dTZW5kVm9pZElkAQBmKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlT"
    "ZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWln"
    "bi9NZW1vcnlTZWdtZW50OylWCAHVAQAOc2V0TG9hZEFjdGlvbjoFAAAAAAAAAAIKAIwB2QwB2gHb"
    "AQAPbXNnU2VuZFZvaWRMb25nAQBGKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xq"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0opVggB3QEAD3NldFN0b3JlQWN0aW9uOggB"
    "3wEADnNldENsZWFyRGVwdGg6CgCMAeEMAeIB4wEAEW1zZ1NlbmRWb2lkRG91YmxlAQBGKExqYXZh"
    "L2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdt"
    "ZW50O0QpVgoAswHlDAHmAecBAA1jb21tYW5kQnVmZmVyAQA5KClMY29tL21ldGFsbHVtL2NsaWVu"
    "dC9tZXRhbC9yZW5kZXIvbXRsL01UTENvbW1hbmRCdWZmZXI7CgHpAeoHAesMAewBnwEANWNvbS9t"
    "ZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExDb21tYW5kQnVmZmVyAQAGaGFuZGxl"
    "CAHuAQAjcmVuZGVyQ29tbWFuZEVuY29kZXJXaXRoRGVzY3JpcHRvcjoKAIwB8AwB8QHyAQALbXNn"
    "U2VuZElkSWQBAIYoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9m"
    "b3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KUxq"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwcB9AEAH2phdmEvbGFuZy9JbGxlZ2FsU3Rh"
    "dGVFeGNlcHRpb24IAfYBAC9yZW5kZXJDb21tYW5kRW5jb2RlcldpdGhEZXNjcmlwdG9yIHJldHVy"
    "bmVkIG5pbAoB8wAMCAH5AQAGcmV0YWluCgGgAfsMAAUB/AEAJChMamF2YS9sYW5nL2ZvcmVpZ24v"
    "TWVtb3J5U2VnbWVudDspVgkAswH+DAH/ASIBAAVmZW5jZQkCAQICBwIDDAIEAgUBADRjb20vbWV0"
    "YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUmVuZGVyU3RhZ2VzAQARVmVydGV4QW5k"
    "RnJhZ21lbnQBADZMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTFJlbmRl"
    "clN0YWdlczsKAaACBwwCCAIJAQAMd2FpdEZvckZlbmNlAQBaKExqYXZhL2xhbmcvZm9yZWlnbi9N"
    "ZW1vcnlTZWdtZW50O0xjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUmVu"
    "ZGVyU3RhZ2VzOylWCAILAQAMc2V0Vmlld3BvcnQ6CgCMAg0MAg4CDwEAE21zZ1NlbmRWb2lkVmll"
    "d3BvcnQBAEsoTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3Jl"
    "aWduL01lbW9yeVNlZ21lbnQ7REREREREKVYIAhEBAAVkcmFpbgoAjAITDAIUAhUBAAttc2dTZW5k"
    "Vm9pZAEARShMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5U2VnbWVudDtMamF2YS9sYW5nL2ZvcmVp"
    "Z24vTWVtb3J5U2VnbWVudDspVgcCFwEAE2phdmEvbGFuZy9UaHJvd2FibGUIAhkBAAtlbmRFbmNv"
    "ZGluZwgCGwEAB3JlbGVhc2UJAIwCHQwCHgBwAQAQbXJ0RW5jb2RlckxvZ2dlZAoCIAIhBwIiDAIj"
    "AiQBABBqYXZhL2xhbmcvU3RyaW5nAQAHdmFsdWVPZgEAJihMamF2YS9sYW5nL09iamVjdDspTGph"
    "dmEvbGFuZy9TdHJpbmc7EgADAiYMAQ8CJwEAJihMamF2YS9sYW5nL1N0cmluZzspTGphdmEvbGFu"
    "Zy9TdHJpbmc7CAIpAQAOc2V0Q2xlYXJDb2xvcjoKAIwCKwwCLAItAQAVbXNnU2VuZFZvaWRDbGVh"
    "ckNvbG9yAQBJKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xqYXZhL2xhbmcvZm9y"
    "ZWlnbi9NZW1vcnlTZWdtZW50O0REREQpVgsBHgIvDAIwAjEBAAdhZGRyZXNzAQADKClKCgIzAjQH"
    "AjUMAC4CNgEARWNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL0NvbXBpbGVkUmVu"
    "ZGVyUGlwZWxpbmUkQ3JlYXRlSW5mbwEAQCgpTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3Bp"
    "cGVsaW5lL1JlbmRlclBhc3NMYXlvdXQkU3VicGFzczsKADECOAwCOQAmAQAQcmVuZGVyUGFzc0xh"
    "eW91dAgCOwEAD3NldFBpeGVsRm9ybWF0OgoCPQI+BwI/DAJAAkEBADNjb20vbWV0YWxsdW0vY2xp"
    "ZW50L21ldGFsL3JlbmRlci9tdGwvTVRMUGl4ZWxGb3JtYXQBAARmcm9tAQBdKExjb20vbW9qYW5n"
    "L3JlbmRlcnBlYXJsL2FwaS9HcHVGb3JtYXQ7KUxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3Jl"
    "bmRlci9tdGwvTVRMUGl4ZWxGb3JtYXQ7CQI9AkMMAkQAbAEABXZhbHVlCgIzAkYMAkcAGQEAEWNv"
    "bG9yVGFyZ2V0U3RhdGVzBwJJAQA0Y29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUv"
    "Q29sb3JUYXJnZXRTdGF0ZQgCSwEADXNldFdyaXRlTWFzazoJAk0CTgcCTwwCUAJRAQA2Y29tL21l"
    "dGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTENvbG9yV3JpdGVNYXNrAQADQWxsAQA4"
    "TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9NVExDb2xvcldyaXRlTWFzazsJ"
    "Ak0CQwoCSAJUDAJVAD4BAAl3cml0ZU1hc2sKAk0CVwwCQAJYAQAEKEkpSgoCSAJaDAJbAlwBAA1i"
    "bGVuZEZ1bmN0aW9uAQAWKClMamF2YS91dGlsL09wdGlvbmFsOwoCXgJfBwJgDAJhAMMBABJqYXZh"
    "L3V0aWwvT3B0aW9uYWwBAAZvckVsc2UHAmMBADFjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9w"
    "aXBlbGluZS9CbGVuZEZ1bmN0aW9uCAJlAQATc2V0QmxlbmRpbmdFbmFibGVkOggCZwEAFXNldFJn"
    "YkJsZW5kT3BlcmF0aW9uOgoCaQJqBwJrDAJsAm0BADZjb20vbWV0YWxsdW0vY2xpZW50L21ldGFs"
    "L3JlbmRlci9tdGwvTVRMQmxlbmRPcGVyYXRpb24BAAZ2YWx1ZXMBADsoKVtMY29tL21ldGFsbHVt"
    "L2NsaWVudC9tZXRhbC9yZW5kZXIvbXRsL01UTEJsZW5kT3BlcmF0aW9uOwoCYgJvDACpAnABADUo"
    "KUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZEVxdWF0aW9uOwoCcgJz"
    "BwJ0DAJ1AnYBADFjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZEVxdWF0"
    "aW9uAQACb3ABAC8oKUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVuZE9w"
    "OwoCeAJ5BwJ6DAJ7AD4BACtjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9CbGVu"
    "ZE9wAQAHb3JkaW5hbAkCaQJDCAJ+AQAXc2V0QWxwaGFCbGVuZE9wZXJhdGlvbjoKAmICgAwCgQJw"
    "AQAFYWxwaGEIAoMBABhzZXRTb3VyY2VSR0JCbGVuZEZhY3RvcjoKAnIChQwChgKHAQAMc291cmNl"
    "RmFjdG9yAQAzKClMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQmxlbmRGYWN0"
    "b3I7CgKJAooHAosMAkACjAEAM2NvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL210bC9N"
    "VExCbGVuZEZhY3RvcgEAaChMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvcGlwZWxpbmUvQmxl"
    "bmRGYWN0b3I7KUxjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9tdGwvTVRMQmxlbmRG"
    "YWN0b3I7CQKJAkMIAo8BAB1zZXREZXN0aW5hdGlvblJHQkJsZW5kRmFjdG9yOgoCcgKRDAKSAocB"
    "AApkZXN0RmFjdG9yCAKUAQAac2V0U291cmNlQWxwaGFCbGVuZEZhY3RvcjoIApYBAB9zZXREZXN0"
    "aW5hdGlvbkFscGhhQmxlbmRGYWN0b3I6CQCMApgMApkAcAEAEW1ydFBpcGVsaW5lTG9nZ2VkEgAE"
    "AiYIApwBAA9saWJvYmpjLkEuZHlsaWILAp4CnwcCoAwCoQKiAQAXamF2YS9sYW5nL2ZvcmVpZ24v"
    "QXJlbmEBAAZnbG9iYWwBABsoKUxqYXZhL2xhbmcvZm9yZWlnbi9BcmVuYTsLAqQCpQcCpgwCpwKo"
    "AQAeamF2YS9sYW5nL2ZvcmVpZ24vU3ltYm9sTG9va3VwAQANbGlicmFyeUxvb2t1cAEATShMamF2"
    "YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL2ZvcmVpZ24vQXJlbmE7KUxqYXZhL2xhbmcvZm9yZWln"
    "bi9TeW1ib2xMb29rdXA7CwKkAqoMAqsCrAEADGxvYWRlckxvb2t1cAEAIigpTGphdmEvbGFuZy9m"
    "b3JlaWduL1N5bWJvbExvb2t1cDsKAIwCrgwCrwKsAQAKb2JqY0xvb2t1cAsCpAKxDAKyArMBAARm"
    "aW5kAQAoKExqYXZhL2xhbmcvU3RyaW5nOylMamF2YS91dGlsL09wdGlvbmFsOxIABQK1DABGArYB"
    "ADEoTGphdmEvbGFuZy9TdHJpbmc7KUxqYXZhL3V0aWwvZnVuY3Rpb24vU3VwcGxpZXI7CgJeArgM"
    "ArkCugEAC29yRWxzZVRocm93AQAxKExqYXZhL3V0aWwvZnVuY3Rpb24vU3VwcGxpZXI7KUxqYXZh"
    "L2xhbmcvT2JqZWN0OwkAjAK8DAK9Ar4BAAZMSU5LRVIBABpMamF2YS9sYW5nL2ZvcmVpZ24vTGlu"
    "a2VyOwcCwAEAH2phdmEvbGFuZy9mb3JlaWduL0xpbmtlciRPcHRpb24LAsICwwcCxAwCxQLGAQAY"
    "amF2YS9sYW5nL2ZvcmVpZ24vTGlua2VyAQAOZG93bmNhbGxIYW5kbGUBAIooTGphdmEvbGFuZy9m"
    "b3JlaWduL01lbW9yeVNlZ21lbnQ7TGphdmEvbGFuZy9mb3JlaWduL0Z1bmN0aW9uRGVzY3JpcHRv"
    "cjtbTGphdmEvbGFuZy9mb3JlaWduL0xpbmtlciRPcHRpb247KUxqYXZhL2xhbmcvaW52b2tlL01l"
    "dGhvZEhhbmRsZTsJAIwCyAwCyQC3AQAJU0VMRUNUT1JTCwC/AssMAEYAwwkAjALNDALOAs8BABJy"
    "ZWdpc3Rlck5hbWVIYW5kbGUBAB9MamF2YS9sYW5nL2ludm9rZS9NZXRob2RIYW5kbGU7CALRAQAQ"
    "c2VsX3JlZ2lzdGVyTmFtZQkC0wLUBwLVDALWAtcBAB1qYXZhL2xhbmcvZm9yZWlnbi9WYWx1ZUxh"
    "eW91dAEAB0FERFJFU1MBACFMamF2YS9sYW5nL2ZvcmVpZ24vQWRkcmVzc0xheW91dDsHAtkBAB5q"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlMYXlvdXQLAtsC3AcC3QwAIgLeAQAkamF2YS9sYW5nL2Zv"
    "cmVpZ24vRnVuY3Rpb25EZXNjcmlwdG9yAQBpKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlMYXlv"
    "dXQ7W0xqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlMYXlvdXQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9G"
    "dW5jdGlvbkRlc2NyaXB0b3I7CgCMAuAMAuEC4gEACGRvd25jYWxsAQBZKExqYXZhL2xhbmcvU3Ry"
    "aW5nO0xqYXZhL2xhbmcvZm9yZWlnbi9GdW5jdGlvbkRlc2NyaXB0b3I7KUxqYXZhL2xhbmcvaW52"
    "b2tlL01ldGhvZEhhbmRsZTsLAp4C5AwC5QGxAQAMYWxsb2NhdGVGcm9tCgLnAugHAukMAuoC6wEA"
    "HWphdmEvbGFuZy9pbnZva2UvTWV0aG9kSGFuZGxlAQALaW52b2tlRXhhY3QBAEQoTGphdmEvbGFu"
    "Zy9mb3JlaWduL01lbW9yeVNlZ21lbnQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50"
    "OwsAvwLtDALuAu8BAANwdXQBADgoTGphdmEvbGFuZy9PYmplY3Q7TGphdmEvbGFuZy9PYmplY3Q7"
    "KUxqYXZhL2xhbmcvT2JqZWN0OwkAjALxDALyALcBAAdDTEFTU0VTCQCMAvQMAvUCzwEADmdldENs"
    "YXNzSGFuZGxlCAL3AQANb2JqY19nZXRDbGFzcxIABgImCQCMAvoMAvsCzwEAD21zZ1NlbmRJZEhh"
    "bmRsZQgC/QEADG9iamNfbXNnU2VuZAoC5wL/DALqAboJAIwDAQwDAgLPAQARbXNnU2VuZElkSWRI"
    "YW5kbGUKAucDBAwC6gHyCQCMAwYMAwcCzwEAE21zZ1NlbmRJZExvbmdIYW5kbGUJAtMDCQwDCgML"
    "AQAJSkFWQV9MT05HAQAmTGphdmEvbGFuZy9mb3JlaWduL1ZhbHVlTGF5b3V0JE9mTG9uZzsKAucD"
    "DQwC6gHHCQCMAw8MAxACzwEAEW1zZ1NlbmRWb2lkSGFuZGxlCwLbAxIMAxMDFAEABm9mVm9pZAEA"
    "SShbTGphdmEvbGFuZy9mb3JlaWduL01lbW9yeUxheW91dDspTGphdmEvbGFuZy9mb3JlaWduL0Z1"
    "bmN0aW9uRGVzY3JpcHRvcjsKAucDFgwC6gIVCQCMAxgMAxkCzwEAE21zZ1NlbmRWb2lkSWRIYW5k"
    "bGUKAucDGwwC6gHTCQCMAx0MAx4CzwEAFW1zZ1NlbmRWb2lkTG9uZ0hhbmRsZQoC5wMgDALqAdsJ"
    "AIwDIgwDIwLPAQAXbXNnU2VuZFZvaWREb3VibGVIYW5kbGUJAtMDJQwDJgMnAQALSkFWQV9ET1VC"
    "TEUBAChMamF2YS9sYW5nL2ZvcmVpZ24vVmFsdWVMYXlvdXQkT2ZEb3VibGU7CgLnAykMAuoB4wkA"
    "jAMrDAMsAs8BABttc2dTZW5kVm9pZENsZWFyQ29sb3JIYW5kbGUJAIwDLgwDLwMwAQALQ0xFQVJf"
    "Q09MT1IBACBMamF2YS9sYW5nL2ZvcmVpZ24vTWVtb3J5TGF5b3V0OwsCngMyDAMzAqIBAApvZkNv"
    "bmZpbmVkCwKeAzUMAzYDNwEACGFsbG9jYXRlAQBDKExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlM"
    "YXlvdXQ7KUxqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50OwsBHgM5DAM6AzsBAANzZXQB"
    "AC0oTGphdmEvbGFuZy9mb3JlaWduL1ZhbHVlTGF5b3V0JE9mRG91YmxlO0pEKVYFAAAAAAAAAAgF"
    "AAAAAAAAABAFAAAAAAAAABgLAp4DQwwDRAAGAQAFY2xvc2UKAhYDRgwDRwNIAQANYWRkU3VwcHJl"
    "c3NlZAEAGChMamF2YS9sYW5nL1Rocm93YWJsZTspVgkAjANKDANLAs8BABltc2dTZW5kVm9pZFZp"
    "ZXdwb3J0SGFuZGxlCQCMA00MA04DMAEACFZJRVdQT1JUBQAAAAAAAAAgBQAAAAAAAAAoEgAHAiYJ"
    "A1UDVgcDVwwDWANZAQAvY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvQWRkcmVz"
    "c01vZGUBAA1DTEFNUF9UT19FREdFAQAxTGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1"
    "cmVzL0FkZHJlc3NNb2RlOwkDWwNcBwNdDANeA18BAC5jb20vbW9qYW5nL3JlbmRlcnBlYXJsL2Fw"
    "aS90ZXh0dXJlcy9GaWx0ZXJNb2RlAQAHTkVBUkVTVAEAMExjb20vbW9qYW5nL3JlbmRlcnBlYXJs"
    "L2FwaS90ZXh0dXJlcy9GaWx0ZXJNb2RlOwoDYQNiBwNjDANkA2UBABhqYXZhL3V0aWwvT3B0aW9u"
    "YWxEb3VibGUBAAVlbXB0eQEAHCgpTGphdmEvdXRpbC9PcHRpb25hbERvdWJsZTsKAA8DZwwDaANp"
    "AQANY3JlYXRlU2FtcGxlcgEBDyhMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMv"
    "QWRkcmVzc01vZGU7TGNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0FkZHJlc3NN"
    "b2RlO0xjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9GaWx0ZXJNb2RlO0xjb20v"
    "bW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9GaWx0ZXJNb2RlO0lMamF2YS91dGlsL09w"
    "dGlvbmFsRG91YmxlOylMY29tL21vamFuZy9yZW5kZXJwZWFybC9hcGkvdGV4dHVyZXMvR3B1U2Ft"
    "cGxlcjsHA2sBABVqYXZhL3V0aWwvV2Vha0hhc2hNYXAKA2oAAwoDbgNvBwNwDANxA3IBABVqYXZh"
    "L3V0aWwvQ29sbGVjdGlvbnMBAA9zeW5jaHJvbml6ZWRNYXABACAoTGphdmEvdXRpbC9NYXA7KUxq"
    "YXZhL3V0aWwvTWFwOwsCwgN0DAN1A3YBAAxuYXRpdmVMaW5rZXIBABwoKUxqYXZhL2xhbmcvZm9y"
    "ZWlnbi9MaW5rZXI7CwLYA3gMA3kDegEADHN0cnVjdExheW91dAEAQyhbTGphdmEvbGFuZy9mb3Jl"
    "aWduL01lbW9yeUxheW91dDspTGphdmEvbGFuZy9mb3JlaWduL1N0cnVjdExheW91dDsHA3wBACZq"
    "YXZhL3V0aWwvY29uY3VycmVudC9Db25jdXJyZW50SGFzaE1hcAoDewADAQAJU2lnbmF0dXJlAQBv"
    "TGphdmEvdXRpbC9NYXA8TGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsRGV2"
    "aWNlO0xjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS90ZXh0dXJlcy9HcHVTYW1wbGVyOz47AQAO"
    "TE9BRF9ET05UX0NBUkUBAA1Db25zdGFudFZhbHVlBQAAAAAAAAAAAQAETE9BRAUAAAAAAAAAAQEA"
    "CkxPQURfQ0xFQVIBAAVTVE9SRQEARExqYXZhL3V0aWwvTWFwPExqYXZhL2xhbmcvU3RyaW5nO0xq"
    "YXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50Oz47AQAEQ29kZQEAD0xpbmVOdW1iZXJUYWJs"
    "ZQEAhChMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxEZXZpY2U7SkxqYXZh"
    "L3V0aWwvZnVuY3Rpb24vQm9vbGVhblN1cHBsaWVyO1opTGNvbS9tb2phbmcvcmVuZGVycGVhcmwv"
    "YXBpL2RldmljZS9HcHVTdXJmYWNlOwEADVN0YWNrTWFwVGFibGUBAEwoTGNvbS9tb2phbmcvcmVu"
    "ZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yOylMamF2YS91dGlsL0xp"
    "c3Q7AQCTKExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQYXNzRGVz"
    "Y3JpcHRvcjspTGphdmEvdXRpbC9MaXN0PExjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21t"
    "YW5kcy9SZW5kZXJQYXNzRGVzY3JpcHRvciRBdHRhY2htZW50Oz47AQCBKExjb20vbW9qYW5nL3Jl"
    "bmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5kZXJQYXNzRGVzY3JpcHRvcjspTGNvbS9tb2phbmcv"
    "cmVuZGVycGVhcmwvYXBpL2NvbW1hbmRzL1JlbmRlclBhc3NEZXNjcmlwdG9yJEF0dGFjaG1lbnQ7"
    "AQAMcmVnaXN0ZXJQYXNzAQCJKExjb20vbWV0YWxsdW0vY2xpZW50L21ldGFsL3JlbmRlci9NZXRh"
    "bENvbW1hbmRFbmNvZGVyJE1ldGFsUmVuZGVyUGFzc0hhbmRsZTtMY29tL21vamFuZy9yZW5kZXJw"
    "ZWFybC9hcGkvY29tbWFuZHMvUmVuZGVyUGFzc0Rlc2NyaXB0b3I7KVYBAA9yb3RhdGVUcmFuc2ll"
    "bnQBADooTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsVHJhbnNpZW50TWVt"
    "b3J5OylWBwOWAQASamF2YS9sYW5nL1J1bm5hYmxlAQANYWN0aXZlU3VicGFzcwEAjChMY29tL21l"
    "dGFsbHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxDb21tYW5kRW5jb2RlciRNZXRhbFJlbmRl"
    "clBhc3NIYW5kbGU7KUxjb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9waXBlbGluZS9SZW5kZXJQ"
    "YXNzTGF5b3V0JFN1YnBhc3M7AQALbmV4dFN1YnBhc3MBAE8oTGNvbS9tZXRhbGx1bS9jbGllbnQv"
    "bWV0YWwvcmVuZGVyL01ldGFsQ29tbWFuZEVuY29kZXIkTWV0YWxSZW5kZXJQYXNzSGFuZGxlOylW"
    "AQATYmluZElucHV0QXR0YWNobWVudAEAeyhMY29tL21ldGFsbHVtL2NsaWVudC9tZXRhbC9yZW5k"
    "ZXIvTWV0YWxSZW5kZXJQYXNzO0xqYXZhL2xhbmcvU3RyaW5nO0xjb20vbW9qYW5nL3JlbmRlcnBl"
    "YXJsL2FwaS90ZXh0dXJlcy9HcHVUZXh0dXJlVmlldzspVgEAE2RyYXdNdWx0aXBsZUluZGV4ZWQB"
    "AI0oTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsQ29tbWFuZEVuY29kZXIk"
    "TWV0YWxSZW5kZXJQYXNzSGFuZGxlO0xqYXZhL3V0aWwvQ29sbGVjdGlvbjtMamF2YS91dGlsL0Nv"
    "bGxlY3Rpb247TGphdmEvbGFuZy9PYmplY3Q7KVYBAAxjbGVhclN0ZW5jaWwBADQoTGNvbS9tb2ph"
    "bmcvcmVuZGVycGVhcmwvYXBpL3RleHR1cmVzL0dwdVRleHR1cmU7QilWAQALc2V0Vmlld3BvcnQB"
    "ADkoTGNvbS9tZXRhbGx1bS9jbGllbnQvbWV0YWwvcmVuZGVyL01ldGFsUmVuZGVyUGFzcztJSUlJ"
    "KVYBAA1yZW5kZXJFbmNvZGVyAQAKRXhjZXB0aW9ucwEAFGNvbmZpZ3VyZU1ydFBpcGVsaW5lAQBr"
    "KExqYXZhL2xhbmcvZm9yZWlnbi9NZW1vcnlTZWdtZW50O0xjb20vbW9qYW5nL3JlbmRlcnBlYXJs"
    "L2FwaS9waXBlbGluZS9Db21waWxlZFJlbmRlclBpcGVsaW5lJENyZWF0ZUluZm87KVYBABFsYW1i"
    "ZGEkZG93bmNhbGwkMAEANShMamF2YS9sYW5nL1N0cmluZzspTGphdmEvbGFuZy9JbGxlZ2FsU3Rh"
    "dGVFeGNlcHRpb247AQAcbGFtYmRhJGJpbmRJbnB1dEF0dGFjaG1lbnQkMAEAYChMY29tL21ldGFs"
    "bHVtL2NsaWVudC9tZXRhbC9yZW5kZXIvTWV0YWxEZXZpY2U7KUxjb20vbW9qYW5nL3JlbmRlcnBl"
    "YXJsL2FwaS90ZXh0dXJlcy9HcHVTYW1wbGVyOwEACDxjbGluaXQ+AQAKU291cmNlRmlsZQEAG0Ft"
    "ZXRoeXN0TWV0YWwyNjRDb21wYXQuamF2YQEAEEJvb3RzdHJhcE1ldGhvZHMIA7ABAFJbQW1ldGh5"
    "c3RdIE1ldGFsIHN1YnBhc3MgaGFzIAEgY29sb3VyIGF0dGFjaG1lbnRzOyBvbmx5IHRoZSBmaXJz"
    "dCB0d28gYXJlIHJlbmRlcmVkEADDDwYDswoAjAO0DAOpA6oQA6oIA7cBAFtbQW1ldGh5c3RdIE1l"
    "dGFsIHNldFZpZXdwb3J0KAEsIAEsIAEsIAEpIGlnbm9yZWQgKG5vIHNldFZpZXdwb3J0IGluIG1l"
    "dGFsbHVtIG5hdGl2ZSBicmlkZ2UpCAO5AQAmW0FtZXRoeXN0XSBNZXRhbCBNUlQgZW5jb2RlciBm"
    "YWlsZWQ6IAEIA7sBADhbQW1ldGh5c3RdIE1ldGFsIE1SVCBwaXBlbGluZSBkZXNjcmlwdG9yIHNl"
    "dHVwIGZhaWxlZDogARABTA8GA74KAIwDvwwDpwOoEAPBAQAjKClMamF2YS9sYW5nL0lsbGVnYWxT"
    "dGF0ZUV4Y2VwdGlvbjsIA8MBAB1PYmplY3RpdmUtQyBjbGFzcyABIG5vdCBmb3VuZAgDxQEAFgEg"
    "bm90IGZvdW5kIGluIGxpYm9iamMPBgPHCgPIA8kHA8oMAQ8DywEAJGphdmEvbGFuZy9pbnZva2Uv"
    "U3RyaW5nQ29uY2F0RmFjdG9yeQEAmChMamF2YS9sYW5nL2ludm9rZS9NZXRob2RIYW5kbGVzJExv"
    "b2t1cDtMamF2YS9sYW5nL1N0cmluZztMamF2YS9sYW5nL2ludm9rZS9NZXRob2RUeXBlO0xqYXZh"
    "L2xhbmcvU3RyaW5nO1tMamF2YS9sYW5nL09iamVjdDspTGphdmEvbGFuZy9pbnZva2UvQ2FsbFNp"
    "dGU7DwYDzQoDzgPPBwPQDAPRA9IBACJqYXZhL2xhbmcvaW52b2tlL0xhbWJkYU1ldGFmYWN0b3J5"
    "AQALbWV0YWZhY3RvcnkBAMwoTGphdmEvbGFuZy9pbnZva2UvTWV0aG9kSGFuZGxlcyRMb29rdXA7"
    "TGphdmEvbGFuZy9TdHJpbmc7TGphdmEvbGFuZy9pbnZva2UvTWV0aG9kVHlwZTtMamF2YS9sYW5n"
    "L2ludm9rZS9NZXRob2RUeXBlO0xqYXZhL2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZTtMamF2YS9s"
    "YW5nL2ludm9rZS9NZXRob2RUeXBlOylMamF2YS9sYW5nL2ludm9rZS9DYWxsU2l0ZTsBAAxJbm5l"
    "ckNsYXNzZXMBAAdTdWJwYXNzAQAKQXR0YWNobWVudAEAFU1ldGFsUmVuZGVyUGFzc0hhbmRsZQEA"
    "CkNsZWFyVmFsdWUHA9kBAC5jb20vbW9qYW5nL3JlbmRlcnBlYXJsL2FwaS9jb21tYW5kcy9SZW5k"
    "ZXJQYXNzAQAERHJhdwcD3AEAOmNvbS9tb2phbmcvcmVuZGVycGVhcmwvYXBpL3BpcGVsaW5lL0Nv"
    "bXBpbGVkUmVuZGVyUGlwZWxpbmUBAApDcmVhdGVJbmZvAQAGT3B0aW9uBwPgAQAkamF2YS9sYW5n"
    "L2ZvcmVpZ24vVmFsdWVMYXlvdXQkT2ZMb25nAQAGT2ZMb25nBwPjAQAmamF2YS9sYW5nL2ZvcmVp"
    "Z24vVmFsdWVMYXlvdXQkT2ZEb3VibGUBAAhPZkRvdWJsZQcD5gEAJWphdmEvbGFuZy9pbnZva2Uv"
    "TWV0aG9kSGFuZGxlcyRMb29rdXAHA+gBAB5qYXZhL2xhbmcvaW52b2tlL01ldGhvZEhhbmRsZXMB"
    "AAZMb29rdXAAMQCMAAIAAAAaABoBLwC3AAEDfgAAAAIDfwAKAWgAcAAAAAoBbQBwAAAACgKZAHAA"
    "AAAKAh4AcAAAAAoBBgBwAAAAGgOAAGwAAQOBAAAAAgOCABoDhABsAAEDgQAAAAIDhQAaA4cAbAAB"
    "A4EAAAACAdYAGgOIAGwAAQOBAAAAAgOFABoCvQK+AAAAGgMvAzAAAAAaA04DMAAAABoCyQC3AAED"
    "fgAAAAIDiQAaAvIAtwABA34AAAACA4kASgL1As8AAABKAs4CzwAAAEoC+wLPAAAASgMCAs8AAABK"
    "AwcCzwAAAEoDEALPAAAASgMZAs8AAABKAx4CzwAAAEoDIwLPAAAASgMsAs8AAABKA0sCzwAAACQA"
    "AgAFAAYAAQOKAAAAIQABAAEAAAAFKrcAAbEAAAABA4sAAAAKAAIAAABFAAQARgAJABIDjAABA4oA"
    "AAA/AAQABQAAABYVBJkADbsAB1kSCbcAC78qHy22AA6wAAAAAgOLAAAADgADAAAASgAFAEsADwBO"
    "A40AAAADAAEPAAkANAOOAAIDigAAAZ8AAwAHAAAA7Cq2ABRMK8YADCu5ABoBAJkAB7gAILAqtgAj"
    "TSzGAG8stgAnuQAaAQCaAGMsA7YALLYAME67ADZZtwA4OgQDNgUVBS25ADkBAKIANi0VBbkAPwIA"
    "NgYVBpsAIRUGK7kAQwEAogAWGQQrFQa5AEQCAMAASLkASgIAV4QFAaf/xRkEuQAaAQCaAAYZBLC7"
    "ADZZtwA4TizHAAcBpwAHLLYATjoEAzYFFQUruQBDAQCiAD4ZBMYAIRUFGQS5AEMBAKIAFRkEFQW5"
    "AEQCAMAAUbYAU5kAFS0rFQW5AEQCAMAASLkASgIAV4QFAaf/vS2wAAAAAgOLAAAAXgAXAAAAUwAB"
    "AFQABQBVABIAVgAWAFgAGwBZACsAWgA0AFsAPQBcAEsAXQBVAF4AZQBfAHgAXAB+AGIAiABjAIsA"
    "ZgCTAGgAoQBpAK8AagDEAGsA0gBsAOQAaQDqAG8DjQAAAD0ADPwAEgcAGwP/ACkABgcAFQcAGwcA"
    "KAcAOgcAGwEAADf6AAX5AAz8AA8HABtDBwAb/QAEBwAbAS0R+gAFA34AAAACA48ACQHNA5AAAQOK"
    "AAABJQACAAUAAACgKrYAFEwrxgAMK7kAGgEAmQAFAbAqtgAjTSzGADcstgAnuQAaAQCaACssA7YA"
    "LLYAVj4dmwAYHSu5AEMBAKIADisduQBEAgDAAEiwHZwABQGwLMcABwGnAAcstgBOTi3GAD8DNgQV"
    "BCu5AEMBAKIAMRUELbkAQwEAogAmLRUEuQBEAgDAAFG2AFmZAA8rFQS5AEQCAMAASLCEBAGn/8oB"
    "sAAAAAIDiwAAAEoAEgAAAHQAAQB1AAUAdgASAHcAFAB5ABkAegApAHsAMgB8AEAAfQBLAH8ATwCA"
    "AFEAhABeAIUAYgCGAHsAhwCMAIgAmACGAJ4AjAONAAAAIwAJ/AASBwAbAf0ANgcAKAH6AAUHQwcA"
    "G/0ABwcAGwEy+gAFAAkDkQOSAAEDigAAAlwABgAKAAABTSortQBcKiu2ACO1AGIqA7UAZSoJtQBp"
    "KgO1AG0qtABxTSwBtQB1LAG1AHssBLUAfywEtQCCLAS1AIUsBLUAiCy4AIsrtgAjTi3GAA8ttgAn"
    "uQAaAQCZAASxK7YAFDoELQO2ACw6BRkFtgAwOgYDNgcVBxkGuQA5AQCiAJIZBhUHuQA/AgA2CBUI"
    "mwB8FQgZBLkAQwEAoQAGpwBtKlm0AGkKFQh5gbUAaRkEFQi5AEQCAMAASDoJFQeaABgsGQm2AJG1"
    "AH8sGQm2AJS1AIKnADgVBwSgADIsGQm2AJe1AHUsGQm2AJG1AJssGQm2AJS1AJ4ZCbYAocYADywZ"
    "CbYAobYApbUAe4QHAaf/aBkFtgBWNgcVB5sANBUHGQS5AEMBAKIAKCoEtQBtGQQVB7kARAIAwABI"
    "OggsGQi2AJG1AIUsGQi2AJS1AIgsuACLsQAAAAIDiwAAALoALgAAAJkABQCaAA0AmwASAJwAFwCd"
    "ABwAngAhAJ8AJgCgACsApAAwAKUANQCmADoApwA/AKgAQwCpAEgAqgBYAKsAWQCtAFoArgBfAK8A"
    "ZgCwAG0AsQB8ALIAhwCzAJgAtACbALYAqAC3AKwAuAC2ALkAuwC6AMQAuwDQALwA1gC9AN8AvgDo"
    "AL8A8QDAAPkAwQEFALEBCwDFARIAxgEjAMcBKADIASwAyQE2AMoBPwDLAUgA0QFMANIDjQAAAD0A"
    "CP0AWAcAdgcAKAD/ABYACAcAXQcAFQcAdgcAKAcAGwcAMQcAOgEAAPwAKgH8ADQHAEj5ADT6AAX8"
    "ADwBAAoAjwCQAAEDigAAAQEAAwADAAAAlSq0AKtMKrQAr8YAKSu0ALIqtACvuQC4AQC5AL4CAMAA"
    "xE0sxgAPKrQAxscACCostQDGKrQAdcYAKSu0ALIqtAB1uQC4AQC5AL4CAMAAxE0sxgAPKrQAe8cA"
    "CCostQB7KrQAycYAMSu0AMwqtADJuQC4AQC5AL4CAMAAz00sxgAXKrQA0ZoAECoEtQDRKiy2ANS1"
    "ANixAAAAAgOLAAAASgASAAAA6QAFAOoADADrABQA7AAiAO0ALQDuADIA8QA5APIAQQDzAE8A9ABa"
    "APUAXwD4AGYA+QBuAPoAfAD7AIcA/ACMAP0AlAEAA40AAAAKAAP8ADIHALMsNAAJA5MDlAABA4oA"
    "AABxAAIAAwAAAC8qtADctgDiTCq0AOi2AOJNK8YADiq0AOu0AO4rtgDyLMYADiq0AOu0AO4stgDy"
    "sQAAAAIDiwAAAB4ABwAAAQ0ACAEOABABDwAUARAAHwESACMBEwAuARUDjQAAAAwAAv0AHwcDlQcD"
    "lQ4ACQOXA5gAAQOKAAAAcwADAAMAAAA0KrQAYkwrxgAPK7YAJ7kAGgEAmQAFAbAqtABlK7YAJ7kA"
    "QwEABGS4APc9KxwDuAD9tgAssAAAAAIDiwAAAB4ABwAAARkABQEaABUBGwAXAR0AHAEeACYBHQAq"
    "AR8DjQAAAAkAAvwAFQcAKAEACQOZA5oAAQOKAAADRgAGAAsAAAHoKrQAYkwqtABcTSvGABksxgAV"
    "KrQAZSu2ACe5AEMBAARkoQAEsSq0AHFOLbgBACpZtABlBGC1AGUrKrQAZbYALDoELLYAFDoFGQS2"
    "ADA6Bi0BtQB1LQG1AHsZBrkBAwEAmQALLQG1AManAOoZBrkAOQEABaQAH7IBBJoAGQSzAQSyAQcZ"
    "BrkAOQEAugENAAC2AREDNgcVBxkGuQA5AQAFuAD3ogCwGQYVB7kAPwIANggVCJsAmhUIGQW5AEMB"
    "AKEABqcAixkFFQi5AEQCAMAASDoJAToKGQm2AKHGABsqtABpChUIeX8JlJoADRkJtgChtgClOgoq"
    "WbQAaQoVCHmBtQBpFQeaACctGQm2AJe1AK8tGQq1AMYtGQm2AJG1AH8tGQm2AJS1AIKnACQtGQm2"
    "AJe1AHUtGQq1AHstGQm2AJG1AJstGQm2AJS1AJ6EBwGn/0YZBLYAVjYHFQebAA8VBxkFuQBDAQCh"
    "ABAtAbUAyS0DtQDRpwBaGQUVB7kARAIAwABIOggtGQi2AJe1AMktGQi2AJG1AIUtGQi2AJS1AIgZ"
    "CLYAocYAHyq0AG2aABgtBLUA0S0ZCLYAobYBFo21ANinAAgtA7UA0SoEtQBtLbgAiy20AKu2ARot"
    "tACrsgEdtQEjLbYBJrEAAAACA4sAAAD2AD0AAAEsAAUBLQAKAS4AFwEwACQBMQAlATMAKgE0AC4B"
    "NQA4ATYAPQE3AEIBOABDATkASAE6AE8BOwBUATwAWQE9AGMBQABrAUIAfAFDAIABRACFAUUAjwFE"
    "AJIBSAClAUkAsAFKAMEBSwDEAU0AyAFOANIBTwDVAVAA6wFSAPUBVAECAVUBBwFWARABVwEWAVgB"
    "HwFZASsBWwE0AVwBOgFdAUMBXgFMAUgBUgFiAVkBYwFqAWQBbwFlAXcBZwF7AWgBhQFpAY4BagGX"
    "AWsBoAFsAa8BbQG0AW4BxAFwAckBcgHOAXYB0gF3AdkBeAHjAXoB5wF7A40AAABQAA/9ACQHACgH"
    "ABUA/wBFAAcHAF0HACgHABUHAHYHADEHABsHADoAACb8AAIB/AAuAf0AMAcASAcAxDX4ACD6AAX8"
    "ABcBDPwATAcASAT6AAQACQObA5wAAQOKAAAAXgAEAAQAAAApLMcACyorAQG2ASmxsgEtKrQBMLoB"
    "NAAAuQE4AwDAATxOKissLbYBKbEAAAACA4sAAAAaAAYAAAF/AAQBgAALAYEADAGDACEBhwAoAYgD"
    "jQAAAAMAAQwACQOdA54AAQOKAAAAvAAGAAgAAABTK7kBPgEAOgQZBLkBRAEAmQBDGQS5AUkBADoF"
    "GQXAAU06BhkGtgFPOgcZB8YADBkHLSq5AVMDACq0AHEZBrYBWQQZBrYBXBkGtgFfA7YBYqf/ubEA"
    "AAACA4sAAAAqAAoAAAGOABsBjwAiAZAAKQGRAC4BkgA3AZQAQwGVAEwBlABPAZYAUgGXA40AAAAn"
    "AAP8AAgHAUX+AC4HAAIHAU0HAVT/ABoABAcAXQcBPwcBPwcAAgAAAAkDnwOgAAEDigAAAEEAAgAC"
    "AAAAFLIBZpoAEASzAWayAQcTAWm2ARGxAAAAAgOLAAAAEgAEAAABmgAGAZsACgGcABMBnwONAAAA"
    "AwABEwAJA6EDogABA4oAAABIAAUABQAAABuyAWuaABcEswFrsgEHGxwdFQS6AW4AALYBEbEAAAAC"
    "A4sAAAASAAQAAAGjAAYBpAAKAaUAGgGpA40AAAADAAEaAAkBAgCQAAEDigAAAEUAAQABAAAAGyq0"
    "AMbHABEqtAB7xwAKKrQA0ZkACCq4AXFXsQAAAAIDiwAAAA4AAwAAAbEAFQGzABoBtQONAAAABAAC"
    "FQQACQOjAXQAAQOKAAAANwABAAEAAAAOKrQBdccABQGwKrgBcbAAAAACA4sAAAAOAAMAAAG+AAcB"
    "vwAJAcEDjQAAAAMAAQkACgFzAXQAAQOKAAAC9QANAAcAAAD8KrQAdccAJiq0AH+aAAoqtADGxgAY"
    "KrQAycYAFiq0AIWaAA8qtADRmgAIKrgBebAqtACrTCu0AXzGABkrtAEjxgAdK7QBI7IBHbkBgAIA"
    "mgAOK7YBGiuyAR21ASMqtACvwAGDTSq0AMnHAAcBpwAKKrQAycABg04qtADGOgQqtADRNgUrLC0q"
    "tACvA7kBhQIAKrQArwO5AYkCABkExgAHBKcABAMZBMcABwunAAoZBLkBjAEAGQTHAAcLpwAKGQS5"
    "AY8BABkExwAHC6cAChkEuQGSAQAZBMcABwunAAoZBLkBlQEAFQUqtADYtgGYOgYqAbUAxioDtQDR"
    "GQawAAAAAgOLAAAAXgAXAAABxQAqAc4ALwHQADQB0QBJAdQAUQHWAFUB1wBcAdkAZAHbAG8B3AB3"
    "Ad0AfQHeAIMB3wCLAeAAlQHhAKQB4gC0AeMAxAHkANQB5QDqAd8A7wHnAPQB6AD5AekDjQAAAYMA"
    "ERUUBPwAIQcAswr8ABIHAYNGBwGD/wAsAAYHAHYHALMHAYMHAYMHAMQBAAUHALMHAYMHAYMBAf8A"
    "AAAGBwB2BwCzBwGDBwGDBwDEAQAGBwCzBwGDBwGDAQEB/wAIAAYHAHYHALMHAYMHAYMHAMQBAAYH"
    "ALMHAYMHAYMBAQH/AAYABgcAdgcAswcBgwcBgwcAxAEABwcAswcBgwcBgwEBAQL/AAgABgcAdgcA"
    "swcBgwcBgwcAxAEABwcAswcBgwcBgwEBAQL/AAYABgcAdgcAswcBgwcBgwcAxAEACAcAswcBgwcB"
    "gwEBAQIC/wAIAAYHAHYHALMHAYMHAYMHAMQBAAgHALMHAYMHAYMBAQECAv8ABgAGBwB2BwCzBwGD"
    "BwGDBwDEAQAJBwCzBwGDBwGDAQEBAgIC/wAIAAYHAHYHALMHAYMHAYMHAMQBAAkHALMHAYMHAYMB"
    "AQECAgL/AAYABgcAdgcAswcBgwcBgwcAxAEACgcAswcBgwcBgwEBAQICAgIACgF7AXQAAQOKAAAG"
    "3wAOABQAAAL3KrQAq0wqtACvwAGDtgGcTSq0AHXHAAmyAR2nAA0qtAB1wAGDtgGcTiq0AMnHAAmy"
    "AR2nAA0qtADJwAGDtgGcOgQqtADGxwARKrQAe8cACiq0ANGZAAcEpwAEAzYFFQWaADcrtAF8wQGg"
    "mQAtK7QBoiy4AaWZACIrtAGpGQS4AaWZABYrtAEjLbgBpZkACyu0AXzAAaCwK7YBGiuyAR21ASMq"
    "tACvA7kBhQIANgYqtACvA7kBiQIANgcBOggBOgkDNgoDNgsTAay4Aa4TAbK4AbS4AbcTAbu4AbS4"
    "Abc6CBMBvbgBrhMBv7gBtLgBtzoMGQwTAcG4AbS4Abc6DRkNEwHCuAG0CbgBxCwqtADGKrQAf7gB"
    "yC2yAR25AYACAJoAGxkNEwHCuAG0CrgBxC0qtAB7KrQAm7gByBkEsgEduQGAAgCaAGMZDBMBzLgB"
    "tLgBtzoOGQ4TAc64AbQZBLgB0BkOEwHUuAG0KrQA0ZkACRQB1qcADyq0AIWZAAcKpwAECbgB2BkO"
    "EwHcuAG0CrgB2Cq0ANGZABIZDhMB3rgBtCq0ANi4AeArtgHktgHoOg4ZDhMB7bgBtBkMuAHvOgkZ"
    "CcYAEBkJsgEduQGAAgCZAA67AfNZEwH1twH3vxkJEwH4uAG0uAG3VwQ2CrsBoFkZCbcB+joPGQ8r"
    "tAH9sgIAtgIGGQkTAgq4AbQODhUGhxUHhw4PuAIMKxkPtQF8Kyy1AaIrGQS1AakrLbUBIwQ2CyoB"
    "tQDGKgG1AHsqA7UA0RkPOhAZCMYAIBkIsgEduQGAAgCaABMZCBMCELgBtLgCEqcABToRGRCwOgwV"
    "CpkAIxULmgAeGQkTAhi4AbS4AhIZCRMCGrgBtLgCEqcABToNsgIcmgAXBLMCHLIBBxkMuAIfugIl"
    "AAC2AREBOg0ZCMYAIBkIsgEduQGAAgCaABMZCBMCELgBtLgCEqcABToOGQ2wOhIZCMYAIBkIsgEd"
    "uQGAAgCaABMZCBMCELgBtLgCEqcABToTGRK/AAgCVAJfAmICFgDFAkICZwIWAnMCiQKMAhYCvQLI"
    "AssCFgDFAkIC0AAAAmcCqwLQAAAC5ALvAvICFgLQAtIC0AAAAAIDiwAAAaoAagAAAfMABQH0AAwB"
    "9QAQAfYAFwH3AB0B+QAoAfoALwH7ADUB/ABBAf0AXQH/AHECAQB9AgIAiAIDAI4CBQCWAgcAmgII"
    "AKECCQCtAgoAuQILALwCDAC/Ag0AwgIOAMUCEADOAhEA0QIQANcCEQDaAhAA3wISAOICEwDoAhQA"
    "6wISAPACFQD1AhYA+AIVAP0CFwECAhkBBgIYARICFwEVAhsBIQIcASYCHgEqAh0BNgIcATkCIQFG"
    "AiIBSwIjAU4CIgFTAiQBYAImAWgCJwF1AigBgQImAYQCKQGJAioBjQIpAZACKwGXAiwBnAItAaMC"
    "LAGmAjEBpwIyAa8CMwG0AjQBuQIzAb4CNgHQAjcB2wJEAecCRQHqAkYB9QJIAgECSgIWAkwCHAJN"
    "AiECTgInAk8CLAJQAi8CUQI0AlICOQJTAj4CVAJCAmcCVAJpAl8CawJiAmoCZAJUAmcCVQJpAlYC"
    "cwJbAn4CXAKJAl4CjAJdAo4CYAKUAmECmAJiAqgCZQKrAmcCvQJpAsgCawLLAmoCzQJlAtACZwLk"
    "AmkC7wJrAvICagL0Am0DjQAAAeYAGv0AHQcAswcBHkkHAR78AA0HAR5JBwEe/AAWBwEeA0AB/AA6"
    "Af8AogAOBwB2BwCzBwEeBwEeBwEeAQEBBwEeBwEeAQEHAR4HAR4AAP8AOwAPBwB2BwCzBwEeBwEe"
    "BwEeAQEBBwEeBwEeAQEHAR4HAR4HAR4AAgcBHgcBHv8ACgAPBwB2BwCzBwEeBwEeBwEeAQEBBwEe"
    "BwEeAQEHAR4HAR4HAR4AAgcBHgcBHv8AAAAPBwB2BwCzBwEeBwEeBwEeAQEBBwEeBwEeAQEHAR4H"
    "AR4HAR4AAwcBHgcBHgT6ACT8ACkHAR4K/wCGABEHAHYHALMHAR4HAR4HAR4BAQEHAR4HAR4BAQcB"
    "HgcBHgcBHgcBoAcBoAABBwIWAf8AAgAMBwB2BwCzBwEeBwEeBwEeAQEBBwEeBwEeAQEAAQcCFv8A"
    "JAANBwB2BwCzBwEeBwEeBwEeAQEBBwEeBwEeAQEHAhYAAQcCFgEZ/wAiAA4HAHYHALMHAR4HAR4H"
    "AR4BAQEHAR4HAR4BAQcCFgcBoAABBwIWAf8AAgAMBwB2BwCzBwEeBwEeBwEeAQEBBwEeBwEeAQEA"
    "AQcCFv8AIQATBwB2BwCzBwEeBwEeBwEeAQEBBwEeBwEeAQEAAAAAAAAHAhYAAQcCFgEACgHKAcsA"
    "AgOKAAAA7QAKAAQAAABeKhMBzrgBtCu4AdAqEwHUuAG0LMYACRQB1qcADB2ZAAcKpwAECbgB2CoT"
    "Ady4AbQKuAHYLMYAKSoTAii4AbQsuQGMAQCNLLkBjwEAjSy5AZIBAI0suQGVAQCNuAIqsQAAAAID"
    "iwAAAC4ACwAAAnMACwJ6ABICewAcAnwAJQJ6ACgCfQAzAn4ANwJ/AD8CgABaAn8AXQKCA40AAABJ"
    "AAT/ABwABAcBHgcBHgcAxAEAAgcBHgcBHv8ABwAEBwEeBwEeBwDEAQACBwEeBwEe/wAAAAQHAR4H"
    "AR4HAMQBAAMHAR4HAR4ENwOkAAAABAABAhYACgGnAagAAQOKAAAAWQAEAAIAAAApKsYAByvHAA4q"
    "K6YABwSnAAQDrCq5Ai4BACu5Ai4BAJSaAAcEpwAEA6wAAAACA4sAAAAOAAMAAAKFAAgChgATAogD"
    "jQAAAAoABggIQAEAE0ABAAkDpQOmAAEDigAAA9UABAALAAABzCu2AjLHAASxK7YCMrYAME0suQA5"
    "AQAFogAEsSu2AjK2AjdOKhMBwbgBtLgBtzoEBDYFFQUsuQA5AQCiAXQsFQW5AD8CADYGFQabAV8V"
    "Bi22AE65AEMBAKEABqcBThkEEwHCuAG0FQWFuAHEOgcttgBOFQa5AEQCAMAAUToIGQcTAjq4AbQZ"
    "CLgCPLQCQrgB2BUFK7YCRbkAQwEAogAUK7YCRRUFuQBEAgDAAkinAAQBOgkZBxMCSrgBtBkJxwAM"
    "sgJMtAJSpwALGQm2AlO4Ala4AdgZCccABwGnAA8ZCbYCWQG2Al3AAmI6ChkKxwASGQcTAmS4AbQJ"
    "uAHYpwCtGQcTAmS4AbQKuAHYGQcTAma4AbS4AmgZCrYCbrYCcbYCdzK0Any4AdgZBxMCfbgBtLgC"
    "aBkKtgJ/tgJxtgJ3MrQCfLgB2BkHEwKCuAG0GQq2Am62AoS4Aoi0Ao24AdgZBxMCjrgBtBkKtgJu"
    "tgKQuAKItAKNuAHYGQcTApO4AbQZCrYCf7YChLgCiLQCjbgB2BkHEwKVuAG0GQq2An+2ApC4Aoi0"
    "Ao24AdiEBQGn/oenAB1NsgKXmgAWBLMCl7IBByy4Ah+6ApoAALYBEbEAAwAAAAcBsQIWAAgAGgGx"
    "AhYAGwGuAbECFgACA4sAAAEyAEwAAAKUAAcClQAIApcAEAKYABoCmQAbApsAIwKcACcCnQAqApwA"
    "LwKeAD0CnwBHAqAATwKhAFoCogBdAqQAYgKlAGgCpABtAqYAfQKnAIcCqACNAqcAkAKqAJ4CqwCv"
    "AqwAsgKtALoCrgDIAq8AygKwAM0CrwDQAq0A0wKxANwCsgDqArMA7wK0APQCtQD4ArQA/gK3AQMC"
    "uAEHArcBCgK5AQ8CugESArsBFwK8ASQCuQEnAr0BLAK+AS8CvwE0AsABQQK9AUQCwQFJAsIBTgLE"
    "AVQCwwFaAsEBXQLFAWICxgFnAsgBbQLHAXMCxQF2AskBewLKAYACzAGGAssBjALJAY8CzQGUAs4B"
    "mQLQAZ8CzwGlAs0BqAKeAa4C2QGxAtMBsgLUAbgC1QG8AtYBywLaA40AAACnAA8I/AASBwA6/gAW"
    "BwAoBwEeAfwAKgH9AFEHAR4HAFFABwJI/wAXAAoHAR4HAjMHADoHACgHAR4BAQcBHgcAUQcCSAAC"
    "BwEeBwEe/wAHAAoHAR4HAjMHADoHACgHAR4BAQcBHgcAUQcCSAADBwEeBwEeBAtLBwJi/AAVBwJi"
    "/wCpAAYHAR4HAjMHADoHACgHAR4BAAD/AAUAAgcBHgcCMwAAQgcCFhkACgKvAqwAAQOKAAAASwAC"
    "AAEAAAAPEwKbuAKduAKjsEu4AqmwAAEAAAAJAAoCFgACA4sAAAAWAAUAAAL/AAMDAAAGAv8ACgMB"
    "AAsDAgONAAAABgABSgcCFgAKAuEC4gABA4oAAABFAAQAAwAAACW4Aq0quQKwAgAqugK0AAC2ArfA"
    "AR5NsgK7LCsDvQK/uQLBBACwAAAAAQOLAAAADgADAAADCAAPAwkAFgMLAAoBtgGxAAIDigAAAJ4A"
    "BgADAAAAT7ICxyq5AsoCAMABHkwrxgAFK7CyAszHABwTAtCyAtIEvQLYWQOyAtJTuALauALfswLM"
    "sgLMuAKdKrkC4wIAtgLmTbICxyosuQLsAwBXLLAAAAACA4sAAAAuAAsAAAMPAA0DEAARAxEAEwMT"
    "ABkDFAApAxUALAMUADIDGAA1AxkAQgMaAE0DGwONAAAACQAC/AATBwEeHgOkAAAABAABAhYACgGw"
    "AbEAAgOKAAAAywAGAAMAAABtsgLwKrkCygIAwAEeTCvGAAUrsLIC88cAHBMC9rIC0gS9AthZA7IC"
    "0lO4Atq4At+zAvOyAvO4Ap0quQLjAgC2AuZNLMYADyyyAR25AYACAJkAEbsB81kqugL4AAC3Afe/"
    "sgLwKiy5AuwDAFcssAAAAAIDiwAAADYADQAAAx8ADQMgABEDIQATAyMAGQMkACkDJQAsAyQAMgMo"
    "ADUDKQBCAyoAUgMrAGADLgBrAy8DjQAAABAABPwAEwcBHh78AB8HAR4NA6QAAAAEAAECFgAKAbkB"
    "ugACA4oAAABfAAYAAgAAAC6yAvnHACITAvyyAtIFvQLYWQOyAtJTWQSyAtJTuALauALfswL5sgL5"
    "Kiu2Av6wAAAAAgOLAAAAFgAFAAADNAAGAzUAHAM2AB8DNQAlAzkDjQAAAAMAASUDpAAAAAQAAQIW"
    "AAoB8QHyAAIDigAAAGYABgADAAAANbIDAMcAKBMC/LIC0ga9AthZA7IC0lNZBLIC0lNZBbIC0lO4"
    "Atq4At+zAwCyAwAqKyy2AwOwAAAAAgOLAAAAFgAFAAADPgAGAz8AIgNAACUDPwArA0QDjQAAAAMA"
    "ASsDpAAAAAQAAQIWAAoBxgHHAAIDigAAAGYABgAEAAAANbIDBccAKBMC/LIC0ga9AthZA7IC0lNZ"
    "BLIC0lNZBbIDCFO4Atq4At+zAwWyAwUqKyC2AwywAAAAAgOLAAAAFgAFAAADSgAGA0sAIgNMACUD"
    "SwArA1ADjQAAAAMAASsDpAAAAAQAAQIWAAoCFAIVAAIDigAAAGAABQACAAAAK7IDDscAHxMC/AW9"
    "AthZA7IC0lNZBLIC0lO4AxG4At+zAw6yAw4qK7YDFbEAAAACA4sAAAAaAAYAAANWAAYDVwAZA1gA"
    "HANXACIDWwAqA1wDjQAAAAMAASIDpAAAAAQAAQIWAAoB0gHTAAIDigAAAGcABQADAAAAMrIDF8cA"
    "JRMC/Aa9AthZA7IC0lNZBLIC0lNZBbIC0lO4AxG4At+zAxeyAxcqKyy2AxqxAAAAAgOLAAAAGgAG"
    "AAADYAAGA2EAHwNiACIDYQAoA2UAMQNmA40AAAADAAEoA6QAAAAEAAECFgAKAdoB2wACA4oAAABn"
    "AAUABAAAADKyAxzHACUTAvwGvQLYWQOyAtJTWQSyAtJTWQWyAwhTuAMRuALfswMcsgMcKisgtgMf"
    "sQAAAAIDiwAAABoABgAAA2oABgNrAB8DbAAiA2sAKANvADEDcAONAAAAAwABKAOkAAAABAABAhYA"
    "CgHiAeMAAgOKAAAAZwAFAAQAAAAysgMhxwAlEwL8Br0C2FkDsgLSU1kEsgLSU1kFsgMkU7gDEbgC"
    "37MDIbIDISorKLYDKLEAAAACA4sAAAAaAAYAAAN0AAYDdQAfA3YAIgN1ACgDeQAxA3oDjQAAAAMA"
    "ASgDpAAAAAQAAQIWAAoCLAItAAIDigAAAUMABgANAAAAqbIDKscAJRMC/Aa9AthZA7IC0lNZBLIC"
    "0lNZBbIDLVO4AxG4At+zAyq4AzE6ChkKsgMtuQM0AgA6CxkLsgMkCSi5AzgGABkLsgMkFAM8GAS5"
    "AzgGABkLsgMkFAM+GAa5AzgGABkLsgMkFANAGAi5AzgGALIDKiorGQu2AxoZCsYAKhkKuQNCAQCn"
    "ACA6CxkKxgAWGQq5A0IBAKcADDoMGQsZDLYDRRkLv7EAAgAtAHwAiwIWAJIAmQCcAhYAAgOLAAAA"
    "OgAOAAADfwAGA4AAHwOBACIDgAAoA4QALQOFADkDhgBFA4cAVAOIAGMDiQByA4oAfAOLAIsDhACo"
    "A4wDjQAAADgABSj/AGIABwcBHgcBHgMDAwMHAp4AAQcCFv8AEAAIBwEeBwEeAwMDAwcCngcCFgAB"
    "BwIWCPkAAgOkAAAABAABAhYACgIOAg8AAgOKAAABbQAGABEAAADHsgNJxwAlEwL8Br0C2FkDsgLS"
    "U1kEsgLSU1kFsgNMU7gDEbgC37MDSbgDMToOGQ6yA0y5AzQCADoPGQ+yAyQJKLkDOAYAGQ+yAyQU"
    "AzwYBLkDOAYAGQ+yAyQUAz4YBrkDOAYAGQ+yAyQUA0AYCLkDOAYAGQ+yAyQUA08YCrkDOAYAGQ+y"
    "AyQUA1EYDLkDOAYAsgNJKisZD7YDGhkOxgAqGQ65A0IBAKcAIDoPGQ7GABYZDrkDQgEApwAMOhAZ"
    "DxkQtgNFGQ+/sQACAC0AmgCpAhYAsAC3ALoCFgACA4sAAABCABAAAAORAAYDkgAfA5MAIgOSACgD"
    "lgAtA5cAOQOYAEUDmQBUA5oAYwObAHIDnACBA50AkAOeAJoDoACpA5YAxgOhA40AAAA8AAUo/wCA"
    "AAkHAR4HAR4DAwMDAwMHAp4AAQcCFv8AEAAKBwEeBwEeAwMDAwMDBwKeBwIWAAEHAhYI+QACA6QA"
    "AAAEAAECFhAKA6cDqAABA4oAAAAmAAMAAQAAAA67AfNZKroDUwAAtwH3sAAAAAEDiwAAAAYAAQAA"
    "AwkQCgOpA6oAAQOKAAAANQAHAAEAAAAVKrIDVLIDVLIDWrIDWgS4A2C2A2awAAAAAQOLAAAADgAD"
    "AAABhAAOAYYAEQGEAAgDqwAGAAEDigAAAKkABAAAAAAAebsDalm3A2y4A22zAS24A3OzArsHvQLY"
    "WQOyAyRTWQSyAyRTWQWyAyRTWQayAyRTuAN3swMtEAa9AthZA7IDJFNZBLIDJFNZBbIDJFNZBrID"
    "JFNZB7IDJFNZCLIDJFO4A3ezA0y7A3tZtwN9swLHuwN7WbcDfbMC8LEAAAABA4sAAAAeAAcAAAA9"
    "AAcAPgANAuUAEwLmADUC6QBkAu0AbgLvAAMDrAAAAAIDrQOuAAAAOgAIA8YAAQOvA8wAAwOxA7ID"
    "tQPGAAEDtgPGAAEDuAPGAAEDugPMAAMDvAO9A8ADxgABA8IDxgABA8QD0wAAAFIACgAxACgD1AAJ"
    "AEgAFQPVABkAXQCzA9YAGACmAEgD1wAZAU0D2APaABkCMwPbA90AGQK/AsID3gYJA98C0wPhBgkD"
    "4gLTA+QGCQPlA+cD6QAZ"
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
    return patch_encoder_in_flight(patch_encoder_depth_clear(data))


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
    """classes264 MetalCommandEncoder: two submits in flight.

    MAX_SUBMITS_IN_FLIGHT was 1 and submit() awaited the command
    buffer it had just committed, serialising CPU encoding and GPU
    execution every frame -- part of build #49's bad performance
    (36.78 FPS, 21.41 ms GPU, 27.19 ms frame interval at render
    distance 32). Grow the in-flight/semaphore arrays to 2, take
    the slot modulo 2, and wait for the previous submit instead of
    the current one: each slot's semaphore is then still signalled
    once and waited once, and the replaced in-flight occupant
    (frame N-2) is closed only after frame N-1 completed. The
    destruction queue rotates over 3 slots so a runnable queued at
    submit N runs at submit N+2, after frame N's completion has
    been awaited; MetalTransientMemory.rotate queues its CPU
    staging free there too (patch_transient_264).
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
                if code[pc] == 0x04:
                    code[pc] = 0x05  # iconst_2
                    changed = True
                elif code[pc] != 0x05:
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
                    if code[pc] == 0x04:
                        code[pc] = 0x06  # iconst_3
                        changed = True
                    elif code[pc] != 0x06:
                        raise SystemExit(
                            "patch-metallum-agent: unexpected "
                            "destruction queue size"
                        )
        elif (
            pc > 0 and code[pc - 1] == 0x1C  # iload_2
            and code[nxt] == 0xA2  # if_icmpge (semaphore loop bound)
        ):
            if code[pc] == 0x04:
                code[pc] = 0x05
                changed = True
            elif code[pc] != 0x05:
                raise SystemExit(
                    "patch-metallum-agent: unexpected semaphore loop "
                    "bound"
                )
    if changed:
        out = bytearray(data)
        out[code_start : code_start + code_len] = code
        data = bytes(out)
    # submit(): slot = currentSubmitIndex % 1 and the post-commit
    # wait for currentSubmitIndex - 1 both become 2. There is no
    # lconst_2, so lconst_1 becomes iconst_2 + i2l.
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
            pass  # already patched
    if targets:
        if len(targets) != 2:
            raise SystemExit(
                "patch-metallum-agent: expected slot and wait "
                f"constants in submit, found {len(targets)}"
            )
        out = bytearray(data)
        for const_pc in targets:
            out[code_start + const_pc] = 0x05  # iconst_2
        data = bytes(out)
        for const_pc in sorted(targets, reverse=True):
            data = _insert_code(data, "submit", const_pc + 1, b"\x85")
    return data


def patch_transient_264(data: bytes) -> bytes:
    """classes264 MetalTransientMemory: defer the CPU staging free.

    rotate() ran the CPU block allocator's free runnable immediately
    and queued only the GPU one. With two submits in flight the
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
        "depthLoad", "depthStore",
    ):
        data = _add_field(data, 0x0000, flag, "Z")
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
    with no colour attachments keeps the old RGBA8Unorm fallback, so
    depth-only pipelines create exactly as before.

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
            (pixel_format, "RGBA8Unorm", pixel_desc, 9),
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
                        patch_device_limits(patch_device_features(data))
                    ),
                    {"createCommandEncoder", "createTexture"},
                )
            if info.filename == ENCODER_CLASS:
                data = patch_encoder_264(patch_clear_value(data))
            if info.filename == SURFACE_CLASS:
                data = _silence_prints(
                    patch_surface_is_dxgi(data), {"slog"}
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
        "depth clears applied, two submits in flight)"
    )


if __name__ == "__main__":
    main()
