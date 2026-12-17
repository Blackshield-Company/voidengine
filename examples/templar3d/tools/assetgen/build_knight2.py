# K2 knight -> engine GLB: King joint names, CMU motion-capture clips retargeted,
# a Blade joint for the drawn sword, a Ride clip, textures resized / atlased,
# the Templar kit (templar_gear.py: surcoat, great helm, heater shield on a Shield joint,
# the shield carried in the clips), LOD1 + LOD2 meshes in the same file.
#   blender -b --factory-startup --python build_knight2.py -- OUT.glb [--preview DIR CLIP,CLIP] [--only CLIP,CLIP]
import bpy, sys, os, math, json, re
sys.path.insert(0, os.path.dirname(__file__))
from vk_lib import *
import mocap_retarget as mr

argv = sys.argv[sys.argv.index("--") + 1:]
OUT = argv[0]
PREVIEW = argv[argv.index("--preview") + 1] if "--preview" in argv else None
PREVIEW_CLIPS = argv[argv.index("--preview") + 2].split(",") if PREVIEW else []
ONLY = set(argv[argv.index("--only") + 1].split(",")) if "--only" in argv else None
# Inputs (not in the repo, see README.md): VE_ASSET_SRC holds glb/k2.glb and
# assets/k2_sketchfab/textures; K_TEX_OUT is the texture work directory.
SRC = os.environ.get("VE_ASSET_SRC", os.path.join(os.path.dirname(os.path.abspath(__file__)), "src"))
K2_GLB = os.path.join(SRC, "glb", "k2.glb")
TEX_SRC = os.path.join(SRC, "assets", "k2_sketchfab", "textures")
TEX_OUT = os.environ.get("K_TEX_OUT", os.path.join(os.path.dirname(os.path.abspath(OUT)), "work", "knight_tex"))
os.makedirs(TEX_OUT, exist_ok=True)
STATS = {}
TUNE = json.loads(argv[argv.index("--tune") + 1]) if "--tune" in argv else {}

reset()
arm, objs, _ = import_glb(K2_GLB)
arm.name = "Knight"; arm.data.name = "Knight"
meshes = [o for o in objs if o.type == "MESH"]
for o in meshes:
    keep = o.data.uv_layers.active.name
    for l in [l for l in o.data.uv_layers if l.name != keep]:
        o.data.uv_layers.remove(l)
    o.data.uv_layers[0].active_render = True

# ---------------------------------------------------------------- joint names (the King's)
K2_TO_KING = {"_rootJoint": "Root", "spine": "Hips", "spine_01": "Hips", "spine.001": "Abdomen", "spine.002": "Torso",
              "spine.003": "Chest", "spine.004": "Neck", "head": "Head"}
for s in "LR":
    K2_TO_KING.update({f"shoulder.{s}": f"Shoulder.{s}", f"upper_arm.{s}": f"UpperArm.{s}", f"forearm.{s}": f"LowerArm.{s}",
                       f"hand.{s}": f"Wrist.{s}", f"thigh.{s}": f"UpperLeg.{s}", f"shin.{s}": f"LowerLeg.{s}",
                       f"foot.{s}": f"Foot.{s}", f"toe.{s}": f"Toe.{s}"})
    for kf, kk in (("f_index", "Index"), ("f_middle", "Middle"), ("f_ring", "Ring"), ("f_pinky", "Pinky"), ("thumb", "Thumb")):
        for i in (1, 2, 3):
            K2_TO_KING[f"{kf}.0{i}.{s}"] = f"{kk}{i}.{s}"
renames = {}
for b in arm.data.bones:
    base = b.name if b.name in K2_TO_KING else re.sub(r"_\d+$", "", b.name)
    renames[b.name] = K2_TO_KING.get(base, base)
for o in meshes:
    for vg in o.vertex_groups:
        if vg.name in renames: vg.name = renames[vg.name]
for b in list(arm.data.bones):
    b.name = renames[b.name]

# ---------------------------------------------------------------- boot skinning symmetric
# The source's right boot leather is weighted to heel.02.R / Toe.R only (no Foot.R), the
# left one to Foot.L / heel.02.L / Toe.L: the engine's ground IK found the right sole on the
# sabaton 1.07 cm higher than the left and held the left foot planted longer (a limp).
# The right boot takes the mirrored weights of the nearest left-boot vertex.
from mathutils.kdtree import KDTree
def _mirror_name(n):
    return n[:-2] + (".R" if n.endswith(".L") else ".L") if n[-2:] in (".L", ".R") else n
