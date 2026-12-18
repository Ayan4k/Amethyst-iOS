#!/usr/bin/env python3
"""Generate the alternate app icons by recolouring the existing icon.

The alternate icons (Amethyst Purple / Midnight / Christmas) are recolours
of AppIcon-Light, so the crystal keeps its shape and shading -- only the
palette changes. They are generated at build time (Makefile `assets`
target, before actool) instead of being committed as binaries: actool then
compiles every .appiconset in Assets.xcassets into Assets.car plus the
loose AppIcon-<name>60x60@2x / 76x76@2x~ipad PNGs that Info.plist's
CFBundleAlternateIcons entries point at, and the payload step copies
Natives/resources into the .app as before.

Pure standard library (zlib/struct/colorsys): the CI runners' python3 has
no PIL, and this must run anywhere `make assets` runs. Handles 8/16-bit
RGB/RGBA non-interlaced PNGs, which covers the committed source icon.
"""

import colorsys
import os
import struct
import sys
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ASSETS = os.path.join(ROOT, "Natives", "Assets.xcassets")
SOURCE = os.path.join(ASSETS, "AppIcon-Light.appiconset", "1024x1024.png")


def read_png(path):
    """Return (width, height, rows) with rows as lists of (r, g, b) 0-255."""
    data = open(path, "rb").read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("%s is not a PNG" % path)
    pos = 8
    idat = b""
    width = height = depth = colour = None
    while pos < len(data):
        length, kind = struct.unpack(">I4s", data[pos:pos + 8])
        chunk = data[pos + 8:pos + 8 + length]
        if kind == b"IHDR":
            width, height, depth, colour, _comp, _filt, interlace = \
                struct.unpack(">IIBBBBB", chunk)
            if interlace:
                raise ValueError("interlaced PNGs are not supported")
            if depth not in (8, 16) or colour not in (2, 6):
                raise ValueError("unsupported PNG depth=%d colour=%d" % (depth, colour))
        elif kind == b"IDAT":
            idat += chunk
        elif kind == b"IEND":
            break
        pos += 12 + length

    channels = 4 if colour == 6 else 3
    bytes_per_channel = depth // 8
    bpp = channels * bytes_per_channel  # bytes per pixel, for filtering
    stride = width * bpp
    raw = zlib.decompress(idat)

    rows = []
    prev = bytearray(stride)
    offset = 0
    for _y in range(height):
        filt = raw[offset]
        line = bytearray(raw[offset + 1:offset + 1 + stride])
        offset += 1 + stride
        if filt == 1:  # Sub
            for i in range(bpp, stride):
                line[i] = (line[i] + line[i - bpp]) & 0xFF
        elif filt == 2:  # Up
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xFF
        elif filt == 3:  # Average
            for i in range(stride):
                left = line[i - bpp] if i >= bpp else 0
                line[i] = (line[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif filt == 4:  # Paeth
            for i in range(stride):
                a = line[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pred = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[i] = (line[i] + pred) & 0xFF
        elif filt != 0:
            raise ValueError("unknown PNG filter %d" % filt)
        prev = line
        # Keep only the high byte of 16-bit channels; drop alpha (app
        # icons must be opaque anyway).
        row = []
        step = bpp
        base = 0 if depth == 8 else 0  # high byte comes first (big-endian)
        for x in range(width):
            i = x * step + base
            if depth == 8:
                row.append((line[i], line[i + 1], line[i + 2]))
            else:
                row.append((line[i], line[i + 2], line[i + 4]))
        rows.append(row)
    return width, height, rows


def write_png(path, width, height, rows):
    """Write an 8-bit RGB PNG. Filter 0 rows; zlib does the work."""
    raw = bytearray()
    for row in rows:
        raw.append(0)
        for r, g, b in row:
            raw += bytes((r, g, b))

    def chunk(kind, payload):
        return (struct.pack(">I", len(payload)) + kind + payload +
                struct.pack(">I", zlib.crc32(kind + payload) & 0xFFFFFFFF))

    png = (b"\x89PNG\r\n\x1a\n" +
           chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) +
           chunk(b"IDAT", zlib.compress(bytes(raw), 6)) +
           chunk(b"IEND", b""))
    with open(path, "wb") as fh:
        fh.write(png)


def clamp01(v):
    return 0.0 if v < 0.0 else (1.0 if v > 1.0 else v)


def recolour(rows, background_hsv, crystal):
    """Recolour one icon.

    The source icon is a saturated purple crystal on a pale, low-saturation
    background. Pixels are split by saturation: background pixels take the
    variant's background colour (keeping a hint of the original shading),
    crystal pixels go through the variant's `crystal(h, s, v)` transform.
    The blend band between the two keeps edges free of halos.
    """
    bg_h, bg_s, bg_v = background_hsv
    out = []
    for row in rows:
        new_row = []
        for r, g, b in row:
            h, s, v = colorsys.rgb_to_hsv(r / 255.0, g / 255.0, b / 255.0)
            # 0 = background, 1 = crystal.
            t = clamp01((s - 0.16) / 0.22)
            ch, cs, cv = crystal(h, s, v)
            # Blend in RGB, not HSV: hue is circular, and lerping it
            # (green background to red crystal) crosses purple halfway.
            br, bgc, bb2 = colorsys.hsv_to_rgb(
                bg_h, bg_s, clamp01(bg_v * (0.82 + 0.30 * v)))
            cr, cg, cb = colorsys.hsv_to_rgb(ch % 1.0, clamp01(cs), clamp01(cv))
            rr = br + (cr - br) * t
            gg = bgc + (cg - bgc) * t
            bb = bb2 + (cb - bb2) * t
            new_row.append((int(rr * 255 + 0.5), int(gg * 255 + 0.5),
                            int(bb * 255 + 0.5)))
        out.append(new_row)
    return out


# Variant palettes. Hues are fractions of a turn: purple ~0.79, navy
# ~0.64, green ~0.38, red ~0.98.
VARIANTS = {
    # Deep purple background, crystal stays amethyst but richer.
    "AppIcon-Amethyst": (
        (0.78, 0.72, 0.34),
        lambda h, s, v: (0.79, clamp01(s * 1.25 + 0.08), clamp01(v * 1.02)),
    ),
    # Near-black navy background, crystal cools to blue-silver.
    "AppIcon-Midnight": (
        (0.64, 0.65, 0.13),
        lambda h, s, v: (0.63, clamp01(s * 0.55), clamp01(v * 0.92)),
    ),
    # Deep green background, crystal turns festive red.
    "AppIcon-Christmas": (
        (0.38, 0.70, 0.26),
        lambda h, s, v: (0.98, clamp01(s * 1.15 + 0.05), clamp01(v * 0.98)),
    ),
}


def main():
    width, height, rows = read_png(SOURCE)
    for name, (background, crystal) in VARIANTS.items():
        dest_dir = os.path.join(ASSETS, name + ".appiconset")
        os.makedirs(dest_dir, exist_ok=True)
        dest = os.path.join(dest_dir, name + "_1024x1024.png")
        write_png(dest, width, height, recolour(rows, background, crystal))
        print("[alt-icons] wrote %s" % os.path.relpath(dest, ROOT))
    return 0


if __name__ == "__main__":
    sys.exit(main())
