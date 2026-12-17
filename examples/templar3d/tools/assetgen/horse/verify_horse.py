# Check the exported horse GLB and render preview stills from a re-import.
# blender -b --factory-startup --python verify_horse.py -- horse.glb preview_dir
import bpy, sys, os, json, struct, math
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE)); sys.path.insert(0, HERE)
from vk_lib import *
from h_anim import set_act

argv = sys.argv[sys.argv.index("--") + 1:]
GLB, PREV = os.path.abspath(argv[0]), os.path.abspath(argv[1])
os.makedirs(PREV, exist_ok=True)
REP = {}

# ------------------------------------------------------------------ JSON checks
d = open(GLB, "rb").read()
jl = struct.unpack("<I", d[12:16])[0]
raw = d[20:20 + jl]
js = json.loads(raw)
binoff = 20 + jl + 8
low = raw.decode("utf-8", "replace").lower()
REP["generator"] = js["asset"].get("generator")
REP["asset_keys"] = sorted(js["asset"].keys())
# optional word list (one per line) checked against the JSON chunk, kept outside the repo
WORDS = os.environ.get("VE_SCAN_WORDS")
REP["word_hits"] = {w: low.count(w) for w in (open(WORDS).read().split() if WORDS else []) if w.lower() in low}
REP["extras_present"] = '"extras"' in low
REP["skin_joints"] = [len(s["joints"]) for s in js["skins"]]
REP["mb"] = round(len(d) / 1e6, 2)
acc, bvs = js["accessors"], js["bufferViews"]


def read_acc(i):
    a = acc[i]; bv = bvs[a["bufferView"]]
    ncomp = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}[a["type"]]
    assert a["componentType"] == 5126
    off = binoff + bv.get("byteOffset", 0) + a.get("byteOffset", 0)
    vals = struct.unpack_from("<%df" % (ncomp * a["count"]), d, off)
    return [vals[k * ncomp:(k + 1) * ncomp] for k in range(a["count"])]


REP["clips"] = {}
for a in js["animations"]:
    t = max(acc[a["samplers"][c["sampler"]]["input"]]["max"][0] for c in a["channels"])
    REP["clips"][a["name"]] = {"seconds": round(t, 4), "channels": len(a["channels"])}
REP["materials"] = [m["name"] for m in js["materials"]]
REP["images"] = [(im.get("name"), im.get("mimeType"), bvs[im["bufferView"]]["byteLength"]) for im in js["images"]]
REP["meshes"] = {m["name"]: len(m["primitives"]) for m in js["meshes"]}
nodes = js["nodes"]
skin = js["skins"][0]
jnames = [nodes[j].get("name") for j in skin["joints"]]
REP["has_Back_joint"] = "Back" in jnames
REP["joint_names_sample"] = jnames[:6]
ibm = read_acc(skin["inverseBindMatrices"])
bi = jnames.index("Back")
Mb = M([ibm[bi][c * 4:(c + 1) * 4] for c in range(4)]).transposed()  # column-major -> row-major
REP["back_joint_rest_model_yup"] = [round(v, 4) for v in Mb.inverted().to_translation()]
# animation loop check: first vs last key per channel
loop = {}
for a in js["animations"]:
    worst = 0.0
    for c in a["channels"]:
        if c["target"]["path"] not in ("rotation", "translation"):
            continue
        out = read_acc(a["samplers"][c["sampler"]]["output"])
        if len(out) < 2:
            continue
        dv = max(abs(x - y) for x, y in zip(out[0], out[-1]))
        if c["target"]["path"] == "rotation":
            dv = min(dv, max(abs(x + y) for x, y in zip(out[0], out[-1])))
        worst = max(worst, dv)
    loop[a["name"]] = round(worst, 4)
REP["loop_first_last_max_delta"] = loop
stats_p = GLB + ".stats.json"
ST = json.load(open(stats_p)) if os.path.exists(stats_p) else {}
if "tack" in ST:
    sr = V(ST["tack"]["seat_point_rest"])
    seat_y = V((sr.x, sr.z, -sr.y))  # Blender Z-up -> glTF Y-up
    REP["seat_point_rest_model_yup"] = [round(v, 4) for v in seat_y]
    REP["seat_offset_in_Back_joint_space_gltf"] = [round(v, 4) for v in Mb @ seat_y]
    for side, stt in ST["tack"]["stirrups"].items():
        tr = V(stt["tread_center_rest"])
        REP.setdefault("stirrup_tread_in_Back_joint_space_gltf", {})[side] = [round(v, 4) for v in Mb @ V((tr.x, tr.z, -tr.y))]
print("VERIFY", json.dumps(REP, indent=1))

