#!/usr/bin/env python3
"""Download the templar_valley demo's CC0 assets and check them against
assets.lock (sha256). Nothing here is committed to the repo except this
script and the lock; the files land in examples/templar_valley/assets/fetched/.

  python3 examples/templar_valley/tools/fetch_assets.py           # fetch + verify
  python3 examples/templar_valley/tools/fetch_assets.py --relock  # rewrite the lock
  python3 examples/templar_valley/tools/fetch_assets.py --hq      # also the 2k tier
  python3 examples/templar_valley/tools/fetch_assets.py --real    # also the realistic tier
  python3 examples/templar_valley/tools/fetch_assets.py --church  # also the chapel's textures

The default set includes the 1k sunrise HDRI used for image-based lighting
(assets/fetched/hdri/).

The realistic tier (--real) is Poly Haven's scanned/modelled CC0 glTF models
at 1k textures (firs, a broadleaf, rocks, a stump, a barrel), into
assets/fetched/real/<asset>/ with the .gltf, .bin and textures as Poly Haven
lays them out; the file list comes from https://api.polyhaven.com/files/<asset>.
The demo uses them by default when present (--stylised: the Quaternius kit).

The 2k tier (--hq, about 50 MB) is optional: pack_ground.py packs it into
assets/generated/hq/ and the demo uses it on the medium/high quality tiers,
falling back to the 1k layers when it is missing.

The chapel tier (--church) is four Poly Haven texture sets at 1k (walls,
floor, wood, roof) into assets/fetched/church/; tools/gen_church.py builds the
chapel in Blender from them (assets/generated/church.glb).

Every file is CC0 1.0. See ../ASSETS.md for authors and pages.
"""
import hashlib, os, sys, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
OUT = os.path.join(ROOT, "assets", "fetched")
LOCK = os.path.join(ROOT, "assets.lock")
MIRROR = "https://raw.githubusercontent.com/Papyszoo/CC0-Public-Domain-Models/main/packs/"
PH = "https://dl.polyhaven.org/file/ph-assets/Textures/jpg/1k/"
PH2K = "https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/"
GROUND = ["forrest_ground_01", "rock_face_03", "sparse_grass", "rocky_trail"]
MAPS = ["diff", "nor_gl", "rough", "disp"]

FILES = {}
for pack, name in [
    ("quaternius-ultimatemodularcharacters", "king"),
    ("quaternius-ultimateanimatedanimals", "horse"),
    ("quaternius-stylized-nature-megakit", "pine_1"),
    ("quaternius-stylized-nature-megakit", "pine_2"),
    ("quaternius-stylized-nature-megakit", "common_tree_1"),
    ("quaternius-stylized-nature-megakit", "common_tree_2"),
    ("quaternius-stylized-nature-megakit", "grass_common_short"),
    ("quaternius-stylized-nature-megakit", "grass_wispy_short"),
    ("quaternius-stylized-nature-megakit", "rock_medium_1"),
    ("quaternius-medievalvillage", "house_1"),
    ("quaternius-medievalvillage", "house_2"),
    ("quaternius-medievalvillage", "house_3"),
    ("quaternius-medievalvillage", "crate"),
    ("quaternius-medievalvillage", "barrel"),
    ("quaternius-medievalvillage", "hay"),
]:
    FILES[f"{name}.glb"] = f"{MIRROR}{pack}/models/{name}/{name}.glb"
# Templar Valley's four ground textures, at Poly Haven's 1k (Templar packs them at 512)
for ph in GROUND:
    for m in MAPS:
        FILES[f"{ph}_{m}_1k.jpg"] = f"{PH}{ph}/{ph}_{m}_1k.jpg"
