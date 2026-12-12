package voidengine_test

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"
import engine "../src/core"

King3d_Fixture :: struct {
    model: engine.R3D_Model,
    pose: engine.R3D_Model_Pose,
    controller: engine.R3D_King3d,
    kcc: engine.R3D_Kcc,
    ok: bool,
}

@(private="file")
king3d_fixture :: proc() -> (f: King3d_Fixture) {
    path := "examples/templar3d/assets/quaternius_king.glb"
    if !os.exists(path) { return }
    f.model, f.ok = engine.r3d_model_load(path)
    if !f.ok { return }
    engine.r3d_model_pose_init(&f.pose, &f.model)
    f.kcc = engine.r3d_kcc_default()
    f.kcc.on_floor = true
    f.kcc.floor_n = {0, 1, 0}
    f.ok = engine.r3d_king3d_init(&f.controller, &f.model, &f.kcc)
    return
}

@(private="file")
king3d_destroy_fixture :: proc(f: ^King3d_Fixture) {
    engine.r3d_king3d_destroy(&f.controller)
    engine.r3d_model_pose_destroy(&f.pose)
    engine.r3d_model_destroy(&f.model)
}

@(private="file")
king3d_set_speed :: proc(f: ^King3d_Fixture, speed: f32) {
    f.kcc.vel.x = speed
    f.kcc.vel.z = 0
}

@(private="file")
king3d_pose_delta :: proc(a, b: []engine.R3D_Trs) -> f32 {
    n := min(len(a), len(b))
    result: f32
    for i in 0 ..< n {
        d := linalg.length(a[i].t - b[i].t) + linalg.length(a[i].s - b[i].s)
        d += 1 - min(math.abs(engine.r3d_quat_dot(a[i].r, b[i].r)), 1)
        result = max(result, d)
    }
    return result
}

@(private="file")
king3d_event_count :: proc(events: []engine.R3D_King3d_Event, kind: engine.R3D_King3d_Event_Kind) -> int {
    n := 0
    for e in events {
        if e.kind == kind { n += 1 }
    }
    return n
}

@(private="file")
king3d_model_matrix_position :: proc(m: linalg.Matrix4f32) -> [3]f32 {
    return {m[0, 3], m[1, 3], m[2, 3]}
}

@(test)
test_king3d_real_clips_thresholds_and_crossfades :: proc(t: ^testing.T) {
    f := king3d_fixture()
    defer king3d_destroy_fixture(&f)
    testing.expect(t, f.ok)
    if !f.ok { return }
    testing.expect(t, f.controller.clips[0] == engine.r3d_anim_find_clip(f.model.clips[:], "Idle"))
    testing.expect(t, f.controller.clips[1] == engine.r3d_anim_find_clip(f.model.clips[:], "Walk"))
    testing.expect(t, f.controller.clips[2] == engine.r3d_anim_find_clip(f.model.clips[:], "Run"))
    speeds := []f32{0, 0.149999, 0.15, 1.6, 2.99999, 3, 4.5}
    states := []engine.R3D_King3d_State{.Idle, .Idle, .Walk, .Walk, .Walk, .Run, .Run}
    for speed, i in speeds {
        testing.expect(t, engine.r3d_king3d_classify(speed, 0) == states[i])
    }
    testing.expect(t, engine.r3d_king3d_classify(0.149999, 0.45) == .Turn_In_Place)
    testing.expect(t, engine.r3d_king3d_classify(0.15, 2) == .Walk)
    testing.expect(t, engine.r3d_king3d_classify(3, -2) == .Run)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    testing.expect(t, f.controller.state == .Idle)
    testing.expect(t, f.controller.graph.current.state == f.controller.graph_idle)
    king3d_set_speed(&f, 0.15)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    testing.expect(t, f.controller.state == .Walk)
    testing.expect(t, f.controller.graph.current.state == f.controller.graph_move)
    testing.expect(t, f.controller.graph.fading && f.controller.graph.previous.state == f.controller.graph_idle)
    king3d_set_speed(&f, 1.6)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0.2, 0)
    walk := f.controller.locomotion
    testing.expect(t, walk.weight > 0.9999)
    testing.expect(t, f.controller.graph.states[f.controller.graph_move].points[walk.hi].clip == f.controller.clips[1])
    walk_duration := f.model.clips[f.controller.clips[1]].duration
    // playback is matched to the clip's measured planted-foot speed, not to rate 1
    testing.expect(t, math.abs(walk.rate * walk_duration - 1.6 / f.controller.config.walk_stride_speed) < 0.0001)
    king3d_set_speed(&f, 3)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    testing.expect(t, f.controller.state == .Run)
    blend := f.controller.locomotion
    expected := f32((3 - 1.6) / (4.5 - 1.6))
    testing.expect(t, math.abs(blend.weight - expected) < 0.0001)
    testing.expect(t, f.controller.graph.states[f.controller.graph_move].points[blend.lo].clip == f.controller.clips[1])
    testing.expect(t, f.controller.graph.states[f.controller.graph_move].points[blend.hi].clip == f.controller.clips[2])
    king3d_set_speed(&f, 4.5)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    testing.expect(t, f.controller.locomotion.lo == f.controller.locomotion.hi)
    run_duration := f.model.clips[f.controller.clips[2]].duration
    testing.expect(t, math.abs(f.controller.locomotion.rate * run_duration - 4.5 / f.controller.config.run_stride_speed) < 0.0001)
    king3d_set_speed(&f, 0)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 1)
    testing.expect(t, f.controller.state == .Turn_In_Place)
    testing.expect(t, f.controller.graph.current.state == f.controller.graph_turn && f.controller.graph.fading)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    testing.expect(t, f.controller.state == .Idle)
    testing.expect(t, f.controller.graph.current.state == f.controller.graph_idle && f.controller.graph.fading)
    fmt.printf("king3d_clips idle=%.6fs walk=%.6fs run=%.6fs blend_at_3=%.9f\n", f.model.clips[f.controller.clips[0]].duration, walk_duration, run_duration, blend.weight)
}

