#!/usr/bin/env bash
# Checks voidmcp the way an MCP client uses it: one stdio session that reads a
# scene, edits it and undoes the edit, builds, plays templar_valley, edits the
# running game, takes a screenshot, stops the game and runs a short bench. Prints
# PASS or FAIL per step with what came back (docs/ai/MCP.md, "Windows").
#
#   bash tools/windows/voidmcp-check.sh             everything (opens the game window twice)
#   bash tools/windows/voidmcp-check.sh --no-game   only the steps that open no window
#
# Needs voidmcp.exe and, for the game steps, templar_valley.exe and its assets
# (bash tools/windows/build-voidmcp.sh --game). On Linux it checks ./voidmcp, or
# with WINE=wine the cross-built voidmcp.exe. PLAY_ARGS: extra JSON strings for
# the game's command line. The full session is kept in the folder it prints.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
GAME=1
[ "${1:-}" = "--no-game" ] && GAME=0
RUN="${WINE:-}"
SERVER=./voidmcp
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) SERVER=./voidmcp.exe ;; esac
[ -n "$RUN" ] && SERVER=./voidmcp.exe
[ -f "$SERVER" ] || { echo "voidmcp-check: $SERVER is missing (bash tools/windows/build-voidmcp.sh --game, or make voidmcp)" >&2; exit 1; }
LOG="$(mktemp -d)"
PORT="${PORT:-47861}"
PLAY_ARGS="${PLAY_ARGS:-}"

n=0; : > "$LOG/in.jsonl"; NAMES=(); WANT=()
ask() { # step name, text the answer must contain (basic regex), method, params
    n=$((n + 1)); NAMES[n]=$1; WANT[n]=$2
    printf '{"jsonrpc":"2.0","id":%d,"method":"%s","params":%s}\n' "$n" "$3" "$4" >> "$LOG/in.jsonl"
}
tool() { ask "$1" "$2" tools/call "{\"name\":\"$3\",\"arguments\":$4}"; }

ask "handshake" '"serverInfo"' initialize '{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"voidmcp-check","version":"1"}}'
ask "tool list" '"name":"scene_summary"' tools/list '{}'
tool "load a scene" 'loaded templates/scenes/3d.vscene.json' scene_load '{"path":"templates/scenes/3d.vscene.json"}'
tool "scene_summary" '# Scene summary (offline document)' scene_summary '{}'
tool "edit: create a node" 'created node [0-9]* ' scene_create_node '{"name":"Check Crate","pos":[1,0,2],"props":{"asset":"crate"}}'
tool "the node is there" 'Check Crate' scene_query '{"name":"Check Crate"}'
tool "undo" 'undo ok' scene_undo '{}'
tool "the node is gone" '\\"nodes\\":\[\]' scene_query '{"name":"Check Crate"}'
tool "build (edserver)" 'exit 0' build '{"target":"edserver"}'
if [ $GAME = 1 ]; then
    tool "play" "live link on 127.0.0.1:$PORT" play "{\"example\":\"templar_valley\",\"port\":$PORT,\"args\":[\"--size\",\"1280x720\",\"--quality\",\"medium\"$PLAY_ARGS]}"
    tool "scene_summary (live)" '# Scene summary (live game on' scene_summary '{"max_nodes":0}'
    tool "live edit" 'created node [0-9]* ' scene_create_node '{"name":"Check Crate","props":{"asset":"crate"}}'
    tool "live undo" 'undo ok' scene_undo '{}'
    tool "the node is gone (live)" '\\"nodes\\":\[\]' scene_query '{"name":"Check Crate"}'
    tool "stats" 'fps' stats '{}'
    tool "screenshot" 'blank false.*"mimeType":"image/png"' screenshot '{"path":"/tmp/voidmcp-check.png"}'
    tool "image_check" 'image_check: PASS' image_check '{"path":"/tmp/voidmcp-check.png"}'
    tool "stop" 'stopped (game closed)' stop '{}'
    tool "bench" 'BENCH templar_valley .*fps_avg=' bench '{"kind":"ride","quality":"medium","frames":120,"size":"1280x720"}'
fi

echo "voidmcp-check: $n steps, session in $LOG"
timeout 1800 $RUN "$SERVER" --root . < "$LOG/in.jsonl" > "$LOG/out.jsonl" 2> "$LOG/err.log" || echo "voidmcp-check: the server ended with exit $? (see err.log)"
fail=0
for i in $(seq "$n"); do
    line="$(tr -d '\r' < "$LOG/out.jsonl" | grep "^{\"jsonrpc\":\"2.0\",\"id\":$i,")"
    text="$(sed -n 's/^.*"type":"text","text":"\(.*\)$/\1/p' <<<"$line" | sed 's/"},\{0,1\}{\{0,1\}.*$//; s/"}\],"isError".*$//' | cut -c1-160)"
    if [ -n "$line" ] && ! grep -q '"isError":true\|"error":{' <<<"$line" && grep -q "${WANT[i]}" <<<"$line"; then
        printf '%2d PASS %-26s %s\n' "$i" "${NAMES[i]}" "${text%%\\n*}"
    else
        printf '%2d FAIL %-26s %s\n' "$i" "${NAMES[i]}" "$(cut -c1-1200 <<<"${line:-no answer}")"; fail=1
    fi
done
[ $fail = 0 ] && echo "voidmcp-check: OK" || { echo "voidmcp-check: FAIL"; exit 1; }
