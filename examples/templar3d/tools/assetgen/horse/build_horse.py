# H1 horse (Akhal-Teke, CC-BY-4.0) -> engine GLB.
#  - eyes decimated, textures downsized, body primitives joined
#  - joint DEF-spine_02 renamed "Back" (rider seat lookup)
#  - clips: Gallop / Trot / Chewing from H1, Walk / Canter retargeted from H2's motion, Idle loop
#  - tack (war saddle, saddle cloth, bridle, reins, stirrups) modelled here, skinned to the rig
#  - LOD0_/LOD1_/LOD2_ meshes on one skin
# blender -b --factory-startup --python build_horse.py -- OUT.glb [--no-tack] [--no-lod] [--blend F]
import bpy, sys, os, math, json, re, struct
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE)); sys.path.insert(0, HERE)
from vk_lib import *
import h_anim as HA
from h_anim import set_act, frame_at, qmean, world_rots, H2_TO_H1, HOOVES

argv = sys.argv[sys.argv.index("--") + 1:]
OUT = os.path.abspath(argv[0])
NO_TACK = "--no-tack" in argv
NO_LOD = "--no-lod" in argv
SAVE_BLEND = argv[argv.index("--blend") + 1] if "--blend" in argv else None
SRC = os.environ.get("VE_ASSET_SRC", os.path.join(os.path.dirname(HERE), "src"))   # see ../README.md
H1_GLB = os.path.join(SRC, "glb", "h1.glb")
H2_GLB = os.path.join(SRC, "glb", "h2.glb")
TEX_SRC = os.path.join(SRC, "assets", "h1_sketchfab", "textures")
OUTDIR = os.path.dirname(OUT)
TEX_OUT = os.path.join(OUTDIR, "work", "tex")
os.makedirs(TEX_OUT, exist_ok=True)
STATS = {"source": "h1.glb (Animal Animator, CC-BY-4.0); Walk/Canter motion from h2.glb"}


def log(*a):
    print("HORSE", *a, flush=True)


# =================================================================== import H1
reset()
sc = bpy.context.scene
arm, objs, acts = import_glb(H1_GLB)
arm.name = "Horse"; arm.data.name = "Horse"
meshes = [o for o in objs if o.type == "MESH"]
acts = {a.name: a for a in acts}
log("actions", list(acts))

# joint names: strip the importer's _NN suffix
ren = {b.name: re.sub(r"_\d+$", "", b.name) for b in arm.data.bones}


def rename_bones(ren):
    for b in list(arm.data.bones):
        if b.name in ren and ren[b.name] != b.name:
            b.name = ren[b.name]
    for o in meshes:
        for vg in o.vertex_groups:
            if vg.name in ren:
                vg.name = ren[vg.name]
    rx = re.compile(r'pose\.bones\["([^"]+)"\](.*)')
    for a in bpy.data.actions:
        for fc in action_fcurves(a):
            m = rx.match(fc.data_path)
            if m and m.group(1) in ren:
                fc.data_path = f'pose.bones["{ren[m.group(1)]}"]{m.group(2)}'


rename_bones(ren)
for a in acts.values():
    bad = {re.match(r'pose\.bones\["([^"]+)"\]', fc.data_path).group(1) for fc in action_fcurves(a)
           if fc.data_path.startswith("pose.bones")} - set(arm.data.bones.keys())
    assert not bad, (a.name, list(bad)[:4])
for o in meshes:
    missing = [vg.name for vg in o.vertex_groups if vg.name not in arm.data.bones]
    assert not missing, (o.name, missing[:4])

# ------------------------------------------------------------------ mesh names / cleanup
by_name = {o.name: o for o in meshes}
body = by_name["mesh_0.002"]; body2 = by_name["mesh_0.003"]
for o in meshes:
    log("mesh", o.name, tris(o), [m.name for m in o.data.materials], [l.name for l in o.data.uv_layers])


def uv_equal(me, a, b):
    la, lb = me.uv_layers[a].data, me.uv_layers[b].data
    return all((la[i].uv - lb[i].uv).length < 1e-5 for i in range(0, len(la), 7))


