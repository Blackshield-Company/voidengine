package templar_valley

// ============================================================================
// Collision proxy for the climb (realistic knight on the realistic horse).
//
// The CMU step-up leans the climber's pelvis into whatever he climbs: drawn on
// the horse's flank, his body, thighs and the front of the surcoat went 17-25
// cm into the barrel and the saddle while he stood in the stirrup, and the
// swinging leg into the croup. The proxy is the horse's trunk and saddle as
// radial cross-sections (clip_meter.odin's profile: per 3 cm slice along the
// croup-withers line, the largest radius per angle; the pommel and cantle are
// not in it) built once from the rest pose in the horse's model space. Each
// climbing frame a few thousand of the knight's LOD2 vertices (body, thighs,
// the swinging leg, surcoat, shield, scabbard, sword; not the hands and arms
// that hold the horse, nor the stirrup leg below the knee) are skinned on the
// CPU; the whole knight is moved out along the deepest point's outward
// direction until none is inside (a few passes), and that push is smoothed.
// mount_motion applies it to the climbing rider's matrix before the stirrup
// foot and the hands are put on the horse, so they still reach.
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:strings"
import ve "../../src/core"

MP_MARGIN :: f32(0.015) // cloth / plate this far off the horse
MP_PASSES :: 6
MP_RATE :: f32(18) // 1/s, the push follows its target

Mount_Push :: struct {
    ready, failed: bool,
    prof:   Cm_Profile, // horse model space, rest pose
    kv:     [dynamic]Mp_Vert,
    mats:   [dynamic]linalg.Matrix4f32,
    pts:    [dynamic][3]f32, // horse model space this frame
    push:   [3]f32, // world, smoothed
    hv:     [dynamic][2]int, // the horse's trunk and saddle vertices (prim, index)
    hpts:   [dynamic][3]f32,
    hmats:  [dynamic]linalg.Matrix4f32,
    pel, nck: int, // the horse's pelvis and neck base joints (the profile's axis)
    prof_frame: int,
    prof_ok: bool,
    cv:     [dynamic]Mp_Cloth, // vertices of the parts that give way (LOD1): the surcoat on its hinges, the scabbard and sword
    hinge:  [MP_PARTS]int, // SkirtFront.L, SkirtFront.R, Skirt.L, Skirt.R, the scabbard ("sword"), the Shield (knight joints, -1 none)
    cbase, cq: [dynamic][3]f32, // per vertex: skinned (profile space), the part's own share
    cloth:  [MP_PARTS][2]f32, // extra turn of each part (radians, about the hip line, about the forward axis), smoothed
    blade_slot: int, // skin slot of the Blade joint (the sheathed sword rides in the scabbard)
    stats:  struct { frames: int, max_push, max_left: f32 },
}

Mp_Vert :: struct { prim, idx: int, leg: int } // leg: -1 not a lower leg, 0 / 1 left / right shin or foot
Mp_Cloth :: struct { prim, idx, side, slot: int, w: f32 } // side: the part; slot: which of the vertex's 4 weights is it (-1 rigid, -2 the sheathed blade)
MP_HINGES :: 4 // the surcoat's
MP_SCABBARD :: 4
MP_SHIELD :: 5
MP_PARTS :: 6
MP_HINGE_NAMES :: [MP_PARTS]string{"SkirtFront.L", "SkirtFront.R", "Skirt.L", "Skirt.R", "sword", "Shield"}

MP_CLOTH_STEP :: f32(0.06) // radians between the angles tried
MP_CLOTH_STEPS :: 24 // each way
MP_CLOTH_RATE :: f32(8) // 1/s, back toward the pose's angle
MP_CLOTH_RATE_IN :: f32(45) // 1/s, giving way
MP_CLOTH_GAP :: f32(0.02) // the cloth kept this far off (a frame of lag inside it)

