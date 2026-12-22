package net.kdt.patchjna;

import java.io.ByteArrayOutputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;

// Rewrites the single System.load(String) call in a Simple Voice Chat native
// library loader (de.maxhenkel.<lib>.LibraryLoader, shaded from native-utils)
// into System.load(VoiceNativeRemap.remap(path)). Only the argument changes:
// the System.load instruction itself stays in the loader class, so the library
// is still registered to the game's classloader and its JNI methods link.
// Loading it from the agent instead would register it to the agent/bootstrap
// classloader and every native method would die with UnsatisfiedLinkError
// (verified locally with a child classloader).
//
// The rewrite inserts one 3-byte invokestatic before the System.load call and
// adjusts branch offsets, the exception table, line/local variable tables and
// the stack map in that one method. Anything unexpected (no System.load, more
// than one, a switch in the same method, type annotations carrying code
// offsets) leaves the class unmodified.
// Public because premain appends the agent jar to the bootstrap classloader:
// this class is then defined by bootstrap while PatchJNAAgent is defined by
// the system loader, and package-private access across loaders is illegal.
public final class VoiceNativeRedirect {
    private static final String HELPER = "net/kdt/patchjna/VoiceNativeRemap";
    private static final int INSERT = 3;

    private final byte[] cf;
    private int[] tag;
    private int[] off;
    private int cpCount;
    private int cpEnd;

    private VoiceNativeRedirect(byte[] cf) {
        this.cf = cf;
    }

    public static byte[] redirect(String className, byte[] classBytes) throws IOException {
        return new VoiceNativeRedirect(classBytes).run(className);
    }

    private int u1(int p) {
        return cf[p] & 0xFF;
    }

    private int u2(int p) {
        return ((cf[p] & 0xFF) << 8) | (cf[p + 1] & 0xFF);
    }

    private int u4(int p) {
        return ByteBuffer.wrap(cf).getInt(p);
    }

    private String utf8(int idx) throws IOException {
        if (idx <= 0 || idx >= tag.length || tag[idx] != 1) {
            throw new IOException("Bad Utf8 constant index " + idx);
        }
        return new String(cf, off[idx] + 2, u2(off[idx]), "UTF-8");
    }

    private byte[] run(String className) throws IOException {
        if (cf.length < 10 || u4(0) != 0xCAFEBABE) {
            throw new IOException("Not a class file");
        }
        cpCount = u2(8);
        tag = new int[cpCount];
        off = new int[cpCount];
        int p = 10;
        for (int i = 1; i < cpCount; i++) {
            tag[i] = u1(p);
            off[i] = p + 1;
            switch (tag[i]) {
                case 1: p += 3 + u2(p + 1); break;
                case 3: case 4: p += 5; break;
                case 5: case 6: p += 9; i++; break;
                case 7: case 8: case 16: case 19: case 20: p += 3; break;
                case 9: case 10: case 11: case 12: case 17: case 18: p += 5; break;
                case 15: p += 4; break;
                default: throw new IOException("Unknown constant pool tag " + tag[i]);
            }
        }
        cpEnd = p;

        int systemLoad = findSystemLoad();
        if (systemLoad < 0) {
            System.out.println("PatchJNAAgent: " + className + " has no System.load call, left unmodified");
            return null;
        }

        // Walk to the methods, remembering where the one Code attribute that
        // contains the System.load call starts.
        p += 6;
        p += 2 + u2(p) * 2;
        int fieldCount = u2(p);
        p += 2;
        for (int f = 0; f < fieldCount; f++) {
            p += 6;
            int attrCount = u2(p);
            p += 2;
            for (int a = 0; a < attrCount; a++) {
                p += 6 + u4(p + 2);
            }
        }

        int methodCount = u2(p);
        p += 2;
        int codeAttrPos = -1;
        int insertPc = -1;
        int loads = 0;
        for (int m = 0; m < methodCount; m++) {
            int attrCount = u2(p + 6);
            p += 8;
            for (int a = 0; a < attrCount; a++) {
                if ("Code".equals(utf8(u2(p)))) {
                    int codeStart = p + 14;
                    int codeLength = u4(p + 10);
                    int found = scanForLoads(codeStart, codeLength, systemLoad);
                    if (found == -2) {
                        loads += 2;
                    } else if (found >= 0) {
                        loads++;
                        codeAttrPos = p;
                        insertPc = found;
                    }
                }
                p += 6 + u4(p + 2);
            }
        }
        if (loads != 1) {
            System.out.println("PatchJNAAgent: " + className + " has " + loads
                + " System.load calls, left unmodified");
            return null;
        }

        int helperRef = cpCount + 5;
        byte[] newCodeAttr = rewriteCodeAttribute(codeAttrPos, insertPc, helperRef);
        if (newCodeAttr == null) {
            System.out.println("PatchJNAAgent: " + className
                + " System.load method is not safe to rewrite, left unmodified");
            return null;
        }

        ByteArrayOutputStream bytes = new ByteArrayOutputStream(cf.length + 128);
        DataOutputStream out = new DataOutputStream(bytes);
        out.write(cf, 0, 8);
        out.writeShort(cpCount + 6);
        out.write(cf, 10, cpEnd - 10);
        writeUtf8(out, HELPER);
        out.writeByte(7);
        out.writeShort(cpCount);
        writeUtf8(out, "remap");
        writeUtf8(out, "(Ljava/lang/String;)Ljava/lang/String;");
        out.writeByte(12);
        out.writeShort(cpCount + 2);
        out.writeShort(cpCount + 3);
        out.writeByte(10);
        out.writeShort(cpCount + 1);
        out.writeShort(cpCount + 4);
        out.write(cf, cpEnd, codeAttrPos - cpEnd);
        out.write(newCodeAttr);
        int afterCodeAttr = codeAttrPos + 6 + u4(codeAttrPos + 2);
        out.write(cf, afterCodeAttr, cf.length - afterCodeAttr);
        out.flush();
        System.out.println("PatchJNAAgent: " + className
            + " System.load now goes through VoiceNativeRemap");
        return bytes.toByteArray();
    }

