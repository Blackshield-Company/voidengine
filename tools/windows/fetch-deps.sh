#!/usr/bin/env bash
# Fetch and verify the pinned Windows build inputs (tools/windows/deps.lock).
#   tools/windows/fetch-deps.sh
# Into ${VE_WIN_DEPS:-~/.cache/voidengine/win-deps}/: sdl/<zip dirs>,
# odin-windows/, zig/. Shared by every game; nothing here is committed.
# A download whose sha256 differs from the lock is deleted and the script fails.
# Already-extracted inputs are kept (delete the folder to re-fetch).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPS="${VE_WIN_DEPS:-${XDG_CACHE_HOME:-$HOME/.cache}/voidengine/win-deps}"
mkdir -p "$DEPS/sdl" "$DEPS/dl"

fetch() { # name -> verified file path on stdout
    local name="$1" line url sum file
    line="$(grep "^$name|" "$HERE/deps.lock")" || { echo "no pin for $name" >&2; exit 1; }
    url="$(cut -d'|' -f2 <<<"$line")"; sum="$(cut -d'|' -f3 <<<"$line")"
    file="$DEPS/dl/$(basename "$url")"
    if [ ! -f "$file" ] || ! echo "$sum  $file" | sha256sum -c --quiet - >/dev/null 2>&1; then
        curl -sSfL --retry 3 -o "$file.part" "$url"
        mv "$file.part" "$file"
    fi
    if ! echo "$sum  $file" | sha256sum -c --quiet - >&2; then
        rm -f "$file"; echo "checksum mismatch: $name ($url)" >&2; exit 1
    fi
    echo "$file"
}
untar_xz() { python3 -I -c 'import sys, tarfile; tarfile.open(sys.argv[1]).extractall(sys.argv[2], filter="tar")' "$1" "$2"; }

for n in sdl2 sdl2_image sdl2_mixer; do
    f="$(fetch $n)"
    d="$DEPS/sdl/$(basename "$f" -VC.zip | sed 's/-devel//')"
    [ -d "$d" ] || unzip -q -o "$f" -d "$DEPS/sdl"
done
if [ ! -d "$DEPS/odin-windows/vendor" ]; then
    f="$(fetch odin_windows)"
    rm -rf "$DEPS/odin-windows.tmp"; mkdir -p "$DEPS/odin-windows.tmp"
    unzip -q "$f" -d "$DEPS/odin-windows.tmp"
    src="$DEPS/odin-windows.tmp"; [ -d "$src/dist" ] && src="$src/dist"
    rm -rf "$DEPS/odin-windows"; mv "$src" "$DEPS/odin-windows"; rm -rf "$DEPS/odin-windows.tmp"
fi
if [ ! -x "$DEPS/zig/zig" ]; then
    f="$(fetch zig)"
    rm -rf "$DEPS/zig.tmp"; mkdir -p "$DEPS/zig.tmp"; untar_xz "$f" "$DEPS/zig.tmp"
    rm -rf "$DEPS/zig"; mv "$DEPS/zig.tmp"/zig-* "$DEPS/zig"; rm -rf "$DEPS/zig.tmp"
fi
rm -rf "$DEPS/dl"/*.part
echo "windows deps ready in $DEPS"
