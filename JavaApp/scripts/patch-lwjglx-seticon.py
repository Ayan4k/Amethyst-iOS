#!/usr/bin/env python3
"""Make org.lwjgl.opengl.Display.setIcon a no-op in the lwjglx layer.

Pre-1.6 Minecraft loads window icons from assets/icons and hands
Display.setIcon heap ByteBuffers. The lwjglx implementation wraps them
in a GLFWImage.Buffer, which requires direct buffers, so it throws
NullPointerException on every old-version launch (caught inside
setIcon, but printed as a full stack trace, and the stored icon buffer
is left unset). There is no window/taskbar icon to set on iOS, so the
whole step is skipped: setIcon returns 0 immediately.

Only the Code attribute of setIcon([Ljava/nio/ByteBuffer;)I is
replaced; every other byte of the class is preserved. Fails loudly
if the method is not found, so an lwjglx update cannot silently
ship the unpatched class.
"""

import struct
import sys


def read_utf8(data, pos):
    length = struct.unpack_from(">H", data, pos)[0]
    return data[pos + 2 : pos + 2 + length].decode("utf-8")


def patch(path):
    with open(path, "rb") as f:
        data = bytearray(f.read())
    if data[:4] != b"\xca\xfe\xba\xbe":
        raise SystemExit(f"{path}: not a class file")

    pos = 8
    cp_count = struct.unpack_from(">H", data, pos)[0]
    pos += 2
    utf8 = {}
    i = 1
    while i < cp_count:
        tag = data[pos]
        pos += 1
        if tag == 1:  # Utf8
            utf8[i] = read_utf8(data, pos)
            pos += 2 + struct.unpack_from(">H", data, pos)[0]
        elif tag in (7, 8, 16, 19, 20):
            pos += 2
        elif tag in (9, 10, 11, 12, 17, 18):
            pos += 4
        elif tag in (3, 4):
            pos += 4
        elif tag in (5, 6):
            pos += 8
            i += 1
        elif tag == 15:
            pos += 3
        else:
            raise SystemExit(f"{path}: unknown constant pool tag {tag}")
        i += 1

    pos += 6  # access_flags, this_class, super_class
    interfaces = struct.unpack_from(">H", data, pos)[0]
    pos += 2 + 2 * interfaces

    def skip_members(pos):
        count = struct.unpack_from(">H", data, pos)[0]
        pos += 2
        members = []
        for _ in range(count):
            start = pos
            access, name, desc, attr_count = struct.unpack_from(">HHHH", data, pos)
            pos += 8
            attrs = []
            for _ in range(attr_count):
                attr_name = struct.unpack_from(">H", data, pos)[0]
                attr_len = struct.unpack_from(">I", data, pos + 2)[0]
                attrs.append((utf8.get(attr_name), pos, 6 + attr_len))
                pos += 6 + attr_len
            members.append((utf8.get(name), utf8.get(desc), attrs, start, pos))
        return members, pos

    _, pos = skip_members(pos)  # fields
    methods, pos = skip_members(pos)

    for name, desc, attrs, _, _ in methods:
        if name != "setIcon" or desc != "([Ljava/nio/ByteBuffer;)I":
            continue
        for attr_name, attr_pos, attr_size in attrs:
            if attr_name != "Code":
                continue
            code_start = attr_pos + 6
            code_len = struct.unpack_from(">I", data, code_start + 4)[0]
            code = bytes(data[code_start + 8 : code_start + 8 + code_len])
            if code == b"\x03\xac":  # iconst_0, ireturn
                print(f"{path}: Display.setIcon already patched")
                return
            # max_stack=1, max_locals=1, code=iconst_0/ireturn,
            # no exception table, no nested attributes.
            new_code = struct.pack(">HHI", 1, 1, 2) + b"\x03\xac" + struct.pack(">HH", 0, 0)
            new_attr = data[attr_pos : attr_pos + 2] + struct.pack(">I", len(new_code)) + new_code
            data[attr_pos : attr_pos + attr_size] = new_attr
            with open(path, "wb") as f:
                f.write(data)
            print(f"{path}: Display.setIcon patched to a no-op")
            return
        raise SystemExit(f"{path}: setIcon has no Code attribute")
    raise SystemExit(f"{path}: setIcon([Ljava/nio/ByteBuffer;)I not found")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: patch-lwjglx-seticon.py <Display.class>")
    patch(sys.argv[1])
