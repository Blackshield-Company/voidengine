# Medieval tack for the H1 horse, modelled from primitives and ray casts against the body
# in the Idle pose, then inverse-skinned into the rig's rest pose.
# Pieces: saddle cloth, war saddle (seat, pommel, cantle, flaps), girth with buckles,
# stirrup leathers + irons, bridle (headstall, browband, noseband, throatlatch, bit), reins.
import bpy, math
from mathutils import Vector as V, Matrix as M, Quaternion as Q
from mathutils.bvhtree import BVHTree

MATS = {
    "Tack_Leather": dict(color=(0.032, 0.014, 0.006), rough=0.55, metal=0.0),
    "Tack_Metal": dict(color=(0.48, 0.47, 0.45), rough=0.38, metal=1.0),
    "Tack_Cloth": dict(color=(0.102, 0.007, 0.007), rough=0.88, metal=0.0),  # #5a1414
    "Tack_Wood": dict(color=(0.11, 0.050, 0.020), rough=0.50, metal=0.0),
}
TRUNK_BONES = {"DEF-pelvis", "DEF-spine_01", "Back", "DEF-spine_03", "DEF-belly", "DEF-girth.L", "DEF-girth.R"}
NECK_BONES = {"DEF-spine_03", "Back", "DEF-neck_01", "DEF-neck_02", "DEF-neck_03", "DEF-neck_04", "DEF-neck_05",
              "DEF-scapula.L", "DEF-scapula.R"}
CLOTH_BONES = TRUNK_BONES | {"DEF-scapula.L", "DEF-scapula.R"}
THROAT_BONES = {"DEF-head", "DEF-neck_05", "DEF-neck_04", "DEF-neck_03"}


def make_material(name, spec, maps=None):
    """Principled BSDF; with maps ({"base", "mr", "normal"} images) wired the way the
    glTF exporter reads them: base colour (sRGB), roughness = G and metallic = B of
    one metallic-roughness image (Non-Color), a tangent-space normal map."""
    m = bpy.data.materials.get(name) or bpy.data.materials.new(name)
    m.use_nodes = True
    nt = m.node_tree
    nt.nodes.clear()
    out = nt.nodes.new("ShaderNodeOutputMaterial")
    b = nt.nodes.new("ShaderNodeBsdfPrincipled")
    nt.links.new(b.outputs[0], out.inputs[0])
    b.inputs["Base Color"].default_value = (*spec["color"], 1.0)
    b.inputs["Roughness"].default_value = spec["rough"]
    b.inputs["Metallic"].default_value = spec["metal"]
    m.diffuse_color = (*spec["color"], 1.0)
    if maps:
        tb = nt.nodes.new("ShaderNodeTexImage"); tb.image = maps["base"]
        nt.links.new(tb.outputs["Color"], b.inputs["Base Color"])
        tm = nt.nodes.new("ShaderNodeTexImage"); tm.image = maps["mr"]
        sp = nt.nodes.new("ShaderNodeSeparateColor")
        nt.links.new(tm.outputs["Color"], sp.inputs[0])
        nt.links.new(sp.outputs[1], b.inputs["Roughness"])
        nt.links.new(sp.outputs[2], b.inputs["Metallic"])
        b.inputs["Roughness"].default_value = 1.0
        b.inputs["Metallic"].default_value = 1.0
        tn = nt.nodes.new("ShaderNodeTexImage"); tn.image = maps["normal"]
        nm = nt.nodes.new("ShaderNodeNormalMap")
        nt.links.new(tn.outputs["Color"], nm.inputs["Color"])
        nt.links.new(nm.outputs["Normal"], b.inputs["Normal"])
    return m


def smoothstep(u):
    u = max(0.0, min(1.0, u))
    return u * u * (3 - 2 * u)


class Body:
    """posed body surface + skin weight lookup"""

    def __init__(self, body, arm):
        dg = bpy.context.evaluated_depsgraph_get()
        ev = body.evaluated_get(dg)
        me = ev.to_mesh()
        self.verts = [body.matrix_world @ v.co for v in me.vertices]
        self.polys = [tuple(p.vertices) for p in me.polygons]
        ev.to_mesh_clear()
        self.bvh = BVHTree.FromPolygons(self.verts, self.polys)
        gname = {g.index: g.name for g in body.vertex_groups}
        self.w = []
        for v in body.data.vertices:
            self.w.append({gname[g.group]: g.weight for g in v.groups if g.weight > 1e-4})

    def ray(self, o, d):
        h = self.bvh.ray_cast(V(o), V(d).normalized())
        return (h[0], h[1]) if h[0] is not None else (None, None)

    def top(self, y, x=0.0):
        p, _ = self.ray((x, y, 3.0), (0, 0, -1))
        return p.z if p is not None else None

    def nearest(self, p):
        loc, nrm, fi, d = self.bvh.find_nearest(V(p))
        return loc, nrm, fi

    def weights(self, p, allowed=None):
        loc, nrm, fi = self.nearest(p)
        acc = {}
        vs = self.polys[fi]
        tot = 0.0
        for vi in vs:
            k = 1.0 / max(1e-4, (self.verts[vi] - loc).length)
            tot += k
            for g, w in self.w[vi].items():
                acc[g] = acc.get(g, 0.0) + w * k
        acc = {g: w / tot for g, w in acc.items()}
        return clean_weights(acc, allowed)

    def push_out(self, p, off):
        loc, nrm, fi = self.nearest(p)
        dv = p - loc
        if dv.dot(nrm) < off:
            return loc + nrm * off
        return p