@(test)
test_king3d_speed_matched_footstep_event_counts :: proc(t: ^testing.T) {
    f := king3d_fixture()
    defer king3d_destroy_fixture(&f)
    testing.expect(t, f.ok)
    if !f.ok { return }
    // Playback is matched to the clips' measured planted-foot speeds (about
    // 1.36 and 2.95 m/s at scale 1), so one cycle lasts duration * stride / speed.
    walk_speed := f32(1.6)
    run_speed := f32(4.5)
    testing.expect(t, f.controller.config.walk_stride_speed > 1.2 && f.controller.config.walk_stride_speed < 1.5)
    testing.expect(t, f.controller.config.run_stride_speed > 2.7 && f.controller.config.run_stride_speed < 3.2)
    king3d_set_speed(&f, walk_speed)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    duration := f.model.clips[f.controller.clips[1]].duration * f.controller.config.walk_stride_speed / walk_speed
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, duration, 0)
    testing.expect(t, len(f.controller.events) == 2)
    testing.expect(t, king3d_event_count(f.controller.events[:], .Footstep) == 2)
    testing.expect(t, f.controller.events[0].foot != f.controller.events[1].foot)
    testing.expect(t, f.controller.footstep_count == 2)
    testing.expect(t, f.controller.graph.current.phase >= 0 && f.controller.graph.current.phase < 0.0001)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 2 * duration, 0)
    testing.expect(t, len(f.controller.events) == 4)
    testing.expect(t, f.controller.footstep_count == 6)
    left, right: int
    for e in f.controller.events {
        if e.foot == 0 { left += 1 }
        if e.foot == 1 { right += 1 }
        testing.expect(t, e.speed == walk_speed)
    }
    testing.expect(t, left == 2 && right == 2)
    king3d_set_speed(&f, run_speed)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    run_duration := f.model.clips[f.controller.clips[2]].duration * f.controller.config.run_stride_speed / run_speed
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, run_duration, 0)
    testing.expect(t, king3d_event_count(f.controller.events[:], .Footstep) == 2)
    testing.expect(t, f.controller.footstep_count == 8)
    fmt.printf("king3d_footsteps walk_cycles=3 run_cycles=1 events=%d\n", f.controller.footstep_count)
}

