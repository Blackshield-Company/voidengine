package templar_valley

// ============================================================================
// Realistic horse motion (horse_h1.glb) for the on-foot / ride play mode.
//
// The ride controller (src/core/horse3d.odin) moves the horse at the gait
// speeds 0 / 1.8 / 4 / 7 / 12 m/s. The clips were authored at other ground
// speeds (measured from the hooves: Walk 0.53, Trot 3.3, Canter 3.2, Gallop
// 7.0 m/s at rate 1), so each gait gets:
//  - a stride stretch (the upper leg swing scaled about the clip's mean pose,
//    r3d_pose_stretch) so a natural cadence covers the gait speed,
//  - a playback rate = horse speed / measured stance speed of the stretched
//    clip (clamped), so the stance hooves move back exactly as fast as the
//    ground passes under the body,
//  - contact tables from the clip's own hoof heights (footfall timing).
// Gaits share one normalised stride phase (0 = left fore touchdown) and cross
// fade phase-matched. Hooves are planted with two-bone IK (femur/tibia,
// humerus/radius; the cannon and hoof below ride rigidly): never under the
// ground, locked in place during stance, on the heightfield. The body leans
// into turns (roll from v * yaw rate), pitches with the slope, the spine bends
// into the turn and the neck lags on turns and stops (springs).
// Render side only: the ride sim, fixtures and checks are untouched.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import ve "../../src/core"

HM_DEBUG :: #config(HM_DEBUG, false)
HM_SLOTS :: 5 // idle, walk, trot, canter, gallop
HM_FADE_S :: f32(0.35)

HM_LEG_JOINTS :: [18]string{
    "DEF-scapula.L", "DEF-humerus.L", "DEF-radius.L", "DEF-metacarpus.L", "DEF-fore_pastern.L",
    "DEF-scapula.R", "DEF-humerus.R", "DEF-radius.R", "DEF-metacarpus.R", "DEF-fore_pastern.R",
    "DEF-femur.L", "DEF-tibia.L", "DEF-metatarsus.L", "DEF-hind_pastern.L",
    "DEF-femur.R", "DEF-tibia.R", "DEF-metatarsus.R", "DEF-hind_pastern.R",
}
HM_LEG_UPPER :: [18]bool{true, true, false, false, false, true, true, false, false, false, true, true, false, false, true, true, false, false}
// fore L, fore R, hind L, hind R: IK upper, lower, end (keeps its world rotation), sole joint
HM_LEGS :: [4][4]string{
    {"DEF-humerus.L", "DEF-radius.L", "DEF-metacarpus.L", "DEF-fore_hoof.L"},
    {"DEF-humerus.R", "DEF-radius.R", "DEF-metacarpus.R", "DEF-fore_hoof.R"},
    {"DEF-femur.L", "DEF-tibia.L", "DEF-metatarsus.L", "DEF-hind_hoof.L"},
    {"DEF-femur.R", "DEF-tibia.R", "DEF-metatarsus.R", "DEF-hind_hoof.R"},
}
HM_NECK :: [6]string{"DEF-neck_01", "DEF-neck_02", "DEF-neck_03", "DEF-neck_04", "DEF-neck_05", "DEF-head"}
HM_SPINE :: [3]string{"DEF-spine_01", "Back", "DEF-spine_03"}

// per slot: clip name, upper / lower stretch
HM_CLIPS :: [HM_SLOTS]struct{ name: string, ku, kl: f32 }{
    {"Idle", 1, 1},
    {"Walk", 2.1, 1.0},
    {"Trot", 1.0, 1.0},
    {"Canter", 1.45, 1.0},
    {"Gallop", 1.3, 1.0},
}

Horse_Gait_Clip :: struct {
    clip:     int,
    ku, kl:   f32,
    mean:     [18]ve.R3D_Quat,
    contacts: [4]ve.R3D_Leg_Contacts, // over one stride
    native:   f32, // stance speed (m/s) of the stretched clip at rate 1
    cycle:    f32, // seconds per stride at rate 1
    strides:  int, // strides in the clip
    phase0:   f32, // clip time fraction of one stride where the left fore touches down
}

