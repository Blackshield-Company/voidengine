package voidengine

import "core:math"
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
    walk_clip_speed, run_clip_speed: f32,
    turn_rate, turn_reference_rate: f32,
    fade_duration, takeoff_duration, land_duration: f32,
    fall_velocity: f32,
}

R3D_King3d_Ground_Options :: struct {
    model_matrix: linalg.Matrix4f32,
    mask: u32,
    ray_height, ray_depth, clearance, pole_distance: f32,
    max_pelvis_drop, max_foot_correction, weight: f32,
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
}


R3D_KING3D_SOLE_POINTS :: 16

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
    if kcc != nil {
        c.walk_clip_speed = max(kcc.walk_speed, 0.01)
        c.run_clip_speed = max(kcc.run_speed, c.walk_clip_speed + 0.01)
    }
    return
}

r3d_king3d_ground_options :: proc(model_matrix: linalg.Matrix4f32) -> R3D_King3d_Ground_Options {
    return {
        model_matrix = model_matrix,
        mask = R3D_COL_PLAYER,
        ray_height = 1.5,
        ray_depth = 4,
        clearance = 0.02,
        pole_distance = 1,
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
king3d_find_bones :: proc(s: ^R3D_Skeleton) -> (b: R3D_King3d_Bones) {
    b.root = r3d_skeleton_find(s, "Root")
    b.pelvis = r3d_skeleton_find(s, "Hips")
    b.spine = r3d_skeleton_find(s, "Spine")
    b.head = r3d_skeleton_find(s, "Head")
    b.upper_leg = {-1, -1}
    b.lower_leg = {-1, -1}
    b.foot = {-1, -1}
    b.upper_arm = {-1, -1}
    b.lower_arm = {-1, -1}
    b.upper_leg[0] = r3d_skeleton_find(s, "UpperLeg.L")
    b.upper_leg[1] = r3d_skeleton_find(s, "UpperLeg.R")
    b.lower_leg[0] = r3d_skeleton_find(s, "LowerLeg.L")
    b.lower_leg[1] = r3d_skeleton_find(s, "LowerLeg.R")
    b.foot[0] = r3d_skeleton_find(s, "Foot.L")
    b.foot[1] = r3d_skeleton_find(s, "Foot.R")
    b.upper_arm[0] = r3d_skeleton_find(s, "UpperArm.L")
    b.upper_arm[1] = r3d_skeleton_find(s, "UpperArm.R")
    b.lower_arm[0] = r3d_skeleton_find(s, "LowerArm.L")
    b.lower_arm[1] = r3d_skeleton_find(s, "LowerArm.R")
    return
}

r3d_king3d_init :: proc(k: ^R3D_King3d, model: ^R3D_Model, kcc: ^R3D_Kcc = nil) -> bool {
    k^ = {}
    k.config = r3d_king3d_default_config(kcc)
    k.graph_idle = -1
    k.graph_move = -1
    k.graph_turn = -1
    k.clips = {-1, -1, -1}
    if model == nil { return false }
    k.bones = king3d_find_bones(&model.skeleton)
    king3d_find_soles(k, model)
    k.clips[0] = r3d_anim_find_clip(model.clips[:], "Idle")
    k.clips[1] = r3d_anim_find_clip(model.clips[:], "Walk")
    k.clips[2] = r3d_anim_find_clip(model.clips[:], "Run")
    r3d_anim3d_init(&k.graph)
    k.graph_idle = r3d_anim3d_add_clip_state(&k.graph, "idle", k.clips[0])
    k.graph_move = r3d_anim3d_add_blend_state(&k.graph, "move")
    k.graph_turn = r3d_anim3d_add_clip_state(&k.graph, "turn", k.clips[1])
    r3d_anim3d_add_blend_point(&k.graph, k.graph_move, {clip = k.clips[0], speed = 0, stride = 0})
    r3d_anim3d_add_blend_point(&k.graph, k.graph_move, {clip = k.clips[1], speed = k.config.walk_clip_speed})
    r3d_anim3d_add_blend_point(&k.graph, k.graph_move, {clip = k.clips[2], speed = k.config.run_clip_speed})
    for state in ([]int{k.graph_move, k.graph_turn}) {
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

@(private="file")
king3d_seated :: proc(k: ^R3D_King3d, pose: ^R3D_Model_Pose, model: ^R3D_Model) {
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
    feet: [2][3]f32
    for side in 0 ..< 2 {
        if k.bones.foot[side] >= 0 { feet[side] = king3d_position(pose.global[k.bones.foot[side]]) }
    }
    if k.bones.pelvis >= 0 {
        p := king3d_position(pose.global[k.bones.pelvis])
        p.y -= 0.12 * k.crouch + 0.02 * k.tuck
        king3d_set_position(model, pose, k.bones.pelvis, p)
        pose.local[k.bones.pelvis].s *= {1 + 0.06 * k.squash, 1 - 0.16 * k.squash, 1 + 0.06 * k.squash}
    }
    king3d_rotate(model, pose, k.bones.spine, {1, 0, 0}, math.to_radians(f32(18)) * k.crouch - math.to_radians(f32(10)) * k.tuck + math.to_radians(f32(12)) * k.fall_amount)
    for side in 0 ..< 2 {
        out := king3d_side(pose, k.bones.upper_leg[side])
        upper := -math.to_radians(f32(58)) * k.crouch - math.to_radians(f32(42)) * k.tuck + math.to_radians(f32(12)) * k.fall_amount
        lower := math.to_radians(f32(82)) * k.crouch + math.to_radians(f32(68)) * k.tuck - math.to_radians(f32(12)) * k.fall_amount
        king3d_rotate(model, pose, k.bones.upper_leg[side], {1, 0, 0}, upper)
        king3d_rotate(model, pose, k.bones.lower_leg[side], {1, 0, 0}, lower)
        king3d_rotate(model, pose, k.bones.upper_arm[side], {1, 0, 0}, math.to_radians(f32(48)) * k.crouch - math.to_radians(f32(38)) * k.arms + math.to_radians(f32(20)) * k.fall_amount)
        king3d_rotate(model, pose, k.bones.upper_arm[side], {0, 0, 1}, out * math.to_radians(f32(50)) * k.fall_amount)
        king3d_rotate(model, pose, k.bones.lower_arm[side], {1, 0, 0}, math.to_radians(f32(52)) * k.crouch - math.to_radians(f32(35)) * k.arms)
    }
    if k.jump == .Airborne || k.jump == .Fall {
        r3d_pose_global(&model.skeleton, pose.local[:], pose.global[:])
        for side in 0 ..< 2 {
            p := feet[side] + {0, 0.12 * k.tuck + 0.03 * k.arms, -0.08 * k.tuck}
            king3d_set_position(model, pose, k.bones.foot[side], p)
        }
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

r3d_king3d_ground_ik :: proc(k: ^R3D_King3d, pose: ^R3D_Model_Pose, model: ^R3D_Model, world: ^R3D_Collision_World, options: R3D_King3d_Ground_Options) -> (out: R3D_King3d_Ground_Result) {
    if k == nil || pose == nil || model == nil || world == nil || k.mounted { return }
    if k.jump == .Takeoff || k.jump == .Airborne || k.jump == .Fall { return }
    if k.squash > 0 { return }
    if options.weight <= 0 || options.ray_depth <= 0 { return }
    if k.bones.pelvis < 0 { return }
    for side in 0 ..< 2 {
        if k.bones.upper_leg[side] < 0 || k.bones.lower_leg[side] < 0 || k.bones.foot[side] < 0 { return }
    }
    model_scale := linalg.length([3]f32{options.model_matrix[0, 0], options.model_matrix[1, 0], options.model_matrix[2, 0]})
    if !(model_scale > 1e-6) || math.is_nan(model_scale) || math.is_inf(model_scale) { return }
    r3d_pose_global(&model.skeleton, pose.local[:], pose.global[:])
    feet: [2]R3D_Ik3d_Foot_Target
    for side in 0 ..< 2 {
        upper := k.bones.upper_leg[side]
        lower := k.bones.lower_leg[side]
        end := k.bones.foot[side]
        world_end := r3d_mat4_transform_point(options.model_matrix, king3d_position(pose.global[end]))
        origin := world_end + {0, options.ray_height, 0}
        distance, normal, hit := r3d_raycast(world, origin, {0, -1, 0}, options.ray_depth, options.mask)
        out.hits[side] = hit
        out.distances[side] = distance
        out.normals[side] = normal
        if !hit { continue }
        target := origin + {0, -distance + options.clearance, 0}
        out.targets[side] = target
        pole_model := king3d_position(pose.global[lower]) + {0, 0.2, -options.pole_distance / model_scale}
        feet[side] = {
            upper = upper,
            lower = lower,
            end = end,
            target = target,
            pole = r3d_mat4_transform_point(options.model_matrix, pole_model),
            weight = options.weight,
            world_space = true,
        }
    }
    if !out.hits[0] || !out.hits[1] { return }
    ik_options := R3D_Ik3d_Ground_Options{
        pelvis = k.bones.pelvis,
        model_matrix = options.model_matrix,
        max_pelvis_drop = options.max_pelvis_drop / model_scale,
        max_foot_correction = options.max_foot_correction / model_scale,
    }
    out.solve = r3d_ik3d_ground_feet(pose, model, feet, ik_options)
    return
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
            if prim.skin < 0 || prim.skin >= len(model.skins) { continue }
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