for o in meshes:
    if o.data.materials[0].name != "FootLeather": continue
    mw = o.matrix_world
    co = [mw @ v.co for v in o.data.vertices]
    left = [i for i, c in enumerate(co) if c.x > 0.02]
    kd = KDTree(len(left))
    for k, i in enumerate(left): kd.insert(co[i], k)
    kd.balance()
    gname = {g.index: g.name for g in o.vertex_groups}
    groups_of = [{gname[g.group]: g.weight for g in v.groups if g.weight > 0} for v in o.data.vertices]
    moved, worst = 0, 0.0
    for i, c in enumerate(co):
        if c.x >= -0.02: continue
        _, k, dist = kd.find(V((-c.x, c.y, c.z)))
        worst = max(worst, dist)
        src = groups_of[left[k]]
        for g in list(o.vertex_groups):
            if g.name in groups_of[i]: g.remove([i])
        for n, w in src.items():
            m = _mirror_name(n)
            g = o.vertex_groups.get(m) or o.vertex_groups.new(name=m)
            g.add([i], w, "REPLACE")
        moved += 1
    STATS["boot_weights_mirrored"] = {"verts": moved, "worst_match_m": round(worst, 4)}
    print("BOOT right weights mirrored from the left:", moved, "verts, worst match %.4f m" % worst)

# ---------------------------------------------------------------- Blade joint: the sword leaves the scabbard
bpy.context.view_layer.objects.active = arm
bpy.ops.object.mode_set(mode="EDIT")
eb = arm.data.edit_bones
sw = eb["sword"]
bl = eb.new("Blade")
bl.head, bl.tail, bl.roll = sw.head.copy(), sw.tail.copy(), sw.roll
bl.parent = eb["Wrist.R"]
bl.use_deform = True
bpy.ops.object.mode_set(mode="OBJECT")
for o in meshes:
    if o.data.materials[0].name == "Type_Xiiia_Texture":
        g = o.vertex_groups.get("sword")
        g.name = "Blade"
STATS["joints"] = len(arm.data.bones)
print("KNIGHT joints", len(arm.data.bones))

# sword geometry in the Blade rest frame: long axis, guard, pommel
sword_obj = [o for o in meshes if o.data.materials[0].name == "Type_Xiiia_Texture"][0]
import numpy as np
P = np.array([list(sword_obj.matrix_world @ v.co) for v in sword_obj.data.vertices])
c = P.mean(axis=0); U, S_, Vt = np.linalg.svd(P - c); ax = Vt[0]
t = (P - c) @ ax
# blade end = the thin end: cross-section width near each end
def width(sel): return np.linalg.norm((P[sel] - c) - np.outer(t[sel], ax), axis=1).max()
lo, hi = t.min(), t.max(); L = hi - lo
w_lo = width(t < lo + 0.15 * L); w_hi = width(t > hi - 0.15 * L)
STATS["sword_len"] = float(L)
print("SWORD len %.3f w_lo %.3f w_hi %.3f" % (L, w_lo, w_hi))
# guard = widest slice along the axis
bins = np.linspace(lo, hi, 60); wid = []
for a0, a1 in zip(bins[:-1], bins[1:]):
    sel = (t >= a0) & (t < a1)
    wid.append(width(sel) if sel.sum() > 3 else 0)
gi = int(np.argmax(wid)); guard_t = (bins[gi] + bins[gi + 1]) / 2
tip_sign = 1 if (hi - guard_t) > (guard_t - lo) else -1   # the blade is the long side of the guard
pommel_t = lo if tip_sign > 0 else hi
grip_t = guard_t - tip_sign * 0.06   # a hand's width behind the guard
SW_AX = V((ax * tip_sign).tolist()); SW_GRIP = V((c + ax * grip_t).tolist())
print("SWORD guard_t %.3f pommel_t %.3f tip_sign %d" % (guard_t, pommel_t, tip_sign))

