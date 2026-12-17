package templar_valley

// On-foot foot-slide meter for the showcase (KNIGHT line). Each foot has two
// contact points, the heel and the toe joint. A point is down while it is
// within KF_PLANT_H of the ground under it and nearly still vertically; a foot
// is planted while either point is down on two frames in a row, and its slide
// is the smaller travel of its down points (a foot rolling over the toes keeps
// the toe still while the heel lifts: that is not a slide).

import "core:fmt"
import "core:math"
import "core:math/linalg"
import ve "../../src/core"

KF_PLANT_H :: f32(0.05) // contact point height above the ground when down
KF_SLIP_M :: f32(0.004) // per 60 Hz frame (0.24 m/s)
KF_DEBUG :: #config(KF_DEBUG, false)

Knight_Feet :: struct {
    joints:   [2][2]int, // [foot][heel, toe]
    prev:     [2][2][3]f32,
    prev_h:   [2][2]f32,
    down:     [2][2]bool,
    frames, planted_frames, slipping: int,
    max_slide, max_sink, sum_slide: f32,
    // step symmetry: touchdowns (a foot down after >= KF_MIN_SWING_S in the air)
    hips:       int,
    d1, d2:     [2]f32, // heel lead over the hips along the travel, last two frames
    have:       int,
    last_peak:  [2]int,
    last_foot:  int, // foot of the last strike, -1 none
    last_frame: int,
    last_speed: f32,
    gait:       [2]Kf_Gait, // walk, run
}

KF_MIN_SWING_S :: f32(0.15)
KF_RUN_SPEED :: f32(3.0) // strikes at or above this speed count as run steps

// Steps at a steady speed. n / time: [0] left strike to right strike, [1] right
// to left. length: [0] the left foot's step (left heel ahead), [1] the right's.
Kf_Gait :: struct {
    n:              [2]int,
    time, length:   [2]f32,
}

kf_update :: proc(g: ^Game) {
    m := &g.mmo
    k := &g.kfeet
    if !m.ready { return }
    kf_joints(g)
    if g.mounted || rider_down(g) || !g.of.run.kcc.on_floor || k.joints[0][0] < 0 {
        k.down = {}
        k.last_foot = -1
        k.have = 0
        return
    }
    if k.frames == 0 { k.last_foot = -1 }
    k.frames += 1
    rm := rider_matrix(g)
    vel := [2]f32{g.of.run.kcc.vel.x, g.of.run.kcc.vel.z}
    speed := linalg.length(vel)
    for f in 0 ..< 2 {
        slide := f32(1e9)
        any_down, was_down := false, false
        for j in 0 ..< 2 {
            p := ve.r3d_mat4_transform_point(rm * g.king_pose.global[k.joints[f][j]], {0, 0, 0})
            h := p.y - ve.r3d_hf_height(&g.hf, p.x, p.z)
            // a stance point: low, the foot in its stance (the animation holds it; a walk's
            // swing foot passes low as well), not moving up or down
            down := h < KF_PLANT_H && abs(h - k.prev_h[f][j]) < 0.004 && g.kplant.stance[f]
            if down && k.down[f][j] && linalg.length([2]f32{p.x - k.prev[f][j].x, p.z - k.prev[f][j].z}) < 0.5 { // not a teleport
                slide = min(slide, linalg.length([2]f32{p.x - k.prev[f][j].x, p.z - k.prev[f][j].z}))
                was_down = true
            }
            if down { k.max_sink = max(k.max_sink, -h) }
            any_down |= down
            k.down[f][j] = down
            k.prev[f][j] = p
            k.prev_h[f][j] = h
        }
        if was_down {
            k.planted_frames += 1
            k.sum_slide += slide
            k.max_slide = max(k.max_slide, slide)
            if slide > KF_SLIP_M { k.slipping += 1 }
            when KF_DEBUG { fmt.printfln("KFSL %d %d %.2f %.4f lk %v pv %d off %.3f h %.3f %.3f", k.frames, f, speed, slide, g.kplant.locked[f], g.kplant.pivot[f], linalg.length(g.kplant.offset[f]), k.prev_h[f][0], k.prev_h[f][1]) }
        }
    }
    kf_steps(g, rm, vel, speed)
}

