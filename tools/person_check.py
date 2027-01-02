#!/usr/bin/env python3
"""Checks that a rigged person (.glb) fits what the engine draws.

    python3 tools/person_check.py FILE.glb... [--rig makehuman|any]

- at most 128 joints a skin (GL3D_PBR_MAX_JOINTS; the rest would be cut off);
- at most 4 weights a vertex: no WEIGHTS_1 set (the loader reads only the
  first), and the four add up to 1;
- real size, 1.4 to 2.2 m tall, with the feet at the origin's height;
- textures inside the file, 4096 pixels at most;
- --rig makehuman (the default): every bone R3D_RETARGET_MIXAMO_MAKEHUMAN
  (src/core/retarget3d.odin) drives is there, so Mixamo clips fit.

One line a file; exit 1 if any fails. Standard library only.
"""
import array
import json
import os
import re
import struct
import sys

MAX_JOINTS = 128
COMP = {5121: ("B", 255.0), 5123: ("H", 65535.0), 5126: ("f", 1.0)}
RETARGET = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src", "core", "retarget3d.odin")


def bones():
    """The target bones of the engine's own table, so the two cannot drift apart."""
    text = open(RETARGET, encoding="utf-8").read()
    table = text.split("R3D_RETARGET_MIXAMO_MAKEHUMAN := ", 1)[1].split("\n}\n", 1)[0]
    return [dst for _, dst in re.findall(r'\{"(\w+)", "(\w+)"\}', table)]


def load(path):
    data = open(path, "rb").read()
    if data[:4] != b"glTF":
        raise ValueError("not a .glb")
    n = struct.unpack_from("<I", data, 12)[0]
    return json.loads(data[20:20 + n]), data[28 + n:]


def floats(doc, blob, index):
    """A float (or normalised integer) accessor as a flat list."""
    a = doc["accessors"][index]
    v = doc["bufferViews"][a["bufferView"]]
    width = {"VEC3": 3, "VEC4": 4}[a["type"]]
    code, full = COMP[a["componentType"]]
    size = struct.calcsize(code)
    start = v.get("byteOffset", 0) + a.get("byteOffset", 0)
    stride = v.get("byteStride", 0) or width * size
    out = array.array("f")
    for i in range(a["count"]):
        out.extend(x / full for x in struct.unpack_from("<%d%s" % (width, code), blob, start + i * stride))
    return out


def image_size(b):
    """Pixels of a PNG or JPEG, (0, 0) for anything else."""
    if b[:8] == b"\x89PNG\r\n\x1a\n":
        return struct.unpack_from(">II", b, 16)
    i = 2
    while b[:2] == b"\xff\xd8" and i + 9 < len(b):
        if b[i] != 0xFF:
            break
        if 0xC0 <= b[i + 1] <= 0xCF and b[i + 1] not in (0xC4, 0xC8, 0xCC):
            h, w = struct.unpack_from(">HH", b, i + 5)
            return w, h
        i += 2 + struct.unpack_from(">H", b, i + 2)[0]
    return 0, 0


def check(path, rig):
    doc, blob = load(path)
    bad = []
    nodes = doc.get("nodes", [])
    skins = doc.get("skins", [])
    joints = max((len(s["joints"]) for s in skins), default=0)
    if not skins:
        bad.append("no skin")
    if joints > MAX_JOINTS:
        bad.append("%d joints, at most %d" % (joints, MAX_JOINTS))
    if rig == "makehuman":
        names = {nodes[j].get("name") for s in skins for j in s["joints"]}
        missing = [b for b in bones() if b not in names]
        if missing:
            bad.append("bones missing: " + " ".join(missing[:6]) + (" and %d more" % (len(missing) - 6) if len(missing) > 6 else ""))
    lo, hi, tris, weights = 1e9, -1e9, 0, 0
    for node in nodes:
        if "mesh" not in node or "skin" not in node:
            continue
        for p in doc["meshes"][node["mesh"]]["primitives"]:
            at = p["attributes"]
            pos = doc["accessors"][at["POSITION"]]
            lo, hi = min(lo, pos["min"][1]), max(hi, pos["max"][1])
            tris += doc["accessors"][p["indices"]]["count"] // 3 if "indices" in p else pos["count"] // 3
            if "WEIGHTS_1" in at:
                bad.append("more than 4 weights a vertex (WEIGHTS_1)")
            if "WEIGHTS_0" not in at:
                bad.append("a skinned mesh without weights")
                continue
            w = floats(doc, blob, at["WEIGHTS_0"])
            sums = [sum(w[i:i + 4]) for i in range(0, len(w), 4)]
            weights = max(weights, max(sum(1 for x in w[i:i + 4] if x > 0) for i in range(0, len(w), 4)))
            off = sum(1 for s in sums if abs(s - 1) > 0.02)
            if off:
                bad.append("%d vertices whose weights do not add up to 1" % off)
    height = hi - lo if hi > lo else 0.0
    if not 1.4 <= height <= 2.2:
        bad.append("%.2f m tall" % height)
    elif abs(lo) > 0.03:
        bad.append("feet at %.2f m, not 0" % lo)
    largest = 0
    for im in doc.get("images", []):
        if "bufferView" not in im:
            bad.append("texture outside the file: " + im.get("uri", "?")[:40])
            continue
        v = doc["bufferViews"][im["bufferView"]]
        o = v.get("byteOffset", 0)
        largest = max(largest, *image_size(blob[o:o + v["byteLength"]]))
    if largest > 4096:
        bad.append("a %d pixel texture" % largest)
    print("PERSON %s joints=%d weights=%d tris=%d height=%.2f images=%d largest=%d %s" % (
        os.path.basename(path), joints, weights, tris, height, len(doc.get("images", [])), largest,
        "OK" if not bad else "FAIL: " + "; ".join(dict.fromkeys(bad))))
    return not bad


def main():
    args, rig = sys.argv[1:], "makehuman"
    if "--rig" in args:
        i = args.index("--rig")
        rig = args[i + 1] if i + 1 < len(args) else ""
        del args[i:i + 2]
    if not args or rig not in ("makehuman", "any"):
        sys.exit(__doc__)
    ok = True
    for path in args:
        try:
            ok = check(path, rig) and ok
        except (OSError, ValueError, KeyError, struct.error) as e:
            print("PERSON %s FAIL: %s" % (os.path.basename(path), e))
            ok = False
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