# grip: Blade world matrix when drawn = hand_world @ GRIP
bpy.context.view_layer.update()
B = arm.data.bones
hand_rest = B["Wrist.R"].matrix_local.copy()
h3 = hand_rest.to_3x3()
hand_dir = (h3 @ V((0, 1, 0))).normalized()
knuck = (B["Index1.R"].head_local - B["Pinky1.R"].head_local).normalized()  # pinky -> index
palm_n = hand_dir.cross(knuck).normalized()
# palm faces the thumb side curl; pick the sign that points from the knuckles toward the thumb tip side
thumb = B["Thumb1.R"].head_local
mid = (B["Index1.R"].head_local + B["Pinky1.R"].head_local) / 2
if (thumb - mid).dot(palm_n) < 0: palm_n = -palm_n
g_along = TUNE.get("g_along", 0.085); g_palm = TUNE.get("g_palm", 0.035)
grip_pt = B["Wrist.R"].head_local + hand_dir * g_along + palm_n * g_palm
# sword axis (tip direction) in the hand: along the knuckle line, tilted forward a little
tip_dir = (knuck * math.cos(math.radians(TUNE.get("g_tilt", 15))) + hand_dir * math.sin(math.radians(TUNE.get("g_tilt", 15)))).normalized()
blade_rest = B["Blade"].matrix_local.copy()
rot = SW_AX.rotation_difference(tip_dir).to_matrix()
# twist about the axis so the edge lines up with the knuckles (flat of the blade faces the palm)
roll = TUNE.get("g_roll", 0.0)
rot = M.Rotation(math.radians(roll), 3, tip_dir) @ rot
# world transform that moves the sword from its rest place into the hand: x' = rot (x - SW_GRIP) + grip_pt
Wmove = M.Translation(grip_pt) @ rot.to_4x4() @ M.Translation(-SW_GRIP)
W_drawn_rest = Wmove @ blade_rest
GRIP = hand_rest.inverted() @ W_drawn_rest

# ---------------------------------------------------------------- clips
CLIPS = {
    # locomotion (in place, looped)
    "Idle":        dict(trial="139_02", f0=150, f1=750, loop=True, speed=0.9, heading="mean"),
    # Walk / Run: whole gait cycles (loop windows picked by the smallest joint mismatch between the
    # first and last frame: 3.0 / 4.9 deg; the old 96-222 / 40-112 windows were 126 of ~134 and 72 of
    # ~90 source frames, 9.7 / 28.2 deg, and the seam fix bent one leg's step: a limp), then made
    # left/right symmetric (sym: averaged with the mirrored half-cycle-shifted pose)
    "Walk":        dict(trial="02_01", f0=104, f1=237, loop=True, speed=0.9, heading="travel", travel_dir="fwd", sym=True),
    "Run":         dict(trial="09_02", f0=38, f1=128, loop=True, speed=0.88, heading="travel", travel_dir="fwd", sym=True),
    "Run_Back":    dict(trial="143_39", f0=300, f1=420, loop=True, speed=0.9, heading="travel", travel_dir="back"),
    "Run_Left":    dict(trial="143_40", f0=200, f1=320, loop=True, speed=0.9, heading="travel", travel_dir="left"),
    "Run_Right":   dict(trial="143_40", f0=200, f1=320, loop=True, speed=0.9, heading="travel", travel_dir="right", mirror=True),
    "Turn_Left":   dict(trial="69_16", f0=210, f1=420, loop=False, inplace=False, speed=0.9, heading="first"),
    "Turn_Right":  dict(trial="69_16", f0=210, f1=420, loop=False, inplace=False, speed=0.9, heading="first", mirror=True),
    # sword
    "Idle_Sword":  dict(trial="02_07", f0=2140, f1=2250, loop=True, speed=0.6, heading="mean", sword="drawn", abduct=0),
    "Sword_Slash": dict(trial="02_07", f0=72, f1=240, loop=False, inplace=False, speed=0.92, heading="first", sword="drawn", abduct=0),
    "Sword_Slash_2": dict(trial="02_07", f0=1416, f1=1540, loop=False, inplace=False, speed=0.92, heading="first", sword="drawn", abduct=0),
    "Block":       dict(trial="02_07", f0=60, f1=110, loop=False, inplace=False, speed=0.8, heading="first", sword="drawn", abduct=0),
    "HitRecieve":  dict(trial="77_09", f0=212, f1=242, loop=False, inplace=False, speed=0.8, heading="first"),
    "Death":       dict(trial="90_18", f0=50, f1=240, loop=False, inplace=False, speed=1.0, heading="first"),
    # horse
    "Mount":       dict(trial="40_06", f0=230, f1=420, loop=False, inplace=False, speed=1.0, heading="first"),
    "Dismount":    dict(trial="40_06", f0=1660, f1=1800, loop=False, inplace=False, speed=1.0, heading="first"),
}

