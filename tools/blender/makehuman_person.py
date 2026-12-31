# makehuman_person.py — a MakeHuman body as a .glb the engine draws: MPFB
# (MakeHuman's add-on for Blender) shapes and dresses it, this script exports
# it. Run by tools/makehuman-people.sh, which fetches both:
#
#   blender -b --python tools/blender/makehuman_person.py -- PACK NAME OUT.glb
#
# PACK is the unpacked MakeHuman system asset pack, NAME a person in
# tools/blender/people.json (sliders 0..1, assets by name). What comes out:
# one mesh on MPFB's 53-bone "game_engine" rig, 4 weights a vertex, metres,
# feet on the ground; skin hidden by clothes is gone; a material for each of
# Skin, Eyes, Brows, Lashes, Hair, Outfit and Shoes with textures of 1024
# pixels (skin 2048). No clips: retarget them (docs/MIXAMO.md).

import json
import os
import sys
import tempfile
import traceback

import bmesh
import bpy
import numpy as np
from mathutils import Matrix

HERE = os.path.dirname(os.path.abspath(__file__))
# part: asset folder, roughness, texture size, alpha cutout
PARTS = {
    "Skin":   ("skins", 0.50, 2048, False),
    "Eyes":   ("eyes", 0.12, 512, False),
    "Brows":  ("eyebrows", 0.80, 512, True),
    "Lashes": ("eyelashes", 0.80, 512, True),
    "Hair":   ("hair", 0.55, 1024, True),
    "Outfit": ("clothes", 0.85, 1024, False),
    "Shoes":  ("clothes", 0.55, 1024, False),
}


def service(name):
    for mod in sys.modules:  # bl_ext.user_default.mpfb, whatever the repository is called
        if mod.endswith(".mpfb"):
            return getattr(__import__(mod + ".services." + name.lower(), fromlist=[name]), name)
    sys.exit("makehuman_person: MPFB is not enabled in this Blender")


def mhmat(path):
    """The textures a .mhmat names: diffuse, normal and occlusion."""
    out = {}
    for line in open(path, encoding="utf-8", errors="replace"):
        w = line.split()
        if len(w) >= 2 and w[0] in ("diffuseTexture", "normalmapTexture", "aomapTexture"):
            f = os.path.join(os.path.dirname(path), w[1])
            if os.path.exists(f):
                out[w[0]] = f
    return out


