package voidengine

import "core:math"
import "core:slice"
import "core:math/linalg"

R3D_KING3D_IDLE_MAX_SPEED :: f32(0.15)
R3D_KING3D_RUN_MIN_SPEED :: f32(3.0)

R3D_King3d_State :: enum u8 {
    Idle,
    Walk,
    Run,
    Turn_In_Place,
}

R3D_King3d_Jump_Phase :: enum u8 {
    None,
    Takeoff,
    Airborne,
    Fall,
    Land,
}

R3D_King3d_Event_Kind :: enum u8 {
    Footstep,
    Takeoff,
    Land,
}

R3D_King3d_Event :: struct {
    kind: R3D_King3d_Event_Kind,
    foot: int,
    phase: f32,
    speed: f32,
}

R3D_King3d_Bones :: struct {
    root, pelvis, spine, head: int,
    upper_leg, lower_leg, foot: [2]int,
    upper_arm, lower_arm: [2]int,
}

R3D_King3d_Config :: struct {
    // Blend-space positions of the Walk and Run clips (controller speeds, m/s).
    walk_clip_speed, run_clip_speed: f32,
    // World ground speed (m/s) of the planted foot in the Walk and Run clips at
    // playback rate 1, measured from the clips at init (r3d_king3d_clip_ground_speed)
    // times model_scale. Playback rate = speed / stride speed, so the stance foot
    // moves backwards exactly as fast as the body moves forwards (no skating).
    walk_stride_speed, run_stride_speed: f32,
    model_scale: f32,
    turn_rate, turn_reference_rate: f32,
    fade_duration, takeoff_duration, land_duration: f32,
    fall_velocity: f32,
}

R3D_King3d_Ground_Options :: struct {
    model_matrix: linalg.Matrix4f32,
    mask: u32,
    ray_height, ray_depth, clearance, pole_distance: f32,
    // Animated sole height (m, above the model floor) under which a foot counts
    // as planted: planted feet are pitched/rolled onto the ground plane and their
    // lowest sole point is put on it; swinging feet keep their animated lift.
    plant_height: f32,
    max_pelvis_drop, max_foot_correction, weight: f32,
    // Stance-foot lock: farthest a locked foot may trail its animated position
    // (m) before it is re-planted, and the share of the offset kept per call
    // after the foot lifts (eases the foot back onto the clip).
    lock_max_offset, lock_release: f32,
}

R3D_King3d_Ground_Result :: struct {
    solve: R3D_Ik3d_Ground_Result,
    hits: [2]bool,
    targets: [2][3]f32,
    distances: [2]f32,
    normals: [2][3]f32,
}

R3D_King3d :: struct {
    graph: R3D_Anim3d_Graph,
    config: R3D_King3d_Config,
    bones: R3D_King3d_Bones,
    clips: [3]int,
    graph_idle, graph_move, graph_turn: int,
    // Strafing (r3d_king3d_set_strafe): a 2D blend space over local velocity
    // (x right, y forward) of idle, walk, run and the rig's back / left /
    // right clips; the body keeps `facing` while it moves any way.
    strafe_clips: [3]int, // back, left, right (-1: the rig has none)
    graph_strafe: int,
    strafe: bool,
    facing: [2]f32,       // world xz the character faces while strafing
    local_velocity: [2]f32,
    state: R3D_King3d_State,
    jump: R3D_King3d_Jump_Phase,
    mounted: bool,
    speed, yaw_rate, vertical_velocity: f32,
    jump_age: f32,
    crouch, tuck, arms, squash, fall_amount: f32,
    locomotion: R3D_Anim3d_Blend_Result,
    events: [dynamic]R3D_King3d_Event,
    footstep_count, takeoff_count, land_count: int,
    was_grounded, kcc_ready: bool,
    last_jumps: int,
    // Sole sample points of each foot in the foot bone's local space (the
    // lowest skinned vertices of the rest mesh): measure sole contact.
    soles: [2][R3D_KING3D_SOLE_POINTS][3]f32,
    sole_count: [2]int,
    ankle_height: [2]f32, // foot bone origin above the lowest sole point at rest (model units)
    // Stance-foot lock (ground IK): a planted foot stays at lock_pos in world
    // space; lock_offset (world xz) is the locked minus the animated foot
    // position, eased back to zero after the foot lifts.
    locked: [2]bool,
    lock_pos: [2][3]f32,
    lock_offset: [2][2]f32,
}

R3D_KING3D_SOLE_POINTS :: 16

// The King model faces +Z in model space (UpperLeg.L is at +X).
R3D_KING3D_FORWARD :: [3]f32{0, 0, 1}

// Per-leg world-space diagnostics of an evaluated pose.
R3D_King3d_Leg_Metrics :: struct {
    hip, knee, ankle: [2][3]f32,
    // Signed distance (m) of the knee from the hip-ankle line along the
    // character forward axis: > 0 knee bends forward, < 0 knee bends backward.
    knee_forward: [2]f32,
    // Lowest sole point height (m) above the ground straight below it:
    // < 0 sinks into the ground, > 0 floats. Valid where sole_hit.
    sole_height: [2]f32,
    sole_hit: [2]bool,
    contact: [2][3]f32, // world position of the lowest sole point
    // Highest sole point above the ground (m): near sole_height = foot flat.
    sole_top: [2]f32,
}

r3d_king3d_default_config :: proc(kcc: ^R3D_Kcc = nil) -> (c: R3D_King3d_Config) {
    c.walk_clip_speed = 1.6
    c.run_clip_speed = 4.5
    c.turn_rate = 0.45
    c.turn_reference_rate = 1.5
    c.fade_duration = 0.16
    c.takeoff_duration = 0.12
    c.land_duration = 0.24
    c.fall_velocity = -0.15
    c.model_scale = 1
    c.walk_stride_speed = c.walk_clip_speed
    c.run_stride_speed = c.run_clip_speed
    if kcc != nil {
        c.walk_clip_speed = max(kcc.walk_speed, 0.01)
        c.run_clip_speed = max(kcc.run_speed, c.walk_clip_speed + 0.01)
        c.walk_stride_speed = c.walk_clip_speed
        c.run_stride_speed = c.run_clip_speed
    }
    return
}

