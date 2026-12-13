#!/bin/sh
# gltf-roundtrip.sh — take a glTF model into Blender for edits and back out for
# the engine, headless. Arguments go to tools/blender/gltf_roundtrip.py:
#
#   tools/gltf-roundtrip.sh to-blend  IN.glb OUT.blend     (then edit OUT.blend in Blender)
#   tools/gltf-roundtrip.sh to-gltf   IN.blend OUT.glb
#   tools/gltf-roundtrip.sh roundtrip IN.glb OUT.glb [--edit SCRIPT.py]... [--blend KEEP.blend] [--fps N]
#
# BLENDER picks the binary (default: blender on PATH). Prints the GLTFRT lines;
# exit status 1 on a failure. Check a result with tools/gltfcheck (docs/BLENDER.md).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
blender=${BLENDER:-blender}
if ! command -v "$blender" >/dev/null 2>&1; then
    echo "gltf-roundtrip: Blender not found (install Blender 4.x or newer, or set BLENDER=/path/to/blender)" >&2
    exit 2
fi
out=$("$blender" -b --factory-startup --python "$here/blender/gltf_roundtrip.py" -- "$@" 2>&1) && status=0 || status=$?
printf '%s\n' "$out" | grep -E '^GLTFRT|Error|error:' || true
exit $status
