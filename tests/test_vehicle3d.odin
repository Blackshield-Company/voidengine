package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(private="file")
ground :: proc(w: ^engine.R3D_Collision_World, ramp := false) {
    tris: [dynamic]engine.R3D_Tri
    S :: f32(400)
    append(&tris, engine.r3d_tri_make({-S, 0, -S}, {-S, 0, S}, {S, 0, S}, 1), engine.r3d_tri_make({-S, 0, -S}, {S, 0, S}, {S, 0, -S}, 1))
    if ramp {
        // 8 deg ramp rising along +z from z = 20 to 60, 10 m wide; lifted 1 cm so it wins over the floor
        h := math.tan(math.to_radians(f32(8))) * 40
        append(&tris, engine.r3d_tri_make({-5, 0.01, 20}, {-5, h, 60}, {5, h, 60}, 1), engine.r3d_tri_make({-5, 0.01, 20}, {5, h, 60}, {5, 0.01, 20}, 1))
    }
    engine.r3d_world_add_mesh(w, tris)
}

@(private="file")
drive :: proc(v: ^engine.R3D_Vehicle, w: ^engine.R3D_Collision_World, secs: f32, target_speed: f32 = -1) {
    for _ in 0 ..< int(secs * 120) {
        if target_speed >= 0 { v.throttle = clamp((target_speed - v.vx) * 0.5, -0.2, 1) }
        engine.r3d_vehicle_step(v, w, 1.0 / 120)
    }
}

@(test)
test_vehicle_suspension_and_straight_line :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    ground(&w)
    v := engine.r3d_vehicle_default({0, 0.7, 0})
    drive(&v, &w, 3)
    rest := v.rest_len - v.mass * 9.8 / 4 / v.spring
    testing.expectf(t, abs(v.pos.y - rest) < 0.01 && abs(v.vz) < 0.01 && v.grounded == 4, "rest y %v (want %v) vz %v", v.pos.y, rest, v.vz)
    // full throttle: accelerates, stays straight
    v.throttle = 1
    drive(&v, &w, 8)
    testing.expectf(t, v.vx > 25 && v.vx < 60 && abs(v.pos.x) < 0.01 && abs(v.yaw) < 1e-4, "vx %v x %v yaw %v", v.vx, v.pos.x, v.yaw)
    // brake from there: decel ~ brake_force / mass
    v.throttle = 0; v.brake = 1
    z0, v0 := v.pos.z, v.vx
    drive(&v, &w, 8)
    d := v.pos.z - z0
    ideal := v0 * v0 / (2 * v.brake_force / v.mass)
    testing.expectf(t, abs(v.vx) < 0.05 && d < ideal * 1.05 && d > ideal * 0.6, "stopped %v m from %v m/s (ideal %v), vx %v", d, v0, ideal, v.vx)
}

@(test)
test_vehicle_turning :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    ground(&w)
    // low speed: Ackermann radius wheelbase / tan(steer)
    v := engine.r3d_vehicle_default({0, 0.6, 0})
    v.steer = 0.5
    drive(&v, &w, 6, 3)
    delta := 0.5 * v.max_steer
    want := (v.cg_front + v.cg_rear) / math.tan(delta)
    got := engine.r3d_vehicle_speed(&v) / v.yaw_rate
    testing.expectf(t, v.yaw_rate > 0 && abs(got - want) / want < 0.15, "radius %v want %v", got, want)
    // high speed, full lock: lateral acceleration is grip-limited (understeer, no spin)
    h := engine.r3d_vehicle_default({0, 0.6, 0})
    drive(&h, &w, 2)
    h.vx = 25
    h.steer = 1
    drive(&h, &w, 3, 25)
    lat := engine.r3d_vehicle_speed(&h) * h.yaw_rate
    testing.expectf(t, lat > 4 && lat < h.mu * 9.8 * 1.08, "lateral accel %v m/s^2", lat)
    testing.expectf(t, abs(h.vy) < 0.25 * abs(h.vx), "sliding: vy %v vx %v", h.vy, h.vx)
    // steering right turns right
    r := engine.r3d_vehicle_default({0, 0.6, 0})
    r.steer = -0.5
    drive(&r, &w, 4, 5)
    testing.expect(t, r.yaw_rate < 0 && r.pos.x < 0)
}

@(test)
test_vehicle_ramp :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    ground(&w, ramp = true)
    v := engine.r3d_vehicle_default({0, 0.6, 0})
    pitch_max: f32
    for _ in 0 ..< int(12 * 120) {
        v.throttle = clamp((8 - v.vx) * 0.5, -0.2, 1)
        engine.r3d_vehicle_step(&v, &w, 1.0 / 120)
        if v.pos.z > 30 && v.pos.z < 55 { pitch_max = max(pitch_max, v.pitch) } // nose up = positive
        if v.pos.z > 55 { break }
    }
    h := math.tan(math.to_radians(f32(8))) * 35
    testing.expectf(t, v.pos.z > 55 && v.pos.y > h * 0.8, "on the ramp at z %v y %v (ramp %v)", v.pos.z, v.pos.y, h)
    testing.expectf(t, abs(pitch_max - math.to_radians(f32(8))) < 0.03, "pitch %v", pitch_max)
}

// On a side / down slope every wheel keeps a share of the load (the suspension
// follows the chassis pitch and roll), so the car still turns: the circle radius
// at a fixed steer matches flat ground, and no axle hangs unloaded.
@(test)
test_vehicle_turns_on_slope :: proc(t: ^testing.T) {
    radius: [2]f32
    for slope_deg, k in ([2]f32{0, 8}) {
        w: engine.R3D_Collision_World
        defer engine.r3d_world_destroy(&w)
        tris: [dynamic]engine.R3D_Tri
        S :: f32(400)
        g := math.tan(math.to_radians(slope_deg))
        append(&tris, engine.r3d_tri_make({-S, -S * g, -S}, {-S, -S * g, S}, {S, S * g, S}, 1), engine.r3d_tri_make({-S, -S * g, -S}, {S, S * g, S}, {S, S * g, -S}, 1))
        engine.r3d_world_add_mesh(&w, tris)
        v := engine.r3d_vehicle_default({0, 0.7, 0})
        v.steer = 0.3
        lo := f32(1)
        for i in 0 ..< 120 * 20 {
            v.throttle = clamp((12 - v.vx) * 0.6 + 0.3, 0, 1)
            engine.r3d_vehicle_step(&v, &w, 1.0 / 120)
            if i > 120 * 5 { for c in v.compress { lo = min(lo, c) } }
        }
        radius[k] = v.vx / v.yaw_rate
        testing.expectf(t, lo > 0.03, "slope %v deg: a wheel unloaded (compression %v)", slope_deg, lo)
    }
    testing.expectf(t, abs(radius[1] - radius[0]) / radius[0] < 0.05, "radius flat %v vs slope %v", radius[0], radius[1])
}
