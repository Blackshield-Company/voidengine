package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(private="file")
robust_quad :: proc(out: ^[dynamic]engine.R3D_Tri, a, b, c, d: [3]f32) {
    append(out, engine.r3d_tri_make(a, b, c, 3), engine.r3d_tri_make(a, c, d, 3))
}

@(private="file")
robust_box :: proc(out: ^[dynamic]engine.R3D_Tri, lo, hi: [3]f32) {
    c := [8][3]f32{{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z},
                   {lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z}}
    faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {3, 7, 6, 2}, {0, 1, 5, 4}}
    for f in faces { robust_quad(out, c[f[0]], c[f[1]], c[f[2]], c[f[3]]) }
}

@(private="file")
robust_floor :: proc(out: ^[dynamic]engine.R3D_Tri, y: f32 = 0) {
    robust_quad(out, {-100, y, -100}, {-100, y, 100}, {100, y, 100}, {100, y, -100})
}

@(private="file")
robust_wall_x :: proc(out: ^[dynamic]engine.R3D_Tri, x, height: f32) {
    robust_quad(out, {x, -2, -20}, {x, -2, 20}, {x, height, 20}, {x, height, -20})
}

@(private="file")
robust_finite :: proc(k: ^engine.R3D_Kcc) -> bool {
    return !math.is_nan(k.pos.x + k.pos.y + k.pos.z + k.vel.x + k.vel.y + k.vel.z) &&
        !math.is_inf(k.pos.x + k.pos.y + k.pos.z + k.vel.x + k.vel.y + k.vel.z)
}

@(test)
test_kcc_max_fall_thin_mesh_and_heightfield :: proc(t: ^testing.T) {
    for use_hf in ([]bool{false, true}) {
        w: engine.R3D_Collision_World
        hf: engine.R3D_Heightfield
        if use_hf {
            hf = engine.r3d_heightfield_make(33, 1, {-16, -16})
            w.hf = &hf
            w.hf_mask = 3
        } else {
            tris: [dynamic]engine.R3D_Tri
            robust_floor(&tris)
            engine.r3d_world_add_mesh(&w, tris)
        }
        k := engine.r3d_kcc_default()
        k.pos = {0, 20, 0}
        k.vel.y = -k.max_fall
        for _ in 0 ..< 120 {
            engine.r3d_kcc_step(&k, &w, {}, 1.0 / 60)
            testing.expectf(t, k.pos.y >= -0.001, "tunneling through floor, hf=%v pos=%v", use_hf, k.pos)
        }
        testing.expect(t, k.on_floor)
        testing.expectf(t, abs(k.pos.y - 0.01) < 0.002, "landing height hf=%v pos=%v", use_hf, k.pos)
        w.hf = nil
        engine.r3d_world_destroy(&w)
        if use_hf { engine.r3d_heightfield_destroy(&hf) }
    }
}

@(test)
test_kcc_run_speeds_thin_wall :: proc(t: ^testing.T) {
    for speed in ([]f32{4.5, 30}) {
        w: engine.R3D_Collision_World
        tris: [dynamic]engine.R3D_Tri
        robust_floor(&tris)
        robust_wall_x(&tris, 2, 5)
        engine.r3d_world_add_mesh(&w, tris)
        k := engine.r3d_kcc_default()
        k.run_speed = speed
        k.accel = 1000
        engine.r3d_kcc_place(&k, &w, {0, 0.2, 0})
        for _ in 0 ..< 120 {
            engine.r3d_kcc_step(&k, &w, engine.r3d_kcc_wish(&k, {1, 0}, true, 0), 1.0 / 60)
            testing.expectf(t, k.pos.x <= 2 - k.radius + 0.001, "passed thin wall at %v m/s: %v", speed, k.pos)
            testing.expect(t, robust_finite(&k))
        }
        testing.expect(t, k.on_floor)
        engine.r3d_world_destroy(&w)
    }
}

@(test)
test_kcc_dt_spikes_remain_stable :: proc(t: ^testing.T) {
    for dt in ([]f32{0.1, 0.25, 0.5}) {
        w: engine.R3D_Collision_World
        tris: [dynamic]engine.R3D_Tri
        robust_floor(&tris)
        robust_wall_x(&tris, 2, 5)
        engine.r3d_world_add_mesh(&w, tris)
        k := engine.r3d_kcc_default()
        k.run_speed = 30
        k.accel = 1000
        engine.r3d_kcc_place(&k, &w, {0, 0.2, 0})
        for _ in 0 ..< 20 {
            engine.r3d_kcc_step(&k, &w, engine.r3d_kcc_wish(&k, {1, 0}, true, 0), dt)
            testing.expect(t, robust_finite(&k))
            testing.expectf(t, k.pos.x <= 2 - k.radius + 0.001, "dt=%v wall pass-through: %v", dt, k.pos)
            testing.expectf(t, k.pos.y >= -0.001 && k.pos.y < 0.1, "dt=%v unstable height: %v", dt, k.pos)
        }
        k.pos = {0, 20, -10}
        k.vel = {0, -50, 0}
        k.on_floor = false
        engine.r3d_kcc_step(&k, &w, {}, dt)
        testing.expectf(t, k.pos.y >= -0.001, "dt=%v falling pass-through: %v", dt, k.pos)
        testing.expect(t, k.vel.y >= -k.max_fall)
        engine.r3d_world_destroy(&w)
    }
}

