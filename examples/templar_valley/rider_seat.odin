package templar_valley

// Seated rider, stirrups and scabbard for the realistic knight.
//
// Seat: the Ride clip gives the upper body and the rhythm; on top of it each
// leg is solved to its stirrup (two-bone IK: the ball of the foot on the
// tread, heel down, knee forward and out over the saddle flap) and the hands
// take the reins over the withers. The legs hang long, knee bent about 40
// degrees: the straight-legged seat of the 12th-century knight, not a chair
// seat. The horse's stirrup leathers hang from their own hinge joints
// ("Stirrup.L/R", horse build) and swing out under the rider's legs, so the
// armoured shins clear the flap and the girth. Applied before mount_motion
// copies the pose as its seat target, so the climb ends (and the dismount
// starts) in the same pose.
//
// Scabbard: the source rig carries the scabbard (joint "sword", left hip)
// almost level, pointing back; on foot the thigh swung into it and mounted it
// lay across the croup. It now hangs from the belt at a steep angle on foot
// and down along the flank when mounted, eased like a scabbard on its straps.
// The sheathed sword (joint "Blade", a child of the right wrist that the
// non-sword clips hold on the scabbard) is put back into the scabbard after
// every pose change of this frame (hand IK, scabbard swing), so it never
// leaves the scabbard with the hand.

import "core:math"
import "core:math/linalg"
import "core:strings"
import ve "../../src/core"

RS_ANKLE_ABOVE_TREAD :: f32(0.075)
RS_ANKLE_BEHIND_TREAD :: f32(0.09) // the ball of the foot on the tread, the ankle behind it
RS_KNEE_POLE_FROM_BACK :: [3]f32{0.62, 0.02, 0.70} // knees forward and out (horse model, from Back; x mirrored)
RS_STIRRUP_OUT :: f32(0.24) // the leathers swung out from the flap by the rider's legs (radians)
RS_FOOT_SLOPE :: f32(-0.22) // ankle-to-toe line, radians (flat on the ground it is about -0.5: heel down)
RS_TOE_OUT :: f32(0.17)
RS_REIN_FROM_BACK :: [3]f32{0.07, 0.64, 0.55} // the rein hands over the withers, in front of the pommel (x mirrored)
RS_SWORD_HAND_FROM_BACK :: [3]f32{-0.18, 0.64, 0.50} // the right hand with a drawn sword, beside them
RS_BLADE_DIR :: [3]f32{-0.12, 0.80, 0.58} // a drawn blade carried upright, leaning forward (horse model)
RS_ELBOW_POLE_FROM_BACK :: [3]f32{0.60, 0.30, 0.05} // elbows out by the sides (x mirrored)

Rider_Seat :: struct {
    ready:   bool,
    stirrup: [2]int, // horse joints (0 = its left), -1 = none (an older horse: the irons stay rigid)
    leather: [2]f32, // bar to tread centre (m)
    swing:   f32, // 0..1: the leathers out under the rider's legs
    hand_w:  f32, // 0..1: the hands on the reins (eased in once seated)
    t:       f32, // Ride clip time
    shield:  int, // knight joint "Shield" (the heater on the left forearm), -1 = none
    stats:   struct { frames: int, max_foot_err, max_hand_err: f32 },
}

// The heater shield in the saddle: the reins hand holds it by the horse's
// shoulder, where its point went into the horse and the left thigh (clip
// meter: 13.8 / 9.5 cm). It is tilted out about the horse's length and stood
// off the arm a little, as a shield hung on its guige would ride.
RS_SHIELD_TILT :: f32(0.55) // radians, the point out to the rider's left
RS_SHIELD_OUT :: f32(0.06)  // metres out