    private static void writeUtf8(DataOutputStream out, String value) throws IOException {
        byte[] data = value.getBytes("UTF-8");
        out.writeByte(1);
        out.writeShort(data.length);
        out.write(data);
    }

    private int findSystemLoad() throws IOException {
        for (int i = 1; i < cpCount; i++) {
            if (tag[i] != 10) {
                continue;
            }
            int classIdx = u2(off[i]);
            if (tag[classIdx] != 7 || !"java/lang/System".equals(utf8(u2(off[classIdx])))) {
                continue;
            }
            int nameAndType = u2(off[i] + 2);
            if ("load".equals(utf8(u2(off[nameAndType])))
                && "(Ljava/lang/String;)V".equals(utf8(u2(off[nameAndType] + 2)))) {
                return i;
            }
        }
        return -1;
    }

    // Returns the pc of the System.load invokestatic, or -1. A second load in
    // the same method is reported as another hit by the caller counting
    // methods, so also encode that: return -2 when this method loads twice.
    private int scanForLoads(int codeStart, int codeLength, int systemLoad) {
        int found = -1;
        int pc = 0;
        while (pc < codeLength) {
            int op = u1(codeStart + pc);
            if (op == 0xB8 && u2(codeStart + pc + 1) == systemLoad) {
                if (found >= 0) {
                    return -2;
                }
                found = pc;
            }
            pc += instructionLength(op, codeStart + pc, pc);
        }
        return found;
    }

