# templar_gear.py: a Knight Templar's kit (c. 1190-1250) for the K2 knight, made inside
# build_knight2.py (rest pose; Blender frame: the knight faces -Y, Z up, +X is his left).
#   remove_helmet()  the source's late-medieval helmet (BaseMetal, EdgeReins, RimsMetal, Padding,
#                    Screw: all weighted to Head) and its plume go
#   surcoat()        white wool, the red cross on chest and back, sleeveless, split front and back
#                    for riding; fitted to the torso's cross-sections (radial profile + ease),
#                    skinned from the nearest torso vertices above the belt, blending the hips into
#                    the thigh of its own side below (each half of the skirt follows its leg)
#   great_helm()     flat-topped (c. 1220-50), double-walled so that the eye slits read dark, with
#                    the cross-shaped brow and nasal bands; rigid on Head
#   heater_shield()  white field, red cross, curved, on a new "Shield" joint (child of LowerArm.L,
#                    the forearm across its upper half) that the games find it by
# All textures are generated here (numpy); nothing third-party.
import bpy, bmesh, math, os
import numpy as np
from mathutils import Vector as V, Matrix as M
from mathutils.kdtree import KDTree

HELMET_MATS = {"BaseMetal", "EdgeReins", "RimsMetal", "Padding", "Screw", "FeatherRed"}
TORSO_MATS = {"TorsoMetal", "ChainMail", "ChainMail.001", "Ridges", "BeltsBucklesTorso", "Belt", "GorgetMetal",
              "TorsoArmorHanger", "BeltsBucklesSmall", "HingeMetal", "legArmor", "HolsterMetal"}
TORSO_JOINTS = {"Hips", "Abdomen", "Torso", "Chest", "breast.L", "breast.R", "hangerplate.L", "hangerplate.R",
                "pelvis.L", "pelvis.R"}
LEG_JOINTS = {"UpperLeg.L", "UpperLeg.R", "kneeplate.L", "kneeplate.R", "LowerLeg.L", "LowerLeg.R"}
# LOD ratios (LOD1, LOD2) for the gear: simple shapes, kept fuller than the scanned armour
GEAR_LOD = {"Surcoat": (0.5, 0.2), "SurcoatBelt": (0.5, 0.25), "GreatHelm": (0.45, 0.18), "GreatHelmInside": (0.45, 0.18), "HeaterShield": (0.6, 0.3)}

# surcoat fit (metres)
SC_TOP, SC_ARMPIT, SC_BELT, SC_SPLIT, SC_HEM = 1.395, 1.17, 0.93, 0.72, 0.40
SC_CENTER = (0.0, -0.13)        # torso axis (x, y)
SC_NA, SC_DZ = 64, 0.0125       # columns around, row spacing
SC_EASE_TOP, SC_EASE_HEM, SC_FLARE = 0.016, 0.055, 0.10
SC_THICK = 0.005
SC_NA_OUT = 112                 # columns of the finished cloth (the fit is measured on SC_NA)
SC_FOLD = 0.030                 # depth of the modelled folds at the hem
SC_BELT_H = 0.021               # half the height of the leather belt
SC_LEG_W = 0.85                 # thigh weight at the hem
# the back panels hang on two hinge joints (Skirt.L / Skirt.R, children of Hips at the back of the
# waist): the games swing them with the thighs on foot and lift them over the croup in the saddle.
# The rest of the skirt follows the thighs through SkirtFront.L / .R (children of the thighs, pivot at
# the hip, same frame): a game turns them back so the skirt hangs when a thigh is lifted high (the
# stirrup leg while mounting) and over the pommel in the saddle
SC_BACK_DEG = (105.0, 150.0)    # from the front: the back panels blend in over this span
SC_BACK_Z = (0.88, 0.70)        # and down this height
SC_HINGE = (0.085, 0.04, 0.865) # x (each side), y (back of the waist), z
# great helm
GH_BOTTOM, GH_TOP, GH_RX, GH_RY, GH_N = 1.39, 1.705, 0.112, 0.13, 2.6
GH_CY = -0.143                  # head axis y
GH_WALL = 0.004
GH_SLIT = (1.570, 1.588, 9.0, 66.0)  # z0, z1, from / to degrees off the front, each side
# heater shield
SH_W, SH_H, SH_T, SH_BEND = 0.56, 0.72, 0.018, 0.95  # width, height, thickness, radius of the curve


def _dominant(o):
    gi = {vg.index: vg.name for vg in o.vertex_groups}
    out = []
    for v in o.data.vertices:
        out.append(gi[max(v.groups, key=lambda g: g.weight).group] if v.groups else None)
    return out


def remove_helmet(meshes, mat_of):
    """drop the helmet and plume objects; returns the kept meshes"""
    keep = []
    for o in meshes:
        if mat_of(o) in HELMET_MATS:
            bpy.data.objects.remove(o, do_unlink=True)
        else:
            keep.append(o)
    return keep


# ---------------------------------------------------------------- textures (numpy)
def _save(arr, path):
    """arr (h, w, 3) in 0..1, top row first -> PNG"""
    h, w, _ = arr.shape
    im = bpy.data.images.new(os.path.basename(path), w, h, alpha=False)
    rgba = np.ones((h, w, 4), np.float32)
    rgba[..., :3] = np.clip(arr[::-1], 0, 1)
    im.pixels.foreach_set(rgba.ravel())
    im.filepath_raw = path
    im.file_format = "PNG"
    im.save()
    bpy.data.images.remove(im)
    return path


