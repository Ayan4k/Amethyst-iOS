#!/usr/bin/env python3
"""Validate a cached build artifact before a Makefile guard trusts it.

usage: check-cached-artifact.py <file> [<file> ...]

The dependency cache is saved by actions/cache even when a build is
cancelled mid-download or mid-compile, so a restored file can exist yet be
truncated. A guard that only tests existence then skips the rebuild and the
build dies later with no clear error. This checks that each file is a
complete arm64 Mach-O (header and load commands fit inside the file) or a
readable zip/jar, and exits nonzero otherwise so the guard rebuilds it.
"""

import struct
import sys
import zipfile

MH_MAGIC_64 = 0xFEEDFACF
CPU_TYPE_ARM64 = 0x0100000C


def is_valid_macho(data):
    if len(data) < 32:
        return False
    magic, cputype, _subtype, _filetype, ncmds, sizeofcmds = struct.unpack_from(
        "<IIIIII", data, 0
    )
    if magic != MH_MAGIC_64 or cputype != CPU_TYPE_ARM64:
        return False
    # A truncated download/compile leaves the load commands running past EOF.
    return 32 + sizeofcmds <= len(data) and ncmds > 0


def is_valid(path):
    try:
        with open(path, "rb") as handle:
            data = handle.read()
    except OSError:
        return False
    if len(data) < 4096:
        return False
    if path.endswith((".jar", ".zip")):
        try:
            with zipfile.ZipFile(path) as archive:
                return archive.testzip() is None and len(archive.namelist()) > 0
        except zipfile.BadZipFile:
            return False
    return is_valid_macho(data)


def main(argv):
    if len(argv) < 2:
        print("usage: check-cached-artifact.py <file> [<file> ...]")
        return 2
    bad = [path for path in argv[1:] if not is_valid(path)]
    for path in bad:
        print("[Amethyst] cached artifact invalid, will rebuild: %s" % path)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