r3d_king3d_ground_options :: proc(model_matrix: linalg.Matrix4f32) -> R3D_King3d_Ground_Options {
    return {
        model_matrix = model_matrix,
        mask = R3D_COL_PLAYER,
        ray_height = 1.5,
        ray_depth = 4,
        clearance = 0,
        pole_distance = 1,
        plant_height = 0.06,
        lock_max_offset = 0.25,
        lock_release = 0.7,
        max_pelvis_drop = 0.5,
        max_foot_correction = 0.5,
        weight = 1,
    }
}

r3d_king3d_classify :: proc(speed, yaw_rate: f32, turn_rate: f32 = 0.45) -> R3D_King3d_State {
    x := max(speed, 0)
    if x < R3D_KING3D_IDLE_MAX_SPEED {
        return math.abs(yaw_rate) >= turn_rate ? .Turn_In_Place : .Idle
    }
    if x < R3D_KING3D_RUN_MIN_SPEED { return .Walk }
    return .Run
}

@(private="file")
king3d_find_bones :: proc(s: ^R3D_Skeleton, rig: R3D_Humanoid_Rig) -> (b: R3D_King3d_Bones) {
    find :: proc(s: ^R3D_Skeleton, name: string) -> int { return len(name) > 0 ? r3d_skeleton_find(s, name) : -1 }
    b.root = find(s, rig.root)
    b.pelvis = find(s, rig.pelvis)
    b.spine = find(s, rig.spine)
    b.head = find(s, rig.head)
    for side in 0 ..< 2 {
        b.upper_leg[side] = find(s, rig.upper_leg[side])
        b.lower_leg[side] = find(s, rig.lower_leg[side])
        b.foot[side] = find(s, rig.foot[side])
        b.upper_arm[side] = find(s, rig.upper_arm[side])
        b.lower_arm[side] = find(s, rig.lower_arm[side])
    }
    return
}

// model_scale: world size of one model unit (the scale of the model matrix the
// character is drawn with); it converts the clips' measured foot speeds to m/s.
// rig: the skeleton's bone and clip names (R3D_HUMANOID_RIG_DEFAULT,
// R3D_HUMANOID_RIG_MIXAMO or your own), so any humanoid works.
r3d_king3d_init :: proc(k: ^R3D_King3d, model: ^R3D_Model, kcc: ^R3D_Kcc = nil, model_scale: f32 = 1, rig := R3D_HUMANOID_RIG_DEFAULT) -> bool {
    k^ = {}
    k.config = r3d_king3d_default_config(kcc)
    k.config.model_scale = model_scale > 1e-6 ? model_scale : 1
    k.graph_idle = -1
    k.graph_move = -1
    k.graph_turn = -1
    k.graph_strafe = -1
    k.clips = {-1, -1, -1}
    k.strafe_clips = {-1, -1, -1}
    k.facing = {0, 1}
    if model == nil { return false }
    k.bones = king3d_find_bones(&model.skeleton, rig)
    king3d_find_soles(k, model)
    k.clips[0] = r3d_anim_find_clip(model.clips[:], rig.idle)
    k.clips[1] = r3d_anim_find_clip(model.clips[:], rig.walk)
    k.clips[2] = r3d_anim_find_clip(model.clips[:], rig.run)
    r3d_anim3d_init(&k.graph)
    k.graph_idle = r3d_anim3d_add_clip_state(&k.graph, "idle", k.clips[0])
    k.graph_move = r3d_anim3d_add_blend_state(&k.graph, "move")
    k.graph_turn = r3d_anim3d_add_clip_state(&k.graph, "turn", k.clips[1])
    r3d_anim3d_add_blend_point(&k.graph, k.graph_move, {clip = k.clips[0], speed = 0, stride = 0})
    king3d_measure_strides(k, model)
    r3d_anim3d_add_blend_point(&k.graph, k.graph_move, {clip = k.clips[1], speed = k.config.walk_clip_speed, stride = king3d_stride(model, k.clips[1], k.config.walk_stride_speed)})
    r3d_anim3d_add_blend_point(&k.graph, k.graph_move, {clip = k.clips[2], speed = k.config.run_clip_speed, stride = king3d_stride(model, k.clips[2], k.config.run_stride_speed), phase_offset = king3d_run_phase_offset(k, model)})
    king3d_add_strafe(k, model, rig)
    for state in ([]int{k.graph_move, k.graph_turn, k.graph_strafe}) {
        if state < 0 { continue }
        r3d_anim3d_add_marker(&k.graph, state, "foot_l", 0.25)
        r3d_anim3d_add_marker(&k.graph, state, "foot_r", 0.75)
    }
    return k.clips[0] >= 0 && k.clips[1] >= 0 && k.clips[2] >= 0
}

r3d_king3d_destroy :: proc(k: ^R3D_King3d) {
    if k == nil { return }
    r3d_anim3d_destroy(&k.graph)
    delete(k.events)
    k^ = {}
}

r3d_king3d_events_clear :: proc(k: ^R3D_King3d) {
    resize(&k.events, 0)
}

r3d_king3d_set_mounted :: proc(k: ^R3D_King3d, mounted: bool) {
    k.mounted = mounted
    if mounted {
        k.jump = .None
        k.jump_age = 0
    }
}

@(private="file")
king3d_emit :: proc(k: ^R3D_King3d, kind: R3D_King3d_Event_Kind, foot: int, phase: f32) {
    if kind == .Footstep {
        k.footstep_count += 1
    } else if kind == .Takeoff {
        k.takeoff_count += 1
    } else {
        k.land_count += 1
    }
    append(&k.events, R3D_King3d_Event{kind = kind, foot = foot, phase = phase, speed = k.speed})
}

@(private="file")
king3d_begin_takeoff :: proc(k: ^R3D_King3d) {
    k.jump = .Takeoff
    k.jump_age = 0
    king3d_emit(k, .Takeoff, -1, 0)
}

@(private="file")
king3d_begin_land :: proc(k: ^R3D_King3d) {
    k.jump = .Land
    k.jump_age = 0
    king3d_emit(k, .Land, -1, 0)
}