# ---------------------------------------------------------------- the ride pose (on CMU 132_38, a seated straddle)
RIDE = dict(thigh_flex=52, thigh_open=30, shin_back=14, shin_out=10, foot_out=14, foot_up=8,
            arm_fwd=(0.17, -0.42, -0.89), fore=(-0.38, -0.88, -0.28),
            sword_back=-38, sword_out=12, tasset=0.55, spine_keep=0.5)
RIDE.update(TUNE.get("ride", {}))


def _swing(rest_rot, target_dir):
    d0 = (rest_rot @ V((0, 1, 0))).normalized()
    return d0.rotation_difference(V(target_dir).normalized()).to_matrix() @ rest_rot


def _rx(d): return M.Rotation(math.radians(d), 3, "X")
def _ry(d): return M.Rotation(math.radians(d), 3, "Y")
def _rz(d): return M.Rotation(math.radians(d), 3, "Z")


def ride_override(rt_, tg, i, N):
    r = RIDE; wr = rt_.poser.world_rest_rot
    for s, sg in (("L", 1), ("R", -1)):
        th = _rx(-r["thigh_flex"]) @ _ry(-sg * r["thigh_open"]) @ V((0, 0, -1))
        tg[f"UpperLeg.{s}"] = _swing(wr(f"UpperLeg.{s}"), th)
        sh = _rx(r["shin_back"]) @ _ry(-sg * r["shin_out"]) @ V((0, 0, -1))
        tg[f"LowerLeg.{s}"] = _swing(wr(f"LowerLeg.{s}"), sh)
        ft = _rz(sg * r["foot_out"]) @ _rx(r["foot_up"]) @ V((0, -1, 0))
        tg[f"Foot.{s}"] = _swing(wr(f"Foot.{s}"), ft)
        tg[f"Toe.{s}"] = _swing(wr(f"Toe.{s}"), ft)
        a = V(r["arm_fwd"]); a.x *= sg
        tg[f"UpperArm.{s}"] = _swing(wr(f"UpperArm.{s}"), a)
        fo = V(r["fore"]); fo.x *= sg
        tg[f"LowerArm.{s}"] = _swing(wr(f"LowerArm.{s}"), fo)
        tg[f"Wrist.{s}"] = _swing(wr(f"Wrist.{s}"), fo)
        q = tg[f"UpperLeg.{s}"].to_quaternion() @ wr(f"UpperLeg.{s}").to_quaternion().inverted()
        tg[f"hangerplate.{s}"] = Q().slerp(q, r["tasset"]).to_matrix() @ wr(f"hangerplate.{s}")
    # keep part of the captured torso sway, upright otherwise
    for n in ("Hips", "Abdomen", "Torso", "Chest", "Neck", "Head", "Shoulder.L", "Shoulder.R"):
        q = (tg[n] @ wr(n).inverted()).to_quaternion()
        tg[n] = Q().slerp(q, r["spine_keep"]).to_matrix() @ wr(n)
    tg["sword"] = _ry(r["sword_out"]) @ _rx(r["sword_back"]) @ wr("sword")


CLIPS["Ride"] = dict(trial="132_38", f0=0, f1=179, loop=True, speed=0.5, heading="mean", lock_feet=False,
                     hips_fixed=True, override=ride_override, abduct=0, curl=55, curl_l=55)

# King clip names with a close mocap match, and aliases for the King-only ones (NOTES.md)
CLIPS.update({
    "Wave":        dict(trial="143_25", f0=370, f1=570, loop=False, inplace=False, speed=0.95, heading="first"),
    "Punch_Right": dict(trial="143_23", f0=110, f1=190, loop=False, inplace=False, speed=0.9, heading="first"),
    "Punch_Left":  dict(trial="143_23", f0=110, f1=190, loop=False, inplace=False, speed=0.9, heading="first", mirror=True),
    "Kick_Right":  dict(trial="74_03", f0=170, f1=262, loop=False, inplace=False, speed=0.9, heading="first"),
    "Kick_Left":   dict(trial="74_03", f0=170, f1=262, loop=False, inplace=False, speed=0.9, heading="first", mirror=True),
    "Interact":    dict(trial="143_10", f0=110, f1=235, loop=False, inplace=False, speed=0.95, heading="first"),
    "Roll":        dict(trial="127_23", f0=80, f1=240, loop=False, inplace=False, speed=1.0, heading="travel", travel_dir="fwd"),
    # get up from the ground (ragdoll recovery): lying on the back, lying face down
    "GetUp_Back":  dict(trial="139_18", f0=120, f1=600, loop=False, inplace=False, speed=1.0, heading="first"),
    "GetUp_Front": dict(trial="140_01", f0=220, f1=560, loop=False, inplace=False, speed=1.0, heading="first"),
})
ALIASES = {"Idle_Neutral": "Idle", "HitRecieve_2": "HitRecieve", "Idle_Gun": "Idle_Sword", "Gun_Shoot": "Sword_Slash_2",
           "Idle_Gun_Shoot": "Sword_Slash_2", "Idle_Gun_Pointing": "Block", "Run_Shoot": "Run"}
