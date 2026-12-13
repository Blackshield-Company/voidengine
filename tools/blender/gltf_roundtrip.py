# gltf_roundtrip.py — take a glTF model into Blender for edits and back out
# again with the settings the engine expects, headless in Blender 4.x / 5.x:
#
#   blender -b --factory-startup --python tools/blender/gltf_roundtrip.py -- MODE ...
#
#   to-blend  IN.glb OUT.blend            import (meshes, materials, skins, every
#                                         animation as an action) and save a .blend
#                                         to open and edit in Blender
#   to-gltf   IN.blend OUT.glb            export an edited .blend for the engine
#   roundtrip IN.glb OUT.glb [--edit SCRIPT.py]... [--blend KEEP.blend]
#                                         both in one go; each --edit script runs in
#                                         between (scripted edits: bpy is imported,
#                                         `scene` is the scene), --blend keeps the
#                                         edited .blend
#
# or tools/gltf-roundtrip.sh with the same arguments. Every animation survives:
# the importer leaves one action per glTF animation on the armature's NLA
# tracks, the exporter writes every action (ACTIONS mode) under its own name,
# sampled per frame, at the scene's frame rate (set to the file's sampling
# rate, 30 fps unless --fps). Bone orientation is the file's
# (bone_heuristic TEMPERANCE keeps joints where they are; the exported joint
# rotations can be expressed differently but pose the mesh the same, which is
# what tools/gltfcheck verifies). A line per step goes to stdout:
#
#   GLTFRT to-blend quaternius_king.glb -> king.blend meshes=3 bones=41 actions=24
#
# Exit status 1 on a failure.

import os
import runpy
import sys

import bpy


def parse_args(argv):
    args = argv[argv.index("--") + 1:] if "--" in argv else []
    opts = {"mode": "", "src": "", "dst": "", "edits": [], "blend": "", "fps": 30}
    pos = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--edit" and i + 1 < len(args):
            opts["edits"].append(args[i + 1])
            i += 1
        elif a == "--blend" and i + 1 < len(args):
            opts["blend"] = args[i + 1]
            i += 1
        elif a == "--fps" and i + 1 < len(args):
            opts["fps"] = int(args[i + 1])
            i += 1
        else:
            pos.append(a)
        i += 1
    if len(pos) == 3:
        opts["mode"], opts["src"], opts["dst"] = pos
    return opts


def counts():
    objs = bpy.context.scene.objects
    meshes = sum(1 for o in objs if o.type == "MESH")
    bones = sum(len(o.data.bones) for o in objs if o.type == "ARMATURE")
    return meshes, bones, len(bpy.data.actions)


def import_gltf(path, fps):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.context.scene.render.fps = fps
    bpy.ops.import_scene.gltf(filepath=path, bone_heuristic="TEMPERANCE", import_shading="NORMALS")
    # keep every action alive in the .blend even when nothing plays it
    for act in bpy.data.actions:
        act.use_fake_user = True
    if bpy.data.actions:
        a0 = min(int(a.frame_range[0]) for a in bpy.data.actions)
        a1 = max(int(a.frame_range[1]) for a in bpy.data.actions)
        bpy.context.scene.frame_start, bpy.context.scene.frame_end = a0, a1


def export_gltf(path):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    # stop the armature from also playing an active action (it would leak into the rest pose)
    for o in bpy.context.scene.objects:
        if o.animation_data is not None:
            o.animation_data.action = None
    bpy.ops.export_scene.gltf(
        filepath=path,
        export_format="GLB" if path.lower().endswith(".glb") else "GLTF_SEPARATE",
        export_animations=True,
        export_animation_mode="ACTIONS",
        export_force_sampling=True,
        export_frame_range=False,
        export_skins=True,
        export_yup=True,
        export_apply=False,
        export_anim_slide_to_zero=True,
    )
    return os.path.exists(path)


def save_blend(path):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    bpy.ops.wm.save_as_mainfile(filepath=os.path.abspath(path), compress=True)
    return os.path.exists(path)


def run_edit(script):
    runpy.run_path(script, init_globals={"bpy": bpy, "scene": bpy.context.scene}, run_name="__gltf_edit__")
    print("GLTFRT edit %s" % os.path.basename(script))


def main():
    o = parse_args(sys.argv)
    if o["mode"] not in ("to-blend", "to-gltf", "roundtrip"):
        print("usage: blender -b --factory-startup --python gltf_roundtrip.py -- "
              "to-blend IN.glb OUT.blend | to-gltf IN.blend OUT.glb | "
              "roundtrip IN.glb OUT.glb [--edit SCRIPT.py]... [--blend KEEP.blend] [--fps N]")
        sys.exit(2)
    src, dst = os.path.basename(o["src"]), os.path.basename(o["dst"])
    try:
        if o["mode"] == "to-gltf":
            bpy.ops.wm.open_mainfile(filepath=os.path.abspath(o["src"]))
        else:
            import_gltf(o["src"], o["fps"])
        for e in o["edits"]:
            run_edit(e)
        ok = True
        if o["mode"] == "to-blend":
            ok = save_blend(o["dst"])
        else:
            if o["blend"]:
                ok = save_blend(o["blend"])
            ok = ok and export_gltf(o["dst"])
    except Exception as e:
        print("GLTFRT %s %s: FAILED: %s" % (o["mode"], src, e))
        sys.exit(1)
    m, b, a = counts()
    print("GLTFRT %s %s -> %s meshes=%d bones=%d actions=%d %s" % (o["mode"], src, dst, m, b, a, "OK" if ok else "FAIL"))
    sys.exit(0 if ok else 1)


main()
