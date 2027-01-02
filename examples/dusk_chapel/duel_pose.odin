package dusk_chapel

// The fencing on the knights' arms (drawing only; the simulation in game.odin
// and its saves do not see it). The clip (Idle_Sword, Walk, Run) poses the
// body; then, squared up to the other knight or in a blow, the arms go where
// the duel state says (the engine's melee_duel: wind-up, strike, recovery,
// guards, stagger, broken guard):
//  - the sword arm: two-bone IK of the wrist through key positions per blow
//    (forehand from the right shoulder, backhand from the left, overhead,
//    thrust) and the blade turned at the wrist to its direction; the strike
//    sweeps the key positions on an arc, the recovery comes back to the guard
//  - the shield arm: two-bone IK of the wrist into the guard of the side (the
//    heater shield on the forearm, templar_gear.py), then the forearm turned
//    about itself so that the shield faces the side guarded; the sword side
//    is guarded with the blade
//  - telegraphs (ve.duel_tell): timing a parry, the guard coils in on the
//    side read, then punches out on the raise; a riposte cocks further back
// Targets are in the knight's model frame (+Z forward, +X his left, +Y up,
// metres), relative to the shoulders, and eased per frame so that a state
// change (a blow stopped on a guard, a parry) does not pop.

import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

Duel_Pose :: struct {
    ready, ok: bool,
    up_r, lo_r, wr_r, up_l, lo_l, wr_l, blade, shield: int,
    grip:      ve.R3D_Trs, // the Blade joint in the fist (Idle_Sword), for clips that sheathe it
    grip_ok:   bool,
    face_local: [3]f32,    // the shield face as an axis of the Shield joint
    hand, bdir: [3]f32,    // sword wrist (from the right shoulder) and blade direction, eased
    sh_wr, sh_face: [3]f32, // shield wrist (from the left shoulder) and shield face, eased
    w:         f32,        // layer weight (0: the clip's arms)
    last:      ve.Duel_State,
    from_hand, from_bdir: [3]f32, // where the recovery started
    skirt, ul, ll: [2]int, // the surcoat's back-panel hinges (Skirt.L / .R), thighs and shins
    skirt_rest:    [2]f32, // thigh swing in the rest pose
}

DP_SKIRT_FOLLOW :: f32(0.8) // how much of the thigh's swing the back panel takes

// a thigh's forward swing about the hip line (0: straight down)
@(private="file")
dp_thigh_angle :: proc(global: []linalg.Matrix4f32, ul, ll: [2]int, side: int) -> f32 {
    lat := linalg.normalize0(dp_pos(global[ul[0]]) - dp_pos(global[ul[1]]))
    up := [3]f32{0, 1, 0}
    fwd := linalg.normalize0(linalg.cross(lat, up))
    d := dp_pos(global[ll[side]]) - dp_pos(global[ul[side]])
    return math.atan2(linalg.dot(d, fwd), -linalg.dot(d, up))
}

// the surcoat's back panels swing with the thighs, so a stride does not push a leg through them
@(private="file")
dp_skirt :: proc(k: ^Knight) {
    d := &k.duel
    if d.skirt[0] < 0 || d.skirt[1] < 0 { return }
    m := &k.mesh.model
    sk := &m.skeleton
    pose := &k.mesh.pose
    lat := linalg.normalize0(dp_pos(pose.global[d.ul[0]]) - dp_pos(pose.global[d.ul[1]]))
    for side in 0 ..< 2 {
        a := dp_thigh_angle(pose.global[:], d.ul, d.ll, side) - d.skirt_rest[side]
        j := d.skirt[side]
        wq := ve.r3d_trs_from_matrix(pose.global[j]).r
        // forward is a negative turn about the hip line (+x, the knight's left)
        dp_set_global_rot(sk, pose, j, ve.r3d_quat_mul(ve.r3d_quat_axis_angle(lat, -DP_SKIRT_FOLLOW * a), wq))
    }
    ve.r3d_model_pose_finish(pose, m)
}

