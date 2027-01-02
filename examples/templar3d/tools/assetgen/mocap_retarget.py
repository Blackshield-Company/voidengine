# CMU mocap -> K2 knight (King joint names). Used by build_knight2.py inside Blender.
import bpy, math, os, sys
import numpy as np
import mathutils
sys.path.insert(0, os.path.dirname(__file__))
import cmu
from vk_lib import Poser, rot3, key_basis, new_action

V = mathutils.Vector; M = mathutils.Matrix; Q = mathutils.Quaternion
Y = V((0, 1, 0))
# CMU ASF/AMC files (mocap.cs.cmu.edu), downloaded by hand; see README.md
CMU_DIR = os.environ.get("VE_CMU_DIR", os.path.join(os.environ.get("VE_ASSET_SRC", os.path.join(os.path.dirname(os.path.abspath(__file__)), "src")), "cmu"))

# target joint <- CMU segment
MAP = {"Hips": "root", "Abdomen": "lowerback", "Torso": "upperback", "Chest": "thorax",
       "Neck": "lowerneck", "Head": "head"}
for s, c in (("L", "l"), ("R", "r")):
    MAP.update({f"Shoulder.{s}": f"{c}clavicle", f"UpperArm.{s}": f"{c}humerus", f"LowerArm.{s}": f"{c}wrist",
                f"Wrist.{s}": f"{c}hand", f"UpperLeg.{s}": f"{c}femur", f"LowerLeg.{s}": f"{c}tibia",
                f"Foot.{s}": f"{c}foot", f"Toe.{s}": f"{c}toes"})

_cache = {}


def load_trial(trial):
    if trial in _cache:
        return _cache[trial]
    s = trial.split("_")[0]
    asf, rot, pos, end, F = cmu.load(f"{CMU_DIR}/{s}.asf", f"{CMU_DIR}/{trial}.amc")
    q = {}
    for n, R in rot.items():
        q[n] = np.array([list(M(r.tolist()).to_quaternion()) for r in R])
        # sign continuity
        for i in range(1, len(q[n])):
            if np.dot(q[n][i], q[n][i - 1]) < 0:
                q[n][i] = -q[n][i]
    fps = 120
    for l in open(f"{CMU_DIR}/index.tsv"):
        if l.startswith(trial + "\t"): fps = int(l.split("\t")[2])
    d = dict(asf=asf, q=q, pos=pos, end=end, F=F, rest=cmu.rest_dirs(asf), fps=fps)
    _cache[trial] = d
    return d


def _slerp_arr(qa, qb, t):
    return np.array(list(Q(qa).slerp(Q(qb), t)))


def sample(src, times):
    """sample quats/positions at fractional source frames"""
    F = src["F"]
    out_q = {n: [] for n in src["q"]}
    out_p = {n: [] for n in src["pos"]}
    for t in times:
        t = min(max(t, 0), F - 1)
        i = int(math.floor(t)); j = min(i + 1, F - 1); a = t - i
        for n in src["q"]:
            out_q[n].append(_slerp_arr(src["q"][n][i], src["q"][n][j], a))
        for n in src["pos"]:
            out_p[n].append(src["pos"][n][i] * (1 - a) + src["pos"][n][j] * a)
    return {n: np.array(v) for n, v in out_q.items()}, {n: np.array(v) for n, v in out_p.items()}


def mirror_clip(q, p):
    """left/right mirror across the X=0 plane (Blender frame: +X = character left)"""
    S = np.diag([-1.0, 1, 1])
    q2, p2 = {}, {}
    def swap(n):
        if n.startswith("l") and ("r" + n[1:]) in q: return "r" + n[1:]
        if n.startswith("r") and n != "root" and ("l" + n[1:]) in q: return "l" + n[1:]
        return n
    for n in q:
        m = swap(n)
        arr = []
        for qq in q[m]:
            R = np.array(Q(qq).to_matrix())
            arr.append(list(M((S @ R @ S).tolist()).to_quaternion()))
        q2[n] = np.array(arr)
        p2[n] = p[m] * np.array([-1, 1, 1])
    for n in q2:
        for i in range(1, len(q2[n])):
            if np.dot(q2[n][i], q2[n][i - 1]) < 0: q2[n][i] = -q2[n][i]
    return q2, p2


def heading_of(qroot):
    R = Q(qroot).to_matrix()
    fw = R @ V((0, -1, 0))
    return math.atan2(fw.x, -fw.y)