# drop UV sets that duplicate UV0 (the body maps reference texCoord 0/1/2)
for o in meshes:
    me = o.data
    names = [l.name for l in me.uv_layers]
    used = {names[0]}
    if o.data.materials and o.data.materials[0].node_tree:
        for n in o.data.materials[0].node_tree.nodes:
            if n.type == "UVMAP" and n.uv_map:
                used.add(n.uv_map)
    dup = [n for n in names[1:] if n not in used or uv_equal(me, names[0], n)]
    for n in dup:
        me.uv_layers.remove(me.uv_layers[n])
    me.uv_layers[0].active_render = True
    log("uv", o.name, "kept", [l.name for l in me.uv_layers], "used", sorted(used))
# texture nodes that pointed at a dropped duplicate UV map: point them at UV0
for mat in bpy.data.materials:
    if mat.node_tree:
        for n in mat.node_tree.nodes:
            if n.type == "UVMAP" and n.uv_map and all(n.uv_map not in o.data.uv_layers for o in meshes if mat.name in o.data.materials):
                n.uv_map = ""

# join the two body primitives (same material, same shape keys)
meshes = [o for o in meshes if o is not body2]
with bpy.context.temp_override(active_object=body, selected_editable_objects=[body, body2], object=body):
    bpy.ops.object.join()
body.name = "Body"; body.data.name = "Body"
NAMES = {"Object_10": "EyeL", "Object_12": "EyeR", "Object_14": "Lashes", "Object_16": "TailHair", "Object_18": "Tongue"}
for o in meshes:
    if o.name in NAMES:
        o.name = NAMES[o.name]; o.data.name = o.name
log("body tris", tris(body), "shape keys", [k.name for k in body.data.shape_keys.key_blocks])


def apply_decimate(o, ratio):
    md = o.modifiers.new("dec", "DECIMATE")
    md.decimate_type = "COLLAPSE"; md.ratio = ratio; md.use_collapse_triangulate = True
    while o.modifiers.find("dec") > 0:
        with bpy.context.temp_override(object=o, active_object=o):
            bpy.ops.object.modifier_move_up(modifier="dec")
    with bpy.context.temp_override(object=o, active_object=o, selected_objects=[o]):
        bpy.ops.object.modifier_apply(modifier="dec")


for n in ("EyeL", "EyeR"):
    o = bpy.data.objects[n]; t0 = tris(o)
    apply_decimate(o, 0.02)
    log("eye", n, t0, "->", tris(o))
STATS["eye_tris"] = {n: tris(bpy.data.objects[n]) for n in ("EyeL", "EyeR")}

# =================================================================== Back joint
# withers = top line over the scapula heads; loin = top line over the
# lumbosacral joint (pelvis head). The seat joint is the spine joint nearest their midpoint.
from mathutils.bvhtree import BVHTree
dg = bpy.context.evaluated_depsgraph_get()
set_act(arm, None)
for pb in arm.pose.bones:
    pb.matrix_basis = M.Identity(4)
dg.update()
bvh_rest = BVHTree.FromObject(body, dg)


def top_z(y, x=0.0, bvh=None):
    hit = (bvh or bvh_rest).ray_cast(V((x, y, 3.0)), V((0, 0, -1)))
    return hit[0].z if hit[0] is not None else None


prof = [(y / 100, top_z(y / 100)) for y in range(-90, 40)]
prof = [(y, z) for y, z in prof if z is not None]
sca = arm.data.bones["DEF-scapula.L"].head_local
withers = (sca.y, top_z(sca.y))
pel = arm.data.bones["DEF-pelvis"].head_local
loin = (pel.y, top_z(pel.y))
mid = V((0, (withers[0] + loin[0]) / 2, (withers[1] + loin[1]) / 2))
cands = ["DEF-spine_01", "DEF-spine_02", "DEF-spine_03"]
dists = {n: (arm.data.bones[n].head_local - mid).length for n in cands}
BACK_SRC = min(dists, key=dists.get)
log("withers", withers, "loin", loin, "mid", mid, "dists", dists, "->", BACK_SRC)
STATS["back"] = {"source_bone": BACK_SRC, "withers_yz": withers, "loin_yz": loin,
                 "midpoint_yz": (mid.y, mid.z), "candidate_dist": dists}
