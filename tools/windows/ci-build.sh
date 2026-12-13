#!/usr/bin/env bash
# Windows build check (CI windows job; Git Bash on windows-latest, no make).
#
#   tools/windows/ci-build.sh            on Windows: odin check every engine
#                                        package, then build the 2D/3D examples,
#                                        the genre samples, the tools and a 2D
#                                        and a 3D starter to .exe in build-win/
#   tools/windows/ci-build.sh --cross    on Linux: the same packages compiled to
#                                        Windows objects (-target:windows_amd64
#                                        with Odin's Windows release as ODIN_ROOT,
#                                        from tools/windows/fetch-deps.sh); odin
#                                        check cannot cross-target Windows, so
#                                        this mode only builds
#
# The Odin on PATH must be the pinned release (.odin-version); the check is
# strict here. Package lists come from the Makefile (SAMPLES, SAMPLES2D,
# SAMPLES3D) so they stay in one place.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
ODIN="${ODIN:-odin}"
CROSS=0
[ "${1:-}" = "--cross" ] && CROSS=1
OUT="${WIN_BUILD_OUT:-$ROOT/build-win}"
rm -rf "$OUT"; mkdir -p "$OUT"

ODIN="$ODIN" ODIN_STRICT=1 sh tools/odin-version.sh

mk() { sed -n "s/^$1 := //p" Makefile; }
SAMPLES="$(mk SAMPLES)"; SAMPLES2D="$(mk SAMPLES2D)"; SAMPLES3D="$(mk SAMPLES3D)"
COLL=(-collection:voidengine="$ROOT/src" -collection:engine="$ROOT/src")

# every package `make check` covers, minus Linux-only tooling
CHECK=(src/core examples/shmup examples/demo examples/ui_demo examples/void3d examples/templar3d
       examples/templar_valley examples/templar_valley/onfoot examples/physics3d
       tools/edserver tools/voidmcp tools/vkport tools/vpak tools/fbxcheck tools/gltfcheck tools/bake tools/plugincheck
       examples/plugins/templar_tools)
for s in $SAMPLES $SAMPLES2D $SAMPLES3D; do CHECK+=("examples/$s"); done
# executables (shared-library plugin built separately below); examples/puzzle
# comes in with SAMPLES2D
BUILD=(examples/shmup examples/demo examples/ui_demo examples/void3d examples/templar3d
       examples/templar_valley examples/physics3d
       tools/edserver tools/voidmcp tools/vpak tools/vkport tools/bake tools/gltfcheck tools/fbxcheck)
for s in $SAMPLES $SAMPLES2D $SAMPLES3D; do BUILD+=("examples/$s"); done

# a 2D and a 3D game made the way an outside developer makes one
STARTERS="$OUT/starters"
mkdir -p "$STARTERS"
sh tools/new-game.sh win2d --kind 2d --dir "$STARTERS/win2d" --no-git >/dev/null
sh tools/new-game.sh win3d --kind 3d --dir "$STARTERS/win3d" --no-git >/dev/null

fail=0
if [ $CROSS = 1 ]; then
    bash tools/windows/fetch-deps.sh >/dev/null
    DEPS="${VE_WIN_DEPS:-${XDG_CACHE_HOME:-$HOME/.cache}/voidengine/win-deps}"
    export ODIN_ROOT="$DEPS/odin-windows"
    mkdir -p "$OUT/sdk"
    TGT=(-build-mode:obj -target:windows_amd64 -windows-sdk-root:"$OUT/sdk")
    for p in "${CHECK[@]}"; do
        n="${p//\//_}"; extra=()
        case "$p" in src/core|examples/plugins/*|examples/templar_valley/onfoot) extra=(-no-entry-point) ;; esac
        if "$ODIN" build "$p" "${COLL[@]}" "${TGT[@]}" "${extra[@]}" -out:"$OUT/$n" > "$OUT/$n.log" 2>&1; then
            echo "WIN cross $p OK"
        else echo "WIN cross $p FAIL"; cat "$OUT/$n.log"; fail=1; fi
    done
    for g in win2d win3d; do
        if (cd "$STARTERS/$g" && "$ODIN" build . "${COLL[@]}" "${TGT[@]}" -out:"$OUT/$g") > "$OUT/$g.log" 2>&1; then
            echo "WIN cross starter $g OK"
        else echo "WIN cross starter $g FAIL"; cat "$OUT/$g.log"; fail=1; fi
    done
else
    for p in "${CHECK[@]}"; do
        if "$ODIN" check "$p" "${COLL[@]}" -no-entry-point > "$OUT/check.log" 2>&1; then
            echo "WIN check $p OK"
        else echo "WIN check $p FAIL"; cat "$OUT/check.log"; fail=1; fi
    done
    for p in "${BUILD[@]}"; do
        n="$(basename "$p")"
        if "$ODIN" build "$p" "${COLL[@]}" -out:"$OUT/$n.exe" > "$OUT/$n.log" 2>&1; then
            echo "WIN build $p OK"
        else echo "WIN build $p FAIL"; cat "$OUT/$n.log"; fail=1; fi
    done
    if "$ODIN" build examples/plugins/templar_tools -build-mode:shared -out:"$OUT/templar_tools.dll" > "$OUT/plugin.log" 2>&1; then
        echo "WIN build examples/plugins/templar_tools (dll) OK"
    else echo "WIN build examples/plugins/templar_tools (dll) FAIL"; cat "$OUT/plugin.log"; fail=1; fi
    for g in win2d win3d; do
        if (cd "$STARTERS/$g" && "$ODIN" build . "${COLL[@]}" -out:"$g.exe") > "$OUT/$g.log" 2>&1; then
            echo "WIN build starter $g OK"
        else echo "WIN build starter $g FAIL"; cat "$OUT/$g.log"; fail=1; fi
    done
    # the SDL2 DLLs Odin ships, so the executables can start (tests, local runs)
    V="$("$ODIN" root | tr -d '\r')/vendor/sdl2"
    cp "$V"/*.dll "$V"/image/*.dll "$V"/mixer/*.dll "$OUT"/ 2>/dev/null || true
fi
[ $fail = 0 ] && echo "windows build: OK" || { echo "windows build: FAIL"; exit 1; }
