#!/usr/bin/env python3
"""Compare a Vulkan frame with the GL frame of the same scene.

  tools/vk-parity.py GL.png VK.png [--max 2] [--outliers 0] [--diff OUT.png]

Prints the largest per-channel difference and how many pixels differ, and
exits 1 when the largest difference is over --max (docs/VULKAN-PORT.md: the
port's bar is 2/255 per channel). --diff writes the differences, scaled up.
--outliers allows that many pixels over the bar: scenes with geometry have a
few silhouette pixels where the two rasterizers pick different triangles, and
textured ones a few where anisotropic filtering rounds differently.
"""
import argparse
import sys

from PIL import Image, ImageChops


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("gl")
    ap.add_argument("vk")
    ap.add_argument("--max", type=int, default=2)
    ap.add_argument("--diff")
    ap.add_argument("--outliers", type=int, default=0)
    a = ap.parse_args()
    gl = Image.open(a.gl).convert("RGB")
    vk = Image.open(a.vk).convert("RGB")
    if gl.size != vk.size:
        print(f"vk-parity: sizes differ: {gl.size} and {vk.size}")
        return 1
    diff = ImageChops.difference(gl, vk)
    worst = max(hi for _, hi in diff.getextrema())
    hist = diff.convert("L").point(lambda v: 255 if v else 0).histogram()
    changed = hist[255]
    limit = a.max
    over = 0
    if worst > limit:
        # a pixel is over when any channel is
        r, g, b = (c.point(lambda v: 255 if v > limit else 0) for c in diff.split())
        over = ImageChops.lighter(ImageChops.lighter(r, g), b).histogram()[255]
    total = gl.size[0] * gl.size[1]
    print(f"vk-parity: largest difference {worst}/255, {changed} of {total} pixels differ, {over} over {a.max}/255")
    if a.diff:
        diff.point(lambda v: min(255, v * 32)).save(a.diff)
    if over > a.outliers:
        print("vk-parity: FAIL")
        return 1
    print("vk-parity: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
