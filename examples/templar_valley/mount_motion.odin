package templar_valley

// ============================================================================
// Mount / dismount for the realistic knight (render side, on-foot / ride mode).
//
// The ride controller (src/core/ride3d.odin) only moves the rider's capsule
// from the ground to the seat (and back) over ride.mount_s / dismount_s. This
// draws a real climb on top of it, from the horse's near (left) side:
//   mount:    walk to the stirrup and face the flank; the CMU step-up (Mount
//             clip: left foot up, push off the right) with the left foot
//             IK-placed in the stirrup and the hands on the withers and the
//             cantle; the body lifted onto the stirrup; the right leg swung
//             over the croup while turning to the front; settle into the seat.
//   dismount: hands to withers / cantle, the right leg swung back over, the
//             step-up played backwards (down out of the stirrup), two steps
//             back to the ride controller's landing point.
// The lengths are set on the ride before the interact so the sim and the
// drawing agree (approach time from the distance to the stirrup). From the
// off side the same climb is drawn mirrored (the rig is left/right symmetric);
// a landing behind the horse keeps the old straight interpolation.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import ve "../../src/core"

// horse model space (+z head, +x the horse's left), from the "Back" joint;
// the stirrup tread and the saddle measured on the tack in the asset build
MM_DEBUG :: #config(MM_DEBUG, false)

MM_STIRRUP_FROM_BACK :: [3]f32{0.37, -0.28, 0.22}
MM_WITHERS_FROM_BACK :: [3]f32{0.10, 0.44, 0.56} // left hand: on the crest, ahead of the pommel
MM_CANTLE_FROM_BACK :: [3]f32{0.12, 0.54, -0.06} // right hand: over the cantle
// where the Mount clip puts the left foot on its step (knight model space)
MM_CLIP_STEP_FOOT :: [3]f32{0.05, 0.43, 0.53}
MM_SWING_S :: f32(0.6)
MM_SETTLE_S :: f32(0.3)
MM_PREP_S :: f32(0.35) // dismount: hands to the saddle before the swing
MM_BACK_S :: f32(0.8) // dismount: steps back to the landing point

Mount_Motion :: struct {
    ready:      bool,
    clip_mount, clip_walk, clip_idle, clip_back: int,
    upper_leg, lower_leg, foot, upper_arm, lower_arm, wrist: [2]int, // 0 = left
    torso:      int,
    a, b, c, seat: [dynamic]ve.R3D_Trs,
    partner:    [dynamic]int, // left/right mirror joint
    m:          linalg.Matrix4f32, // rider model matrix this frame (rider_matrix)
    use_m:      bool,
    foot_face:  f32, // the last on-foot facing (g.of.face) before a mount
    walk_t:     f32,
    prev_root:  [3]f32,
    state:      ve.R3D_Ride_State,
    near_side:  bool, // drawn (false: a landing behind the horse)
    side:       f32, // +1 the horse's left (near side), -1 its right
    approach_s: f32, // mount: walk-in time (ride.mount_s minus the climb)
    stats:      struct { mounts, dismounts, off_side: int, max_foot_err, max_hand_err: f32 },
}