// Sword wrist positions from the right shoulder and blade directions.
DP_READY_HAND :: [3]f32{0.12, -0.26, 0.30}
DP_READY_BLADE :: [3]f32{0.18, 0.72, 0.67}
DP_WINDUP_HAND := [ve.Duel_Dir][3]f32{
    .Right  = {-0.16, 0.08, -0.02},  // cocked over the right shoulder
    .Left   = {0.34, 0.04, 0.16},    // across at the left shoulder
    .Over   = {0.08, 0.36, 0.02},    // above the head
    .Thrust = {-0.04, -0.14, -0.10}, // drawn back by the hip
}
DP_WINDUP_BLADE := [ve.Duel_Dir][3]f32{
    .Right  = {-0.45, 0.62, -0.64},
    .Left   = {0.62, 0.58, -0.52},
    .Over   = {0.0, 0.25, -0.97},
    .Thrust = {0.12, 0.12, 0.98},
}
DP_END_HAND := [ve.Duel_Dir][3]f32{
    .Right  = {0.32, -0.28, 0.36},
    .Left   = {-0.26, -0.22, 0.38},
    .Over   = {0.12, -0.30, 0.42},
    .Thrust = {0.14, -0.06, 0.52},
}
DP_END_BLADE := [ve.Duel_Dir][3]f32{
    .Right  = {0.86, -0.22, 0.46},
    .Left   = {-0.86, -0.18, 0.47},
    .Over   = {0.0, -0.52, 0.85},
    .Thrust = {0.04, 0.04, 1},
}
// the sword guarding the right side: blade up and out, hilt by the right hip
DP_GUARD_R_HAND :: [3]f32{-0.04, -0.06, 0.34}
DP_GUARD_R_BLADE :: [3]f32{-0.42, 0.86, 0.29}
// shield wrist from the left shoulder, shield face, per guard (Right: the shield stays square)
DP_SHIELD_WRIST := [ve.Duel_Guard][3]f32{
    .Left   = {0.06, -0.20, 0.40},
    .Right  = {-0.08, -0.22, 0.38},
    .High   = {-0.10, 0.22, 0.30},
    .Centre = {-0.10, -0.20, 0.40},
}
DP_SHIELD_FACE := [ve.Duel_Guard][3]f32{
    .Left   = {0.55, 0.0, 0.84},
    .Right  = {0.1, 0.0, 1},
    .High   = {0.05, 0.72, 0.69},
    .Centre = {0.12, 0.0, 0.99},
}
// the shield's face in the knight's rest pose (model frame): the build's "out" (KNIGHT templar
// kit line of templar_gear.py, Blender (x, y, z) -> (x, z, -y))
DP_SHIELD_OUT_REST :: [3]f32{0.891, 0.422, -0.169}
DP_SHIELD_READY_WRIST :: [3]f32{0.02, -0.26, 0.34}
// the parry telegraph (ve.duel_tell Parry_Wait): the shield drawn in tight on
// the side read and the sword hand pulled back to the hip, coiled to meet the
// blade; the raise then punches both out (Parry)
DP_COIL_SHIELD_IN :: [3]f32{0.0, -0.06, -0.17}
DP_COIL_HAND :: [3]f32{0.06, -0.32, 0.12}
DP_COIL_BLADE :: [3]f32{0.3, 0.9, 0.3}
DP_PARRY_PUNCH :: f32(0.13)
// a riposte winds up further back and lower (read: the blow out of the parry)
DP_RIPOSTE_COCK :: [3]f32{0, -0.04, -0.1}
DP_SHIELD_READY_FACE :: [3]f32{0.5, 0.0, 0.87}

@(private="file")
dp_pos :: proc(m: linalg.Matrix4f32) -> [3]f32 { return {m[0, 3], m[1, 3], m[2, 3]} }

@(private="file")
dp_axis :: proc(m: linalg.Matrix4f32, a: [3]f32) -> [3]f32 { return linalg.normalize0((m * [4]f32{a.x, a.y, a.z, 0}).xyz) }

// shortest rotation taking unit a to unit b
@(private="file")
dp_quat_between :: proc(a, b: [3]f32) -> ve.R3D_Quat {
    c := linalg.cross(a, b)
    d := linalg.dot(a, b)
    if d < -0.9999 {
        ax := linalg.cross(a, [3]f32{1, 0, 0})
        if linalg.length(ax) < 1e-3 { ax = linalg.cross(a, [3]f32{0, 1, 0}) }
        return ve.r3d_quat_axis_angle(linalg.normalize(ax), math.PI)
    }
    return ve.r3d_quat_normalize({c.x, c.y, c.z, 1 + d})
}

