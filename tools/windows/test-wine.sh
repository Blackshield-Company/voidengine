#!/bin/bash
# Engine tests for Windows, from Linux: cross-compile the test runner
# (tests/, -target:windows_amd64), link it with zig's MinGW lld against the
# pinned SDL2 import libs (tools/windows/fetch-deps.sh) and run it under Wine
# from the engine root, like CI's Windows "Engine tests" step.
#
#   bash tools/windows/test-wine.sh [test runner args, e.g. -define:...]   (needs wine, clang)
#
# `odin test` cannot take -windows-sdk-root, so the runner is built with
# `odin build tests -build-mode:test`; Odin's own link step fails without the
# MSVC libraries, so its kept LLVM IR is compiled to objects with clang.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ENGINE=$(cd "$HERE/../.." && pwd)
ODIN="${ODIN:-odin}"
WINE="${WINE:-$(command -v wine || true)}"
[ -n "$WINE" ] || { echo "test-wine: needs Wine (wine on PATH or WINE=...)" >&2; exit 1; }
command -v clang >/dev/null || { echo "test-wine: needs clang" >&2; exit 1; }
DEPS="${VE_WIN_DEPS:-${XDG_CACHE_HOME:-$HOME/.cache}/voidengine/win-deps}"
bash "$HERE/fetch-deps.sh" >/dev/null
SDL="$DEPS/sdl"; ZIG="$DEPS/zig/zig"; ODIN_WIN="$DEPS/odin-windows"
S2="$SDL/SDL2-2.32.10"; SI="$SDL/SDL2_image-2.8.12"; SM="$SDL/SDL2_mixer-2.8.2"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/sdk" "$W/obj" "$W/crt" "$W/run"

# 1) the test runner as LLVM IR (-windows-sdk-root must come before -build-mode:test)
( cd "$W/obj" && ODIN_ROOT="$ODIN_WIN" "$ODIN" build "$ENGINE/tests" -windows-sdk-root:"$W/sdk" -build-mode:test \
    -target:windows_amd64 -o:minimal -keep-temp-files -linker:lld -out:"$W/obj/voidengine-test.exe" > "$W/odin.log" 2>&1 ) || true
ls "$W"/obj/*.ll >/dev/null 2>&1 || { cat "$W/odin.log"; exit 1; }
grep -q "Error:" "$W/odin.log" && { grep -A3 "Error:" "$W/odin.log" | head -40; exit 1; }
# 2) objects
ls "$W"/obj/*.ll | xargs -P 2 -I{} sh -c 'clang --target=x86_64-pc-windows-msvc -O1 -Wno-override-module -c "$1" -o "${1%.ll}.obj"' _ {}
# 3) link (as tools/windows/package-windows.sh)
printf 'int _fltused = 0;\n__asm__(".globl __chkstk\\n__chkstk:\\n jmp ___chkstk_ms\\n");\n' > "$W/winstub.c"
CG="$ODIN_WIN/vendor/cgltf/src"
"$ZIG" cc -target x86_64-windows-gnu -O2 -c "$CG/cgltf.c" -I"$CG" -o "$W/cgltf.o"
for l in LIBCMT OLDNAMES cgltf; do "$ZIG" ar rcs "$W/crt/lib$l.a"; done
"$ZIG" cc -target x86_64-windows-gnu -O1 -Wl,--subsystem,console -L"$W/crt" -o "$W/run/voidengine-test.exe" \
    "$W"/obj/*.obj "$W/winstub.c" "$S2/lib/x64/SDL2.lib" "$SI/lib/x64/SDL2_image.lib" "$SM/lib/x64/SDL2_mixer.lib" "$W/cgltf.o" \
    -lkernel32 -luser32 -lbcrypt -lole32 -ladvapi32 -lshell32 -lntdll -lws2_32 -lwinmm -lopengl32 -lgdi32 \
    -lapi-ms-win-core-synch-l1-2-0 2>&1 | grep -v "^warning" || true
[ -f "$W/run/voidengine-test.exe" ] || { echo "test-wine: link failed" >&2; exit 1; }
cp "$S2/lib/x64/SDL2.dll" "$SI/lib/x64/SDL2_image.dll" "$SM/lib/x64/SDL2_mixer.dll" "$W/run/"
# 4) run from the engine root (tests read examples/... relative to it); no
#    winedbg, whose crash dialog would hold a crashed run open
export WINEPREFIX="${WINEPREFIX:-$DEPS/wineprefix}" WINEDEBUG="${WINEDEBUG:--all}" WINEDLLOVERRIDES="mscoree,mshtml,winedbg.exe="
[ -d "$WINEPREFIX/drive_c" ] || timeout 300 "$(dirname "$WINE")/wineboot" -i >/dev/null 2>&1 || true
rc=0
( cd "$ENGINE" && timeout 1500 "$WINE" "$W/run/voidengine-test.exe" "$@" ) > "$W/run.log" 2>&1 || rc=$?
grep -av "not a conformant Vulkan" "$W/run.log" | sed 's/\x1b\[[0-9;]*m//g' | grep -aE "\[(ERROR|FATAL)\]|Finished|out of range" | head -60
[ $rc -eq 0 ] || { echo "test-wine: FAILED (rc=$rc)" >&2; exit 1; }
echo "test-wine: OK"
