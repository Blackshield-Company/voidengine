package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(private="file")
jump_quad :: proc(out: ^[dynamic]engine.R3D_Tri, a, b, c, d: [3]f32) {
    append(out, engine.r3d_tri_make(a, b, c, 3), engine.r3d_tri_make(a, c, d, 3))
}

@(private="file")
jump_box :: proc(out: ^[dynamic]engine.R3D_Tri, lo, hi: [3]f32) {
    c := [8][3]f32{{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z},
                   {lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z}}
    faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {3, 7, 6, 2}, {0, 1, 5, 4}}
    for f in faces { jump_quad(out, c[f[0]], c[f[1]], c[f[2]], c[f[3]]) }
}

@(private="file")
jump_flat_world :: proc(w: ^engine.R3D_Collision_World) {
    tris: [dynamic]engine.R3D_Tri
    jump_box(&tris, {-100, -1, -100}, {100, 0, 100})
    engine.r3d_world_add_mesh(w, tris)
}

@(test)
test_kcc_jump_apex_landing_and_no_double_jump :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    jump_flat_world(&w)
    k := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&k, &w, {0, 0.2, 0})
    start_y := k.pos.y
    engine.r3d_kcc_request_jump(&k)
    max_y, max_air := start_y, f32(0)
    landed := false
    for i in 0 ..< 90 {
        if i == 10 { engine.r3d_kcc_request_jump(&k) }
        engine.r3d_kcc_step(&k, &w, {}, 1.0 / 60)
        max_y = max(max_y, k.pos.y)
        max_air = max(max_air, k.air_s)
        if i > 10 && k.on_floor { landed = true }
    }
    testing.expectf(t, abs((max_y - start_y) - 1.0) < 0.05, "jump apex %v m", max_y - start_y)
    testing.expectf(t, max_air < 1.0, "jump stayed airborne %v s", max_air)
    testing.expect(t, landed && k.on_floor && abs(k.pos.y - 0.01) < 0.002)
    testing.expect_value(t, k.jumps, 1)
    testing.expect(t, k.vel.y == 0)
    engine.r3d_world_destroy(&w)
}

@(test)
test_kcc_jump_coyote_time_and_expiry :: proc(t: ^testing.T) {
    for allow in ([]bool{true, false}) {
        w: engine.R3D_Collision_World
        tris: [dynamic]engine.R3D_Tri
        jump_box(&tris, {-10, -1, -5}, {0, 0, 5})
        engine.r3d_world_add_mesh(&w, tris)
        k := engine.r3d_kcc_default()
        engine.r3d_kcc_place(&k, &w, {-1, 0.2, 0})
        guard := 0
        for k.on_floor && guard < 240 {
            engine.r3d_kcc_step(&k, &w, engine.r3d_kcc_wish(&k, {1, 0}, false, 0), 1.0 / 60)
            guard += 1
        }
        testing.expect(t, !k.on_floor && guard < 240)
        delay := allow ? 4 : 12
        for _ in 0 ..< delay { engine.r3d_kcc_step(&k, &w, {}, 1.0 / 60) }
        engine.r3d_kcc_request_jump(&k)
        engine.r3d_kcc_step(&k, &w, {}, 1.0 / 60)
        testing.expectf(t, k.jumps == (allow ? 1 : 0), "coyote allow=%v jumps=%d", allow, k.jumps)
        testing.expectf(t, allow ? k.vel.y > 0 : k.vel.y <= 0, "coyote allow=%v vertical velocity %v", allow, k.vel.y)
        engine.r3d_world_destroy(&w)
    }
}

@(test)
test_kcc_jump_buffer_fires_after_landing_once :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    jump_flat_world(&w)
    k := engine.r3d_kcc_default()
    k.pos = {0, 0.15, 0}
    k.vel.y = -2
    engine.r3d_kcc_request_jump(&k)
    saw_landing := false
    max_y := k.pos.y
    for _ in 0 ..< 90 {
        engine.r3d_kcc_step(&k, &w, {}, 1.0 / 60)
        if k.on_floor && k.jumps == 0 { saw_landing = true }
        max_y = max(max_y, k.pos.y)
    }
    testing.expect(t, saw_landing)
    testing.expect_value(t, k.jumps, 1)
    testing.expectf(t, max_y > 0.95, "buffered jump apex %v", max_y)
    testing.expect(t, k.on_floor)
    engine.r3d_world_destroy(&w)
}