for a, src_name in ALIASES.items():
    CLIPS[a] = dict(CLIPS[src_name])
CLIPS.update(TUNE.get("clips", {}))
for k, v in TUNE.get("clip_patch", {}).items():
    CLIPS[k].update(v)

rt = mr.Retargeter(arm, blade=True)
rt.grip = GRIP
if "thumb_axis" in TUNE: rt.thumb_axis = tuple(TUNE["thumb_axis"])
rt.sw_axis_local = blade_rest.to_3x3().inverted() @ SW_AX
rt.sw_grip_local = blade_rest.inverted() @ SW_GRIP
# left fist centre relative to the left wrist (wrist local)
hl = B["Wrist.L"].matrix_local
hd_l = (hl.to_3x3() @ V((0, 1, 0))).normalized()
kn_l = (B["Index1.L"].head_local - B["Pinky1.L"].head_local).normalized()
pn_l = hd_l.cross(kn_l).normalized()
mid_l = (B["Index1.L"].head_local + B["Pinky1.L"].head_local) / 2
if (B["Thumb1.L"].head_local - mid_l).dot(pn_l) < 0: pn_l = -pn_l
gp_l = B["Wrist.L"].head_local + hd_l * g_along + pn_l * g_palm
rt.grip_off_l = hl.to_3x3().inverted() @ (gp_l - B["Wrist.L"].head_local)
made = {}
for name, spec in CLIPS.items():
    if ONLY and name not in ONLY: continue
    act, info = rt.make_clip(name, spec)
    made[name] = info
    print("CLIP", name, json.dumps(info))
STATS["clips_info"] = made


# ---------------------------------------------------------------- preview strips
def render_strip(dirp, clip, n=8, views=("side", "front")):
    sc = bpy.context.scene
    sc.render.engine = "BLENDER_WORKBENCH"
    sc.display.shading.light = "STUDIO"; sc.display.shading.color_type = "MATERIAL"
    sc.render.resolution_x = 360; sc.render.resolution_y = 480
    cam = bpy.data.objects.get("vkcam") or bpy.data.objects.new("vkcam", bpy.data.cameras.new("vkcam"))
    if cam.name not in sc.collection.objects: sc.collection.objects.link(cam)
    sc.camera = cam; cam.data.lens = 35
    act = bpy.data.actions[clip]; set_action(arm, act)
    f0, f1 = act.frame_range
    files = []
    for vn in views:
        row = []
        for k in range(n):
            f = int(round(f0 + (f1 - f0) * k / max(n - 1, 1)))
            sc.frame_set(f)
            hp = arm.matrix_world @ arm.pose.bones["Hips"].head
            ctr = V((hp.x, hp.y, 0.95))
            d = {"side": V((4.2, 0, 0)), "front": V((0, -4.2, 0)), "q34": V((3, -3, 0.3))}[vn]
            cam.location = ctr + d
            cam.rotation_euler = (ctr - cam.location).to_track_quat("-Z", "Y").to_euler()
            fn = os.path.join(dirp, f"_{clip}_{vn}_{k}.png")
            sc.render.filepath = fn
            bpy.ops.render.render(write_still=True)
            row.append(fn)
        files.append(row)
    out = os.path.join(dirp, f"{clip}.png")
    args = []
    for row in files:
        args += ["("] + row + ["+append", ")"]
    magick(*args, "-append", "-resize", "50%", out)
    for row in files:
        for fn in row: os.remove(fn)
    print("STRIP", out)