@(private="file")
king3d_air_phase :: proc(k: ^R3D_King3d) {
    k.jump = k.vertical_velocity >= k.config.fall_velocity ? .Airborne : .Fall
    k.jump_age = 0
}

r3d_king3d_update :: proc(k: ^R3D_King3d, model: ^R3D_Model, kcc: ^R3D_Kcc, dt, yaw_rate: f32) {
    if k == nil || model == nil || kcc == nil { return }
    r3d_king3d_events_clear(k)
    step := max(dt, 0)
    k.speed = r3d_kcc_horizontal_speed(kcc)
    k.yaw_rate = yaw_rate
    k.vertical_velocity = kcc.vel.y
    k.state = k.mounted ? .Idle : r3d_king3d_classify(k.speed, yaw_rate, k.config.turn_rate)
    target := k.graph_idle
    if !k.mounted {
        if k.state == .Walk || k.state == .Run { target = k.graph_move }
        if k.state == .Turn_In_Place { target = k.graph_turn }
    }
    // local velocity: x along the facing's right (cross(forward, up)), y along it
    f := k.facing
    k.local_velocity = {kcc.vel.x * -f.y + kcc.vel.z * f.x, kcc.vel.x * f.x + kcc.vel.z * f.y}
    if k.strafe && k.graph_strafe >= 0 && !k.mounted && (k.state == .Walk || k.state == .Run) {
        target = k.graph_strafe
    }
    r3d_anim3d_set_blend2d(&k.graph, k.local_velocity)
    if k.graph_turn >= 0 && k.graph_turn < len(k.graph.states) {
        reference := max(k.config.turn_reference_rate, 0.01)
        k.graph.states[k.graph_turn].rate = clamp(math.abs(yaw_rate) / reference, 0.25, 2)
    }
    r3d_anim3d_update(&k.graph, &model.skeleton, model.clips[:], step, k.speed)
    for e in k.graph.events {
        if e.kind != .Marker { continue }
        if e.name == "foot_l" { king3d_emit(k, .Footstep, 0, e.phase) }
        if e.name == "foot_r" { king3d_emit(k, .Footstep, 1, e.phase) }
    }
    jumped := k.kcc_ready && kcc.jumps > k.last_jumps
    if k.mounted {
        k.jump = .None
        k.jump_age = 0
    } else if jumped {
        king3d_begin_takeoff(k)
    } else {
        switch k.jump {
        case .None:
            if !kcc.on_floor { king3d_air_phase(k) }
        case .Takeoff:
            if kcc.on_floor {
                king3d_begin_land(k)
            } else {
                k.jump_age += step
                if k.jump_age >= k.config.takeoff_duration { king3d_air_phase(k) }
            }
        case .Airborne, .Fall:
            if kcc.on_floor {
                king3d_begin_land(k)
            } else {
                k.jump_age += step
                if k.vertical_velocity >= k.config.fall_velocity {
                    k.jump = .Airborne
                } else {
                    k.jump = .Fall
                }
            }
        case .Land:
            if !kcc.on_floor {
                king3d_air_phase(k)
            } else {
                k.jump_age += step
                if k.jump_age >= k.config.land_duration {
                    k.jump = .None
                    k.jump_age = 0
                }
            }
        }
    }
    k.last_jumps = kcc.jumps
    k.was_grounded = kcc.on_floor
    k.kcc_ready = true
    k.locomotion = r3d_anim3d_blend1d(&k.graph.states[k.graph_move], model.clips[:], k.speed)
    r3d_anim3d_crossfade(&k.graph, &model.skeleton, model.clips[:], target, k.config.fade_duration, target != k.graph_idle)
}

@(private="file")
king3d_smooth :: proc(x: f32) -> f32 {
    v := clamp(x, 0, 1)
    return v * v * (3 - 2 * v)
}

@(private="file")
king3d_position :: proc(m: linalg.Matrix4f32) -> [3]f32 {
    return {m[0, 3], m[1, 3], m[2, 3]}
}

@(private="file")
king3d_rotate :: proc(model: ^R3D_Model, pose: ^R3D_Model_Pose, joint: int, axis: [3]f32, angle: f32) {
    if joint < 0 || joint >= len(model.skeleton.parents) || math.abs(angle) <= 1e-9 { return }
    r3d_pose_global(&model.skeleton, pose.local[:], pose.global[:])
    parent := model.skeleton.parents[joint]
    pq := R3D_QUAT_IDENTITY
    if parent >= 0 { pq = r3d_trs_from_matrix(pose.global[parent]).r }
    inverse := R3D_Quat{-pq.x, -pq.y, -pq.z, pq.w}
    delta := r3d_quat_axis_angle(axis, angle)
    q := r3d_quat_mul(r3d_quat_mul(inverse, delta), r3d_quat_mul(pq, pose.local[joint].r))
    pose.local[joint].r = r3d_quat_normalize(q)
}

@(private="file")
king3d_set_position :: proc(model: ^R3D_Model, pose: ^R3D_Model_Pose, joint: int, position: [3]f32) {
    if joint < 0 || joint >= len(model.skeleton.parents) { return }
    parent := model.skeleton.parents[joint]
    if parent >= 0 {
        inverse := linalg.inverse(pose.global[parent])
        pose.local[joint].t = r3d_mat4_transform_point(inverse, position)
    } else {
        pose.local[joint].t = position
    }
}

@(private="file")
king3d_side :: proc(pose: ^R3D_Model_Pose, joint: int) -> f32 {
    if joint < 0 || joint >= len(pose.global) { return 1 }
    return king3d_position(pose.global[joint]).x >= 0 ? 1 : -1
}

// Foot.L/R are children of Root in the King rig (IK targets), not of the
// shins: rotating a thigh or shin leaves the foot behind. Snapshot each foot's
// transform relative to its shin (pose.global must be current), then re-place
// the feet after the legs moved.
@(private="file")
king3d_feet_on_shins :: proc(k: ^R3D_King3d, pose: ^R3D_Model_Pose) -> (rel: [2]linalg.Matrix4f32) {
    for side in 0 ..< 2 {
        lower, foot := k.bones.lower_leg[side], k.bones.foot[side]
        if lower < 0 || foot < 0 { continue }
        rel[side] = linalg.inverse(pose.global[lower]) * pose.global[foot]
    }
    return
}

