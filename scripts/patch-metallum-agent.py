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
"""

import struct
import sys
import zipfile

TARGET_CLASS = "com/metallum/agent/MetallumAgent$20.class"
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


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: patch-metallum-agent.py <metallum_agent.jar>")
    jar_path = sys.argv[1]
    with zipfile.ZipFile(jar_path, "r") as zin:
        entries = [(info, zin.read(info.filename)) for info in zin.infolist()]
    names = [info.filename for info, _ in entries]
    if TARGET_CLASS not in names:
        raise SystemExit(f"patch-metallum-agent: {TARGET_CLASS} missing from jar")
    tmp_path = jar_path + ".patched"
    with zipfile.ZipFile(tmp_path, "w", zipfile.ZIP_DEFLATED) as zout:
        stripped = 0
        for info, data in entries:
            if info.filename in EMBEDDED_IOS_NATIVES:
                stripped += 1
                continue
            if info.filename == TARGET_CLASS:
                data = patch_class(data)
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
        "Frameworks copies load instead of tmp extraction)"
    )


if __name__ == "__main__":
    main()