// Step events for the symmetry line: a foot's strike is the frame its heel is
// furthest ahead of the hips along the direction of travel (independent of the
// ground's height and camber); the step length is the leading heel's lead over
// the trailing heel there. Steps between opposite feet at a steady speed count.
kf_steps :: proc(g: ^Game, rm: linalg.Matrix4f32, vel: [2]f32, speed: f32) {
    k := &g.kfeet
    if speed < 1.0 { k.last_foot = -1; k.have = 0; return }
    dir := vel / speed
    hp := ve.r3d_mat4_transform_point(rm * g.king_pose.global[k.hips], {0, 0, 0})
    d: [2]f32
    for f in 0 ..< 2 {
        h := k.prev[f][0]
        d[f] = linalg.dot([2]f32{h.x - hp.x, h.z - hp.z}, dir)
    }
    if k.have >= 2 {
        for f in 0 ..< 2 {
            if !(k.d1[f] > k.d2[f] && k.d1[f] >= d[f] && k.d1[f] > 0) { continue }
            if k.last_peak[f] > 0 && f32(k.frames - 1 - k.last_peak[f]) / 60 < KF_MIN_SWING_S { continue }
            k.last_peak[f] = k.frames - 1
            step := k.d1[f] - k.d1[1 - f]
            when KF_DEBUG { fmt.printfln("KFTD %d foot %d speed %.2f step %.3f", k.frames - 1, f, speed, step) }
            if k.last_foot == 1 - f && abs(speed - k.last_speed) < 0.15 * speed {
                gi := speed >= KF_RUN_SPEED ? 1 : 0
                st := &k.gait[gi]
                dirn := k.last_foot // 0: left -> right
                st.n[dirn] += 1
                st.time[dirn] += f32(k.frames - 1 - k.last_frame) / 60
                st.length[1 - dirn] += step // length of this foot's step: [0] left foot ahead
            }
            k.last_foot = f
            k.last_frame = k.frames - 1
            k.last_speed = speed
        }
    }
    k.d2 = k.d1
    k.d1 = d
    k.have = min(k.have + 1, 2)
}

kf_joints :: proc(g: ^Game) {
    k := &g.kfeet
    if k.joints[0][0] != 0 { return }
    s := &g.assets[g.king].model.skeleton
    names := [2][2]string{{"heel.02.L", "Toe.L"}, {"heel.02.R", "Toe.R"}}
    for f in 0 ..< 2 { for j in 0 ..< 2 { k.joints[f][j] = ve.r3d_skeleton_find(s, names[f][j]) } }
    k.hips = max(ve.r3d_skeleton_find(s, "Hips"), 0)
    when KF_DEBUG {
        kc := &g.of.run.extra.anim.controller
        fmt.printfln("KFDBG ankle_height %v sole_count %v", kc.ankle_height, kc.sole_count)
        for side in 0 ..< 2 { for i in 0 ..< kc.sole_count[side] { fmt.printfln("KFDBG sole %d %v", side, kc.soles[side][i]) } }
    }
}

kf_report :: proc(g: ^Game) {
    k := &g.kfeet
    if k.frames == 0 { return }
    mean := k.planted_frames > 0 ? k.sum_slide / f32(k.planted_frames) : 0
    fmt.printfln("KNIGHT on_foot_frames=%d planted_foot_frames=%d slipping(>%.0fmm)=%d mean_slide=%.4fm max_slide=%.4fm/frame max_sink=%.3fm",
        k.frames, k.planted_frames, KF_SLIP_M * 1000, k.slipping, mean, k.max_slide, max(k.max_sink, 0))
    names := [2]string{"walk", "run"}
    for gi in 0 ..< 2 {
        st := k.gait[gi]
        if st.n[0] == 0 || st.n[1] == 0 { continue }
        t0, t1 := st.time[0] / f32(st.n[0]), st.time[1] / f32(st.n[1])
        l0, l1 := st.length[0] / f32(st.n[1]), st.length[1] / f32(st.n[0]) // a left step ends a right-to-left interval
        fmt.printfln("KNIGHT_GAIT %s steps L->R %d R->L %d time %.3f / %.3f s (%.1f %%) step length L %.3f R %.3f m (%.1f %%)",
            names[gi], st.n[0], st.n[1], t0, t1, kf_asym(t0, t1), l0, l1, kf_asym(l0, l1))
    }
}

kf_asym :: proc(a, b: f32) -> f32 { return abs(a - b) / max(0.5 * (a + b), 1e-6) * 100 }

// ---------------------------------------------------------------------------
// Pivot planting for the realistic knight on foot. The controller's ground IK
// locks a foot only while it is flat (ankle within ~1 cm of its rest height),
// so the mocap's heel-strike and toe-off phases slid. Here the lowest contact
// point (the heel at the strike, the toe at the push-off) is held where it
// touched the ground; the ankle is moved by the same offset and the leg is
// re-solved (two-bone IK, the foot keeps its animated world rotation). A lock
// the body has moved too far from lets go and eases out.

