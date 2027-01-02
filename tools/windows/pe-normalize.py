#!/usr/bin/env python3
"""Zero the link-time timestamps in a PE file so rebuilds are byte-identical.

    python3 tools/windows/pe-normalize.py game.exe

zig's MinGW driver has no --no-insert-timestamp, so the build writes the
COFF header, debug directory, resource directory and export directory
TimeDateStamps (and the CodeView GUID) as 0 here instead. Nothing else in the file changes.
"""
import struct, sys

def main(path):
    b = bytearray(open(path, "rb").read())
    pe = struct.unpack_from("<I", b, 0x3C)[0]
    assert b[pe:pe + 4] == b"PE\0\0", "not a PE file"
    coff = pe + 4
    nsec = struct.unpack_from("<H", b, coff + 2)[0]
    optsz = struct.unpack_from("<H", b, coff + 16)[0]
    opt = coff + 20
    assert struct.unpack_from("<H", b, opt)[0] == 0x20B, "PE32+ only"
    struct.pack_into("<I", b, coff + 4, 0)             # COFF TimeDateStamp
    struct.pack_into("<I", b, opt + 64, 0)             # CheckSum (unused for exes)
    ndirs = struct.unpack_from("<I", b, opt + 108)[0]
    dirs = opt + 112
    secs = opt + optsz
    sections = []
    for i in range(nsec):
        s = secs + 40 * i
        vsize, va, rsize, raw = struct.unpack_from("<IIII", b, s + 8)
        sections.append((va, max(vsize, rsize), raw))
    def off(rva):
        for va, size, raw in sections:
            if va <= rva < va + size:
                return raw + rva - va
        return None
    def dir_rva(i):
        if i >= ndirs: return 0, 0
        return struct.unpack_from("<II", b, dirs + 8 * i)
    n = 1
    rva, size = dir_rva(0)                             # export directory
    if rva and off(rva) is not None:
        struct.pack_into("<I", b, off(rva) + 4, 0); n += 1
    rva, size = dir_rva(2)                             # resource directory tree
    if rva and off(rva) is not None:
        base = off(rva)
        todo = [base]
        while todo:
            d = todo.pop()
            struct.pack_into("<I", b, d + 4, 0); n += 1
            named, ids = struct.unpack_from("<HH", b, d + 12)
            for k in range(named + ids):
                _, child = struct.unpack_from("<II", b, d + 16 + 8 * k)
                if child & 0x80000000:
                    todo.append(base + (child & 0x7FFFFFFF))
    rva, size = dir_rva(6)                             # debug directory
    if rva and off(rva) is not None:
        d = off(rva)
        for k in range(size // 28):
            e = d + 28 * k
            struct.pack_into("<I", b, e + 4, 0); n += 1
            kind, raw = struct.unpack_from("<I", b, e + 12)[0], struct.unpack_from("<I", b, e + 24)[0]
            # CodeView (RSDS) record: its GUID differs on every link
            if kind == 2 and raw and b[raw:raw + 4] == b"RSDS":
                b[raw + 4:raw + 20] = bytes(16); n += 1
    open(path, "wb").write(b)
    print(f"pe-normalize: {n} timestamps zeroed in {path}")

if __name__ == "__main__":
    main(sys.argv[1])