    private byte[] rewriteCodeAttribute(int attrPos, int insertPc, int helperRef) throws IOException {
        int attrLength = u4(attrPos + 2);
        int maxStack = u2(attrPos + 6);
        int maxLocals = u2(attrPos + 8);
        int codeLength = u4(attrPos + 10);
        int codeStart = attrPos + 14;
        int exceptionPos = codeStart + codeLength;
        int exceptionCount = u2(exceptionPos);
        int attrsPos = exceptionPos + 2 + exceptionCount * 8;
        int attrCount = u2(attrsPos);

        // New code: original bytes with the remap call inserted and branch
        // offsets that cross the insertion point adjusted.
        byte[] code = new byte[codeLength + INSERT];
        System.arraycopy(cf, codeStart, code, 0, insertPc);
        code[insertPc] = (byte) 0xB8;
        code[insertPc + 1] = (byte) (helperRef >> 8);
        code[insertPc + 2] = (byte) helperRef;
        System.arraycopy(cf, codeStart + insertPc, code, insertPc + INSERT, codeLength - insertPc);
        int pc = 0;
        while (pc < codeLength) {
            int op = u1(codeStart + pc);
            if (op == 0xAA || op == 0xAB) {
                // Switch padding is alignment based; shifting it would need
                // the whole instruction rebuilt. LibraryLoader.load has no
                // switch, so bail out rather than guess.
                return null;
            }
            if ((op >= 0x99 && op <= 0xA8) || op == 0xC6 || op == 0xC7) {
                int offset = (short) u2(codeStart + pc + 1);
                int adjusted = adjustBranch(pc, pc + offset, insertPc);
                int at = pc >= insertPc ? pc + INSERT : pc;
                code[at + 1] = (byte) (adjusted >> 8);
                code[at + 2] = (byte) adjusted;
            } else if (op == 0xC8 || op == 0xC9) {
                int offset = u4(codeStart + pc + 1);
                int adjusted = adjustBranch(pc, pc + offset, insertPc);
                int at = pc >= insertPc ? pc + INSERT : pc;
                code[at + 1] = (byte) (adjusted >> 24);
                code[at + 2] = (byte) (adjusted >> 16);
                code[at + 3] = (byte) (adjusted >> 8);
                code[at + 4] = (byte) adjusted;
            }
            pc += instructionLength(op, codeStart + pc, pc);
        }

        ByteArrayOutputStream bytes = new ByteArrayOutputStream(attrLength + INSERT + 6);
        DataOutputStream out = new DataOutputStream(bytes);
        out.writeShort(u2(attrPos));
        out.writeInt(attrLength + INSERT);
        out.writeShort(maxStack);
        out.writeShort(maxLocals);
        out.writeInt(code.length);
        out.write(code);
        out.writeShort(exceptionCount);
        for (int e = 0; e < exceptionCount; e++) {
            int at = exceptionPos + 2 + e * 8;
            out.writeShort(shift(u2(at), insertPc));
            out.writeShort(shift(u2(at + 2), insertPc));
            out.writeShort(shift(u2(at + 4), insertPc));
            out.writeShort(u2(at + 6));
        }
        out.writeShort(attrCount);
        int q = attrsPos + 2;
        for (int a = 0; a < attrCount; a++) {
            String name = utf8(u2(q));
            int length = u4(q + 2);
            if ("LineNumberTable".equals(name)) {
                out.writeShort(u2(q));
                out.writeInt(length);
                int count = u2(q + 6);
                out.writeShort(count);
                for (int i = 0; i < count; i++) {
                    int at = q + 8 + i * 4;
                    out.writeShort(shift(u2(at), insertPc));
                    out.writeShort(u2(at + 2));
                }
            } else if ("LocalVariableTable".equals(name) || "LocalVariableTypeTable".equals(name)) {
                out.writeShort(u2(q));
                out.writeInt(length);
                int count = u2(q + 6);
                out.writeShort(count);
                for (int i = 0; i < count; i++) {
                    int at = q + 8 + i * 10;
                    int start = u2(at);
                    int span = u2(at + 2);
                    if (start > insertPc) {
                        start += INSERT;
                    } else if (start <= insertPc && insertPc < start + span) {
                        span += INSERT;
                    }
                    out.writeShort(start);
                    out.writeShort(span);
                    out.write(cf, at + 4, 6);
                }
            } else if ("StackMapTable".equals(name)) {
                byte[] table = rewriteStackMap(q + 6, length, insertPc);
                if (table == null) {
                    return null;
                }
                out.writeShort(u2(q));
                out.writeInt(table.length);
                out.write(table);
            } else if (name.startsWith("Runtime") && name.contains("TypeAnnotations")) {
                // Type annotations carry code offsets we do not adjust.
                return null;
            } else {
                out.write(cf, q, 6 + length);
            }
            q += 6 + length;
        }
        out.flush();
        byte[] result = bytes.toByteArray();
        // The stack map can grow by two bytes when a frame moves to its
        // extended form, so the attribute length is whatever was written.
        int actualLength = result.length - 6;
        result[2] = (byte) (actualLength >> 24);
        result[3] = (byte) (actualLength >> 16);
        result[4] = (byte) (actualLength >> 8);
        result[5] = (byte) actualLength;
        return result;
    }

    private static int shift(int pc, int insertPc) {
        return pc > insertPc ? pc + INSERT : pc;
    }

    private static int adjustBranch(int pc, int target, int insertPc) {
        int newPc = pc >= insertPc ? pc + INSERT : pc;
        // A branch to the System.load instruction itself must land on the
        // inserted remap call, so target == insertPc stays put.
        int newTarget = target > insertPc ? target + INSERT : target;
        return newTarget - newPc;
    }