// a joint's local rotation for a wanted model-space rotation
@(private="file")
dp_set_global_rot :: proc(sk: ^ve.R3D_Skeleton, pose: ^ve.R3D_Model_Pose, j: int, world: ve.R3D_Quat) {
    p := sk.parents[j]
    pq := p >= 0 ? ve.r3d_trs_from_matrix(pose.global[p]).r : ve.R3D_QUAT_IDENTITY
    pose.local[j].r = ve.r3d_quat_normalize(ve.r3d_quat_mul(ve.r3d_quat_conj(pq), world))
}

dp_init :: proc(k: ^Knight) {
    d := &k.duel
    if d.ready { return }
    d.ready = true
    m := &k.mesh.model
    sk := &m.skeleton
    d.up_r, d.lo_r, d.wr_r = ve.r3d_skeleton_find(sk, "UpperArm.R"), ve.r3d_skeleton_find(sk, "LowerArm.R"), ve.r3d_skeleton_find(sk, "Wrist.R")
    d.up_l, d.lo_l, d.wr_l = ve.r3d_skeleton_find(sk, "UpperArm.L"), ve.r3d_skeleton_find(sk, "LowerArm.L"), ve.r3d_skeleton_find(sk, "Wrist.L")
    d.blade, d.shield = ve.r3d_skeleton_find(sk, "Blade"), ve.r3d_skeleton_find(sk, "Shield")
    d.ok = d.up_r >= 0 && d.lo_r >= 0 && d.wr_r >= 0 && d.up_l >= 0 && d.lo_l >= 0 && d.wr_l >= 0 && d.blade >= 0
    if !d.ok { return }
    // the fist's grip on the sword, from the drawn-sword idle
    if c := ve.r3d_anim_find_clip(m.clips[:], "Idle_Sword"); c >= 0 && sk.parents[d.blade] == d.wr_r {
        local := make([]ve.R3D_Trs, len(sk.parents), context.temp_allocator)
        ve.r3d_anim_clip_sample(sk, &m.clips[c], 0, true, local)
        d.grip, d.grip_ok = local[d.blade], true
    }
    if d.shield >= 0 {
        rest := make([]linalg.Matrix4f32, len(sk.parents), context.temp_allocator)
        ve.r3d_pose_global(sk, sk.rest[:], rest)
        q := ve.r3d_trs_from_matrix(rest[d.shield]).r
        d.face_local = linalg.normalize0(ve.r3d_quat_rotate(ve.r3d_quat_conj(q), DP_SHIELD_OUT_REST))
    }
    d.skirt = {ve.r3d_skeleton_find(sk, "Skirt.L"), ve.r3d_skeleton_find(sk, "Skirt.R")}
    d.ul = {ve.r3d_skeleton_find(sk, "UpperLeg.L"), ve.r3d_skeleton_find(sk, "UpperLeg.R")}
    d.ll = {ve.r3d_skeleton_find(sk, "LowerLeg.L"), ve.r3d_skeleton_find(sk, "LowerLeg.R")}
    if d.ul[0] < 0 || d.ul[1] < 0 || d.ll[0] < 0 || d.ll[1] < 0 { d.skirt = {-1, -1} }
    if d.skirt[0] >= 0 && d.skirt[1] >= 0 {
        rest := make([]linalg.Matrix4f32, len(sk.parents), context.temp_allocator)
        ve.r3d_pose_global(sk, sk.rest[:], rest)
        for side in 0 ..< 2 { d.skirt_rest[side] = dp_thigh_angle(rest, d.ul, d.ll, side) }
    }
    d.hand, d.bdir = DP_READY_HAND, DP_READY_BLADE
    d.sh_wr, d.sh_face = DP_SHIELD_READY_WRIST, DP_SHIELD_READY_FACE
}

@(private="file")
dp_ease :: proc(t: f32) -> f32 { x := clamp(t, 0, 1); return x * x * (3 - 2 * x) }

