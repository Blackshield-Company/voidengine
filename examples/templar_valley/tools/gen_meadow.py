#!/usr/bin/env python3
"""Meadow plants for the realistic tier, modelled here blade by blade (numpy only; our own work, no third-party data).

    python3 examples/templar_valley/tools/gen_meadow.py [OUT_DIR]     # default assets/meadow

A clump is a patch of thin curved blades about as wide as it is tall, so neighbours run together into turf. Colour is in
the vertices (dark at the root, dry at the tip); normals lean up so a patch shades like a surface, not like cards.
Every triangle is there in both windings on the same points and the material is single-sided: the engine turns the normal
of a double-sided face seen from behind, which would light the back of every blade from below.
Same output every run."""
import json, math, os, struct, sys
import numpy as np

GREEN, OLIVE, STRAW = np.array([0.17, 0.235, 0.065]), np.array([0.27, 0.275, 0.095]), np.array([0.56, 0.46, 0.23])

class Plant:
    def __init__(s, seed): s.r = np.random.default_rng(seed); s.v, s.n, s.c, s.f, s.k = [], [], [], [], 0
    def add(s, v, n, c, f):
        s.v.append(np.array(v, float)); n = np.array(n, float); s.n.append(n / np.linalg.norm(n, axis=1, keepdims=True))
        s.c.append(np.array(c, float)); s.f.append(np.array(f) + s.k); s.k += len(v)
    def blade(s, at, a, h, w, lean, root, tip, segs=3, droop=0.5):
        """one blade from `at`, leaning toward angle a: a tapering strip that arcs over"""
        d = np.array([math.cos(a), 0, math.sin(a)]); q = np.array([-d[2], 0, d[0]]); v, n, c = [], [], []
        for i in range(segs + 1):
            u = i / segs; p = np.array(at) + d * lean * h * u ** 1.8 + np.array([0, h * (u - droop * lean * u ** 3 * 0.6), 0])
            ww = w * (1 - u) ** 0.6 * 0.5; col = root * (1 - u) + tip * u; col = col * (0.5 + 0.5 * min(u * 1.8, 1)); nn = np.array([0, 1.0, 0]) - d * 0.35 * u
            if i < segs: v += [p - q * ww, p + q * ww]; n += [nn - q * 0.35, nn + q * 0.35]; c += [col, col]
            else: v.append(p); n.append(nn); c.append(col)
        f = [t for i in range(segs - 1) for t in ((2 * i, 2 * i + 1, 2 * i + 3), (2 * i, 2 * i + 3, 2 * i + 2))] + [(2 * segs - 2, 2 * segs - 1, 2 * segs)]
        s.add(v, n, c, f); return v[-1]
    def patch(s, count, R, h, w, mix=0.25, segs=3):
        for i in range(count):
            rr = R * math.sqrt((i + 0.5) / count); a = i * 2.39996 + s.r.uniform(-0.5, 0.5); at = (rr * math.cos(a), -0.03, rr * math.sin(a))
            hh = h * s.r.uniform(0.55, 1.0) * (1 - 0.45 * (rr / R) ** 2); g = GREEN * (1 - (t := s.r.uniform(0, 1))) + OLIVE * t; dry = s.r.random() < mix
            tip = STRAW * s.r.uniform(0.7, 1.05) if dry else g * 1.7 + np.array([0.02, 0.02, 0]); s.blade(at, a + s.r.normal(0, 0.9), hh, w * s.r.uniform(0.75, 1.2), s.r.uniform(0.2, 0.75), g if not dry else (g + STRAW) / 2, tip, segs)
    def stem(s, at, h, a, col, w=0.006): return s.blade(at, a, h, w, 0.16, GREEN, col, 3, 0.2)
    def head(s, p, h, w, col, rows=5):
        """a seed head: small crossed scales up the tip"""
        for i in range(rows):
            for k in range(3): a = k * 2.1 + i; d = np.array([math.cos(a), 0, math.sin(a)]); q = np.array([-d[2], 0, d[0]]); b = p + np.array([0, h * (i / rows - 0.7), 0]); ww = w * (1 - 0.5 * i / rows); s.add([b - q * ww * 0.4, b + q * ww * 0.4, b + d * ww + np.array([0, h / rows * 1.6, 0])], [d + [0, 1, 0]] * 3, [col * 0.7, col * 0.7, col * 1.2], [(0, 1, 2)])
    def flower(s, p, R, col, eye, petals=7, cup=0.35):
        for k in range(petals):
            a = 2 * math.pi * k / petals; d = np.array([math.cos(a), 0, math.sin(a)]); q = np.array([-d[2], 0, d[0]]); up = np.array([0, 1.0, 0])
            s.add([p, p + d * R * 0.65 - q * R * 0.34 + up * R * cup * 0.7, p + d * R + up * R * cup, p + d * R * 0.65 + q * R * 0.34 + up * R * cup * 0.7], [up + d * 0.2] * 4, [eye, col, col * 1.1, col], [(0, 1, 2), (0, 2, 3)])
    def leaf(s, at, a, L, w, rise, col):
        """a broad ground leaf: two halves folded along the rib"""
        d = np.array([math.cos(a), 0, math.sin(a)]); q = np.array([-d[2], 0, d[0]]); up = np.array([0, 1.0, 0]); P = lambda u: np.array(at) + d * L * u + up * L * rise * math.sin(math.pi * min(u * 0.8 + 0.1, 1)); v, n, c = [], [], []
        for u, ww in ((0.0, 0.12), (0.35, 0.85), (0.7, 0.8), (1.0, 0.0)): b = P(u); v += [b - q * w * ww + up * w * ww * 0.45, b, b + q * w * ww + up * w * ww * 0.45]; n += [up + q * 0.4, up, up - q * 0.4]; c += [col * (0.6 + 0.4 * u), col * 1.35 * (0.6 + 0.4 * u), col * (0.6 + 0.4 * u)]
        s.add(v, n, c, [t for i in range(3) for k in (0, 1) for t in ((i * 3 + k, i * 3 + k + 1, i * 3 + k + 4), (i * 3 + k, i * 3 + k + 4, i * 3 + k + 3))])
    def save(s, path):
        v, n, c = (np.concatenate(x).astype("<f4") for x in (s.v, s.n, s.c)); f = np.concatenate(s.f).astype("<u2"); a, b, d = (v[f[:, i]] for i in range(3))
        flip = np.einsum("ij,ij->i", np.cross(b - a, d - a), n[f[:, 0]]) < 0; f[flip] = f[flip][:, ::-1]; f = np.concatenate([f, f[:, ::-1]])
        c4 = np.concatenate([np.clip(c, 0, 1), np.ones((len(c), 1), "<f4")], 1).astype("<f4"); idx = f.ravel(); blobs = [v.tobytes(), n.tobytes(), c4.tobytes(), np.zeros((len(v), 2), "<f4").tobytes(), idx.tobytes() + b"\0" * (-idx.nbytes % 4)]; views, o = [], 0
        for i, x in enumerate(blobs): views.append(dict(buffer=0, byteOffset=o, byteLength=len(x), target=34963 if i == 4 else 34962)); o += len(x)
        acc = lambda i, t, k, ty, **e: dict(bufferView=i, componentType=t, count=k, type=ty, **e)
        name = os.path.basename(path)[:-4]; j = dict(asset=dict(version="2.0", generator="gen_meadow.py"), scene=0, scenes=[dict(nodes=[0])], nodes=[dict(mesh=0, name=name)], buffers=[dict(byteLength=o)], bufferViews=views,
            materials=[dict(name="Meadow", pbrMetallicRoughness=dict(metallicFactor=0, roughnessFactor=0.82))], meshes=[dict(name=name, primitives=[dict(attributes=dict(POSITION=0, NORMAL=1, COLOR_0=2, TEXCOORD_0=3), indices=4, material=0)])],
            accessors=[acc(0, 5126, len(v), "VEC3", min=v.min(0).tolist(), max=v.max(0).tolist()), acc(1, 5126, len(v), "VEC3"), acc(2, 5126, len(v), "VEC4"), acc(3, 5126, len(v), "VEC2"), acc(4, 5123, len(idx), "SCALAR")])
        t = json.dumps(j, separators=(",", ":")).encode(); t += b" " * (-len(t) % 4); B = b"".join(blobs)
        open(path, "wb").write(struct.pack("<4sII", b"glTF", 2, 28 + len(t) + len(B)) + struct.pack("<I4s", len(t), b"JSON") + t + struct.pack("<I4s", len(B), b"BIN\0") + B); print(f"{name}: {len(f) // 2} triangles, {v[:, 1].max():.2f} m tall")