// The seated rider's model matrix (rider_matrix while mounted, no transition).
seat_matrix :: proc(g: ^Game) -> linalg.Matrix4f32 {
    ride := &g.of.run.extra.ride.ride
    at := mounted_rider_feet(g, horse_matrix(g))
    tilt, _ := hm_tilt(g)
    r := ve.r3d_quat_mul(ve.r3d_quat_axis_angle({0, 1, 0}, ride.yaw + math.PI), tilt)
    return ve.r3d_trs_matrix(ve.R3D_Trs{t = at, r = r, s = {g.king_scale, g.king_scale, g.king_scale}})
}

@(private="file")
mpos :: proc(m: linalg.Matrix4f32) -> [3]f32 { return {m[0, 3], m[1, 3], m[2, 3]} }

@(private="file")
rs_ik :: proc(model: ^ve.R3D_Model, pose: ^ve.R3D_Model_Pose, upper, lower, end: int, target, pole: [3]f32, keep_end: bool) -> f32 {
    s := &model.skeleton
    ve.r3d_pose_global(s, pose.local[:], pose.global[:])
    end_rot := ve.r3d_trs_from_matrix(pose.global[end]).r
    res := ve.r3d_ik3d_two_bone(s, pose.local[:], pose.global[:], upper, lower, end, target, pole, 1)
    if !res.ok { return 1 }
    if keep_end {
        parent := s.parents[end]
        pq := parent >= 0 ? ve.r3d_trs_from_matrix(pose.global[parent]).r : ve.R3D_QUAT_IDENTITY
        pose.local[end].r = ve.r3d_quat_normalize(ve.r3d_quat_mul(ve.r3d_quat_conj(pq), end_rot))
    }
    ve.r3d_pose_global(s, pose.local[:], pose.global[:])
    return linalg.length(mpos(pose.global[end]) - target)
}

