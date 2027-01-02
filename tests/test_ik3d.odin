package voidengine_test

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"
import engine "../src/core"

@(private="file")
ik3d_test_near :: proc(a, b: f32, eps: f32 = 1e-4) -> bool {
    return math.abs(a - b) <= eps
}

@(private="file")
ik3d_test_near3 :: proc(a, b: [3]f32, eps: f32 = 1e-4) -> bool {
    return ik3d_test_near(a.x, b.x, eps) && ik3d_test_near(a.y, b.y, eps) && ik3d_test_near(a.z, b.z, eps)
}

@(private="file")
ik3d_test_position :: proc(m: linalg.Matrix4f32) -> [3]f32 {
    return {m[0, 3], m[1, 3], m[2, 3]}
}

@(private="file")
ik3d_test_destroy_skeleton :: proc(s: ^engine.R3D_Skeleton) {
    delete(s.names)
    delete(s.parents)
    delete(s.rest)
}

@(private="file")
ik3d_test_chain :: proc(bent: bool) -> (s: engine.R3D_Skeleton) {
    append(&s.names, "upper", "lower", "end")
    append(&s.parents, -1, 0, 1)
    lower := engine.R3D_Trs{t = {1, 0, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}}
    end := engine.R3D_Trs{t = {1, 0, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}}
    if bent {
        lower.t = {0.6, 0.8, 0}
        end.t = {0.8, -0.6, 0}
    }
    append(&s.rest,
        engine.R3D_Trs{t = {0, 1, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        lower,
        end)
    return
}

@(private="file")
ik3d_test_two_leg_model :: proc() -> (m: engine.R3D_Model) {
    s := &m.skeleton
    append(&s.names, "Root", "Body", "UpperLeg.L", "LowerLeg.L", "Foot.L", "UpperLeg.R", "LowerLeg.R", "Foot.R")
    append(&s.parents, -1, 0, 1, 2, 0, 1, 5, 0)
    append(&s.rest,
        engine.R3D_TRS_IDENTITY,
        engine.R3D_Trs{t = {0, 1, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {-0.25, 0, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.45, 0.05}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {-0.25, 0, -0.3}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0.25, 0, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.45, -0.05}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0.25, 0, 0.3}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}})
    return
}

@(private="file")
ik3d_test_finite_pose :: proc(local: []engine.R3D_Trs, global: []linalg.Matrix4f32) -> bool {
    for x in local {
        for v in x.t {
            if math.is_nan(v) || math.is_inf(v) { return false }
        }
        for v in x.r {
            if math.is_nan(v) || math.is_inf(v) { return false }
        }
        for v in x.s {
            if math.is_nan(v) || math.is_inf(v) { return false }
        }
        if !ik3d_test_near(linalg.length(x.r), 1, 2e-4) { return false }
    }
    for m in global {
        for r in 0 ..< 4 {
            for c in 0 ..< 4 {
                if math.is_nan(m[r, c]) || math.is_inf(m[r, c]) { return false }
            }
        }
    }
    return true
}

@(test)
test_ik3d_straight_chain_reachable_pole_and_determinism :: proc(t: ^testing.T) {
    s := ik3d_test_chain(false)
    defer ik3d_test_destroy_skeleton(&s)
    local: [3]engine.R3D_Trs
    global: [3]linalg.Matrix4f32
    copy(local[:], s.rest[:])
    target := [3]f32{0.25, 1, 1.25}
    pole := [3]f32{0, 2, 0}
    result := engine.r3d_ik3d_two_bone(&s, local[:], global[:], 0, 1, 2, target, pole, 1)
    testing.expect(t, result.ok && result.reachable && !result.detached_end)
    testing.expectf(t, result.error < 2e-4, "reachable error %v", result.error)
    testing.expect(t, ik3d_test_near3(result.end, target, 2e-4))
    testing.expect(t, ik3d_test_near3(result.clamped_target, target))
    u := ik3d_test_position(global[0])
    l := ik3d_test_position(global[1])
    e := ik3d_test_position(global[2])
    testing.expect(t, ik3d_test_near(linalg.length(l - u), 1, 2e-4))
    testing.expect(t, ik3d_test_near(linalg.length(e - l), 1, 2e-4))
    testing.expect(t, l.y > u.y + 0.1)
    first := local
    copy(local[:], s.rest[:])
    again := engine.r3d_ik3d_two_bone(&s, local[:], global[:], 0, 1, 2, target, pole, 1)
    testing.expect(t, again.ok && again.error == result.error)
    for i in 0 ..< 3 {
        testing.expect(t, local[i].t == first[i].t && local[i].r == first[i].r && local[i].s == first[i].s)
    }
    testing.expect(t, ik3d_test_finite_pose(local[:], global[:]))
}