def _noise(h, w, scale, rng, octaves=3):
    """smooth value noise, about `scale` pixels per cell, 0..1"""
    out = np.zeros((h, w), np.float32)
    amp, tot = 1.0, 0.0
    for o in range(octaves):
        s = max(scale / (2 ** o), 1.0)
        gh, gw = int(h / s) + 2, int(w / s) + 2
        g = rng.random((gh, gw)).astype(np.float32)
        yy = np.arange(h) / s
        xx = np.arange(w) / s
        y0 = yy.astype(int); x0 = xx.astype(int)
        fy = (yy - y0)[:, None]; fx = (xx - x0)[None, :]
        fy = fy * fy * (3 - 2 * fy); fx = fx * fx * (3 - 2 * fx)
        a = g[y0][:, x0]; b = g[y0][:, x0 + 1]; c = g[y0 + 1][:, x0]; d = g[y0 + 1][:, x0 + 1]
        out += amp * ((a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy)
        tot += amp; amp *= 0.5
    return out / tot


def _normal_from_height(hgt, strength):
    gy, gx = np.gradient(hgt)
    n = np.dstack([-gx * strength, gy * strength, np.ones_like(hgt)])
    n /= np.linalg.norm(n, axis=2, keepdims=True)
    return n * 0.5 + 0.5


def _cross_pattee(px, py, cx, cy, arm, inner, wrap_w=None):
    """mask of a cross pattee centred (cx, cy): arms reach `arm` from the centre, `inner` wide at the
    centre, flaring to arm * 0.62 at the ends (pixel units; x wraps at wrap_w)"""
    dx = px - cx
    if wrap_w:
        dx = (dx + wrap_w / 2) % wrap_w - wrap_w / 2
    dy = py - cy
    ax, ay = np.abs(dx), np.abs(dy)
    half = lambda r: inner / 2 + (arm * 0.31 - inner / 2) * np.clip(r / arm, 0, 1) ** 1.6
    horiz = (ax <= arm) & (ay <= half(ax))
    vert = (ay <= arm) & (ax <= half(ay))
    return (horiz | vert).astype(np.float32)


def drape(th, z):
    """the hang of the skirt at angle th (0 = front) and height z: 0 in a valley .. 1 on a fold's crest. Used for
    the modelled folds and for the shading in the texture, so the two agree. Whole numbers of folds: it closes"""
    dn = SC_BELT - z
    a = 0.5 + 0.5 * np.cos(9 * th + 1.3 * np.sin(2 * th + 0.7) + 1.1 * np.sin(5.0 * dn))
    b = 0.5 + 0.5 * np.cos(17 * th + 1.7 * np.sin(3 * th + 2.1) - 1.6 * np.sin(4.0 * dn + 1.0))
    return 0.68 * a ** 1.5 + 0.32 * b ** 1.3


def drape_depth(z):
    t = np.clip((SC_BELT - 0.02 - z) / (SC_BELT - 0.02 - SC_HEM), 0, 1)
    return SC_FOLD * (0.22 * np.clip(t * 9, 0, 1) + 0.78 * t ** 0.8)


def tex_belt(out_dir, rng):
    """512 x 64: a worn leather belt, stitched along both edges, an iron buckle at the front (u = 0.5)"""
    h, w = 64, 512
    py, px = np.mgrid[0:h, 0:w].astype(np.float32)
    nz = _noise(h, w, 24, rng)
    fine = _noise(h, w, 3, rng, 2)
    edge = np.minimum(py, h - 1 - py)
    col = np.array([0.23, 0.125, 0.065], np.float32) * (0.75 + 0.4 * nz + 0.25 * (fine - 0.5))[..., None]
    col *= (0.6 + 0.4 * np.clip(edge / 5, 0, 1))[..., None]
    stitch = (np.abs(edge - 9) < 1.3) & ((px % 9) < 6)
    col = np.where(stitch[..., None], np.array([0.46, 0.36, 0.23], np.float32), col)
    bx, by = np.abs(px - w / 2), np.abs(py - h / 2)
    buckle = (bx < 17) & (by < 28) & ~((bx < 11) & (by < 20)) | ((bx < 15) & (by < 2.5))
    col = np.where(buckle[..., None], np.array([0.50, 0.49, 0.47], np.float32) * (0.85 + 0.2 * nz)[..., None], col)
    mr = np.zeros((h, w, 3), np.float32)
    mr[..., 1] = np.where(buckle, 0.38 + 0.1 * nz, 0.58 + 0.16 * nz)
    mr[..., 2] = buckle
    hgt = 1.2 * np.clip(edge / 5, 0, 1) + 0.5 * fine + 1.0 * stitch + 3.0 * buckle
    return (_save(col, os.path.join(out_dir, "belt_base.png")), _save(mr, os.path.join(out_dir, "belt_mr.png")),
            _save(_normal_from_height(hgt, 0.5), os.path.join(out_dir, "belt_n.png")))


def tex_surcoat(out_dir, circ, z0, z1, rng):
    """1024^2: u around (front at u = 0.5), v up from the hem. circ: girth at the chest (m)"""
    n = 1024
    py, px = np.mgrid[0:n, 0:n].astype(np.float32)
    z = z1 - (py / (n - 1)) * (z1 - z0)            # row 0 = top
    wool = np.array([0.86, 0.845, 0.79], np.float32)
    dirt = np.clip((0.75 - z) / 0.35, 0, 1)[..., None]
    nz = _noise(n, n, 90, rng)[..., None]
    fine = _noise(n, n, 6, rng, 2)[..., None]
    base = wool * (0.95 + 0.07 * nz + 0.04 * (fine - 0.5)) * (1 - 0.16 * dirt * (0.6 + 0.8 * nz))
    base = base + dirt * np.array([0.02, 0.012, -0.01], np.float32) * 0.6
    # the crosses: chest (front, u = 0.5) and back (u = 0); 0.30 m tall at the chest girth
    m_per_px_u = circ / n
    m_per_px_v = (z1 - z0) / n
    cyc = (z1 - 1.20) / m_per_px_v
    arm = 0.15 / m_per_px_v
    sx = m_per_px_v / m_per_px_u                    # horizontal pixels per vertical pixel unit
    mask = np.zeros((n, n), np.float32)
    for cu in (0.5 * n, 0.0):
        mask = np.maximum(mask, _cross_pattee(px / sx, py, cu / sx, cyc, arm, 0.05 / m_per_px_v, wrap_w=n / sx))
    red = np.array([0.60, 0.06, 0.05], np.float32) * (0.93 + 0.1 * nz)
    base = base * (1 - mask[..., None]) + red * mask[..., None]
    # the crosses are sewn on: a stitched edge that stands a little proud
    rim = np.clip(np.abs(np.gradient(mask)[0]) + np.abs(np.gradient(mask)[1]), 0, 1)
    base = base * (1 - 0.35 * rim[..., None])
    th = 2 * np.pi * (px / n - 0.5)
    # shade in the valleys of the modelled folds, and the gathers where the belt cinches the cloth
    skirt = np.clip((SC_BELT - z) / 0.08, 0, 1)
    fold = drape(th, z)
    wob = _noise(n, n, 120, rng)
    gather = 0.5 + 0.5 * np.cos(46 * th + 7 * wob)
    near = np.exp(-((z - SC_BELT) / np.where(z > SC_BELT, 0.075, 0.12)) ** 2)
    # slack cloth above the belt: slanting creases that die out toward the chest
    crease = 0.5 + 0.5 * np.cos(11 * th + 40 * (z - SC_BELT) * np.sign(np.sin(th)) + 6 * wob)
    slack = np.clip(1 - np.abs(z - 1.03) / 0.13, 0, 1)
    shade = 1 - 0.30 * skirt * (1 - fold) ** 1.5 - 0.16 * near * (1 - gather) - 0.07 * slack * (1 - crease)
    hem = np.exp(-((z - (z0 + 0.022)) / 0.0035) ** 2)
    base = base * (shade * (1 - 0.18 * hem))[..., None]
    # wool twill, small wrinkles, then the relief
    twill = np.sin(2 * np.pi * (px + py) / 5.0) * (0.6 + 0.8 * fine[..., 0])
    small = _noise(n, n, 34, rng)
    hgt = 5.0 * near * gather + 3.2 * slack * crease + 3.0 * small + 0.16 * twill + 1.2 * mask - 1.0 * hem + 3.0 * skirt * fold
    nrm = _normal_from_height(hgt, 0.75)
    mr = np.zeros((n, n, 3), np.float32)
    mr[..., 1] = 0.88 + 0.06 * (nz[..., 0] - 0.5) - 0.04 * mask   # wool rough; the dyed cross a touch smoother
    return (_save(base, os.path.join(out_dir, "surcoat_base.png")), _save(mr, os.path.join(out_dir, "surcoat_mr.png")),
            _save(nrm, os.path.join(out_dir, "surcoat_n.png")))


def tex_helm(out_dir, rng):
    n = 512
    nz = _noise(n, n, 60, rng)
    fine = _noise(n, n, 5, rng, 2)
    base = np.dstack([0.60 + 0.05 * nz, 0.60 + 0.05 * nz, 0.61 + 0.05 * nz]) * (0.97 + 0.06 * fine[..., None])
    # hammer dents: scattered shallow pits
    hgt = np.zeros((n, n), np.float32)
    py, px = np.mgrid[0:n, 0:n].astype(np.float32)
    for _ in range(260):
        cx, cy, r = rng.random() * n, rng.random() * n, 4 + rng.random() * 9
        d2 = ((px - cx + n / 2) % n - n / 2) ** 2 + (py - cy) ** 2
        hgt -= np.exp(-d2 / (r * r))
    nrm = _normal_from_height(hgt, 0.5)
    mr = np.zeros((n, n, 3), np.float32)
    mr[..., 1] = 0.36 + 0.10 * nz + 0.05 * fine
    mr[..., 2] = 1.0
    inside = np.ones((64, 64, 3), np.float32) * np.array([0.05, 0.04, 0.035], np.float32)
    inside_mr = np.zeros((64, 64, 3), np.float32); inside_mr[..., 1] = 0.9
    return (_save(base, os.path.join(out_dir, "helm_base.png")), _save(mr, os.path.join(out_dir, "helm_mr.png")),
            _save(nrm, os.path.join(out_dir, "helm_n.png")), _save(inside, os.path.join(out_dir, "helm_in_base.png")),
            _save(inside_mr, os.path.join(out_dir, "helm_in_mr.png")))


def tex_shield(out_dir, rng):
    """1024 x 512: left half the painted face (u 0..0.5 over the shield's width), right half the
    leather-faced back and the wooden rim"""
    h, w = 512, 1024
    py, px = np.mgrid[0:h, 0:w].astype(np.float32)
    nz = _noise(h, w, 50, rng)
    fine = _noise(h, w, 4, rng, 2)
    face = px < w / 2
    fx = px / (w / 2)                        # 0..1 across the face
    fy = py / h                              # 0 top .. 1 point
    paint = np.array([0.85, 0.83, 0.77], np.float32)
    red = np.array([0.58, 0.06, 0.05], np.float32)
    cross = ((np.abs(fx - 0.5) < 0.085) & (fy > 0.03) & (fy < 0.97)) | ((np.abs(fy - 0.36) < 0.075) & (fx > 0.03) & (fx < 0.97))
    col = np.where(cross[..., None], red, paint) * (0.95 + 0.06 * nz[..., None] + 0.04 * (fine[..., None] - 0.5))
    # wear: paint rubbed through to the wood toward the edges
    wear = np.clip((np.maximum(np.abs(fx - 0.5) * 2, fy * 0.9) - 0.82) * 6 + (nz - 0.5) * 1.5, 0, 1)
    wood = np.array([0.42, 0.30, 0.18], np.float32) * (0.9 + 0.2 * nz[..., None])
    col = col * (1 - wear[..., None] * 0.8) + wood * wear[..., None] * 0.8
    leather = np.array([0.30, 0.19, 0.11], np.float32) * (0.85 + 0.25 * nz[..., None] + 0.08 * (fine[..., None] - 0.5))
    base = np.where(face[..., None], col, leather)
    mr = np.zeros((h, w, 3), np.float32)
    mr[..., 1] = np.where(face, 0.58 + 0.12 * wear + 0.06 * nz, 0.72 + 0.1 * nz)
    nrm = _normal_from_height(fine * 1.0 + nz * 2.0, 0.4)
    return (_save(base, os.path.join(out_dir, "shield_base.png")), _save(mr, os.path.join(out_dir, "shield_mr.png")),
            _save(nrm, os.path.join(out_dir, "shield_n.png")))


# ---------------------------------------------------------------- helpers
def _mesh_obj(name, verts, faces, uvs, mat, arm):
    """faces: lists of vertex indices; uvs: per face a list of (u, v) per corner"""
    me = bpy.data.meshes.new(name)
    me.from_pydata([tuple(v) for v in verts], [], [tuple(f) for f in faces])
    me.update()
    uvl = me.uv_layers.new(name="UVMap")
    k = 0
    for p, fuv in zip(me.polygons, uvs):
        for li, uv in zip(p.loop_indices, fuv):
            uvl.data[li].uv = uv
    me.materials.append(mat)
    for p in me.polygons:
        p.use_smooth = True
    o = bpy.data.objects.new(name, me)
    bpy.context.scene.collection.objects.link(o)
    o.parent = arm
    return o


def _orient(o, want):
    """flip faces whose normal points against want(face centre, material index) (a direction)"""
    bm = bmesh.new()
    bm.from_mesh(o.data)
    bm.faces.ensure_lookup_table()
    for f in bm.faces:
        d = want(f.calc_center_median(), f.material_index)
        if d is not None and f.normal.dot(d) < 0:
            f.normal_flip()
    bm.to_mesh(o.data)
    bm.free()
    o.data.update()


def _skin(o, arm, weights):
    """weights: per vertex dict joint -> w"""
    groups = {}
    for i, wd in enumerate(weights):
        for j, w in wd.items():
            if w <= 1e-4:
                continue
            g = groups.get(j) or o.vertex_groups.new(name=j)
            groups[j] = g
            g.add([i], w, "REPLACE")
    md = o.modifiers.new("Armature", "ARMATURE")
    md.object = arm


def _material(name, base, mr, nrm, load, canon, double=False):
    mat = bpy.data.materials.new(name)
    canon(mat, load(base, False), load(mr, True), load(nrm, True) if nrm else None)
    mat.use_backface_culling = not double
    return mat


def add_bone(arm, name, head, tail, parent, roll_axis=None):
    vl = bpy.context.view_layer
    prev = vl.objects.active
    vl.objects.active = arm
    bpy.ops.object.mode_set(mode="EDIT")
    eb = arm.data.edit_bones.new(name)
    inv = arm.matrix_world.inverted()
    eb.head = inv @ head
    eb.tail = inv @ tail
    if roll_axis is not None:
        eb.align_roll(inv.to_3x3() @ roll_axis)
    eb.parent = arm.data.edit_bones[parent]
    eb.use_deform = True
    bpy.ops.object.mode_set(mode="OBJECT")
    vl.objects.active = prev
    vl.update()


def copy_bone(arm, name, like):
    """a new deform bone on top of `like` (same head, tail and roll), its child"""
    vl = bpy.context.view_layer
    prev = vl.objects.active
    vl.objects.active = arm
    bpy.ops.object.mode_set(mode="EDIT")
    src = arm.data.edit_bones[like]
    eb = arm.data.edit_bones.new(name)
    eb.head, eb.tail, eb.roll = src.head.copy(), src.tail.copy(), src.roll
    eb.parent = src
    eb.use_deform = True
    bpy.ops.object.mode_set(mode="OBJECT")
    vl.objects.active = prev
    vl.update()


# ---------------------------------------------------------------- surcoat
def _theta_dir(th):
    # theta 0 = front (-Y), increasing toward the knight's left (+X)
    return math.sin(th), -math.cos(th)


def body_profile(meshes, mat_of):
    """radial profile r[row, col] of the torso (and the thighs below the belt) around SC_CENTER"""
    pts, legs = [], []
    for o in meshes:
        if mat_of(o) not in TORSO_MATS:
            continue
        dom = _dominant(o)
        mw = o.matrix_world
        for v, j in zip(o.data.vertices, dom):
            if j in TORSO_JOINTS:
                pts.append(mw @ v.co)
            elif j in LEG_JOINTS:
                legs.append(mw @ v.co)
    P = np.array([tuple(p) for p in pts + legs], np.float32)
    is_leg = np.zeros(len(P), bool); is_leg[len(pts):] = True
    cx, cy = SC_CENTER
    dx, dy = P[:, 0] - cx, P[:, 1] - cy
    ang = np.arctan2(dx, -dy) % (2 * np.pi)
    rad = np.hypot(dx, dy)
    rows = int(round((SC_TOP - SC_HEM) / SC_DZ)) + 1
    zs = SC_TOP - np.arange(rows) * SC_DZ
    r = np.zeros((rows, SC_NA), np.float32)
    col = (ang / (2 * np.pi) * SC_NA).astype(int) % SC_NA
    for i, z in enumerate(zs):
        sel = np.abs(P[:, 2] - z) < 0.035
        if z > SC_BELT:
            sel &= ~is_leg                     # the thighs only shape the skirt
        for c in range(SC_NA):
            s = sel & ((col == c) | (col == (c + 1) % SC_NA) | (col == (c - 1) % SC_NA))
            r[i, c] = rad[s].max() if s.any() else 0
        # empty bins: neighbours
        for _ in range(SC_NA):
            e = r[i] == 0
            if not e.any():
                break
            r[i, e] = np.maximum(np.roll(r[i], 1), np.roll(r[i], -1))[e]
    # smooth around and down
    for _ in range(2):
        r = (np.roll(r, 1, 1) + 2 * r + np.roll(r, -1, 1)) / 4
    r[1:-1] = np.maximum(r[1:-1], (r[:-2] + 2 * r[1:-1] + r[2:]) / 4)
    # the skirt hangs: below the belt never narrower than the row above, then flares
    for i in range(1, rows):
        if zs[i] < SC_BELT:
            r[i] = np.maximum(r[i], r[i - 1])
    ease = np.where(zs > SC_BELT, SC_EASE_TOP,
                    SC_EASE_TOP + (SC_EASE_HEM - SC_EASE_TOP) * np.clip((SC_BELT - zs) / (SC_BELT - SC_HEM), 0, 1))
    flare = np.clip(SC_BELT - zs, 0, None) * SC_FLARE
    return zs, r + (ease + flare)[:, None]


def surcoat(arm, meshes, mat_of, mat, mat_belt, stats):
    zs, r = body_profile(meshes, mat_of)
    # finer columns for the folds, which only ever push the cloth outward from the fit
    ti = np.arange(SC_NA_OUT) * SC_NA / SC_NA_OUT
    i0 = ti.astype(int); fr = (ti - i0)[None, :]
    r = r[:, i0] * (1 - fr) + r[:, (i0 + 1) % SC_NA] * fr
    tg, zg = np.meshgrid(2 * np.pi * np.arange(SC_NA_OUT) / SC_NA_OUT, zs)
    r = r + drape(tg, zg) * drape_depth(zg)
    rows, na = r.shape
    cx, cy = SC_CENTER
    half = na // 2
    verts, vid = [], {}
    # two halves: left (columns 0..half, theta 0..pi) and right (half..na); welded above the split
    def get(hf, c, i):
        cc = c if hf == 0 else half + c          # column on the full circle (na == 0)
        welded = zs[i] > SC_SPLIT
        key = (cc % na, i) if welded else (hf, c, i)
        if key not in vid:
            th = 2 * np.pi * cc / na
            s, cth = _theta_dir(th)
            rr = r[i, cc % na]
            vid[key] = len(verts)
            verts.append(V((cx + s * rr, cy + cth * rr, zs[i])))
        return vid[key]
    faces, uvs = [], []
    for hf in (0, 1):
        for c in range(half):
            cc0 = c + hf * half
            th_mid = 2 * np.pi * (cc0 + 0.5) / na
            for i in range(rows - 1):
                if zs[i + 1] >= SC_ARMPIT - 1e-6 and abs(math.sin(th_mid)) > 0.80:
                    continue                    # armhole
                a, b = get(hf, c, i), get(hf, c + 1, i)
                d, e = get(hf, c, i + 1), get(hf, c + 1, i + 1)
                faces.append((a, d, e, b))      # outward
                u0 = ((cc0 / na) + 0.5) % 1.0
                u1 = u0 + 1.0 / na
                v0 = (zs[i] - SC_HEM) / (SC_TOP - SC_HEM); v1 = (zs[i + 1] - SC_HEM) / (SC_TOP - SC_HEM)
                uvs.append([(u0, v0), (u0, v1), (u1, v1), (u1, v0)])
    o = _mesh_obj("Surcoat", verts, faces, uvs, mat, arm)
    # weights: nearest torso vertices above the belt; below, hips blending into the thigh of the half
    src_p, src_w = [], []
    for so in meshes:
        if mat_of(so) not in TORSO_MATS:
            continue
        gi = {vg.index: vg.name for vg in so.vertex_groups}
        for v in so.data.vertices:
            wd = {gi[g.group]: g.weight for g in v.groups if gi[g.group] in TORSO_JOINTS | {"Neck"}}
            t = sum(wd.values())
            if t > 0.8:
                src_p.append(so.matrix_world @ v.co)
                src_w.append({k: x / t for k, x in wd.items()})
    kd = KDTree(len(src_p))
    for i, p in enumerate(src_p):
        kd.insert(p, i)
    kd.balance()
    weights = []
    side_of = {}                              # 0 left, 1 right, 2 on a welded seam (both)
    for key, idx in vid.items():
        if len(key) == 3:
            side_of[idx] = key[0]
        else:
            side_of[idx] = 2 if key[0] % half == 0 else (0 if key[0] < half else 1)
    for idx, p in enumerate(verts):
        q = V((p.x, p.y, max(p.z, SC_BELT)))
        acc = {}
        near = kd.find_n(q, 8)
        tw = 0
        for co, si, dist in near:
            w = 1 / (dist + 0.01)
            tw += w
            for k, x in src_w[si].items():
                acc[k] = acc.get(k, 0) + x * w
        acc = {k: x / tw for k, x in acc.items()}
        s = min(max((0.88 - p.z) / (0.88 - 0.55), 0.0), 1.0)
        s = s * s * (3 - 2 * s) * SC_LEG_W
        sd = side_of[idx]
        if s > 0:
            acc = {k: x * (1 - s) for k, x in acc.items()}
            # the thigh share goes to SkirtFront.L / .R (children of the thighs, pivot at the hip): left
            # alone they move exactly as the thighs; a game can turn them back against the thigh's lift
            for leg, share in (("SkirtFront.L", 1.0 if sd == 0 else (0.5 if sd == 2 else 0)), ("SkirtFront.R", 1.0 if sd == 1 else (0.5 if sd == 2 else 0))):
                if share > 0:
                    acc[leg] = acc.get(leg, 0) + s * share
        # the back panels: onto the skirt hinges
        th = math.degrees(math.atan2(p.x - cx, -(p.y - cy))) % 360
        off = min(th, 360 - th)
        bk = min(max((off - SC_BACK_DEG[0]) / (SC_BACK_DEG[1] - SC_BACK_DEG[0]), 0.0), 1.0)
        bz = min(max((SC_BACK_Z[0] - p.z) / (SC_BACK_Z[0] - SC_BACK_Z[1]), 0.0), 1.0)
        b = (bk * bk * (3 - 2 * bk)) * (bz * bz * (3 - 2 * bz))
        if b > 0:
            acc = {k: x * (1 - b) for k, x in acc.items()}
            if sd == 2:
                acc["Skirt.L"] = acc.get("Skirt.L", 0) + b * 0.5
                acc["Skirt.R"] = acc.get("Skirt.R", 0) + b * 0.5
            else:
                hinge = "Skirt.L" if sd == 0 else "Skirt.R"
                acc[hinge] = acc.get(hinge, 0) + b
        weights.append(acc)
    hx, hy, hz = SC_HINGE
    for name, sx in (("Skirt.L", 1), ("Skirt.R", -1)):
        add_bone(arm, name, V((sx * hx, hy, hz)), V((sx * hx, hy + 0.02, SC_HEM)), "Hips", roll_axis=V((sx, 0, 0)))
    for sd in ("L", "R"):
        copy_bone(arm, "SkirtFront." + sd, "UpperLeg." + sd)
    # a little body to the cloth
    sol = o.modifiers.new("Solidify", "SOLIDIFY")
    sol.thickness = SC_THICK
    sol.offset = -1.0
    sol.use_rim = True
    _skin(o, arm, weights)
    vl = bpy.context.view_layer
    vl.objects.active = o
    o.modifiers.move(o.modifiers.find("Solidify"), 0)
    bpy.ops.object.modifier_apply(modifier="Solidify")
    stats["surcoat"] = {"verts": len(o.data.vertices), "tris": sum(len(p.vertices) - 2 for p in o.data.polygons),
                        "chest_girth_m": float(np.sum(r[int((SC_TOP - 1.20) / SC_DZ)]) * 2 * np.pi / na)}
    # the belt over it: a band outside the cloth's widest ring there, moving with the cloth under it
    ks = [k for k in range(rows) if abs(zs[k] - SC_BELT) < SC_BELT_H + SC_DZ]
    rb = r[ks].max(0)
    for _ in range(3):
        rb = np.maximum(rb, (np.roll(rb, 1) + rb + np.roll(rb, -1)) / 3)
    sect = [(-0.004, 1.0), (0.005, 0.86), (0.0065, 0.0), (0.005, -0.86), (-0.004, -1.0)]
    bv, bf, bu = [], [], []
    for c in range(na):
        sn, cs = _theta_dir(2 * np.pi * c / na)
        for off, k in sect:
            bv.append(V((cx + sn * (rb[c] + off), cy + cs * (rb[c] + off), SC_BELT + k * SC_BELT_H)))
    m = len(sect)
    for c in range(na):
        d = (c + 1) % na
        u0 = (c / na + 0.5) % 1.0
        for k in range(m - 1):
            v0, v1 = 0.5 + sect[k][1] * 0.5, 0.5 + sect[k + 1][1] * 0.5
            bf.append((c * m + k, c * m + k + 1, d * m + k + 1, d * m + k))
            bu.append([(u0, v0), (u0, v1), (u0 + 1.0 / na, v1), (u0 + 1.0 / na, v0)])
    belt = _mesh_obj("SurcoatBelt", bv, bf, bu, mat_belt, arm)
    kv = KDTree(len(verts))
    for i, q in enumerate(verts):
        kv.insert(q, i)
    kv.balance()
    _skin(belt, arm, [weights[kv.find(q)[1]] for q in bv])
    stats["belt"] = {"verts": len(bv), "tris": 2 * len(bf)}
    return o, belt


# ---------------------------------------------------------------- great helm
def great_helm(arm, mat, mat_in, stats):
    na = 72
    zrows = [GH_BOTTOM, 1.42, 1.47, 1.52, 1.555, GH_SLIT[0], GH_SLIT[1], 1.60, 1.625, 1.65, 1.68, GH_TOP]
    def ring(z, inset):
        # superellipse cross-section; the face slightly pointed (a ridge down the front)
        out = []
        taper = 1.0 - 0.06 * max(0.0, (z - 1.62) / (GH_TOP - 1.62))   # the crown narrows a little
        for k in range(na + 1):
            th = 2 * math.pi * k / na
            s, c = math.sin(th), -math.cos(th)
            e = 2 / GH_N
            x = math.copysign(abs(s) ** e, s) * (GH_RX - inset) * taper
            y = math.copysign(abs(c) ** e, c) * (GH_RY - inset) * taper
            if c < 0:
                y -= 0.012 * max(0.0, math.cos(th)) ** 8   # the ridge
            out.append(V((x, GH_CY + y, z)))
        return out
    def slit(k, i):
        z0, z1 = zrows[i], zrows[i + 1]
        if not (abs(z0 - GH_SLIT[0]) < 1e-6 and abs(z1 - GH_SLIT[1]) < 1e-6):
            return False
        deg = math.degrees(2 * math.pi * (k + 0.5) / na)
        off = min(deg, 360 - deg)
        return GH_SLIT[2] < off < GH_SLIT[3]
    verts, faces, uvs, mats = [], [], [], []
    def shell(inset, flip):
        base = len(verts)
        for z in zrows:
            verts.extend(ring(z, inset))
        w = na + 1
        for i in range(len(zrows) - 1):
            for k in range(na):
                if slit(k, i):
                    continue
                a, b = base + i * w + k, base + i * w + k + 1
                d, e = base + (i + 1) * w + k, base + (i + 1) * w + k + 1
                f = (a, b, e, d) if flip else (a, d, e, b)
                faces.append(f)
                v0, v1 = (zrows[i] - GH_BOTTOM) / (GH_TOP - GH_BOTTOM), (zrows[i + 1] - GH_BOTTOM) / (GH_TOP - GH_BOTTOM)
                u0, u1 = k / na, (k + 1) / na
                q = [(u0, v0), (u1, v0), (u1, v1), (u0, v1)] if flip else [(u0, v0), (u0, v1), (u1, v1), (u1, v0)]
                uvs.append(q)
                mats.append(1 if flip else 0)
        # the top plate (domed a touch)
        top = base + (len(zrows) - 1) * w
        ctr = len(verts)
        verts.append(V((0, GH_CY, GH_TOP + 0.012 - inset)))
        for k in range(na):
            a, b = top + k, top + k + 1
            faces.append((ctr, b, a) if flip else (ctr, a, b))
            uvs.append([(0.5, 1.0), (0.5 + 0.5 * math.sin(2 * math.pi * k / na), 0.9), (0.5, 0.9)])
            mats.append(1 if flip else 0)
    shell(0.0, False)
    shell(GH_WALL, True)
    # the rim at the bottom edge (outer to inner)
    w = na + 1
    inner0 = len(zrows) * w + 1
    for k in range(na):
        a, b = k, k + 1
        c, d = inner0 + k, inner0 + k + 1
        faces.append((a, b, d, c)); uvs.append([(0, 0), (0.01, 0), (0.01, 0.01), (0, 0.01)]); mats.append(0)
    # brow band and nasal band: raised strips (the cross on the face)
    def strip(pts_fn, n, width_fn):
        base = len(verts)
        for t in range(n + 1):
            p, nrm, side = pts_fn(t / n)
            hw = width_fn(t / n)
            for sgn in (-1, 1):
                verts.append(p + side * hw * sgn + nrm * 0.0035)
                verts.append(p + side * hw * sgn - nrm * 0.0005)
        for t in range(n):
            q = base + t * 4
            o0, i0, o1, i1 = q, q + 1, q + 2, q + 3
            p0, j0, p1, j1 = q + 4, q + 5, q + 6, q + 7
            for f in ((o0, p0, p1, o1), (i0, j0, p0, o0), (o1, p1, j1, i1)):
                faces.append(f); uvs.append([(0.2, 0.2), (0.21, 0.2), (0.21, 0.21), (0.2, 0.21)]); mats.append(0)
    def helm_point(th, z):
        r = ring(z, 0.0)
        k = (th / (2 * math.pi) * na) % na
        k0 = int(k); f = k - k0
        p = r[k0] * (1 - f) + r[k0 + 1] * f
        q = (r[k0 + 1] - r[k0]).normalized()
        nrm = V((p.x, p.y - GH_CY, 0)).normalized()
        return p, nrm, q
    zb = 0.5 * (1.60 + 1.625)
    strip(lambda t: (helm_point(math.radians(-80 + 160 * t) % (2 * math.pi), zb)[0], helm_point(math.radians(-80 + 160 * t) % (2 * math.pi), zb)[1], V((0, 0, 1))), 32, lambda t: 0.012)
    def nasal(t):
        z = GH_BOTTOM + 0.02 + (GH_TOP - GH_BOTTOM - 0.03) * t
        p, nrm, _ = helm_point(0.0, z)
        return p, nrm, V((1, 0, 0))
    strip(nasal, 16, lambda t: 0.016)
    me_faces = faces
    o = _mesh_obj("GreatHelm", verts, me_faces, uvs, mat, arm)
    o.data.materials.append(mat_in)
    for p, mi in zip(o.data.polygons, mats):
        p.material_index = mi
    def want(c, mi):
        if c.z >= GH_TOP - 1e-4:
            d = V((0, 0, 1))
        elif c.z <= GH_BOTTOM + 1e-4:
            d = V((0, 0, -1))
        else:
            d = V((c.x, c.y - GH_CY, 0)).normalized()
        return d if mi == 0 else -d
    _orient(o, want)
    _skin(o, arm, [{"Head": 1.0}] * len(verts))
    stats["great_helm"] = {"verts": len(verts), "tris": sum(len(p.vertices) - 2 for p in o.data.polygons)}
    return o


# ---------------------------------------------------------------- heater shield
def heater_outline(n_side=18):
    """2D outline (x across, y up, about the shield's centre of area), counter-clockwise"""
    hw, top, bot = SH_W / 2, SH_H * 0.42, -SH_H * 0.58
    pts = [(-hw, top), (hw, top)]
    # right side: straight a little, then an arc to the point
    y_s = top - 0.10
    pts.append((hw, y_s))
    # arc from (hw, y_s) to (0, bot) with its centre on the line y = y_s: (c, y_s) equidistant from both ends: (hw - c)^2 = c^2 + (y_s - bot)^2
    c = (hw * hw - (y_s - bot) ** 2) / (2 * hw)
    R = hw - c
    a0 = 0.0
    a1 = math.atan2(bot - y_s, -c)
    for i in range(1, n_side + 1):
        a = a0 + (a1 - a0) * i / n_side
        pts.append((c + R * math.cos(a), y_s + R * math.sin(a)))
    left = [(-x, y) for x, y in reversed(pts[2:-1])]
    pts = pts + left
    return pts[::-1]                         # counter-clockwise (front face toward +z)


def heater_shield(arm, mat, stats):
    """the shield on a new Shield joint, the forearm across its upper half (rest pose)"""
    pb = arm.data.bones
    el = arm.matrix_world @ pb["LowerArm.L"].head_local
    wr = arm.matrix_world @ pb["Wrist.L"].head_local
    f = (wr - el).normalized()
    out = V((1, 0, 0)) - f * f.x
    out.normalize()
    up = f.cross(out).normalized()
    if up.z < 0:
        up = -up
    right = up.cross(out).normalized()      # across the shield
    mid = el + (wr - el) * 0.5
    centre = mid + out * 0.085 - up * 0.13
    outline = heater_outline()
    K = 6
    verts, faces, uvs = [], [], []
    def place(x, y, z):
        bend = -(x * x) / (2 * SH_BEND)     # curved round the arm
        return centre + right * x + up * y + out * (z + bend)
    n = len(outline)
    rings = {}
    for side, z in (("front", SH_T / 2), ("back", -SH_T / 2)):
        base = len(verts)
        verts.append(place(0, 0, z))
        for k in range(1, K + 1):
            s = k / K
            for (x, y) in outline:
                verts.append(place(x * s, y * s, z))
        rings[side] = base
        for k in range(K):
            r0 = base + 1 + (k - 1) * n if k > 0 else None
            r1 = base + 1 + k * n
            for i in range(n):
                j = (i + 1) % n
                def uv(pt_idx):
                    p = verts[pt_idx] - centre
                    x, y = p.dot(right), p.dot(up)
                    u = 0.5 * (x / SH_W + 0.5)
                    v = 1 - (SH_H * 0.42 - y) / SH_H
                    return (u, v) if side == "front" else (0.5 + 0.5 * (0.5 - x / SH_W), v)
                if k == 0:
                    tri = (base, r1 + i, r1 + j)
                    if side == "back":
                        tri = (base, r1 + j, r1 + i)
                    faces.append(tri); uvs.append([uv(t) for t in tri])
                else:
                    q = (r0 + i, r1 + i, r1 + j, r0 + j)
                    if side == "back":
                        q = (r0 + i, r0 + j, r1 + j, r1 + i)
                    faces.append(q); uvs.append([uv(t) for t in q])
    # rim
    fr = rings["front"] + 1 + (K - 1) * n
    bk = rings["back"] + 1 + (K - 1) * n
    for i in range(n):
        j = (i + 1) % n
        faces.append((fr + i, bk + i, bk + j, fr + j))
        uvs.append([(0.9, 0.1), (0.91, 0.1), (0.91, 0.11), (0.9, 0.11)])
    o = _mesh_obj("HeaterShield", verts, faces, uvs, mat, arm)
    # the joint: at the shield's centre, along its up axis, rolled to face out
    add_bone(arm, "Shield", centre, centre + up * 0.2, "LowerArm.L", roll_axis=out)
    _skin(o, arm, [{"Shield": 1.0}] * len(verts))
    stats["shield"] = {"verts": len(verts), "tris": sum(len(p.vertices) - 2 for p in o.data.polygons),
                       "centre": [round(c, 3) for c in centre], "up": [round(c, 3) for c in up], "out": [round(c, 3) for c in out]}
    return o


def build(arm, meshes, mat_of, tex_dir, magick, canon, load, stats):
    """the whole kit on the rest pose: returns (kept meshes, new gear objects, {object name: material name})"""
    os.makedirs(tex_dir, exist_ok=True)
    rng = np.random.default_rng(1191)               # fixed: the textures are the same every build
    meshes = remove_helmet(meshes, mat_of)
    def jpg(png, q):
        out = png[:-4] + ".jpg"
        magick(png, "-strip", "-quality", str(q), out)
        return out
    gear_stats = {}
    sb, smr, sn = tex_surcoat(tex_dir, 1.16, SC_HEM, SC_TOP, rng)
    hb, hmr, hn, hib, himr = tex_helm(tex_dir, rng)
    shb, shmr, shn = tex_shield(tex_dir, rng)
    m_sc = _material("Surcoat", jpg(sb, 85), jpg(smr, 80), jpg(sn, 88), load, canon)
    bb, bmr, bn = tex_belt(tex_dir, np.random.default_rng(1192))
    m_bt = _material("SurcoatBelt", jpg(bb, 88), jpg(bmr, 85), jpg(bn, 88), load, canon)
    m_h = _material("GreatHelm", jpg(hb, 85), jpg(hmr, 80), jpg(hn, 88), load, canon)
    m_hi = _material("GreatHelmInside", jpg(hib, 85), jpg(himr, 80), None, load, canon)
    m_sh = _material("HeaterShield", jpg(shb, 85), jpg(shmr, 80), jpg(shn, 88), load, canon)
    gear = [*surcoat(arm, meshes, mat_of, m_sc, m_bt, gear_stats), great_helm(arm, m_h, m_hi, gear_stats), heater_shield(arm, m_sh, gear_stats)]
    stats["templar_gear"] = gear_stats
    return meshes, gear, {g.name: g.data.materials[0].name for g in gear}


# ---------------------------------------------------------------- the shield carried
# Clips whose left hand is free carry the shield: elbow bent, forearm forward, the face turned
# toward the front-left (the source clips let the arm hang, which would swing the shield flat).
# Ride, Mount, Dismount and the get-ups keep their own left arm (the reins, the saddle, the ground).
CARRY_CLIPS = ("Idle", "Idle_Neutral", "Idle_Sword", "Walk", "Run", "Run_Back", "Run_Left", "Run_Right",
               "Turn_Left", "Turn_Right", "Sword_Slash", "Sword_Slash_2", "Block", "HitRecieve", "HitRecieve_2",
               "Kick_Left", "Kick_Right", "Punch_Right")
CARRY_UPPER_FWD, CARRY_UPPER_IN = 14.0, 8.0          # degrees: the elbow forward, toward the body
CARRY_FORE = (0.12, -1.0, 0.06)                     # forearm direction (rest frame)
CARRY_FACE = (0.72, -0.68, 0.1)                     # the shield's face
CARRY_KEEP = 0.3                                    # share of the clip's own arm motion kept


def _rot_about(pb, pivot, R):
    pb.matrix = M.Translation(pivot) @ R.to_4x4() @ M.Translation(-pivot) @ pb.matrix
    bpy.context.view_layer.update()


def carry_pose(arm):
    """local rotations (rotation_quaternion) of UpperArm.L / LowerArm.L for the carry, from the rest"""
    for pb in arm.pose.bones:
        pb.matrix_basis = M.Identity(4)
    bpy.context.view_layer.update()
    up, lo, sh = arm.pose.bones["UpperArm.L"], arm.pose.bones["LowerArm.L"], arm.pose.bones["Shield"]
    _rot_about(up, up.head.copy(), M.Rotation(math.radians(CARRY_UPPER_IN), 3, "Y"))
    _rot_about(up, up.head.copy(), M.Rotation(math.radians(-CARRY_UPPER_FWD), 3, "X"))
    el = lo.head.copy()
    f = (arm.pose.bones["Wrist.L"].head - el).normalized()
    want = V(CARRY_FORE).normalized()
    _rot_about(lo, el, f.rotation_difference(want).to_matrix())
    # turn the forearm about itself until the shield faces CARRY_FACE
    face = sh.matrix.to_3x3() @ V((0, 0, 1))
    tgt = V(CARRY_FACE)
    a = (face - want * face.dot(want)).normalized()
    b = (tgt - want * tgt.dot(want)).normalized()
    ang = math.atan2(a.cross(b).dot(want), a.dot(b))
    _rot_about(lo, el, M.Rotation(ang, 3, want))
    out = {}
    for pb in (up, lo):
        pb.rotation_mode = "QUATERNION"
        out[pb.name] = pb.matrix_basis.to_quaternion()
    for pb in arm.pose.bones:
        pb.matrix_basis = M.Identity(4)
    bpy.context.view_layer.update()
    return out


def bake_carry(arm, actions, fcurves_of, stats):
    carry = carry_pose(arm)
    done = []
    for an in CARRY_CLIPS:
        act = actions.get(an)
        if act is None:
            continue
        fcs = {}
        for fc in fcurves_of(act):
            for bn in carry:
                if fc.data_path == f'pose.bones["{bn}"].rotation_quaternion':
                    fcs[(bn, fc.array_index)] = fc
        for bn, qc in carry.items():
            ch = [fcs.get((bn, i)) for i in range(4)]
            if any(c is None for c in ch):
                continue
            n = len(ch[0].keyframe_points)
            qs = [V([ch[i].keyframe_points[k].co[1] for i in range(4)]) for k in range(n)]
            from mathutils import Quaternion as Q
            qs = [Q(q) for q in qs]
            for k in range(1, n):
                if qs[k].dot(qs[k - 1]) < 0:
                    qs[k].negate()
            mean = Q(sum((V(q) for q in qs), V((0, 0, 0, 0))) / n).normalized()
            prev = None
            for k in range(n):
                d = mean.inverted() @ qs[k]
                d = Q((1, 0, 0, 0)).slerp(d, CARRY_KEEP)
                q = qc @ d
                if prev is not None and q.dot(prev) < 0:
                    q.negate()
                prev = q
                for i in range(4):
                    kp = ch[i].keyframe_points[k]
                    kp.co[1] = q[i]
                    kp.handle_left[1] = q[i]; kp.handle_right[1] = q[i]
            for c in ch:
                c.update()
        done.append(an)
    stats["shield_carry"] = done
