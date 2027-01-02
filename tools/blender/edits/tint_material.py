# Example scripted edit for gltf_roundtrip.py --edit: sets a material's base
# colour (linear RGB), as an artist would in the material panel.
#
#   GLTF_EDIT_MATERIAL=Blue GLTF_EDIT_COLOR=0.30,0.03,0.03 \
#     tools/gltf-roundtrip.sh roundtrip king.glb king_red.glb --edit tools/blender/edits/tint_material.py
#
# Runs with `bpy` and `scene` set by gltf_roundtrip.py.
import os

import bpy

name = os.environ.get("GLTF_EDIT_MATERIAL", "")
rgb = [float(c) for c in os.environ.get("GLTF_EDIT_COLOR", "1,1,1").split(",")]
mat = bpy.data.materials.get(name)
if mat is None:
    raise RuntimeError("no material %r (have: %s)" % (name, ", ".join(m.name for m in bpy.data.materials)))
done = False
if mat.use_nodes:
    for node in mat.node_tree.nodes:
        if node.type == "BSDF_PRINCIPLED":
            node.inputs["Base Color"].default_value = (rgb[0], rgb[1], rgb[2], 1.0)
            done = True
if not done:
    mat.diffuse_color = (rgb[0], rgb[1], rgb[2], 1.0)
print("GLTFRT tint %s -> %s" % (name, ",".join("%.3f" % c for c in rgb)))