Horse_Motion :: struct {
    ready:      bool,
    clips:      [HM_SLOTS]Horse_Gait_Clip,
    joints:     [18]int,
    kscale:     [18]f32,
    legs:       [4]ve.R3D_Leg,
    leg:        [4]ve.R3D_Leg_State,
    neck:       [6]int,
    spine:      [3]int,
    cur, prev:  int,
    fade:       f32, // 0..1 toward cur
    phase:      f32, // shared stride phase
    stride_n:   [HM_SLOTS]int,
    idle_t:     f32,
    freq:       f32, // strides per second now
    rate:       f32, // playback rate of the current gait
    lean, lean_v, pitch, drop: f32,
    spine_bend: f32,
    neck_yaw, neck_yaw_v, neck_pitch, neck_pitch_v: f32,
    prev_yaw, prev_speed, yaw_rate, accel: f32,
    have_prev:  bool,
    a, b, c:    [dynamic]ve.R3D_Trs,
    // stats (the HORSE check line)
    frames:     int,
    max_sink, max_slide, max_ik_err, max_stretch: f32,
    stance_frames: int,
    slot_planted, slot_slips: [HM_SLOTS]int, // planted hoof-frames, of them sliding > 3 mm
    last_foot:  [4][3]f32,
    was_planted: [4]bool,
}

hm_ground :: proc(user: rawptr, x, z: f32) -> f32 {
    g := (^Game)(user)
    return ve.r3d_hf_height(&g.hf, x, z)
}

hm_init :: proc(g: ^Game) {
    m := &g.hmo
    model := &g.assets[g.horse].model
    s := &model.skeleton
    n := len(s.rest)
    resize(&m.a, n); resize(&m.b, n); resize(&m.c, n)
    global := make([]linalg.Matrix4f32, n, context.temp_allocator)
    names := HM_LEG_JOINTS
    upper := HM_LEG_UPPER
    for nm, i in names {
        m.joints[i] = ve.r3d_skeleton_find(s, nm)
        if m.joints[i] < 0 { fmt.printfln("templar_valley: horse motion off (no joint %s)", nm); return }
    }
    copy(m.a[:], s.rest[:])
    ve.r3d_pose_global(s, m.a[:], global)
    legs := HM_LEGS
    for l, i in legs {
        m.legs[i] = {ve.r3d_skeleton_find(s, l[0]), ve.r3d_skeleton_find(s, l[1]), ve.r3d_skeleton_find(s, l[2]), ve.r3d_skeleton_find(s, l[3]), 0}
        if m.legs[i].upper < 0 || m.legs[i].lower < 0 || m.legs[i].end < 0 || m.legs[i].foot < 0 { fmt.println("templar_valley: horse motion off (legs)"); return }
        m.legs[i].sole = global[m.legs[i].foot][3].y // hoof joint height in the rest pose (stands on y = 0)
    }
    for nm, i in HM_NECK { m.neck[i] = ve.r3d_skeleton_find(s, nm) }
    for nm, i in HM_SPINE { m.spine[i] = ve.r3d_skeleton_find(s, nm) }
    defs := HM_CLIPS
    for d, slot in defs {
        gc := &m.clips[slot]
        gc.clip = ve.r3d_anim_find_clip(model.clips[:], d.name)
        gc.ku, gc.kl = d.ku, d.kl
        if gc.clip < 0 { fmt.printfln("templar_valley: horse motion off (no clip %s)", d.name); return }
        clip := &model.clips[gc.clip]
        ve.r3d_clip_mean_rotations(s, clip, m.joints[:], m.a[:], gc.mean[:])
        if slot == 0 { gc.cycle = clip.duration; gc.strides = 1; continue }
        for i in 0 ..< 18 { m.kscale[i] = upper[i] ? d.ku : d.kl }
        // sample the whole clip: unstretched heights (contact timing), stretched forward motion
        N :: 256
        h, f: [4][N]f32
        for k in 0 ..< N {
            ve.r3d_anim_clip_sample(s, clip, clip.duration * f32(k) / N, true, m.a[:])
            ve.r3d_pose_global(s, m.a[:], global)
            for l, i in m.legs { h[i][k] = global[l.foot][3].y - l.sole }
            ve.r3d_pose_stretch(m.a[:], m.joints[:], gc.mean[:], m.kscale[:])
            ve.r3d_pose_global(s, m.a[:], global)
            for l, i in m.legs { f[i][k] = global[l.foot][3].z }
        }
        // strides: touchdowns of the left fore
        lo, hi := h[0][0], h[0][0]
        for v in h[0] { lo = min(lo, v); hi = max(hi, v) }
        th := lo + (hi - lo) * 0.3
        first := -1
        gc.strides = 0
        for k in 0 ..< N {
            if h[0][k] >= th && h[0][(k + 1) % N] < th {
                gc.strides += 1
                if first < 0 { first = (k + 1) % N }
            }
        }
        gc.strides = max(gc.strides, 1)
        gc.cycle = clip.duration / f32(gc.strides)
        gc.phase0 = f32(max(first, 0)) / N * f32(gc.strides) // in stride units
        gc.phase0 -= math.floor(gc.phase0)
        // contact tables over the first stride starting at the touchdown, speeds over the whole clip
        sp: f32
        for i in 0 ..< 4 {
            whole := ve.r3d_leg_contacts(h[i][:], f[i][:], clip.duration)
            sp += whole.stance_speed
            per := N / gc.strides
            hs := make([]f32, per, context.temp_allocator)
            fs := make([]f32, per, context.temp_allocator)
            for k in 0 ..< per {
                src := (max(first, 0) + k) % N
                hs[k], fs[k] = h[i][src], f[i][src]
            }
            gc.contacts[i] = ve.r3d_leg_contacts(hs, fs, gc.cycle)
            gc.contacts[i].stance_speed = whole.stance_speed
        }
        gc.native = max(sp / 4, 0.1)
        fmt.printfln("templar_valley: horse %s stretch %.2f: %d stride(s) of %.3f s, %.2f m/s at rate 1 (stride %.2f m)", d.name, d.ku, gc.strides, gc.cycle, gc.native, gc.native * gc.cycle)
    }
    m.ready = true
}

