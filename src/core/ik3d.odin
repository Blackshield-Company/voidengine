package voidengine

import "core:math"
import "core:math/linalg"

R3D_Ik3d_Two_Bone_Result :: struct {
    ok, reachable, detached_end: bool,
    end, clamped_target: [3]f32,
    error: f32,
}

R3D_Ik3d_Foot_Target :: struct {
    upper, lower, end: int,
    target, pole: [3]f32,
    weight: f32,
    world_space: bool,
}

R3D_Ik3d_Ground_Options :: struct {
    pelvis: int,
    model_matrix: linalg.Matrix4f32,
    max_pelvis_drop: f32,
    max_foot_correction: f32,
}

R3D_Ik3d_Foot_Ground_Result :: struct {
    correction, target: [3]f32,
    error: f32,
    solve: R3D_Ik3d_Two_Bone_Result,
}

R3D_Ik3d_Ground_Result :: struct {
    ok: bool,
    pelvis_offset: [3]f32,
    feet: [2]R3D_Ik3d_Foot_Ground_Result,
    max_error: f32,
}

@(private="file")
ik3d_finite3 :: proc "contextless" (v: [3]f32) -> bool {
    for x in v {
        if math.is_nan(x) || math.is_inf(x) { return false }
    }
    return true
}

@(private="file")
ik3d_finite4 :: proc "contextless" (v: [4]f32) -> bool {
    for x in v {
        if math.is_nan(x) || math.is_inf(x) { return false }
    }
    return true
}

@(private="file")
ik3d_finite_matrix :: proc "contextless" (m: linalg.Matrix4f32) -> bool {
    for r in 0 ..< 4 {
        for c in 0 ..< 4 {
            if math.is_nan(m[r, c]) || math.is_inf(m[r, c]) { return false }
        }
    }
    return true
}

@(private="file")
ik3d_weight :: proc "contextless" (w: f32) -> f32 {
    if math.is_nan(w) || w <= 0 { return 0 }
    if w >= 1 { return 1 }
    return w
}

@(private="file")
ik3d_unit :: proc "contextless" (v: [3]f32) -> (u: [3]f32, ok: bool) {
    l2 := linalg.length2(v)
    if !(l2 > 1e-20) || math.is_nan(l2) || math.is_inf(l2) { return {}, false }
    return v / math.sqrt(l2), true
}

@(private="file")
ik3d_perpendicular :: proc "contextless" (v: [3]f32) -> [3]f32 {
    axis := [3]f32{1, 0, 0}
    if math.abs(v.y) <= math.abs(v.x) && math.abs(v.y) <= math.abs(v.z) {
        axis = {0, 1, 0}
    } else if math.abs(v.z) <= math.abs(v.x) && math.abs(v.z) <= math.abs(v.y) {
        axis = {0, 0, 1}
    }
    p := linalg.cross(v, axis)
    u, _ := ik3d_unit(p)
    return u
}

@(private="file")
ik3d_project_perpendicular :: proc "contextless" (v, axis: [3]f32) -> (p: [3]f32, ok: bool) {
    return ik3d_unit(v - axis * linalg.dot(v, axis))
}

@(private="file")
ik3d_rotation_between :: proc(from, to: [3]f32) -> (q: R3D_Quat, ok: bool) {
    a, aok := ik3d_unit(from)
    b, bok := ik3d_unit(to)
    if !aok || !bok { return R3D_QUAT_IDENTITY, false }
    c := linalg.cross(a, b)
    s2 := linalg.length2(c)
    d := math.clamp(linalg.dot(a, b), -1, 1)
    if s2 <= 1e-20 {
        if d >= 0 { return R3D_QUAT_IDENTITY, true }
        return r3d_quat_axis_angle(ik3d_perpendicular(a), math.PI), true
    }
    s := math.sqrt(s2)
    return r3d_quat_axis_angle(c / s, math.atan2(s, d)), true
}

