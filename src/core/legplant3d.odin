package voidengine

// ============================================================================
// legplant3d: foot planting for legged characters (quadrupeds and bipeds).
//
//  - Stride stretch: r3d_quat_pow / r3d_pose_stretch scale a clip's rotation
//    swing about its mean pose per joint, so a short stride clip covers more
//    ground per cycle (the stance foot travels further) at a natural cadence.
//  - Contact tables: r3d_leg_contacts turns a sampled foot track (height and
//    forward position per phase sample over one loop) into a smoothed contact
//    weight per sample plus the clip's stance speed (how fast the planted foot
//    slides back under the body at rate 1: the clip's true ground speed).
//  - Planting: r3d_leg_plant_target picks a world target per leg (the animated
//    foot raised so it never goes under the ground; during stance locked where
//    it touched down so it does not slide), r3d_leg_plant_apply solves a
//    two-bone IK (upper -> lower -> end; the end joint keeps its animated world
//    rotation so the cannon / shin and the foot below it ride along rigidly).
//
// Pure CPU code, no allocation in the per-frame calls (tests/test_legplant3d).
// ============================================================================

import "core:math"
import "core:math/linalg"

R3D_LEG_PHASES :: 64

// One leg: IK chain upper -> lower -> end; foot is the sole joint (hoof / ankle)
// below end; sole = its height above the ground in the rest pose.
R3D_Leg :: struct {
    upper, lower, end, foot: int,
    sole: f32,
}

// Per-clip contact weights over one loop (phase 0..1 in R3D_LEG_PHASES steps).
R3D_Leg_Contacts :: struct {
    w:            [R3D_LEG_PHASES]f32,
    stance_speed: f32, // m/s the planted foot moves backward at rate 1
    lift:         f32, // highest foot clearance in the loop
}

R3D_Leg_State :: struct {
    locked:  bool,
    lock:    [3]f32, // world position the foot was planted at
    lock_w:  f32,    // 0..1, how much the target follows the lock
    target:  [3]f32, // last world target
    error:   f32,    // last IK error (m)
    stretch: f32,    // target distance / chain length
    wait_lift: bool, // let go while still in contact: no re-lock until the foot lifts
    sinks:   f32,    // how far the animated foot was below the ground before planting (m, >= 0)
}

R3D_Leg_Ground_Proc :: #type proc(user: rawptr, x, z: f32) -> f32

R3D_Leg_Plant_Options :: struct {
    model:      linalg.Matrix4f32, // model -> world
    ground:     R3D_Leg_Ground_Proc,
    user:       rawptr,
    lock_on:    f32, // contact weight that plants the foot (default 0.6)
    lock_off:   f32, // contact weight under which the lock lets go (default 0.25)
    max_reach:  f32, // fraction of the chain length past which the lock lets go (default 0.995)
    blend_rate: f32, // lock weight per second (default 12)
    dt:         f32,
}

// q^k for a unit quaternion (k > 1 extrapolates the rotation angle).
r3d_quat_pow :: proc(q: R3D_Quat, k: f32) -> R3D_Quat {
    qq := q
    if qq.w < 0 { qq = -qq }
    v := [3]f32{qq.x, qq.y, qq.z}
    s := linalg.length(v)
    if s < 1e-7 { return R3D_QUAT_IDENTITY }
    angle := 2 * math.atan2(s, qq.w)
    axis := v / s
    return r3d_quat_axis_angle(axis, angle * k)
}

// Mean local rotation of each listed joint over a clip (n samples).
r3d_clip_mean_rotations :: proc(s: ^R3D_Skeleton, clip: ^R3D_Anim_Clip, joints: []int, scratch: []R3D_Trs, out: []R3D_Quat, samples := 48) {
    sums := make([]R3D_Quat, len(joints), context.temp_allocator)
    for k in 0 ..< samples {
        r3d_anim_clip_sample(s, clip, clip.duration * f32(k) / f32(samples), true, scratch)
        for j, i in joints {
            q := scratch[j].r
            if k > 0 && r3d_quat_dot(q, sums[i]) < 0 { q = -q }
            sums[i] += q
        }
    }
    for _, i in joints { out[i] = r3d_quat_normalize(sums[i]) }
}