if PREVIEW:
    os.makedirs(PREVIEW, exist_ok=True)
    floor = bpy.data.objects.new("floor", bpy.data.meshes.new("floor"))
    import bmesh
    bm = bmesh.new(); bmesh.ops.create_grid(bm, x_segments=10, y_segments=10, size=3); bm.to_mesh(floor.data)
    bpy.context.scene.collection.objects.link(floor)
    for cn in PREVIEW_CLIPS:
        if ":" in cn:
            # still: CLIP:FRAME:VIEW:DIST:Z
            parts = cn.split(":")
            clip, fr, vn = parts[0], int(parts[1]), parts[2]
            dist = float(parts[3]) if len(parts) > 3 else 2.2; cz = float(parts[4]) if len(parts) > 4 else 1.1
            sc = bpy.context.scene; sc.render.engine = "BLENDER_WORKBENCH"
            sc.display.shading.light = "STUDIO"; sc.display.shading.color_type = "MATERIAL"
            sc.render.resolution_x = 900; sc.render.resolution_y = 900
            cam = bpy.data.objects.get("vkcam") or bpy.data.objects.new("vkcam", bpy.data.cameras.new("vkcam"))
            if cam.name not in sc.collection.objects: sc.collection.objects.link(cam)
            sc.camera = cam; cam.data.lens = 50
            set_action(arm, bpy.data.actions[clip]); sc.frame_set(fr)
            hp = arm.matrix_world @ arm.pose.bones["Hips"].head
            ctr = V((hp.x, hp.y, cz))
            if len(parts) > 5: ctr = arm.matrix_world @ arm.pose.bones[parts[5]].head
            d = {"side": V((1, 0, 0)), "front": V((0, -1, 0)), "q34": V((0.7, -0.7, 0.15)), "q34r": V((-0.7, -0.7, 0.15)), "back": V((0, 1, 0)), "top": V((0.01, -0.3, 1))}[vn].normalized() * dist
            cam.location = ctr + d
            cam.rotation_euler = (ctr - cam.location).to_track_quat("-Z", "Y").to_euler()
            sc.render.filepath = os.path.join(PREVIEW, f"still_{clip}_{fr}_{vn}.png")
            bpy.ops.render.render(write_still=True)
            continue
        if cn in bpy.data.actions: render_strip(PREVIEW, cn)
    json.dump(STATS, open(os.path.join(PREVIEW, "stats.json"), "w"), indent=1)
    sys.exit(0)


# ---------------------------------------------------------------- textures: resize + atlas
set_action(arm, None)
for pb in arm.pose.bones:
    pb.matrix_basis = M.Identity(4)
bpy.context.scene.frame_set(0)

def mesh_area(o):
    return sum(p.area for p in o.data.polygons)

# the Templar kit (templar_gear.py): the source's helmet and plume go before the texture plan,
# the gear itself is made after it (its textures are generated, not atlased)
import templar_gear as tg
PRE_MAT = {o.name: o.data.materials[0].name for o in meshes}
meshes = tg.remove_helmet(meshes, lambda o: PRE_MAT[o.name])

def uv_bounds(o):
    uv = o.data.uv_layers.active
    us = [d.uv for d in uv.data]
    return min(u.x for u in us), min(u.y for u in us), max(u.x for u in us), max(u.y for u in us)

by_mat = {}
for o in meshes:
    by_mat.setdefault(o.data.materials[0].name, []).append(o)
info = []
for mn, os_ in by_mat.items():
    b = [uv_bounds(o) for o in os_]
    inside = all(x0 > -0.002 and y0 > -0.002 and x1 < 1.002 and y1 < 1.002 for x0, y0, x1, y1 in b)
    info.append((sum(mesh_area(o) for o in os_), mn, inside))
info.sort(reverse=True)
N_BIG = int(os.environ.get("K_BIG", "6"))
big = [mn for a, mn, ins in info if mn != "FeatherRed"][:N_BIG]
rest = [(mn, ins) for a, mn, ins in info if mn not in big and mn != "FeatherRed"]
atl = [mn for mn, ins in rest if ins]
single1k = [mn for mn, ins in rest if not ins]
groups = [atl[i:i + 4] for i in range(0, len(atl), 4)]
STATS["tex_plan"] = {"2k": big, "atlas_2k_of_1k_tiles": groups, "1k": single1k, "kept": ["FeatherRed 512 PNG"]}
print("TEXPLAN", json.dumps(STATS["tex_plan"]))
KINDS = (("baseColor", 85, "gray50"), ("metallicRoughness", 80, "rgb(0,200,0)"), ("normal", 88, "rgb(128,128,255)"))