@(private="file")
ik3d_rotate_joint :: proc(s: ^R3D_Skeleton, local: []R3D_Trs, global: []linalg.Matrix4f32, joint: int, delta: R3D_Quat) -> bool {
    pq := R3D_QUAT_IDENTITY
    parent := s.parents[joint]
    if parent >= 0 {
        pq = r3d_trs_from_matrix(global[parent]).r
        if !ik3d_finite4(pq) { return false }
    }
    inverse_pq := R3D_Quat{-pq.x, -pq.y, -pq.z, pq.w}
    q := r3d_quat_mul(inverse_pq, r3d_quat_mul(delta, r3d_quat_mul(pq, local[joint].r)))
    if !ik3d_finite4(q) { return false }
    local[joint].r = r3d_quat_normalize(q)
    return ik3d_finite4(local[joint].r)
}

@(private="file")
ik3d_joint_position :: proc "contextless" (m: linalg.Matrix4f32) -> [3]f32 {
    return {m[0, 3], m[1, 3], m[2, 3]}
}

@(private="file")
ik3d_valid_indices :: proc(s: ^R3D_Skeleton, local: []R3D_Trs, global: []linalg.Matrix4f32, upper, lower, end: int) -> bool {
    n := len(s.parents)
    if upper < 0 || lower < 0 || end < 0 || upper >= n || lower >= n || end >= n { return false }
    if upper == lower || upper == end || lower == end || len(local) < n || len(global) < n { return false }
    if s.parents[lower] != upper { return false }
    for p := s.parents[upper]; p >= 0; p = s.parents[p] {
        if p == end { return false }
    }
    if s.parents[end] != lower {
        for p := s.parents[end]; p >= 0; p = s.parents[p] {
            if p == lower { return false }
        }
    }
    return true
}

r3d_ik3d_two_bone :: proc(
    s: ^R3D_Skeleton,
    local: []R3D_Trs,
    global: []linalg.Matrix4f32,
    upper, lower, end: int,
    target, pole: [3]f32,
    weight: f32,
) -> R3D_Ik3d_Two_Bone_Result {
    return ik3d_two_bone_impl(s, local, global, upper, lower, end, target, pole, weight, {}, false)
}

