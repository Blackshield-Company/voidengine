package dusk_chapel

// Drawing-side fight polish for the two knights (the simulation, its saves
// and hashes do not see any of it):
//  - Blows scaled to their damage: a sprung recoil of the spine away from the
//    blow (bend + twist, underdamped) on top of the struck limb going
//    physical with a push that grows with the damage (ragdoll.odin). (A
//    whole-body powered stumble and a second, chest chain on heavy blows were
//    tried: a death landing during either left a corpse with stretched
//    joints or one that never settled, so they are not used.)
//  - Sword contact: each frame the blade (and the sword forearm) of either
//    knight is tested against capsules on the other knight's limbs and torso;
//    a blade inside a body is turned out at the wrist (the blade's leverage),
//    a forearm inside it is moved out (two-bone IK of the sword arm, the
//    wrist keeping its world rotation), so swords stop on armour instead of
//    passing through.

import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

FX_BLADE_FROM :: f32(0.12) // blade segment along the Blade joint's +Y (m)
FX_BLADE_TO :: f32(1.0)
FX_BLADE_R :: f32(0.02)
FX_SPINE :: [5]string{"Abdomen", "Torso", "Chest", "Neck", "Head"}
FX_SPINE_SHARE :: [5]f32{0.22, 0.26, 0.24, 0.16, 0.12}

Knight_Fx :: struct {
    ready:    bool,
    spine:    [5]int,
    arm:      [3]int, // UpperArm.R, LowerArm.R, Wrist.R
    body:     [10][2]int, // capsule end joints
    body_r:   [10]f32,
    bend, bend_v: [2]f32, // spine recoil (model xz, rad) and its rate
    twist, twist_v: f32,
    // contact stats (--showcase CONTACT line)
    contact_frames: int,
    max_pen_in, max_pen_out: f32,
}

@(private="file")
fx_init :: proc(k: ^Knight) {
    x := &k.fx
    if x.ready { return }
    s := &k.mesh.model.skeleton
    for nm, i in FX_SPINE { x.spine[i] = ve.r3d_skeleton_find(s, nm) }
    x.arm = {ve.r3d_skeleton_find(s, "UpperArm.R"), ve.r3d_skeleton_find(s, "LowerArm.R"), ve.r3d_skeleton_find(s, "Wrist.R")}
    pairs := [10][2]string{
        {"Hips", "Neck"}, {"Neck", "Head"},
        {"UpperArm.L", "LowerArm.L"}, {"LowerArm.L", "Wrist.L"}, {"UpperArm.R", "LowerArm.R"}, {"LowerArm.R", "Wrist.R"},
        {"UpperLeg.L", "LowerLeg.L"}, {"LowerLeg.L", "Foot.L"}, {"UpperLeg.R", "LowerLeg.R"}, {"LowerLeg.R", "Foot.R"},
    }
    x.body_r = {0.2, 0.14, 0.075, 0.065, 0.075, 0.065, 0.1, 0.07, 0.1, 0.07}
    ok := true
    for p, i in pairs {
        x.body[i] = {ve.r3d_skeleton_find(s, p[0]), ve.r3d_skeleton_find(s, p[1])}
        ok = ok && x.body[i][0] >= 0 && x.body[i][1] >= 0
    }
    for j in x.spine { ok = ok && j >= 0 }
    for j in x.arm { ok = ok && j >= 0 }
    x.ready = ok
}

@(private="file")
fx_vec :: proc(m: linalg.Matrix4f32, v: [3]f32) -> [3]f32 {
    r := m * [4]f32{v.x, v.y, v.z, 0}
    return r.xyz
}

@(private="file")
fx_pos :: proc(m: linalg.Matrix4f32) -> [3]f32 { return {m[0, 3], m[1, 3], m[2, 3]} }

// A blow on k (world push direction, damage): the spine recoil kick.
knight_fx_blow :: proc(k: ^Knight, m: linalg.Matrix4f32, from, dir: [3]f32, damage: f32) {
    fx_init(k)
    x := &k.fx
    if !x.ready { return }
    inv := linalg.inverse(m)
    d := linalg.normalize0([3]f32{dir.x, 0, dir.z})
    dm := linalg.normalize0(fx_vec(inv, d))
    kick := 1.6 + damage * 0.11 // rad/s into the bend spring
    x.bend_v += [2]f32{dm.x, dm.z} * kick
    // the side the blade came in from twists the shoulders away from it
    hit := ve.r3d_mat4_transform_point(inv, from)
    x.twist_v += (hit.x > 0 ? -1 : 1) * kick * 0.45
}

