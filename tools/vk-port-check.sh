#!/bin/sh
# Compile every gl3d program, ported to Vulkan GLSL 450 by tools/vkport, with
# glslc (target Vulkan 1.3) and print a pass/fail baseline. The failures are
# the hand work left for the port (docs/VULKAN-PORT.md, "Shader baseline").
# Usage: tools/vk-port-check.sh [VKPORT_BIN] [DIR]     (VERBOSE=1: show errors)
set -u
BIN=${1:-./vkport}
DIR=${2:-${TMPDIR:-/tmp}/voidengine-vkport}
command -v glslc >/dev/null 2>&1 || { echo "vk-port-check: glslc not found (shaderc)"; exit 0; }
rm -rf "$DIR" && mkdir -p "$DIR" || exit 1
"$BIN" --out "$DIR" >/dev/null || exit 1
pass=0; fail=0; failed=""
for f in "$DIR"/*.vert "$DIR"/*.frag "$DIR"/*.comp; do
    [ -e "$f" ] || continue
    if err=$(glslc --target-env=vulkan1.3 -o /dev/null "$f" 2>&1); then
        pass=$((pass + 1))
    else
        fail=$((fail + 1)); failed="$failed $(basename "$f")"
        [ "${VERBOSE:-0}" = 1 ] && printf '%s\n' "$err" | head -5
    fi
done
echo "vk-port-check: $pass/$((pass + fail)) stages compile to SPIR-V (vulkan1.3)"
[ -n "$failed" ] && echo "  hand work:$failed"
exit 0