    // Adds INSERT to the offset of the first frame past the insertion point.
    // Frames are parsed and re-encoded so a delta that no longer fits in the
    // frame_type byte can move to the extended form.
    private byte[] rewriteStackMap(int start, int length, int insertPc) throws IOException {
        int count = u2(start);
        int p = start + 2;
        int end = start + length;
        int absolute = -1;
        boolean adjusted = false;
        ByteArrayOutputStream bytes = new ByteArrayOutputStream(length + 8);
        DataOutputStream out = new DataOutputStream(bytes);
        out.writeShort(count);
        for (int f = 0; f < count; f++) {
            int frameType = u1(p);
            int delta;
            int headerLength;
            if (frameType <= 63) {
                delta = frameType;
                headerLength = 1;
            } else if (frameType <= 127) {
                delta = frameType - 64;
                headerLength = 1;
            } else if (frameType == 247 || (frameType >= 248 && frameType <= 255)) {
                delta = u2(p + 1);
                headerLength = 3;
            } else {
                return null;
            }
            absolute = f == 0 ? delta : absolute + delta + 1;
            int bodyStart = p + headerLength;
            int bodyEnd = frameBodyEnd(frameType, bodyStart, end);
            if (bodyEnd < 0) {
                return null;
            }
            if (!adjusted && absolute > insertPc) {
                delta += INSERT;
                adjusted = true;
            }
            if (frameType <= 63 && delta <= 63) {
                out.writeByte(delta);
            } else if (frameType >= 64 && frameType <= 127 && delta <= 63) {
                out.writeByte(64 + delta);
            } else if (frameType <= 63) {
                out.writeByte(251);
                out.writeShort(delta);
            } else if (frameType >= 64 && frameType <= 127) {
                out.writeByte(247);
                out.writeShort(delta);
            } else {
                out.writeByte(frameType);
                out.writeShort(delta);
            }
            out.write(cf, bodyStart, bodyEnd - bodyStart);
            p = bodyEnd;
        }
        if (p != end) {
            return null;
        }
        out.flush();
        return bytes.toByteArray();
    }

    private int frameBodyEnd(int frameType, int p, int end) {
        if (frameType <= 63 || frameType == 251) {
            return p;
        }
        if (frameType <= 127 || frameType == 247) {
            return verificationTypeEnd(p, end);
        }
        if (frameType >= 248 && frameType <= 250) {
            return p;
        }
        if (frameType >= 252 && frameType <= 254) {
            int locals = frameType - 251;
            for (int i = 0; i < locals; i++) {
                p = verificationTypeEnd(p, end);
                if (p < 0) {
                    return -1;
                }
            }
            return p;
        }
        if (frameType == 255) {
            if (p + 2 > end) {
                return -1;
            }
            int locals = u2(p);
            p += 2;
            for (int i = 0; i < locals; i++) {
                p = verificationTypeEnd(p, end);
                if (p < 0) {
                    return -1;
                }
            }
            if (p + 2 > end) {
                return -1;
            }
            int stack = u2(p);
            p += 2;
            for (int i = 0; i < stack; i++) {
                p = verificationTypeEnd(p, end);
                if (p < 0) {
                    return -1;
                }
            }
            return p;
        }
        return -1;
    }

    private int verificationTypeEnd(int p, int end) {
        if (p >= end) {
            return -1;
        }
        int tagByte = u1(p);
        if (tagByte == 7 || tagByte == 8) {
            return p + 3 <= end ? p + 3 : -1;
        }
        return p + 1;
    }

    private int instructionLength(int op, int at, int pc) {
        if (op == 0xAA || op == 0xAB) {
            int base = at + 1 + ((4 - ((pc + 1) % 4)) % 4);
            if (op == 0xAA) {
                return base + 12 + 4 * (u4(base + 8) - u4(base + 4) + 1) - at;
            }
            return base + 8 + 8 * u4(base + 4) - at;
        }
        if (op == 0xC4) {
            return u1(at + 1) == 0x84 ? 6 : 4;
        }
        if (op == 0x10 || op == 0x12 || (op >= 0x15 && op <= 0x19) || (op >= 0x36 && op <= 0x3A)
            || op == 0xA9 || op == 0xBC) return 2;
        if (op == 0x11 || op == 0x13 || op == 0x14 || op == 0x84
            || (op >= 0x99 && op <= 0xA8) || (op >= 0xB2 && op <= 0xB8)
            || op == 0xBB || op == 0xBD || op == 0xC0 || op == 0xC1
            || op == 0xC6 || op == 0xC7) return 3;
        if (op == 0xC5) return 4;
        if (op == 0xB9 || op == 0xBA || op == 0xC8 || op == 0xC9) return 5;
        return 1;
    }
}