class Retargeter:
    def __init__(self, arm, blade=None, sword=None):
        self.arm = arm
        self.poser = Poser(arm)
        self.bones = arm.data.bones
        self.dst_rest = {n: self.poser.world_rest_rot(n) for n in MAP if n in self.bones}
        self.blade = blade
        self.sword = sword
        b = self.bones
        self.thigh = {s: b[f"UpperLeg.{s}"].length for s in "LR"}
        self.shin = {s: b[f"LowerLeg.{s}"].length for s in "LR"}
        self.hips_rest = b["Hips"].head_local.copy()
        self.upper = {s: b[f"UpperArm.{s}"].length for s in "LR"}
        self.lower = {s: (b[f"Wrist.{s}"].head_local - b[f"LowerArm.{s}"].head_local).length for s in "LR"}
        # finger curl direction per hand: the finger's local +Z against the palm normal
        self.curl_sign = {}
        for s in "LR":
            hd = (b[f"Wrist.{s}"].tail_local - b[f"Wrist.{s}"].head_local).normalized()
            kn = (b[f"Index1.{s}"].head_local - b[f"Pinky1.{s}"].head_local).normalized()
            pn = hd.cross(kn).normalized()
            mid = (b[f"Index1.{s}"].head_local + b[f"Pinky1.{s}"].head_local) / 2
            if (b[f"Thumb1.{s}"].head_local - mid).dot(pn) < 0: pn = -pn
            z = b[f"Index1.{s}"].matrix_local.to_3x3() @ V((0, 0, 1))
            self.curl_sign[s] = 1 if z.dot(pn) > 0 else -1
        print("CURL SIGN", self.curl_sign)
        self.thumb_k = (0.2, 0.6, 0.6)
        self.thumb_axis = ("Z", -1)
        self.ankle_rest = {s: b[f"Foot.{s}"].head_local.copy() for s in "LR"}

    def align(self, rest_dirs):
        A = {}
        for n, c in MAP.items():
            if n not in self.bones: continue
            if c == "root":
                A[n] = M.Identity(3)
            else:
                sd = V(rest_dirs[c].tolist()).normalized()
                dd = (self.dst_rest[n] @ Y).normalized()
                A[n] = sd.rotation_difference(dd).to_matrix()
        return A

    def leg_ratio(self, asf):
        L = (asf.bones["lfemur"]["len"] + asf.bones["ltibia"]["len"]) * asf.scale
        return (self.thigh["L"] + self.shin["L"]) / L

    # ---------------------------------------------------------------- main
    def make_clip(self, name, spec, render_cb=None):
        """spec: trial, f0, f1, loop, inplace, speed, mirror, heading ('first'|'travel'|deg),
        travel_dir (for heading='travel': where the motion should go: 'fwd','back','left','right'),
        sword ('drawn'|'sheathed'), abduct (deg), lock_feet, hold (seconds to hold last frame)"""
        src = load_trial(spec["trial"])
        f0, f1 = spec["f0"], spec["f1"]
        speed = spec.get("speed", 1.0)
        fps_src = spec.get("fps", src["fps"])
        dur = (f1 - f0) / fps_src / speed
        N = max(2, int(round(dur * 30)))
        if spec.get("sym") and N % 2:
            N += 1  # half a cycle on a key
        times = [f0 + (f1 - f0) * i / N for i in range(N + 1)]
        q, p = sample(src, times)
        rest_dirs = src["rest"]
        if spec.get("mirror"):
            q, p = mirror_clip(q, p)
            def _sw(n):
                if n.startswith("l") and ("r" + n[1:]) in rest_dirs: return "r" + n[1:]
                if n.startswith("r") and ("l" + n[1:]) in rest_dirs: return "l" + n[1:]
                return n
            rest_dirs = {n: np.array([-1, 1, 1]) * rest_dirs[_sw(n)] for n in rest_dirs}
        ratio = self.leg_ratio(src["asf"])
        A = self.align(rest_dirs)

        # heading normalisation
        h = spec.get("heading", "first")
        root_xy = p["root"][:, :2]
        if h == "first":
            yaw = heading_of(q["root"][0])
        elif h == "mean":
            yaw = math.atan2(np.mean([math.sin(heading_of(x)) for x in q["root"]]), np.mean([math.cos(heading_of(x)) for x in q["root"]]))
        elif h == "travel":
            d = root_xy[-1] - root_xy[0]
            tdir = {"fwd": 0.0, "back": math.pi, "left": math.pi / 2, "right": -math.pi / 2}[spec.get("travel_dir", "fwd")]
            travel_yaw = math.atan2(d[0], -d[1])
            yaw = travel_yaw - tdir
        else:
            yaw = math.radians(float(h))
        Rz = M.Rotation(-yaw, 3, "Z")
        Rzn = np.array(Rz)
        o = p["root"][0].copy(); o[2] = 0
        for n in p:
            p[n] = (p[n] - o) @ Rzn.T
        Rzq = Rz.to_quaternion()
        for n in q:
            q[n] = np.array([list(Rzq @ Q(x)) for x in q[n]])

        # left/right symmetry for a whole-cycle locomotion loop: average each frame with
        # the mirrored pose half a cycle later (left leg <- right leg's motion and back),
        # so both steps get the same timing, length and height. f0..f1 must be one cycle.
        # loop seam: spread the end->start mismatch over the clip
        loop = spec.get("loop", False)
        inplace = spec.get("inplace", loop)
        if loop:
            for n in q:
                d = Q(q[n][0]) @ Q(q[n][-1]).inverted()
                ang = d.angle
                for i in range(len(q[n])):
                    t = i / N
                    q[n][i] = list(Q().slerp(d, t) @ Q(q[n][i]))
            dz = p["root"][0, 2] - p["root"][-1, 2]
            for i in range(N + 1):
                p["root"][i, 2] += dz * i / N

        # left/right symmetry for a whole-cycle locomotion loop (after the seam fix, so the
        # loop is periodic): average each frame with the mirrored pose half a cycle later
        # (left leg <- right leg's motion and back); both steps get the same timing, length
        # and height. f0..f1 must be one gait cycle, N is even.
        if spec.get("sym"):
            if spec.get("mirror") or not loop or N % 2:
                raise ValueError("sym needs a loop, no mirror, an even key count")
            H = N // 2
            # the seam fix for every joint position too (the leg IK targets come from the
            # source ankles): each joint ends where it started, plus the root's travel
            rt = p["root"][N] - p["root"][0]
            for n in p:
                if n == "root": continue
                e = (p[n][N] - p[n][0]) - rt
                for i in range(N + 1): p[n][i] = p[n][i] - e * (i / N)
            tv = p["root"][N] - p["root"][0]; tv[2] = 0
            q2 = {n: np.array([q[n][(i + H) % N] for i in range(N + 1)]) for n in q}
            p2 = {n: np.array([p[n][(i + H) % N] + (tv if i + H >= N else 0) for i in range(N + 1)]) for n in p}
            # mirror about the line through the lateral sway centre
            cx = float(np.mean(p["root"][:N, 0]))
            for n in p:
                p[n][:, 0] -= cx; p2[n][:, 0] -= cx
            q2, p2 = mirror_clip(q2, p2)
            half = np.mean(p2["root"][:N] - p["root"][:N], axis=0); half[2] = 0
            for n in q:
                for i in range(N + 1):
                    a_, b_ = q[n][i], q2[n][i]
                    if np.dot(a_, b_) < 0: b_ = -b_
                    q[n][i] = _slerp_arr(a_, b_, 0.5)
                for i in range(1, N + 1):
                    if np.dot(q[n][i], q[n][i - 1]) < 0: q[n][i] = -q[n][i]
            for n in p:
                p[n] = 0.5 * (p[n] + p2[n] - half)
            def _sw(n):
                if n.startswith("l") and ("r" + n[1:]) in rest_dirs: return "r" + n[1:]
                if n.startswith("r") and ("l" + n[1:]) in rest_dirs: return "l" + n[1:]
                return n
            rest_dirs = {n: 0.5 * (rest_dirs[n] + np.array([-1, 1, 1]) * rest_dirs[_sw(n)]) for n in rest_dirs}
            A = self.align(rest_dirs)
            print("SYM", name, "half-cycle shift", np.round(half, 3).tolist())
        trend = np.zeros((N + 1, 3))
        if inplace:
            dxy = p["root"][-1, :2] - p["root"][0, :2]
            for i in range(N + 1):
                trend[i, :2] = p["root"][0, :2] + dxy * i / N
        travel = (p["root"][-1, :2] - p["root"][0, :2]) * ratio

        # contacts (world, before the in-place shift), source ankles
        ank = {s: p[("l" if s == "L" else "r") + "foot"] for s in "LR"}
        contact = {}
        for s in "LR":
            z = ank[s][:, 2]
            v = np.zeros(N + 1)
            v[1:] = np.linalg.norm(np.diff(ank[s], axis=0), axis=1) * 30
            v[0] = v[1]
            zmin = np.percentile(z, 5)
            c = (v < spec.get("contact_speed", 0.35)) & (z < zmin + 0.04)
            contact[s] = c
        self.ground_z = {s: np.percentile(ank[s][:, 2], 5) for s in "LR"}

        act = new_action(self.arm, name)
        prev = {}
        hips_floor = spec.get("hips_floor", None)
        lock_feet = spec.get("lock_feet", True)
        # contact segments -> locked xy (mean over the segment, world)
        locks = {s: [None] * (N + 1) for s in "LR"}
        cyclic = loop and spec.get("cyclic_locks", spec.get("sym", False))
        tv = p["root"][N, :2] - p["root"][0, :2]
        for s in "LR" if cyclic else ():
            # a loop: a stance that runs over the seam is one segment (frames after the seam
            # are one cycle on, so their world xy is moved back by the cycle's travel)
            c = contact[s][:N]
            if c.all() or not c.any():
                continue
            k0 = int(np.argmin(c))  # a frame in the swing
            order = [(k0 + k) % N for k in range(N)]
            k = 0
            while k < N:
                if c[order[k]]:
                    j = k
                    while j + 1 < N and c[order[j + 1]]: j += 1
                    if j - k >= 2:
                        idx = order[k:j + 1]
                        xy = np.mean([ank[s][f, :2] + (tv if f < k0 else 0) for f in idx], axis=0)
                        for m, f in enumerate(idx):
                            locks[s][f] = (xy - (tv if f < k0 else 0), min(m, j - k - m))
                    k = j + 1
                else:
                    k += 1
            locks[s][N] = None if locks[s][0] is None else (locks[s][0][0] + tv, locks[s][0][1])
        for s in "LR" if not cyclic else ():
            i = 0
            while i <= N:
                if contact[s][i]:
                    j = i
                    while j + 1 <= N and contact[s][j + 1]: j += 1
                    if j - i >= 2:
                        xy = ank[s][i:j + 1, :2].mean(axis=0)
                        for k in range(i, j + 1): locks[s][k] = (xy, min(k - i, j - k))
                    i = j + 1
                else:
                    i += 1
        self.last_contact = contact
        abduct = spec.get("abduct", 6.0)
        for i in range(N + 1):
            tg = {}
            for n, c in MAP.items():
                if n not in self.bones: continue
                Rw = Q(q[c][i]).to_matrix()
                tg[n] = Rw @ A[n].inverted() @ self.dst_rest[n]
            # heavier arms: swing the arm chain out from the body about the forward axis
            if abduct:
                fw = (Q(q["root"][i]).to_matrix() @ V((0, -1, 0)))
                fw.z = 0; fw.normalize()
                for s, sg in (("L", 1), ("R", -1)):
                    Ra = M.Rotation(math.radians(sg * abduct), 3, fw)
                    for n in (f"UpperArm.{s}", f"LowerArm.{s}", f"Wrist.{s}"):
                        tg[n] = Ra @ tg[n]
            rp = p["root"][i] - trend[i]
            hips = V((self.hips_rest.x + rp[0] * ratio, self.hips_rest.y + rp[1] * ratio,
                      self.hips_rest.z + (rp[2] - self.src_hips_h(src)) * ratio + spec.get("hips_dz", 0.0)))
            if hips_floor is not None:
                hips.z = max(hips.z, hips_floor)
            if spec.get("hips_fixed"):
                hips = self.hips_rest.copy() + V(spec.get("hips_off", (0, 0, 0)))
            if spec.get("override"):
                spec["override"](self, tg, i, N)
            basis, Mp = self.poser.solve(tg, {"Hips": hips})
            # leg IK: ground height + planted feet
            if lock_feet:
                changed = False
                for s, c in (("L", "l"), ("R", "r")):
                    a_src = ank[s][i]
                    zdes = self.ankle_rest[s].z + (a_src[2] - self.ground_z[s]) * ratio
                    hip_w = Mp[f"UpperLeg.{s}"].to_translation()
                    a_fk = Mp[f"Foot.{s}"].to_translation()
                    tgt = a_fk.copy()
                    tgt.z = max(zdes, self.ankle_rest[s].z - 0.01) if spec.get("ground", True) else a_fk.z
                    if locks[s][i] is not None:
                        xy, edge = locks[s][i]
                        w = min(1.0, (edge + 1) / 3.0)
                        tgt.x = tgt.x * (1 - w) + (hips.x + (xy[0] - p["root"][i][0]) * ratio) * w
                        tgt.y = tgt.y * (1 - w) + (hips.y + (xy[1] - p["root"][i][1]) * ratio) * w
                    if (tgt - a_fk).length > 1e-4:
                        self.two_bone(tg, Mp, s, hip_w, tgt)
                        changed = True
                if changed:
                    basis, Mp = self.poser.solve(tg, {"Hips": hips})
            # two-handed grip: the left hand goes onto the hilt below the right
            if spec.get("sword") == "drawn" and spec.get("two_hand", True):
                dh = float(np.linalg.norm(p["lhand"][i] - p["rhand"][i]))
                w = min(1.0, max(0.0, (0.40 - dh) / 0.2))
                if w > 0:
                    G = Mp["Wrist.R"] @ self.grip
                    tip = (G.to_3x3() @ self.sw_axis_local).normalized()
                    gp = G @ self.sw_grip_local
                    want = gp - tip * 0.10  # the left fist below the right, toward the pommel
                    # the target is for the left grip point; walk back to the wrist
                    want = want - (Mp["Wrist.L"].to_3x3() @ self.grip_off_l)
                    sh = Mp["UpperArm.L"].to_translation()
                    cur = Mp["Wrist.L"].to_translation()
                    self.two_bone(tg, Mp, "L", sh, cur.lerp(want, w), arm=True)
                    basis, Mp = self.poser.solve(tg, {"Hips": hips})
            self.extra(basis, Mp, spec, i, N)
            key_basis(self.arm, basis, i, names=set(basis.keys()), prev=prev, loc_names=("Hips", "Blade"))
            if render_cb: render_cb(i)
        info = dict(frames=N + 1, seconds=round(N / 30, 3), trial=spec["trial"], src_frames=[f0, f1], src_fps=fps_src,
                    loop=loop, inplace=inplace, mirror=bool(spec.get("mirror")), speed=speed,
                    travel_m=[round(float(x), 3) for x in travel])
        return act, info

    def src_hips_h(self, src):
        if "_hh" not in src:
            asf = src["asf"]
            # standing root height: hip joint offset + leg + foot
            b = asf.bones
            hh = -(cmu.P @ (b["lhipjoint"]["dir"] * b["lhipjoint"]["len"]))[2] * asf.scale
            hh += (b["lfemur"]["len"] + b["ltibia"]["len"]) * asf.scale
            src["_hh"] = hh
            src["_ank_h"] = 0
        # source ground: the clip's ankle height at contact sits at the source "rest" ankle height
        return src["_hh"] + float(np.mean(list(self.ground_z.values())))

    def two_bone(self, tg, Mp, s, H, T, arm=False):
        if arm:
            a, b = self.upper[s], self.lower[s]; n1, n2 = f"UpperArm.{s}", f"LowerArm.{s}"
        else:
            a, b = self.thigh[s], self.shin[s]; n1, n2 = f"UpperLeg.{s}", f"LowerLeg.{s}"
        K = Mp[n2].to_translation()
        d = T - H
        L = min(d.length, a + b - 1e-4)
        dn = d.normalized()
        T = H + dn * L
        pole = (K - H) - dn * (K - H).dot(dn)
        if pole.length < 1e-5:
            pole = V((0, -1, 0)) - dn * dn.y
        pole.normalize()
        x = (a * a - b * b + L * L) / (2 * L)
        y = math.sqrt(max(a * a - x * x, 0))
        Kn = H + dn * x + pole * y
        for n, p0, p1 in ((n1, H, Kn), (n2, Kn, T)):
            cur = tg[n]
            d0 = (cur @ Y).normalized()
            tg[n] = d0.rotation_difference((p1 - p0).normalized()).to_matrix() @ cur

    def extra(self, basis, Mp, spec, i, N):
        """sword placement and finger curl"""
        sw = spec.get("sword", "sheathed")
        if self.blade is not None:
            hand = Mp["Wrist.R"]
            if sw == "drawn":
                W = hand @ self.grip
            else:
                W = Mp["sword"]
            b = self.bones["Blade"]
            rel = b.parent.matrix_local.inverted() @ b.matrix_local
            basis["Blade"] = rel.inverted() @ hand.inverted() @ W
        curl = spec.get("curl", 75 if sw == "drawn" else 18)
        curl_l = spec.get("curl_l", 60 if sw == "drawn" else 18)
        for s, cv in (("R", curl), ("L", curl_l)):
            for f in ("Index", "Middle", "Ring", "Pinky"):
                for k in (1, 2, 3):
                    n = f"{f}{k}.{s}"
                    if n in basis:
                        basis[n] = basis[n] @ M.Rotation(math.radians(self.curl_sign[s] * cv * (0.8 if k == 1 else 1.0)), 4, "X")
            for k, kf in ((1, self.thumb_k[0]), (2, self.thumb_k[1]), (3, self.thumb_k[2])):
                n = f"Thumb{k}.{s}"
                if n in basis:
                    basis[n] = basis[n] @ M.Rotation(math.radians(self.thumb_axis[1] * cv * kf), 4, self.thumb_axis[0])
