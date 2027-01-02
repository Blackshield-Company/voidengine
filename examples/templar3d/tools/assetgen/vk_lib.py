# Shared helpers for the knight / horse build scripts (Blender 5.3, run headless).
import bpy, mathutils, math, json, struct, os, subprocess

Q = mathutils.Quaternion
V = mathutils.Vector
M = mathutils.Matrix


def reset():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.context.scene.render.fps = 30


def import_glb(path):
    before = set(bpy.data.objects)
    acts_before = set(bpy.data.actions)
    bpy.ops.import_scene.gltf(filepath=path)
    objs = [o for o in bpy.data.objects if o not in before]
    acts = [a for a in bpy.data.actions if a not in acts_before]
    arm = [o for o in objs if o.type == "ARMATURE"][0]
    # the importer leaves a joint-display icosphere; drop it
    for o in list(objs):
        if o.type == "MESH" and o.name.startswith("Icosphere"):
            objs.remove(o); bpy.data.objects.remove(o, do_unlink=True)
    return arm, objs, acts


def set_action(arm, act):
    ad = arm.animation_data or arm.animation_data_create()
    for t in ad.nla_tracks:
        t.mute = True
    ad.action = act
    if act is not None and hasattr(ad, "action_slot") and len(act.slots):
        ad.action_slot = act.slots[0]


def action_fcurves(a):
    if hasattr(a, "layers") and len(a.layers):
        for l in a.layers:
            for s in l.strips:
                for cb in s.channelbags:
                    for fc in cb.fcurves:
                        yield fc
    elif hasattr(a, "fcurves"):
        for fc in a.fcurves:
            yield fc


def bone_order(arm):
    """bones parents-first"""
    out = []
    def walk(b):
        out.append(b)
        for c in b.children:
            walk(c)
    for b in arm.data.bones:
        if b.parent is None:
            walk(b)
    return out


def rot3(m):
    return m.to_3x3().normalized()


class Poser:
    """Builds pose-bone basis matrices from world-space targets.
    targets[name] = 3x3 world rotation of the bone (absolute); bones without a
    target keep their rest relation to the parent. root_pos[name] = armature
    space head position for a bone (translation)."""

    def __init__(self, arm):
        self.arm = arm
        self.order = bone_order(arm)
        self.A = arm.matrix_world.copy()
        self.Ainv = self.A.inverted()

    def solve(self, targets, root_pos=None):
        root_pos = root_pos or {}
        Mpose = {}
        basis = {}
        A3 = rot3(self.A); A3i = A3.inverted()
        for b in self.order:
            R = b.matrix_local
            if b.parent is not None:
                P = b.parent.matrix_local
                rel = P.inverted() @ R
                Mp = Mpose[b.parent.name]
                default = Mp @ rel
            else:
                rel = R
                default = R.copy()
            head = default.to_translation()
            if b.name in root_pos:
                head = root_pos[b.name]
            if b.name in targets:
                rot = A3i @ targets[b.name]  # armature space
                Mb = M.Translation(head) @ rot.to_4x4()
            else:
                Mb = default.copy()
                Mb.translation = head
            Mpose[b.name] = Mb
            if b.parent is not None:
                basis[b.name] = rel.inverted() @ Mpose[b.parent.name].inverted() @ Mb
            else:
                basis[b.name] = rel.inverted() @ Mb
        return basis, Mpose

    def world_rest_rot(self, name):
        return rot3(self.A) @ rot3(self.arm.data.bones[name].matrix_local)


def key_basis(arm, basis, frame, names=None, prev=None, loc_names=()):
    """insert keys for pose bones from basis matrices; quaternion sign continuity via prev dict"""
    for name, B in basis.items():
        if names is not None and name not in names:
            continue
        pb = arm.pose.bones[name]
        pb.rotation_mode = "QUATERNION"
        loc, q, sc = B.decompose()
        if prev is not None:
            if name in prev and prev[name].dot(q) < 0:
                q.negate()
            prev[name] = q.copy()
        pb.rotation_quaternion = q
        pb.keyframe_insert("rotation_quaternion", frame=frame, group=name)
        if name in loc_names:
            pb.location = loc
            pb.keyframe_insert("location", frame=frame, group=name)


def new_action(arm, name):
    act = bpy.data.actions.new(name)
    act.use_fake_user = True
    set_action(arm, act)
    return act