// Called from onfoot_pose after the controller pose (the Ride clip) while riding.
rs_apply :: proc(g: ^Game, dt: f32) {
    rs := &g.rseat
    e := &g.of.run.extra.ride
    m := &g.mmo
    if !g.real_chars || !m.ready || !e.enabled || e.ride.state == .On_Foot || g.horse_back_node < 0 { rs.hand_w = 0; rs.swing = 0; return }
    if rider_down(g) { return }
    if !rs.ready { rs_init(g) }
    model := &g.assets[g.king].model
    pose := &g.king_pose
    s := &model.skeleton
    S := seat_matrix(g)
    inv := linalg.inverse(S)
    hm := horse_matrix(g)
    back := ve.r3d_mat4_transform_point(g.horse_pose.global[g.horse_back_node], {0, 0, 0})
    hp := proc(inv, hm: linalg.Matrix4f32, back, from_back: [3]f32) -> [3]f32 {
        return ve.r3d_mat4_transform_point(inv, ve.r3d_mat4_transform_point(hm, back + from_back))
    }
    hdir := proc(inv, hm: linalg.Matrix4f32, d: [3]f32) -> [3]f32 {
        return linalg.normalize(ve.r3d_mat4_transform_point(inv * hm, d) - ve.r3d_mat4_transform_point(inv * hm, {0, 0, 0}))
    }
    ks := max(g.king_scale, 1e-4)
    rs.stats.frames += 1
    seated := e.ride.state == .Mounted
    // the authored seated clip (the CMU ride retarget) under the controller's generic seat
    if g.clip_king_ride >= 0 {
        rs.t += dt
        ve.r3d_anim_clip_sample(s, &model.clips[g.clip_king_ride], rs.t, true, pose.local[:])
    }
    // the leathers swing out once seated (the near one holds the mounting foot until then)
    rs.swing += ((seated ? f32(1) : 0) - rs.swing) * (1 - math.exp(-dt * 5))
    treads := rs_swing_stirrups(g, rs.swing)
    hfwd := linalg.normalize(ve.r3d_mat4_transform_point(hm, {0, 0, 1}) - ve.r3d_mat4_transform_point(hm, {0, 0, 0}))
    fwd := hdir(inv, hm, {0, 0, 1})
    for side in 0 ..< 2 {
        sx := side == 0 ? f32(1) : f32(-1) // the knight's left leg on the horse's left (+x)
        st := MM_STIRRUP_FROM_BACK
        ankle := hp(inv, hm, back, {sx * st.x, st.y + RS_ANKLE_ABOVE_TREAD, st.z - RS_ANKLE_BEHIND_TREAD})
        if rs.stirrup[side] >= 0 {
            ankle = ve.r3d_mat4_transform_point(inv, treads[side] + {0, RS_ANKLE_ABOVE_TREAD, 0} - hfwd * RS_ANKLE_BEHIND_TREAD)
        }
        pp := RS_KNEE_POLE_FROM_BACK
        pole := hp(inv, hm, back, {sx * pp.x, pp.y, pp.z})
        err := rs_ik(model, pose, m.upper_leg[side], m.lower_leg[side], m.foot[side], ankle, pole, false) * ks
        rs.stats.max_foot_err = max(rs.stats.max_foot_err, err)
        rs_aim_foot(model, pose, m.foot[side], fwd, sx * RS_TOE_OUT, RS_FOOT_SLOPE) // along the horse, heel down
    }
    // the hands, eased in once seated: both on the reins (the sword sheathed), or the
    // reins in the left and a drawn sword upright in the right
    rs.hand_w += ((seated ? f32(1) : 0) - rs.hand_w) * (1 - math.exp(-dt * 6))
    sb := &g.scabbard
    drawn := sb.blade >= 0 && !sb.sheathed
    if rs.hand_w > 0.01 {
        for a in 0 ..< 2 {
            ve.r3d_pose_global(s, pose.local[:], pose.global[:])
            cur := mpos(pose.global[m.wrist[a]])
            ax := a == 0 ? f32(1) : f32(-1)
            hand := RS_REIN_FROM_BACK
            hand.x *= ax
            if a == 1 && drawn { hand = RS_SWORD_HAND_FROM_BACK }
            ep := RS_ELBOW_POLE_FROM_BACK
            goal := hp(inv, hm, back, hand)
            pole := hp(inv, hm, back, {ax * ep.x, ep.y, ep.z})
            err := rs_ik(model, pose, m.upper_arm[a], m.lower_arm[a], m.wrist[a], cur + (goal - cur) * rs.hand_w, pole, true) * ks
            if rs.hand_w > 0.99 { rs.stats.max_hand_err = max(rs.stats.max_hand_err, err) }
        }
        if drawn {
            ve.r3d_pose_global(s, pose.local[:], pose.global[:])
            wp := mpos(pose.global[m.wrist[1]])
            cur := linalg.normalize(ve.r3d_mat4_transform_point(pose.global[sb.blade], sb.blade_tip) - wp)
            want := hdir(inv, hm, linalg.normalize(RS_BLADE_DIR))
            want = linalg.normalize(cur + (want - cur) * rs.hand_w)
            axis := linalg.cross(cur, want)
            if l := linalg.length(axis); l > 1e-5 {
                apply_model_rotation(model, pose, m.wrist[1], axis / l, math.atan2(l, linalg.dot(cur, want)))
            }
        }
    }
    if rs.shield >= 0 && rs.hand_w > 0.01 {
        apply_model_rotation(model, pose, rs.shield, {0, 0, 1}, RS_SHIELD_TILT * rs.hand_w)
        ve.r3d_pose_global(s, pose.local[:], pose.global[:])
        par := s.parents[rs.shield]
        pq := ve.r3d_trs_from_matrix(pose.global[par]).r
        ps := ve.r3d_trs_from_matrix(pose.global[par]).s
        off := ve.r3d_quat_rotate(ve.R3D_Quat{-pq.x, -pq.y, -pq.z, pq.w}, [3]f32{RS_SHIELD_OUT * rs.hand_w / max(g.king_scale, 1e-3), 0, 0})
        pose.local[rs.shield].t += off / max(ps.x, 1e-6)
    }
    ve.r3d_model_pose_finish(pose, model)
}