@(private="file")
ik3d_two_bone_impl :: proc(
    s: ^R3D_Skeleton,
    local: []R3D_Trs,
    global: []linalg.Matrix4f32,
    upper, lower, end: int,
    target, pole: [3]f32,
    weight: f32,
    reference_end: [3]f32,
    use_reference_end: bool,
) -> (result: R3D_Ik3d_Two_Bone_Result) {
    if !ik3d_valid_indices(s, local, global, upper, lower, end) || !ik3d_finite3(target) || !ik3d_finite3(pole) { return }
    result.detached_end = s.parents[end] != lower
    r3d_pose_global(s, local, global)
    u := ik3d_joint_position(global[upper])
    l := ik3d_joint_position(global[lower])
    control_e := ik3d_joint_position(global[end])
    e := use_reference_end ? reference_end : control_e
    if !ik3d_finite3(u) || !ik3d_finite3(l) || !ik3d_finite3(e) || !ik3d_finite3(control_e) { return }
    upper_vector := l - u
    lower_vector := e - l
    a := linalg.length(upper_vector)
    b := linalg.length(lower_vector)
    if !(a > 1e-6) || !(b > 1e-6) || math.is_inf(a) || math.is_inf(b) { return }
    target_vector := target - u
    raw_distance := linalg.length(target_vector)
    if math.is_nan(raw_distance) || math.is_inf(raw_distance) { return }
    min_reach := math.abs(a - b)
    max_reach := a + b
    result.reachable = raw_distance >= min_reach - 1e-5 && raw_distance <= max_reach + 1e-5
    direction, direction_ok := ik3d_unit(target_vector)
    if !direction_ok {
        direction, direction_ok = ik3d_unit(e - u)
        if !direction_ok { direction, direction_ok = ik3d_unit(upper_vector) }
        if !direction_ok { direction = {0, 1, 0} }
    }
    distance := math.clamp(raw_distance, min_reach, max_reach)
    distance = max(distance, 1e-6)
    clamped_target := u + direction * distance
    result.clamped_target = clamped_target
    w := ik3d_weight(weight)
    if w == 0 {
        result.ok = true
        result.end = control_e
        result.error = linalg.length(control_e - target)
        return
    }
    bend, bend_ok := ik3d_project_perpendicular(pole - u, direction)
    if !bend_ok { bend, bend_ok = ik3d_project_perpendicular(upper_vector, direction) }
    if !bend_ok { bend = ik3d_perpendicular(direction) }
    along := (a * a - b * b + distance * distance) / (2 * distance)
    height := math.sqrt(max(a * a - along * along, 0))
    desired_lower := u + direction * along + bend * height
    original_upper := local[upper]
    original_lower := local[lower]
    original_end := local[end]
    solved := false
    upper_rotation, upper_ok := ik3d_rotation_between(upper_vector, desired_lower - u)
    if upper_ok && ik3d_rotate_joint(s, local, global, upper, upper_rotation) {
        r3d_pose_global(s, local, global)
        virtual_end := desired_lower + r3d_quat_rotate(upper_rotation, lower_vector)
        lower_rotation, lower_ok := ik3d_rotation_between(virtual_end - desired_lower, clamped_target - desired_lower)
        if lower_ok && ik3d_rotate_joint(s, local, global, lower, lower_rotation) {
            r3d_pose_global(s, local, global)
            if result.detached_end {
                parent := s.parents[end]
                if parent >= 0 {
                    inverse_parent := linalg.inverse(global[parent])
                    if !ik3d_finite_matrix(inverse_parent) {
                        local[upper] = original_upper
                        local[lower] = original_lower
                        local[end] = original_end
                        r3d_pose_global(s, local, global)
                        return
                    }
                    local[end].t = r3d_mat4_transform_point(inverse_parent, clamped_target)
                } else {
                    local[end].t = clamped_target
                }
                r3d_pose_global(s, local, global)
            }
            solved = true
        }
    }
    if !solved {
        local[upper] = original_upper
        local[lower] = original_lower
        local[end] = original_end
        r3d_pose_global(s, local, global)
        result.reachable = false
        return
    }
    if w < 1 {
        local[upper] = r3d_trs_lerp(original_upper, local[upper], w)
        local[lower] = r3d_trs_lerp(original_lower, local[lower], w)
        if result.detached_end { local[end] = r3d_trs_lerp(original_end, local[end], w) }
        r3d_pose_global(s, local, global)
    }
    result.end = ik3d_joint_position(global[end])
    if !ik3d_finite3(result.end) {
        local[upper] = original_upper
        local[lower] = original_lower
        local[end] = original_end
        r3d_pose_global(s, local, global)
        result.end = control_e
        result.reachable = false
        return
    }
    result.ok = true
    result.error = linalg.length(result.end - target)
    return
}

r3d_ik3d_model_two_bone :: proc(
    pose: ^R3D_Model_Pose,
    model: ^R3D_Model,
    upper, lower, end: int,
    target, pole: [3]f32,
    weight: f32,
) -> R3D_Ik3d_Two_Bone_Result {
    result := r3d_ik3d_two_bone(&model.skeleton, pose.local[:], pose.global[:], upper, lower, end, target, pole, weight)
    r3d_model_pose_finish(pose, model)
    return result
}

