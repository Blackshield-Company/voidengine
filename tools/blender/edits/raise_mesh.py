# Example scripted edit for gltf_roundtrip.py --edit: lifts every mesh's
# vertices by GLTF_EDIT_LIFT metres (default 0.1) along Blender's z (glTF y).
# make blender-check uses it to prove tools/gltfcheck notices a geometry change.
import os

import bpy

lift = float(os.environ.get("GLTF_EDIT_LIFT", "0.1"))
for o in bpy.context.scene.objects:
    if o.type != "MESH":
        continue
    s = o.matrix_world.to_scale()
    for v in o.data.vertices:
        v.co.z += lift / (s.z if s.z != 0 else 1)
print("GLTFRT lift %.3f m" % lift)