@(private="file")
mp_init :: proc(g: ^Game) {
    mp := &g.mpush
    mp.ready = true
    k := &g.assets[g.king].model
    h := &g.assets[g.horse].model
    if len(k.skins) == 0 || len(h.skins) == 0 || g.horse_back_node < 0 { mp.failed = true; return }
    // the horse's trunk and saddle (the profile is rebuilt from its pose when used)
    cm_horse_trunk(h, &mp.hv)
    if len(mp.hv) == 0 { mp.failed = true; return }
    hs := &h.skeleton
    mp.pel, mp.nck = ve.r3d_skeleton_find(hs, "DEF-pelvis"), ve.r3d_skeleton_find(hs, "DEF-neck_01")
    resize(&mp.hpts, len(mp.hv))
    resize(&mp.hmats, len(h.skins[0].joints))
    // the knight's test vertices (LOD2)
    ks := &k.skeleton
    kskin := &k.skins[0]
    for &p, pi in k.prims {
        if p.lod != 2 || p.skin != 0 || p.gear { continue }
        if cm_has_any(p.name, {"Gauntlet", "Glove", "ArmMetal", "Surcoat"}) { continue } // the cloth gives (mg_cloth)
        for v, i in p.vertices {
            jn := ks.names[kskin.joints[cm_dominant(v)]]
            if cm_has_any(jn, {"UpperArm", "LowerArm", "Wrist", "elbowplate", "palm", "Index", "Thumb", "Middle", "Ring", "Pinky", "Shoulder", "shoulder"}) { continue }
            leg := -1
            if cm_has_any(jn, {"LowerLeg", "Foot", "heel", "Toe"}) { leg = strings.has_suffix(jn, ".L") ? 0 : 1 }
            append(&mp.kv, Mp_Vert{prim = pi, idx = i, leg = leg})
        }
    }
    resize(&mp.pts, len(mp.kv))
    resize(&mp.mats, len(kskin.joints))
    // the surcoat on the skirt hinges
    names := MP_HINGE_NAMES
    fs := [MP_PARTS]int{-1, -1, -1, -1, -1, -1} // skin slots
    mp.blade_slot = -1
    blade := ve.r3d_skeleton_find(ks, "Blade")
    for j, i in kskin.joints { if j == blade && j >= 0 { mp.blade_slot = i } }
    for h in 0 ..< MP_PARTS {
        mp.hinge[h] = ve.r3d_skeleton_find(ks, names[h])
        for j, i in kskin.joints { if j == mp.hinge[h] && j >= 0 { fs[h] = i } }
    }
    if fs[0] >= 0 && fs[1] >= 0 {
        for &p, pi in k.prims {
            if p.lod != 1 || p.skin != 0 || !strings.contains(p.name, "Surcoat") { continue }
            for v, i in p.vertices {
                for slot in 0 ..< 4 {
                    if v.weights[slot] < 0.05 { continue }
                    for side in 0 ..< MP_HINGES {
                        if int(v.joints[slot]) == fs[side] { append(&mp.cv, Mp_Cloth{prim = pi, idx = i, side = side, slot = slot, w = v.weights[slot]}) }
                    }
                }
            }
        }
    }
    // the scabbard and the sword in it: rigid on the scabbard joint
    if fs[MP_SCABBARD] >= 0 {
        for &p, pi in k.prims {
            if p.lod != 1 || p.skin != 0 { continue }
            sc, sw := strings.contains(p.name, "Scabbard"), strings.contains(p.name, "Type_Xiiia")
            if !sc && !(sw && mp.blade_slot >= 0) { continue }
            for _, i in p.vertices { append(&mp.cv, Mp_Cloth{prim = pi, idx = i, side = MP_SCABBARD, slot = sc ? -1 : -2, w = 1}) }
        }
    }
    // the heater shield: rigid on its joint
    if fs[MP_SHIELD] >= 0 {
        for &p, pi in k.prims {
            if p.lod != 1 || p.skin != 0 || !strings.contains(p.name, "HeaterShield") { continue }
            for _, i in p.vertices { append(&mp.cv, Mp_Cloth{prim = pi, idx = i, side = MP_SHIELD, slot = -1, w = 1}) }
        }
    }
    resize(&mp.cbase, len(mp.cv))
    resize(&mp.cq, len(mp.cv))
}

// The profile from the horse's pose this frame (horse model space), once per frame.
@(private="file")
mp_refresh :: proc(g: ^Game) -> bool {
    mp := &g.mpush
    if mp.prof_frame == g.frame && mp.prof_ok { return true }
    mp.prof_frame = g.frame
    h := &g.assets[g.horse].model
    gl := g.horse_pose.global[:]
    ve.r3d_skin_matrices(&h.skins[0], gl, mp.hmats[:])
    back := ve.r3d_mat4_transform_point(gl[g.horse_back_node], {0, 0, 0})
    axis := [3]f32{0, 0, 1}
    if mp.pel >= 0 && mp.nck >= 0 { axis = linalg.normalize(ve.r3d_mat4_transform_point(gl[mp.nck], {0, 0, 0}) - ve.r3d_mat4_transform_point(gl[mp.pel], {0, 0, 0})) }
    n := 0
    for v in mp.hv {
        sv := h.prims[v[0]].vertices[v[1]]
        q := ve.r3d_skin_point(mp.hmats[:], sv.pos, sv.joints, sv.weights)
        if abs(linalg.dot(q - back, axis)) < CM_HORSE_REACH + 0.3 { mp.hpts[n] = q; n += 1 }
    }
    mp.prof_ok = cm_build(&mp.prof, mp.hpts[:n], back, axis)
    return mp.prof_ok
}