@(test)
test_king3d_procedural_jump_pose_differences_and_land_event :: proc(t: ^testing.T) {
    f := king3d_fixture()
    defer king3d_destroy_fixture(&f)
    testing.expect(t, f.ok)
    if !f.ok { return }
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    n := len(f.pose.local)
    takeoff := make([]engine.R3D_Trs, n)
    airborne := make([]engine.R3D_Trs, n)
    fall := make([]engine.R3D_Trs, n)
    land := make([]engine.R3D_Trs, n)
    raw := make([]engine.R3D_Trs, n)
    defer delete(takeoff)
    defer delete(airborne)
    defer delete(fall)
    defer delete(land)
    defer delete(raw)
    f.kcc.jumps += 1
    f.kcc.on_floor = false
    f.kcc.vel.y = 4.4
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    testing.expect(t, f.controller.jump == .Takeoff)
    testing.expect(t, f.controller.takeoff_count == 1)
    testing.expect(t, len(f.controller.events) == 1 && f.controller.events[0].kind == .Takeoff)
    engine.r3d_king3d_evaluate(&f.controller, &f.pose, &f.model)
    copy(takeoff, f.pose.local[:])
    engine.r3d_anim3d_evaluate(&f.controller.graph, &f.model.skeleton, f.model.clips[:], raw)
    testing.expect(t, king3d_pose_delta(takeoff, raw) > 0.001)
    testing.expect(t, f.controller.crouch > 0.99)
    f.kcc.vel.y = 2
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0.12, 0)
    testing.expect(t, f.controller.jump == .Airborne)
    engine.r3d_king3d_evaluate(&f.controller, &f.pose, &f.model)
    copy(airborne, f.pose.local[:])
    engine.r3d_anim3d_evaluate(&f.controller.graph, &f.model.skeleton, f.model.clips[:], raw)
    testing.expect(t, king3d_pose_delta(airborne, raw) > 0.001)
    testing.expect(t, f.controller.tuck > 0.5)
    f.kcc.vel.y = -3
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 1.0 / 60, 0)
    testing.expect(t, f.controller.jump == .Fall)
    engine.r3d_king3d_evaluate(&f.controller, &f.pose, &f.model)
    copy(fall, f.pose.local[:])
    engine.r3d_anim3d_evaluate(&f.controller.graph, &f.model.skeleton, f.model.clips[:], raw)
    testing.expect(t, king3d_pose_delta(fall, raw) > 0.001)
    testing.expect(t, f.controller.fall_amount >= 0.59)
    f.kcc.on_floor = true
    f.kcc.vel.y = 0
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    testing.expect(t, f.controller.jump == .Land)
    testing.expect(t, f.controller.land_count == 1)
    testing.expect(t, len(f.controller.events) == 1 && f.controller.events[0].kind == .Land)
    engine.r3d_king3d_evaluate(&f.controller, &f.pose, &f.model)
    copy(land, f.pose.local[:])
    engine.r3d_anim3d_evaluate(&f.controller.graph, &f.model.skeleton, f.model.clips[:], raw)
    testing.expect(t, king3d_pose_delta(land, raw) > 0.001)
    testing.expect(t, f.controller.squash > 0.99)
    pelvis := f.controller.bones.pelvis
    testing.expect(t, pelvis >= 0)
    testing.expect(t, land[pelvis].s.y < raw[pelvis].s.y - 0.1)
    testing.expect(t, king3d_pose_delta(takeoff, airborne) > 0.001)
    testing.expect(t, king3d_pose_delta(airborne, fall) > 0.001)
    testing.expect(t, king3d_pose_delta(fall, land) > 0.001)
    testing.expect(t, king3d_pose_delta(takeoff, land) > 0.001)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0.3, 0)
    testing.expect(t, f.controller.jump == .None)
    testing.expect(t, f.controller.takeoff_count == 1 && f.controller.land_count == 1)
    fmt.printf("king3d_jump_pose takeoff_air=%.9f air_fall=%.9f fall_land=%.9f land_scale_y=%.9f\n", king3d_pose_delta(takeoff, airborne), king3d_pose_delta(airborne, fall), king3d_pose_delta(fall, land), land[pelvis].s.y)
}

@(test)
test_king3d_actual_kcc_jump_event_counts :: proc(t: ^testing.T) {
    f := king3d_fixture()
    defer king3d_destroy_fixture(&f)
    testing.expect(t, f.ok)
    if !f.ok { return }
    tris: [dynamic]engine.R3D_Tri
    append(&tris, engine.r3d_tri_make({-10, 0, -10}, {10, 0, 10}, {10, 0, -10}, 1), engine.r3d_tri_make({-10, 0, -10}, {-10, 0, 10}, {10, 0, 10}, 1))
    world: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&world)
    engine.r3d_world_add_mesh(&world, tris)
    engine.r3d_kcc_place(&f.kcc, &world, {0, 0.2, 0})
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    engine.r3d_kcc_request_jump(&f.kcc)
    seen_takeoff, seen_air, seen_fall, seen_land: bool
    landed_at := -1
    for i in 0 ..< 180 {
        engine.r3d_kcc_step(&f.kcc, &world, {}, 1.0 / 60)
        engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 1.0 / 60, 0)
        seen_takeoff |= f.controller.jump == .Takeoff
        seen_air |= f.controller.jump == .Airborne
        seen_fall |= f.controller.jump == .Fall
        seen_land |= f.controller.jump == .Land
        if f.controller.land_count == 1 && landed_at < 0 { landed_at = i }
        if landed_at >= 0 && i > landed_at + 20 { break }
    }
    testing.expect(t, seen_takeoff && seen_air && seen_fall && seen_land)
    testing.expect(t, f.controller.takeoff_count == 1)
    testing.expect(t, f.controller.land_count == 1)
    testing.expect(t, f.controller.jump == .None)
    fmt.printf("king3d_kcc_jump landed_frame=%d takeoffs=%d landings=%d\n", landed_at, f.controller.takeoff_count, f.controller.land_count)
}