@(private="file")
fx_rotate :: proc(m: ^ve.R3D_Model, pose: ^ve.R3D_Model_Pose, joint: int, axis: [3]f32, angle: f32) {
    ve.r3d_pose_global(&m.skeleton, pose.local[:], pose.global[:])
    parent := m.skeleton.parents[joint]
    pq := parent >= 0 ? ve.r3d_trs_from_matrix(pose.global[parent]).r : ve.R3D_QUAT_IDENTITY
    l := &pose.local[joint]
    l.r = ve.r3d_quat_normalize(ve.r3d_quat_mul(ve.r3d_quat_mul(ve.r3d_quat_conj(pq), ve.r3d_quat_axis_angle(axis, angle)), ve.r3d_quat_mul(pq, l.r)))
}

// Before the ragdoll pre: the recoil on the animated pose (the physics then
// starts from it, so a struck limb and the recoil add up).
knight_fx_recoil :: proc(k: ^Knight, dt: f32) {
    fx_init(k)
    x := &k.fx
    if !x.ready || dt <= 0 { return }
    w := f32(2 * math.PI / 0.55)
    zeta := f32(0.45)
    for i in 0 ..< 2 {
        a := -w * w * x.bend[i] - 2 * zeta * w * x.bend_v[i]
        x.bend_v[i] += a * dt
        x.bend[i] += x.bend_v[i] * dt
    }
    at := -w * w * x.twist - 2 * zeta * w * x.twist_v
    x.twist_v += at * dt
    x.twist += x.twist_v * dt
    ang := linalg.length(x.bend)
    if ang < 1e-4 && abs(x.twist) < 1e-4 { return }
    m := &k.mesh.model
    // bend toward b: about up x b (model space)
    axis := ang > 1e-6 ? [3]f32{x.bend.y, 0, -x.bend.x} / ang : [3]f32{1, 0, 0}
    share := FX_SPINE_SHARE
    for j, i in x.spine {
        if ang > 1e-4 { fx_rotate(m, &k.mesh.pose, j, axis, clamp(ang, 0, 0.6) * share[i]) }
        fx_rotate(m, &k.mesh.pose, j, {0, 1, 0}, clamp(x.twist, -0.5, 0.5) * share[i])
    }
    ve.r3d_model_pose_finish(&k.mesh.pose, m)
}

@(private="file")
fx_closest :: proc(a, b, c, d: [3]f32) -> (p, q: [3]f32) {
    // closest points of segments ab and cd
    d1, d2, r := b - a, d - c, a - c
    aa, ee, ff := linalg.dot(d1, d1), linalg.dot(d2, d2), linalg.dot(d2, r)
    s, t: f32
    if aa <= 1e-9 && ee <= 1e-9 { return a, c }
    if aa <= 1e-9 {
        t = clamp(ff / ee, 0, 1)
    } else {
        cc := linalg.dot(d1, r)
        if ee <= 1e-9 {
            s = clamp(-cc / aa, 0, 1)
        } else {
            bb := linalg.dot(d1, d2)
            den := aa * ee - bb * bb
            s = den > 1e-9 ? clamp((bb * ff - cc * ee) / den, 0, 1) : 0
            t = (bb * s + ff) / ee
            if t < 0 { t = 0; s = clamp(-cc / aa, 0, 1) } else if t > 1 { t = 1; s = clamp((bb - cc) / aa, 0, 1) }
        }
    }
    return a + d1 * s, c + d2 * t
}

// The deepest push that gets the attacker's blade and forearm out of the defender.
@(private="file")
fx_push :: proc(att: ^Knight, am: linalg.Matrix4f32, def: ^Knight, dm: linalg.Matrix4f32) -> (push: [3]f32, depth: f32, seg: int, at: [3]f32) {
    blade := att.rag.blade
    if blade < 0 { return }
    bw := am * att.mesh.pose.global[blade]
    inv_s := 1 / max(att.scale, 1e-3)
    segs := [2][2][3]f32{
        {ve.r3d_mat4_transform_point(bw, {0, FX_BLADE_FROM * inv_s, 0}), ve.r3d_mat4_transform_point(bw, {0, FX_BLADE_TO * inv_s, 0})},
        {ve.r3d_mat4_transform_point(am, fx_pos(att.mesh.pose.global[att.fx.arm[1]])), ve.r3d_mat4_transform_point(am, fx_pos(att.mesh.pose.global[att.fx.arm[2]]))},
    }
    seg_r := [2]f32{FX_BLADE_R, 0.06}
    x := &def.fx
    for sg, si in segs {
        for cap, ci in x.body {
            c := ve.r3d_mat4_transform_point(dm, fx_pos(def.mesh.pose.global[cap[0]]))
            e := ve.r3d_mat4_transform_point(dm, fx_pos(def.mesh.pose.global[cap[1]]))
            if ci == 1 { e = c + (e - c) * 1.6 } // neck -> over the helmet
            p, q := fx_closest(sg[0], sg[1], c, e)
            dist := linalg.length(p - q)
            need := x.body_r[ci] + seg_r[si]
            if dist < need && need - dist > depth {
                depth = need - dist
                n := dist > 1e-5 ? (p - q) / dist : [3]f32{0, 1, 0}
                push = n * depth
                seg, at = si, p
            }
        }
    }
    return
}