@(test)
test_kcc_jump_buffer_shorter_than_dt_still_jumps :: proc(t: ^testing.T) {
    for buffer in ([]f32{1.0 / 60, 1.0 / 120}) {
        w: engine.R3D_Collision_World
        jump_flat_world(&w)
        k := engine.r3d_kcc_default()
        k.jump_buffer_time = buffer
        engine.r3d_kcc_place(&k, &w, {0, 0.2, 0})
        engine.r3d_kcc_request_jump(&k)
        engine.r3d_kcc_step(&k, &w, {}, 1.0 / 60)
        testing.expectf(t, k.jumps == 1 && k.vel.y > 0 && !k.on_floor, "buffer %.4f s did not jump", buffer)
        engine.r3d_world_destroy(&w)
    }
}

@(test)
test_kcc_nonpositive_max_step_dt_is_safe :: proc(t: ^testing.T) {
    for max_dt in ([]f32{0, -1}) {
        w: engine.R3D_Collision_World
        jump_flat_world(&w)
        k := engine.r3d_kcc_default()
        k.max_step_dt = max_dt
        engine.r3d_kcc_place(&k, &w, {0, 0.2, 0})
        for _ in 0 ..< 3 { engine.r3d_kcc_step(&k, &w, {1.6, 0, 0}, 0.02) }
        values := k.pos + k.vel
        testing.expect(t, !math.is_nan(values.x + values.y + values.z) && !math.is_inf(values.x + values.y + values.z))
        testing.expectf(t, k.on_floor && k.pos.x > 0 && abs(k.pos.y - 0.01) < 0.002, "max_step_dt %.3f left %v", max_dt, k.pos)
        engine.r3d_world_destroy(&w)
    }
}

@(test)
test_kcc_reduced_air_control :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    jump_flat_world(&w)
    ground := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&ground, &w, {0, 0.2, 0})
    air := engine.r3d_kcc_default()
    air.pos = {0, 100, 0}
    wish := engine.r3d_kcc_wish(&air, {1, 0}, true, 0)
    for _ in 0 ..< 10 {
        engine.r3d_kcc_step(&ground, &w, wish, 1.0 / 60)
        engine.r3d_kcc_step(&air, &w, wish, 1.0 / 60)
    }
    expected := air.accel * air.air_control * 10.0 / 60
    testing.expectf(t, abs(engine.r3d_kcc_horizontal_speed(&air) - expected) < 0.001, "air speed %v, expected %v", engine.r3d_kcc_horizontal_speed(&air), expected)
    testing.expectf(t, engine.r3d_kcc_horizontal_speed(&air) < engine.r3d_kcc_horizontal_speed(&ground) * 0.5, "air control not reduced")
    engine.r3d_world_destroy(&w)
}

@(test)
test_kcc_jump_ceiling_kills_upward_velocity :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    tris: [dynamic]engine.R3D_Tri
    jump_box(&tris, {-10, -1, -10}, {10, 0, 10})
    jump_box(&tris, {-2, 2, -2}, {2, 2.2, 2})
    engine.r3d_world_add_mesh(&w, tris)
    k := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&k, &w, {0, 0.2, 0})
    engine.r3d_kcc_request_jump(&k)
    max_y, max_air := k.pos.y, f32(0)
    hit_ceiling := false
    for _ in 0 ..< 90 {
        engine.r3d_kcc_step(&k, &w, {}, 1.0 / 60)
        max_y = max(max_y, k.pos.y)
        max_air = max(max_air, k.air_s)
        if k.jump_in_flight && k.vel.y == 0 { hit_ceiling = true }
        if hit_ceiling { testing.expect(t, k.vel.y <= 0) }
    }
    testing.expect(t, hit_ceiling)
    testing.expectf(t, max_y < 0.23, "ceiling let capsule rise to %v", max_y)
    testing.expectf(t, max_air < 1, "ceiling jump airborne %v s", max_air)
    testing.expect(t, k.on_floor && abs(k.pos.y - 0.01) < 0.002)
    testing.expect_value(t, k.jumps, 1)
    engine.r3d_world_destroy(&w)
}