def turf(seed, count=74, R=0.62, h=0.50, mix=0.22): p = Plant(seed); p.patch(count, R, h, 0.016, mix); return p
def seeded(seed):
    p = turf(seed, 50, 0.55, 0.46, 0.45)
    for k in range(8): a = p.r.uniform(0, 6.28); rr = 0.42 * math.sqrt(p.r.random()); t = p.stem((rr * math.cos(a), -0.03, rr * math.sin(a)), p.r.uniform(0.58, 0.85), a, STRAW); p.head(np.array(t), 0.10, 0.011, STRAW)
    return p
def flowers(seed, col, eye, R, n=6, petals=7):
    p = turf(seed, 52, 0.55, 0.36, 0.12)
    for k in range(n): a = p.r.uniform(0, 6.28); rr = 0.45 * math.sqrt(p.r.random()); t = p.stem((rr * math.cos(a), -0.03, rr * math.sin(a)), p.r.uniform(0.44, 0.60), a, GREEN * 1.5); p.flower(np.array(t), R * p.r.uniform(0.8, 1.15), np.array(col), np.array(eye), petals)
    return p
def herbs(seed):
    p = Plant(seed)
    for c in range(5):
        a0 = p.r.uniform(0, 6.28); rr = 0.45 * math.sqrt(p.r.random()); at = (rr * math.cos(a0), -0.01, rr * math.sin(a0)); g = np.array([0.12, 0.19, 0.06]) * p.r.uniform(0.8, 1.3)
        for k in range(7): p.leaf(at, k * 0.9 + a0, p.r.uniform(0.10, 0.19), 0.032, p.r.uniform(0.3, 0.8), g)
    p.patch(24, 0.5, 0.24, 0.014, 0.3); return p

PLANTS = {"turf_a": lambda: turf(1), "turf_b": lambda: turf(2, 80, 0.66, 0.38, 0.35), "seeded": lambda: seeded(3), "herbs": lambda: herbs(4),
          "daisy": lambda: flowers(5, (0.72, 0.70, 0.62), (0.62, 0.40, 0.04), 0.040, 9, 9), "poppy": lambda: flowers(6, (0.55, 0.035, 0.018), (0.03, 0.015, 0.015), 0.052, 5, 5)}
if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "assets", "meadow"); os.makedirs(out, exist_ok=True)
    for n, f in PLANTS.items(): f().save(os.path.join(out, n + ".glb"))
