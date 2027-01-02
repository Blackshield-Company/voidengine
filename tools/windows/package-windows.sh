#!/usr/bin/env bash
# Cross-build the Windows x64 package of a game made from the engine templates,
# on Linux (run from the game's root; `make package-windows` calls this).
#
#   package-windows.sh --name NAME [--title T] [--version V] [--engine PATH]
#                      [--out dist] [--dev] [--check] [--smoke-steps N] [--pack]
#
# Release (default): -o:speed, GUI subsystem (no console window).
# --dev:             -o:minimal, console subsystem (stdout visible).
#
# 1. Odin compiles the game to Windows objects (-target:windows_amd64) with
#    ODIN_ROOT pointed at Odin's Windows release of the same tag, whose vendor/
#    tree has the Windows .lib files (cgltf).
# 2. zig's MinGW lld links them against the import libs from SDL's official
#    -VC devel zips, plus a version resource (and windows/icon.ico if the game
#    has one).
# 3. dist/NAME-V-windows-x86_64/ gets the exe, the SDL2, SDL2_image and
#    SDL2_mixer DLLs, assets/, scenes/ and prefabs/ (when present), README/LICENSE/ASSETS,
#    the licenses of the engine and of its built-in font (Noto Sans), THIRD_PARTY_NOTICES.txt and licenses/, then a
#    deterministic zip (fixed times, sorted entries) and its .sha256.
# --pack puts assets/, scenes/ and prefabs/ into one assets/data.vpak (as tools/package.sh).
# --check runs `NAME.exe --smoke N` (default 120) from the unpacked zip under
#    Wine (wine on PATH or $WINE), from a different working directory, with a
#    throwaway prefix in the deps cache.
# Inputs come from tools/windows/fetch-deps.sh (pinned, checksum-verified,
# cached in ${VE_WIN_DEPS:-~/.cache/voidengine/win-deps}).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAME=""; TITLE=""; VERSION=dev; ENGINE=""; OUT=dist; DEV=0; CHECK=0; SMOKE=120; PACK=0
while [ $# -gt 0 ]; do
    case "$1" in
        --name) NAME=$2; shift 2 ;;
        --title) TITLE=$2; shift 2 ;;
        --version) VERSION=$2; shift 2 ;;
        --engine) ENGINE=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --dev) DEV=1; shift ;;
        --check) CHECK=1; shift ;;
        --smoke-steps) SMOKE=$2; shift 2 ;;
        --pack) PACK=1; shift ;;
        *) echo "package-windows: unknown argument $1" >&2; exit 2 ;;
    esac
done
[ -n "$NAME" ] || { echo "usage: package-windows.sh --name NAME [--title T] [--version V] [--engine PATH] [--out DIR] [--dev] [--check] [--smoke-steps N]" >&2; exit 2; }
[ -n "$TITLE" ] || TITLE=$NAME
[ -n "$ENGINE" ] || ENGINE="$(cd "$HERE/../.." && pwd)"
ENGINE="$(cd "$ENGINE" && pwd)"
[ -d assets ] || { echo "package-windows: run from the game root (no assets/ here)" >&2; exit 1; }
ODIN="${ODIN:-odin}"
ODIN="$ODIN" sh "$ENGINE/tools/odin-version.sh" > /dev/null || exit 1 # the pinned Odin (ODIN_STRICT=0: warn only)
DEPS="${VE_WIN_DEPS:-${XDG_CACHE_HOME:-$HOME/.cache}/voidengine/win-deps}"

bash "$HERE/fetch-deps.sh" >/dev/null
SDL="$DEPS/sdl"; ZIG="$DEPS/zig/zig"; ODIN_WIN="$DEPS/odin-windows"
S2="$SDL/SDL2-2.32.10"; SI="$SDL/SDL2_image-2.8.12"; SM="$SDL/SDL2_mixer-2.8.2"
for f in "$S2/lib/x64/SDL2.lib" "$SI/lib/x64/SDL2_image.lib" "$SM/lib/x64/SDL2_mixer.lib" "$ODIN_WIN/vendor/cgltf/src/cgltf.c"; do
    [ -f "$f" ] || { echo "package-windows: missing $f (run tools/windows/fetch-deps.sh)" >&2; exit 1; }
