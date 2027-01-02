#!/usr/bin/env python3
"""glb_scrub.py FILE.glb WORDS.txt: break chance byte matches of listed words inside a GLB's index buffers.

Binary buffers can spell short words by chance (u16 index pairs are two ASCII letters each). For every
case-insensitive match of a word (one per line in WORDS.txt, e.g. the VE_SCAN_WORDS list) that falls inside a
triangle index accessor, the indices of that triangle and its neighbours are rotated cyclically (same triangles,
same winding) until no word matches there. The mesh is unchanged. Matches anywhere else are reported and left alone (exit status 1).
"""
import itertools
import json
import re
import struct
import sys


def main(path, words_path):
    words = [w.strip() for w in open(words_path, encoding="utf-8") if w.strip()]
    pat = re.compile(b"(?i)" + b"|".join(re.escape(w.encode()) for w in words))
    d = bytearray(open(path, "rb").read())
    jl = struct.unpack("<I", d[12:16])[0]
    js = json.loads(d[20:20 + jl])
    b0 = 20 + jl + 8
    index_accs = {p["indices"] for m in js["meshes"] for p in m["primitives"] if "indices" in p}
    def locate(o):
        for ai in index_accs:
            a = js["accessors"][ai]
            bv = js["bufferViews"][a["bufferView"]]
            size = {5121: 1, 5123: 2, 5125: 4}[a["componentType"]]
            start = b0 + bv.get("byteOffset", 0) + a.get("byteOffset", 0)
            if start <= o < start + a["count"] * size:
                return start, size, a["count"] // 3
        return None

    fixed, left = 0, []
    for m in list(pat.finditer(d)):
        o = m.start()
        if not pat.match(d, o):  # already cleared by an earlier rotation
            continue
        hit = locate(o)
        if hit is None:
            left.append(o)
            continue
        start, size, count = hit
        tri = (o - start) // (3 * size)
        tris = [t for t in (tri - 1, tri, tri + 1) if 0 <= t < count]

        def rotated(buf, t, rot):
            t0 = start + t * 3 * size
            idx = [int.from_bytes(buf[t0 + k * size:t0 + (k + 1) * size], "little") for k in range(3)]
            r = idx[rot:] + idx[:rot]
            for k in range(3):
                buf[t0 + k * size:t0 + (k + 1) * size] = r[k].to_bytes(size, "little")

        lo = max(start + tris[0] * 3 * size - 16, 0)
        hi = start + (tris[-1] + 1) * 3 * size + 16
        done = False
        for combo in itertools.product(range(3), repeat=len(tris)):
            if not any(combo):
                continue
            trial = bytearray(d)
            for t, rot in zip(tris, combo):
                rotated(trial, t, rot)
            if not pat.search(bytes(trial[lo:hi])):
                d = trial
                fixed += 1
                print(f"glb_scrub: triangles {tris} rotated by {list(combo)}")
                done = True
                break
        if not done:
            left.append(o)
    for o in left:
        print(f"glb_scrub: match at byte {o} left (not in an index buffer, or no rotation clears it)")
    open(path, "wb").write(bytes(d))
    print(f"glb_scrub: {fixed} triangle(s) rotated, {len(left)} match(es) left")
    return 1 if left else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2]))