@(test)
test_kcc_idle_slope_no_creep_or_jitter :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    tris: [dynamic]engine.R3D_Tri
    tn := math.tan(math.to_radians(f32(30)))
    robust_quad(&tris, {-20, -20 * tn, -20}, {-20, -20 * tn, 20}, {20, 20 * tn, 20}, {20, 20 * tn, -20})
    engine.r3d_world_add_mesh(&w, tris)
    k := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&k, &w, {5, 5 * tn + 0.5, 0})
    testing.expect(t, k.on_floor)
    anchor := k.pos
    lo, hi := k.pos.y, k.pos.y
    airborne := 0
    for i in 0 ..< 600 {
        engine.r3d_kcc_step(&k, &w, {}, 1.0 / 60)
        if i >= 2 {
            lo = min(lo, k.pos.y)
            hi = max(hi, k.pos.y)
            if !k.on_floor { airborne += 1 }
        }
    }
    drift := linalg.length([2]f32{k.pos.x - anchor.x, k.pos.z - anchor.z})
    testing.expectf(t, drift <= 0.001, "slope creep %v m, from %v to %v", drift, anchor, k.pos)
    testing.expectf(t, hi - lo <= 0.0001, "vertical jitter %v m", hi - lo)
    testing.expect_value(t, airborne, 0)
    engine.r3d_world_destroy(&w)
}

@(test)
test_kcc_acute_wedge_no_jitter_or_penetration :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    tris: [dynamic]engine.R3D_Tri
    robust_floor(&tris)
    a := math.to_radians(f32(30))
    end0 := [3]f32{6 * math.cos(a), 0, 6 * math.sin(a)}
    end1 := [3]f32{6 * math.cos(a), 0, -6 * math.sin(a)}
    robust_quad(&tris, {0, 0, 0}, end0, end0 + {0, 4, 0}, {0, 4, 0})
    robust_quad(&tris, end1, {0, 0, 0}, {0, 4, 0}, end1 + {0, 4, 0})
    engine.r3d_world_add_mesh(&w, tris)
    k := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&k, &w, {4, 0.3, 0})
    max_last_step: f32
    previous := k.pos
    for i in 0 ..< 240 {
        engine.r3d_kcc_step(&k, &w, engine.r3d_kcc_wish(&k, {-1, 0}, true, 0), 1.0 / 60)
        if i >= 180 { max_last_step = max(max_last_step, linalg.length(k.pos - previous)) }
        previous = k.pos
        p, q := engine.r3d_kcc_segment(&k, k.pos)
        d, _ := engine.r3d_capsule_distance(&w, p, q, k.radius, 1, 0.1)
        testing.expectf(t, d >= -0.001, "wedge penetration %v at %v", d, k.pos)
        testing.expect(t, robust_finite(&k))
    }
    testing.expectf(t, max_last_step <= 0.001, "wedge jitter %v m/step", max_last_step)
    testing.expect(t, k.on_floor && k.pos.x > 0.7)
    engine.r3d_world_destroy(&w)
}

@(test)
test_kcc_step_overshoot_and_refusal :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    tris: [dynamic]engine.R3D_Tri
    robust_floor(&tris)
    robust_box(&tris, {2, 0, -5}, {8, 0.3, 5})
    robust_box(&tris, {2, 0, 10}, {8, 0.4, 15})
    engine.r3d_world_add_mesh(&w, tris)
    k := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&k, &w, {0, 0.2, 0})
    max_step_dx: f32
    for _ in 0 ..< 240 {
        old_x, old_steps := k.pos.x, k.steps_up
        engine.r3d_kcc_step(&k, &w, engine.r3d_kcc_wish(&k, {1, 0}, false, 0), 1.0 / 60)
        if k.steps_up > old_steps { max_step_dx = max(max_step_dx, k.pos.x - old_x) }
    }
    testing.expectf(t, max_step_dx <= k.walk_speed / 60 + 0.05, "step advanced %v m in one frame", max_step_dx)
    testing.expectf(t, k.pos.x > 2.2 && abs(k.pos.y - 0.31) < 0.02, "0.30 m step not climbed: %v", k.pos)
    k = engine.r3d_kcc_default()
    engine.r3d_kcc_place(&k, &w, {0, 0.2, 12})
    for _ in 0 ..< 180 { engine.r3d_kcc_step(&k, &w, engine.r3d_kcc_wish(&k, {1, 0}, false, 0), 1.0 / 60) }
    testing.expectf(t, k.pos.x <= 2 - k.radius + 0.001 && k.pos.y < 0.05, "0.40 m step accepted: %v", k.pos)
    testing.expect_value(t, k.steps_up, 0)
    engine.r3d_world_destroy(&w)
}