def neutralize_glb(path, generator="Blender"):
    """rewrite asset.generator (and drop asset.extras) in a GLB in place"""
    d = open(path, "rb").read()
    magic, ver, total = struct.unpack("<III", d[:12])
    jl, jt = struct.unpack("<II", d[12:20])
    js = json.loads(d[20:20 + jl])
    rest = d[20 + jl:]
    js.setdefault("asset", {})["generator"] = generator
    js["asset"].pop("extras", None)
    js["asset"].pop("copyright", None)
    for k in ("extras",):
        js.pop(k, None)
    for n in js.get("nodes", []) + js.get("meshes", []) + js.get("materials", []) + js.get("scenes", []):
        n.pop("extras", None)
    raw = json.dumps(js, separators=(",", ":")).encode()
    raw += b" " * ((4 - len(raw) % 4) % 4)
    out = struct.pack("<III", magic, ver, 12 + 8 + len(raw) + len(rest)) + struct.pack("<II", len(raw), jt) + raw + rest
    open(path, "wb").write(out)
    return js


def export_glb(path, objs, anims=True):
    for o in bpy.context.scene.objects:
        o.select_set(False)
    for o in objs:
        o.select_set(True)
    bpy.context.view_layer.objects.active = objs[0]
    bpy.ops.export_scene.gltf(filepath=path, export_format="GLB", use_selection=True, export_yup=True,
                              export_apply=False, export_animations=anims, export_animation_mode="ACTIONS",
                              export_skins=True, export_morph=True, export_image_format="AUTO",
                              export_force_sampling=True, export_optimize_animation_size=True,
                              export_extras=False, export_tangents=False, export_texcoords=True,
                              export_normals=True, export_materials="EXPORT")
    return neutralize_glb(path)


def tris(o):
    return sum(len(p.vertices) - 2 for p in o.data.polygons)


def decimate_copy(o, ratio, name):
    c = o.copy(); c.data = o.data.copy(); c.name = name; c.data.name = name
    bpy.context.scene.collection.objects.link(c)
    if ratio < 0.999:
        md = c.modifiers.new("dec", "DECIMATE")
        md.decimate_type = "COLLAPSE"; md.ratio = ratio; md.use_collapse_triangulate = True
        # decimate must run before the armature modifier
        while c.modifiers.find("dec") > 0:
            with bpy.context.temp_override(object=c, active_object=c):
                bpy.ops.object.modifier_move_up(modifier="dec")
        with bpy.context.temp_override(object=c, active_object=c, selected_objects=[c]):
            bpy.ops.object.modifier_apply(modifier="dec")
    return c


def magick(*args):
    subprocess.run(["nice", "-n", "19", "magick"] + [str(a) for a in args], check=True)


def canon_material(mat, base, mr=None, nrm=None, alpha=False):
    """clean glTF-shaped node tree: base colour, metallic-roughness (G rough, B metal), normal map"""
    mat.use_nodes = True
    nt = mat.node_tree
    nt.nodes.clear()
    out = nt.nodes.new("ShaderNodeOutputMaterial")
    bsdf = nt.nodes.new("ShaderNodeBsdfPrincipled")
    nt.links.new(bsdf.outputs[0], out.inputs[0])
    tb = nt.nodes.new("ShaderNodeTexImage"); tb.image = base
    nt.links.new(tb.outputs["Color"], bsdf.inputs["Base Color"])
    if alpha:
        nt.links.new(tb.outputs["Alpha"], bsdf.inputs["Alpha"])
    if mr is not None:
        tm = nt.nodes.new("ShaderNodeTexImage"); tm.image = mr
        sp = nt.nodes.new("ShaderNodeSeparateColor")
        nt.links.new(tm.outputs["Color"], sp.inputs[0])
        nt.links.new(sp.outputs[1], bsdf.inputs["Roughness"])
        nt.links.new(sp.outputs[2], bsdf.inputs["Metallic"])
    else:
        bsdf.inputs["Metallic"].default_value = 0.0
    if nrm is not None:
        tn = nt.nodes.new("ShaderNodeTexImage"); tn.image = nrm
        nm = nt.nodes.new("ShaderNodeNormalMap")
        nt.links.new(tn.outputs["Color"], nm.inputs["Color"])
        nt.links.new(nm.outputs["Normal"], bsdf.inputs["Normal"])
    return bsdf