@(private="file")
rs_init :: proc(g: ^Game) {
    rs := &g.rseat
    rs.ready = true
    rs.shield = ve.r3d_skeleton_find(&g.assets[g.king].model.skeleton, "Shield")
    h := &g.assets[g.horse].model
    hs := &h.skeleton
    names := [2]string{"Stirrup.L", "Stirrup.R"}
    rest := make([]linalg.Matrix4f32, len(hs.rest), context.temp_allocator)
    ve.r3d_pose_global(hs, hs.rest[:], rest)
    back := mpos(rest[g.horse_back_node])
    for side in 0 ..< 2 {
        j := ve.r3d_skeleton_find(hs, names[side])
        rs.stirrup[side] = j
        if j < 0 { continue }
        sx := side == 0 ? f32(1) : f32(-1)
        st := MM_STIRRUP_FROM_BACK
        rs.leather[side] = linalg.length(back + {sx * st.x, st.y, st.z} - mpos(rest[j]))
    }
}

// Swing the stirrup leathers out about the horse's length (weight w) and
// return the tread centres (world).
@(private="file")
rs_swing_stirrups :: proc(g: ^Game, w: f32) -> (treads: [2][3]f32) {
    rs := &g.rseat
    h := &g.assets[g.horse].model
    moved := false
    for side in 0 ..< 2 {
        if rs.stirrup[side] < 0 || w <= 0.001 { continue }
        sx := side == 0 ? f32(1) : f32(-1)
        apply_model_rotation(h, &g.horse_pose, rs.stirrup[side], {0, 0, 1}, sx * RS_STIRRUP_OUT * w)
        moved = true
    }
    if moved { ve.r3d_model_pose_finish(&g.horse_pose, h) }
    hm := horse_matrix(g)
    for side in 0 ..< 2 {
        if rs.stirrup[side] < 0 { continue }
        treads[side] = ve.r3d_mat4_transform_point(hm * g.horse_pose.global[rs.stirrup[side]], {0, rs.leather[side], 0})
    }
    return
}

// Turn the foot (model space) so its ankle-to-toe line points along fwd,
// turned out by `out` (radians, about +y) at the slope `slope` (radians, up +).
@(private="file")
rs_aim_foot :: proc(model: ^ve.R3D_Model, pose: ^ve.R3D_Model_Pose, foot: int, fwd: [3]f32, out, slope: f32) {
    s := &model.skeleton
    ve.r3d_pose_global(s, pose.local[:], pose.global[:])
    toe := -1
    for p, i in s.parents { if p == foot && strings.has_prefix(s.names[i], "Toe") { toe = i; break } }
    if toe < 0 { return }
    cur := linalg.normalize(mpos(pose.global[toe]) - mpos(pose.global[foot]))
    h := ve.r3d_quat_rotate(ve.r3d_quat_axis_angle({0, 1, 0}, out), linalg.normalize([3]f32{fwd.x, 0, fwd.z}))
    want := linalg.normalize(h * math.cos(slope) + [3]f32{0, math.sin(slope), 0})
    axis := linalg.cross(cur, want)
    l := linalg.length(axis)
    if l < 1e-5 { return }
    apply_model_rotation(model, pose, foot, axis / l, math.atan2(l, linalg.dot(cur, want)))
}

// ---------------------------------------------------------------------------
// Scabbard hang and the sheathed sword

SB_FOOT_DIR :: [3]f32{0.16, -0.78, -0.60} // knight model space: out to his left, down, back
SB_SEAT_DIR :: [3]f32{0.36, -0.62, -0.70} // seated: out over the saddle skirt and down the flank
SB_RATE :: f32(9)
SB_SHEATHED_DIST :: f32(0.02) // a clip holds the blade this close to the scabbard joint: sheathed
SB_SHEATHED_CLIPS :: [?]string{"Idle", "Walk", "Run", "Mount", "Dismount", "Ride", "GetUp_Back", "GetUp_Front"}