STATS["top_line"] = [(round(y, 2), round(z, 3)) for y, z in prof[::5]]

# =================================================================== clips
H1_TROT = acts["Trot"]; H1_GALLOP = acts["Run_Gallop"]; H1_CHEW = acts["Chewing"]
solver = HA.H1Solver(arm)
MAPPED = list(H2_TO_H1)
FACE_BONES = [b.name for b in arm.data.bones if HA.FACE.match(b.name)]


def snap_frame(f):
    frame_at(sc, f)
    return HA.local_snapshot(arm)


# --- trot period (the 87.5-frame clip holds 1.33 strides; trim to one stride)
set_act(arm, H1_TROT)
body_names = [b.name for b in arm.data.bones if b.name not in FACE_BONES]
s0 = snap_frame(0)
best = min(((HA.pose_dist(s0, snap_frame(f / 4), body_names), f / 4) for f in range(55 * 4, 80 * 4)), key=lambda x: x[0])
TROT_N = round(best[1])
log("trot period", best, "->", TROT_N)
STATS["trot_period_frames"] = best[1]

# --- H1 trot statistics (calibration reference)
W1 = {n: [] for n in MAPPED}; snaps = []; P1 = []
for f in range(TROT_N):
    sc.frame_set(f)
    wr = world_rots(arm, MAPPED)
    for n in MAPPED:
        W1[n].append(wr[n])
    snaps.append(HA.local_snapshot(arm))
    P1.append(arm.matrix_world @ arm.pose.bones["DEF-pelvis"].head)
W1ref = {n: qmean(v) for n, v in W1.items()}
L1 = HA.mean_local(snaps)
P1ref = sum(P1, V()) / len(P1)
# face bones: closed-mouth neutral from Chewing frame 0
set_act(arm, H1_CHEW); sc.frame_set(0)
for n in FACE_BONES:
    L1[n] = arm.pose.bones[n].matrix_basis.copy()
log("H1 trot pelvis mean", P1ref)

# --- H2 motion
h2arm, h2objs, h2acts = import_glb(H2_GLB)
for o in h2objs:
    if o.type == "MESH":
        bpy.data.objects.remove(o, do_unlink=True)
h2acts = {a.name: a for a in h2acts}
kA = h2arm.matrix_world.copy()
H2B = sorted(set(H2_TO_H1.values()))
H2C = sorted({b for ch in HA.CHAIN.values() for b in ch})
H2_PEL = "DEF-spine.001"


def h2_sample(act, t):
    frame_at(sc, t)
    wr = world_rots(h2arm, H2B)
    pb = h2arm.pose.bones
    dr = {h1: (kA @ pb[b1].tail - kA @ pb[b0].head).normalized() for h1, (b0, b1) in HA.CHAIN.items()}
    toes = {h1: kA @ pb[h2].tail for h1, h2 in HA.H2_HOOF.items()}
    return wr, kA @ pb[H2_PEL].tail, dr, toes


set_act(h2arm, h2acts["horse.trot"])
L2 = h2acts["horse.trot"].frame_range[1]
smp = [h2_sample(None, L2 * i / 25) for i in range(25)]
W2ref = {n: qmean([s[0][n] for s in smp]) for n in H2B}
P2ref = sum((s[1] for s in smp), V()) / len(smp)
D2ref = {h1: sum((s[2][h1] for s in smp), V()).normalized() for h1 in HA.CHAIN}
RATIO = P1ref.z / P2ref.z
CAL = {h1: W2ref[h2].inverted() @ W1ref[h1] for h1, h2 in H2_TO_H1.items()}
STATS["retarget"] = {"pelvis_height_ratio": RATIO, "calibration": "per-bone mean of both rigs' trot cycles",
                     "map_h2_to_h1": {h2: [k for k, v in H2_TO_H1.items() if v == h2] for h2 in H2B}}