// Where the arms should be for this fighter now, and how fast to get there.
@(private="file")
dp_targets :: proc(d: ^Duel_Pose, f: ^Fighter, tell: ve.Duel_Tell, side: ve.Duel_Guard) -> (hand, bdir, sh_wr, sh_face: [3]f32, rate: f32, shield_on: bool) {
    du := &f.duel
    t := du.dur > 0 ? du.t / du.dur : 1
    hand, bdir = DP_READY_HAND, DP_READY_BLADE
    sh_wr, sh_face = DP_SHIELD_READY_WRIST, DP_SHIELD_READY_FACE
    rate = 10
    wh, wb := DP_WINDUP_HAND, DP_WINDUP_BLADE
    eh, eb := DP_END_HAND, DP_END_BLADE
    sw, sf := DP_SHIELD_WRIST, DP_SHIELD_FACE
    switch du.state {
    case .Ready:
    case .Windup:
        e := dp_ease(t)
        hand = linalg.lerp(DP_READY_HAND, wh[du.dir] + (du.riposte ? DP_RIPOSTE_COCK : [3]f32{}), e)
        bdir = linalg.lerp(DP_READY_BLADE, wb[du.dir], e)
        rate = 25
        // the shield comes in front while the blow is made
        sh_wr, sh_face = sw[.Centre], sf[.Centre]
        shield_on = true
    case .Strike:
        e := t
        hand = linalg.lerp(wh[du.dir], eh[du.dir], e) + [3]f32{0, 0, 0.18 * math.sin(math.PI * e)}
        bdir = linalg.lerp(wb[du.dir], eb[du.dir], e)
        rate = 45
        sh_wr, sh_face = sw[.Centre], sf[.Centre]
        shield_on = true
    case .Recover:
        e := dp_ease(t)
        hand = linalg.lerp(d.from_hand, DP_READY_HAND, e)
        bdir = linalg.lerp(d.from_bdir, DP_READY_BLADE, e)
        rate = 18
        sh_wr, sh_face = sw[.Centre], sf[.Centre]
        shield_on = true
    case .Guard:
        rate = 22
        shield_on = true
        if du.guard == .Right {
            hand, bdir = DP_GUARD_R_HAND, DP_GUARD_R_BLADE
            sh_wr, sh_face = sw[.Right], sf[.Right]
        } else {
            sh_wr, sh_face = sw[du.guard], sf[du.guard]
            if du.guard == .High { hand = DP_READY_HAND + {0, -0.06, -0.06} }
        }
        // a fresh raise inside the parry window: the guard snaps out to meet the blow
        if ve.duel_parrying(du) { rate = 50; sh_wr += {0, 0.02, DP_PARRY_PUNCH}; hand += {0, 0.02, DP_PARRY_PUNCH * 0.8} }
    case .Stagger:
        hand = DP_READY_HAND + {-0.06, -0.18, -0.12}
        bdir = linalg.normalize0(DP_READY_BLADE + {0, -0.5, 0.3})
        sh_wr, sh_face = DP_SHIELD_READY_WRIST + {0.08, -0.12, -0.12}, DP_SHIELD_READY_FACE
        rate = 14
        shield_on = true
    case .Broken:
        // the guard beaten aside: the shield arm flung out, the sword low
        hand = DP_READY_HAND + {-0.14, -0.2, -0.08}
        bdir = linalg.normalize0(DP_READY_BLADE + {-0.4, -0.6, 0.1})
        sh_wr, sh_face = {0.34, -0.18, 0.08}, {0.95, 0.1, 0.2}
        rate = 16
        shield_on = true
    }
    // timing a parry: coiled on the side read (the guard that waits for the blade)
    if tell == .Parry_Wait && (du.state == .Ready || du.state == .Guard) {
        rate = 16
        shield_on = true
        if side == .Right {
            hand, bdir = DP_GUARD_R_HAND + DP_COIL_SHIELD_IN, DP_GUARD_R_BLADE
            sh_wr, sh_face = DP_SHIELD_READY_WRIST + DP_COIL_SHIELD_IN, DP_SHIELD_READY_FACE
        } else {
            hand, bdir = DP_COIL_HAND, DP_COIL_BLADE
            sh_wr, sh_face = sw[side] + DP_COIL_SHIELD_IN, sf[side]
        }
    }
    return
}