@(private="file")
king3d_carry_feet :: proc(k: ^R3D_King3d, pose: ^R3D_Model_Pose, model: ^R3D_Model, rel: [2]linalg.Matrix4f32) {
    r3d_pose_global(&model.skeleton, pose.local[:], pose.global[:])
    for side in 0 ..< 2 {
        lower, foot := k.bones.lower_leg[side], k.bones.foot[side]
        if lower < 0 || foot < 0 { continue }
        want := pose.global[lower] * rel[side]
        parent := model.skeleton.parents[foot]
        local := parent >= 0 ? linalg.inverse(pose.global[parent]) * want : want
        trs := r3d_trs_from_matrix(local)
        pose.local[foot].t = trs.t
        pose.local[foot].r = trs.r
    }
    r3d_pose_global(&model.skeleton, pose.local[:], pose.global[:])
}

@(private="file")
king3d_seated :: proc(k: ^R3D_King3d, pose: ^R3D_Model_Pose, model: ^R3D_Model) {
    r3d_pose_global(&model.skeleton, pose.local[:], pose.global[:])
    rel := king3d_feet_on_shins(k, pose)
    for side in 0 ..< 2 {
        upper := k.bones.upper_leg[side]
        lower := k.bones.lower_leg[side]
        out := king3d_side(pose, upper)
        king3d_rotate(model, pose, upper, {0, 0, 1}, out * math.to_radians(f32(24)))
        king3d_rotate(model, pose, upper, {1, 0, 0}, -math.to_radians(f32(72)))
        king3d_rotate(model, pose, lower, {1, 0, 0}, math.to_radians(f32(78)))
        king3d_rotate(model, pose, k.bones.upper_arm[side], {1, 0, 0}, -math.to_radians(f32(25)))
        king3d_rotate(model, pose, k.bones.lower_arm[side], {1, 0, 0}, -math.to_radians(f32(45)))
    }
    king3d_carry_feet(k, pose, model, rel)
}

@(private="file")
king3d_jump_values :: proc(k: ^R3D_King3d) {
    k.crouch = 0
    k.tuck = 0
    k.arms = 0
    k.squash = 0
    k.fall_amount = 0
    switch k.jump {
    case .None:
    case .Takeoff:
        u := king3d_smooth(k.jump_age / max(k.config.takeoff_duration, 1e-5))
        k.crouch = 1 - u
        k.tuck = 0.35 * u
        k.arms = 0.6 + 0.4 * u
    case .Airborne:
        k.tuck = 0.55 + 0.25 * clamp(math.abs(k.vertical_velocity) / 4, 0, 1)
        k.arms = 0.8
    case .Fall:
        k.fall_amount = clamp(-k.vertical_velocity / 5, 0.2, 1)
        k.tuck = 0.3 - 0.2 * k.fall_amount
        k.arms = 1
    case .Land:
        u := king3d_smooth(k.jump_age / max(k.config.land_duration, 1e-5))
        k.crouch = 1 - u
        k.squash = 1 - u
        k.arms = 0.4 * (1 - u)
    }
}

@(private="file")
king3d_jump_pose :: proc(k: ^R3D_King3d, pose: ^R3D_Model_Pose, model: ^R3D_Model) {
    king3d_jump_values(k)
    // Takeoff and landing crouch with the feet planted: lower the pelvis and
    // bend the knees forward with two-bone IK back onto the animated feet. In
    // the air the legs tuck by rotation and the feet ride on the shins.
    grounded := k.jump == .Takeoff || k.jump == .Land
    feet: [2][3]f32
    for side in 0 ..< 2 {
        if k.bones.foot[side] >= 0 { feet[side] = king3d_position(pose.global[k.bones.foot[side]]) }
    }
    rel := king3d_feet_on_shins(k, pose)
    if k.bones.pelvis >= 0 {
        p := king3d_position(pose.global[k.bones.pelvis])
        p.y -= 0.12 * k.crouch + 0.02 * k.tuck
        king3d_set_position(model, pose, k.bones.pelvis, p)
        pose.local[k.bones.pelvis].s *= {1 + 0.06 * k.squash, 1 - 0.16 * k.squash, 1 + 0.06 * k.squash}
    }
    king3d_rotate(model, pose, k.bones.spine, {1, 0, 0}, math.to_radians(f32(18)) * k.crouch - math.to_radians(f32(10)) * k.tuck + math.to_radians(f32(12)) * k.fall_amount)
    for side in 0 ..< 2 {
        out := king3d_side(pose, k.bones.upper_leg[side])
        if !grounded {
            // -X rotation swings the thigh forward (+Z), +X folds the shin back:
            // the knee leads, as in a tuck.
            upper := -math.to_radians(f32(42)) * k.tuck + math.to_radians(f32(12)) * k.fall_amount
            lower := math.to_radians(f32(68)) * k.tuck - math.to_radians(f32(12)) * k.fall_amount
            king3d_rotate(model, pose, k.bones.upper_leg[side], {1, 0, 0}, upper)
            king3d_rotate(model, pose, k.bones.lower_leg[side], {1, 0, 0}, lower)
        }
        king3d_rotate(model, pose, k.bones.upper_arm[side], {1, 0, 0}, math.to_radians(f32(48)) * k.crouch - math.to_radians(f32(38)) * k.arms + math.to_radians(f32(20)) * k.fall_amount)
        king3d_rotate(model, pose, k.bones.upper_arm[side], {0, 0, 1}, out * math.to_radians(f32(50)) * k.fall_amount)
        king3d_rotate(model, pose, k.bones.lower_arm[side], {1, 0, 0}, math.to_radians(f32(52)) * k.crouch - math.to_radians(f32(35)) * k.arms)
    }
    if grounded {
        r3d_pose_global(&model.skeleton, pose.local[:], pose.global[:])
        for side in 0 ..< 2 {
            upper, lower, foot := k.bones.upper_leg[side], k.bones.lower_leg[side], k.bones.foot[side]
            if upper < 0 || lower < 0 || foot < 0 { continue }
            pole := king3d_position(pose.global[lower]) + R3D_KING3D_FORWARD
            r3d_ik3d_two_bone(&model.skeleton, pose.local[:], pose.global[:], upper, lower, foot, feet[side], pole, 1)
        }
    } else {
        king3d_carry_feet(k, pose, model, rel)
    }
}