@(test)
test_king3d_mounted_seated_pose :: proc(t: ^testing.T) {
    f := king3d_fixture()
    defer king3d_destroy_fixture(&f)
    testing.expect(t, f.ok)
    if !f.ok { return }
    king3d_set_speed(&f, 4.5)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 1.5)
    engine.r3d_king3d_evaluate(&f.controller, &f.pose, &f.model)
    standing := make([]engine.R3D_Trs, len(f.pose.local))
    defer delete(standing)
    copy(standing, f.pose.local[:])
    engine.r3d_king3d_set_mounted(&f.controller, true)
    f.kcc.jumps += 1
    f.kcc.on_floor = false
    f.kcc.vel.y = 4
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0.2, 1.5)
    engine.r3d_king3d_evaluate(&f.controller, &f.pose, &f.model)
    testing.expect(t, f.controller.state == .Idle)
    testing.expect(t, f.controller.jump == .None)
    testing.expect(t, f.controller.takeoff_count == 0 && f.controller.land_count == 0)
    testing.expect(t, f.controller.graph.current.state == f.controller.graph_idle)
    for side in 0 ..< 2 {
        upper := f.controller.bones.upper_leg[side]
        lower := f.controller.bones.lower_leg[side]
        arm := f.controller.bones.lower_arm[side]
        testing.expect(t, upper >= 0 && lower >= 0 && arm >= 0)
        testing.expect(t, king3d_pose_delta([]engine.R3D_Trs{standing[upper]}, []engine.R3D_Trs{f.pose.local[upper]}) > 0.001)
        testing.expect(t, king3d_pose_delta([]engine.R3D_Trs{standing[lower]}, []engine.R3D_Trs{f.pose.local[lower]}) > 0.001)
        testing.expect(t, king3d_pose_delta([]engine.R3D_Trs{standing[arm]}, []engine.R3D_Trs{f.pose.local[arm]}) > 0.001)
    }
    fmt.printf("king3d_mounted max_joint_delta=%.9f\n", king3d_pose_delta(standing, f.pose.local[:]))
}

@(test)
test_king3d_determinism :: proc(t: ^testing.T) {
    f := king3d_fixture()
    defer king3d_destroy_fixture(&f)
    testing.expect(t, f.ok)
    if !f.ok { return }
    a, b: engine.R3D_King3d
    testing.expect(t, engine.r3d_king3d_init(&a, &f.model, &f.kcc))
    testing.expect(t, engine.r3d_king3d_init(&b, &f.model, &f.kcc))
    defer engine.r3d_king3d_destroy(&a)
    defer engine.r3d_king3d_destroy(&b)
    pa, pb: engine.R3D_Model_Pose
    engine.r3d_model_pose_init(&pa, &f.model)
    engine.r3d_model_pose_init(&pb, &f.model)
    defer engine.r3d_model_pose_destroy(&pa)
    defer engine.r3d_model_pose_destroy(&pb)
    ka, kb: engine.R3D_Kcc
    ka = engine.r3d_kcc_default()
    kb = ka
    ka.on_floor = true
    kb.on_floor = true
    for i in 0 ..< 100 {
        speed := f32(i % 5)
        if i % 17 == 0 { speed = 0.15 }
        if i % 23 == 0 { speed = 3 }
        yaw := i % 14 < 7 ? f32(0) : f32(0.8)
        if i == 8 {
            ka.jumps += 1
            kb.jumps += 1
            ka.on_floor = false
            kb.on_floor = false
            ka.vel.y = 4.4
            kb.vel.y = 4.4
        }
        if !ka.on_floor {
            ka.vel.y -= 9.8 / 60
            kb.vel.y = ka.vel.y
        }
        if i == 28 {
            ka.on_floor = true
            kb.on_floor = true
            ka.vel.y = 0
            kb.vel.y = 0
        }
        if i == 45 {
            engine.r3d_king3d_set_mounted(&a, true)
            engine.r3d_king3d_set_mounted(&b, true)
        }
        if i == 60 {
            engine.r3d_king3d_set_mounted(&a, false)
            engine.r3d_king3d_set_mounted(&b, false)
        }
        ka.vel.x = speed
        ka.vel.z = 0
        kb.vel = ka.vel
        engine.r3d_king3d_update(&a, &f.model, &ka, 1.0 / 60, yaw)
        engine.r3d_king3d_update(&b, &f.model, &kb, 1.0 / 60, yaw)
        engine.r3d_king3d_evaluate(&a, &pa, &f.model)
        engine.r3d_king3d_evaluate(&b, &pb, &f.model)
        testing.expect(t, a.state == b.state && a.jump == b.jump)
        testing.expect(t, a.speed == b.speed && a.vertical_velocity == b.vertical_velocity)
        testing.expect(t, a.jump_age == b.jump_age && a.crouch == b.crouch && a.tuck == b.tuck && a.squash == b.squash)
        testing.expect(t, a.graph.current.phase == b.graph.current.phase && a.graph.previous.phase == b.graph.previous.phase)
        testing.expect(t, a.graph.fade_time == b.graph.fade_time && a.graph.fading == b.graph.fading)
        testing.expect(t, len(a.events) == len(b.events))
        for j in 0 ..< len(a.events) {
            testing.expect(t, a.events[j] == b.events[j])
        }
        testing.expect(t, len(pa.local) == len(pb.local))
        for j in 0 ..< len(pa.local) {
            testing.expect(t, pa.local[j] == pb.local[j])
        }
    }
    fmt.printf("king3d_determinism frames=100 joints=%d\n", len(pa.local))
}

