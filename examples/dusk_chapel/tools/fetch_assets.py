#!/usr/bin/env python3
"""Fetch Dusk Chapel's CC0 assets into assets/fetched/ and check every file
against assets.lock (sha256). Only this script and the lock are committed.

  python3 tools/fetch_assets.py                 # download what is missing, verify all
  python3 tools/fetch_assets.py --from DIR      # copy from a local mirror first (same layout), verify
  python3 tools/fetch_assets.py --check         # verify only, no downloads (exit 1 when anything is missing)

Sources (see ../ASSETS.md for authors and pages): the realistic knight
(INKXO, CC-BY 4.0; CMU motion capture) copied from the engine checkout this
game sits in (examples/templar3d/assets), or downloaded from the engine
repository when the game was copied out; the King (Quaternius, CC0, the
fallback knight) from a public CC0 mirror; Poly Haven (CC0) ground and chapel textures, the
sunrise HDRI and four scanned models. Poly Haven model files are listed in the
lock with their direct URLs, so no API call is needed.
"""
import hashlib, os, shutil, sys, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
OUT = os.path.join(ROOT, "assets", "fetched")
LOCK = os.path.join(ROOT, "assets.lock")
MIRROR = "https://raw.githubusercontent.com/Papyszoo/CC0-Public-Domain-Models/main/packs/"
PH_TEX = "https://dl.polyhaven.org/file/ph-assets/Textures/jpg/1k/"
PH_MODEL = "https://dl.polyhaven.org/file/ph-assets/Models/"

ENGINE_ASSETS = os.path.join(ROOT, "..", "templar3d", "assets")
ENGINE_RAW = "https://raw.githubusercontent.com/Blackshield-Company/voidengine/main/examples/templar3d/assets/"

def url_for(name):
    if name == "knight_k2.glb":
        return ENGINE_RAW + name
    if name == "king.glb":
        return MIRROR + "quaternius-ultimatemodularcharacters/models/king/king.glb"
    if name.startswith("hdri/"):
        return "https://dl.polyhaven.org/file/ph-assets/HDRIs/hdr/1k/" + name[5:]
    if name.startswith("real/"):
        # real/<asset>/<file> or real/<asset>/textures/<file>
        parts = name.split("/")
        asset, rest = parts[1], "/".join(parts[2:])
        if rest.endswith(".gltf"):
            return f"{PH_MODEL}gltf/1k/{asset}/{rest}"
        if rest.endswith(".bin"):
            return f"{PH_MODEL}gltf/1k/{asset}/{rest}"
        return f"{PH_MODEL}jpg/1k/{asset}/{parts[-1]}"
    base = name.split("/")[-1]
    asset = base.rsplit("_", 2)[0] if "_nor_gl_" not in base else base.split("_nor_gl_")[0]
    for m in ("_diff_", "_rough_", "_disp_", "_arm_"):
        if m in base:
            asset = base.split(m)[0]
    return f"{PH_TEX}{asset}/{base}"

def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def main():
    args = sys.argv[1:]
    mirror = args[args.index("--from") + 1] if "--from" in args else None
    check_only = "--check" in args
    lock = []
    for line in open(LOCK):
        if line.strip() and not line.startswith("#"):
            h, n = line.split()
            lock.append((n, h))
    bad = missing = 0
    for name, want in lock:
        dst = os.path.join(OUT, name)
        if os.path.exists(dst) and sha(dst) == want:
            continue
        if check_only:
            print("MISSING" if not os.path.exists(dst) else "MISMATCH", name)
            missing += 1
            continue
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        src = os.path.join(mirror, name) if mirror else None
        if name == "knight_k2.glb" and not (src and os.path.exists(src)):
            src = os.path.join(ENGINE_ASSETS, name)  # the engine's own copy
        if src and os.path.exists(src) and sha(src) == want:
            shutil.copyfile(src, dst + ".part")
        else:
            url = url_for(name)
            req = urllib.request.Request(url, headers={"User-Agent": "voidengine-fetch"})
            with urllib.request.urlopen(req, timeout=120) as r, open(dst + ".part", "wb") as f:
                f.write(r.read())
        os.replace(dst + ".part", dst)
        got = sha(dst)
        if got != want:
            print("SHA MISMATCH", name, got, "want", want)
            bad += 1
    print(f"{len(lock)} files in {OUT}: {bad} mismatches, {missing} missing")
    sys.exit(1 if bad or missing else 0)

if __name__ == "__main__":
    main()
