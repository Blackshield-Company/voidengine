#!/usr/bin/env bash
# compile-vk-shaders.sh — compile the vk3d GLSL shaders to SPIR-V (make vk-shaders, from any folder).
#
# Usage: tools/compile-vk-shaders.sh [output_dir]
#   output_dir defaults to the git-ignored examples/void3d/assets/shaders/built, as in the Makefile;
#   pass examples/void3d/assets/shaders to refresh the committed files after a shader change.
#
# Requires glslc (shaderc) on PATH.
set -euo pipefail

command -v glslc >/dev/null 2>&1 || { echo "error: glslc (shaderc) not found on PATH" >&2; exit 1; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$(realpath -m "${1:-$ROOT/examples/void3d/assets/shaders/built}")"

make -s -C "$ROOT" vk-shaders VK_SPV_OUT="$OUT"
echo "vk shaders compiled to $OUT"