r3d_king3d_evaluate :: proc(k: ^R3D_King3d, pose: ^R3D_Model_Pose, model: ^R3D_Model) {
    if k == nil || pose == nil || model == nil { return }
    if len(pose.local) < len(model.skeleton.rest) || len(pose.global) < len(model.skeleton.rest) { return }
    r3d_anim3d_evaluate(&k.graph, &model.skeleton, model.clips[:], pose.local[:])
    r3d_model_pose_finish(pose, model)
    if k.mounted {
        k.crouch = 0
        k.tuck = 0
        k.arms = 0
        k.squash = 0
        k.fall_amount = 0
        king3d_seated(k, pose, model)
    } else if k.jump != .None {
        king3d_jump_pose(k, pose, model)
    } else {
        king3d_jump_values(k)
        if k.state == .Turn_In_Place && math.abs(k.yaw_rate) > 1e-6 {
            king3d_rotate(model, pose, k.bones.spine, {0, 1, 0}, -0.08 * clamp(k.yaw_rate / max(k.config.turn_reference_rate, 0.01), -1, 1))
        }
    }
    r3d_model_pose_finish(pose, model)
}

// Grounds the feet of an evaluated on-foot pose on the collision world drawn
// with options.model_matrix. Each foot keeps its animated height above the model
// floor (so swinging feet stay lifted and flat ground leaves the clip alone),
// measured from the ground straight below it instead of the character's floor.
// Planted feet (animated sole lower than plant_height) are also turned onto the
// ground plane and lifted/lowered so their lowest sole point touches it. The
// pelvis drops for the lower foot; knees bend towards the character's forward.
r3d_king3d_ground_ik :: proc(k: ^R3D_King3d, pose: ^R3D_Model_Pose, model: ^R3D_Model, world: ^R3D_Collision_World, options: R3D_King3d_Ground_Options) -> (out: R3D_King3d_Ground_Result) {
    if k == nil { return }
    // The landing squash stays grounded: its crouch keeps the animated feet
    // planted, so the same ray/plane solve puts the soles on flat ground and
    // slopes through the squash (it used to skip, leaving the land pose ~5 cm
    // off the ground).
    if pose == nil || model == nil || world == nil || k.mounted || k.jump == .Takeoff || k.jump == .Airborne || k.jump == .Fall {
        r3d_king3d_release_feet(k)
        return
    }
    if options.weight <= 0 || options.ray_depth <= 0 { return }
    if k.bones.pelvis < 0 { return }
    for side in 0 ..< 2 {
        if k.bones.upper_leg[side] < 0 || k.bones.lower_leg[side] < 0 || k.bones.foot[side] < 0 { return }
    }
    mm := options.model_matrix
    model_scale := linalg.length([3]f32{mm[0, 0], mm[1, 0], mm[2, 0]})
    if !(model_scale > 1e-6) || math.is_nan(model_scale) || math.is_inf(model_scale) { return }
    inverse_model := linalg.inverse(mm)
    r3d_pose_global(&model.skeleton, pose.local[:], pose.global[:])
    root_y := mm[1, 3]
    feet: [2]R3D_Ik3d_Foot_Target
    tilt: [2]R3D_Quat
    for side in 0 ..< 2 {
        upper := k.bones.upper_leg[side]
        lower := k.bones.lower_leg[side]
        end := k.bones.foot[side]
        foot_model := king3d_position(pose.global[end])
        world_end := r3d_mat4_transform_point(mm, foot_model)
        lift := world_end.y - root_y
        sole_lift := lift - k.ankle_height[side] * model_scale
        plant := options.plant_height > 0 ? 1 - king3d_smooth(sole_lift / options.plant_height) : 0
        // stance-foot lock: keep a planted foot where it touched down; a lock
        // that trails the clip too far (teleport, turn) re-plants under the foot
        offset := k.lock_offset[side]
        if plant > 0.9 {
            if !k.locked[side] {
                k.locked[side] = true
                k.lock_pos[side] = world_end + {offset.x, 0, offset.y}
            }
            offset = {k.lock_pos[side].x - world_end.x, k.lock_pos[side].z - world_end.z}
            if linalg.length(offset) > options.lock_max_offset {
                offset = {}
                k.lock_pos[side] = world_end
            }
        } else {
            k.locked[side] = false
            offset *= clamp(options.lock_release, 0, 1)
            if linalg.length(offset) > options.lock_max_offset { offset = {} }
        }
        k.lock_offset[side] = offset
        world_end.x += offset.x
        world_end.z += offset.y
        origin := world_end + {0, options.ray_height, 0}
        distance, normal, hit := r3d_raycast(world, origin, {0, -1, 0}, options.ray_depth, options.mask)
        out.hits[side] = hit
        out.distances[side] = distance
        out.normals[side] = normal
        tilt[side] = R3D_QUAT_IDENTITY
        if !hit { continue }
        ground := origin + {0, -distance, 0}
        target := [3]f32{world_end.x, ground.y + lift + options.clearance, world_end.z}
        if plant > 0 && normal.y > 0.2 && k.sole_count[side] > 0 {
            n_model := linalg.normalize0(king3d_vector(inverse_model, normal))
            up := [3]f32{0, 1, 0}
            axis := linalg.cross(up, n_model)
            if l := linalg.length(axis); l > 1e-6 {
                tilt[side] = r3d_quat_axis_angle(axis / l, math.atan2(l, linalg.dot(up, n_model)) * plant)
            }
            // lowest sole point against the ground plane through the hit
            need := -max(f32)
            for i in 0 ..< k.sole_count[side] {
                rel := r3d_mat4_transform_point(pose.global[end], k.soles[side][i]) - foot_model
                p := target + king3d_vector(mm, r3d_quat_rotate(tilt[side], rel))
                plane_y := ground.y - (normal.x * (p.x - ground.x) + normal.z * (p.z - ground.z)) / normal.y
                need = max(need, plane_y - p.y)
            }
            target.y += need * plant
        }
        out.targets[side] = target
        pole_model := king3d_position(pose.global[lower]) + R3D_KING3D_FORWARD * (options.pole_distance / model_scale)
        feet[side] = {
            upper = upper,
            lower = lower,
            end = end,
            target = target,
            pole = r3d_mat4_transform_point(mm, pole_model),
            weight = options.weight,
            world_space = true,
        }
    }
    if !out.hits[0] || !out.hits[1] { return }
    ik_options := R3D_Ik3d_Ground_Options{
        pelvis = k.bones.pelvis,
        model_matrix = mm,
        max_pelvis_drop = options.max_pelvis_drop / model_scale,
        max_foot_correction = options.max_foot_correction / model_scale,
    }
    out.solve = r3d_ik3d_ground_feet(pose, model, feet, ik_options)
    if out.solve.ok {
        for side in 0 ..< 2 {
            if tilt[side] == R3D_QUAT_IDENTITY { continue }
            end := k.bones.foot[side]
            parent := model.skeleton.parents[end]
            pq := R3D_QUAT_IDENTITY
            if parent >= 0 { pq = r3d_trs_from_matrix(pose.global[parent]).r }
            inverse := R3D_Quat{-pq.x, -pq.y, -pq.z, pq.w}
            q := r3d_quat_mul(r3d_quat_mul(inverse, r3d_quat_mul(tilt[side], pq)), pose.local[end].r)
            pose.local[end].r = r3d_quat_normalize(q)
        }
        r3d_model_pose_finish(pose, model)
    }
    return
}