mm_init :: proc(g: ^Game) {
    m := &g.mmo
    model := &g.assets[g.king].model
    s := &model.skeleton
    m.clip_mount = ve.r3d_anim_find_clip(model.clips[:], "Mount")
    m.clip_walk = ve.r3d_anim_find_clip(model.clips[:], "Walk")
    m.clip_idle = ve.r3d_anim_find_clip(model.clips[:], "Idle")
    m.clip_back = ve.r3d_anim_find_clip(model.clips[:], "Run_Back")
    side := [2]string{"L", "R"}
    for i in 0 ..< 2 {
        m.upper_leg[i] = ve.r3d_skeleton_find(s, fmt.tprintf("UpperLeg.%s", side[i]))
        m.lower_leg[i] = ve.r3d_skeleton_find(s, fmt.tprintf("LowerLeg.%s", side[i]))
        m.foot[i] = ve.r3d_skeleton_find(s, fmt.tprintf("Foot.%s", side[i]))
        m.upper_arm[i] = ve.r3d_skeleton_find(s, fmt.tprintf("UpperArm.%s", side[i]))
        m.lower_arm[i] = ve.r3d_skeleton_find(s, fmt.tprintf("LowerArm.%s", side[i]))
        m.wrist[i] = ve.r3d_skeleton_find(s, fmt.tprintf("Wrist.%s", side[i]))
    }
    m.torso = ve.r3d_skeleton_find(s, "Torso")
    ok := m.clip_mount >= 0 && m.clip_walk >= 0 && m.clip_idle >= 0 && m.clip_back >= 0 && m.torso >= 0
    for i in 0 ..< 2 {
        ok = ok && m.upper_leg[i] >= 0 && m.lower_leg[i] >= 0 && m.foot[i] >= 0 && m.upper_arm[i] >= 0 && m.lower_arm[i] >= 0 && m.wrist[i] >= 0
    }
    if !ok { return }
    n := len(s.rest)
    resize(&m.a, n)
    resize(&m.b, n)
    resize(&m.c, n)
    resize(&m.partner, n)
    for i in 0 ..< n {
        m.partner[i] = i
        nm := s.names[i]
        if len(nm) > 2 && (nm[len(nm) - 2:] == ".L" || nm[len(nm) - 2:] == ".R") {
            other := fmt.tprintf("%s.%s", nm[:len(nm) - 2], nm[len(nm) - 1:] == "L" ? "R" : "L")
            if j := ve.r3d_skeleton_find(s, other); j >= 0 { m.partner[i] = j }
        }
    }
    resize(&m.seat, n)
    m.ready = true
}

@(private="file")
mpos :: proc(m: linalg.Matrix4f32) -> [3]f32 { return {m[0, 3], m[1, 3], m[2, 3]} }

@(private="file")
smooth :: proc(x: f32) -> f32 {
    u := clamp(x, 0, 1)
    return u * u * (3 - 2 * u)
}

@(private="file")
ramp :: proc(x, a, b: f32) -> f32 { return smooth((x - a) / max(b - a, 1e-5)) }

// Horse frame for the transition: world axes (horizontal), the Back joint and
// the seat matrix the ride path draws the mounted rider with.
@(private="file")
Mm_Frame :: struct {
    hm:      linalg.Matrix4f32,
    x, z:    [3]f32, // horse left, horse forward (world, horizontal, unit)
    back:    [3]f32, // Back joint (horse model space)
    ground:  f32,
    seat_m:  linalg.Matrix4f32,
    seat:    [3]f32,
    seat_yaw: f32,
    side:    f32,
}

@(private="file")
mm_frame :: proc(g: ^Game, h: ^ve.R3D_Horse) -> (f: Mm_Frame) {
    f.hm = horse_matrix(g)
    yaw := h.yaw + math.PI
    f.z = {math.sin(yaw), 0, math.cos(yaw)}
    f.x = {f.z.z, 0, -f.z.x}
    f.back = ve.r3d_mat4_transform_point(g.horse_pose.global[g.horse_back_node], {0, 0, 0})
    f.ground = h.pos.y
    f.seat = mounted_rider_feet(g, f.hm)
    tilt, _ := hm_tilt(g)
    ride := &g.of.run.extra.ride.ride
    f.seat_yaw = ride.yaw + math.PI
    r := ve.r3d_quat_mul(ve.r3d_quat_axis_angle({0, 1, 0}, f.seat_yaw), tilt)
    f.seat_m = ve.r3d_trs_matrix(ve.R3D_Trs{t = f.seat, r = r, s = {g.king_scale, g.king_scale, g.king_scale}})
    return
}

@(private="file")
mm_horse_point :: proc(f: Mm_Frame, from_back: [3]f32) -> [3]f32 {
    p := from_back
    p.x *= f.side
    return ve.r3d_mat4_transform_point(f.hm, f.back + p)
}

// The knight faces the flank (its left toward the horse's head); the standing
// spot puts the clip's stepping foot on the stirrup.
@(private="file")
mm_stand :: proc(g: ^Game, f: Mm_Frame) -> (spot: [3]f32, yaw: f32, stirrup: [3]f32) {
    stirrup = mm_horse_point(f, MM_STIRRUP_FROM_BACK)
    face := -f.x * f.side
    yaw = math.atan2(face.x, face.z)
    ks := g.king_scale
    // the stepping foot sits a little toward the horse's head (mirrored: same)
    spot = stirrup - face * (MM_CLIP_STEP_FOOT.z * ks + 0.06) - f.z * MM_CLIP_STEP_FOOT.x * ks
    spot.y = f.ground
    return
}