// rider model space -> the profile's space (the horse's model space)
@(private="file")
mp_to_profile :: proc(g: ^Game, rm: linalg.Matrix4f32) -> linalg.Matrix4f32 {
    return linalg.inverse(horse_matrix(g)) * rm
}

// The push out of the horse for the current climbing pose (rider matrix rm), world. near_leg:
// the stirrup leg (0 left, 1 right): its shin and foot are left out.
mp_solve :: proc(g: ^Game, rm: linalg.Matrix4f32, near_leg: int, w: f32, dt: f32) -> [3]f32 {
    mp := &g.mpush
    if !g.real_chars { return {} }
    if !mp.ready { mp_init(g) }
    if mp.failed || !mp_refresh(g) { return {} }
    k := &g.assets[g.king].model
    pose := &g.king_pose
    ve.r3d_pose_global(&k.skeleton, pose.local[:], pose.global[:])
    ve.r3d_skin_matrices(&k.skins[0], pose.global[:], mp.mats[:])
    hm := horse_matrix(g)
    to_h := mp_to_profile(g, rm)
    n := 0
    for v in mp.kv {
        if v.leg == near_leg { continue }
        sv := k.prims[v.prim].vertices[v.idx]
        mp.pts[n] = ve.r3d_mat4_transform_point(to_h, ve.r3d_skin_point(mp.mats[:], sv.pos, sv.joints, sv.weights))
        n += 1
    }
    off: [3]f32 // horse model space
    for _ in 0 ..< MP_PASSES {
        worst, dir := f32(0), [3]f32{}
        for q in mp.pts[:n] {
            d, o := cm_depth_dir(&mp.prof, q + off)
            if d + MP_MARGIN > worst { worst = d + MP_MARGIN; dir = o }
        }
        if worst <= 0.002 { break }
        off += dir * worst
    }
    target := ve.r3d_mat4_transform_point(hm, off) - ve.r3d_mat4_transform_point(hm, {0, 0, 0})
    target *= w
    mp.push += (target - mp.push) * (1 - math.exp(-dt * MP_RATE))
    mp.stats.frames += 1
    mp.stats.max_push = max(mp.stats.max_push, linalg.length(mp.push))
    return mp.push
}

mp_reset :: proc(g: ^Game) { g.mpush.push = {} }