// Drops the stance-foot locks (teleports, jumps, mounting).
r3d_king3d_release_feet :: proc(k: ^R3D_King3d) {
    if k == nil { return }
    k.locked = {}
    k.lock_offset = {}
}

// Lowest rest-pose skinned vertices dominated by each foot bone, stored in the
// foot bone's local space.
@(private="file")
king3d_find_soles :: proc(k: ^R3D_King3d, model: ^R3D_Model) {
    n := len(model.skeleton.parents)
    if n == 0 { return }
    global := make([]linalg.Matrix4f32, n, context.temp_allocator)
    r3d_pose_global(&model.skeleton, model.skeleton.rest[:], global)
    for side in 0 ..< 2 {
        foot := k.bones.foot[side]
        if foot < 0 { continue }
        inverse_foot := linalg.inverse(global[foot])
        candidates := make([dynamic][3]f32, context.temp_allocator)
        low := max(f32)
        for &prim in model.prims {
            if prim.skin < 0 || prim.skin >= len(model.skins) || prim.gear { continue }
            skin := &model.skins[prim.skin]
            for v in prim.vertices {
                best, best_w := -1, f32(0)
                for j in 0 ..< 4 {
                    if v.weights[j] > best_w && int(v.joints[j]) < len(skin.joints) { best, best_w = skin.joints[int(v.joints[j])], v.weights[j] }
                }
                if best != foot || best_w < 0.5 { continue }
                p: [3]f32
                total: f32
                for j in 0 ..< 4 {
                    w := v.weights[j]
                    if w <= 0 || int(v.joints[j]) >= len(skin.joints) { continue }
                    m := global[skin.joints[int(v.joints[j])]] * skin.inverse_bind[int(v.joints[j])]
                    p += r3d_mat4_transform_point(m, v.pos) * w
                    total += w
                }
                if total <= 1e-6 { continue }
                p /= total
                low = min(low, p.y)
                append(&candidates, p)
            }
        }
        count := 0
        // keep the sole band (within 1.5 cm of the lowest point), spread along it
        sole := make([dynamic][3]f32, context.temp_allocator)
        for p in candidates {
            if p.y <= low + 0.015 { append(&sole, p) }
        }
        stride := max(len(sole) / R3D_KING3D_SOLE_POINTS, 1)
        for i := 0; i < len(sole) && count < R3D_KING3D_SOLE_POINTS; i += stride {
            k.soles[side][count] = r3d_mat4_transform_point(inverse_foot, sole[i])
            count += 1
        }
        k.sole_count[side] = count
        if count > 0 { k.ankle_height[side] = king3d_position(global[foot]).y - low }
    }
}

// World-space leg diagnostics for the evaluated pose (pose.global current) drawn
// with model_matrix; world may be nil (no sole heights).
r3d_king3d_leg_metrics :: proc(k: ^R3D_King3d, pose: ^R3D_Model_Pose, model_matrix: linalg.Matrix4f32, world: ^R3D_Collision_World = nil, mask: u32 = R3D_COL_PLAYER) -> (m: R3D_King3d_Leg_Metrics) {
    if k == nil || pose == nil { return }
    forward := linalg.normalize0([3]f32{model_matrix[0, 2], model_matrix[1, 2], model_matrix[2, 2]})
    for side in 0 ..< 2 {
        u, l, f := k.bones.upper_leg[side], k.bones.lower_leg[side], k.bones.foot[side]
        if u < 0 || l < 0 || f < 0 || f >= len(pose.global) { continue }
        m.hip[side] = r3d_mat4_transform_point(model_matrix, king3d_position(pose.global[u]))
        m.knee[side] = r3d_mat4_transform_point(model_matrix, king3d_position(pose.global[l]))
        m.ankle[side] = r3d_mat4_transform_point(model_matrix, king3d_position(pose.global[f]))
        line := m.ankle[side] - m.hip[side]
        offset := m.knee[side] - m.hip[side]
        if l2 := linalg.length2(line); l2 > 1e-12 { offset -= line * (linalg.dot(offset, line) / l2) }
        m.knee_forward[side] = linalg.dot(offset, forward)
        if world == nil { continue }
        foot_world := model_matrix * pose.global[f]
        lowest := max(f32)
        top := -max(f32)
        for i in 0 ..< k.sole_count[side] {
            p := r3d_mat4_transform_point(foot_world, k.soles[side][i])
            distance, _, hit := r3d_raycast(world, p + {0, 1.5, 0}, {0, -1, 0}, 4, mask)
            if !hit { continue }
            h := p.y - (p.y + 1.5 - distance)
            if h < lowest { lowest = h; m.contact[side] = p }
            top = max(top, h)
            m.sole_hit[side] = true
        }
        if m.sole_hit[side] { m.sole_height[side] = lowest; m.sole_top[side] = top }
    }
    return
}

