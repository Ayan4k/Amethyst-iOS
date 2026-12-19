#!/usr/bin/env python3
"""Enable Metal hazard tracking in the packaged Metallum texture allocators.

Sky and clouds are rendered into textures and sampled by later encoders.
Both Swift bridges explicitly opt these textures out of Metal's automatic
dependency tracking. Change the argument of setHazardTrackingMode: in
metallum_create_texture_2d before the normal framework signing step.
Only the pinned arm64 builds are supported. Leave cached originals alone.
"""

import hashlib
from pathlib import Path
import sys


# File offset of mov w2, #1 immediately before the setter, and upstream hash.
BRIDGES = {
    "libmetallum.dylib": (
        0xA620, "5dc963e4dfbab4a36fc81dbeda3231ac010d92a3286f34c438411ab2886ee6c2"
    ),
    "libmetallum_iris.dylib": (
        0xA39C, "a0862434c4f0a62efc5eb382557f7dd0c75ac50b1036a2af7ff1a1a171270fdf"
    ),
}
UNTRACKED = bytes.fromhex("22008052")
TRACKED = bytes.fromhex("42008052")  # mov w2, #2 (MTLHazardTrackingModeTracked)


def tracked_image(data, offset, digest):
    if data[offset:offset + 4] not in (UNTRACKED, TRACKED):
        raise ValueError("unexpected tracking instruction")
    original = data[:offset] + UNTRACKED + data[offset + 4:]
    if hashlib.sha256(original).hexdigest() != digest:
        raise ValueError("unknown Metallum build, review the texture allocator")
    return data[:offset] + TRACKED + data[offset + 4:]


def main(directory):
    images = {}
    for name, args in BRIDGES.items():
        path = directory / name
        try:
            images[path] = tracked_image(path.read_bytes(), *args)
        except ValueError as error:
            raise SystemExit(f"{name}: {error}") from error
    for path, image in images.items():
        path.write_bytes(image)
        print(f"[Amethyst] {path.name}: enabled Metal texture hazard tracking")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