// The parts that give way where they meet the horse: each skirt hinge (front / sides on SkirtFront,
// back panels on Skirt) and the scabbard on its straps is turned by the smallest extra angle that
// keeps it off the trunk and the saddle: about the hip line first, then out to the side if that is
// not enough (both ways from the turn it already has, so it never swings across through the horse),
// smoothed (quick to give, slow to fall back). Parts lo ..< hi; w 1 while on the horse or climbing.
// sk_apply calls it for the surcoat after the hinges have their pose angles, sb_apply for the
// scabbard before the sheathed sword is put back in it.
mp_give :: proc(g: ^Game, lo, hi: int, w: f32, dt: f32) {
    mp := &g.mpush
    if !g.real_chars { return }
    if !mp.ready { mp_init(g) }
    if mp.failed || len(mp.cv) == 0 { return }
    k := &g.assets[g.king].model
    pose := &g.king_pose
    s := &k.skeleton
    ve.r3d_pose_global(s, pose.local[:], pose.global[:])
    ul, ur := ve.r3d_skeleton_find(s, "UpperLeg.L"), ve.r3d_skeleton_find(s, "UpperLeg.R")
    if ul < 0 || ur < 0 { return }
    lat := linalg.normalize0(ve.r3d_mat4_transform_point(pose.global[ul], {0, 0, 0}) - ve.r3d_mat4_transform_point(pose.global[ur], {0, 0, 0}))
    fwd := linalg.normalize0(linalg.cross(lat, [3]f32{0, 1, 0})) // model space, the knight's forward
    want: [MP_PARTS][2]f32 // per part: about the hip line, about the forward axis
    if w > 0.001 && mp_refresh(g) {
        ve.r3d_skin_matrices(&k.skins[0], pose.global[:], mp.mats[:])
        to_p := mp_to_profile(g, rider_matrix(g))
        sheath: linalg.Matrix4f32 // the sheathed blade's skin matrix (its joint on the scabbard's)
        if mp.blade_slot >= 0 && mp.hinge[MP_SCABBARD] >= 0 { sheath = pose.global[mp.hinge[MP_SCABBARD]] * k.skins[0].inverse_bind[mp.blade_slot] }
        for c, i in mp.cv {
            if c.side < lo || c.side >= hi { continue }
            sv := k.prims[c.prim].vertices[c.idx]
            switch c.slot {
            case -1: mp.cq[i] = ve.r3d_mat4_transform_point(to_p, ve.r3d_skin_point(mp.mats[:], sv.pos, sv.joints, sv.weights)); mp.cbase[i] = mp.cq[i]
            case -2: mp.cq[i] = ve.r3d_mat4_transform_point(to_p, ve.r3d_mat4_transform_point(sheath, sv.pos)); mp.cbase[i] = mp.cq[i]
            case:
                mp.cbase[i] = ve.r3d_mat4_transform_point(to_p, ve.r3d_skin_point(mp.mats[:], sv.pos, sv.joints, sv.weights))
                mp.cq[i] = ve.r3d_mat4_transform_point(to_p, ve.r3d_mat4_transform_point(mp.mats[int(sv.joints[c.slot])], sv.pos))
            }
        }
        dir :: proc(m: linalg.Matrix4f32, d: [3]f32) -> [3]f32 { return linalg.normalize(ve.r3d_mat4_transform_point(m, d) - ve.r3d_mat4_transform_point(m, {0, 0, 0})) }
        // the deepest of this part's vertices with it turned by q (about piv)
        eval :: proc(mp: ^Mount_Push, side: int, piv: [3]f32, q: ve.R3D_Quat) -> f32 {
            worst := f32(0)
            for c, i in mp.cv {
                if c.side != side { continue }
                r := piv + ve.r3d_quat_rotate(q, mp.cq[i] - piv)
                p := mp.cbase[i] + (r - mp.cq[i]) * c.w
                if d := cm_depth(&mp.prof, p) + MP_CLOTH_GAP; d > worst { worst = d }
            }
            return worst
        }
        ax := [2][3]f32{dir(to_p, lat), dir(to_p, fwd)}
        for side in lo ..< hi {
            j := mp.hinge[side]
            if j < 0 { continue }
            piv := ve.r3d_mat4_transform_point(to_p, ve.r3d_mat4_transform_point(pose.global[j], {0, 0, 0}))
            ang := [2]f32{}
            best_d := f32(1e9)
            for stage in 0 ..< 2 {
                if stage == 1 && best_d <= 0.005 { break }
                // no turn if that is clear; else outward from the current turn
                cur := mp.cloth[side][stage] / max(w, 0.05)
                lim := f32(MP_CLOTH_STEPS) * MP_CLOTH_STEP
                best := f32(0)
                for n in -1 ..= 2 * MP_CLOTH_STEPS {
                    a := f32(0)
                    if n >= 0 {
                        kk := (n + 1) / 2 // cur, +1, -1, +2, -2 ... steps
                        a = clamp(math.round(cur / MP_CLOTH_STEP) * MP_CLOTH_STEP + f32(kk) * MP_CLOTH_STEP * (n % 2 == 1 ? 1 : -1), -lim, lim)
                    }
                    tr := ang
                    tr[stage] = a
                    q := ve.r3d_quat_mul(ve.r3d_quat_axis_angle(ax[1], tr[1]), ve.r3d_quat_axis_angle(ax[0], tr[0]))
                    d := eval(mp, side, piv, q)
                    if d < best_d - 0.002 || (n == -1 && stage == 0) { best_d = d; best = a }
                    if d <= 0.005 { best_d = d; best = a; break }
                }
                ang[stage] = best
            }
            want[side] = ang * w
        }
    }
    for side in lo ..< hi {
        for a in 0 ..< 2 {
            cur, to := mp.cloth[side][a], want[side][a]
            if to * cur < 0 && abs(to - cur) > 0.1 && w > 0.5 {
                // the other side of the horse: one step (easing across would pass through it)
                mp.cloth[side][a] = to
                continue
            }
            rate := abs(to) > abs(cur) ? MP_CLOTH_RATE_IN : MP_CLOTH_RATE
            mp.cloth[side][a] += (to - cur) * (1 - math.exp(-dt * rate))
        }
        j := mp.hinge[side]
        if j < 0 { continue }
        if abs(mp.cloth[side][0]) > 1e-4 { apply_model_rotation(k, pose, j, lat, mp.cloth[side][0]) }
        if abs(mp.cloth[side][1]) > 1e-4 { apply_model_rotation(k, pose, j, fwd, mp.cloth[side][1]) }
    }
}