KP_DOWN_H :: f32(0.035) // contact point this close to the ground: planted
KP_PLANT_SPEED :: f32(0.6) // ... and moved by the animation slower than this over the ground (m/s)
KP_MAX_OFFSET :: f32(0.30)
KP_RELEASE_RATE :: f32(14)

Knight_Plant :: struct {
    locked:   [2]bool,
    pivot:    [2]int, // 0 heel, 1 toe
    lock:     [2][3]f32,
    offset:   [2][2]f32, // xz added to the animated ankle
    wait_lift: [2]bool,
    prev_pts:  [2][2][3]f32, // contact points as animated (before the offset), last frame
    stance:    [2]bool, // this frame: low and held still by the animation (the meter's stance too)
    have_prev: bool,
}

kp_apply :: proc(g: ^Game, dt: f32) {
    m := &g.mmo
    k := &g.kfeet
    p := &g.kplant
    if !m.ready { return }
    kf_joints(g)
    if k.joints[0][0] <= 0 || k.joints[1][1] < 0 { return }
    model := &g.assets[g.king].model
    s := &model.skeleton
    pose := &g.king_pose
    rm := rider_matrix(g)
    inv := linalg.inverse(rm)
    ve.r3d_pose_global(s, pose.local[:], pose.global[:])
    for f in 0 ..< 2 {
        pts: [2][3]f32
        hs: [2]f32
        for j in 0 ..< 2 {
            pts[j] = ve.r3d_mat4_transform_point(rm, mpos3(pose.global[k.joints[f][j]]))
            hs[j] = pts[j].y - ve.r3d_hf_height(&g.hf, pts[j].x, pts[j].z)
        }
        pivot := hs[0] <= hs[1] ? 0 : 1
        // planted: low, and the animation holds the point still on the ground (a walk's
        // swing foot passes low too; then it moves at ~2x the body speed). Before this
        // the offset of a low-swinging walk never eased out and carried from step to
        // step (up to 0.3 m: the feet drawn away from the clip's steps).
        speed := f32(0)
        if p.have_prev && dt > 0 {
            d := pts[pivot] - p.prev_pts[f][pivot]
            speed = linalg.length([2]f32{d.x, d.z}) / dt
        }
        p.prev_pts[f] = pts
        down := min(hs[0], hs[1]) < KP_DOWN_H && speed < KP_PLANT_SPEED
        p.stance[f] = down
        if !down { p.wait_lift[f] = false }
        if down && !p.wait_lift[f] {
            cur := pts[pivot] + {p.offset[f].x, 0, p.offset[f].y} // where it is drawn now
            if !p.locked[f] || p.pivot[f] != pivot {
                p.locked[f] = true
                p.pivot[f] = pivot
                p.lock[f] = cur
            }
            off := [2]f32{p.lock[f].x - pts[pivot].x, p.lock[f].z - pts[pivot].z}
            if linalg.length(off) > KP_MAX_OFFSET {
                p.locked[f] = false
                p.wait_lift[f] = true
            } else {
                p.offset[f] = off
            }
        } else {
            p.locked[f] = false
        }
        // ease out in the swing only: a foot still on the ground keeps its offset
        if !p.locked[f] && !down { p.offset[f] *= math.exp(-KP_RELEASE_RATE * dt) }
        if linalg.length(p.offset[f]) < 1e-4 { continue }
        // move the ankle by the offset and re-solve the leg
        upper, lower, end := m.upper_leg[f], m.lower_leg[f], m.foot[f]
        ankle_w := ve.r3d_mat4_transform_point(rm, mpos3(pose.global[end]))
        target := ve.r3d_mat4_transform_point(inv, ankle_w + {p.offset[f].x, 0, p.offset[f].y})
        u, l, e := mpos3(pose.global[upper]), mpos3(pose.global[lower]), mpos3(pose.global[end])
        chain := linalg.length(l - u) + linalg.length(e - l)
        if reach := linalg.length(target - u); reach > chain * 0.995 {
            // out of reach: the foot stops short; well past it the lock lets go
            if (reach - chain * 0.995) * g.king_scale > 0.03 {
                p.locked[f] = false
                p.wait_lift[f] = down
            }
            target = u + linalg.normalize(target - u) * chain * 0.995
        }
        mid := (u + e) * 0.5
        bend := l - mid
        if linalg.length(bend) < 0.01 { bend = {0, 0, 0.05} }
        end_rot := ve.r3d_trs_from_matrix(pose.global[end]).r
        res := ve.r3d_ik3d_two_bone(s, pose.local[:], pose.global[:], upper, lower, end, target, l + bend * 4, 1)
        if res.ok {
            parent := s.parents[end]
            pq := ve.r3d_trs_from_matrix(pose.global[parent]).r
            pose.local[end].r = ve.r3d_quat_normalize(ve.r3d_quat_mul(ve.r3d_quat_conj(pq), end_rot))
            ve.r3d_pose_global(s, pose.local[:], pose.global[:])
        }
    }
    p.have_prev = true
    ve.r3d_model_pose_finish(pose, model)
}