# PBR fixes on the source maps (the asset marks its leather and padding fully metallic,
# and its plate base colour is darker than steel's measured reflectance):
#  leather / cloth: metallic 0, roughness remapped into the dielectric range
#  plate / mail:    base colour raised toward iron/steel F0 (~0.56 linear, sRGB ~0.77)
PBR_LEATHER = {"FootLeather", "GauntletLeather", "GloveLeatherRight", "ScabbardLeather", "Belt"}
PBR_CLOTH = {"Padding"}
PBR_STEEL = {"ArmMetal": 1.33, "BaseMetal": 1.40, "EdgeReins": 1.30, "GauntletMetal": 1.33, "GorgetMetal": 1.35,
             "HingeMetal": 1.30, "HolsterMetal": 1.35, "LeftShoulderMetal": 1.34, "legArmor": 1.34,
             "TorsoArmorHanger": 1.28, "TorsoMetal": 1.34, "ChainMail": 1.25, "ChainMail.001": 1.25}
TEX_FIX = os.path.join(TEX_OUT, "pbrfix")
os.makedirs(TEX_FIX, exist_ok=True)
STATS["pbr_fix"] = {"leather": sorted(PBR_LEATHER), "cloth": sorted(PBR_CLOTH), "steel_base_scale": PBR_STEEL}


def tex_src(mn, kind):
    src = os.path.join(TEX_SRC, f"{mn}_{kind}.png")
    fix = None
    if kind == "metallicRoughness" and mn in PBR_LEATHER:
        fix = ["-channel", "B", "-evaluate", "set", "0", "+channel", "-channel", "G", "-evaluate", "multiply", "0.40",
               "-evaluate", "add", "50%", "+channel"]          # rough 0.5 + 0.4 r, metal 0
    elif kind == "metallicRoughness" and mn in PBR_CLOTH:
        fix = ["-channel", "B", "-evaluate", "set", "0", "+channel", "-channel", "G", "-evaluate", "multiply", "0.12",
               "-evaluate", "add", "84%", "+channel"]          # rough 0.84 + 0.12 r
    elif kind == "baseColor" and mn in PBR_STEEL:
        fix = ["-evaluate", "multiply", str(PBR_STEEL[mn])]
    if fix is None:
        return src
    out = os.path.join(TEX_FIX, f"{mn}_{kind}.png")
    if not os.path.exists(out) or os.path.getmtime(out) < os.path.getmtime(__file__):
        magick(src, *fix, out)
    return out

def load_img(path, noncolor):
    im = bpy.data.images.load(path, check_existing=False)
    if noncolor: im.colorspace_settings.name = "Non-Color"
    return im

for mn in big + single1k:
    size = 2048 if mn in big else 1024
    imgs = {}
    for kind, q, _ in KINDS:
        out = os.path.join(TEX_OUT, f"{mn}_{kind}.jpg")
        magick(tex_src(mn, kind), "-resize", f"{size}x{size}", "-strip", "-quality", q, out)
        imgs[kind] = load_img(out, kind != "baseColor")
    canon_material(bpy.data.materials[mn], imgs["baseColor"], imgs["metallicRoughness"], imgs["normal"])

def tile(mn_list, i, kind, fill):
    return (["(", tex_src(mn_list[i], kind), "-resize", "1024x1024!", ")"] if i < len(mn_list)
            else ["(", "-size", "1024x1024", f"xc:{fill}", ")"])