@(test)
test_kcc_jump_lands_cleanly_on_slope :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    tris: [dynamic]engine.R3D_Tri
    tn := math.tan(math.to_radians(f32(25)))
    jump_quad(&tris, {-20, -20 * tn, -20}, {-20, -20 * tn, 20}, {20, 20 * tn, 20}, {20, 20 * tn, -20})
    engine.r3d_world_add_mesh(&w, tris)
    k := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&k, &w, {5, 5 * tn + 0.5, 0})
    start_y := k.pos.y
    engine.r3d_kcc_request_jump(&k)
    max_y := start_y
    landed, flickered := false, false
    for _ in 0 ..< 120 {
        engine.r3d_kcc_step(&k, &w, {}, 1.0 / 60)
        max_y = max(max_y, k.pos.y)
        if !k.jump_in_flight && k.air_s == 0 && k.on_floor {
            if landed && !k.on_floor { flickered = true }
            landed = true
        } else if landed && !k.on_floor {
            flickered = true
        }
        if landed { testing.expect(t, k.vel.y <= 0.001) }
    }
    testing.expect(t, landed && k.on_floor && !flickered)
    testing.expectf(t, abs((max_y - start_y) - 1) < 0.05, "slope jump apex %v", max_y - start_y)
    testing.expectf(t, abs(k.pos.y - start_y) < 0.01, "slope landing position %v", k.pos)
    testing.expect_value(t, k.jumps, 1)
    engine.r3d_world_destroy(&w)
}

@(test)
test_kcc_jump_onto_step_has_no_step_glitch :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    tris: [dynamic]engine.R3D_Tri
    jump_box(&tris, {-10, -1, -5}, {10, 0, 5})
    jump_box(&tris, {2, 0, -5}, {8, 0.3, 5})
    engine.r3d_world_add_mesh(&w, tris)
    k := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&k, &w, {1.4, 0.2, 0})
    engine.r3d_kcc_request_jump(&k)
    landed, flickered := false, false
    wish := engine.r3d_kcc_wish(&k, {1, 0}, false, 0)
    for _ in 0 ..< 120 {
        engine.r3d_kcc_step(&k, &w, wish, 1.0 / 60)
        if landed && !k.on_floor { flickered = true }
        if k.on_floor && k.pos.y > 0.25 { landed = true }
    }
    testing.expect(t, landed && k.on_floor && !flickered)
    testing.expectf(t, k.pos.x > 2.2 && abs(k.pos.y - 0.31) < 0.02, "step-edge landing %v", k.pos)
    testing.expect_value(t, k.steps_up, 0)
    testing.expect_value(t, k.jumps, 1)
    engine.r3d_world_destroy(&w)
}

@(test)
test_kcc_jump_refused_on_nonwalkable_slope :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    tris: [dynamic]engine.R3D_Tri
    tn := math.tan(math.to_radians(f32(55)))
    jump_quad(&tris, {-20, -20 * tn, -20}, {-20, -20 * tn, 20}, {20, 20 * tn, 20}, {20, 20 * tn, -20})
    engine.r3d_world_add_mesh(&w, tris)
    k := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&k, &w, {2, 2 * tn + 0.5, 0})
    start_y := k.pos.y
    max_y := start_y
    wish := engine.r3d_kcc_wish(&k, {1, 0}, true, 0)
    for _ in 0 ..< 120 {
        engine.r3d_kcc_request_jump(&k)
        engine.r3d_kcc_step(&k, &w, wish, 1.0 / 60)
        max_y = max(max_y, k.pos.y)
    }
    testing.expect_value(t, k.jumps, 0)
    testing.expectf(t, max_y - start_y <= 0.5, "non-walkable slope jump climb %v", max_y - start_y)
    testing.expect(t, k.vel.y <= 0.001)
    engine.r3d_world_destroy(&w)
}