@(test)
test_ik3d_bent_chain_reachable :: proc(t: ^testing.T) {
    s := ik3d_test_chain(true)
    defer ik3d_test_destroy_skeleton(&s)
    local: [3]engine.R3D_Trs
    global: [3]linalg.Matrix4f32
    copy(local[:], s.rest[:])
    target := [3]f32{0.2, 1.4, 0.3}
    result := engine.r3d_ik3d_two_bone(&s, local[:], global[:], 0, 1, 2, target, {-0.5, 2, 1}, 1)
    testing.expect(t, result.ok && result.reachable)
    testing.expectf(t, result.error < 2e-4, "bent error %v", result.error)
    testing.expect(t, ik3d_test_near(linalg.length(ik3d_test_position(global[1]) - ik3d_test_position(global[0])), 1, 2e-4))
    testing.expect(t, ik3d_test_near(linalg.length(ik3d_test_position(global[2]) - ik3d_test_position(global[1])), 1, 2e-4))
    testing.expect(t, ik3d_test_finite_pose(local[:], global[:]))
}

@(test)
test_ik3d_unreachable_far_near_and_folded :: proc(t: ^testing.T) {
    s := ik3d_test_chain(false)
    defer ik3d_test_destroy_skeleton(&s)
    local: [3]engine.R3D_Trs
    global: [3]linalg.Matrix4f32
    copy(local[:], s.rest[:])
    result := engine.r3d_ik3d_two_bone(&s, local[:], global[:], 0, 1, 2, {5, 1, 0}, {0, 2, 0}, 1)
    testing.expect(t, result.ok && !result.reachable)
    testing.expect(t, ik3d_test_near3(result.end, {2, 1, 0}, 2e-4))
    testing.expect(t, ik3d_test_near(result.error, 3, 2e-4))
    testing.expect(t, ik3d_test_near(linalg.length(result.end - ik3d_test_position(global[0])), 2, 2e-4))
    copy(local[:], s.rest[:])
    local[2].t = {0.5, 0, 0}
    result = engine.r3d_ik3d_two_bone(&s, local[:], global[:], 0, 1, 2, {0, 1, 0}, {0, 2, 0}, 1)
    testing.expect(t, result.ok && !result.reachable)
    testing.expect(t, ik3d_test_near(linalg.length(result.end - {0, 1, 0}), 0.5, 2e-4))
    testing.expect(t, ik3d_test_near(result.error, 0.5, 2e-4))
    copy(local[:], s.rest[:])
    result = engine.r3d_ik3d_two_bone(&s, local[:], global[:], 0, 1, 2, {0, 1, 0}, {0, 1, 1}, 1)
    testing.expect(t, result.ok && result.reachable)
    testing.expect(t, result.error <= 1e-5)
    testing.expect(t, ik3d_test_finite_pose(local[:], global[:]))
}

@(test)
test_ik3d_weight_and_invalid_input_are_finite :: proc(t: ^testing.T) {
    s := ik3d_test_chain(false)
    defer ik3d_test_destroy_skeleton(&s)
    local: [3]engine.R3D_Trs
    global: [3]linalg.Matrix4f32
    copy(local[:], s.rest[:])
    target := [3]f32{0.2, 1, 1.3}
    result := engine.r3d_ik3d_two_bone(&s, local[:], global[:], 0, 1, 2, target, {0, 2, 0}, 0)
    testing.expect(t, result.ok)
    for i in 0 ..< 3 { testing.expect(t, local[i].t == s.rest[i].t && local[i].r == s.rest[i].r && local[i].s == s.rest[i].s) }
    result = engine.r3d_ik3d_two_bone(&s, local[:], global[:], 0, 1, 2, target, {0, 2, 0}, f32(math.nan_f32()))
    testing.expect(t, result.ok)
    for i in 0 ..< 3 { testing.expect(t, local[i].r == s.rest[i].r) }
    initial_end := ik3d_test_position(global[2])
    result = engine.r3d_ik3d_two_bone(&s, local[:], global[:], 0, 1, 2, target, {0, 2, 0}, 0.5)
    testing.expect(t, result.ok && result.error > 1e-3 && result.error < linalg.length(initial_end - target))
    testing.expect(t, ik3d_test_finite_pose(local[:], global[:]))
    before := local
    bad_pole := [3]f32{0, f32(math.nan_f32()), 0}
    result = engine.r3d_ik3d_two_bone(&s, local[:], global[:], 0, 1, 2, target, bad_pole, 1)
    testing.expect(t, !result.ok)
    for i in 0 ..< 3 { testing.expect(t, local[i].r == before[i].r && local[i].t == before[i].t) }
    result = engine.r3d_ik3d_two_bone(&s, local[:], global[:], 0, 2, 1, target, {0, 2, 0}, 1)
    testing.expect(t, !result.ok)
}