for gi, grp in enumerate(groups):
    mat = bpy.data.materials[grp[0]].copy(); mat.name = f"Atlas{gi + 1}"
    imgs = {}
    for kind, q, fill in KINDS:
        out = os.path.join(TEX_OUT, f"atlas{gi + 1}_{kind}.jpg")
        magick("(", *tile(grp, 0, kind, fill), *tile(grp, 1, kind, fill), "+append", ")",
               "(", *tile(grp, 2, kind, fill), *tile(grp, 3, kind, fill), "+append", ")", "-append", "-strip", "-quality", q, out)
        imgs[kind] = load_img(out, kind != "baseColor")
    canon_material(mat, imgs["baseColor"], imgs["metallicRoughness"], imgs["normal"])
    for ti, mn in enumerate(grp):
        u0, v0 = 0.5 * (ti % 2), 0.5 - 0.5 * (ti // 2)
        for o in by_mat[mn]:
            for d in o.data.uv_layers.active.data:
                d.uv = (d.uv.x * 0.5 + u0, d.uv.y * 0.5 + v0)
            o.data.materials[0] = mat
for m in list(bpy.data.materials):
    if m.users == 0: bpy.data.materials.remove(m)
for im in list(bpy.data.images):
    if im.users == 0: bpy.data.images.remove(im)
STATS["materials"] = sorted({o.data.materials[0].name for o in meshes})

# ---------------------------------------------------------------- Templar kit
meshes, gear, gear_mat = tg.build(arm, meshes, lambda o: PRE_MAT.get(o.name), os.path.join(TEX_OUT, "templar"),
                                  magick, canon_material, load_img, STATS)
for g in gear:
    meshes.append(g)
    by_mat.setdefault(gear_mat[g.name], []).append(g)
tg.bake_carry(arm, {a.name: a for a in bpy.data.actions}, action_fcurves, STATS)
print("KNIGHT templar kit", json.dumps(STATS["templar_gear"]), "carry", STATS["shield_carry"])

# ---------------------------------------------------------------- LODs
SMALL = {"Screw", "BeltsBucklesSmall", "HingeMetal", "ScabbardRing", "HolsterMetal", "BeltsBucklesTorso", "Ridges"}
LOD2_DROP = {"Screw", "BeltsBucklesSmall", "HingeMetal", "ScabbardRing", "HolsterMetal", "Ridges", "TorsoArmorHanger", "Padding"}
orig_mat = {}
for mn, os_ in by_mat.items():
    for o in os_: orig_mat[o.name] = mn
lods = {0: [], 1: [], 2: []}
for o in list(meshes):
    mn = orig_mat[o.name]
    tag = mn.replace(".", "_")
    if mn == "FeatherRed":
        r1, r2 = 1.0, 1.0
    elif mn in tg.GEAR_LOD:
        r1, r2 = tg.GEAR_LOD[mn]
    elif mn in SMALL:
        r1, r2 = 0.1, 0.03
        if mn in ("BeltsBucklesSmall", "HingeMetal"):
            # thousands of tiny rivets and buckles: half of them is invisible from 1 m
            d = decimate_copy(o, 0.5, o.name + "_d")
            bpy.data.objects.remove(o, do_unlink=True); o = d
            o.parent = arm
    else:
        r1, r2 = float(os.environ.get("K_R1", "0.3")), float(os.environ.get("K_R2", "0.075"))
    lods[1].append(decimate_copy(o, r1, f"LOD1_{tag}"))
    if mn not in LOD2_DROP:
        lods[2].append(decimate_copy(o, r2, f"LOD2_{tag}"))
    o.name = f"LOD0_{tag}"; o.data.name = o.name
    lods[0].append(o)
for l in (1, 2):
    for c in lods[l]:
        c.parent = arm
        for m in c.modifiers:
            if m.type == "ARMATURE": m.object = arm
for l in (0, 1, 2):
    STATS[f"tris_lod{l}"] = sum(tris(o) for o in lods[l])
print("KNIGHT tris", [STATS[f"tris_lod{l}"] for l in (0, 1, 2)])

# ---------------------------------------------------------------- export
import struct
js = export_glb(OUT, [arm] + lods[0] + lods[1] + lods[2])
d = open(OUT, "rb").read(); jl = struct.unpack("<I", d[12:16])[0]; js = json.loads(d[20:20 + jl])
for m in js.get("materials", []):
    if m.get("name") == "FeatherRed":
        m["alphaMode"] = "MASK"; m["alphaCutoff"] = 0.4; m["doubleSided"] = True
rest = d[20 + jl:]
raw = json.dumps(js, separators=(",", ":")).encode(); raw += b" " * ((4 - len(raw) % 4) % 4)
open(OUT, "wb").write(struct.pack("<III", 0x46546C67, 2, 20 + len(raw) + len(rest)) + struct.pack("<II", len(raw), 0x4E4F534A) + raw + rest)
STATS["clips"] = {a["name"]: None for a in js.get("animations", [])}
STATS["skin_joints"] = [len(s["joints"]) for s in js.get("skins", [])]
STATS["generator"] = js["asset"]["generator"]
STATS["mb"] = round(os.path.getsize(OUT) / 1e6, 2)
print("KNIGHT export", STATS["mb"], "MB", len(STATS["clips"]), "clips", STATS["skin_joints"])
json.dump(STATS, open(OUT + ".stats.json", "w"), indent=1)
print("KNIGHT OK")
