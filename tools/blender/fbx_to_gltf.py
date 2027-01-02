# fbx_to_gltf.py — convert FBX files (Mixamo clips and characters, or any
# FBX) to GLB for the engine, headless in Blender 4.x / 5.x:
#
#   blender -b --factory-startup --python tools/blender/fbx_to_gltf.py -- \
#       [--out DIR] [--in-place] [--fps 30] [--no-mesh] FILE.fbx|DIR ...
#
# or tools/fbx-to-gltf.sh with the same arguments. For each FBX it imports
# with automatic bone orientation off (the rest pose stays the file's), names
# the animation after the file ("Walking.fbx" gives clip "Walking": Mixamo
# calls every take "mixamo.com"), optionally makes locomotion in place (drops
# the root's horizontal motion, keeps its height), starts every clip at 0 s
# (Mixamo takes begin at frame 1), and writes FILE.glb next to
# it (or in --out) with skinning, the armature and every key sampled. A line
# per file goes to stdout:
#
#   FBX2GLTF Walking.fbx -> Walking.glb bones=65 clips=1 frames=32 fps=30 in_place=no
#
# Exit status 1 when any file failed. Mixamo files are not redistributable:
# keep them and their GLBs out of the repository (docs/MIXAMO.md).

import os
import sys

import bpy


def parse_args(argv):
    args = argv[argv.index("--") + 1:] if "--" in argv else []
    opts = {"out": "", "in_place": False, "fps": 0, "no_mesh": False, "files": []}
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--out" and i + 1 < len(args):
            opts["out"] = args[i + 1]
            i += 1
        elif a == "--in-place":
            opts["in_place"] = True
        elif a == "--fps" and i + 1 < len(args):
            opts["fps"] = int(args[i + 1])
            i += 1
        elif a == "--no-mesh":
            opts["no_mesh"] = True
        elif os.path.isdir(a):
            for name in sorted(os.listdir(a)):
                if name.lower().endswith(".fbx"):
                    opts["files"].append(os.path.join(a, name))
        else:
            opts["files"].append(a)
        i += 1
    return opts


def reset_scene():
    bpy.ops.wm.read_factory_settings(use_empty=True)


def root_bone(arm):
    roots = [b for b in arm.data.bones if b.parent is None]
    for b in roots:  # the hips, when the rig has an extra root above them
        if "hips" in b.name.lower():
            return b.name
    for b in arm.data.bones:
        if "hips" in b.name.lower():
            return b.name
    return roots[0].name if roots else ""


def make_in_place(arm, action, bone):
    # Drop the root bone's horizontal travel in world space (Blender is z up)
    # and keep its height: every frame, move the bone back over where it
    # stood at the first frame, then key its location again.
    if not bone:
        return 0
    scene = bpy.context.scene
    f0, f1 = int(action.frame_range[0]), int(action.frame_range[1])
    pb = arm.pose.bones[bone]
    mats = []
    for f in range(f0, f1 + 1):
        scene.frame_set(f)
        mats.append(arm.matrix_world @ pb.matrix)
    start = mats[0].translation.copy()
    inv = arm.matrix_world.inverted()
    for i, f in enumerate(range(f0, f1 + 1)):
        scene.frame_set(f)
        m = mats[i].copy()
        m.translation.x, m.translation.y = start.x, start.y
        pb.matrix = inv @ m
        bpy.context.view_layer.update()
        pb.keyframe_insert("location", frame=f)
    return f1 - f0 + 1


def fcurves_of(action, arm=None):
    # Blender 4.4+ keeps keys in layered actions (layers > strips > channelbags);
    # older versions have action.fcurves.
    if hasattr(action, "layers") and len(action.layers) > 0:
        out = []
        for layer in action.layers:
            for strip in layer.strips:
                if hasattr(strip, "channelbags"):
                    for bag in strip.channelbags:
                        out.extend(bag.fcurves)
        return out
    return list(getattr(action, "fcurves", []))


def convert(path, opts):
    reset_scene()
    if opts["fps"] > 0:
        bpy.context.scene.render.fps = opts["fps"]
    bpy.ops.import_scene.fbx(filepath=path, automatic_bone_orientation=False, use_anim=True)
    stem = os.path.splitext(os.path.basename(path))[0]
    arms = [o for o in bpy.context.scene.objects if o.type == "ARMATURE"]
    if not arms:
        print("FBX2GLTF %s: no armature" % os.path.basename(path))
    if opts["no_mesh"]:
        for o in list(bpy.context.scene.objects):
            if o.type == "MESH":
                bpy.data.objects.remove(o, do_unlink=True)

    # one take per file: name it after the file
    actions = [a for a in bpy.data.actions if a.users > 0 or len(bpy.data.actions) == 1]
    if len(actions) == 1:
        actions[0].name = stem
    frames = 0
    moved = 0
    for arm in arms:
        ad = arm.animation_data
        if ad is None or ad.action is None:
            continue
        act = ad.action
        frames = max(frames, int(round(act.frame_range[1] - act.frame_range[0])) + 1)
        if opts["in_place"]:
            moved += make_in_place(arm, act, root_bone(arm))
    if frames > 0:
        a0 = min(int(a.frame_range[0]) for a in bpy.data.actions)
        a1 = max(int(a.frame_range[1]) for a in bpy.data.actions)
        bpy.context.scene.frame_start, bpy.context.scene.frame_end = a0, a1

    out_dir = opts["out"] or os.path.dirname(os.path.abspath(path))
    os.makedirs(out_dir, exist_ok=True)
    out = os.path.join(out_dir, stem + ".glb")
    bpy.ops.export_scene.gltf(
        filepath=out,
        export_format="GLB",
        export_animations=True,
        export_force_sampling=True,
        export_skins=True,
        export_yup=True,
        export_apply=False,
        export_anim_slide_to_zero=True,  # Mixamo takes start at frame 1: clips start at 0 s
    )
    bones = sum(len(a.data.bones) for a in arms)
    print("FBX2GLTF %s -> %s bones=%d clips=%d frames=%d fps=%d in_place=%s" % (
        os.path.basename(path), os.path.basename(out), bones, len(bpy.data.actions), frames,
        bpy.context.scene.render.fps, ("yes (%d frames)" % moved) if opts["in_place"] else "no"))
    return os.path.exists(out)


def main():
    opts = parse_args(sys.argv)
    if not opts["files"]:
        print("usage: blender -b --factory-startup --python fbx_to_gltf.py -- [--out DIR] [--in-place] [--fps N] [--no-mesh] FILE.fbx|DIR ...")
        sys.exit(2)
    failed = 0
    for f in opts["files"]:
        try:
            if not convert(f, opts):
                failed += 1
        except Exception as e:  # keep going with the other files
            print("FBX2GLTF %s: FAILED: %s" % (os.path.basename(f), e))
            failed += 1
    sys.exit(1 if failed else 0)


main()