log("ratio", RATIO, "P2ref", P2ref)
HP = HA.hoof_points(arm)


def solve_frames(wrs, pels):
    out = []
    for wr, p in zip(wrs, pels):
        basis, Mp = solver.solve(wr, L1, p)
        out.append((basis, Mp))
    return out


def hoof_report(name, frames, n):
    """stance speed per hoof (m/s, backwards) and minimum heights"""
    zs = [HA.hoof_z(Mp, HP) for _, Mp in frames]
    rep = {}
    for h in HOOVES:
        st = []
        for i in range(n):
            a, b = zs[i][h], zs[(i + 1) % n][h]
            if a[0] < 0.03 and b[0] < 0.03:
                st.append((b[1].y - a[1].y) * 30)
        rep[h] = {"stance_frames": len(st), "speed": round(sum(st) / len(st), 3) if st else None,
                  "speed_min": round(min(st), 3) if st else None, "speed_max": round(max(st), 3) if st else None,
                  "zmin": round(min(z[h][0] for z in zs), 4)}
    log("HOOF", name, json.dumps(rep))
    if os.environ.get("HTRACE"):
        for i in range(n):
            log("TRACE", name, i, " ".join("%+.2f,%+.3f" % (zs[i][h][1].y, zs[i][h][0]) for h in HOOVES))
    return rep, zs


