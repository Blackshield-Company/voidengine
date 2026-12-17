# Horse clip helpers: H2 -> H1 retarget (world-space rotation deltas, calibrated on both
# rigs' trot cycles), hoof/ground fix, loop trimming and the Idle loop.
import bpy, math, re
from vk_lib import Q, V, M, action_fcurves, bone_order, rot3

# H1 bone (suffix stripped) <- H2 deform bone. H2 splits long bones in two (x, x.001);
# the upper segment drives the H1 bone.
H2_TO_H1 = {
    "DEF-pelvis": "DEF-spine.001",
    "DEF-spine_01": "DEF-spine.003",
    "DEF-spine_02": "DEF-spine.004",
    "DEF-spine_03": "DEF-spine.006",
    "DEF-neck_01": "DEF-neck.001",
    "DEF-neck_02": "DEF-neck.002",
    "DEF-neck_03": "DEF-neck.003",
    "DEF-neck_04": "DEF-neck.004",
    "DEF-neck_05": "DEF-neck.004",
    "DEF-head": "DEF-head",
    "DEF-tail_01": "DEF-tail.001",
    "DEF-tail_02": "DEF-tail.002",
    "DEF-tail_03": "DEF-tail.002",
    "DEF-tail_04": "DEF-tail.003",
    "DEF-tail_05": "DEF-tail.003",
    "DEF-tail_06": "DEF-tail.004",
    "DEF-tail_07": "DEF-tail.004",
    "DEF-tail_hair_01": "DEF-tail.005",
    "DEF-tail_hair_02": "DEF-tail.005",
    "DEF-tail_hair_03": "DEF-tail.005",
    "DEF-tail_hair_04": "DEF-tail.005",
}
for s in "LR":
    H2_TO_H1.update({
        f"DEF-scapula.{s}": f"DEF-shoulder.{s}",
        f"DEF-humerus.{s}": f"DEF-upper_arm.{s}",
        f"DEF-radius.{s}": f"DEF-forearm.{s}",
        f"DEF-metacarpus.{s}": f"DEF-forefoot.{s}",
        f"DEF-fore_pastern.{s}": f"DEF-f_toe.{s}",
        f"DEF-fore_hoof.{s}": f"DEF-f_hoof.{s}",
        f"DEF-femur.{s}": f"DEF-thigh.{s}",
        f"DEF-tibia.{s}": f"DEF-lower_leg.{s}",
        f"DEF-metatarsus.{s}": f"DEF-hind_foot.{s}",
        f"DEF-hind_pastern.{s}": f"DEF-r_toe.{s}",
        f"DEF-hind_hoof.{s}": f"DEF-r_hoof.{s}",
        f"DEF-ear_01.{s}": f"DEF-ear.{s}",
        f"DEF-ear_02.{s}": f"DEF-ear.{s}.001",
        f"DEF-ear_03.{s}": f"DEF-ear.{s}.001",
    })
# limb bones follow the direction of the H2 segment chain (head of first -> tail of last)
CHAIN = {}
for s in "LR":
    CHAIN.update({
        f"DEF-femur.{s}": (f"DEF-thigh.{s}", f"DEF-thigh.{s}.001"),
        f"DEF-tibia.{s}": (f"DEF-lower_leg.{s}", f"DEF-lower_leg.{s}.001"),
        f"DEF-metatarsus.{s}": (f"DEF-hind_foot.{s}", f"DEF-hind_foot.{s}.001"),
        f"DEF-hind_pastern.{s}": (f"DEF-r_toe.{s}", f"DEF-r_toe.{s}"),
        f"DEF-hind_hoof.{s}": (f"DEF-r_hoof.{s}", f"DEF-r_hoof.{s}"),
        f"DEF-humerus.{s}": (f"DEF-upper_arm.{s}", f"DEF-upper_arm.{s}.001"),
        f"DEF-radius.{s}": (f"DEF-forearm.{s}", f"DEF-forearm.{s}.001"),
        f"DEF-metacarpus.{s}": (f"DEF-forefoot.{s}", f"DEF-forefoot.{s}.001"),
        f"DEF-fore_pastern.{s}": (f"DEF-f_toe.{s}", f"DEF-f_toe.{s}"),
        f"DEF-fore_hoof.{s}": (f"DEF-f_hoof.{s}", f"DEF-f_hoof.{s}"),
    })
HOOVES = ["DEF-fore_hoof.L", "DEF-fore_hoof.R", "DEF-hind_hoof.L", "DEF-hind_hoof.R"]
FACE = re.compile(r"DEF-(jaw|chin|lip_|tongue|cheek|muzzle|nostril|larynx)")