// Lengths of the next transition, set every frame while it could start.
mm_plan :: proc(g: ^Game) {
    m := &g.mmo
    e := &g.of.run.extra.ride
    if !m.ready || !e.enabled { return }
    ride := &e.ride
    h := e.keeper.horse
    if h == nil { return }
    if ride.state == .On_Foot {
        f := mm_frame(g, h)
        k := g.of.run.kcc.pos
        from := k - h.pos
        f.side = linalg.dot([3]f32{from.x, 0, from.z}, f.x) >= 0 ? 1 : -1
        spot, _, _ := mm_stand(g, f)
        d := linalg.length([2]f32{spot.x - k.x, spot.z - k.z})
        m.approach_s = clamp(d / 1.1 + 0.45, 0.6, 2.4)
        ride.mount_s = m.approach_s + mm_clip_len(g) + MM_SWING_S + MM_SETTLE_S
    }
    if ride.state == .Mounted {
        ride.dismount_s = MM_PREP_S + MM_SWING_S + mm_clip_len(g) + MM_BACK_S
    }
}

@(private="file")
mm_clip_len :: proc(g: ^Game) -> f32 {
    return g.assets[g.king].model.clips[g.mmo.clip_mount].duration
}

// Two-bone IK of an arm or leg to a world target (the end joint keeps its
// animated world rotation). Returns the miss distance in metres.
@(private="file")
mm_ik :: proc(g: ^Game, model: ^ve.R3D_Model, upper, lower, end: int, target: [3]f32, w: f32, fallback: [3]f32, pole_bias := [3]f32{}) -> f32 {
    pose := &g.king_pose
    s := &model.skeleton
    ve.r3d_pose_global(s, pose.local[:], pose.global[:])
    inv := linalg.inverse(g.mmo.m)
    t := ve.r3d_mat4_transform_point(inv, target)
    if w > 0.001 {
        u, l, e := mpos(pose.global[upper]), mpos(pose.global[lower]), mpos(pose.global[end])
        mid := (u + e) * 0.5
        bend := l - mid
        if linalg.length(bend) < 0.02 { bend = fallback * 0.05 }
        pole := l + bend * 4
        if pole_bias != {} { // a world-space push on the knee / elbow direction
            pole = ve.r3d_mat4_transform_point(inv, ve.r3d_mat4_transform_point(g.mmo.m, pole) + pole_bias)
        }
        end_rot := ve.r3d_trs_from_matrix(pose.global[end]).r
        res := ve.r3d_ik3d_two_bone(s, pose.local[:], pose.global[:], upper, lower, end, t, pole, w)
        if res.ok {
            parent := s.parents[end]
            pq := parent >= 0 ? ve.r3d_trs_from_matrix(pose.global[parent]).r : ve.R3D_QUAT_IDENTITY
            want := ve.r3d_quat_normalize(ve.r3d_quat_mul(ve.r3d_quat_conj(pq), end_rot))
            pose.local[end].r = ve.r3d_quat_slerp(pose.local[end].r, want, w)
            ve.r3d_pose_global(s, pose.local[:], pose.global[:])
        }
    }
    if w < 0.99 { return 0 }
    return linalg.length(mpos(pose.global[end]) - t) * g.king_scale
}

@(private="file")
mm_yaw_lerp :: proc(a, b, u: f32) -> f32 { return a + ve.r3d_wrap_pi(b - a) * u }

@(private="file")
mm_matrix :: proc(g: ^Game, root: [3]f32, yaw: f32) -> linalg.Matrix4f32 {
    return ve.r3d_trs_matrix(ve.R3D_Trs{t = root, r = ve.r3d_quat_axis_angle({0, 1, 0}, yaw), s = {g.king_scale, g.king_scale, g.king_scale}})
}