// Landing squash on the given ground (slope_deg 0 = flat): run the ground IK
// at several points of the land phase and check the feet reach their ground
// targets (clearance above the surface straight below them).
@(private="file")
king3d_landing_on_ground :: proc(t: ^testing.T, slope_deg: f32) {
    f := king3d_fixture()
    defer king3d_destroy_fixture(&f)
    testing.expect(t, f.ok)
    if !f.ok { return }
    slope := math.tan(math.to_radians(slope_deg))
    center_z := f32(-1)
    a := [3]f32{-5, -5 * slope, center_z - 5}
    b := [3]f32{5, -5 * slope, center_z - 5}
    c := [3]f32{5, 5 * slope, center_z + 5}
    d := [3]f32{-5, 5 * slope, center_z + 5}
    tris: [dynamic]engine.R3D_Tri
    append(&tris, engine.r3d_tri_make(a, c, b, 1), engine.r3d_tri_make(b, d, c, 1))
    world: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&world)
    engine.r3d_world_add_mesh(&world, tris)
    model_matrix := engine.r3d_trs_matrix(engine.R3D_Trs{t = {2, 0, center_z}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}})
    options := engine.r3d_king3d_ground_options(model_matrix)
    options.max_pelvis_drop = 0.5
    options.max_foot_correction = 0.5
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    for age in ([]f32{0, 0.03, 0.06, 0.1}) {
        f.controller.jump = .Land
        f.controller.jump_age = age
        engine.r3d_king3d_evaluate(&f.controller, &f.pose, &f.model)
        if age == 0 { testing.expect(t, f.controller.squash > 0.99) }
        if f.controller.squash <= 0 { continue }
        result := engine.r3d_king3d_ground_ik(&f.controller, &f.pose, &f.model, &world, options)
        testing.expectf(t, result.hits[0] && result.hits[1] && result.solve.ok, "slope %v age %v: no ground solve", slope_deg, age)
        testing.expectf(t, result.solve.max_error <= 0.03, "slope %v age %v: ik error %v", slope_deg, age, result.solve.max_error)
        for side in 0 ..< 2 {
            end := f.controller.bones.foot[side]
            world_end := engine.r3d_mat4_transform_point(model_matrix, king3d_model_matrix_position(f.pose.global[end]))
            testing.expectf(t, linalg.length(world_end - result.targets[side]) <= 0.03, "slope %v age %v side %v: foot %v target %v", slope_deg, age, side, world_end, result.targets[side])
            origin := [3]f32{world_end.x, world_end.y + options.ray_height, world_end.z}
            distance, _, hit := engine.r3d_raycast(&world, origin, {0, -1, 0}, options.ray_depth, options.mask)
            testing.expect(t, hit)
            // the ankle sits above the ground (no sinking) and not higher than a planted ankle
            above := world_end.y - (origin.y - distance)
            testing.expectf(t, above >= -0.01 && above <= 0.2, "slope %v age %v side %v: ankle %.3f m above ground", slope_deg, age, side, above)
        }
    }
}

@(test)
test_king3d_ground_ik_landing_squash_flat :: proc(t: ^testing.T) {
    king3d_landing_on_ground(t, 0)
}

@(test)
test_king3d_ground_ik_landing_squash_slope_25 :: proc(t: ^testing.T) {
    king3d_landing_on_ground(t, 25)
}