// clip time for a slot at the shared stride phase
hm_clip_time :: proc(gc: ^Horse_Gait_Clip, stride: int, phase: f32) -> f32 {
    u := f32(stride % max(gc.strides, 1)) + phase + gc.phase0
    return u * gc.cycle
}

hm_sample :: proc(g: ^Game, slot: int, out: []ve.R3D_Trs) {
    m := &g.hmo
    model := &g.assets[g.horse].model
    gc := &m.clips[slot]
    clip := &model.clips[gc.clip]
    if slot == 0 {
        ve.r3d_anim_clip_sample(&model.skeleton, clip, m.idle_t, true, out)
        return
    }
    ve.r3d_anim_clip_sample(&model.skeleton, clip, hm_clip_time(gc, m.stride_n[slot], m.phase), true, out)
    upper := HM_LEG_UPPER
    for i in 0 ..< 18 { m.kscale[i] = upper[i] ? gc.ku : gc.kl }
    ve.r3d_pose_stretch(out, m.joints[:], gc.mean[:], m.kscale[:])
}

hm_contact :: proc(m: ^Horse_Motion, slot, leg: int) -> f32 {
    if slot == 0 { return 1 }
    return ve.r3d_leg_contact_at(&m.clips[slot].contacts[leg], m.phase)
}

hm_spring :: proc(x, v: ^f32, target, k, d, dt: f32) {
    a := k * (target - x^) - d * v^
    v^ += a * dt
    x^ += v^ * dt
}

// Pick the gait slot: the sim gait, but by speed when the horse is slowing
// down faster than the gaits step down (riderless run-on, braking).
hm_slot :: proc(m: ^Horse_Motion, gait: ve.R3D_Horse_Gait, speed: f32, turning: bool) -> int {
    slot := int(gait)
    if slot == 0 && speed > 0.25 { slot = 1 }
    for slot > 1 && speed < m.clips[slot].native * 0.55 { slot -= 1 }
    if slot == 0 && turning { slot = 1 }
    if slot >= 1 && speed < 0.15 && !turning { slot = 0 }
    return slot
}

