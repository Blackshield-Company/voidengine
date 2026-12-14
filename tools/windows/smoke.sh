#!/usr/bin/env bash
# Native Windows smoke (CI windows job, after tools/windows/ci-build.sh): run
# the genre samples and the two starters that ci-build.sh built into
# build-win/ headless, as `make samples` / `make smoke` do on Linux.
#
#   tools/windows/smoke.sh [BUILD_DIR]      (default build-win)
#
# 2D samples run their autopilot on seed 1 and write one frame through the
# software renderer (no window); 3D samples run headless on seed 1; the
# networked samples (SAMPLES) run seed 1 with a shot; the 2D and 3D games made
# with tools/new-game.sh run `--smoke 600`. Every run must exit 0. WINE=wine
# runs the same list under Wine on Linux (needs the .exe files and DLLs in
# BUILD_DIR).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT="${1:-$ROOT/build-win}"
# absolute, because each run cds into its own folder before starting the exe
OUT="$(cd "$OUT" && pwd)"
RUN="${WINE:-}"
mk() { sed -n "s/^$1 := //p" "$ROOT/Makefile"; }
SHOTS="$OUT/smoke-shots"
mkdir -p "$SHOTS"
fail=0; n=0
run() { # label, dir to run in, exe, args...  (the SDL DLLs are in $OUT, put on PATH)
    local label=$1 dir=$2 exe=$3; shift 3
    if [ ! -f "$exe" ]; then echo "WIN smoke $label MISSING ($exe)"; fail=1; return; fi
    local log="$SHOTS/$label.log"
    if (cd "$dir" && PATH="$OUT:$PATH" timeout 300 $RUN "$exe" "$@") > "$log" 2>&1; then
        echo "WIN smoke $label OK: $(grep -E '^[A-Z][A-Z0-9]+ ' "$log" | head -1 | cut -c1-100)"
        n=$((n + 1))
    else
        echo "WIN smoke $label FAIL (exit $?)"; tail -20 "$log"; fail=1
    fi
}
for s in $(mk SAMPLES); do run "$s" "$OUT" "$OUT/$s.exe" --seed 1 --shot "$SHOTS/$s-1.bmp"; done
for s in $(mk SAMPLES2D); do run "$s" "$OUT" "$OUT/$s.exe" --seed 1 --shot "$SHOTS/$s-1.bmp"; done
for s in $(mk SAMPLES3D); do run "$s" "$OUT" "$OUT/$s.exe" --seed 1; done
# DLLs next to the exe, as a player has them (Wine ignores the Unix PATH)
for g in win2d win3d; do cp "$OUT"/*.dll "$OUT/starters/$g/" 2>/dev/null; run "starter-$g" "$OUT/starters/$g" "$OUT/starters/$g/$g.exe" --smoke 600; done
[ $fail = 0 ] && echo "windows smoke: OK ($n runs)" || { echo "windows smoke: FAIL"; exit 1; }