// Blend two model matrices (rotation slerp, translation lerp; same scale).
@(private="file")
mm_matrix_blend :: proc(a, b: linalg.Matrix4f32, u: f32) -> linalg.Matrix4f32 {
    ta, tb := ve.r3d_trs_from_matrix(a), ve.r3d_trs_from_matrix(b)
    return ve.r3d_trs_matrix(ve.R3D_Trs{t = ta.t + (tb.t - ta.t) * u, r = ve.r3d_quat_slerp(ta.r, tb.r, u), s = ta.s})
}

// The step-up clip, mirrored for the off side.
@(private="file")
mm_sample_mount :: proc(g: ^Game, t: f32, out: []ve.R3D_Trs) {
    m := &g.mmo
    if m.side > 0 {
        mm_sample(g, m.clip_mount, t, false, out)
        return
    }
    mm_sample(g, m.clip_mount, t, false, m.c[:])
    for i in 0 ..< len(out) {
        x := m.c[m.partner[i]]
        out[i] = {t = {-x.t.x, x.t.y, x.t.z}, r = {x.r.x, -x.r.y, -x.r.z, x.r.w}, s = x.s}
    }
}

@(private="file")
mm_sample :: proc(g: ^Game, clip: int, t: f32, loop: bool, out: []ve.R3D_Trs) {
    model := &g.assets[g.king].model
    ve.r3d_anim_clip_sample(&model.skeleton, &model.clips[clip], t, loop, out)
}

// The step-up lift: the clip steps onto a low block, the stirrup is higher.
@(private="file")
mm_lift :: proc(g: ^Game, f: Mm_Frame, stirrup: [3]f32, clip_t: f32) -> f32 {
    full := stirrup.y - f.ground - MM_CLIP_STEP_FOOT.y * g.king_scale + 0.07
    return max(full, 0) * ramp(clip_t, 0.78, 1.25)
}

// Right leg over the croup while turning (bump 0..1), the torso over the saddle.
@(private="file")
mm_swing_pose :: proc(g: ^Game, model: ^ve.R3D_Model, bump: f32) {
    if bump <= 0.001 { return }
    m := &g.mmo
    far := m.side > 0 ? 1 : 0
    apply_model_rotation(model, &g.king_pose, m.upper_leg[far], {1, 0, 0}, math.to_radians(f32(55)) * bump)
    apply_model_rotation(model, &g.king_pose, m.upper_leg[far], {0, 0, 1}, -m.side * math.to_radians(f32(60)) * bump)
    apply_model_rotation(model, &g.king_pose, m.lower_leg[far], {1, 0, 0}, math.to_radians(f32(25)) * bump)
    apply_model_rotation(model, &g.king_pose, m.torso, {1, 0, 0}, math.to_radians(f32(28)) * bump)
}

