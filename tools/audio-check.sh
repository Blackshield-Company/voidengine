#!/bin/sh
# Audio check over every game that ships sound: the `make new` kinds (built by
# `make templates-check`), the 2D and 3D genre samples (`make samples`), the
# vertical slices (their `make build`) and templar_valley (--onfoot) / shmup (engine root).
# Each runs with VOIDENGINE_AUDIO_CHECK=1 (src/core/audio_check.odin) on SDL's
# offscreen video and dummy audio drivers: every registered sound and music
# track is decoded offline and must peak below 0 dBFS with no clipped sample,
# not be silent, and no sound file may fail to load.
#
#   tools/audio-check.sh [LEVELS.md]
#
# Prints the AUDIO lines and one summary per game, writes a markdown levels
# table to LEVELS.md when given, ends with "audio-check: OK (N games, M
# sounds)" or FAIL. Build first (see above); SAMPLES_OUT / TEMPLATES_OUT as there.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MD=${1:-}
SO=${SAMPLES_OUT:-/tmp/voidengine-samples}
TO=${TEMPLATES_OUT:-/tmp/voidengine-templates}
mk() { sed -n "s/^$1 := //p" "$ROOT/Makefile"; }
LOG=$(mktemp)
fail=0; games=0
run() { # label dir exe [args...]
    label=$1; dir=$2; exe=$3; shift 3
    if [ ! -x "$dir/$exe" ]; then echo "AUDIOCHECK $label MISSING ($dir/$exe; build it first) FAIL" | tee -a "$LOG"; fail=1; return; fi
    out=$(cd "$dir" && VOIDENGINE_AUDIO_CHECK=1 SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy timeout 180 "./$exe" "$@" 2>/dev/null | grep -E '^AUDIO(CHECK)? ')
    rc=$?
    printf '%s\n' "$out" | sed "s/^AUDIO \([^ ]*\) /AUDIO $label /; s/^AUDIOCHECK \([^ ]*\) /AUDIOCHECK $label /" | tee -a "$LOG" | grep -E '^AUDIOCHECK|FAIL'
    if ! printf '%s\n' "$out" | grep -q '^AUDIOCHECK .* OK'; then
        fail=1
        printf '%s\n' "$out" | grep -q '^AUDIOCHECK' || echo "AUDIOCHECK $label no report (exit $rc) FAIL" | tee -a "$LOG"
    fi
    games=$((games + 1))
}
KINDS="3d 2d tutorial2d $(mk STARTERS2D) $(mk STARTERS3D)"
for k in $KINDS; do run "kind-$k" "$TO/k_$k" "k_$k"; done
for s in $(mk SAMPLES2D) $(mk SAMPLES3D) fighter; do run "$s" "$SO" "$s"; done
for g in dusk_chapel ashen_keep neon_relay; do run "$g" "$ROOT/examples/$g" "$g"; done
run templar_valley "$ROOT" templar_valley --onfoot # its sounds (footsteps, hooves) are in on-foot play
run shmup "$ROOT" shmup
sounds=$(grep -cE '^AUDIO [^ ]+ (sound|music) ' "$LOG")
if [ -n "$MD" ]; then
    {
        echo "# Audio levels"
        echo
        echo "Written by \`tools/audio-check.sh\` ($(date -u +%Y-%m-%d), engine $(git -C "$ROOT" rev-parse --short HEAD))."
        echo "Each sound decoded offline as SDL_mixer plays it (44.1 kHz stereo), alone at full volume; the game's"
        echo "mixer gain is applied on top when it plays. Pass: peak below 0 dBFS with no clipped sample and"
        echo "peak at or above -45 dBFS (not silent); every file loads."
        echo
        echo "| Game | Kind | Sound | Length (s) | Peak (dBFS) | RMS (dBFS) | Result |"
        echo "|---|---|---|---:|---:|---:|---|"
        grep -E '^AUDIO ' "$LOG" | awk '{
            if ($3 == "missing") { printf "| %s | missing | %s | | | | FAIL (%s) |\n", $2, $4, "failed to load"; next }
            if ($6 != "peak") { printf "| %s | %s | %s | | | | FAIL |\n", $2, $3, $4; next }
            len = $5; sub(/s$/, "", len)
            res = $12; for (i = 13; i <= NF; i++) res = res " " $i
            printf "| %s | %s | %s | %s | %s | %s | %s |\n", $2, $3, $4, len, $7, $10, res }'
        echo
        echo "## Summary"
        echo
        grep -E '^AUDIOCHECK ' "$LOG" | sed 's/^/- /'
    } > "$MD"
    echo "audio-check: levels table $MD"
fi
rm -f "$LOG"
[ $fail = 0 ] && echo "audio-check: OK ($games games, $sounds sounds)" || { echo "audio-check: FAIL"; exit 1; }
