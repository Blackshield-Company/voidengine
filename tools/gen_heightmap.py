#!/usr/bin/env python3
"""A demo height map and splat map for the painted terrain import.

    python3 tools/gen_heightmap.py OUT_DIR [--size 1025] [--seed 7]

Writes height.png (16-bit greyscale) and splat.png (RGBA: grass, rock, sand,
snow) of a mountain valley with a river. Everything is computed here from
seeded noise, so the images are our own; maps painted or exported from any
other tool load the same way (docs/OPEN-WORLD.md). Needs numpy and Pillow.
"""
import argparse
import os

import numpy as np
from PIL import Image


def noise(n, cells, rng):
    """Smooth value noise, `cells` across, in 0..1."""
    g = rng.random((cells + 2, cells + 2))
    t = np.linspace(0, cells, n, endpoint=False)
    i = t.astype(int)
    f = t - i
    f = f * f * f * (f * (f * 6 - 15) + 10)
    a = g[np.ix_(i, i)] * (1 - f) + g[np.ix_(i, i + 1)] * f
    b = g[np.ix_(i + 1, i)] * (1 - f) + g[np.ix_(i + 1, i + 1)] * f
    return a * (1 - f[:, None]) + b * f[:, None]


def smooth(x, a, b):
    t = np.clip((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out")
    ap.add_argument("--size", type=int, default=1025, help="pixels a side")
    ap.add_argument("--seed", type=int, default=7)
    a = ap.parse_args()
    n, rng = a.size, np.random.default_rng(a.seed)
    y, x = np.mgrid[0:n, 0:n] / (n - 1)

    # the river winds north to south; the land climbs away from it
    line = 0.5 + 0.09 * np.sin(y * 7.0 + 0.6) + 0.035 * np.sin(y * 17.0)
    off = np.abs(x - line)
    ridges = np.zeros((n, n))
    amp, total, weight = 1.0, 0.0, np.ones((n, n))
    for o in range(8):
        r = 1 - np.abs(noise(n, 3 * 2 ** o, rng) * 2 - 1)
        r = r * r * weight  # finer ridges only on coarser ones, as erosion leaves them
        weight = np.clip(r * 1.8, 0, 1)
        ridges += r * amp
        total += amp
        amp *= 0.5
    ridges /= total
    valley = smooth(off, 0.03, 0.42)
    h = 0.05 + 0.03 * noise(n, 12, rng) + valley * (0.18 + 0.95 * ridges)
    h -= 0.045 * (1 - smooth(off, 0.006, 0.02))
    h = (h - h.min()) / (h.max() - h.min())

    gy, gx = np.gradient(h * 0.25 * (n - 1))  # slope for a map a quarter as high as it is wide
    slope = np.degrees(np.arctan(np.hypot(gx, gy)))
    broken = (noise(n, 90, rng) - 0.5) * 10
    rock = smooth(slope + broken, 26, 38)
    sand = (1 - smooth(off, 0.014, 0.026)) * (1 - rock)
    snow = smooth(h + broken * 0.006, 0.6, 0.72) * (1 - rock * 0.7)
    grass = np.clip(1 - rock - sand - snow, 0, 1)

    os.makedirs(a.out, exist_ok=True)
    Image.fromarray(np.round(h * 65535).astype(np.uint16)).save(os.path.join(a.out, "height.png"))
    w = np.dstack([grass, rock, sand, snow])
    w /= w.sum(axis=2, keepdims=True)
    Image.fromarray(np.round(w * 255).astype(np.uint8), "RGBA").save(os.path.join(a.out, "splat.png"))
    print("HEIGHTMAP %s size=%d levels=%d" % (a.out, n, len(np.unique(np.round(h * 65535)))))


if __name__ == "__main__":
    main()