kp_reset :: proc(g: ^Game) { g.kplant = {} }

@(private="file")
mpos3 :: proc(m: linalg.Matrix4f32) -> [3]f32 { return {m[0, 3], m[1, 3], m[2, 3]} }

// ---------------------------------------------------------------------------
// Weight on foot: the torso pitches into a start and back against a stop
// (filtered ground acceleration) and the body leans into turns (v * yaw rate
// against gravity), spread over the spine so the legs and planted feet stay.

Knight_Lean :: struct {
    ready:     bool,
    spine:     [3]int, // Abdomen, Torso, Chest
    hips:      int,
    prev_vel:  [2]f32,
    prev_face: f32,
    accel:     f32, // filtered forward acceleration (m/s^2)
    yaw_rate:  f32,
    pitch, roll: f32, // current lean (rad), sprung
    pitch_v, roll_v: f32,
}

kl_apply :: proc(g: ^Game, dt: f32) {
    l := &g.klean
    model := &g.assets[g.king].model
    if !l.ready {
        s := &model.skeleton
        l.spine = {ve.r3d_skeleton_find(s, "Abdomen"), ve.r3d_skeleton_find(s, "Torso"), ve.r3d_skeleton_find(s, "Chest")}
        l.hips = ve.r3d_skeleton_find(s, "Hips")
        l.prev_face = g.of.face
        l.ready = l.spine[0] >= 0 && l.spine[1] >= 0 && l.spine[2] >= 0 && l.hips >= 0
        if !l.ready { return }
    }
    if dt <= 0 { return }
    k := &g.of.run.kcc
    vel := [2]f32{k.vel.x, k.vel.z}
    speed := linalg.length(vel)
    fwd := [2]f32{math.cos(g.of.face), math.sin(g.of.face)}
    a := linalg.dot(vel - l.prev_vel, fwd) / dt
    l.prev_vel = vel
    l.accel += (clamp(a, -12, 12) - l.accel) * (1 - math.exp(-dt * 6))
    yr := ve.r3d_wrap_pi(g.of.face - l.prev_face) / dt
    l.prev_face = g.of.face
    l.yaw_rate += (clamp(yr, -6, 6) - l.yaw_rate) * (1 - math.exp(-dt * 8))
    // targets: ~2.3 deg per m/s^2 of acceleration, the turn lean at 70 % of the
    // balance angle (a walking body does not bank fully)
    want_pitch := clamp(l.accel * 0.04, -0.16, 0.2)
    want_roll := clamp(math.atan(speed * l.yaw_rate / 9.8) * 0.7, -0.22, 0.22)
    spring :: proc(x, v: ^f32, want, dt: f32) {
        // critically damped, ~0.18 s
        w := f32(2 * math.PI / 0.36)
        acc := w * w * (want - x^) - 2 * w * v^
        v^ += acc * dt
        x^ += v^ * dt
    }
    spring(&l.pitch, &l.pitch_v, want_pitch, dt)
    spring(&l.roll, &l.roll_v, want_roll, dt)
    if abs(l.pitch) < 1e-4 && abs(l.roll) < 1e-4 { return }
    // knight model space: +z forward, +x its left. Pitch forward = +x axis.
    // g.of.face grows from +x toward +z: a right turn; leaning to the knight's
    // right (-x) = +z axis
    pose := &g.king_pose
    share := [3]f32{0.4, 0.35, 0.25}
    for j, i in l.spine {
        apply_model_rotation(model, pose, j, {1, 0, 0}, l.pitch * share[i])
        apply_model_rotation(model, pose, j, {0, 0, 1}, l.roll * share[i] * 0.6)
    }
    // the rest of the bank from the hips (the feet are re-planted after this)
    apply_model_rotation(model, pose, l.hips, {0, 0, 1}, l.roll * 0.4)
    ve.r3d_model_pose_finish(pose, model)
}