def set_act(ob, act):
    ad = ob.animation_data or ob.animation_data_create()
    for t in ad.nla_tracks:
        t.mute = True
    ad.action = act
    if act is not None:
        for s in act.slots:
            if s.target_id_type == "OBJECT":
                ad.action_slot = s
                break


def frame_at(sc, t):
    f = math.floor(t)
    sc.frame_set(int(f), subframe=t - f)


def qmean(qs):
    acc = Q((0, 0, 0, 0)); q0 = qs[0]
    for q in qs:
        q = q.copy()
        if q.dot(q0) < 0:
            q.negate()
        acc = Q((acc.w + q.w, acc.x + q.x, acc.y + q.y, acc.z + q.z))
    acc.normalize()
    return acc


def world_rots(arm, names):
    A3 = rot3(arm.matrix_world)
    return {n: (A3 @ rot3(arm.pose.bones[n].matrix)).to_quaternion() for n in names}


def bone_rel(b):
    return b.parent.matrix_local.inverted() @ b.matrix_local if b.parent else b.matrix_local.copy()


class H1Solver:
    """pose basis for H1 from armature-space world rotations (mapped bones) and
    local basis matrices (everything else)."""

    def __init__(self, arm):
        self.arm = arm
        self.order = bone_order(arm)
        self.rel = {b.name: bone_rel(b) for b in self.order}

    def solve(self, wrot, local, pelvis_pos=None, pelvis="DEF-pelvis"):
        Mp, basis = {}, {}
        for b in self.order:
            P = Mp[b.parent.name] if b.parent else M.Identity(4)
            base = P @ self.rel[b.name]
            L = local.get(b.name, M.Identity(4))
            if b.name in wrot:
                Rl = base.to_3x3().inverted() @ wrot[b.name].to_matrix()
                loc = L.to_translation()
                if b.name == pelvis and pelvis_pos is not None:
                    loc = base.inverted() @ pelvis_pos
                B = M.Translation(loc) @ Rl.to_4x4()
            else:
                B = L.copy()
            basis[b.name] = B
            Mp[b.name] = base @ B
        return basis, Mp


def hoof_points(arm):
    """toe tip and heel point of each hoof in bone-local (rest) coordinates"""
    pts = {}
    for n in HOOVES:
        b = arm.data.bones[n]
        Ml = b.matrix_local.inverted()
        toe = b.tail_local.copy()
        heel = V((b.head_local.x, b.head_local.y + (0.05 if b.tail_local.y < b.head_local.y else -0.05), min(b.tail_local.z, 0.005)))
        pts[n] = (Ml @ toe, Ml @ heel)
    return pts


def hoof_z(Mp, pts):
    out = {}
    for n, (t, h) in pts.items():
        a, b = Mp[n] @ t, Mp[n] @ h
        out[n] = (min(a.z, b.z), a, b)
    return out


def key_pose(arm, basis, frame, prev, loc_names):
    for name, B in basis.items():
        pb = arm.pose.bones[name]
        pb.rotation_mode = "QUATERNION"
        loc, q, sc = B.decompose()
        if name in prev and prev[name].dot(q) < 0:
            q.negate()
        prev[name] = q.copy()
        pb.rotation_quaternion = q
        pb.keyframe_insert("rotation_quaternion", frame=frame, group=name)
        if name in loc_names:
            pb.location = loc
            pb.keyframe_insert("location", frame=frame, group=name)


def local_snapshot(arm):
    return {pb.name: pb.matrix_basis.copy() for pb in arm.pose.bones}


def mean_local(snaps):
    out = {}
    for n in snaps[0]:
        qs = [s[n].to_quaternion() for s in snaps]
        loc = sum((s[n].to_translation() for s in snaps), V()) / len(snaps)
        out[n] = M.Translation(loc) @ qmean(qs).to_matrix().to_4x4()
    return out


def pose_dist(a, b, names):
    d = 0.0
    for n in names:
        qa, qb = a[n].to_quaternion(), b[n].to_quaternion()
        d += 2 * math.acos(min(1.0, abs(qa.dot(qb)))) + 4 * (a[n].to_translation() - b[n].to_translation()).length
    return d


def cyclic_smooth(vals, k=1):
    n = len(vals)
    out = []
    for i in range(n):
        s = 0; w = 0
        for j in range(-k, k + 1):
            ww = (k + 1 - abs(j))
            s += vals[(i + j) % n] * ww; w += ww
        out.append(s / w)
    return out