def picture(src, size, tmp, name, alpha=False, orm_rough=None):
    """A scaled copy in the file format glTF should embed; with orm_rough an occlusion map becomes an ORM one."""
    img = bpy.data.images.load(src)
    if max(img.size) > size:
        img.scale(size * img.size[0] // max(img.size), size * img.size[1] // max(img.size))
    if orm_rough is not None:
        px = np.empty(len(img.pixels), dtype=np.float32)
        img.pixels.foreach_get(px)
        px = px.reshape(-1, 4)
        px[:, 1], px[:, 2], px[:, 3] = orm_rough, 0.0, 1.0
        flat = bpy.data.images.new(name, img.size[0], img.size[1])
        flat.colorspace_settings.name = "Non-Color"
        flat.pixels.foreach_set(px.ravel())
        img = flat
    img.file_format = "PNG" if alpha else "JPEG"
    path = os.path.join(tmp, name + (".png" if alpha else ".jpg"))
    img.save(filepath=path, quality=90)
    return bpy.data.images.load(path)


def orm_group():
    """The exporter reads occlusion from a node group of this name."""
    name = "glTF Material Output"
    if name not in bpy.data.node_groups:
        g = bpy.data.node_groups.new(name, "ShaderNodeTree")
        g.interface.new_socket("Occlusion", in_out="INPUT", socket_type="NodeSocketFloat")
    return bpy.data.node_groups[name]


def material(part, tex, tmp):
    _, rough, size, cutout = PARTS[part]
    m = bpy.data.materials.new(part)
    m.use_nodes = True
    nt = m.node_tree
    bsdf = next(n for n in nt.nodes if n.type == "BSDF_PRINCIPLED")
    bsdf.inputs["Metallic"].default_value = 0.0
    bsdf.inputs["Roughness"].default_value = rough
    m.use_backface_culling = not cutout  # cards are seen from both sides

    def image(img, data):
        n = nt.nodes.new("ShaderNodeTexImage")
        n.image = img
        if data:
            img.colorspace_settings.name = "Non-Color"
        return n

    base = image(picture(tex["diffuseTexture"], size, tmp, part + "_base", alpha=cutout), False)
    nt.links.new(base.outputs["Color"], bsdf.inputs["Base Color"])
    if cutout:  # alpha > 0.4 is what the exporter writes as MASK
        cut = nt.nodes.new("ShaderNodeMath")
        cut.operation, cut.inputs[1].default_value = "GREATER_THAN", 0.4
        nt.links.new(base.outputs["Alpha"], cut.inputs[0])
        nt.links.new(cut.outputs[0], bsdf.inputs["Alpha"])
    if "normalmapTexture" in tex:
        n = image(picture(tex["normalmapTexture"], size, tmp, part + "_normal"), True)
        nm = nt.nodes.new("ShaderNodeNormalMap")
        nt.links.new(n.outputs["Color"], nm.inputs["Color"])
        nt.links.new(nm.outputs["Normal"], bsdf.inputs["Normal"])
    if "aomapTexture" in tex:
        n = image(picture(tex["aomapTexture"], size, tmp, part + "_orm", orm_rough=rough), True)
        sep = nt.nodes.new("ShaderNodeSeparateColor")
        nt.links.new(n.outputs["Color"], sep.inputs["Color"])
        nt.links.new(sep.outputs["Green"], bsdf.inputs["Roughness"])
        nt.links.new(sep.outputs["Blue"], bsdf.inputs["Metallic"])
        out = nt.nodes.new("ShaderNodeGroup")
        out.node_tree = orm_group()
        nt.links.new(sep.outputs["Red"], out.inputs["Occlusion"])
    return m


def only(objs, active):
    bpy.ops.object.select_all(action="DESELECT")
    for o in objs:
        o.select_set(True)
    bpy.context.view_layer.objects.active = active


def drop_hidden(body):
    """Delete the helper geometry and the skin the clothes cover."""
    groups = {g.index: g.name for g in body.vertex_groups}
    n = len(body.data.vertices)
    gone = [True] * n
    for v in body.data.vertices:
        names = [groups[g.group] for g in v.groups if g.weight > 0]
        gone[v.index] = "body" not in names or any(x.startswith("Delete.") for x in names)
    for m in list(body.modifiers):
        if m.type == "MASK":
            body.modifiers.remove(m)
    bm = bmesh.new()
    bm.from_mesh(body.data)
    bmesh.ops.delete(bm, geom=[v for v in bm.verts if gone[v.index]], context="VERTS")
    bm.to_mesh(body.data)
    bm.free()


def main():
    pack, name, out = sys.argv[sys.argv.index("--") + 1:]
    who = json.load(open(os.path.join(HERE, "people.json"), encoding="utf-8"))[name]
    human, targets = service("HumanService"), service("TargetService")
    bpy.ops.object.select_all(action="SELECT")
    bpy.ops.object.delete()

    macro = targets.get_default_macro_info_dict()
    for k in macro:
        if k != "race" and k in who:
            macro[k] = who[k]
    macro["race"] = {r: who["race"].get(r, 0.0) for r in macro["race"]}
    body = human.create_human(macro_detail_dict=macro)
    rig = human.add_builtin_rig(body, "game_engine")

    def mhclo(folder, asset):
        return os.path.join(pack, folder, asset, asset + ".mhclo")
    wear = {
        "Eyes": (mhclo("eyes", "low-poly"), "Eyes"), "Brows": (mhclo("eyebrows", who["brows"]), "Eyebrows"),
        "Lashes": (mhclo("eyelashes", "eyelashes01"), "Eyelashes"), "Hair": (mhclo("hair", who["hair"]), "Hair"),
        "Outfit": (mhclo("clothes", who["outfit"]), "Clothes"), "Shoes": (mhclo("clothes", who["shoes"]), "Clothes"),
    }
    parts = {"Skin": body}
    for part, (path, kind) in wear.items():
        before = set(bpy.data.objects)
        human.add_mhclo_asset(path, body, asset_type=kind, subdiv_levels=0, material_type="NONE")
        parts[part] = next(o for o in bpy.data.objects if o not in before and o.type == "MESH")

    targets.bake_targets(body)
    drop_hidden(body)
    bones = {b.name for b in rig.data.bones}
    with tempfile.TemporaryDirectory() as tmp:
        for part, o in parts.items():
            if part == "Skin":
                mat = os.path.join(pack, "skins", who["skin"], who["skin"] + ".mhmat")
            elif part == "Eyes":
                mat = os.path.join(pack, "eyes", "materials", who["eyes"] + ".mhmat")
            else:
                d = os.path.dirname(wear[part][0])
                mat = os.path.join(d, next(f for f in sorted(os.listdir(d)) if f.endswith(".mhmat")))
            o.data.materials.clear()
            o.data.materials.append(material(part, mhmat(mat), tmp))
            for p in o.data.polygons:
                p.material_index = 0
            for m in list(o.modifiers):
                if m.type != "ARMATURE":
                    o.modifiers.remove(m)
            for g in list(o.vertex_groups):  # joints and helpers are groups too
                if g.name not in bones:
                    o.vertex_groups.remove(g)
            while len(o.data.uv_layers) > 1:
                o.data.uv_layers.remove(o.data.uv_layers[-1])
            o.data.uv_layers[0].name = "UVMap"
        only(parts.values(), body)
        bpy.ops.object.join()
        body.name = body.data.name = name
        only([body], body)
        bpy.ops.object.shade_smooth()
        bpy.ops.object.vertex_group_limit_total(group_select_mode="ALL", limit=4)
        bpy.ops.object.vertex_group_normalize_all(group_select_mode="ALL", lock_active=False)
        low = min(v.co.z for v in body.data.vertices)  # the soles, not the bare feet
        down = Matrix.Translation((0, 0, -low))
        for o in (rig, body):
            o.location = (0, 0, 0)
            o.data.transform(down)
        rig.name = name + "_rig"
        only([rig, body], rig)
        bpy.ops.export_scene.gltf(
            filepath=out, export_format="GLB", use_selection=True, export_yup=True, export_apply=False,
            export_animations=False, export_morph=False, export_skins=True, export_all_influences=False,
            export_influence_nb=4, export_def_bones=False, export_tangents=False, export_image_format="AUTO")
    size = os.path.getsize(out) / 1e6
    print("MAKEHUMAN %s bones=%d verts=%d -> %s (%.1f MB)" % (name, len(bones), len(body.data.vertices), out, size))


try:
    main()
except Exception:
    traceback.print_exc()
    sys.exit(1)
