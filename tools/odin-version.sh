#!/bin/sh
# Compare the Odin on PATH (or $ODIN) with the pinned release in .odin-version.
# Every build goes through this first (engine Makefile: check, test, build,
# samples; game Makefiles: build, release, check), so a wrong compiler stops
# with what to do instead of an obscure compile or link error later.
#
#   tools/odin-version.sh               a mismatch is an error (the default)
#   ODIN_STRICT=0 tools/odin-version.sh a mismatch is a warning and the build goes on
#   tools/odin-version.sh --strict      always an error (CI), whatever ODIN_STRICT says
#
# The pin is an official release tag (dev-YYYY-MM). Its prebuilt binary prints
# "odin version dev-2026-10-nightly:84bc3fc", a source build of the same tag
# prints "odin version dev-2026-10:84bc3fc21"; both count as the pin (odin prints
# the path it was run as in place of "odin")
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ODIN="${ODIN:-odin}"
STRICT="${ODIN_STRICT:-1}"
[ "$1" = "--strict" ] && STRICT=1
PIN="$(tr -d ' \r\n' < "$ROOT/.odin-version" 2>/dev/null)"
[ -n "$PIN" ] || { echo "error: $ROOT/.odin-version is missing or empty" >&2; exit 1; }
# the Windows cross-build inputs must use the same release
if [ -f "$ROOT/tools/windows/deps.lock" ] && ! grep -q "^odin_windows|.*/download/$PIN/" "$ROOT/tools/windows/deps.lock"; then
    echo "error: tools/windows/deps.lock odin_windows is not the pinned release $PIN" >&2; exit 1
fi
URL="https://github.com/odin-lang/Odin/releases/tag/$PIN"
WHERE="$(command -v "$ODIN" 2>/dev/null)"
FULL=""
[ -n "$WHERE" ] && FULL="$("$ODIN" version 2>/dev/null | tr -d '\r' | sed -n 's/^.* version //p' | head -1)"
TAG="$(printf '%s' "$FULL" | sed 's/:.*$//; s/-nightly$//')"
if [ -n "$FULL" ] && [ "$TAG" = "$PIN" ]; then
    echo "odin $FULL (pinned $PIN)"; exit 0
fi
if [ -z "$WHERE" ]; then
    FOUND="no '$ODIN' on PATH"
elif [ -z "$FULL" ]; then
    FOUND="'$ODIN version' ($WHERE) printed no version"
else
    FOUND="odin $FULL ($WHERE)"
fi
if [ "$STRICT" = 1 ]; then
    cat >&2 <<EOF
error: Void Engine needs the pinned Odin compiler, $PIN
  found:    $FOUND
  pinned:   $PIN (the engine's .odin-version; builds, tests and CI use exactly this release)
  get it:   $URL
            Linux: odin-linux-amd64-$PIN.tar.gz, Windows: odin-windows-amd64-$PIN.zip;
            unpack, put the folder first on PATH (Linux: also run its vendor/cgltf/src/build_cgltf.sh once)
            step by step with checksums: docs/TOOLCHAIN.md in the engine ($ROOT/docs/TOOLCHAIN.md)
  or:       point make at an installed pin: make ODIN=/path/to/odin ...
  override: build with this compiler anyway (unsupported, results not comparable): ODIN_STRICT=0 make ...
EOF
    exit 1
fi
[ -n "$WHERE" ] || { echo "error: $FOUND; install Odin $PIN: $URL (docs/TOOLCHAIN.md)" >&2; exit 1; }
echo "warning: odin: $FOUND is not the pinned release $PIN; building anyway because ODIN_STRICT=0 (get the pin: $URL)" >&2
exit 0