Scabbard :: struct {
    ready:     bool,
    joint:     int, // "sword" (the scabbard), -1 = none
    blade:     int, // "Blade" (the sword, under the right wrist), -1 = none
    tip:       [3]f32, // the scabbard's far end in its joint's frame
    blade_tip: [3]f32, // the blade's point in the Blade joint's frame
    sheathed:  bool, // this frame's clip pose has the sword in the scabbard
    clips_sheathed: bool, // the clips this game plays on the knight all hold it there
    dir:       [3]f32, // smoothed hang direction (world)
    have:      bool,
}

@(private="file")
sb_far_point :: proc(model: ^ve.R3D_Model, joint: int, rest: []linalg.Matrix4f32, prim_key: string) -> (local: [3]f32, ok: bool) {
    G := rest[joint]
    anchor := mpos(G)
    far, best := [3]f32{}, f32(-1)
    for &p in model.prims {
        if p.lod != 0 || !strings.contains(p.name, prim_key) { continue }
        for v in p.vertices { if d := linalg.length(v.pos - anchor); d > best { best = d; far = v.pos } }
    }
    if best < 0.1 { return }
    return ve.r3d_mat4_transform_point(linalg.inverse(G), far), true
}

@(private="file")
sb_init :: proc(g: ^Game) {
    sb := &g.scabbard
    sb.ready = true
    model := &g.assets[g.king].model
    s := &model.skeleton
    sb.joint = ve.r3d_skeleton_find(s, "sword")
    sb.blade = ve.r3d_skeleton_find(s, "Blade")
    rest := make([]linalg.Matrix4f32, len(s.rest), context.temp_allocator)
    ve.r3d_pose_global(s, s.rest[:], rest)
    ok: bool
    if sb.joint >= 0 {
        if sb.tip, ok = sb_far_point(model, sb.joint, rest, "Scabbard"); !ok { sb.joint = -1 }
    }
    if sb.blade >= 0 {
        if sb.blade_tip, ok = sb_far_point(model, sb.blade, rest, "Type_Xiiia"); !ok { sb.blade = -1 }
    }
    if sb.joint < 0 || sb.blade < 0 { return }
    // sheathed in every clip played here: the blade on the scabbard joint at the start, middle and end
    local := make([]ve.R3D_Trs, len(s.rest), context.temp_allocator)
    glob := make([]linalg.Matrix4f32, len(s.rest), context.temp_allocator)
    sb.clips_sheathed = true
    for name in SB_SHEATHED_CLIPS {
        c := ve.r3d_anim_find_clip(model.clips[:], name)
        if c < 0 { continue }
        for u in ([]f32{0, 0.5, 1}) {
            ve.r3d_anim_clip_sample(s, &model.clips[c], u * model.clips[c].duration, false, local)
            ve.r3d_pose_global(s, local, glob)
            if linalg.length(mpos(glob[sb.blade]) - mpos(glob[sb.joint])) > SB_SHEATHED_DIST { sb.clips_sheathed = false }
        }
    }
}

// Right after the clip pose: is the sword in the scabbard this frame? (The
// clips templar_valley plays on this knight, locomotion, Mount, Ride and the
// get-ups, all carry it sheathed; checked once on the clip data.)
sb_begin :: proc(g: ^Game) {
    sb := &g.scabbard
    if !g.real_chars { return }
    if !sb.ready { sb_init(g) }
    sb.sheathed = sb.joint >= 0 && sb.blade >= 0 && sb.clips_sheathed && !fd_drawn(g) // drawn for a bout on foot (foot_duel.odin)
}