def clean_weights(acc, allowed=None, top=4):
    if allowed is not None:
        acc = {g: w for g, w in acc.items() if g in allowed}
    items = sorted(acc.items(), key=lambda kv: -kv[1])[:top]
    s = sum(w for _, w in items)
    if s <= 1e-6:
        return None
    return {g: w / s for g, w in items if w / s > 0.01}


class Builder:
    def __init__(self):
        self.v = []; self.f = []; self.fm = []; self.w = []; self.part = []; self.cur = "misc"
        self.uv = []  # per vertex (u, v) or None (box projection later)

    def add_vert(self, p, w, uv=None):
        self.v.append(V(p)); self.w.append(w); self.part.append(self.cur); self.uv.append(uv)
        return len(self.v) - 1

    def add_face(self, idx, mat):
        self.f.append(tuple(idx)); self.fm.append(mat)

    # ---------------------------------------------------------------- primitives
    def grid(self, rows, mat, wfun, closed_u=False, flip=False, uvs=None):
        """rows: list of lists of points (same length). returns index grid"""
        ids = [[self.add_vert(p, wfun(p), uvs[i][j] if uvs else None) for j, p in enumerate(r)] for i, r in enumerate(rows)]
        nr, nc = len(ids), len(ids[0])
        for i in range(nr - 1):
            for j in range(nc - (0 if closed_u else 1)):
                j2 = (j + 1) % nc
                q = [ids[i][j], ids[i][j2], ids[i + 1][j2], ids[i + 1][j]]
                self.add_face(q[::-1] if flip else q, mat)
        return ids

    def slab(self, top, bot, mat, wfun, uvs=None):
        """closed solid between two point grids of equal shape (top faces outwards)"""
        a = self.grid(top, mat, wfun, uvs=uvs)
        b = self.grid(bot, mat, wfun, flip=True, uvs=uvs)
        nr, nc = len(a), len(a[0])
        ring = [(0, j) for j in range(nc)] + [(i, nc - 1) for i in range(1, nr)] + \
               [(nr - 1, j) for j in range(nc - 2, -1, -1)] + [(i, 0) for i in range(nr - 2, 0, -1)]
        for k in range(len(ring)):
            i0, j0 = ring[k]; i1, j1 = ring[(k + 1) % len(ring)]
            self.add_face([a[i1][j1], a[i0][j0], b[i0][j0], b[i1][j1]], mat)

    def strap(self, pts, nrms, width, thick, mat, wfun, closed=False):
        """flat strap of box section along pts; nrms = outward normal per point"""
        n = len(pts)
        secs = []
        arc = 0.0
        for i in range(n):
            if i:
                arc += (pts[i] - pts[i - 1]).length
            su = arc / 0.25  # leather tiles every 25 cm along the strap
            if closed:
                t = (pts[(i + 1) % n] - pts[i - 1])
            else:
                t = pts[min(i + 1, n - 1)] - pts[max(i - 1, 0)]
            t.normalize()
            nr = (nrms[i] - t * nrms[i].dot(t)).normalized()
            b = t.cross(nr).normalized()
            p = pts[i]
            w = wfun(p) if callable(wfun) else (wfun[i] if isinstance(wfun, list) else wfun)
            k = width / 0.25
            secs.append([self.add_vert(p + b * width / 2, w, (su, 0.0)), self.add_vert(p + b * width / 2 + nr * thick, w, (su, k * 0.5)),
                         self.add_vert(p - b * width / 2 + nr * thick, w, (su, k)), self.add_vert(p - b * width / 2, w, (su, k * 1.5))])
        for i in range(n - (0 if closed else 1)):
            s0, s1 = secs[i], secs[(i + 1) % n]
            for k in range(4):
                k2 = (k + 1) % 4
                self.add_face([s0[k], s1[k], s1[k2], s0[k2]], mat)
        if not closed:
            self.add_face(secs[0][::-1], mat); self.add_face(secs[-1], mat)

    def tube(self, pts, radius, mat, wfun, sides=6, closed=False, up=V((0, 0, 1))):
        n = len(pts)
        secs = []
        for i in range(n):
            if closed:
                t = pts[(i + 1) % n] - pts[i - 1]
            else:
                t = pts[min(i + 1, n - 1)] - pts[max(i - 1, 0)]
            t.normalize()
            a = up - t * up.dot(t)
            if a.length < 1e-4:
                a = V((1, 0, 0)) - t * t.x
            a.normalize(); b = t.cross(a)
            w = wfun(pts[i]) if callable(wfun) else (wfun[i] if isinstance(wfun, list) else wfun)
            secs.append([self.add_vert(pts[i] + (a * math.cos(2 * math.pi * k / sides) + b * math.sin(2 * math.pi * k / sides)) * radius, w)
                         for k in range(sides)])
        for i in range(n - (0 if closed else 1)):
            s0, s1 = secs[i], secs[(i + 1) % n]
            for k in range(sides):
                k2 = (k + 1) % sides
                self.add_face([s0[k], s0[k2], s1[k2], s1[k]], mat)
        if not closed:
            self.add_face(secs[0][::-1], mat); self.add_face(secs[-1], mat)

    def box(self, c, ax, ay, az, mat, w):
        """box centred at c with half-axis vectors"""
        ids = []
        for sx in (-1, 1):
            for sy in (-1, 1):
                for sz in (-1, 1):
                    ids.append(self.add_vert(c + ax * sx + ay * sy + az * sz, w))
        F = [(0, 1, 3, 2), (4, 6, 7, 5), (0, 4, 5, 1), (2, 3, 7, 6), (0, 2, 6, 4), (1, 5, 7, 3)]
        for f in F:
            self.add_face([ids[i] for i in f], mat)