r3d_ik3d_ground_feet :: proc(
    pose: ^R3D_Model_Pose,
    model: ^R3D_Model,
    feet: [2]R3D_Ik3d_Foot_Target,
    options: R3D_Ik3d_Ground_Options,
) -> (result: R3D_Ik3d_Ground_Result) {
    s := &model.skeleton
    n := len(s.parents)
    if options.pelvis < 0 || options.pelvis >= n || len(pose.local) < n || len(pose.global) < n { return }
    if math.is_nan(options.max_pelvis_drop) || math.is_inf(options.max_pelvis_drop) || math.is_nan(options.max_foot_correction) || math.is_inf(options.max_foot_correction) { return }
    if !ik3d_finite_matrix(options.model_matrix) { return }
    inverse_model := linalg.inverse(options.model_matrix)
    if !ik3d_finite_matrix(inverse_model) { return }
    for f in feet {
        if !ik3d_valid_indices(s, pose.local[:], pose.global[:], f.upper, f.lower, f.end) || !ik3d_finite3(f.target) || !ik3d_finite3(f.pole) { return }
    }
    r3d_pose_global(s, pose.local[:], pose.global[:])
    original_pelvis := pose.local[options.pelvis]
    originals: [2][3]R3D_Trs
    base_ends, targets, poles: [2][3]f32
    weights: [2]f32
    drop: f32
    max_drop := max(options.max_pelvis_drop, 0)
    max_correction := max(options.max_foot_correction, 0)
    for f, i in feet {
        originals[i][0] = pose.local[f.upper]
        originals[i][1] = pose.local[f.lower]
        originals[i][2] = pose.local[f.end]
        base_ends[i] = ik3d_joint_position(pose.global[f.end])
        targets[i] = f.target
        poles[i] = f.pole
        if f.world_space {
            targets[i] = r3d_mat4_transform_point(inverse_model, targets[i])
            poles[i] = r3d_mat4_transform_point(inverse_model, poles[i])
        }
        if !ik3d_finite3(targets[i]) || !ik3d_finite3(poles[i]) { return }
        weights[i] = ik3d_weight(f.weight)
        correction := targets[i] - base_ends[i]
        length := linalg.length(correction)
        if math.is_nan(length) || math.is_inf(length) { return }
        if length > max_correction && length > 1e-12 { correction *= max_correction / length }
        correction *= weights[i]
        result.feet[i].correction = correction
        result.feet[i].target = base_ends[i] + correction
        drop = min(drop, correction.y)
    }
    drop = max(drop, -max_drop)
    result.pelvis_offset = {0, drop, 0}
    pelvis_position := ik3d_joint_position(pose.global[options.pelvis]) + result.pelvis_offset
    pelvis_parent := s.parents[options.pelvis]
    if pelvis_parent >= 0 {
        inverse_parent := linalg.inverse(pose.global[pelvis_parent])
        if !ik3d_finite_matrix(inverse_parent) { return }
        pose.local[options.pelvis].t = r3d_mat4_transform_point(inverse_parent, pelvis_position)
    } else {
        pose.local[options.pelvis].t = pelvis_position
    }
    r3d_pose_global(s, pose.local[:], pose.global[:])
    result.ok = true
    for f, i in feet {
        solve_weight := weights[i] > 0 ? f32(1) : f32(0)
        reference_end := ik3d_joint_position(pose.global[f.end])
        use_reference_end := s.parents[f.end] != f.lower
        if use_reference_end { reference_end = base_ends[i] + result.pelvis_offset }
        result.feet[i].solve = ik3d_two_bone_impl(s, pose.local[:], pose.global[:], f.upper, f.lower, f.end, result.feet[i].target, poles[i], solve_weight, reference_end, use_reference_end)
        if !result.feet[i].solve.ok {
            result.ok = false
            break
        }
    }
    if !result.ok {
        pose.local[options.pelvis] = original_pelvis
        for f, i in feet {
            pose.local[f.upper] = originals[i][0]
            pose.local[f.lower] = originals[i][1]
            pose.local[f.end] = originals[i][2]
        }
        result.pelvis_offset = {}
        r3d_model_pose_finish(pose, model)
        return
    }
    r3d_model_pose_finish(pose, model)
    for f, i in feet {
        end := ik3d_joint_position(pose.global[f.end])
        result.feet[i].solve.end = end
        if f.world_space {
            world_end := r3d_mat4_transform_point(options.model_matrix, end)
            result.feet[i].error = linalg.length(world_end - f.target)
        } else {
            result.feet[i].error = linalg.length(end - f.target)
        }
        result.max_error = max(result.max_error, result.feet[i].error)
    }
    return
}