@(test)
test_kcc_partial_step_over_void_is_not_grounded :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    tris: [dynamic]engine.R3D_Tri
    robust_box(&tris, {0, 0, -2}, {4, 0.3, 2})
    engine.r3d_world_add_mesh(&w, tris)
    k := engine.r3d_kcc_default()
    k.pos = {-0.41, 0.01, 0}
    k.vel.x = 1.6
    k.on_floor = true
    engine.r3d_kcc_step(&k, &w, {1.6, 0, 0}, 1.0 / 60)
    testing.expectf(t, k.pos.y > 0.3, "partial step was not exercised: %v", k.pos)
    testing.expect(t, math.is_inf(engine.r3d_ground_below(&w, k.pos + {0, 0.1, 0}, 1, 0.7)))
    testing.expect(t, !k.on_floor)
    testing.expect_value(t, k.steps_up, 0)
    testing.expect_value(t, k.coyote_s, 0)
    engine.r3d_kcc_request_jump(&k)
    engine.r3d_kcc_step(&k, &w, {}, 1.0 / 60)
    testing.expect_value(t, k.jumps, 0)
    testing.expect(t, !k.on_floor && !k.jump_in_flight && k.air_s > 0)
}

@(test)
test_kcc_down_stairs_keeps_floor_contact :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    tris: [dynamic]engine.R3D_Tri
    robust_floor(&tris)
    for i in 0 ..< 6 {
        top := 0.9 - f32(i) * 0.15
        robust_box(&tris, {f32(i), 0, -3}, {f32(i + 1), top, 3})
    }
    engine.r3d_world_add_mesh(&w, tris)
    k := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&k, &w, {0.5, 1.2, 0})
    airborne := 0
    max_air: f32
    for i in 0 ..< 300 {
        engine.r3d_kcc_step(&k, &w, engine.r3d_kcc_wish(&k, {1, 0}, false, 0), 1.0 / 60)
        if i > 2 && !k.on_floor { airborne += 1 }
        max_air = max(max_air, k.air_s)
    }
    testing.expect_value(t, airborne, 0)
    testing.expectf(t, max_air <= 1.0 / 60, "stairs airborne for %v s", max_air)
    testing.expectf(t, k.pos.x > 6.5 && abs(k.pos.y - 0.01) < 0.02, "did not descend stairs: %v", k.pos)
    engine.r3d_world_destroy(&w)
}

// Far from the origin, a capsule that comes to rest a float's width from the
// corner where four level ground quads meet is in contact with each of them by
// its nearest edge, and those contact normals lean a hair apart. A sweep along
// one of them closes on another, at no distance, however often it is retried:
// the step used to end where it began and the walker stood still for good.
@(test)
test_kcc_walks_off_a_ground_mesh_corner :: proc(t: ^testing.T) {
    base := [3]f32{1060, 20.65841, 1018}
    for ox in ([]f32{-0.000366, -0.000122, 0, 0.000244}) {
        for oz in ([]f32{0.000305, 0.000122, 0, -0.000244}) {
            w: engine.R3D_Collision_World
            defer engine.r3d_world_destroy(&w)
            tris: [dynamic]engine.R3D_Tri
            defer delete(tris)
            for qz in -2 ..< 2 {
                for qx in -2 ..< 2 {
                    lo := base + {f32(qx) * 2, 0, f32(qz) * 2}
                    robust_quad(&tris, lo, lo + {0, 0, 2}, lo + {2, 0, 2}, lo + {2, 0, 0})
                }
            }
            engine.r3d_world_add_mesh(&w, tris)
            k := engine.r3d_kcc_default()
            k.mask = 3
            engine.r3d_kcc_place(&k, &w, base + {ox, 0.2, oz})
            for _ in 0 ..< 30 { engine.r3d_kcc_step(&k, &w, {}, 1.0 / 60) }
            from := k.pos
            for _ in 0 ..< 60 { engine.r3d_kcc_step(&k, &w, {2.26, 0, -2.26}, 1.0 / 60) }
            testing.expectf(t, robust_finite(&k), "at %v, %v: not finite", ox, oz)
            testing.expectf(t, k.pos.x - from.x > 1.5, "at %v, %v: walked %v m east in a second, wanted over 1.5", ox, oz, k.pos.x - from.x)
            testing.expectf(t, k.on_floor, "at %v, %v: not on the floor", ox, oz)
        }
    }
}