done

if [ $DEV = 1 ]; then SUBSYS=console; SUFFIX=-dev; OPT=-o:minimal
else SUBSYS=windows; SUFFIX=; OPT=-o:speed; fi
PKG="$NAME-$VERSION-windows-x86_64$SUFFIX"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/sdk" "$WORK/obj"

# 1) the game as Windows objects (empty -windows-sdk-root: nothing links here)
ODIN_ROOT="$ODIN_WIN" "$ODIN" build . -collection:voidengine="$ENGINE/src" \
    -build-mode:obj -target:windows_amd64 $OPT \
    -windows-sdk-root:"$WORK/sdk" -out:"$WORK/obj/$NAME"

# 2) two symbols an MSVC-ABI object expects from the MSVC CRT, given to MinGW
cat > "$WORK/winstub.c" << 'C'
int _fltused = 0;
__asm__(".globl __chkstk\n__chkstk:\n jmp ___chkstk_ms\n");
C

# 3) version resource. FILEVERSION wants four numbers: the leading digits of
#    VERSION (1.0.0-rc1 -> 1,0,0,0; dev -> 0,0,0,0)
IFS=. read -r V1 V2 V3 V4 <<<"$(sed -E 's/^v//; s/[^0-9.].*$//' <<<"$VERSION")" || true
NUMS="${V1:-0},${V2:-0},${V3:-0},${V4:-0}"
ICONLINE=""
[ -f windows/icon.ico ] && ICONLINE="1 ICON \"$(pwd)/windows/icon.ico\""
sed -e "s|@NUMS@|$NUMS|g" -e "s|@VERSION@|$VERSION|g" -e "s|@TITLE@|$TITLE|g" \
    -e "s|@NAME@|$NAME|g" -e "s|@ICONLINE@|$ICONLINE|g" \
    "$HERE/game.rc.in" > "$WORK/game.rc"
"$ZIG" rc /fo "$WORK/game.res" -- "$WORK/game.rc"

