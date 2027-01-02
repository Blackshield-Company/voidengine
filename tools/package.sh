#!/bin/sh
# Package a game made from the engine templates (run from the game's root;
# its Makefile `package` target calls this).
#
#   package.sh --name NAME [--version V] [--engine PATH] [--out dist] [--check] [--smoke-steps N] [--pack]
#   package.sh --windows --name NAME [--title T] [...]   (Windows x64 zip, cross-built:
#                                                         tools/windows/package-windows.sh)
#
# Linux x86_64: a release build, then dist/NAME-V-linux-x86_64/ with the
# executable, assets/, scenes/ and prefabs/ (when present), README/LICENSE/ASSETS files when present, the
# licenses of the engine and of its built-in font (Noto Sans), packed as a
# reproducible .tar.gz (sorted entries, fixed times, numeric owner) with a
# .sha256 beside it. The executable links the system SDL2, SDL2_mixer and
# SDL2_image (standard on desktop Linux). --check unpacks the archive into a
# temp dir and runs `NAME --smoke N` (default 120) from a different working directory, so
# a package that cannot find its assets fails here instead of on a player's
# machine. --pack puts assets/, scenes/ and prefabs/ into one assets/data.vpak (the
# engine's asset_pack.odin; the game mounts it at start through
# game_enter_dir), built and verified with the engine's vpak tool.
set -eu
NAME=""; VERSION=dev; ENGINE=""; OUT=dist; CHECK=0; SMOKE=120; PACK=0
for a in "$@"; do
    if [ "$a" = "--windows" ]; then
        HERE=$(cd "$(dirname "$0")" && pwd)
        for b in "$@"; do shift; [ "$b" = "--windows" ] || set -- "$@" "$b"; done
        exec bash "$HERE/windows/package-windows.sh" "$@"
    fi
done
while [ $# -gt 0 ]; do
    case "$1" in
        --name) NAME=$2; shift 2 ;;
        --version) VERSION=$2; shift 2 ;;
        --engine) ENGINE=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --check) CHECK=1; shift ;;
        --smoke-steps) SMOKE=$2; shift 2 ;;
        --pack) PACK=1; shift ;;
        *) echo "package: unknown argument $1" >&2; exit 2 ;;
    esac
done
[ -n "$NAME" ] || { echo "usage: package.sh --name NAME [--version V] [--engine PATH] [--out DIR] [--check] [--smoke-steps N]" >&2; exit 2; }
[ -n "$ENGINE" ] || ENGINE=$(cd "$(dirname "$0")/.." && pwd)
[ -d assets ] || { echo "package: run from the game root (no assets/ here)" >&2; exit 1; }
ODIN=${ODIN:-odin}
ODIN="$ODIN" sh "$ENGINE/tools/odin-version.sh" > /dev/null || exit 1 # the pinned Odin (ODIN_STRICT=0: warn only)
PKG=$NAME-$VERSION-linux-x86_64
STAGE=$OUT/$PKG
rm -rf "$STAGE" "$OUT/$PKG.tar.gz"
mkdir -p "$STAGE"
"$ODIN" build . -collection:voidengine="$ENGINE/src" -o:speed -out:"$STAGE/$NAME"
if [ $PACK = 1 ]; then
    VPAK=$(mktemp -d)/vpak
    "$ODIN" build "$ENGINE/tools/vpak" -o:speed -out:"$VPAK" >/dev/null
    mkdir -p "$STAGE/assets"
    DIRS=assets; [ -d scenes ] && DIRS="$DIRS scenes"; [ -d prefabs ] && DIRS="$DIRS prefabs"
    "$VPAK" build "$STAGE/assets/data.vpak" . $DIRS
    "$VPAK" verify "$STAGE/assets/data.vpak" >/dev/null
    rm -rf "$(dirname "$VPAK")"
else
    cp -R assets "$STAGE/assets"
    [ -d scenes ] && cp -R scenes "$STAGE/scenes"
    [ -d prefabs ] && cp -R prefabs "$STAGE/prefabs"
fi
for f in README.md LICENSE LICENSE.txt ASSETS.md; do [ -f "$f" ] && cp "$f" "$STAGE/"; done
cp "$ENGINE/LICENSE" "$STAGE/LICENSE-voidengine.txt"
cp "$ENGINE/src/core/fonts/OFL.txt" "$STAGE/LICENSE-NotoSans.txt" # the font compiled into every game
tar --sort=name --mtime='2026-01-01 00:00:00' --owner=0 --group=0 --numeric-owner \
    -C "$OUT" -czf "$OUT/$PKG.tar.gz" "$PKG"
( cd "$OUT" && sha256sum "$PKG.tar.gz" > "$PKG.tar.gz.sha256" )
echo "package: $OUT/$PKG.tar.gz ($(du -h "$OUT/$PKG.tar.gz" | cut -f1))"
if [ $CHECK = 1 ]; then
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    tar -C "$T" -xzf "$OUT/$PKG.tar.gz"
    ( cd / && "$T/$PKG/$NAME" --smoke "$SMOKE" ) || { echo "package: smoke from the package FAILED" >&2; exit 1; }
    echo "package: check OK (smoke from the unpacked archive, cwd /)"
fi