// Scale each listed joint's rotation away from its mean by k[i] (1 = unchanged).
r3d_pose_stretch :: proc(local: []R3D_Trs, joints: []int, mean: []R3D_Quat, k: []f32) {
    for j, i in joints {
        if k[i] == 1 { continue }
        d := r3d_quat_mul(r3d_quat_conj(mean[i]), local[j].r)
        local[j].r = r3d_quat_normalize(r3d_quat_mul(mean[i], r3d_quat_pow(d, k[i])))
    }
}

// Contacts from one sampled loop: height[i] = foot height above the clip's
// ground, fwd[i] = forward coordinate (model space) at phase i / n, for a
// loop of duration seconds. Contact = within 'band' of the lowest height,
// smoothed over neighbours so the lock fades in and out.
r3d_leg_contacts :: proc(height, fwd: []f32, duration: f32, band: f32 = 0.015) -> (c: R3D_Leg_Contacts) {
    n := len(height)
    if n < 4 || len(fwd) != n || duration <= 0 { return }
    lo, hi := height[0], height[0]
    for h in height { lo = min(lo, h); hi = max(hi, h) }
    c.lift = hi - max(lo, 0)
    raw := make([]f32, n, context.temp_allocator)
    for i in 0 ..< n {
        d := height[i] - lo
        raw[i] = d <= band ? 1 : (d >= 3 * band ? 0 : 1 - (d - band) / (2 * band))
    }
    // stance speed: mean backward speed of the foot while fully in contact
    dt := duration / f32(n)
    sum: f32
    cnt := 0
    for i in 0 ..< n {
        j := (i + 1) % n
        if raw[i] >= 1 && raw[j] >= 1 {
            sum += -(fwd[j] - fwd[i]) / dt
            cnt += 1
        }
    }
    if cnt > 0 { c.stance_speed = sum / f32(cnt) }
    for p in 0 ..< R3D_LEG_PHASES {
        x := f32(p) / R3D_LEG_PHASES * f32(n)
        i0 := int(x) % n
        i1 := (i0 + 1) % n
        f := x - math.floor(x)
        c.w[p] = raw[i0] * (1 - f) + raw[i1] * f
    }
    return
}

r3d_leg_contact_at :: proc(c: ^R3D_Leg_Contacts, phase: f32) -> f32 {
    p := phase - math.floor(phase)
    x := p * R3D_LEG_PHASES
    i0 := int(x) % R3D_LEG_PHASES
    i1 := (i0 + 1) % R3D_LEG_PHASES
    f := x - math.floor(x)
    return c.w[i0] * (1 - f) + c.w[i1] * f
}

@(private="file")
leg_rotation_between :: proc(from, to: [3]f32) -> (q: R3D_Quat, ok: bool) {
    la, lb := linalg.length(from), linalg.length(to)
    if la < 1e-6 || lb < 1e-6 { return R3D_QUAT_IDENTITY, false }
    a, b := from / la, to / lb
    c := linalg.cross(a, b)
    d := linalg.dot(a, b)
    if d < -0.9999 { return R3D_QUAT_IDENTITY, false }
    return r3d_quat_normalize({c.x, c.y, c.z, 1 + d}), true
}

@(private="file")
leg_pos :: proc(m: linalg.Matrix4f32) -> [3]f32 { return {m[0, 3], m[1, 3], m[2, 3]} }

r3d_leg_chain_length :: proc(global: []linalg.Matrix4f32, leg: R3D_Leg) -> f32 {
    u, l, e := leg_pos(global[leg.upper]), leg_pos(global[leg.lower]), leg_pos(global[leg.end])
    return linalg.length(l - u) + linalg.length(e - l)
}

r3d_leg_plant_defaults :: proc(o: ^R3D_Leg_Plant_Options) {
    if o.lock_on <= 0 { o.lock_on = 0.6 }
    if o.lock_off <= 0 { o.lock_off = 0.25 }
    if o.max_reach <= 0 { o.max_reach = 0.995 }
    if o.blend_rate <= 0 { o.blend_rate = 12 }
}

