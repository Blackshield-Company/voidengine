#!/bin/sh
# Crash sweep: every genre sample and every `make new` kind, headless on
# several seeds, then each one (and the classic examples) for a few seconds in
# a real window loop on SDL's offscreen video driver (no visible window).
#
#   tools/crash-sweep.sh [OUT]   (default /tmp/voidengine-sweep)
#   SEEDS="1 2 3 4 5" SECONDS_WINDOWED=5 tools/crash-sweep.sh
#
# Run from the engine root after `make samples` and `make templates-check`
# (it uses their builds in /tmp/voidengine-samples and
# /tmp/voidengine-templates; set SAMPLES_OUT / TEMPLATES_OUT if elsewhere) and
# `make` (the classic examples in the engine root).
# A run fails when it exits non-zero (headless) or dies on a signal / exits
# non-zero before the time is up (windowed; still running at the end is a
# pass), or when it writes a crash report or prints a panic / failed
# assertion. One line per run, then "crash-sweep: OK (N runs)" or FAIL.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${1:-/tmp/voidengine-sweep}
SEEDS=${SEEDS:-1 2 3 4 5}
SECS=${SECONDS_WINDOWED:-5}
SO=${SAMPLES_OUT:-/tmp/voidengine-samples}
TO=${TEMPLATES_OUT:-/tmp/voidengine-templates}
mk() { sed -n "s/^$1 := //p" "$ROOT/Makefile"; }
mkdir -p "$OUT"
fail=0; n=0
check_log() { # log -> 0 when clean
    ! grep -qiE "panic|assertion fail|runtime error|crash report written|segmentation|index out of bounds" "$1"
}
headless() { # label dir exe args...
    label=$1; dir=$2; exe=$3; shift 3
    log="$OUT/$label.log"
    if (cd "$dir" && VOIDENGINE_REPORT_DIR="$OUT" timeout 600 "$exe" "$@") > "$log" 2>&1 && check_log "$log"; then
        n=$((n + 1)); echo "SWEEP $label OK"
    else
        fail=1; echo "SWEEP $label FAIL (exit $?)"; tail -5 "$log"
    fi
}
windowed() { # label dir exe args...
    label=$1; dir=$2; exe=$3; shift 3
    log="$OUT/$label.log"
    (cd "$dir" && SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy VOIDENGINE_REPORT_DIR="$OUT" timeout -s INT "$SECS" "$exe" "$@") > "$log" 2>&1
    rc=$?
    # 124: still running when the time was up (the pass case); 0: quit by itself
    if { [ $rc = 124 ] || [ $rc = 0 ] || [ $rc = 130 ]; } && check_log "$log"; then
        n=$((n + 1)); echo "SWEEP $label OK (rc $rc)"
    else
        fail=1; echo "SWEEP $label FAIL (rc $rc)"; tail -5 "$log"
    fi
}
for s in $(mk SAMPLES) $(mk SAMPLES2D) $(mk SAMPLES3D); do
    [ -x "$SO/$s" ] || { echo "SWEEP $s MISSING ($SO/$s: run make samples)"; fail=1; continue; }
    for seed in $SEEDS; do headless "$s-seed$seed" "$OUT" "$SO/$s" --seed "$seed"; done
    windowed "$s-window" "$OUT" "$SO/$s"
done
[ -x "$SO/physics3d" ] && headless physics3d-check "$OUT" "$SO/physics3d" --check
for k in $(sed -n 's/^KINDS = //p' "$ROOT/Makefile" | sed "s/\$(STARTERS2D)/$(mk STARTERS2D)/; s/\$(STARTERS3D)/$(mk STARTERS3D)/"); do
    g=k_$k; d=$TO/$g
    [ -x "$d/$g" ] || { echo "SWEEP kind $k MISSING ($d/$g: run make templates-check)"; fail=1; continue; }
    case $k in
        3d|2d|tutorial2d) headless "kind-$k-smoke" "$d" "./$g" --smoke 600 ;;
        *) for seed in $SEEDS; do headless "kind-$k-seed$seed" "$d" "./$g" --seed "$seed"; done ;;
    esac
    windowed "kind-$k-window" "$d" "./$g"
done
for x in shmup demo puzzle templar3d templar_valley; do
    [ -x "$ROOT/$x" ] && windowed "classic-$x-window" "$ROOT" "./$x"
done
[ $fail = 0 ] && echo "crash-sweep: OK ($n runs)" || { echo "crash-sweep: FAIL"; exit 1; }
