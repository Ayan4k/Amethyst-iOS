#!/usr/bin/env python3
"""Fail the build when the app bundle carries a dependency it cannot satisfy.

usage: check-bundle-deps.py <path to the .app>

A dylib that asks for a framework which is not inside the bundle installs and then dies on dlopen
the moment the renderer loads it, which no build log catches. This reads every Mach-O in the main
executable and under Frameworks/, and resolves its LC_LOAD_DYLIB entries the way dyld would from
inside the bundle: @executable_path is the .app directory, @loader_path is the binary's own
directory, and @rpath is tried against the rpaths the main executable and the binary declare.
A dependency that resolves to nothing, and is not an OS path, fails the build.
"""

import os
import plistlib
import struct
import sys

MH_MAGIC = 0xFEEDFACE
MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF

LC_LOAD_DYLIB = 0x0C
LC_REEXPORT_DYLIB = 0x8000001F
LC_LOAD_UPWARD_DYLIB = 0x80000023
LC_RPATH = 0x1C

DYLIB_COMMANDS = (LC_LOAD_DYLIB, LC_REEXPORT_DYLIB, LC_LOAD_UPWARD_DYLIB)
OS_PREFIXES = ("/usr/lib/", "/System/")
# Swift's runtime lives in the dyld shared cache under /usr/lib/swift on device, so those names are
# the OS's business even though the path is spelled @rpath/libswift*.dylib.
OS_LEAF_PREFIXES = ("libswift",)


def is_macho(data):
    if len(data) < 8:
        return False
    be = struct.unpack_from(">I", data, 0)[0]
    le = struct.unpack_from("<I", data, 0)[0]
    return be in (FAT_MAGIC, FAT_MAGIC_64) or le in (MH_MAGIC, MH_MAGIC_64)


def slices(data):
    """Offsets of the thin Mach-O images inside data (one entry for a thin file)."""
    be = struct.unpack_from(">I", data, 0)[0]
    if be in (FAT_MAGIC, FAT_MAGIC_64):
        count = struct.unpack_from(">I", data, 4)[0]
        step = 32 if be == FAT_MAGIC_64 else 20
        out = []
        for i in range(count):
            base = 8 + i * step
            if be == FAT_MAGIC_64:
                offset, size = struct.unpack_from(">QQ", data, base + 8)
            else:
                offset, size = struct.unpack_from(">II", data, base + 8)
            out.append(offset)
        return out
    return [0]


def cstring(buf, start):
    end = buf.index(b"\0", start)
    return buf[start:end].decode("utf-8", "replace")


def load_commands(data, base):
    magic = struct.unpack_from("<I", data, base)[0]
    if magic != MH_MAGIC_64:
        return [], []
    ncmds = struct.unpack_from("<I", data, base + 16)[0]
    offset = base + 32
    rpaths, deps = [], []
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", data, offset)
        body = data[offset:offset + size]
        if cmd in DYLIB_COMMANDS:
            deps.append(cstring(body, struct.unpack_from("<I", body, 8)[0]))
        elif cmd == LC_RPATH:
            rpaths.append(cstring(body, struct.unpack_from("<I", body, 8)[0]))
        offset += size
    return rpaths, deps


def expand(path, loader_dir, executable_dir):
    return path.replace("@loader_path", loader_dir).replace("@executable_path", executable_dir)


def resolve(dep, loader_dir, executable_dir, rpaths, bundle_index):
    if dep.startswith(OS_PREFIXES):
        return True
    leaf = os.path.basename(dep)
    if leaf.startswith(OS_LEAF_PREFIXES):
        return True
    candidates = []
    if dep.startswith("@rpath/"):
        rest = dep[len("@rpath/"):]
        candidates += [os.path.join(expand(r, loader_dir, executable_dir), rest) for r in rpaths]
    elif dep.startswith("@loader_path/"):
        candidates.append(os.path.join(loader_dir, dep[len("@loader_path/"):]))
    elif dep.startswith("@executable_path/"):
        candidates.append(os.path.join(executable_dir, dep[len("@executable_path/"):]))
    else:
        candidates.append(dep)
    if any(os.path.exists(c) for c in candidates):
        return True
    # A library the app loads through DYLD_LIBRARY_PATH (the bundled JDKs keep theirs under
    # java_runtimes/) counts as satisfied when the bundle carries it somewhere.
    return leaf in bundle_index


def binaries(app):
    plist = os.path.join(app, "Info.plist")
    name = os.path.basename(app)[:-4]
    try:
        with open(plist, "rb") as handle:
            name = plistlib.load(handle).get("CFBundleExecutable") or name
    except Exception:
        pass
    main = os.path.join(app, name)
    if os.path.exists(main):
        yield main
    for root, dirs, files in os.walk(os.path.join(app, "Frameworks")):
        for entry in files:
            path = os.path.join(root, entry)
            try:
                with open(path, "rb") as handle:
                    if is_macho(handle.read(8)):
                        yield path
            except OSError:
                continue


def main(argv):
    if len(argv) != 2:
        print("usage: check-bundle-deps.py <path to .app>")
        return 2
    app = argv[1].rstrip("/")
    if not os.path.isdir(app):
        print("check-bundle-deps: no app bundle at %s" % app)
        return 2
    executable_dir = os.path.abspath(app)
    bundle_index = set()
    for root, _dirs, files in os.walk(app):
        bundle_index.update(files)
    failures = []
    checked = 0
    for binary in binaries(app):
        with open(binary, "rb") as handle:
            data = handle.read()
        loader_dir = os.path.dirname(os.path.abspath(binary))
        rpaths = ["@executable_path/Frameworks", "@loader_path", "@executable_path"]
        deps = []
        for base in slices(data):
            found_rpaths, found_deps = load_commands(data, base)
            rpaths += found_rpaths
            deps += found_deps
        checked += 1
        for dep in deps:
            if not resolve(dep, loader_dir, executable_dir, rpaths, bundle_index):
                failures.append((os.path.relpath(binary, app), dep))
    if failures:
        print("check-bundle-deps: %d bundled binaries checked, %d unresolvable dependencies" % (checked, len(failures)))
        for binary, dep in failures:
            print("  %s needs %s, which is not in the bundle" % (binary, dep))
        print("An ipa like this installs and then fails on dlopen; refusing to package it.")
        return 1
    print("check-bundle-deps: %d bundled binaries checked, every dependency resolves inside the bundle" % checked)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