# ------------------------------------------------------------------ hoof locking
LEGS = {
    "DEF-fore_hoof.L": ["DEF-humerus.L", "DEF-radius.L", "DEF-metacarpus.L", "DEF-fore_pastern.L", "DEF-fore_hoof.L"],
    "DEF-fore_hoof.R": ["DEF-humerus.R", "DEF-radius.R", "DEF-metacarpus.R", "DEF-fore_pastern.R", "DEF-fore_hoof.R"],
    "DEF-hind_hoof.L": ["DEF-femur.L", "DEF-tibia.L", "DEF-metatarsus.L", "DEF-hind_pastern.L", "DEF-hind_hoof.L"],
    "DEF-hind_hoof.R": ["DEF-femur.R", "DEF-tibia.R", "DEF-metatarsus.R", "DEF-hind_pastern.R", "DEF-hind_hoof.R"],
}
H2_HOOF = {"DEF-fore_hoof.L": "DEF-f_hoof.L", "DEF-fore_hoof.R": "DEF-f_hoof.R",
           "DEF-hind_hoof.L": "DEF-r_hoof.L", "DEF-hind_hoof.R": "DEF-r_hoof.R"}
# regularisation per upper bone (bigger = moves less); front: keep the carpus straight-ish
IK_LAM = {"fore": (0.002, 0.006, 0.006), "hind": (0.002, 0.0025, 0.006)}


def ik3(wr, H, chain, lens, F_t, lam, iters=12):
    """sagittal (world X axis) damped least squares on the 3 upper leg bones so the
    fetlock reaches F_t. Rotations are applied to the bones' world rotations."""
    X = V((1, 0, 0))
    base = [wr[n].to_matrix() @ V((0, lens[n], 0)) for n in chain]
    d = [0.0, 0.0, 0.0]
    for _ in range(iters):
        vs = [Q(X, d[i]) @ base[i] for i in range(3)]
        F = H + vs[0] + vs[1] + vs[2]
        e = (F_t - F)
        ey, ez = e.y, e.z
        J = [(-v.z, v.y) for v in vs]  # d(y,z)/d(angle)
        # normal equations 3x3
        A = [[J[i][0] * J[j][0] + J[i][1] * J[j][1] + (lam[i] if i == j else 0) for j in range(3)] for i in range(3)]
        b = [J[i][0] * ey + J[i][1] * ez - lam[i] * d[i] for i in range(3)]
        Am = M(A); 
        try:
            dx = Am.inverted() @ V(b)
        except ValueError:
            break
        for i in range(3):
            d[i] += max(-0.3, min(0.3, dx[i]))
        if e.length < 2e-4:
            break
    for i, n in enumerate(chain):
        wr[n] = Q(X, d[i]) @ wr[n]
    vs = [Q(X, d[i]) @ base[i] for i in range(3)]
    e = H + vs[0] + vs[1] + vs[2] - F_t
    return math.hypot(e.y, e.z), d


def smoothstep(u):
    u = max(0.0, min(1.0, u))
    return u * u * (3 - 2 * u)


