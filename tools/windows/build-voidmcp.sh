#!/usr/bin/env bash
# Build voidmcp.exe (the MCP server, docs/ai/MCP.md) into the engine folder,
# where `make voidmcp` puts the Linux one, with the SDL DLLs it needs.
#
#   bash tools/windows/build-voidmcp.sh [--game]          on Windows, in Git Bash
#   bash tools/windows/build-voidmcp.sh --cross [--game]  on Linux, to run under Wine
#                                                         (tools/windows/voidmcp-check.sh)
#
# --game also builds templar_valley.exe with the Makefile's -o:speed: the game
# the play, screenshot and bench tools use.
# --cross compiles with Odin's Windows release as ODIN_ROOT and links with zig's
# MinGW lld, as tools/windows/package-windows.sh does (pinned inputs from
# tools/windows/fetch-deps.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
ODIN="${ODIN:-odin}"
CROSS=0; GAME=0
for a in "$@"; do
    case "$a" in
        --cross) CROSS=1 ;;
        --game) GAME=1 ;;
        *) echo "usage: build-voidmcp.sh [--cross] [--game]" >&2; exit 2 ;;
    esac
done
ODIN="$ODIN" sh tools/odin-version.sh

if [ $CROSS = 1 ]; then
    bash tools/windows/fetch-deps.sh >/dev/null
    DEPS="${VE_WIN_DEPS:-${XDG_CACHE_HOME:-$HOME/.cache}/voidengine/win-deps}"
    ZIG="$DEPS/zig/zig"; ODIN_WIN="$DEPS/odin-windows"
    S2="$DEPS/sdl/SDL2-2.32.10"; SI="$DEPS/sdl/SDL2_image-2.8.12"; SM="$DEPS/sdl/SDL2_mixer-2.8.2"
    W="$(mktemp -d)"
    trap 'rm -rf "$W"' EXIT
    mkdir -p "$W/sdk" "$W/crt"
    # stand-ins for what an MSVC-ABI object names (see package-windows.sh)
    printf 'int _fltused = 0;\n__asm__(".globl __chkstk\\n__chkstk:\\n jmp ___chkstk_ms\\n");\n' > "$W/winstub.c"
    CG="$ODIN_WIN/vendor/cgltf/src"
    "$ZIG" cc -target x86_64-windows-gnu -O2 -c "$CG/cgltf.c" -I"$CG" -o "$W/cgltf.o"
    for l in LIBCMT OLDNAMES cgltf; do "$ZIG" ar rcs "$W/crt/lib$l.a"; done
    build() { # package, exe name, odin flags
        local obj="$W/obj-$2"
        mkdir -p "$obj"
        ODIN_ROOT="$ODIN_WIN" "$ODIN" build "$1" -build-mode:obj -target:windows_amd64 $3 \
            -windows-sdk-root:"$W/sdk" -out:"$obj/$2"
        "$ZIG" cc -target x86_64-windows-gnu -O2 -Wl,--subsystem,console -L"$W/crt" -o "$ROOT/$2.exe" \
            "$obj"/*.obj "$W/winstub.c" "$S2/lib/x64/SDL2.lib" "$SI/lib/x64/SDL2_image.lib" "$SM/lib/x64/SDL2_mixer.lib" \
            "$W/cgltf.o" -lkernel32 -luser32 -lbcrypt -lole32 -ladvapi32 -lshell32 -lntdll -lws2_32 -lwinmm \
            -lapi-ms-win-core-synch-l1-2-0
    }
    VOIDMCP_FLAGS=-o:minimal
    DLLS=("$S2/lib/x64/SDL2.dll" "$SI/lib/x64/SDL2_image.dll" "$SM/lib/x64/SDL2_mixer.dll")
else
    build() { "$ODIN" build "$1" -out:"$2.exe" $3; }
    VOIDMCP_FLAGS=-debug
    V="$("$ODIN" root | tr -d '\r')/vendor/sdl2"
    DLLS=("$V"/*.dll "$V"/image/*.dll "$V"/mixer/*.dll)
fi
# a running .exe cannot be overwritten but can be renamed, so a client that has
# the server open does not stop the build (it keeps the old one until restarted)
if [ -f voidmcp.exe ]; then mv -f voidmcp.exe voidmcp-old.exe || { echo "close the MCP client that runs voidmcp.exe, then try again" >&2; exit 1; }; fi
build tools/voidmcp voidmcp "$VOIDMCP_FLAGS"
[ $GAME = 0 ] || build examples/templar_valley templar_valley -o:speed
for d in "${DLLS[@]}"; do [ -f "$(basename "$d")" ] || cp "$d" .; done
ls -l voidmcp.exe SDL2*.dll
[ $GAME = 0 ] || ls -l templar_valley.exe
echo "build-voidmcp: OK"