// After the body pose (on foot, climbing or seated); not while the ragdoll has him.
sb_apply :: proc(g: ^Game, dt: f32) {
    sb := &g.scabbard
    if !g.real_chars || !sb.ready || sb.joint < 0 { return }
    if rider_down(g) { sb.have = false; return }
    model := &g.assets[g.king].model
    pose := &g.king_pose
    s := &model.skeleton
    rm := rider_matrix(g)
    w := g.rseat.swing
    want_m := linalg.normalize(linalg.normalize(SB_FOOT_DIR) * (1 - w) + linalg.normalize(SB_SEAT_DIR) * w)
    want := linalg.normalize(ve.r3d_mat4_transform_point(rm, want_m) - ve.r3d_mat4_transform_point(rm, {0, 0, 0}))
    if !sb.have { sb.dir = want; sb.have = true }
    sb.dir = linalg.normalize(sb.dir + (want - sb.dir) * (1 - math.exp(-dt * SB_RATE)))
    inv := linalg.inverse(rm)
    dir_m := linalg.normalize(ve.r3d_mat4_transform_point(inv, sb.dir) - ve.r3d_mat4_transform_point(inv, {0, 0, 0}))
    ve.r3d_pose_global(s, pose.local[:], pose.global[:])
    G := pose.global[sb.joint]
    cur := linalg.normalize(ve.r3d_mat4_transform_point(G, sb.tip) - mpos(G))
    axis := linalg.cross(cur, dir_m)
    if l := linalg.length(axis); l > 1e-5 {
        apply_model_rotation(model, pose, sb.joint, axis / l, math.atan2(l, linalg.dot(cur, dir_m)))
        ve.r3d_pose_global(s, pose.local[:], pose.global[:])
    }
    // on the horse or climbing it swings clear of the saddle and the croup (mount_push.odin)
    if sb.sheathed { mp_give(g, MP_SCABBARD, MP_SCABBARD + 1, g.mounted || g.mmo.use_m ? 1 : 0, dt) }
    // the sheathed sword back into the scabbard (its rest frame is the scabbard joint's)
    if sb.sheathed && sb.blade >= 0 {
        ve.r3d_pose_global(s, pose.local[:], pose.global[:])
        parent := s.parents[sb.blade]
        pose.local[sb.blade] = ve.r3d_trs_from_matrix(linalg.inverse(pose.global[parent]) * pose.global[sb.joint])
    }
    ve.r3d_model_pose_finish(pose, model)
}

// ---------------------------------------------------------------------------
// Arms clear of the armour on foot. The mocap arms swing close to the body;
// with the plate elbow cops and the faulds of the armour the elbows and
// forearms passed into the waist (about 5 cm, the clip meter's arms/torso).
// The upper arms are carried a little out from the sides.

KA_ABDUCT :: f32(0.16) // radians

ka_apply :: proc(g: ^Game) {
    m := &g.mmo
    if !g.real_chars || !m.ready || g.mounted || rider_down(g) { return }
    model := &g.assets[g.king].model
    for a in 0 ..< 2 {
        sx := a == 0 ? f32(1) : f32(-1) // the left arm out toward +x
        apply_model_rotation(model, &g.king_pose, m.upper_arm[a], {0, 0, 1}, sx * KA_ABDUCT)
    }
    ve.r3d_model_pose_finish(&g.king_pose, model)
}

// ---------------------------------------------------------------------------
// The surcoat's back panels (templar_gear.py: the Skirt.L / Skirt.R hinges at
// the back of the waist). On foot each swings with its thigh (SK_FOLLOW of the
// thigh's swing fore and aft); in the saddle, where following the thighs took
// them down into the saddle and the croup (clip meter 26 cm), they are lifted
// back to lie over the croup instead (eased with the stirrups, rs.swing).
// ---------------------------------------------------------------------------

SK_FOLLOW :: f32(0.8)
SK_SEAT_LIFT :: f32(1.2) // radians back from hanging
// The rest of the skirt follows the thighs through SkirtFront.L / .R (children of the thighs, pivot at
// the hip). While climbing, the stirrup leg's thigh is lifted toward the horse and took the front of
// the skirt into the flank (clip meter 27 cm): that much of the thigh's lift is taken back, so the
// skirt hangs from the waist more. In the saddle the front is lifted a little over the pommel.
SKF_CLIMB_UNDO :: f32(0.6)
SKF_SEAT_LIFT :: f32(0.0) // radians forward-up