@(test)
test_ik3d_detached_foot_control :: proc(t: ^testing.T) {
    m := ik3d_test_two_leg_model()
    defer ik3d_test_destroy_skeleton(&m.skeleton)
    pose: engine.R3D_Model_Pose
    defer engine.r3d_model_pose_destroy(&pose)
    engine.r3d_model_pose_init(&pose, &m)
    u := ik3d_test_position(pose.global[2])
    l := ik3d_test_position(pose.global[3])
    e := ik3d_test_position(pose.global[4])
    a := linalg.length(l - u)
    b := linalg.length(e - l)
    target := e + {0.03, 0.08, -0.02}
    result := engine.r3d_ik3d_model_two_bone(&pose, &m, 2, 3, 4, target, target + {0, 1, -1}, 1)
    testing.expect(t, result.ok && result.reachable && result.detached_end)
    testing.expectf(t, result.error < 2e-4, "detached error %v", result.error)
    testing.expect(t, ik3d_test_near3(ik3d_test_position(pose.global[4]), target, 2e-4))
    testing.expect(t, ik3d_test_near(linalg.length(ik3d_test_position(pose.global[3]) - ik3d_test_position(pose.global[2])), a, 2e-4))
    testing.expect(t, ik3d_test_near(linalg.length(ik3d_test_position(pose.global[4]) - ik3d_test_position(pose.global[3])), b, 2e-4))
    testing.expect(t, ik3d_test_finite_pose(pose.local[:], pose.global[:]))
}

@(test)
test_ik3d_king_detached_foot_controls :: proc(t: ^testing.T) {
    path := "examples/templar3d/assets/quaternius_king.glb"
    if !os.exists(path) { return }
    m, ok := engine.r3d_model_load(path)
    defer engine.r3d_model_destroy(&m)
    testing.expect(t, ok)
    if !ok { return }
    pose: engine.R3D_Model_Pose
    defer engine.r3d_model_pose_destroy(&pose)
    engine.r3d_model_pose_init(&pose, &m)
    max_error: f32
    for side in ([]string{"L", "R"}) {
        upper := engine.r3d_skeleton_find(&m.skeleton, fmt.tprintf("UpperLeg.%s", side))
        lower := engine.r3d_skeleton_find(&m.skeleton, fmt.tprintf("LowerLeg.%s", side))
        end := engine.r3d_skeleton_find(&m.skeleton, fmt.tprintf("Foot.%s", side))
        testing.expect(t, upper >= 0 && lower >= 0 && end >= 0)
        if upper < 0 || lower < 0 || end < 0 { return }
        testing.expect(t, m.skeleton.parents[lower] == upper && m.skeleton.parents[end] != lower)
        testing.expect(t, m.skeleton.names[m.skeleton.parents[end]] == "Root")
        e := ik3d_test_position(pose.global[end])
        l := ik3d_test_position(pose.global[lower])
        original_length := linalg.length(e - l)
        target := e + {0.01, 0.025, -0.015}
        result := engine.r3d_ik3d_model_two_bone(&pose, &m, upper, lower, end, target, l + {0, 0, -1}, 1)
        testing.expect(t, result.ok && result.detached_end)
        testing.expectf(t, result.error < 0.002, "King Foot.%s error %v", side, result.error)
        testing.expect(t, ik3d_test_near(linalg.length(ik3d_test_position(pose.global[end]) - ik3d_test_position(pose.global[lower])), original_length, 0.002))
        max_error = max(max_error, result.error)
    }
    testing.expect(t, ik3d_test_finite_pose(pose.local[:], pose.global[:]))
    fmt.printf("ik3d_king max_error=%.9f\n", max_error)
}