@(test)
test_king3d_ground_ik_limits_are_world_metres :: proc(t: ^testing.T) {
    f := king3d_fixture()
    defer king3d_destroy_fixture(&f)
    testing.expect(t, f.ok)
    if !f.ok { return }
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    engine.r3d_king3d_evaluate(&f.controller, &f.pose, &f.model)
    slope := math.tan(math.to_radians(f32(25)))
    center_z := f32(-1)
    a := [3]f32{-5, -5 * slope, center_z - 5}
    b := [3]f32{5, -5 * slope, center_z - 5}
    c := [3]f32{5, 5 * slope, center_z + 5}
    d := [3]f32{-5, 5 * slope, center_z + 5}
    tris: [dynamic]engine.R3D_Tri
    append(&tris, engine.r3d_tri_make(a, c, b, 1), engine.r3d_tri_make(b, d, c, 1))
    world: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&world)
    engine.r3d_world_add_mesh(&world, tris)
    king_scale := f32(2)
    model_matrix := engine.r3d_trs_matrix(engine.R3D_Trs{t = {2, 0, center_z}, r = engine.R3D_QUAT_IDENTITY, s = {king_scale, king_scale, king_scale}})
    options := engine.r3d_king3d_ground_options(model_matrix)
    options.max_pelvis_drop = 0.03
    options.max_foot_correction = 0.04
    result := engine.r3d_king3d_ground_ik(&f.controller, &f.pose, &f.model, &world, options)
    testing.expect(t, result.hits[0] && result.hits[1])
    testing.expect(t, result.solve.ok)
    testing.expect(t, math.abs(result.solve.pelvis_offset.y * king_scale + options.max_pelvis_drop) <= 1e-5)
    for side in 0 ..< 2 {
        world_correction := linalg.length(result.solve.feet[side].correction * king_scale)
        testing.expect(t, math.abs(world_correction - options.max_foot_correction) <= 1e-5)
    }
}

@(test)
test_king3d_ground_ray_adapter_25_degree_slope :: proc(t: ^testing.T) {
    f := king3d_fixture()
    defer king3d_destroy_fixture(&f)
    testing.expect(t, f.ok)
    if !f.ok { return }
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0, 0)
    engine.r3d_king3d_evaluate(&f.controller, &f.pose, &f.model)
    slope := math.tan(math.to_radians(f32(25)))
    center_z := f32(-1)
    a := [3]f32{-5, -5 * slope, center_z - 5}
    b := [3]f32{5, -5 * slope, center_z - 5}
    c := [3]f32{5, 5 * slope, center_z + 5}
    d := [3]f32{-5, 5 * slope, center_z + 5}
    tris: [dynamic]engine.R3D_Tri
    append(&tris, engine.r3d_tri_make(a, c, b, 1), engine.r3d_tri_make(b, d, c, 1))
    world: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&world)
    engine.r3d_world_add_mesh(&world, tris)
    model_matrix := engine.r3d_trs_matrix(engine.R3D_Trs{t = {2, 0, center_z}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}})
    options := engine.r3d_king3d_ground_options(model_matrix)
    options.max_pelvis_drop = 0.5
    options.max_foot_correction = 0.5
    result := engine.r3d_king3d_ground_ik(&f.controller, &f.pose, &f.model, &world, options)
    testing.expect(t, result.hits[0] && result.hits[1])
    testing.expect(t, result.solve.ok)
    for side in 0 ..< 2 {
        end := f.controller.bones.foot[side]
        lower := f.controller.bones.lower_leg[side]
        testing.expect(t, f.model.skeleton.parents[end] != lower)
        testing.expect(t, result.solve.feet[side].solve.detached_end)
        world_end := engine.r3d_mat4_transform_point(model_matrix, king3d_model_matrix_position(f.pose.global[end]))
        testing.expect(t, linalg.length(world_end - result.targets[side]) <= 0.03)
        expected_y := slope * (world_end.z - center_z) + options.clearance
        testing.expect(t, math.abs(world_end.y - expected_y) <= 0.03)
        origin := [3]f32{world_end.x, world_end.y + options.ray_height, world_end.z}
        distance, _, hit := engine.r3d_raycast(&world, origin, {0, -1, 0}, options.ray_depth, options.mask)
        testing.expect(t, hit)
        testing.expect(t, math.abs(world_end.y - (origin.y - distance) - options.clearance) <= 0.03)
    }
    testing.expect(t, result.solve.max_error <= 0.03)
    first := make([]engine.R3D_Trs, len(f.pose.local))
    defer delete(first)
    copy(first, f.pose.local[:])
    engine.r3d_king3d_evaluate(&f.controller, &f.pose, &f.model)
    again := engine.r3d_king3d_ground_ik(&f.controller, &f.pose, &f.model, &world, options)
    testing.expect(t, again.solve.ok && again.solve.max_error == result.solve.max_error)
    testing.expect(t, again.solve.pelvis_offset == result.solve.pelvis_offset)
    for i in 0 ..< len(first) {
        testing.expect(t, f.pose.local[i] == first[i])
    }
    fmt.printf("king3d_slope_25deg max_error=%.9fm pelvis_y=%.9fm left_error=%.9fm right_error=%.9fm\n", result.solve.max_error, result.solve.pelvis_offset.y, result.solve.feet[0].error, result.solve.feet[1].error)
}