// After the clip, before the ragdoll: the fencing layer. `squared`: close to
// the other knight (or in a blow): the layer comes in; away, it fades out.
knight_duel_pose :: proc(k: ^Knight, f: ^Fighter, squared: bool, tell: ve.Duel_Tell, side: ve.Duel_Guard, dt: f32) {
    dp_init(k)
    d := &k.duel
    if !d.ok { return }
    m := &k.mesh.model
    sk := &m.skeleton
    pose := &k.mesh.pose
    // the sword stays drawn: clips that sheathe it (Walk, Run) get the fist's grip back
    if d.grip_ok && !f.hp.dead { pose.local[d.blade] = d.grip }
    ve.r3d_model_pose_finish(pose, m)
    if !f.hp.dead { dp_skirt(k) }
    du := &f.duel
    if du.state == .Recover && d.last != .Recover { d.from_hand, d.from_bdir = d.hand, d.bdir }
    d.last = du.state
    want := (squared || du.state != .Ready) && !f.hp.dead ? f32(1) : 0
    d.w += (want - d.w) * (1 - math.exp(-dt * 6))
    if d.w < 0.01 { return }
    hand, bdir, sh_wr, sh_face, rate, shield_on := dp_targets(d, f, tell, side)
    a := 1 - math.exp(-dt * rate)
    d.hand += (hand - d.hand) * a
    d.bdir = linalg.normalize0(d.bdir + (linalg.normalize0(bdir) - d.bdir) * a)
    d.sh_wr += (sh_wr - d.sh_wr) * a
    d.sh_face = linalg.normalize0(d.sh_face + (linalg.normalize0(sh_face) - d.sh_face) * a)
    inv_s := 1 / max(k.scale, 1e-3)
    // sword arm
    {
        sh := dp_pos(pose.global[d.up_r])
        target := sh + d.hand * inv_s
        cur := dp_pos(pose.global[d.wr_r])
        target = linalg.lerp(cur, target, d.w)
        pole := sh + [3]f32{-0.35, -0.35, -0.25} * inv_s
        wrot := ve.r3d_trs_from_matrix(pose.global[d.wr_r]).r
        if r := ve.r3d_ik3d_two_bone(sk, pose.local[:], pose.global[:], d.up_r, d.lo_r, d.wr_r, target, pole, 1); r.ok {
            dp_set_global_rot(sk, pose, d.wr_r, wrot)
            ve.r3d_model_pose_finish(pose, m)
        }
        // the blade along its direction, turned at the wrist
        now := dp_axis(pose.global[d.blade], {0, 1, 0})
        want_dir := linalg.normalize0(linalg.lerp(now, d.bdir, d.w))
        q := dp_quat_between(now, want_dir)
        wq := ve.r3d_trs_from_matrix(pose.global[d.wr_r]).r
        dp_set_global_rot(sk, pose, d.wr_r, ve.r3d_quat_mul(q, wq))
        ve.r3d_model_pose_finish(pose, m)
    }
    // shield arm
    if d.shield >= 0 {
        sw := shield_on ? d.w : d.w * 0.6
        sh := dp_pos(pose.global[d.up_l])
        target := linalg.lerp(dp_pos(pose.global[d.wr_l]), sh + d.sh_wr * inv_s, sw)
        pole := sh + [3]f32{0.4, -0.3, -0.2} * inv_s
        wrot := ve.r3d_trs_from_matrix(pose.global[d.wr_l]).r
        if r := ve.r3d_ik3d_two_bone(sk, pose.local[:], pose.global[:], d.up_l, d.lo_l, d.wr_l, target, pole, 1); r.ok {
            ve.r3d_model_pose_finish(pose, m)
            // turn the forearm about itself until the shield faces the guard
            el, wr := dp_pos(pose.global[d.lo_l]), dp_pos(pose.global[d.wr_l])
            ax := linalg.normalize0(wr - el)
            face := dp_axis(pose.global[d.shield], d.face_local)
            tgt := linalg.normalize0(linalg.lerp(face, d.sh_face, sw))
            fa := linalg.normalize0(face - ax * linalg.dot(face, ax))
            ta := linalg.normalize0(tgt - ax * linalg.dot(tgt, ax))
            ang := math.atan2(linalg.dot(linalg.cross(fa, ta), ax), linalg.dot(fa, ta))
            lq := ve.r3d_trs_from_matrix(pose.global[d.lo_l]).r
            dp_set_global_rot(sk, pose, d.lo_l, ve.r3d_quat_mul(ve.r3d_quat_axis_angle(ax, ang), lq))
            dp_set_global_rot(sk, pose, d.wr_l, wrot)
            ve.r3d_model_pose_finish(pose, m)
        }
    }
}