@(test)
test_ik3d_ground_feet_on_25_degree_slope :: proc(t: ^testing.T) {
    m := ik3d_test_two_leg_model()
    defer ik3d_test_destroy_skeleton(&m.skeleton)
    pose: engine.R3D_Model_Pose
    defer engine.r3d_model_pose_destroy(&pose)
    engine.r3d_model_pose_init(&pose, &m)
    slope := math.tan(math.to_radians(f32(25)))
    a := [3]f32{-5, -5 * slope, -5}
    b := [3]f32{5, -5 * slope, -5}
    c := [3]f32{5, 5 * slope, 5}
    d := [3]f32{-5, 5 * slope, 5}
    tris: [dynamic]engine.R3D_Tri
    append(&tris, engine.r3d_tri_make(a, c, b, 1), engine.r3d_tri_make(b, d, c, 1))
    world: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&world)
    engine.r3d_world_add_mesh(&world, tris)
    model_matrix := engine.r3d_trs_matrix(engine.R3D_Trs{t = {2, 0, -1}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}})
    inverse_model := linalg.inverse(model_matrix)
    uppers := [2]int{2, 5}
    lowers := [2]int{3, 6}
    ends := [2]int{4, 7}
    feet: [2]engine.R3D_Ik3d_Foot_Target
    desired_world, model_targets, base_ends: [2][3]f32
    for i in 0 ..< 2 {
        feet[i].upper = uppers[i]
        feet[i].lower = lowers[i]
        feet[i].end = ends[i]
        feet[i].weight = 1
        feet[i].world_space = i == 0
        base_ends[i] = ik3d_test_position(pose.global[ends[i]])
        world_foot := engine.r3d_mat4_transform_point(model_matrix, base_ends[i])
        origin := [3]f32{world_foot.x, 5, world_foot.z}
        ray_t, normal, hit := engine.r3d_raycast(&world, origin, {0, -1, 0}, 20, 1)
        testing.expect(t, hit && normal.y > 0.8)
        desired_world[i] = origin + {0, -ray_t, 0} + {0, 0.03, 0}
        model_targets[i] = engine.r3d_mat4_transform_point(inverse_model, desired_world[i])
        pole_world := desired_world[i] + {0, 0.4, -1}
        feet[i].target = desired_world[i]
        feet[i].pole = pole_world
        if i == 1 {
            feet[i].target = model_targets[i]
            feet[i].pole = engine.r3d_mat4_transform_point(inverse_model, pole_world)
        }
    }
    options := engine.R3D_Ik3d_Ground_Options{
        pelvis = 1,
        model_matrix = model_matrix,
        max_pelvis_drop = 0.8,
        max_foot_correction = 0.8,
    }
    result := engine.r3d_ik3d_ground_feet(&pose, &m, feet, options)
    testing.expect(t, result.ok)
    expected_drop := min(model_targets[0].y - base_ends[0].y, model_targets[1].y - base_ends[1].y)
    testing.expect(t, ik3d_test_near(result.pelvis_offset.y, expected_drop, 2e-4))
    testing.expectf(t, result.max_error < 0.001, "slope max error %v", result.max_error)
    for i in 0 ..< 2 {
        testing.expect(t, linalg.length(result.feet[i].correction) <= 0.8001)
        world_end := engine.r3d_mat4_transform_point(model_matrix, ik3d_test_position(pose.global[ends[i]]))
        testing.expect(t, ik3d_test_near3(world_end, desired_world[i], 0.001))
        testing.expect(t, ik3d_test_near(world_end.y - slope * world_end.z, 0.03, 0.001))
        origin := [3]f32{world_end.x, 5, world_end.z}
        ray_t, _, hit := engine.r3d_raycast(&world, origin, {0, -1, 0}, 20, 1)
        testing.expect(t, hit)
        testing.expect(t, ik3d_test_near(world_end.y - (origin.y - ray_t), 0.03, 0.001))
    }
    testing.expect(t, ik3d_test_finite_pose(pose.local[:], pose.global[:]))
    first := make([]engine.R3D_Trs, len(pose.local))
    defer delete(first)
    copy(first, pose.local[:])
    copy(pose.local[:], m.skeleton.rest[:])
    again := engine.r3d_ik3d_ground_feet(&pose, &m, feet, options)
    testing.expect(t, again.ok && again.pelvis_offset == result.pelvis_offset && again.max_error == result.max_error)
    for i in 0 ..< len(first) {
        testing.expect(t, pose.local[i].t == first[i].t && pose.local[i].r == first[i].r && pose.local[i].s == first[i].s)
    }
    final_world := engine.r3d_mat4_transform_point(model_matrix, ik3d_test_position(pose.global[4]))
    fmt.printf("ik3d_slope max_error=%.9f pelvis_y=%.9f clearance=%.9f\n", result.max_error, result.pelvis_offset.y, final_world.y - slope * final_world.z)
    copy(pose.local[:], m.skeleton.rest[:])
    options.max_pelvis_drop = 0.05
    options.max_foot_correction = 0.08
    limited := engine.r3d_ik3d_ground_feet(&pose, &m, feet, options)
    testing.expect(t, limited.ok && ik3d_test_near(limited.pelvis_offset.y, -0.05))
    testing.expect(t, limited.max_error > 0.1)
    for i in 0 ..< 2 { testing.expect(t, ik3d_test_near(linalg.length(limited.feet[i].correction), 0.08, 1e-5)) }
    testing.expect(t, ik3d_test_finite_pose(pose.local[:], pose.global[:]))
}