def smooth_grid(rows, iters=6, k=0.5):
    """Laplacian smoothing of a point grid; edges slide along themselves, corners stay"""
    nr, nc = len(rows), len(rows[0])
    g = [[p.copy() for p in r] for r in rows]
    for _ in range(iters):
        new = [[p.copy() for p in r] for r in g]
        for i in range(nr):
            for j in range(nc):
                ei, ej = i in (0, nr - 1), j in (0, nc - 1)
                if ei and ej:
                    continue
                if ei:
                    avg = (g[i][j - 1] + g[i][j + 1]) / 2
                elif ej:
                    avg = (g[i - 1][j] + g[i + 1][j]) / 2
                else:
                    avg = (g[i - 1][j] + g[i + 1][j] + g[i][j - 1] + g[i][j + 1]) / 4
                new[i][j] = g[i][j].lerp(avg, k)
        g = new
    return g


def resample(pts, step):
    out = [pts[0]]
    acc = 0.0
    for i in range(1, len(pts)):
        a, b = pts[i - 1], pts[i]
        seg = (b - a).length
        k = max(1, int(math.ceil(seg / step)))
        for j in range(1, k + 1):
            out.append(a.lerp(b, j / k))
    return out


def bezier(p0, p1, p2, n):
    return [p0 * (1 - t) ** 2 + p1 * 2 * (1 - t) * t + p2 * t * t for t in (i / (n - 1) for i in range(n))]


def add_hinge_bones(arm, specs, parent):
    """New deform bones under `parent`: (name, head, tail) given in the current (posed) world
    space; their rest is placed so that in this pose they sit there (rigid with the parent)."""
    import bpy
    A = arm.matrix_world
    pbone, pp = arm.data.bones[parent], arm.pose.bones[parent]
    skin = A @ pp.matrix @ pbone.matrix_local.inverted() @ A.inverted()
    to_arm = A.inverted() @ skin.inverted()
    vl = bpy.context.view_layer
    prev = vl.objects.active
    vl.objects.active = arm
    bpy.ops.object.mode_set(mode="EDIT")
    for name, head, tail in specs:
        eb = arm.data.edit_bones.new(name)
        eb.head = to_arm @ head
        eb.tail = to_arm @ tail
        eb.parent = arm.data.edit_bones[parent]
        eb.use_deform = True
    bpy.ops.object.mode_set(mode="OBJECT")
    vl.objects.active = prev
    vl.update()