@(private="file")
King3d_Leg_Stats :: struct {
    frames, planted: int,
    knee_min, sole_min, sole_max, slide_sum, slide_max: f32,
}

// Walks the knight along +Z (its facing) over a flat or 25 deg cross-slope
// ground at speed for secs, grounding the feet each frame; collects knee
// direction, planted-sole height and planted-foot world slide.
@(private="file")
king3d_walk_legs :: proc(f: ^King3d_Fixture, world: ^engine.R3D_Collision_World, speed, secs: f32, settle: f32 = 0.5) -> (st: King3d_Leg_Stats) {
    st.knee_min = max(f32)
    st.sole_min = max(f32)
    st.sole_max = -max(f32)
    dt := f32(1.0 / 60)
    z: f32
    previous: [2][3]f32
    was_planted: [2]bool
    f.kcc.vel = {0, 0, speed}
    steps := int((settle + secs) / dt)
    for i in 0 ..< steps {
        engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, dt, 0)
        engine.r3d_king3d_evaluate(&f.controller, &f.pose, &f.model)
        z += speed * dt
        m := engine.r3d_trs_matrix(engine.R3D_Trs{t = {0, 0, z}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}})
        options := engine.r3d_king3d_ground_options(m)
        engine.r3d_king3d_ground_ik(&f.controller, &f.pose, &f.model, world, options)
        lm := engine.r3d_king3d_leg_metrics(&f.controller, &f.pose, m, world)
        if f32(i) * dt < settle {
            for side in 0 ..< 2 { was_planted[side] = false }
            continue
        }
        st.frames += 1
        for side in 0 ..< 2 {
            st.knee_min = min(st.knee_min, lm.knee_forward[side])
            // planted = foot flat on the ground (heel and toe down)
            planted := lm.sole_hit[side] && lm.sole_height[side] < 0.01 && lm.sole_top[side] < 0.03
            if planted {
                st.planted += 1
                st.sole_min = min(st.sole_min, lm.sole_height[side])
                st.sole_max = max(st.sole_max, lm.sole_height[side])
                if was_planted[side] {
                    d := lm.ankle[side] - previous[side]
                    v := linalg.length([2]f32{d.x, d.z}) / dt
                    st.slide_sum += v
                    st.slide_max = max(st.slide_max, v)
                }
            }
            was_planted[side] = planted
            previous[side] = lm.ankle[side]
        }
    }
    return
}

@(private="file")
king3d_ground_world :: proc(world: ^engine.R3D_Collision_World, slope_deg: f32) {
    // height rises along +X (across the walking direction +Z)
    s := math.tan(math.to_radians(slope_deg))
    a := [3]f32{-50, -50 * s, -50}
    b := [3]f32{50, 50 * s, -50}
    c := [3]f32{50, 50 * s, 400}
    d := [3]f32{-50, -50 * s, 400}
    tris: [dynamic]engine.R3D_Tri
    append(&tris, engine.r3d_tri_make(a, c, b, 1), engine.r3d_tri_make(a, d, c, 1))
    engine.r3d_world_add_mesh(world, tris)
}