// After the ragdoll post: keep each sword out of the other knight.
knights_contacts :: proc(g: ^Game) {
    s := &g.sim
    ks := [2]^Knight{g.hero, g.foe}
    fs := [2]^Fighter{&s.player, &s.foe}
    for k in ks { fx_init(k) }
    if !g.hero.fx.ready || !g.foe.fx.ready { return }
    if s.player.hp.dead || s.foe.hp.dead { return }
    for i in 0 ..< 2 {
        att, def := ks[i], ks[1 - i]
        if att.rag.c.state == .Ragdoll || att.rag.c.state == .Stumbling { continue }
        am := knight_matrix(att, fs[i])
        dm := knight_matrix(def, fs[1 - i])
        push, depth, seg, at := fx_push(att, am, def, dm)
        if depth <= 0.002 { continue }
        att.fx.contact_frames += 1
        att.fx.max_pen_in = max(att.fx.max_pen_in, depth)
        m := &att.mesh.model
        sk := &m.skeleton
        pose := &att.mesh.pose
        inv := linalg.inverse(am)
        for _ in 0 ..< 4 { // the push can uncover a second capsule
            up, lo, wr := att.fx.arm[0], att.fx.arm[1], att.fx.arm[2]
            if seg == 0 {
                // the blade: turn it at the wrist so the contact point clears
                w := ve.r3d_mat4_transform_point(am, fx_pos(pose.global[wr]))
                a, b := at - w, at + push * 1.1 - w
                axis := linalg.cross(a, b)
                if la := linalg.length(axis); la > 1e-7 && linalg.length(a) > 0.05 {
                    ang := math.atan2(la, linalg.dot(a, b))
                    am_r := ve.r3d_trs_from_matrix(am).r
                    axis_m := linalg.normalize(ve.r3d_quat_rotate(ve.r3d_quat_conj(am_r), axis / la))
                    ve.r3d_pose_global(sk, pose.local[:], pose.global[:])
                    cur := ve.r3d_trs_from_matrix(pose.global[wr]).r
                    world := ve.r3d_quat_mul(ve.r3d_quat_axis_angle(axis_m, ang), cur)
                    pq := ve.r3d_trs_from_matrix(pose.global[sk.parents[wr]]).r
                    pose.local[wr].r = ve.r3d_quat_normalize(ve.r3d_quat_mul(ve.r3d_quat_conj(pq), world))
                    ve.r3d_model_pose_finish(pose, m)
                }
                push, depth, seg, at = fx_push(att, am, def, dm)
                if depth <= 0.002 { break }
                continue
            }
            u, l, e := fx_pos(pose.global[up]), fx_pos(pose.global[lo]), fx_pos(pose.global[wr])
            target := e + fx_vec(inv, push * 1.05)
            mid := (u + e) * 0.5
            bend := l - mid
            if linalg.length(bend) < 0.01 { bend = {0, -0.05, -0.02} }
            wrot := ve.r3d_trs_from_matrix(pose.global[wr]).r
            res := ve.r3d_ik3d_two_bone(sk, pose.local[:], pose.global[:], up, lo, wr, target, l + bend * 4, 1)
            if !res.ok { break }
            pq := ve.r3d_trs_from_matrix(pose.global[sk.parents[wr]]).r
            pose.local[wr].r = ve.r3d_quat_normalize(ve.r3d_quat_mul(ve.r3d_quat_conj(pq), wrot))
            ve.r3d_model_pose_finish(pose, m)
            push, depth, seg, at = fx_push(att, am, def, dm)
            if depth <= 0.002 { break }
        }
        att.fx.max_pen_out = max(att.fx.max_pen_out, max(depth, 0))
    }
}