def build_tack(arm, body_obj, cfg, log=print, tex_dir=None):
    """build the tack in the current (Idle) pose. Returns (object, stats)"""
    B = Body(body_obj, arm)
    S = {}
    bld = Builder()
    mats = list(MATS)
    LE, ME, CL, WO = (mats.index(n) for n in ("Tack_Leather", "Tack_Metal", "Tack_Cloth", "Tack_Wood"))

    def wtrunk(p):
        return B.weights(p, TRUNK_BONES) or {"Back": 1.0}

    # ------------------------------------------------------------ trunk sections
    def section(y, side, zc_drop=0.36, step_deg=4, maxdeg=124):
        """one side of the trunk cross-section at y: list of (point, radial dir)"""
        top = B.top(y)
        c = V((0, y, top - zc_drop))
        out = []
        for k in range(0, maxdeg + 1, step_deg):
            th = math.radians(k) * side
            d = V((math.sin(th), 0, math.cos(th)))
            p, n = B.ray(c + d * 1.5, -d)
            if p is None:
                break
            out.append((p, d))
        return out

    sec_cache = {}

    def side_curve(y, side, off, z_bottom):
        """surface curve from the spine down one side, offset 'off' outwards, hanging
        vertically below the widest point down to z_bottom. Returns list of points"""
        key = (round(y, 4), side)
        if key not in sec_cache:
            sec_cache[key] = section(y, side)
        sec = sec_cache[key]
        pts = [p + d * off for p, d in sec]
        # cut at widest point
        kmax = max(range(len(pts)), key=lambda i: abs(pts[i].x))
        pts = pts[:kmax + 1]
        while pts and pts[-1].z < z_bottom:
            pts.pop()
        if pts and pts[-1].z > z_bottom + 0.005:
            pts.append(V((pts[-1].x, y, z_bottom)))
        return pts

    def arc_point(pts, s):
        """point at arc length s along pts"""
        acc = 0.0
        for i in range(1, len(pts)):
            seg = (pts[i] - pts[i - 1]).length
            if acc + seg >= s:
                return pts[i - 1].lerp(pts[i], (s - acc) / max(seg, 1e-6))
            acc += seg
        return pts[-1].copy()

    def arc_len(pts):
        return sum((pts[i] - pts[i - 1]).length for i in range(1, len(pts)))

    # ------------------------------------------------------------ saddle cloth
    bld.cur = "cloth"
    Y0, Y1 = cfg["cloth_y"]
    CLOTH_OFF, CLOTH_TH = 0.010, 0.007
    ZB = cfg["cloth_bottom"]
    nrow, ncol = 22, 15
    top_rows, bot_rows = [], []
    for i in range(nrow):
        u = i / (nrow - 1)
        y = Y0 + (Y1 - Y0) * u
        # rounded corners: bottom edge rises at the ends
        e = min(u, 1 - u) / 0.18
        zb = ZB + 0.16 * (1 - smoothstep(e)) ** 1.5
        # cut away over the elbow (the forearm swings back to about y = -0.45)
        zb = max(zb, ZB + cfg["cloth_elbow_cut"] * smoothstep((cfg["cloth_elbow_y"] - y) / 0.10))
        off = CLOTH_OFF + 0.012 * smoothstep((-0.48 - y) / 0.10)
        rt, rb = [], []
        for side in (-1, 1):
            ct = side_curve(y, side, off + CLOTH_TH, zb)
            cb = side_curve(y, side, off, zb)
            Lt, Lb = arc_len(ct), arc_len(cb)
            cols_t = [arc_point(ct, Lt * j / (ncol - 1)) for j in range(ncol)]
            cols_b = [arc_point(cb, Lb * j / (ncol - 1)) for j in range(ncol)]
            if side < 0:
                rt += cols_t[::-1][:-1]; rb += cols_b[::-1][:-1]
            else:
                rt += cols_t; rb += cols_b
        top_rows.append(rt); bot_rows.append(rb)
    bot_rows = [[B.push_out(p, CLOTH_OFF) for p in r] for r in smooth_grid(bot_rows, 8)]
    top_rows = [[B.push_out(p, CLOTH_OFF + CLOTH_TH) for p in r] for r in smooth_grid(top_rows, 8)]
    # soft folds: the cloth hangs in shallow waves that deepen toward the hem
    ncl = len(top_rows[0])
    for i in range(nrow):
        u = i / (nrow - 1)
        for j in range(ncl):
            vv = j / (ncl - 1)
            hem = smoothstep((abs(vv - 0.5) - 0.18) / 0.32)
            a = 0.012 * hem * (math.sin(u * math.pi * 7.0 + 0.6) + 0.35 * math.sin(u * math.pi * 13.0 + 1.7))
            for rows in (top_rows, bot_rows):
                p = rows[i][j]
                c = V((0, p.y, p.z + 0.25))
                d = V((p.x, 0, 0)).normalized() if abs(p.x) > 1e-4 else V((0, 0, 1))
                rows[i][j] = p + d * max(a, -0.004)
    cuv = [[(u_i / (nrow - 1), j / (ncl - 1)) for j in range(ncl)] for u_i in range(nrow)]
    bld.slab(top_rows, bot_rows, CL, lambda p: B.weights(p, CLOTH_BONES) or {"Back": 1.0}, uvs=cuv)
    S["cloth"] = {"y_range": [Y0, Y1], "bottom_z": ZB}

    # ------------------------------------------------------------ seat
    bld.cur = "seat"
    SY0, SY1 = cfg["seat_y"]
    YD = cfg["seat_deep_y"]
    ztop_deep = B.top(YD)
    ZD = ztop_deep + cfg["seat_height"]
    K = cfg["seat_curve"]

    def z_seat(y):
        return ZD + K * (y - YD) ** 2

    SEAT_ARC = cfg["seat_arc"]
    BASE_OFF = CLOTH_OFF + CLOTH_TH + 0.002
    H_EDGE = 0.030
    srow, scol = 16, 15
    seat_top, seat_bot = [], []
    for i in range(srow):
        y = SY0 + (SY1 - SY0) * i / (srow - 1)
        rt, rb = [], []
        for side in (-1, 1):
            cb = side_curve(y, side, BASE_OFF, 0.0)
            ztop = cb[0].z
            hc = z_seat(y) - ztop
            pts_b = [arc_point(cb, SEAT_ARC * j / (scol - 1)) for j in range(scol)]
            sec = sec_cache[(round(y, 4), side)]
            pts_t = []
            for j, pb_ in enumerate(pts_b):
                s = j / (scol - 1)
                # radial direction at this arc position
                d = min(sec, key=lambda pd: (pd[0] - pb_).length)[1]
                h = H_EDGE + (hc - H_EDGE) * (1 - s ** 2.6)
                pts_t.append(pb_ + d * h)
            if side < 0:
                rt += pts_t[::-1][:-1]; rb += pts_b[::-1][:-1]
            else:
                rt += pts_t; rb += pts_b
        seat_top.append(rt); seat_bot.append(rb)
    seat_bot = [[B.push_out(p, BASE_OFF) for p in r] for r in smooth_grid(seat_bot, 6)]
    seat_top = smooth_grid(seat_top, 14)
    for i in range(len(seat_top)):
        for j in range(len(seat_top[0])):
            t, b = seat_top[i][j], seat_bot[i][j]
            if t.z < b.z + 0.02:
                t.z = b.z + 0.02
    bld.slab(seat_top, seat_bot, LE, wtrunk)

    def seat_z_at(x, y):
        best = None
        for r in seat_top:
            for p in r:
                dd = (p.x - x) ** 2 + (p.y - y) ** 2
                if best is None or dd < best[0]:
                    best = (dd, p.z)
        return best[1]

    seat_pt = V((0, YD, ZD))
    S["seat"] = {"y_range": [SY0, SY1], "deep_point": list(seat_pt), "back_top_z_under_seat": ztop_deep,
                 "seat_above_back": ZD - ztop_deep}

    # ------------------------------------------------------------ flaps (skirts)
    bld.cur = "flaps"
    FY0, FY1 = cfg["flap_y"]
    FZ = cfg["flap_bottom"]
    FOFF = BASE_OFF + 0.002
    frow, fcol = 12, 9
    for side in (-1, 1):
        ft, fb = [], []
        for i in range(frow):
            u = i / (frow - 1)
            y = FY0 + (FY1 - FY0) * u
            e = min(u, 1 - u) / 0.25
            zb = FZ + 0.10 * (1 - smoothstep(e)) ** 1.5
            cb = side_curve(y, side, FOFF, zb)
            ct = side_curve(y, side, FOFF + 0.010, zb)
            s0 = SEAT_ARC * 0.70
            Lb, Lt = arc_len(cb), arc_len(ct)
            rb = [arc_point(cb, s0 + (Lb - s0) * j / (fcol - 1)) for j in range(fcol)]
            rt = [arc_point(ct, s0 + (Lt - s0) * j / (fcol - 1)) for j in range(fcol)]
            ft.append(rt if side > 0 else rt[::-1]); fb.append(rb if side > 0 else rb[::-1])
        fb = [[B.push_out(p, FOFF) for p in r] for r in smooth_grid(fb, 6)]
        ft = [[B.push_out(p, FOFF + 0.010) for p in r] for r in smooth_grid(ft, 6)]
        bld.slab(ft, fb, LE, wtrunk)
    S["flaps"] = {"y_range": [FY0, FY1], "bottom_z": FZ}

    # ------------------------------------------------------------ pommel (front arch, wood)
    bld.cur = "pommel"
    YP = SY0 + 0.035
    rows_f, rows_b = [], []
    ncols = len(seat_top[0])
    PH = cfg["pommel_height"]
    NT = 12
    for t_i in range(NT):
        t = t_i / (NT - 1)
        rf, rb = [], []
        for j in range(ncols):
            u = j / (ncols - 1) * 2 - 1
            # bottom: seat top surface at the front row
            bp = seat_top[1][j].copy()
            bp.z -= 0.03
            # a tall bow over the withers: arched top, horns flaring out at the corners
            topz = z_seat(YP) + PH * (1 - 0.40 * u * u) + 0.035 * abs(u) ** 6
            x = bp.x * (1 - 0.34 * t) + math.copysign(0.05, bp.x) * t ** 3 * abs(u) ** 2
            z = bp.z + (topz - bp.z) * t
            yy = YP - 0.05 * t * t - 0.05 * smoothstep((t - 0.65) / 0.35)  # the top rolls forward
            p = V((x, yy, z))
            th = 0.016 + 0.014 * smoothstep((t - 0.6) / 0.4)  # thicker rolled lip at the top
            rf.append(p + V((0, -th, 0))); rb.append(p + V((0, th, 0)))
        rows_f.append(rf); rows_b.append(rb)
    bld.cur = "bows"
    bld.slab(rows_b, rows_f, WO, lambda p: {"Back": 1.0})
    S["pommel_top_z"] = z_seat(YP) + PH

    # ------------------------------------------------------------ cantle (rear, wraps the hips)
    bld.cur = "cantle"
    YC = cfg["cantle_center_y"]
    RX, RY = cfg["cantle_rx"], cfg["cantle_ry"]
    CH = cfg["cantle_height"]
    rows_i, rows_o = [], []
    nphi = 17
    NT = 12
    bld.cur = "bows"
    for t_i in range(NT):
        t = t_i / (NT - 1)
        ri, ro = [], []
        for k in range(nphi):
            phi = math.radians(-112 + 224 * k / (nphi - 1))
            fl = 1 + 0.18 * t  # flare outwards at the top
            x = RX * math.sin(phi) * fl
            y = YC + RY * math.cos(phi) * fl + 0.03 * t
            zb = seat_z_at(x, y) - 0.03
            zt = ZD + CH * (1 - 0.62 * (abs(phi) / math.radians(112)) ** 2)
            z = zb + (zt - zb) * t
            dirr = V((math.sin(phi) / RX, math.cos(phi) / RY, 0)).normalized()
            # the top of the cantle rolls back over (a rounded lip), thicker there
            roll = smoothstep((t - 0.7) / 0.3)
            p = V((x, y, z)) + dirr * 0.025 * roll
            th = 0.015 + 0.012 * roll
            ri.append(p - dirr * th); ro.append(p + dirr * th)
        rows_i.append(ri); rows_o.append(ro)
    bld.slab(rows_o, rows_i, WO, lambda p: {"Back": 1.0})
    S["cantle_top_z"] = ZD + CH

    # ------------------------------------------------------------ girth + buckles
    bld.cur = "girth"
    YG = cfg["girth_y"]
    gpts = []
    topg = B.top(YG)
    cg = V((0, YG, topg - 0.40))
    for k in range(70, 291, 6):
        th = math.radians(k)
        d = V((math.sin(th), 0, math.cos(th)))
        p, n = B.ray(cg + d * 1.5, -d)
        if p is None:
            continue
        # the barrel widens behind the girth line: clear both strap edges
        for dy in (-0.045, 0.045):
            q, _ = B.ray(cg + V((0, dy, 0)) + d * 1.5, -d)
            if q is not None:
                r = (q - cg - V((0, dy, 0))).dot(d)
                if r > (p - cg).dot(d):
                    p = cg + d * r + V((0, 0, 0))
        p.y = YG
        clothed = p.z > ZB - 0.01
        off = (CLOTH_OFF + CLOTH_TH + 0.004) if clothed else 0.006
        gpts.append((p + d * off, d))
    gp = [p for p, d in gpts]; gn = [d for p, d in gpts]
    bld.strap(gp, gn, 0.085, 0.008, LE, lambda p: B.weights(p) or {"Back": 1.0})
    for side in (-1, 1):
        # buckle at the top end of the girth on each side
        p, d = min(gpts, key=lambda pd: abs(pd[0].z - (FZ + 0.02)) + (0 if pd[0].x * side > 0 else 9))
        bc = p + d * 0.012
        bld.box(bc, V((0, 0.032, 0)), V((0, 0, 0.026)), d * 0.005, ME, {"Back": 1.0})
    S["girth_y"] = YG

    # ------------------------------------------------------------ stirrup leathers + irons
    bld.cur = "stirrups"
    YS = cfg["stirrup_y"]
    ZT = cfg["tread_z"]
    stirrups = {}
    STIRRUP_BONES = []
    for side in (-1, 1):
        cflap = side_curve(YS, side, FOFF + 0.010, 1.0)
        # bar point under the seat edge
        bar = arc_point(cflap, SEAT_ARC * 0.72) + V((0, 0, 0.005))

        def x_at(z):
            best = min(cflap, key=lambda p: abs(p.z - z))
            return abs(best.x)
        z_eye = ZT + 0.165
        xs = max(x_at(z) for z in (1.20, 1.25, 1.30, 1.35, 1.40)) + 0.018
        xs = max(xs, x_at(1.15) + 0.03)
        mid = V((side * xs, YS, 1.36))
        eye = V((side * (xs + 0.012), YS, z_eye))
        lp = resample([bar, V((side * (abs(bar.x) * 0.5 + xs * 0.5), YS, (bar.z + 1.36) / 2 + 0.03)), mid, eye], 0.03)
        ln = [V((side, 0, 0.25)).normalized() for _ in lp]
        # the leather and iron hang from their own hinge bone at the bar (the game swings
        # them out with the rider's leg, or lets them hang)
        sbone = "Stirrup.L" if side > 0 else "Stirrup.R"
        STIRRUP_BONES.append((sbone, bar.copy(), V((side * (xs + 0.03), YS, ZT))))
        bld.strap(lp, ln, 0.032, 0.006, LE, {sbone: 1.0})
        # iron: plane parallel to the horse's side, tread along y
        xc = side * (xs + 0.03)
        hw = 0.065
        arch = [V((xc, YS - hw, ZT + 0.008)), V((xc, YS - hw * 0.98, ZT + 0.06)), V((xc, YS - hw * 0.75, ZT + 0.12)),
                V((xc, YS - hw * 0.35, ZT + 0.155)), V((xc, YS, ZT + 0.162)), V((xc, YS + hw * 0.35, ZT + 0.155)),
                V((xc, YS + hw * 0.75, ZT + 0.12)), V((xc, YS + hw * 0.98, ZT + 0.06)), V((xc, YS + hw, ZT + 0.008))]
        arch = resample(arch, 0.02)
        bld.tube(arch, 0.0085, ME, {sbone: 1.0}, sides=6, up=V((side, 0, 0)))
        bld.box(V((xc, YS, ZT)), V((0, hw + 0.006, 0)), V((0.028, 0, 0)), V((0, 0, 0.007)), ME, {sbone: 1.0})
        stirrups[side] = {"tread_center": [round(xc, 4), YS, ZT], "leather_bar": [round(v, 4) for v in bar]}
    S["stirrups"] = stirrups

    # saddle width at the rider's thighs: across the flaps 0.15 m below the seat at the stirrup bar
    widths = {}
    for dz in (0.15, 0.25, 0.35):
        zt = ZD - dz
        wl = max(abs(p.x) for p in side_curve(YS, 1, FOFF + 0.010, 0.0) if abs(p.z - zt) < 0.03)
        wr = max(abs(p.x) for p in side_curve(YS, -1, FOFF + 0.010, 0.0) if abs(p.z - zt) < 0.03)
        widths[f"seat-{dz:.2f}m (z={zt:.3f})"] = round(wl + wr, 3)
    S["saddle_width_at_thighs"] = {"y": YS, "outer_width_over_flaps": widths}

    # ------------------------------------------------------------ bridle (rigid to the head)
    pb = arm.pose.bones
    A = arm.matrix_world

    def ph(n):
        return A @ pb[n].head

    earL, earR = ph("DEF-ear_01.L"), ph("DEF-ear_01.R")
    lcL, lcR = ph("DEF-lip_corner.L"), ph("DEF-lip_corner.R")
    eyeL, eyeR = ph("DEF-eye.L"), ph("DEF-eye.R")
    lar = ph("DEF-larynx")
    ear_mid = (earL + earR) / 2; mouth = (lcL + lcR) / 2; eye_mid = (eyeL + eyeR) / 2
    l = (earL - earR).normalized()
    f = (mouth - ear_mid).normalized()
    l = (l - f * l.dot(f)).normalized()
    n = l.cross(f).normalized()
    if n.dot(eye_mid - lar) < 0:
        n = -n
    HEAD = {"DEF-head": 1.0}

    def project_path(anchors, off, step=0.015, iters=4):
        pts = resample([V(a) for a in anchors], step)
        for it in range(iters):
            new = []
            for i, p in enumerate(pts):
                loc, nrm, fi = B.nearest(p)
                new.append(loc + nrm * off)
            pts = new
            if it < iters - 1:
                sm = [pts[0]] + [(pts[i - 1] + pts[i] * 2 + pts[i + 1]) / 4 for i in range(1, len(pts) - 1)] + [pts[-1]]
                pts = sm
        nrms = [B.nearest(p)[1] for p in pts]
        return pts, nrms

    bld.cur = "bitrings"
    ringL = lcL + l * 0.054 - f * 0.005   # clear of the cheek when the jaw works (Chewing)
    ringR = lcR - l * 0.054 - f * 0.005
    RR = 0.034
    for rc, sg in ((ringL, 1), (ringR, -1)):
        ring = [rc + (f * math.cos(a) + n * math.sin(a)) * RR for a in (2 * math.pi * k / 14 for k in range(14))]
        bld.tube(ring, 0.0055, ME, HEAD, sides=6, closed=True, up=l * sg)
    # mouthpiece (jointed snaffle) through the mouth
    bld.cur = "bit"
    bit = resample([ringL - l * 0.004, (ringL + ringR) / 2 + f * 0.012, ringR + l * 0.004], 0.02)
    bld.tube(bit, 0.0075, ME, HEAD, sides=6, up=n)

    # headstall: ring top -> cheek -> behind the ears -> poll -> other side
    bld.cur = "bridle"
    pollb = ear_mid - n * 0.045 - f * 0.01
    behL = earL - n * 0.035 + l * 0.01
    behR = earR - n * 0.035 - l * 0.01
    cheekL = ringL.lerp(behL, 0.45) + l * 0.03
    cheekR = ringR.lerp(behR, 0.45) - l * 0.03
    hs, hn = project_path([ringL - f * RR, cheekL, behL, pollb, behR, cheekR, ringR - f * RR], 0.011)
    hs[0] = ringL - f * RR; hs[-1] = ringR - f * RR
    bld.strap(hs, hn, 0.026, 0.006, LE, HEAD)
    # browband: in front of the ears across the forehead
    bL = earL + n * 0.035 + f * 0.035 + l * 0.01
    bR = earR + n * 0.035 + f * 0.035 - l * 0.01
    bm = ear_mid + n * 0.09 + f * 0.07
    bs, bn = project_path([bL, bm, bR], 0.010)
    bld.strap(bs, bn, 0.024, 0.006, LE, HEAD)
    # noseband: closed loop around the nose
    cn = eye_mid.lerp(mouth, cfg.get("noseband_t", 0.55))
    nb = []
    for k in range(40):
        a = 2 * math.pi * k / 40
        d = (l * math.cos(a) + n * math.sin(a)).normalized()
        p, _ = B.ray(cn + d * 0.5, -d)
        if p is not None:
            nb.append(p + d * 0.010)
    nbn = [(p - cn).normalized() for p in nb]
    bld.strap(nb, nbn, 0.03, 0.006, LE, HEAD, closed=True)
    # throatlatch: from behind the ears down around the throat
    tL = lar.lerp(behL, 0.45) + l * 0.07 - n * 0.02
    tR = lar.lerp(behR, 0.45) - l * 0.07 - n * 0.02
    tB = lar - n * 0.075 - f * 0.02   # a loose strap behind the jaw, hanging below the throat
    ts, tn = project_path([behL, tL, tB, tR, behR], 0.022)
    bld.cur = "throatlatch"
    # rides on the poll and the top of the neck together (a skin-following strap was
    # pushed into the throat when the head flexes in the walk)
    bld.strap(ts, tn, 0.02, 0.005, LE, lambda p: B.weights(p) or HEAD)
    S["bridle"] = {"head_frame": {"lateral": list(l), "face": list(f), "front": list(n)}}

    # ------------------------------------------------------------ reins: bit -> along the neck -> withers
    bld.cur = "reins"
    YJ = SY0 - 0.06
    J = V((0, YJ, B.top(YJ) + 0.022))
    for rc, sg in ((ringL, 1), (ringR, -1)):
        r0 = rc + n * (-RR * 0.9) + f * 0.004
        # control point: a sagging curve down the side of the neck
        ym = r0.y * 0.45 + J.y * 0.55
        tm = B.top(ym)
        c1 = V((sg * 0.17, ym, tm - 0.36))
        pts = bezier(r0, c1, J + V((sg * 0.05, 0, 0)), 36) + [J]
        out = []
        for i, p in enumerate(pts):
            if i > 2:
                p = B.push_out(p, 0.022)
            out.append(p)
        # smooth then re-push
        for _ in range(3):
            out = [out[0]] + [(out[i - 1] + out[i] * 2 + out[i + 1]) / 4 for i in range(1, len(out) - 1)] + [out[-1]]
            out = [out[0], out[1], out[2]] + [B.push_out(p, 0.022 + 0.012 * smoothstep((p.y + 0.90) / 0.2)) for p in out[3:]]
        L = sum((out[i] - out[i - 1]).length for i in range(1, len(out)))
        ws = []
        acc = 0.0
        for i, p in enumerate(out):
            if i:
                acc += (out[i] - out[i - 1]).length
            t = acc / L
            wh = 1 - smoothstep((t - 0.04) / 0.56)
            wb = B.weights(p, NECK_BONES) or {"DEF-neck_01": 1.0}
            w = {g: v * (1 - wh) for g, v in wb.items()}
            if wh > 0:
                w["DEF-head"] = w.get("DEF-head", 0) + wh
            ws.append(clean_weights(w))
        nr = []
        for p in out:
            loc, nrm, fi = B.nearest(p)
            nr.append(nrm)
        bld.strap(out, nr, 0.022, 0.006, LE, ws)
    S["reins_join"] = list(J)

    # ------------------------------------------------------------ mesh object, inverse skinning
    maps = None
    if tex_dir:
        import h_tex
        maps = h_tex.make_maps(bpy, tex_dir)
    mobjs = [make_material(mn, MATS[mn], maps[mn] if maps else None) for mn in mats]
    # the saddle bows (pommel, cantle) go in their own mesh: subdivided (rounded) and joined back
    bow_v = sorted({i for i, pt in enumerate(bld.part) if pt == "bows"})
    me = bpy.data.meshes.new("Tack")
    obj = bpy.data.objects.new("Tack", me)
    bpy.context.scene.collection.objects.link(obj)
    for mo in mobjs:
        me.materials.append(mo)
    add_hinge_bones(arm, STIRRUP_BONES, "Back")
    S["stirrup_bones"] = [n for n, _, _ in STIRRUP_BONES]
    skin = {}
    for b in arm.data.bones:
        P = A @ pb[b.name].matrix @ b.matrix_local.inverted() @ A.inverted()
        skin[b.name] = P
    rest = []
    for p, w in zip(bld.v, bld.w):
        Msum = M(((0, 0, 0, 0),) * 4)
        for g, wt in w.items():
            Msum = Msum + skin[g] * wt
        rest.append(Msum.inverted() @ p)
    bowset = set(bow_v)
    fsel = [k for k, f_ in enumerate(bld.f) if f_[0] in bowset]
    fmain = [k for k, f_ in enumerate(bld.f) if f_[0] not in bowset]

    def fill(mesh, ob, faces):
        used = sorted({vi for k in faces for vi in bld.f[k]})
        remap = {vi: n for n, vi in enumerate(used)}
        mesh.from_pydata([tuple(rest[vi]) for vi in used], [], [tuple(remap[vi] for vi in bld.f[k]) for k in faces])
        mesh.update()
        for n, poly in enumerate(mesh.polygons):
            poly.material_index = bld.fm[faces[n]]
        # UVs: strap / cloth parameters where set, else a box projection (Idle pose, 30 cm tiles)
        uvl = mesh.uv_layers.new(name="UVMap")
        for n, poly in enumerate(mesh.polygons):
            src = [used[li] for li in poly.vertices]
            nrm = (bld.v[src[1]] - bld.v[src[0]]).cross(bld.v[src[2]] - bld.v[src[0]])
            ax = max(range(3), key=lambda a: abs(nrm[a]))
            for li, vi in zip(poly.loop_indices, src):
                uv = bld.uv[vi]
                if uv is None:
                    p = bld.v[vi]
                    a, b = [(1, 2), (0, 2), (0, 1)][ax]
                    uv = (p[a] / 0.30, p[b] / 0.30)
                uvl.data[li].uv = uv
        groups = {}
        for vi in used:
            for g, wt in bld.w[vi].items():
                if g not in groups:
                    groups[g] = ob.vertex_groups.new(name=g)
                groups[g].add([remap[vi]], wt, "REPLACE")
        return used

    main_used = fill(me, obj, fmain)
    bme = bpy.data.meshes.new("TackBows")
    bob = bpy.data.objects.new("TackBows", bme)
    bpy.context.scene.collection.objects.link(bob)
    for mo in mobjs:
        bme.materials.append(mo)
    fill(bme, bob, fsel)
    sub = bob.modifiers.new("Sub", "SUBSURF"); sub.levels = 1; sub.render_levels = 1
    with bpy.context.temp_override(object=bob, active_object=bob):
        bpy.ops.object.modifier_apply(modifier=sub.name)
    nb = len(bob.data.vertices)
    with bpy.context.temp_override(active_object=obj, selected_editable_objects=[obj, bob], object=obj):
        bpy.ops.object.join()
    parts_out = [bld.part[vi] for vi in main_used] + ["bows"] * nb
    obj.parent = arm
    md = obj.modifiers.new("Armature", "ARMATURE"); md.object = arm
    me.shade_smooth()
    try:
        me.set_sharp_from_angle(angle=math.radians(50))
    except Exception:
        pass
    S["tris"] = sum(len(p.vertices) - 2 for p in me.polygons)
    S["bones_used"] = sorted(g.name for g in obj.vertex_groups)
    S["seat_point_idle"] = list(seat_pt)
    global LAST_PARTS
    LAST_PARTS = parts_out
    log("TACK", S["tris"], "tris; bones", S["bones_used"])
    return obj, S