# 4) link with zig's MinGW lld (-o:minimal writes one .obj per package, so take
#    them all). The GUI build still enters at main (mainCRTStartup).
# cgltf is compiled from its source in Odin's vendor tree (the shipped
# cgltf.lib is an MSVC build that wants the MSVC CRT). The Odin object still
# names cgltf.lib, LIBCMT and OLDNAMES as default libs, so empty archives
# stand in for those names.
CG="$ODIN_WIN/vendor/cgltf/src"
"$ZIG" cc -target x86_64-windows-gnu -O2 -c "$CG/cgltf.c" -I"$CG" -o "$WORK/cgltf.o"
mkdir -p "$WORK/crt"
for l in LIBCMT OLDNAMES cgltf; do "$ZIG" ar rcs "$WORK/crt/lib$l.a"; done
ENTRY=()
[ $SUBSYS = windows ] && ENTRY=(-Wl,--entry=mainCRTStartup)
"$ZIG" cc -target x86_64-windows-gnu -O2 -Wl,--subsystem,$SUBSYS "${ENTRY[@]}" \
    -L"$WORK/crt" -o "$WORK/$NAME.exe" "$WORK"/obj/*.obj "$WORK/winstub.c" "$WORK/game.res" \
    "$S2/lib/x64/SDL2.lib" "$SI/lib/x64/SDL2_image.lib" "$SM/lib/x64/SDL2_mixer.lib" \
    "$WORK/cgltf.o" \
    -lkernel32 -luser32 -lbcrypt -lole32 -ladvapi32 -lshell32 -lntdll -lws2_32 -lwinmm
python3 -I "$HERE/pe-normalize.py" "$WORK/$NAME.exe" >/dev/null

# 5) package
STAGE="$OUT/$PKG"
rm -rf "$STAGE" "$OUT/$PKG.zip"; mkdir -p "$STAGE/licenses"
cp "$WORK/$NAME.exe" "$S2/lib/x64/SDL2.dll" "$SI/lib/x64/SDL2_image.dll" "$SM/lib/x64/SDL2_mixer.dll" "$STAGE/"
if [ $PACK = 1 ]; then
    "$ODIN" build "$ENGINE/tools/vpak" -o:speed -out:"$WORK/vpak" >/dev/null
    mkdir -p "$STAGE/assets"
    DIRS=(assets); [ -d scenes ] && DIRS+=(scenes); [ -d prefabs ] && DIRS+=(prefabs)
    "$WORK/vpak" build "$STAGE/assets/data.vpak" . "${DIRS[@]}" >/dev/null
    "$WORK/vpak" verify "$STAGE/assets/data.vpak" >/dev/null
else
    cp -R assets "$STAGE/assets"
    [ -d scenes ] && cp -R scenes "$STAGE/scenes"
    [ -d prefabs ] && cp -R prefabs "$STAGE/prefabs"
fi
for f in README.md LICENSE LICENSE.txt ASSETS.md; do [ -f "$f" ] && cp "$f" "$STAGE/"; done
cp "$ENGINE/LICENSE" "$STAGE/LICENSE-voidengine.txt"
cp "$ENGINE/src/core/fonts/OFL.txt" "$STAGE/LICENSE-NotoSans.txt" # the font compiled into every game
cp "$HERE/THIRD_PARTY_NOTICES.txt" "$STAGE/"
cp "$S2/LICENSE.txt" "$STAGE/licenses/SDL2-LICENSE.txt"
cp "$SI/LICENSE.txt" "$STAGE/licenses/SDL2_image-LICENSE.txt"
cp "$SM/LICENSE.txt" "$STAGE/licenses/SDL2_mixer-LICENSE.txt"
cp "$HERE"/licenses/*.txt "$STAGE/licenses/"; rm -f "$STAGE/licenses/PROVENANCE.txt"
( cd "$OUT" && python3 -I - "$PKG" << 'PY'
import os, sys, zipfile
name = sys.argv[1]
with zipfile.ZipFile(name + ".zip", "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
    for root, dirs, files in os.walk(name):
        dirs.sort()
        for f in sorted(files):
            p = os.path.join(root, f)
            i = zipfile.ZipInfo(p.replace(os.sep, "/"), (2026, 1, 1, 0, 0, 0))
            i.compress_type = zipfile.ZIP_DEFLATED
            i.external_attr = 0o644 << 16
            with open(p, "rb") as fh:
                z.writestr(i, fh.read())
PY
)
( cd "$OUT" && sha256sum "$PKG.zip" > "$PKG.zip.sha256" )
echo "package-windows: $OUT/$PKG.zip ($(du -h "$OUT/$PKG.zip" | cut -f1), $SUBSYS subsystem)"

if [ $CHECK = 1 ]; then
    WINE="${WINE:-$(command -v wine || true)}"
    [ -n "$WINE" ] || { echo "package-windows: --check needs Wine (wine on PATH or WINE=...)" >&2; exit 1; }
    T="$(mktemp -d)"
    trap 'rm -rf "$WORK" "$T"' EXIT
    ( cd "$T" && unzip -q "$OLDPWD/$OUT/$PKG.zip" )
    export WINEPREFIX="${WINEPREFIX:-$DEPS/wineprefix}" WINEDEBUG="${WINEDEBUG:--all}" WINEDLLOVERRIDES="mscoree,mshtml="
    [ -d "$WINEPREFIX/drive_c" ] || timeout 300 "$(dirname "$WINE")/wineboot" -i >/dev/null 2>&1 || true
    rc=0
    ( cd / && timeout 600 "$WINE" "$T/$PKG/$NAME.exe" --smoke "$SMOKE" ) > "$T/wine.log" 2>&1 || rc=$?
    grep -v "not a conformant Vulkan" "$T/wine.log" | tail -5
    [ $rc -eq 0 ] || { echo "package-windows: smoke under Wine FAILED (rc=$rc)" >&2; exit 1; }
    echo "package-windows: check OK (smoke from the unpacked zip under Wine, cwd /)"
fi
