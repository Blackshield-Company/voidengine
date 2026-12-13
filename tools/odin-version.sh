#!/bin/sh
# Compare the Odin on PATH (or $ODIN) with the pinned release in .odin-version.
#   tools/odin-version.sh            warn on a mismatch (local builds keep going)
#   tools/odin-version.sh --strict   fail on a mismatch (CI; or ODIN_STRICT=1)
# The pin is an official release tag (dev-YYYY-MM). Its prebuilt binary prints
# "odin version dev-2026-10-nightly:84bc3fc", a source build of the same tag
# prints "odin version dev-2026-10:84bc3fc21"; both count as the pin (odin prints
# the path it was run as in place of "odin")
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ODIN="${ODIN:-odin}"
STRICT="${ODIN_STRICT:-0}"
[ "$1" = "--strict" ] && STRICT=1
PIN="$(tr -d ' \r\n' < "$ROOT/.odin-version" 2>/dev/null)"
[ -n "$PIN" ] || { echo "error: $ROOT/.odin-version is missing or empty" >&2; exit 1; }
# the Windows cross-build inputs must use the same release
if [ -f "$ROOT/tools/windows/deps.lock" ] && ! grep -q "^odin_windows|.*/download/$PIN/" "$ROOT/tools/windows/deps.lock"; then
    echo "error: tools/windows/deps.lock odin_windows is not the pinned release $PIN" >&2; exit 1
fi
FULL="$("$ODIN" version 2>/dev/null | tr -d '\r' | sed -n 's/^.* version //p' | head -1)"
TAG="$(printf '%s' "$FULL" | sed 's/:.*$//; s/-nightly$//')"
if [ -z "$FULL" ]; then
    MSG="'$ODIN version' printed nothing; the pinned toolchain is Odin $PIN (docs/TOOLCHAIN.md)"
elif [ "$TAG" != "$PIN" ]; then
    MSG="odin $FULL differs from the pinned release $PIN (docs/TOOLCHAIN.md)"
else
    echo "odin $FULL (pinned $PIN)"; exit 0
fi
if [ "$STRICT" = 1 ]; then echo "error: $MSG" >&2; exit 1; fi
echo "warning: $MSG" >&2
exit 0