// Per-frame horse pose. pos / yaw / speed / gait from the ride sim.
hm_update :: proc(g: ^Game, pos: [3]f32, yaw, speed: f32, gait: ve.R3D_Horse_Gait, dt: f32) {
    m := &g.hmo
    model := &g.assets[g.horse].model
    s := &model.skeleton
    if !m.have_prev { m.prev_yaw = yaw; m.prev_speed = speed; m.have_prev = true; m.cur = 0; m.prev = 0; m.fade = 1 }
    step := max(dt, 1e-4)
    yr := ve.r3d_wrap_pi(yaw - m.prev_yaw) / step
    m.yaw_rate += (yr - m.yaw_rate) * min(1, 8 * step)
    m.accel += ((speed - m.prev_speed) / step - m.accel) * min(1, 6 * step)
    m.prev_yaw, m.prev_speed = yaw, speed
    turning := abs(m.yaw_rate) > 0.25 && speed < 0.3
    slot := hm_slot(m, gait, speed, turning)
    if slot != m.cur {
        m.prev = m.cur
        m.cur = slot
        m.fade = 0
    }
    m.fade = min(1, m.fade + step / HM_FADE_S)
    w := m.fade * m.fade * (3 - 2 * m.fade)
    // stride frequency: ground speed / stride length (rate clamped), phase-matched across the fade
    freq_of :: proc(m: ^Horse_Motion, slot: int, speed, yaw_rate: f32) -> (f, rate: f32) {
        if slot == 0 { return 0, 1 }
        gc := &m.clips[slot]
        v := speed
        if v < 0.3 { v = max(v, abs(yaw_rate) * 0.7) } // turning in place: the legs step around
        rate = math.clamp(v / gc.native, 0.45, 2.0)
        return rate / gc.cycle, rate
    }
    fc, rc := freq_of(m, m.cur, speed, m.yaw_rate)
    fp, _ := freq_of(m, m.prev, speed, m.yaw_rate)
    if m.cur == 0 { fc = fp * (1 - w) }
    if m.prev == 0 { fp = fc }
    m.freq = fp + (fc - fp) * w
    m.rate = rc
    m.phase += m.freq * step
    for m.phase >= 1 {
        m.phase -= 1
        for i in 1 ..< HM_SLOTS { m.stride_n[i] += 1 }
    }
    m.idle_t += step
    // sample and blend
    hm_sample(g, m.cur, m.a[:])
    if w < 1 {
        hm_sample(g, m.prev, m.b[:])
        ve.r3d_pose_blend(m.b[:], m.a[:], w, g.horse_pose.local[:])
    } else {
        copy(g.horse_pose.local[:], m.a[:])
    }
    // lean into turns, spine bend, neck lag (springs)
    lean_target := math.clamp(math.atan(speed * m.yaw_rate / 9.8) * 0.85, -0.28, 0.28)
    hm_spring(&m.lean, &m.lean_v, lean_target, 30, 9, step)
    m.spine_bend += (math.clamp(m.yaw_rate * 0.12, -0.12, 0.12) - m.spine_bend) * min(1, 5 * step)
    hm_spring(&m.neck_yaw, &m.neck_yaw_v, math.clamp(m.yaw_rate * 0.28, -0.4, 0.4), 22, 5, step)
    hm_spring(&m.neck_pitch, &m.neck_pitch_v, math.clamp(-m.accel * 0.03, -0.18, 0.18), 26, 4, step)
    for j in m.spine { if j >= 0 { apply_model_rotation(model, &g.horse_pose, j, {0, 1, 0}, m.spine_bend / 3) } }
    for j, i in m.neck {
        if j < 0 { continue }
        apply_model_rotation(model, &g.horse_pose, j, {0, 1, 0}, m.neck_yaw / 6)
        if i < 4 { apply_model_rotation(model, &g.horse_pose, j, {1, 0, 0}, m.neck_pitch / 4) }
    }
    ve.r3d_pose_global(s, g.horse_pose.local[:], g.horse_pose.global[:])
    // slope pitch from the ground under the fore and hind hooves
    fwd := ve.r3d_horse_forward(yaw)
    half := f32(0.65)
    yf := ve.r3d_hf_height(&g.hf, pos.x + fwd.x * half, pos.z + fwd.z * half)
    yh := ve.r3d_hf_height(&g.hf, pos.x - fwd.x * half, pos.z - fwd.z * half)
    m.pitch += (math.atan2(yf - yh, 2 * half) * 0.8 - m.pitch) * min(1, 8 * step)
    // plant the hooves
    // the lock must catch the short stance of the fast gaits (~0.1 s at the gallop)
    opt := ve.R3D_Leg_Plant_Options{ground = hm_ground, user = g, dt = step, blend_rate = 12 + 30 * m.freq}
    opt.model = horse_matrix(g)
    targets: [4][3]f32
    deficit: f32
    for l, i in m.legs {
        c := hm_contact(m, m.cur, i) * w + hm_contact(m, m.prev, i) * (1 - w)
        t, d := ve.r3d_leg_plant_target(&m.leg[i], g.horse_pose.global[:], l, c, opt)
        targets[i] = t
        if m.leg[i].locked { deficit = max(deficit, d) }
    }
    // a planted leg that cannot reach lowers the body (quick down, slow back up)
    want_drop := min(deficit + (deficit > 0 ? m.drop : 0), 0.06)
    m.drop += (want_drop - m.drop) * min(1, (want_drop > m.drop ? 30 : 4) * step)
    hm := horse_matrix(g)
    for l, i in m.legs {
        ve.r3d_leg_plant_apply(&m.leg[i], s, g.horse_pose.local[:], g.horse_pose.global[:], l, targets[i], hm)
    }
    ve.r3d_model_pose_finish(&g.horse_pose, model)
    hm_stats(g, hm)
}