// Called from onfoot_pose after the controller pose is evaluated.
mm_update :: proc(g: ^Game, dt: f32) {
    m := &g.mmo
    m.use_m = false
    e := &g.of.run.extra.ride
    if !m.ready || !e.enabled || g.horse_back_node < 0 { return }
    ride := &e.ride
    h := e.keeper.horse
    if h == nil { return }
    state := ride.state
    entered := state != m.state
    m.state = state
    if state != .Mounting && state != .Dismounting {
        if state == .On_Foot { m.foot_face = g.of.face }
        mp_reset(g)
        return
    }
    f := mm_frame(g, h)
    if entered {
        if state == .Mounting {
            from := ride.transition_from - h.pos
            m.side = linalg.dot([3]f32{from.x, 0, from.z}, f.x) >= 0 ? 1 : -1
            m.near_side = true
            m.stats.mounts += 1
            m.walk_t = 0
            m.prev_root = ride.transition_from
        } else {
            l := ride.landing - h.pos
            lateral := linalg.dot([3]f32{l.x, 0, l.z}, f.x)
            m.side = lateral >= 0 ? 1 : -1
            m.near_side = abs(lateral) > 0.3
            m.stats.dismounts += 1
            m.walk_t = 0
        }
        if !m.near_side { m.stats.off_side += 1 }
    }
    if !m.near_side { return } // rider_matrix's straight interpolation
    f.side = m.side
    spot, face_yaw, stirrup := mm_stand(g, f)
    if entered && state == .Dismounting { m.prev_root = spot }
    when MM_DEBUG {
        if entered { fmt.printfln("MMDBG %v side=%.0f horse=%v yaw=%.2f from=%v spot=%v stirrup=%v fx=%v", state, m.side, h.pos, h.yaw, ride.transition_from, spot, stirrup, f.x) }
    }
    model := &g.assets[g.king].model
    copy(m.seat[:], g.king_pose.local[:])
    pose := &g.king_pose
    t := ride.transition_s
    clip_len := mm_clip_len(g)
    walk_speed := max(g.of.run.extra.anim.controller.config.walk_stride_speed, 0.3)
    foot_w, hand_w: [2]f32
    bump: f32
    push_w: f32 // the collision proxy (mount_push.odin): on while he stands in the stirrup or swings over
    if state == .Mounting {
        ta := m.approach_s
        tc := ta + clip_len
        ts := tc + MM_SWING_S
        start_yaw := math.PI / 2 - m.foot_face
        switch {
        case t < ta:
            u := t / max(ta, 1e-3)
            k := smooth(u)
            root := ride.transition_from + (spot - ride.transition_from) * k
            yaw := mm_yaw_lerp(start_yaw, face_yaw, smooth(u * 1.4))
            m.m = mm_matrix(g, root, yaw)
            sp := linalg.length([2]f32{root.x - m.prev_root.x, root.z - m.prev_root.z}) / max(dt, 1e-4)
            m.prev_root = root
            m.walk_t += dt * sp / walk_speed
            mm_sample(g, m.clip_idle, t, true, m.a[:])
            mm_sample(g, m.clip_walk, m.walk_t * model.clips[m.clip_walk].duration, true, m.b[:])
            ve.r3d_pose_blend(m.a[:], m.b[:], clamp(sp / 0.9, 0, 1), pose.local[:])
            // ease into the step-up's crouch over the last quarter
            pre := ramp(u, 0.75, 1)
            if pre > 0 {
                mm_sample_mount(g, 0, m.a[:])
                ve.r3d_pose_blend(pose.local[:], m.a[:], pre, pose.local[:])
            }
            hand_w = {pre, pre} // the hands reach for the withers and the cantle as he steps in
            push_w = ramp(u, 0.5, 1)
        case t < tc:
            ct := t - ta
            lift := mm_lift(g, f, stirrup, ct)
            m.m = mm_matrix(g, spot + {0, lift, 0}, face_yaw)
            mm_sample_mount(g, ct, pose.local[:])
            foot_w[0] = ramp(ct, 0.18, 0.5)
            // the hands go to the withers and the cantle from the start (the clip's own reach
            // passes through the horse)
            hand_w = {ramp(ct, 0.0, 0.3), ramp(ct, 0.0, 0.35)}
            push_w = 1
        case t < ts:
            w := smooth((t - tc) / MM_SWING_S)
            bump = math.sin(math.PI * w)
            lift := mm_lift(g, f, stirrup, clip_len)
            from := mm_matrix(g, spot + {0, lift, 0}, face_yaw)
            mid := mm_matrix_blend(from, f.seat_m, w)
            m.m = mid
            m.m[1, 3] += 0.18 * bump
            mm_sample_mount(g, clip_len, m.a[:])
            ve.r3d_pose_blend(m.a[:], m.seat[:], w, pose.local[:])
            foot_w[0] = 1 - ramp(w, 0.6, 1)
            hand_w = {1 - ramp(w, 0.55, 1), 1 - ramp(w, 0.15, 0.5)}
            push_w = 1 - ramp(w, 0.55, 1)
        case:
            u := clamp((t - ts) / MM_SETTLE_S, 0, 1)
            m.m = f.seat_m
            m.m[1, 3] -= 0.035 * math.sin(math.PI * u)
            copy(pose.local[:], m.seat[:])
        }
    } else {
        tb := MM_PREP_S
        tc := tb + MM_SWING_S
        td := tc + clip_len
        switch {
        case t < tb:
            u := smooth(t / MM_PREP_S)
            m.m = f.seat_m
            copy(pose.local[:], m.seat[:])
            hand_w = {u, u}
            foot_w[0] = u
        case t < tc:
            w := smooth((t - tb) / MM_SWING_S)
            bump = math.sin(math.PI * w)
            lift := mm_lift(g, f, stirrup, clip_len)
            to := mm_matrix(g, spot + {0, lift, 0}, face_yaw)
            m.m = mm_matrix_blend(f.seat_m, to, w)
            m.m[1, 3] += 0.18 * bump
            mm_sample_mount(g, clip_len, m.a[:])
            ve.r3d_pose_blend(m.seat[:], m.a[:], w, pose.local[:])
            foot_w[0] = 1
            hand_w = {1, 1}
            push_w = ramp(w, 0, 0.45)
        case t < td:
            ct := clip_len - (t - tc) // the step-up backwards
            lift := mm_lift(g, f, stirrup, ct)
            m.m = mm_matrix(g, spot + {0, lift, 0}, face_yaw)
            mm_sample_mount(g, ct, pose.local[:])
            foot_w[0] = ramp(ct, 0.18, 0.5)
            hand_w = {ramp(ct, 0.0, 0.3), ramp(ct, 0.0, 0.35)}
            push_w = 1
            m.prev_root = spot
            m.walk_t = 0
        case:
            u := clamp((t - td) / MM_BACK_S, 0, 1)
            k := smooth(u)
            root := spot + (ride.landing - spot) * k
            m.m = mm_matrix(g, root, face_yaw)
            sp := linalg.length([2]f32{root.x - m.prev_root.x, root.z - m.prev_root.z}) / max(dt, 1e-4)
            m.prev_root = root
            m.walk_t += dt * sp / walk_speed
            mm_sample_mount(g, 0, m.a[:])
            mm_sample(g, m.clip_back, m.walk_t * model.clips[m.clip_back].duration, true, m.b[:])
            ve.r3d_pose_blend(m.a[:], m.b[:], ramp(u, 0, 0.3) * (1 - ramp(u, 0.75, 1)), pose.local[:])
            mm_sample(g, m.clip_idle, t, true, m.b[:])
            ve.r3d_pose_blend(pose.local[:], m.b[:], ramp(u, 0.6, 1), pose.local[:])
            push_w = 1 - ramp(u, 0.2, 0.7)
            // the on-foot facing after the landing: toward the horse
            g.of.face = math.PI / 2 - face_yaw
            g.of.run.facing = g.of.face
        }
    }
    m.use_m = true
    ve.r3d_model_pose_finish(pose, model)
    mm_swing_pose(g, model, bump)
    near := m.side > 0 ? 0 : 1
    // out of the horse (the collision proxy), before the stirrup foot and the hands go onto it
    if push_w > 0 || linalg.length(g.mpush.push) > 1e-3 {
        p := mp_solve(g, m.m, near, push_w, dt)
        m.m[0, 3] += p.x; m.m[1, 3] += p.y; m.m[2, 3] += p.z
    }
    // feet and hands
    ankle := stirrup + {0, 0.08, 0} - (-f.x * m.side) * 0.07
    // the knee of the stirrup leg toward the horse's head and out along the flap, not into the saddle
    knee_bias := f.x * m.side * 0.5 + f.z * 0.35
    err := mm_ik(g, model, m.upper_leg[near], m.lower_leg[near], m.foot[near], ankle, foot_w[0], {0, 0, 1}, knee_bias)
    m.stats.max_foot_err = max(m.stats.max_foot_err, err)
    grips := [2][3]f32{mm_horse_point(f, MM_WITHERS_FROM_BACK), mm_horse_point(f, MM_CANTLE_FROM_BACK)}
    for k in 0 ..< 2 {
        i := k == 0 ? near : 1 - near // the near hand on the withers, the other on the cantle
        herr := mm_ik(g, model, m.upper_arm[i], m.lower_arm[i], m.wrist[i], grips[k] + {0, 0.04, 0}, hand_w[k], {0, 0, -1})
        m.stats.max_hand_err = max(m.stats.max_hand_err, herr)
    }
    ve.r3d_model_pose_finish(pose, model)
}

mm_report :: proc(g: ^Game) {
    m := &g.mmo
    if !m.ready || m.stats.mounts + m.stats.dismounts == 0 { return }
    fmt.printfln("MOUNT mounts=%d dismounts=%d off_side=%d max_stirrup_err=%.3fm max_hand_err=%.3fm", m.stats.mounts, m.stats.dismounts, m.stats.off_side, m.stats.max_foot_err, m.stats.max_hand_err)
}