def foot_lock(solver, arm, wrs, pels, local, stance, v, log=print):
    """wrs/pels per frame (cyclic, n frames). stance[h] = list of bool.
    In stance the hoof sits flat at its rest orientation on the ground and slides back
    at speed v (m/s, the in-place ground speed); in swing the retarget pose is kept and the
    stance corrections are blended across. Returns (frames, report)."""
    n = len(wrs)
    bones = arm.data.bones
    lens = {b.name: b.length for b in bones}
    rest_rot = {b.name: b.matrix_local.to_quaternion() for b in bones}
    rep = {}
    frames = [solver.solve(wrs[i], local, pels[i]) for i in range(n)]
    # global body height so the stance fetlocks need no net vertical correction
    errs = []
    for h, chain in LEGS.items():
        fr = bones[chain[3]].head_local
        for i in range(n):
            if stance[h][i]:
                errs.append(fr.z - frames[i][1][chain[3]].to_translation().z)
    g = sum(errs) / len(errs) if errs else 0.0
    pels = [p + V((0, 0, g)) for p in pels]
    frames = [solver.solve(wrs[i], local, pels[i]) for i in range(n)]
    rep["body_offset"] = round(g, 4)
    targets = {}
    for h, chain in LEGS.items():
        st = stance[h]
        toe_rest = bones[h].tail_local
        fet_rest = bones[chain[3]].head_local
        toe = [frames[i][1][h] @ V((0, lens[h], 0)) for i in range(n)]
        fet = [frames[i][1][chain[3]].to_translation() for i in range(n)]
        # stance runs (cyclic)
        runs = []
        i0 = next((i for i in range(n) if st[i] and not st[i - 1]), None)
        if i0 is None:
            targets[h] = None; continue
        i = i0
        while True:
            j = i
            while st[(j + 1) % n] and (j + 1 - i) < n:
                j += 1
            runs.append((i, j))
            k = j + 1
            while not st[k % n]:
                k += 1
            i = k
            if i % n == i0:
                break
            if len(runs) > 6:
                break
        Ft = [None] * n; Wfix = [0.0] * n
        for (a, b) in runs:
            idx = list(range(a, b + 1))
            yc = sum(toe[k % n].y for k in idx) / len(idx)
            tc = (a + b) / 2
            for k in idx:
                ydes = yc + v * (k - tc) / 30.0
                Ft[k % n] = fet_rest + V((0, ydes - toe_rest.y, 0))
                Wfix[k % n] = 1.0
        # swing: blend the boundary corrections
        for ri, (a, b) in enumerate(runs):
            a2, b2 = runs[(ri + 1) % len(runs)]
            if a2 <= b:
                a2 += n
            e1 = Ft[b % n] - fet[b % n]
            e2 = Ft[a2 % n] - fet[a2 % n]
            span = a2 - b
            for k in range(b + 1, a2):
                u = (k - b) / span
                Ft[k % n] = fet[k % n] + e1.lerp(e2, smoothstep(u))
                Wfix[k % n] = max(smoothstep(1 - (k - b) / 3.0), smoothstep(1 - (a2 - k) / 3.0))
        targets[h] = (Ft, Wfix, runs)
    wrs0 = [{k: q.copy() for k, q in w.items()} for w in wrs]
    tgt0 = {h: (list(t[0]), t[1], t[2]) if t else None for h, t in targets.items()}

    def run(pels):
        wrs = [{k: q.copy() for k, q in w.items()} for w in wrs0]
        targets = {h: (list(t[0]), t[1], t[2]) if t else None for h, t in tgt0.items()}
        frames = [solver.solve(wrs[i], local, pels[i]) for i in range(n)]
        res_max = {}; short = [0.0] * n
        for it in range(2):
            for i in range(n):
                wr = wrs[i]
                Mp = frames[i][1]
                for h, chain in LEGS.items():
                    if targets[h] is None:
                        continue
                    Ft, Wfix, _ = targets[h]
                    H = Mp[chain[0]].to_translation()
                    lam = IK_LAM["fore" if "fore" in h else "hind"]
                    r, d = ik3(wr, H, chain[:3], lens, Ft[i], lam)
                    if stance[h][i] and r > res_max.get(h, (0, 0))[0]:
                        res_max[h] = (r, i)
                    for nb in chain[3:]:
                        wr[nb] = wr[nb].slerp(rest_rot[nb], Wfix[i]) if Wfix[i] < 1 else rest_rot[nb].copy()
                frames[i] = solver.solve(wr, local, pels[i])
            # swing hooves under the ground: lift the swing target and solve again
            lifted = 0
            for h, chain in LEGS.items():
                if targets[h] is None:
                    continue
                Ft, Wfix, _ = targets[h]
                for i in range(n):
                    if stance[h][i]:
                        continue
                    Mp = frames[i][1]
                    tz = min((Mp[h] @ V((0, lens[h], 0))).z, (Mp[h] @ V((0, 0.0, 0))).z - 0.06)
                    if tz < 0.0:
                        Ft[i] = Ft[i] + V((0, 0, -tz + 0.005)); lifted += 1
            if not lifted:
                break
        for h, chain in LEGS.items():
            if targets[h] is None:
                continue
            Ft = targets[h][0]
            for i in range(n):
                if stance[h][i]:
                    short[i] = max(short[i], frames[i][1][chain[3]].to_translation().z - Ft[i].z)
        return frames, res_max, short

    frames, res_max, short = run(pels)
    drop = cyclic_smooth([max(0.0, s - 0.008) for s in short], 2)
    if max(drop) > 0.002:
        pels = [p - V((0, 0, d)) for p, d in zip(pels, drop)]
        frames, res_max, short = run(pels)
    rep["body_drop_max"] = round(max(drop), 4)
    rep["stance_residual_max"] = {h: (round(r[0], 4), r[1]) for h, r in res_max.items()}
    rep["runs"] = {h: targets[h][2] if targets[h] else None for h in LEGS}
    log("FOOTLOCK", rep)
    return frames, rep
