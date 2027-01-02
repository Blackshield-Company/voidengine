#!/bin/sh
# fbx-to-gltf.sh — convert FBX files (Mixamo clips, characters) to GLB with
# Blender, headless. Arguments go to tools/blender/fbx_to_gltf.py:
#
#   tools/fbx-to-gltf.sh [--out DIR] [--in-place] [--fps 30] [--no-mesh] FILE.fbx|DIR ...
#
# BLENDER picks the binary (default: blender on PATH). Prints one FBX2GLTF line
# per file; exit status 1 when one failed. See docs/MIXAMO.md.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
blender=${BLENDER:-blender}
if ! command -v "$blender" >/dev/null 2>&1; then
    echo "fbx-to-gltf: Blender not found (install Blender 4.x or newer, or set BLENDER=/path/to/blender)" >&2
    exit 2
fi
out=$("$blender" -b --factory-startup --python "$here/blender/fbx_to_gltf.py" -- "$@" 2>&1) && status=0 || status=$?
printf '%s\n' "$out" | grep -E '^FBX2GLTF|Error|error:' || true
exit $status