hm_stats :: proc(g: ^Game, hm: linalg.Matrix4f32) {
    m := &g.hmo
    m.frames += 1
    for l, i in m.legs {
        p := ve.r3d_mat4_transform_point(hm, g.horse_pose.global[l.foot][3].xyz)
        gy := ve.r3d_hf_height(&g.hf, p.x, p.z)
        m.max_sink = max(m.max_sink, gy + l.sole - p.y)
        planted := m.leg[i].locked && m.leg[i].lock_w >= 1
        if planted && m.was_planted[i] {
            d := linalg.length([2]f32{p.x - m.last_foot[i].x, p.z - m.last_foot[i].z})
            m.max_slide = max(m.max_slide, d)
            m.slot_planted[m.cur] += 1
            if d > 0.003 {
                m.slot_slips[m.cur] += 1
                if HM_DEBUG && m.slot_slips[m.cur] < 12 { fmt.printfln("slip slot=%d leg=%d d=%.4f err=%.4f stretch=%.3f drop=%.3f rate=%.2f phase=%.2f", m.cur, i, d, m.leg[i].error, m.leg[i].stretch, m.drop, m.rate, m.phase) }
            }
            m.stance_frames += 1
            m.max_ik_err = max(m.max_ik_err, m.leg[i].error)
        }
        m.max_stretch = max(m.max_stretch, m.leg[i].stretch)
        m.last_foot[i] = p
        m.was_planted[i] = planted
    }
}

hm_report :: proc(g: ^Game) {
    m := &g.hmo
    if !m.ready || m.frames == 0 { return }
    fmt.printfln("HORSE frames=%d planted_frames=%d max_sink=%.3fm max_planted_slide=%.4fm/frame max_ik_err=%.3fm max_stretch=%.2f",
        m.frames, m.stance_frames, m.max_sink, m.max_slide, m.max_ik_err, m.max_stretch)
    defs := HM_CLIPS
    for d, i in defs { fmt.printfln("HORSE %-6s planted=%d slipping(>3mm)=%d", d.name, m.slot_planted[i], m.slot_slips[i]) }
}

// The horse body tilt (lean into turns, slope pitch) and drop as a rotation for the model matrix.
hm_tilt :: proc(g: ^Game) -> (q: ve.R3D_Quat, drop: f32) {
    m := &g.hmo
    if !m.ready { return ve.R3D_QUAT_IDENTITY, 0 }
    pitch := ve.r3d_quat_axis_angle({1, 0, 0}, -m.pitch)
    roll := ve.r3d_quat_axis_angle({0, 0, 1}, -m.lean)
    return ve.r3d_quat_mul(pitch, roll), m.drop
}