// World target for one leg's foot joint from the animated pose (global = model
// space) and its contact weight. Updates the lock state. Returns the target and
// how much the hip/shoulder would have to drop for the chain to reach it.
r3d_leg_plant_target :: proc(st: ^R3D_Leg_State, global: []linalg.Matrix4f32, leg: R3D_Leg, contact: f32, opt: R3D_Leg_Plant_Options) -> (target: [3]f32, deficit: f32) {
    o := opt
    r3d_leg_plant_defaults(&o)
    foot_m := leg_pos(global[leg.foot])
    clear := foot_m.y - leg.sole // clip clearance above its own ground
    st.sinks = max(-clear, 0)
    clear = max(clear, 0)
    foot_w := r3d_mat4_transform_point(o.model, foot_m)
    gy := o.ground != nil ? o.ground(o.user, foot_w.x, foot_w.z) : 0
    anim := [3]f32{foot_w.x, gy + leg.sole + clear, foot_w.z}
    if contact < o.lock_off { st.wait_lift = false }
    if contact >= o.lock_on && !st.locked && !st.wait_lift {
        st.locked = true
        st.lock = anim
    }
    if st.locked {
        st.lock.y = (o.ground != nil ? o.ground(o.user, st.lock.x, st.lock.z) : 0) + leg.sole
        st.lock_w = min(1, st.lock_w + o.blend_rate * o.dt)
        if contact < o.lock_off { st.locked = false }
    }
    if !st.locked { st.lock_w = max(0, st.lock_w - o.blend_rate * o.dt) }
    w := st.lock_w * st.lock_w * (3 - 2 * st.lock_w)
    target = anim + (st.lock - anim) * w
    if w > 0 && !st.locked {
        // easing out of a released lock: never below the animated clearance
        target.y = max(target.y, anim.y)
    }
    hip_w := r3d_mat4_transform_point(o.model, leg_pos(global[leg.upper]))
    chain := r3d_leg_chain_length(global, leg)
    // the end joint sits above the foot by the animated offset
    end_target := target + (r3d_mat4_transform_point(o.model, leg_pos(global[leg.end])) - foot_w)
    dist := linalg.length(end_target - hip_w)
    st.stretch = chain > 0 ? dist / chain : 0
    if dist > chain * o.max_reach {
        deficit = dist - chain * o.max_reach
        if st.locked && dist > chain * 1.04 {
            st.locked = false // the body has moved on: let the foot go
            st.wait_lift = true
        }
    }
    st.target = target
    return
}

// Solve the leg so its foot joint reaches 'target' (world). local / global are
// the pose (global = model space, refreshed here). model = model -> world.
r3d_leg_plant_apply :: proc(st: ^R3D_Leg_State, s: ^R3D_Skeleton, local: []R3D_Trs, global: []linalg.Matrix4f32, leg: R3D_Leg, target: [3]f32, model: linalg.Matrix4f32, weight: f32 = 1) {
    inv := linalg.inverse(model)
    foot_m := leg_pos(global[leg.foot])
    end_m := leg_pos(global[leg.end])
    target_m := r3d_mat4_transform_point(inv, target)
    end_target := end_m + (target_m - foot_m)
    u, l := leg_pos(global[leg.upper]), leg_pos(global[leg.lower])
    // pole: push further along the current bend so the knee / hock keeps its side
    mid := (u + end_m) * 0.5
    pole := l + (l - mid) * 4
    end_rot := r3d_trs_from_matrix(global[leg.end]).r
    res := r3d_ik3d_two_bone(s, local, global, leg.upper, leg.lower, leg.end, end_target, pole, weight)
    if !res.ok { st.error = linalg.length(target_m - foot_m); return }
    // the end joint keeps its animated world rotation
    parent := s.parents[leg.end]
    parent_rot := parent >= 0 ? r3d_trs_from_matrix(global[parent]).r : R3D_QUAT_IDENTITY
    want := r3d_quat_normalize(r3d_quat_mul(r3d_quat_conj(parent_rot), end_rot))
    local[leg.end].r = r3d_quat_slerp(local[leg.end].r, want, weight)
    r3d_pose_global(s, local, global)
    // out of reach (or nearly): swing the end joint so the foot still lands on
    // the target (a fetlock / ankle giving a few degrees instead of a sliding foot)
    if linalg.length(leg_pos(global[leg.foot]) - target_m) > 1e-3 {
        e := leg_pos(global[leg.end])
        if q, ok := leg_rotation_between(leg_pos(global[leg.foot]) - e, target_m - e); ok {
            pq := parent >= 0 ? r3d_trs_from_matrix(global[parent]).r : R3D_QUAT_IDENTITY
            cur := r3d_trs_from_matrix(global[leg.end]).r
            world := r3d_quat_mul(r3d_quat_slerp(R3D_QUAT_IDENTITY, q, weight), cur)
            local[leg.end].r = r3d_quat_normalize(r3d_quat_mul(r3d_quat_conj(pq), world))
            r3d_pose_global(s, local, global)
        }
    }
    st.error = linalg.length(leg_pos(global[leg.foot]) - target_m)
}