@(test)
test_king3d_legs_knees_forward_soles_grounded_no_skating :: proc(t: ^testing.T) {
    f := king3d_fixture()
    defer king3d_destroy_fixture(&f)
    testing.expect(t, f.ok)
    if !f.ok { return }
    for slope in ([]f32{0, 25}) {
        world: engine.R3D_Collision_World
        defer engine.r3d_world_destroy(&world)
        king3d_ground_world(&world, slope)
        for speed in ([]f32{0, 1.6, 4.5}) {
            st := king3d_walk_legs(&f, &world, speed, 2)
            mean := st.planted > 0 ? st.slide_sum / f32(st.planted) : 0
            fmt.printf("king3d_legs slope=%.0f speed=%.1f frames=%d planted=%d knee_min=%.4f sole=[%.4f %.4f] slide_mean=%.4f slide_max=%.4f\n",
                slope, speed, st.frames, st.planted, st.knee_min, st.sole_min, st.sole_max, mean, st.slide_max)
            testing.expectf(t, st.knee_min > -0.005, "slope %v speed %v: knee bends backwards (%v m)", slope, speed, st.knee_min)
            testing.expectf(t, st.planted > 0, "slope %v speed %v: no planted foot", slope, speed)
            testing.expectf(t, st.sole_min > -0.02, "slope %v speed %v: sole sinks %v m", slope, speed, st.sole_min)
            testing.expectf(t, mean < 0.1, "slope %v speed %v: planted foot slides %v m/s", slope, speed, mean)
            if speed == 0 { testing.expectf(t, st.planted == 2 * st.frames, "slope %v: standing foot not flat on the ground", slope) }
        }
    }
    // a teleport (reset onto the slope after running elsewhere) must not drag
    // the stance-foot locks along: both feet flat on the slope from frame one
    world: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&world)
    king3d_ground_world(&world, 25)
    king3d_walk_legs(&f, &world, 4.5, 1)
    st := king3d_walk_legs(&f, &world, 0, 0.5, 0.25)
    testing.expectf(t, st.planted == 2 * st.frames && st.sole_min > -0.02, "teleport: feet not planted (%v of %v, sole %v)", st.planted, 2 * st.frames, st.sole_min)
}

@(test)
test_king3d_seated_legs_straddle :: proc(t: ^testing.T) {
    f := king3d_fixture()
    defer king3d_destroy_fixture(&f)
    testing.expect(t, f.ok)
    if !f.ok { return }
    engine.r3d_king3d_set_mounted(&f.controller, true)
    engine.r3d_king3d_update(&f.controller, &f.model, &f.kcc, 0.5, 0)
    engine.r3d_king3d_evaluate(&f.controller, &f.pose, &f.model)
    m := engine.r3d_trs_matrix(engine.R3D_TRS_IDENTITY)
    lm := engine.r3d_king3d_leg_metrics(&f.controller, &f.pose, m)
    hips := king3d_model_matrix_position(f.pose.global[f.controller.bones.pelvis])
    for side in 0 ..< 2 {
        shin := linalg.length(lm.ankle[side] - lm.knee[side])
        out := math.abs(lm.ankle[side].x - hips.x)
        below := hips.y - lm.ankle[side].y
        fmt.printf("king3d_seated side=%d knee_fwd=%.4f ankle_out=%.4f ankle_below_hips=%.4f knee_ahead=%.4f shin=%.4f\n", side, lm.knee_forward[side], out, below, lm.knee[side].z - hips.z, shin)
        testing.expect(t, lm.knee_forward[side] > 0.1)
        // the foot hangs off the shin (Foot.* are Root children in this rig)
        testing.expect(t, shin > 0.3 && shin < 0.6)
    }
}

// The humanoid controller maps onto any rig through R3D_Humanoid_Rig (bone
// and clip names); the neutral humanoid3d names are the same controller.
@(test)
test_humanoid3d_rig_map :: proc(t: ^testing.T) {
    mix := engine.R3D_HUMANOID_RIG_MIXAMO
    testing.expect_value(t, mix.root, "")
    for side in 0 ..< 2 {
        testing.expect(t, len(mix.upper_leg[side]) > 0 && len(mix.lower_leg[side]) > 0 && len(mix.foot[side]) > 0)
    }
    f := king3d_fixture()
    if !f.ok { return } // model not in this checkout
    defer king3d_destroy_fixture(&f)
    def := f.controller
    testing.expect(t, def.bones.foot[0] >= 0 && def.bones.foot[1] >= 0)

    rig := engine.R3D_HUMANOID_RIG_DEFAULT
    rig.walk = "Run" // a different clip for the walk slot
    rig.head = "NoSuchBone"
    h: engine.R3D_Humanoid3d
    kcc := f.kcc
    testing.expect(t, engine.r3d_humanoid3d_init(&h, &f.model, &kcc, 1, rig))
    defer engine.r3d_humanoid3d_destroy(&h)
    testing.expect_value(t, h.clips[1], engine.r3d_anim_find_clip(f.model.clips[:], "Run"))
    testing.expect_value(t, h.bones.head, -1)
    testing.expect_value(t, h.bones.foot, def.bones.foot)

    bad := engine.R3D_HUMANOID_RIG_DEFAULT
    bad.idle = "NoSuchClip"
    h2: engine.R3D_Humanoid3d
    testing.expect(t, !engine.r3d_humanoid3d_init(&h2, &f.model, &kcc, 1, bad)) // a missing clip is reported
    engine.r3d_humanoid3d_destroy(&h2)
}
