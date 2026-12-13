# mixamo_like_fbx.py — make a Mixamo-shaped FBX from a CC0 glTF rig, to test
# the FBX pipeline without Mixamo's (non-redistributable) files:
#
#   blender -b --factory-startup --python tools/blender/mixamo_like_fbx.py -- \
#       IN.glb CLIP OUT.fbx [--travel METRES] [--ref REF.glb]
#
# Keeps one clip, renames the bones of the Mixamo -> Quaternius table to
# "mixamorig:<Mixamo name>" (the inverse of R3D_RETARGET_MIXAMO_QUATERNIUS),
# names the take "mixamo.com" like Mixamo does, optionally adds forward root
# travel over the clip (a not-in-place locomotion clip), and exports FBX with
# leaf bones, baked keys and centimetre units, as Mixamo's files come.
# --ref also writes the renamed clip straight to glTF (before any travel):
# the reference the converted FBX must match (Blender's rest is the rig's
# bind pose, which need not be the pose of the glTF nodes, so the original
# file is not a fair reference).

import sys

import bpy

# Quaternius (King) bone -> Mixamo bone; keep in step with retarget3d.odin.
TABLE = {
    "Hips": "Hips", "Abdomen": "Spine", "Torso": "Spine1", "Chest": "Spine2", "Neck": "Neck", "Head": "Head",
    "Shoulder.L": "LeftShoulder", "UpperArm.L": "LeftArm", "LowerArm.L": "LeftForeArm", "Wrist.L": "LeftHand",
    "Shoulder.R": "RightShoulder", "UpperArm.R": "RightArm", "LowerArm.R": "RightForeArm", "Wrist.R": "RightHand",
    "UpperLeg.L": "LeftUpLeg", "LowerLeg.L": "LeftLeg", "Foot.L": "LeftFoot",
    "UpperLeg.R": "RightUpLeg", "LowerLeg.R": "RightLeg", "Foot.R": "RightFoot",
}
for side, mside in (("L", "Left"), ("R", "Right")):
    for q, m in (("Thumb", "Thumb"), ("Index", "Index"), ("Middle", "Middle"), ("Ring", "Ring"), ("Pinky", "Pinky")):
        for k in (1, 2, 3):
            TABLE["%s%d.%s" % (q, k, side)] = "%sHand%s%d" % (mside, m, k)


def main():
    argv = sys.argv[sys.argv.index("--") + 1:]
    travel = 0.0
    ref = ""
    if "--ref" in argv:
        i = argv.index("--ref")
        ref = argv[i + 1]
        del argv[i:i + 2]
    if "--travel" in argv:
        i = argv.index("--travel")
        travel = float(argv[i + 1])
        del argv[i:i + 2]
    src, clip, out = argv[0], argv[1], argv[2]
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.context.scene.render.fps = 30
    bpy.ops.import_scene.gltf(filepath=src)
    arm = next(o for o in bpy.context.scene.objects if o.type == "ARMATURE")
    keep = next((a for a in bpy.data.actions if a.name.split("|")[-1] == clip or a.name == clip), None)
    if keep is None:
        print("MIXAMO-LIKE: no clip %s in %s" % (clip, [a.name for a in bpy.data.actions]))
        sys.exit(1)
    for a in list(bpy.data.actions):
        if a != keep:
            bpy.data.actions.remove(a)
    for o in bpy.context.scene.objects:
        if o.animation_data:
            o.animation_data.action = None
    arm.animation_data_create()
    arm.animation_data.action = keep
    if hasattr(arm.animation_data, "action_slot") and len(keep.slots) > 0:
        arm.animation_data.action_slot = keep.slots[0]

    renamed = 0
    for b in arm.data.bones:
        if b.name in TABLE:
            b.name = "mixamorig:" + TABLE[b.name]  # fcurve paths follow the rename
            renamed += 1
    keep.name = "mixamo.com"
    f0, f1 = int(keep.frame_range[0]), int(keep.frame_range[1])
    bpy.context.scene.frame_start, bpy.context.scene.frame_end = f0, f1

    if ref:
        bpy.ops.export_scene.gltf(filepath=ref, export_format="GLB", export_animations=True,
                                  export_force_sampling=True, export_skins=True, export_yup=True)
        keep.name = "mixamo.com"
    if travel != 0.0:
        # forward root travel over the clip (Blender front is -y), in world space
        scene = bpy.context.scene
        pb = arm.pose.bones["mixamorig:Hips"]
        mats = []
        for f in range(f0, f1 + 1):
            scene.frame_set(f)
            mats.append(arm.matrix_world @ pb.matrix)
        inv = arm.matrix_world.inverted()
        for i, f in enumerate(range(f0, f1 + 1)):
            scene.frame_set(f)
            m = mats[i].copy()
            m.translation.y -= travel * i / max(1, f1 - f0)
            pb.matrix = inv @ m
            bpy.context.view_layer.update()
            pb.keyframe_insert("location", frame=f)
    bpy.ops.export_scene.fbx(
        filepath=out,
        use_selection=False,
        object_types={"ARMATURE", "MESH"},
        add_leaf_bones=True,
        bake_anim=True,
        bake_anim_use_all_actions=False,
        bake_anim_use_nla_strips=False,
        bake_anim_force_startend_keying=True,
        global_scale=1.0,
        apply_unit_scale=True,
        apply_scale_options="FBX_SCALE_UNITS",
    )
    print("MIXAMO-LIKE %s clip %s -> %s bones=%d renamed=%d frames=%d travel=%.2f" % (
        src.split("/")[-1], clip, out.split("/")[-1], len(arm.data.bones), renamed, f1 - f0 + 1, travel))


main()
