#!/usr/bin/env bash
# MakeHuman people as .glb files the engine draws (docs/MAKEHUMAN.md):
#
#   tools/makehuman-people.sh [--out DIR] [NAME...]     default: everyone in tools/blender/people.json
#
# Fetches MPFB (GPL-3.0-or-later, the add-on that runs) and the MakeHuman
# system assets (CC0, what ends up in the files) once, 330 MB, checks their
# sha256, and keeps them with a Blender profile of their own in
# $VE_MAKEHUMAN_CACHE (~/.cache/voidengine-makehuman), so your Blender setup is
# left alone. Needs Blender 4.2 or newer (BLENDER= picks it), curl, unzip,
# python3. Tested with 5.3.1.
set -euo pipefail
cd "$(dirname "$0")/.."
BLENDER=${BLENDER:-blender}
CACHE=${VE_MAKEHUMAN_CACHE:-$HOME/.cache/voidengine-makehuman}
OUT=examples/art_lab/assets/people
MPFB_SHA=c075b3e9b94b8e5556a5f03f4653602d02ea306de08126e8f55ed6dee28a2dad
MPFB_URL=https://extensions.blender.org/download/sha256:$MPFB_SHA/add-on-mpfb-v2.0.18.zip
PACK_SHA=b542127a8e25547c7c29c19f2d1d2adb9a664c80396ecd694095dbc8028a0107
PACK_URL=https://files.makehumancommunity.org/asset_packs/makehuman_system_assets/makehuman_system_assets_cc0.zip

if [ "${1:-}" = --out ]; then OUT=$2; shift 2; fi
if [ $# -gt 0 ]; then names=("$@"); else
    mapfile -t names < <(python3 -c 'import json; print("\n".join(json.load(open("tools/blender/people.json"))))')
fi

fetch() { # URL SHA FILE
    if [ ! -f "$3" ]; then
        echo "fetching ${3##*/}"
        curl -fsSL --retry 3 -o "$3.part" "$1"
        mv "$3.part" "$3"
    fi
    echo "$2  $3" | sha256sum -c --quiet - || { echo "makehuman-people: $3 is not the file this script was written for; delete it to fetch again" >&2; exit 1; }
}
mkdir -p "$CACHE/dl" "$OUT"
fetch "$MPFB_URL" $MPFB_SHA "$CACHE/dl/mpfb.zip"
fetch "$PACK_URL" $PACK_SHA "$CACHE/dl/system_assets.zip"
export BLENDER_USER_RESOURCES=$CACHE/blender
if [ ! -d "$CACHE/blender/extensions/user_default/mpfb" ]; then
    mkdir -p "$CACHE/blender"
    "$BLENDER" --command extension install-file -r user_default --enable "$CACHE/dl/mpfb.zip" > "$CACHE/install.log" 2>&1 || { tail -20 "$CACHE/install.log" >&2; exit 1; }
fi
if [ ! -d "$CACHE/pack/skins" ]; then
    rm -rf "$CACHE/pack.part"
    unzip -qo "$CACHE/dl/system_assets.zip" -d "$CACHE/pack.part"
    mv "$CACHE/pack.part" "$CACHE/pack"
fi

one() {
    local log=$CACHE/$1.log
    if "$BLENDER" -b --python-exit-code 1 --python tools/blender/makehuman_person.py -- "$CACHE/pack" "$1" "$2/$1.glb" > "$log" 2>&1
    then grep '^MAKEHUMAN' "$log"
    else echo "makehuman-people: $1 failed, see $log" >&2; tail -8 "$log" >&2; return 1; fi
}
export -f one
export BLENDER CACHE
printf '%s\n' "${names[@]}" | xargs -P 3 -I{} bash -c 'one "$1" "$2"' _ {} "$(realpath "$OUT")"
files=()
for n in "${names[@]}"; do files+=("$OUT/$n.glb"); done
python3 tools/person_check.py "${files[@]}"