@(private="file")
king3d_vector :: proc(m: linalg.Matrix4f32, v: [3]f32) -> [3]f32 {
    return {m[0, 0] * v.x + m[0, 1] * v.y + m[0, 2] * v.z, m[1, 0] * v.x + m[1, 1] * v.y + m[1, 2] * v.z, m[2, 0] * v.x + m[2, 1] * v.y + m[2, 2] * v.z}
}

@(private="file")
king3d_stride :: proc(model: ^R3D_Model, clip: int, stride_speed: f32) -> f32 {
    if clip < 0 || clip >= len(model.clips) { return 0 }
    return max(stride_speed, 0) * model.clips[clip].duration
}

// The strafe blend space, when the rig names back, left and right clips and
// all of them show a stance: every clip sits at the velocity its planted foot
// implies (so playback keeps the feet still), idle at the centre.
@(private="file")
king3d_add_strafe :: proc(k: ^R3D_King3d, model: ^R3D_Model, rig: R3D_Humanoid_Rig) {
    names := [3]string{rig.back, rig.left, rig.right}
    for n, i in names { k.strafe_clips[i] = len(n) > 0 ? r3d_anim_find_clip(model.clips[:], n) : -1 }
    if k.clips[0] < 0 || k.clips[1] < 0 || k.clips[2] < 0 { return }
    for c in k.strafe_clips { if c < 0 { return } }
    vel: [3][2]f32
    for c, i in k.strafe_clips {
        // model +X is the character's left (R3D_KING3D_FORWARD +Z, UpperLeg.L at +X): local x (right) = -model x
        v := r3d_king3d_clip_ground_velocity(model, c, k.bones.foot) * k.config.model_scale
        vel[i] = {-v.x, v.y}
        if linalg.length(vel[i]) < 0.05 { return }
    }
    // align the cycles on the left foot's mid-stance (the walk's is the reference)
    ref := king3d_stance_phase(model, k.clips[1], k.bones.foot[0])
    offset :: proc(model: ^R3D_Model, clip, foot: int, ref: f32) -> f32 {
        s := king3d_stance_phase(model, clip, foot)
        return s < 0 || ref < 0 ? 0 : s - ref
    }
    k.graph_strafe = r3d_anim3d_add_blend2d_state(&k.graph, "strafe")
    r3d_anim3d_add_blend2d_point(&k.graph, k.graph_strafe, k.clips[0], {0, 0})
    r3d_anim3d_add_blend2d_point(&k.graph, k.graph_strafe, k.clips[1], {0, k.config.walk_stride_speed})
    r3d_anim3d_add_blend2d_point(&k.graph, k.graph_strafe, k.clips[2], {0, k.config.run_stride_speed}, 0, offset(model, k.clips[2], k.bones.foot[0], ref))
    for c, i in k.strafe_clips { r3d_anim3d_add_blend2d_point(&k.graph, k.graph_strafe, c, vel[i], 0, offset(model, c, k.bones.foot[0], ref)) }
}

// Run's phase offset against Walk in the move blend: the left foot's
// mid-stance of both clips at the same shared phase, so a walk / run mix does
// not blend one leg's stance with the other's (a stumble or limp while the
// speed changes). 0 when either clip has no clear stance.
@(private="file")
king3d_run_phase_offset :: proc(k: ^R3D_King3d, model: ^R3D_Model) -> f32 {
    ref := king3d_stance_phase(model, k.clips[1], k.bones.foot[0])
    s := king3d_stance_phase(model, k.clips[2], k.bones.foot[0])
    if ref < 0 || s < 0 { return 0 }
    d := s - ref
    return d - math.floor(d)
}

// Phase (0..1) in the middle of a foot's stance in a looping clip: the
// circular mean of the phases where the foot is within 1.5 cm of its lowest
// height. -1 when the clip or foot is missing.
@(private="file")
king3d_stance_phase :: proc(model: ^R3D_Model, clip, foot: int) -> f32 {
    if clip < 0 || clip >= len(model.clips) || foot < 0 || model.clips[clip].duration <= 0 { return -1 }
    N :: 96
    c := &model.clips[clip]
    n := len(model.skeleton.parents)
    local := make([]R3D_Trs, n, context.temp_allocator)
    global := make([]linalg.Matrix4f32, n, context.temp_allocator)
    h: [N]f32
    low := max(f32)
    for i in 0 ..< N {
        r3d_anim_clip_sample(&model.skeleton, c, c.duration * f32(i) / N, true, local)
        r3d_pose_global(&model.skeleton, local, global)
        h[i] = global[foot][1, 3]
        low = min(low, h[i])
    }
    sx, sy: f32
    for i in 0 ..< N {
        if h[i] - low > 0.015 { continue }
        a := f32(i) / N * math.TAU
        sx += math.cos(a)
        sy += math.sin(a)
    }
    if sx == 0 && sy == 0 { return -1 }
    p := math.atan2(sy, sx) / math.TAU
    return p - math.floor(p)
}

// Strafing on or off; while on (and the rig has strafe clips) the body faces
// `facing` (world xz, e.g. towards a locked-on foe) and the legs follow the
// velocity relative to it.
r3d_king3d_set_strafe :: proc(k: ^R3D_King3d, on: bool, facing: [2]f32 = {0, 1}) {
    k.strafe = on
    if l := linalg.length(facing); l > 1e-5 { k.facing = facing / l }
}

@(private="file")
king3d_measure_strides :: proc(k: ^R3D_King3d, model: ^R3D_Model) {
    walk := r3d_king3d_clip_ground_speed(model, k.clips[1], k.bones.foot)
    run := r3d_king3d_clip_ground_speed(model, k.clips[2], k.bones.foot)
    if walk > 0.05 { k.config.walk_stride_speed = walk * k.config.model_scale }
    if run > 0.05 { k.config.run_stride_speed = run * k.config.model_scale }
}