# ------------------------------------------------------------------ re-import + previews
reset()
arm, objs, acts = import_glb(GLB)
meshes = [o for o in objs if o.type == "MESH"]
REP["reimport"] = {"meshes": len(meshes), "actions": sorted(a.name for a in acts), "bones": len(arm.data.bones)}
for o in meshes:
    o.hide_render = not o.name.startswith("LOD0_")
sc = bpy.context.scene
eng = None
for e in ("BLENDER_EEVEE", "BLENDER_EEVEE_NEXT"):
    try:
        sc.render.engine = e; eng = e; break
    except Exception:
        pass
if os.environ.get("VERIFY_WORKBENCH"):
    eng = None
if eng is None:
    sc.render.engine = "BLENDER_WORKBENCH"
    sc.display.shading.light = "STUDIO"; sc.display.shading.color_type = "TEXTURE"
else:
    try:
        sc.eevee.taa_render_samples = 24
    except Exception:
        pass
sc.render.resolution_x = 1280; sc.render.resolution_y = 720
sc.view_settings.view_transform = "AgX" if eng else sc.view_settings.view_transform
w = bpy.data.worlds.new("w"); sc.world = w; w.use_nodes = True
w.node_tree.nodes["Background"].inputs[0].default_value = (0.42, 0.46, 0.52, 1)
w.node_tree.nodes["Background"].inputs[1].default_value = 0.9
sun = bpy.data.objects.new("sun", bpy.data.lights.new("sun", "SUN")); sc.collection.objects.link(sun)
sun.data.energy = 3.5; sun.rotation_euler = (math.radians(50), 0, math.radians(140))
bpy.ops.mesh.primitive_plane_add(size=12, location=(0, 0, 0))
gm = bpy.data.materials.new("ground"); gm.use_nodes = True
gm.node_tree.nodes["Principled BSDF"].inputs["Base Color"].default_value = (0.23, 0.21, 0.18, 1)
bpy.context.object.data.materials.append(gm)
cam = bpy.data.objects.new("cam", bpy.data.cameras.new("cam")); sc.collection.objects.link(cam); sc.camera = cam
VIEWS = {
    "side": ((7.2, -0.45, 1.05), (0, -0.45, 1.05), 50),
    "saddle34": ((1.75, -1.75, 2.35), (0, -0.28, 1.45), 50),
    "bridle34": ((1.25, -2.55, 1.95), (0.05, -1.5, 1.52), 50),
    "front": ((0.4, -5.5, 1.5), (0, -0.4, 1.15), 50),
}
key_meshes = [o for o in meshes if o.data.shape_keys and o.data.shape_keys.animation_data]


def act_named(n):
    for a in bpy.data.actions:
        if a.name == n or a.name.startswith(n + "_") or a.name.startswith(n + "."):
            return a
    return None


SHOTS = [("rest", None, 0, "side"), ("idle", "Idle", 0, "side"), ("walk_mid", "Walk", 25, "side"),
         ("trot_mid", "Trot", 33, "side"), ("canter_mid", "Canter", 10, "side"), ("gallop_mid", "Gallop", 24, "side"),
         ("saddle_bridle_34", "Idle", 0, "saddle34"), ("bridle_34", "Idle", 0, "bridle34"), ("front_idle", "Idle", 0, "front")]
if len(argv) > 2:
    SHOTS = [s for s in SHOTS if s[0] in argv[2].split(",")]
for tag, clip, fr, view in SHOTS:
    if clip is None:
        set_act(arm, None)
        for pb in arm.pose.bones:
            pb.matrix_basis = M.Identity(4)
    else:
        set_act(arm, act_named(clip))
    for o in key_meshes:
        o.data.shape_keys.animation_data.action = None
    sc.frame_set(fr)
    loc, tgt, lens = VIEWS[view]
    cam.data.lens = lens; cam.location = V(loc)
    cam.rotation_euler = (V(tgt) - V(loc)).to_track_quat("-Z", "Y").to_euler()
    sc.render.filepath = os.path.join(PREV, f"{tag}.png")
    bpy.ops.render.render(write_still=True)
    print("WROTE", sc.render.filepath)
# LOD strip
if len(argv) <= 2 or "lods" in argv[2]:
    set_act(arm, act_named("Idle")); sc.frame_set(0)
    for l in range(3):
        for o in meshes:
            o.hide_render = not o.name.startswith(f"LOD{l}_")
        loc, tgt, lens = VIEWS["saddle34"]
        cam.location = V((3.4, -3.6, 2.4)); cam.rotation_euler = (V((0, -0.45, 1.1)) - cam.location).to_track_quat("-Z", "Y").to_euler()
        sc.render.filepath = os.path.join(PREV, f"lod{l}.png")
        bpy.ops.render.render(write_still=True)
REP["render_engine"] = sc.render.engine
json.dump(REP, open(os.path.join(os.path.dirname(GLB), "work", "verify.json"), "w"), indent=1)
print("VERIFY DONE", sc.render.engine)