def make_retarget(name, src, nout):
    act_src = h2acts[src]
    set_act(h2arm, act_src)
    Ls = act_src.frame_range[1]
    smp = [h2_sample(None, Ls * i / nout) for i in range(nout + 1)]
    drift = smp[-1][1] - smp[0][1]
    wrs, pels = [], []
    for i in range(nout):
        wr2, p2, dr2, _ = smp[i]
        p2 = p2 - V((drift.x, drift.y, 0)) * (i / nout)
        tg = {h1: wr2[h2] @ CAL[h1] for h1, h2 in H2_TO_H1.items()}
        for h1 in HA.CHAIN:
            tg[h1] = D2ref[h1].rotation_difference(dr2[h1]) @ W1ref[h1]
        wrs.append(tg)
        pels.append(P1ref + (p2 - P2ref) * RATIO)
    frames = solve_frames(wrs, pels)
    hoof_report(name + "_raw", frames, nout)
    # stance phases and ground speed from the source hooves
    stance, speeds = {}, []
    for h in HOOVES:
        zs2 = [smp[i][3][h].z for i in range(nout)]
        thr = sorted(zs2)[len(zs2) // 5] + float(os.environ.get("H_STANCE_THR", "0.015"))
        log("H2TOE", name, h, [round(z, 3) for z in zs2])
        stance[h] = [z < thr for z in zs2]
        for i in range(nout):
            if stance[h][i] and stance[h][(i + 1) % nout]:
                speeds.append((smp[i + 1][3][h].y - smp[i][3][h].y) * 30)  # per output frame
    vg = sum(speeds) / len(speeds) * RATIO
    log("stance", name, {h: "".join("#" if x else "." for x in stance[h]) for h in HOOVES}, "speed", vg)
    frames, lockrep = HA.foot_lock(solver, arm, wrs, pels, L1, stance, vg, log=log)
    rep, zs = hoof_report(name, frames, nout)
    dz = [0.0]
    act = bpy.data.actions.new(name); act.use_fake_user = True
    set_act(arm, act)
    prev = {}
    for i in range(nout + 1):
        HA.key_pose(arm, frames[i % nout][0], i, prev, ("DEF-pelvis",))
    STATS.setdefault("clip_info", {})[name] = {"source": "h2 " + src, "frames": nout, "hooves": rep,
                                               "drift_removed": [round(drift.x, 3), round(drift.y, 3)],
                                               "ground_speed_mps": round(vg, 3), "hoof_lock": lockrep}
    return act


WALK = make_retarget("Walk", "horse.walk", 50)
CANTER = make_retarget("Canter", "horse.canter", 21)
set_act(h2arm, None)
for a in list(h2acts.values()):
    bpy.data.actions.remove(a)
bpy.data.objects.remove(h2arm, do_unlink=True)
bpy.data.orphans_purge(do_local_ids=True, do_linked_ids=True, do_recursive=True)

# H1's own gaits, measured the same way
for nm, a, n in (("Trot", H1_TROT, TROT_N), ("Gallop", H1_GALLOP, 30)):
    set_act(arm, a)
    fr = []
    for f in range(n):
        sc.frame_set(f)
        Mp = {pb.name: pb.matrix.copy() for pb in arm.pose.bones}
        fr.append((None, Mp))
    rep, _ = hoof_report(nm, fr, n)
    STATS.setdefault("clip_info", {})[nm] = {"source": "h1", "hooves": rep}

# --- H1 clips renamed; Trot trimmed to one stride
H1_GALLOP.name = "Gallop"


# --- Idle: a slice of Chewing (face bones held closed) with the end crossfaded into the start
set_act(arm, H1_CHEW)
NCH = int(H1_CHEW.frame_range[1])
ch = [snap_frame(f) for f in range(NCH + 1)]
XF = 24
best = None
for L in range(120, 181, 6):
    for a0 in range(XF, NCH - L + 1, 3):
        d = sum(HA.pose_dist(ch[a0 - XF + k], ch[a0 + L - XF + k], body_names) for k in range(0, XF + 1, 6))
        if best is None or d < best[0]:
            best = (d, a0, L)
_, A0, IL = best
log("idle slice", best)


def bake_loop(name, ch, A0, L, XF, hold=None):
    """frames A0..A0+L of the snapshots ch; the last XF frames crossfade into the frames
    just before A0, so frame L equals frame 0"""
    act = bpy.data.actions.new(name); act.use_fake_user = True
    set_act(arm, act)
    prev = {}
    for t in range(L + 1):
        tt = t % L
        src = ch[A0 + tt]
        w = 0.0
        if tt > L - XF:
            w = (tt - (L - XF)) / XF
            w = w * w * (3 - 2 * w)
        other = ch[A0 + tt - L] if w > 0 else None
        basis = {}
        for n in src:
            if hold and n in hold:
                basis[n] = hold[n]; continue
            B = src[n]
            if other is not None:
                qa, qb = B.to_quaternion(), other[n].to_quaternion()
                if qa.dot(qb) < 0: qb.negate()
                q = qa.slerp(qb, w)
                loc = B.to_translation().lerp(other[n].to_translation(), w)
                B = M.Translation(loc) @ q.to_matrix().to_4x4()
            basis[n] = B
        HA.key_pose(arm, basis, t, prev, set(basis))
    return act


IDLE = bake_loop("Idle", ch, A0, IL, XF, hold={n: ch[0][n] for n in FACE_BONES})

# --- Trot: one stride of H1's clip, seamless
H1_TROT.name = "Trot_src"
set_act(arm, H1_TROT)
trs = [snap_frame(f) for f in range(int(H1_TROT.frame_range[1]) + 1)]
TROT_A0, TROT_XF = 12, 10
H1_TROT = bake_loop("Trot", trs, TROT_A0, TROT_N, TROT_XF)
STATS["clip_info"]["Trot"]["loop"] = f"h1 Trot frames {TROT_A0}..{TROT_A0 + TROT_N} (one stride of the 87.5-frame clip), last {TROT_XF} frames crossfaded into the start"
STATS["clip_info"]["Idle"] = {"source": f"h1 Chewing frames {A0}..{A0 + IL}, last {XF} frames crossfaded into the start, mouth bones held",
                              "frames": IL}

# =================================================================== Back joint rename
rename_bones({BACK_SRC: "Back"})
set_act(arm, None)
for pb in arm.pose.bones:
    pb.matrix_basis = M.Identity(4)
sc.frame_set(0)
STATS["back"]["name"] = "Back"
STATS["back"]["rest_head"] = [round(v, 4) for v in arm.data.bones["Back"].head_local]
set_act(arm, IDLE); sc.frame_set(0)
STATS["back"]["idle_head"] = [round(v, 4) for v in arm.matrix_world @ arm.pose.bones["Back"].head]
log("Back", STATS["back"])

if "--anim-only" in argv:
    set_act(arm, None)
    for pb in arm.pose.bones: pb.matrix_basis = M.Identity(4)
    bpy.ops.wm.save_as_mainfile(filepath=os.path.join(OUTDIR, "stage_anim.blend"))
    export_glb(OUT, [arm] + meshes)
    json.dump(STATS, open(OUT + ".stats.json", "w"), indent=1, default=str)
    log("ANIM ONLY DONE"); sys.exit(0)

# =================================================================== tack
import h_tack, h_cfg
key = body.data.shape_keys
kact = key.animation_data.action if key.animation_data else None
if key.animation_data:
    key.animation_data.action = None
set_act(arm, IDLE); sc.frame_set(0)
tack, TS = h_tack.build_tack(arm, body, h_cfg.TACK, log=log, tex_dir=os.path.join(TEX_OUT, "tack"))
PARTS = h_tack.LAST_PARTS
# seat point back into the rest pose (rigidly with the Back joint) and joint-relative offsets
bb = arm.data.bones["Back"]; pbb = arm.pose.bones["Back"]
seat_idle = V(TS["seat_point_idle"])
skinB = pbb.matrix @ bb.matrix_local.inverted()
seat_rest = skinB.inverted() @ seat_idle
TS["seat_point_rest"] = [round(v, 4) for v in seat_rest]
TS["seat_offset_from_back_idle_world"] = [round(v, 4) for v in seat_idle - pbb.head]
TS["seat_offset_from_back_rest_world"] = [round(v, 4) for v in seat_rest - bb.head_local]
TS["seat_offset_back_bone_local_blender"] = [round(v, 4) for v in bb.matrix_local.inverted() @ seat_rest]
for side, st in TS["stirrups"].items():
    st["tread_center_rest"] = [round(v, 4) for v in skinB.inverted() @ V(st["tread_center"])]
STATS["tack"] = TS
if key.animation_data:
    key.animation_data.action = kact


def clearance(objs_, parts, clips):
    """tack vertices inside the body, per clip and part (max depth, share of verts)"""
    from mathutils.bvhtree import BVHTree
    rep = {}
    for cname, act, frames in clips:
        set_act(arm, act)
        if key.animation_data:  # face morphs only play with Chewing
            key.animation_data.action = kact if cname == "Chewing" else None
        worst = {}
        for f in frames:
            sc.frame_set(f)
            dg = bpy.context.evaluated_depsgraph_get()
            eb = body.evaluated_get(dg); bm = eb.to_mesh()
            bvh = BVHTree.FromPolygons([v.co.copy() for v in bm.vertices], [tuple(p.vertices) for p in bm.polygons])
            eb.to_mesh_clear()
            et = tack.evaluated_get(dg); tm = et.to_mesh()
            for vi, v in enumerate(tm.vertices):
                part = parts[vi]
                if part in ("bit",):
                    continue
                loc, nrm, fi, d = bvh.find_nearest(v.co)
                if loc is None or d > 0.2:
                    continue
                sd = (v.co - loc).dot(nrm)
                w = worst.setdefault(part, [0.0, 0, 0, None])
                w[2] += 1
                if sd < -0.004:
                    w[1] += 1
                    if -sd > w[0]:
                        w[0] = -sd; w[3] = f
                        if part == "throatlatch":
                            first = parts.index("throatlatch"); cnt = parts.count("throatlatch")
                            w.append(((vi - first) // 4, cnt // 4, [round(c, 3) for c in v.co]))
            et.to_mesh_clear()
        rep[cname] = {p: {"max_depth": round(w[0], 3), "inside_share": round(w[1] / max(1, w[2]), 4), "worst_frame": w[3], "where": w[-1] if len(w) > 4 else None}
                      for p, w in worst.items()}
        log("CLEAR", cname, json.dumps(rep[cname]))
    return rep


CLIPS = [("Idle", IDLE, list(range(0, IL, 21))), ("Walk", WALK, list(range(0, 50, 5))),
         ("Trot", H1_TROT, list(range(0, TROT_N, 6))), ("Canter", CANTER, list(range(0, 21, 2))),
         ("Gallop", H1_GALLOP, list(range(0, 30, 3))), ("Chewing", H1_CHEW, list(range(0, 280, 40)))]
if "--no-clear" not in argv:
    STATS["tack_clearance"] = clearance([tack], PARTS, CLIPS)
if key.animation_data:
    key.animation_data.action = kact

# =================================================================== textures
TEXSPEC = {  # image name -> (source file, size, out format, quality, non-color)
    "Akhal_Teke_Baked_Mat_baseColor": ("Akhal_Teke_Baked_Mat_baseColor.jpeg", 2048, "jpg", 88, False),
    "Akhal_Teke_Baked_Mat_metallicRoughness": ("Akhal_Teke_Baked_Mat_metallicRoughness.png", 2048, "jpg", 90, True),
    "Akhal_Teke_Baked_Mat_normal": ("Akhal_Teke_Baked_Mat_normal.jpeg", 2048, "jpg", 92, True),
    "Horse_Hair_Mat_baseColor": ("Horse_Hair_Mat_baseColor.png", 1024, "png", 0, False),
    "Horse_Hair_Mat_normal": ("Horse_Hair_Mat_normal.jpeg", 1024, "jpg", 90, True),
    "Horse_Eye_Mat_baseColor": ("Horse_Eye_Mat_baseColor.jpeg", 512, "jpg", 90, False),
    "Horse_Tongue_Mat_baseColor": ("Horse_Tongue_Mat_baseColor.jpeg", 512, "jpg", 88, False),
    "Horse_Tongue_Mat_normal": ("Horse_Tongue_Mat_normal.jpeg", 512, "jpg", 90, True),
}
tex_stats = {}
for mat in bpy.data.materials:
    if not mat.node_tree:
        continue
    for nd in mat.node_tree.nodes:
        if nd.type != "TEX_IMAGE" or nd.image is None:
            continue
        key_ = re.sub(r"\.\d+$", "", nd.image.name)
        if key_ not in TEXSPEC:
            log("tex: unknown image", nd.image.name); continue
        src, size, fmt, q, nc = TEXSPEC[key_]
        outp = os.path.join(TEX_OUT, f"{key_}.{fmt}")
        if not os.path.exists(outp) or os.path.getmtime(outp) < os.path.getmtime(os.path.join(TEX_SRC, src)):
            args = [os.path.join(TEX_SRC, src), "-resize", f"{size}x{size}"]
            if fmt == "jpg":
                args += ["-quality", q, "-sampling-factor", "4:2:0" if not nc else "1x1"]
            else:
                args += ["-define", "png:compression-level=9"]
            magick(*args, outp)
        old = nd.image
        im = bpy.data.images.load(outp, check_existing=True)
        im.colorspace_settings.name = old.colorspace_settings.name
        im.name = key_
        nd.image = im
        tex_stats[key_] = {"size": size, "format": fmt, "bytes": os.path.getsize(outp)}
for im in list(bpy.data.images):
    if im.users == 0:
        bpy.data.images.remove(im)
STATS["textures"] = tex_stats
log("textures", tex_stats)

# =================================================================== LODs
# default morph weights of the source body (target_0 closes the mouth); LOD1/2 bake them in
_d = open(H1_GLB, "rb").read(); _jl = struct.unpack("<I", _d[12:16])[0]
MORPH_DEFAULT = [m.get("weights") for m in json.loads(_d[20:20 + _jl])["meshes"] if m.get("weights")][0]
STATS["morph_default_weights"] = MORPH_DEFAULT
import bmesh


def lod_copy(o, ratio, name):
    c = o.copy(); c.data = o.data.copy(); c.name = name; c.data.name = name
    sc.collection.objects.link(c)
    kb = c.data.shape_keys.key_blocks if c.data.shape_keys else None
    if kb:
        basis = [v.co.copy() for v in kb[0].data]
        mix = [p.copy() for p in basis]
        for k, w in zip(list(kb)[1:], MORPH_DEFAULT):
            if w:
                for i, v in enumerate(k.data):
                    mix[i] += (v.co - basis[i]) * w
        c.shape_key_clear()
        for i, v in enumerate(c.data.vertices):
            v.co = mix[i]
    # weld split seams (the body came as two primitives) so decimation cannot open gaps
    bm = bmesh.new(); bm.from_mesh(c.data)
    bmesh.ops.remove_doubles(bm, verts=bm.verts, dist=1e-5)
    bm.to_mesh(c.data); bm.free()
    if ratio < 0.999:
        apply_decimate(c, ratio)
    c.parent = arm
    for m in c.modifiers:
        if m.type == "ARMATURE":
            m.object = arm
    return c


LOD_R = {  # mesh: (LOD1 ratio, LOD2 ratio)
    "Body": (0.33, 0.09), "EyeL": (0.5, 0.25), "EyeR": (0.5, 0.25), "Lashes": (0.4, 0.15),
    "TailHair": (0.4, 0.15), "Tongue": (0.15, 0.03), "Tack": (0.55, 0.22),
}
src_meshes = meshes + [tack]
lods = {0: [], 1: [], 2: []}
for o in src_meshes:
    r1, r2 = LOD_R[o.name]
    base = o.name
    lods[1].append(lod_copy(o, r1, f"LOD1_{base}"))
    lods[2].append(lod_copy(o, r2, f"LOD2_{base}"))
    o.name = f"LOD0_{base}"; o.data.name = o.name
    lods[0].append(o)
for l in (0, 1, 2):
    STATS[f"tris_lod{l}"] = sum(tris(o) for o in lods[l])
    STATS[f"tris_lod{l}_by_mesh"] = {o.name: tris(o) for o in lods[l]}
STATS["lod_ratio"] = [round(STATS["tris_lod1"] / STATS["tris_lod0"], 3), round(STATS["tris_lod2"] / STATS["tris_lod0"], 3)]
log("tris", [STATS[f"tris_lod{l}"] for l in (0, 1, 2)], STATS["lod_ratio"])

# =================================================================== export
set_act(arm, None)
for pb in arm.pose.bones:
    pb.matrix_basis = M.Identity(4)
sc.frame_set(0)
for a in bpy.data.actions:
    if a.name not in ("Idle", "Walk", "Trot", "Canter", "Gallop", "Chewing"):
        log("dropping action", a.name); bpy.data.actions.remove(a)
if SAVE_BLEND:
    bpy.ops.wm.save_as_mainfile(filepath=SAVE_BLEND)
export_glb(OUT, [arm] + lods[0] + lods[1] + lods[2])
d = open(OUT, "rb").read(); jl = struct.unpack("<I", d[12:16])[0]; js = json.loads(d[20:20 + jl])
STATS["generator"] = js["asset"]["generator"]
STATS["skin_joints"] = [len(s_["joints"]) for s_ in js.get("skins", [])]
STATS["mb"] = round(os.path.getsize(OUT) / 1e6, 2)
STATS["clips"] = {}
acc = js["accessors"]
for a in js.get("animations", []):
    tmax = max(acc[a["samplers"][c["sampler"]]["input"]]["max"][0] for c in a["channels"])
    STATS["clips"][a["name"]] = round(tmax, 4)
STATS["materials"] = [m["name"] for m in js.get("materials", [])]
log("export", STATS["mb"], "MB", STATS["clips"], STATS["skin_joints"])
json.dump(STATS, open(OUT + ".stats.json", "w"), indent=1, default=str)
log("BUILD OK")