// Mean backwards speed (model units / s, along model -Z) of the planted foot in
// an in-place locomotion clip at playback rate 1: the speed the body has to move
// for that foot to stay put on the ground. A foot is planted while it is within
// 1.5 cm (model units) of its lowest height in the cycle. 0 = no stance found.
r3d_king3d_clip_ground_speed :: proc(model: ^R3D_Model, clip: int, feet: [2]int) -> f32 {
    return max(r3d_king3d_clip_ground_velocity(model, clip, feet).y, 0)
}

// The body velocity (model units / s, model xz: x = +X, y = +Z) an in-place
// clip implies: minus the mean velocity of the planted foot. Forward clips
// give (0, +), backward (0, -), sidesteps (+/-, 0). {0, 0} = no stance found.
r3d_king3d_clip_ground_velocity :: proc(model: ^R3D_Model, clip: int, feet: [2]int) -> [2]f32 {
    if model == nil || clip < 0 || clip >= len(model.clips) || model.clips[clip].duration <= 0 { return {} }
    N :: 96
    c := &model.clips[clip]
    n := len(model.skeleton.parents)
    local := make([]R3D_Trs, n, context.temp_allocator)
    global := make([]linalg.Matrix4f32, n, context.temp_allocator)
    track: [2][N][3]f32
    for i in 0 ..< N {
        r3d_anim_clip_sample(&model.skeleton, c, c.duration * f32(i) / N, true, local)
        r3d_pose_global(&model.skeleton, local, global)
        for side in 0 ..< 2 {
            if feet[side] >= 0 && feet[side] < n { track[side][i] = king3d_position(global[feet[side]]) }
        }
    }
    sum: [2]f32
    count: int
    dt := c.duration / N
    for side in 0 ..< 2 {
        if feet[side] < 0 || feet[side] >= n { continue }
        low := max(f32)
        for i in 0 ..< N { low = min(low, track[side][i].y) }
        for i in 0 ..< N {
            j := (i + 1) % N
            if track[side][i].y - low > 0.015 || track[side][j].y - low > 0.015 { continue }
            sum += -[2]f32{track[side][j].x - track[side][i].x, track[side][j].z - track[side][i].z} / dt
            count += 1
        }
    }
    return count > 0 ? sum / f32(count) : {}
}

// Like r3d_king3d_clip_ground_speed, but the median of the planted foot's
// backward speeds instead of the mean. For motion capture: the 1.5 cm band also
// holds the heel strike and the roll onto the toes, where the ankle moves slower
// than the planted sole, and the mean read the realistic knight's walk 23 % slow
// (it then played too fast and its feet slid). Stylised clips (the King) are
// measured better by the mean, which stays the default.
r3d_king3d_clip_ground_speed_median :: proc(model: ^R3D_Model, clip: int, feet: [2]int) -> f32 {
    if model == nil || clip < 0 || clip >= len(model.clips) || model.clips[clip].duration <= 0 { return 0 }
    N :: 96
    c := &model.clips[clip]
    n := len(model.skeleton.parents)
    local := make([]R3D_Trs, n, context.temp_allocator)
    global := make([]linalg.Matrix4f32, n, context.temp_allocator)
    track: [2][N][3]f32
    for i in 0 ..< N {
        r3d_anim_clip_sample(&model.skeleton, c, c.duration * f32(i) / N, true, local)
        r3d_pose_global(&model.skeleton, local, global)
        for side in 0 ..< 2 {
            if feet[side] >= 0 && feet[side] < n { track[side][i] = king3d_position(global[feet[side]]) }
        }
    }
    v := make([dynamic]f32, 0, 2 * N, context.temp_allocator)
    dt := c.duration / N
    for side in 0 ..< 2 {
        if feet[side] < 0 || feet[side] >= n { continue }
        low := max(f32)
        for i in 0 ..< N { low = min(low, track[side][i].y) }
        for i in 0 ..< N {
            j := (i + 1) % N
            if track[side][i].y - low > 0.015 || track[side][j].y - low > 0.015 { continue }
            append(&v, -(track[side][j].z - track[side][i].z) / dt)
        }
    }
    return len(v) > 0 ? king3d_median(v[:]) : 0
}

// Re-measures the Walk / Run stride speeds with r3d_king3d_clip_ground_speed_median
// (times the model scale) and re-strides the move blend. Call after r3d_king3d_init
// for motion-capture locomotion.
r3d_king3d_use_median_strides :: proc(k: ^R3D_King3d, model: ^R3D_Model) {
    if k == nil || model == nil || k.graph_move < 0 { return }
    walk := r3d_king3d_clip_ground_speed_median(model, k.clips[1], k.bones.foot)
    run := r3d_king3d_clip_ground_speed_median(model, k.clips[2], k.bones.foot)
    if walk > 0.05 { k.config.walk_stride_speed = walk * k.config.model_scale }
    if run > 0.05 { k.config.run_stride_speed = run * k.config.model_scale }
    for &p in k.graph.states[k.graph_move].points {
        if p.clip == k.clips[1] && p.speed > 0 { p.stride = king3d_stride(model, k.clips[1], k.config.walk_stride_speed) }
        if p.clip == k.clips[2] && p.speed > 0 { p.stride = king3d_stride(model, k.clips[2], k.config.run_stride_speed) }
    }
    if k.graph_strafe >= 0 {
        for &p in k.graph.states[k.graph_strafe].points {
            if p.clip == k.clips[1] { p.pos = {0, k.config.walk_stride_speed}; p.speed = k.config.walk_stride_speed }
            if p.clip == k.clips[2] { p.pos = {0, k.config.run_stride_speed}; p.speed = k.config.run_stride_speed }
        }
    }
}

@(private="file")
king3d_median :: proc(v: []f32) -> f32 {
    slice.sort(v)
    m := len(v) / 2
    return len(v) % 2 == 1 ? v[m] : 0.5 * (v[m - 1] + v[m])
}