# Image-based lighting: a Poly Haven sunrise HDRI (CC0, Greg Zaal) at 1k; the
# renderer prefilters it at load (src/core/gl3d_ibl.odin). The look stays on
# the analytic sky when it is missing.
HDRI = "spruit_sunrise"
FILES[f"hdri/{HDRI}_1k.hdr"] = f"https://dl.polyhaven.org/file/ph-assets/HDRIs/hdr/1k/{HDRI}_1k.hdr"
# Optional 2k tier of the same four Poly Haven sets (CC0), fetched with --hq
HQ_FILES = {}
for ph in GROUND:
    for m in MAPS:
        HQ_FILES[f"{ph}_{m}_2k.jpg"] = f"{PH2K}{ph}/{ph}_{m}_2k.jpg"

# Optional chapel tier: Poly Haven texture sets (CC0) for tools/gen_church.py, fetched with --church.
CHURCH = ["castle_brick_07", "large_floor_tiles_02", "dark_wooden_planks", "grey_roof_tiles"]
CHURCH_FILES = {}
for ph in CHURCH:
    for m in ["diff", "nor_gl", "rough"]:
        CHURCH_FILES[f"church/{ph}_{m}_1k.jpg"] = f"{PH}{ph}/{ph}_{m}_1k.jpg"

# Optional realistic tier: Poly Haven glTF models (CC0), fetched with --real.
# name -> Poly Haven asset id; see ../ASSETS.md for authors and polycounts.
REAL_MODELS = [
    "fir_sapling_medium", "island_tree_02",
    "tree_stump_01", "boulder_01", "rock_moss_set_01", "wine_barrel_01",
    "fern_02",
]
PH_API = "https://api.polyhaven.com/files/"

def real_files():
    """Resolve the realistic tier's files (relative path -> URL) from the API."""
    import json
    files = {}
    for asset in REAL_MODELS:
        req = urllib.request.Request(PH_API + asset, headers={"User-Agent": "voidengine-fetch"})
        with urllib.request.urlopen(req, timeout=60) as r:
            info = json.load(r)
        g = info["gltf"]["1k"]["gltf"]
        files[f"real/{asset}/{asset}_1k.gltf"] = g["url"]
        for rel, inc in g.get("include", {}).items():
            files[f"real/{asset}/{rel}"] = inc["url"]
    return files

def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def main():
    relock = "--relock" in sys.argv
    files = dict(FILES)
    if "--hq" in sys.argv:
        files.update(HQ_FILES)
    if "--real" in sys.argv:
        files.update(real_files())
    if "--church" in sys.argv:
        files.update(CHURCH_FILES)
    os.makedirs(OUT, exist_ok=True)
    lock = {}
    if os.path.exists(LOCK) and not relock:
        for line in open(LOCK):
            if line.strip() and not line.startswith("#"):
                h, n = line.split()
                lock[n] = h
    bad = 0
    out_lines = ["# sha256  file  (examples/templar_valley/tools/fetch_assets.py)"]
    added = 0
    for name, url in files.items():
        dst = os.path.join(OUT, name)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        if not os.path.exists(dst) or (name in lock and sha(dst) != lock[name]):
            req = urllib.request.Request(url, headers={"User-Agent": "voidengine-fetch"})
            with urllib.request.urlopen(req, timeout=120) as r, open(dst + ".part", "wb") as f:
                f.write(r.read())
            os.replace(dst + ".part", dst)
        h = sha(dst)
        if name in lock and lock[name] != h:
            print("SHA MISMATCH", name, h, "want", lock[name])
            bad += 1
        if name not in lock:
            added += 1
        out_lines.append(f"{h}  {name}")
    # keep locked entries of tiers that were not fetched this run
    for name, h in lock.items():
        if name not in files:
            out_lines.append(f"{h}  {name}")
    if relock or not lock or added:
        open(LOCK, "w").write("\n".join(out_lines) + "\n")
        print("wrote", LOCK)
    print(f"{len(files)} files in {OUT}, {bad} mismatches")
    sys.exit(1 if bad else 0)

if __name__ == "__main__":
    main()