Skirt :: struct {
    ready:  bool,
    hinge:  [2]int, // Skirt.L, Skirt.R
    front:  [2]int, // SkirtFront.L, SkirtFront.R (-1: an older knight, the skirt on the thighs)
    ul, ll: [2]int, // UpperLeg, LowerLeg
    rest:   [2]f32, // thigh swing in the rest pose
}

@(private="file")
sk_thigh_angle :: proc(global: []linalg.Matrix4f32, ul, ll: [2]int, side: int) -> f32 {
    lat := linalg.normalize0(mpos(global[ul[0]]) - mpos(global[ul[1]]))
    up := [3]f32{0, 1, 0}
    fwd := linalg.normalize0(linalg.cross(lat, up))
    d := mpos(global[ll[side]]) - mpos(global[ul[side]])
    return math.atan2(linalg.dot(d, fwd), -linalg.dot(d, up))
}

sk_apply :: proc(g: ^Game, dt: f32) {
    sk := &g.skirt
    if !g.real_chars || rider_down(g) { return }
    model := &g.assets[g.king].model
    s := &model.skeleton
    if !sk.ready {
        sk.ready = true
        sk.hinge = {ve.r3d_skeleton_find(s, "Skirt.L"), ve.r3d_skeleton_find(s, "Skirt.R")}
        sk.ul = {ve.r3d_skeleton_find(s, "UpperLeg.L"), ve.r3d_skeleton_find(s, "UpperLeg.R")}
        sk.ll = {ve.r3d_skeleton_find(s, "LowerLeg.L"), ve.r3d_skeleton_find(s, "LowerLeg.R")}
        sk.front = {ve.r3d_skeleton_find(s, "SkirtFront.L"), ve.r3d_skeleton_find(s, "SkirtFront.R")}
        if sk.hinge[0] < 0 || sk.ul[0] < 0 || sk.ll[0] < 0 || sk.ul[1] < 0 || sk.ll[1] < 0 { sk.hinge = {-1, -1}; return }
        rest := make([]linalg.Matrix4f32, len(s.rest), context.temp_allocator)
        ve.r3d_pose_global(s, s.rest[:], rest)
        for side in 0 ..< 2 { sk.rest[side] = sk_thigh_angle(rest, sk.ul, sk.ll, side) }
    }
    if sk.hinge[0] < 0 { return }
    pose := &g.king_pose
    ve.r3d_pose_global(s, pose.local[:], pose.global[:])
    lat := linalg.normalize0(mpos(pose.global[sk.ul[0]]) - mpos(pose.global[sk.ul[1]]))
    seat := max(g.rseat.swing, g.mgear.lift)
    for side in 0 ..< 2 {
        a := sk_thigh_angle(pose.global[:], sk.ul, sk.ll, side) - sk.rest[side]
        // forward is a negative turn about the hip line (+x, the left); the lift a positive one
        ang := -SK_FOLLOW * (1 - seat) * a + SK_SEAT_LIFT * seat
        apply_model_rotation(model, pose, sk.hinge[side], lat, ang)
        if sk.front[side] >= 0 {
            fa := g.mgear.climb * SKF_CLIMB_UNDO * max(a, 0) - SKF_SEAT_LIFT * seat
            if abs(fa) > 1e-4 { apply_model_rotation(model, pose, sk.front[side], lat, fa) }
        }
    }
    // on the horse (or climbing) the front of the skirt gives where it meets the saddle and the flank
    if sk.front[0] >= 0 && sk.front[1] >= 0 { mp_give(g, 0, MP_HINGES, g.mounted || g.mmo.use_m ? 1 : 0, dt) }
    ve.r3d_model_pose_finish(pose, model)
}
