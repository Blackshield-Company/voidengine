package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"
import engine "../src/core"

@(private="file")
horse_near :: proc "contextless" (a, b, epsilon: f32) -> bool {
    return abs(a - b) <= epsilon
}

@(private="file")
horse_wrap :: proc "contextless" (angle: f32) -> f32 {
    x := math.mod(angle + math.PI, 2 * math.PI)
    if x < 0 { x += 2 * math.PI }
    return x - math.PI
}

@(private="file")
horse_add_hull :: proc(out: ^[dynamic]engine.R3D_Tri, c: [8][3]f32) {
    faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {3, 7, 6, 2}, {0, 1, 5, 4}}
    for f in faces {
        append(out, engine.r3d_tri_make(c[f[0]], c[f[1]], c[f[2]], 1), engine.r3d_tri_make(c[f[0]], c[f[2]], c[f[3]], 1))
    }
}

@(private="file")
horse_add_box :: proc(out: ^[dynamic]engine.R3D_Tri, lo, hi: [3]f32) {
    horse_add_hull(out, {{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z}, {lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z}})
}

@(private="file")
horse_flat_world :: proc(size: f32 = 600) -> (w: engine.R3D_Collision_World) {
    tris: [dynamic]engine.R3D_Tri
    horse_add_box(&tris, {-size * 0.5, -1, -size * 0.5}, {size * 0.5, 0, size * 0.5})
    engine.r3d_world_add_mesh(&w, tris)
    return
}

@(private="file")
horse_add_wedge :: proc(out: ^[dynamic]engine.R3D_Tri, x, foot_z, deg, height: f32) {
    run := height / math.tan(math.to_radians(deg))
    end_z := foot_z - run
    horse_add_hull(out, {{x - 5, -1, foot_z}, {x + 5, -1, foot_z}, {x + 5, -1, end_z}, {x - 5, -1, end_z}, {x - 5, 0, foot_z}, {x + 5, 0, foot_z}, {x + 5, height, end_z}, {x - 5, height, end_z}})
    horse_add_box(out, {x - 5, -1, end_z - 20}, {x + 5, height, end_z})
}

@(private="file")
horse_at :: proc(w: ^engine.R3D_Collision_World, at: [3]f32 = {}, yaw: f32 = 0, ridden: bool = true) -> (h: engine.R3D_Horse) {
    h = engine.r3d_horse_default()
    h.rider = ridden
    engine.r3d_horse_place(&h, w, at + {0, 0.02, 0}, yaw)
    return
}

@(private="file")
horse_ride :: proc(h: ^engine.R3D_Horse, w: ^engine.R3D_Collision_World, frames: int, steer: [3]f32, taps: []int = nil, brake: bool = false) {
    for i in 0 ..< frames {
        up := false
        for tap in taps { if tap == i { up = true } }
        engine.r3d_horse_step(h, w, {steer = steer, gait_up = up, brake = brake}, 1.0 / 60.0)
    }
}

@(private="file")
horse_circle_radius :: proc(points: [][3]f32) -> f32 {
    a := [2]f32{points[0].x, points[0].z}
    b := [2]f32{points[len(points) / 2].x, points[len(points) / 2].z}
    c := [2]f32{points[len(points) - 1].x, points[len(points) - 1].z}
    area2 := abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x))
    return linalg.length(a - b) * linalg.length(b - c) * linalg.length(c - a) / (2 * area2)
}

@(private="file")
horse_expect_same :: proc(t: ^testing.T, a, b: ^engine.R3D_Horse) {
    testing.expect(t, a.pos == b.pos)
    testing.expect(t, a.vel == b.vel)
    testing.expect(t, a.yaw == b.yaw)
    testing.expect(t, a.speed == b.speed)
    testing.expect(t, a.actual_speed == b.actual_speed)
    testing.expect(t, a.target_speed == b.target_speed)
    testing.expect(t, a.gait == b.gait)
    testing.expect(t, a.on_floor == b.on_floor)
    testing.expect(t, a.floor_n == b.floor_n)
    testing.expect(t, a.floor_deg == b.floor_deg)
    testing.expect(t, a.air_s == b.air_s)
    testing.expect(t, a.release_s == b.release_s)
    testing.expect(t, a.had_input == b.had_input)
    testing.expect(t, a.halt_s == b.halt_s)
    testing.expect(t, a.gait_changes == b.gait_changes)
    testing.expect(t, a.edge_stops == b.edge_stops)
    testing.expect(t, a.stop_reason == b.stop_reason)
    testing.expect(t, a.anim.time_s == b.anim.time_s)
    testing.expect(t, a.anim.gait_weights == b.anim.gait_weights)
    testing.expect(t, a.anim.idle_weight == b.anim.idle_weight)
    testing.expect(t, a.anim.walk_weight == b.anim.walk_weight)
    testing.expect(t, a.anim.gallop_weight == b.anim.gallop_weight)
}

@(test)
test_horse3d_constants_speeds_radii_and_capsules :: proc(t: ^testing.T) {
    speeds := [5]f32{0, 1.8, 4, 7, 12}
    radii := [5]f32{0, 1.5, 4, 8, 16}
    for i in 0 ..< 5 {
        g := engine.R3D_Horse_Gait(i)
        testing.expect(t, engine.r3d_horse_target_speed(g) == speeds[i])
        testing.expect(t, horse_near(engine.r3d_horse_turn_radius(speeds[i]), radii[i], 1e-6))
    }
    testing.expect(t, horse_near(engine.r3d_horse_turn_radius(2.9), 2.75, 1e-5))
    testing.expect(t, horse_near(engine.r3d_horse_turn_radius(18), 24, 1e-5))
    testing.expect(t, horse_near(engine.r3d_horse_yaw_rate(0), 1.2, 1e-6))
    testing.expect(t, horse_near(engine.r3d_horse_yaw_rate(1.8), 1.2, 1e-6))
    testing.expect(t, horse_near(engine.r3d_horse_yaw_rate(4), 1, 1e-6))
    testing.expect(t, horse_near(engine.r3d_horse_yaw_rate(7), 0.875, 1e-6))
    testing.expect(t, horse_near(engine.r3d_horse_yaw_rate(12), 0.75, 1e-6))
    testing.expect(t, engine.r3d_horse_rider_clearance() == 2.71)
    testing.expect(t, horse_near(engine.r3d_horse_reach(4, .Trot), 3.4, 1e-6))
    testing.expect(t, horse_near(engine.r3d_horse_reach(12, .Gallop), 6.2, 1e-6))
    testing.expect(t, engine.R3D_HORSE_ACCELERATION == 4 && engine.R3D_HORSE_BRAKING == 9 && engine.R3D_HORSE_EDGE_BRAKING == 18)
    h := engine.r3d_horse_default()
    h.yaw = 0
    p, q := engine.r3d_horse_capsule(&h, {1, 2, 3}, 0)
    testing.expect(t, linalg.length(p - [3]f32{1, 2.4, 2.3}) < 1e-6 && linalg.length(q - [3]f32{1, 3.3, 2.3}) < 1e-6)
    p, q = engine.r3d_horse_capsule(&h, {1, 2, 3}, 1)
    testing.expect(t, linalg.length(p - [3]f32{1, 2.4, 3.7}) < 1e-6 && linalg.length(q - [3]f32{1, 3.3, 3.7}) < 1e-6)
    h.yaw = math.PI / 2
    p, _ = engine.r3d_horse_capsule(&h, {}, 0)
    testing.expect(t, horse_near(p.x, -0.7, 1e-6) && horse_near(p.z, 0, 1e-6))
    testing.expect(t, engine.r3d_horse_forward(0) == [3]f32{0, 0, -1})
}

@(test)
test_horse3d_gait_speeds_release_and_brake :: proc(t: ^testing.T) {
    w := horse_flat_world()
    defer engine.r3d_world_destroy(&w)
    h := horse_at(&w, {0, 0, 250})
    forward := [3]f32{0, 0, -1}
    horse_ride(&h, &w, 90, forward)
    testing.expect(t, h.gait == .Walk)
    testing.expectf(t, horse_near(h.speed, 1.8, 0.002), "walk speed %v", h.speed)
    testing.expectf(t, horse_near(h.actual_speed, 1.8, 0.03), "walk actual %v", h.actual_speed)
    for g in ([]engine.R3D_Horse_Gait{.Trot, .Canter, .Gallop}) {
        horse_ride(&h, &w, 150, forward, []int{0})
        testing.expect(t, h.gait == g)
        target := engine.r3d_horse_target_speed(g)
        testing.expectf(t, horse_near(h.speed, target, target * 0.001), "gait %v speed %v", g, h.speed)
        testing.expectf(t, horse_near(h.actual_speed, target, target * 0.03), "gait %v actual %v", g, h.actual_speed)
    }
    horse_ride(&h, &w, 5, forward, []int{0})
    testing.expect(t, h.gait == .Gallop)
    changes := h.gait_changes
    horse_ride(&h, &w, 1, {})
    testing.expect(t, h.gait == .Canter && h.gait_changes == changes + 1)
    horse_ride(&h, &w, 40, {})
    testing.expect(t, h.gait == .Trot)
    horse_ride(&h, &w, 60, forward, nil, true)
    testing.expect(t, h.gait == .Halt && h.speed < 0.01 && h.actual_speed < 0.03)
    testing.expect(t, h.on_floor && h.air_s == 0)
    testing.expect(t, h.gait_changes >= 7 && h.last_gait_to == .Halt)
}

@(test)
test_horse3d_turn_radius_and_full_circles :: proc(t: ^testing.T) {
    for gait in ([]engine.R3D_Horse_Gait{.Trot, .Gallop}) {
        w := horse_flat_world()
        h := horse_at(&w)
        taps: []int
        if gait == .Trot { taps = []int{5} } else { taps = []int{5, 6, 7} }
        horse_ride(&h, &w, 240, {0, 0, -1}, taps)
        testing.expect(t, h.gait == gait)
        path: [dynamic][3]f32
        start := h.pos
        previous_yaw := h.yaw
        turned := f32(0)
        rate := engine.r3d_horse_yaw_rate(engine.r3d_horse_target_speed(gait))
        frames := int(math.round(2 * math.PI / (rate / 60)))
        for i in 0 ..< frames {
            right := [3]f32{math.cos(h.yaw), 0, -math.sin(h.yaw)}
            horse_ride(&h, &w, 1, right)
            if i < 240 { append(&path, h.pos) }
            turned += abs(horse_wrap(h.yaw - previous_yaw))
            previous_yaw = h.yaw
        }
        radius := horse_circle_radius(path[60:])
        minimum := engine.r3d_horse_turn_radius(engine.r3d_horse_target_speed(gait))
        testing.expectf(t, radius >= minimum * 0.95 && radius < minimum * 1.3, "gait %v radius %v minimum %v", gait, radius, minimum)
        testing.expectf(t, abs(turned - 2 * math.PI) <= rate / 60 * 1.1, "gait %v turn %v", gait, turned)
        testing.expectf(t, linalg.length(h.pos - start) < 0.25, "gait %v circle closure %v", gait, linalg.length(h.pos - start))
        delete(path)
        engine.r3d_world_destroy(&w)
    }
}

@(test)
test_horse3d_slopes_20_28_32_35 :: proc(t: ^testing.T) {
    cases := []struct{deg: f32, ridden: bool, fast: bool, climbs: bool}{{20, true, true, true}, {28, true, false, true}, {28, false, false, true}, {32, true, false, false}, {32, false, false, false}, {35, true, true, false}}
    for c in cases {
        w := horse_flat_world()
        tris: [dynamic]engine.R3D_Tri
        horse_add_wedge(&tris, 0, -10, c.deg, 4)
        engine.r3d_world_add_mesh(&w, tris)
        h := horse_at(&w, {0, 0, 0}, 0, c.ridden)
        taps := c.fast ? []int{5, 6, 7} : []int{5}
        frames := c.deg == 20 ? 480 : 600
        saw_fast_cap := false
        for i in 0 ..< frames {
            up := false
            for tap in taps { if tap == i { up = true } }
            engine.r3d_horse_step(&h, &w, {steer = {0, 0, -1}, gait_up = up}, 1.0 / 60.0)
            if h.on_floor && h.floor_deg > 15 && h.gait <= .Trot { saw_fast_cap = true }
        }
        if c.climbs {
            testing.expectf(t, h.pos.y > 3.5 && h.on_floor, "%v deg ridden %v at %v", c.deg, c.ridden, h.pos)
            if c.fast { testing.expect(t, saw_fast_cap && h.gait <= .Trot) }
        } else {
            testing.expectf(t, h.pos.y < 0.5, "%v deg climbed to %v", c.deg, h.pos)
            testing.expectf(t, h.stop_reason == .None && h.edge_stops == 0, "%v deg reason %v stops %v", c.deg, h.stop_reason, h.edge_stops)
            testing.expectf(t, h.pos.z < -8.3, "%v deg stopped at %v", c.deg, h.pos)
        }
        engine.r3d_world_destroy(&w)
    }
}

@(test)
test_horse3d_cliff_quiet_hold_release_and_edge_turn :: proc(t: ^testing.T) {
    w := horse_flat_world(40)
    defer engine.r3d_world_destroy(&w)
    h := horse_at(&w, {0, 0, 10})
    horse_ride(&h, &w, 600, {0, 0, -1}, []int{10, 11})
    testing.expect(t, h.stop_reason == .Cliff && h.edge_stops == 1)
    testing.expect(t, h.on_floor && h.pos.y > -0.1 && h.pos.z > -19)
    held := h.pos
    changes := h.gait_changes
    for _ in 0 ..< 180 {
        engine.r3d_horse_step(&h, &w, {steer = {0, 0, -1}}, 1.0 / 60.0)
        testing.expect(t, h.gait == .Halt && h.speed < 0.01)
    }
    testing.expect(t, h.edge_stops == 1 && h.gait_changes == changes)
    testing.expect(t, linalg.length(h.pos - held) < 0.02)
    held_yaw := h.yaw
    horse_ride(&h, &w, 30, linalg.normalize([3]f32{1, 0, -1}))
    testing.expectf(t, abs(horse_wrap(h.yaw - held_yaw)) > 0.2 && h.pos.y > -0.1, "turn yaw %v held %v pos %v hold %v reason %v", h.yaw, held_yaw, h.pos, h.hold, h.stop_reason)
    for _ in 0 ..< 360 {
        if h.stop_reason == .None && h.pos.z > held.z + 0.2 { break }
        horse_ride(&h, &w, 1, {0, 0, 1})
    }
    testing.expect(t, h.stop_reason == .None && h.pos.z > held.z + 0.2)
    testing.expect(t, h.on_floor)
}

@(test)
test_horse3d_drop_no_horse_and_callback :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    tris: [dynamic]engine.R3D_Tri
    horse_add_box(&tris, {-20, -1, -10}, {20, 0, 30})
    horse_add_box(&tris, {-20, -6, -80}, {20, -5, -10})
    engine.r3d_world_add_mesh(&w, tris)
    h := horse_at(&w, {0, 0, 5})
    horse_ride(&h, &w, 480, {0, 0, -1})
    testing.expectf(t, h.stop_reason == .Drop && h.edge_stops == 1, "drop state %v at %v", h.stop_reason, h.pos)
    testing.expect(t, h.pos.y > -0.1 && h.pos.z > -10)
    engine.r3d_world_destroy(&w)

    w2 := horse_flat_world()
    h2 := horse_at(&w2)
    volumes := []engine.R3D_Horse_Volume{{bmin = {-10, -2, -23}, bmax = {10, 4, -17}}}
    h2.no_horse_volumes = volumes
    horse_ride(&h2, &w2, 400, {0, 0, -1}, []int{10, 11})
    testing.expectf(t, h2.stop_reason == .No_Horse && h2.edge_stops == 1, "zone state %v at %v", h2.stop_reason, h2.pos)
    testing.expect(t, h2.pos.z > -16.3 && h2.on_floor)
    engine.r3d_world_destroy(&w2)

    w3 := horse_flat_world()
    h3 := horse_at(&w3)
    h3.blocked_at = proc "contextless" (point: [3]f32, user: rawptr) -> bool { return point.z < -15 && abs(point.x) < 5 }
    horse_ride(&h3, &w3, 480, {0, 0, -1})
    testing.expect(t, h3.stop_reason == .Interior && h3.edge_stops == 1)
    testing.expect(t, h3.pos.z > -15)
    engine.r3d_world_destroy(&w3)
}

@(test)
test_horse3d_low_clearance_and_riderless_exception :: proc(t: ^testing.T) {
    for height in ([]f32{2.5, 3.2}) {
        w := horse_flat_world()
        tris: [dynamic]engine.R3D_Tri
        horse_add_box(&tris, {-10, height, -20}, {10, height + 0.6, -10})
        engine.r3d_world_add_mesh(&w, tris)
        h := horse_at(&w)
        horse_ride(&h, &w, 400, {0, 0, -1}, []int{10})
        if height < 3 {
            testing.expectf(t, h.stop_reason == .Low_Clearance && h.edge_stops == 1, "roof state %v at %v", h.stop_reason, h.pos)
            testing.expect(t, h.pos.z > -9.5)
        } else {
            testing.expectf(t, h.stop_reason == .None && h.pos.z < -20, "high roof state %v at %v", h.stop_reason, h.pos)
        }
        engine.r3d_world_destroy(&w)
    }
    w2 := horse_flat_world()
    tris2: [dynamic]engine.R3D_Tri
    horse_add_box(&tris2, {-10, 2.5, -60.3}, {10, 3.3, -59.7})
    engine.r3d_world_add_mesh(&w2, tris2)
    h2 := horse_at(&w2)
    horse_ride(&h2, &w2, 600, {0, 0, -1}, []int{10, 11, 12})
    testing.expectf(t, h2.stop_reason == .Low_Clearance, "beam state %v at %v", h2.stop_reason, h2.pos)
    testing.expect(t, h2.pos.z > -59.7)
    engine.r3d_world_destroy(&w2)

    w3 := horse_flat_world()
    tris3: [dynamic]engine.R3D_Tri
    horse_add_box(&tris3, {-10, 2.5, -20}, {10, 3.1, -10})
    engine.r3d_world_add_mesh(&w3, tris3)
    h3 := horse_at(&w3, {}, 0, false)
    horse_ride(&h3, &w3, 400, {0, 0, -1}, []int{10})
    testing.expect(t, h3.stop_reason == .None && h3.pos.z < -20)
    engine.r3d_world_destroy(&w3)
}

@(test)
test_horse3d_hold_release_threshold :: proc(t: ^testing.T) {
    w := horse_flat_world()
    defer engine.r3d_world_destroy(&w)
    h := horse_at(&w)
    h.hold = true
    h.hold_dir = {0, -1}
    a19 := math.to_radians(f32(19))
    engine.r3d_horse_step(&h, &w, {steer = {math.sin(a19), 0, -math.cos(a19)}}, 1.0 / 60.0)
    testing.expect(t, h.hold && h.gait == .Halt && h.speed == 0)
    a21 := math.to_radians(f32(21))
    engine.r3d_horse_step(&h, &w, {steer = {math.sin(a21), 0, -math.cos(a21)}}, 1.0 / 60.0)
    testing.expect(t, !h.hold && h.gait == .Walk && h.speed > 0)
    h.hold = true
    h.hold_dir = {0, -1}
    engine.r3d_horse_step(&h, &w, {}, 1.0 / 60.0)
    testing.expect(t, !h.hold)
}

@(test)
test_horse3d_pivot_before_walk :: proc(t: ^testing.T) {
    w := horse_flat_world()
    defer engine.r3d_world_destroy(&w)
    h := horse_at(&w)
    start := h.pos
    horse_ride(&h, &w, 60, {0, 0, 1})
    testing.expect(t, h.pivoting)
    testing.expect(t, linalg.length([2]f32{h.pos.x - start.x, h.pos.z - start.z}) < 0.05)
    testing.expect(t, h.speed < 0.01 && abs(h.yaw) > 0.8)
    horse_ride(&h, &w, 150, {0, 0, 1})
    testing.expect(t, abs(horse_wrap(h.yaw - math.PI)) < 0.1)
    testing.expect(t, h.pos.z > start.z + 0.3 && h.gait == .Walk)
}

@(test)
test_horse3d_gravity_landing_and_downhill_snap :: proc(t: ^testing.T) {
    w := horse_flat_world()
    h := horse_at(&w)
    h.pos.y = 3
    h.on_floor = false
    h.floor_n = {0, 1, 0}
    saw_air := false
    for _ in 0 ..< 120 {
        engine.r3d_horse_step(&h, &w, {}, 1.0 / 60.0)
        if !h.on_floor { saw_air = true }
        testing.expect(t, h.air_s >= 0 && h.vel.y >= -50)
    }
    testing.expect(t, saw_air && h.on_floor && h.air_s == 0)
    testing.expect(t, horse_near(h.pos.y, 0.01, 0.002) && h.actual_speed == 0)
    engine.r3d_world_destroy(&w)

    w2 := horse_flat_world()
    tris: [dynamic]engine.R3D_Tri
    horse_add_wedge(&tris, 0, -10, 20, 4)
    engine.r3d_world_add_mesh(&w2, tris)
    ground := engine.r3d_ground_below(&w2, {0, 20, -15}, 1, 40)
    h2 := horse_at(&w2, {0, ground, -15}, math.PI)
    start_y := h2.pos.y
    left_floor := false
    for _ in 0 ..< 240 {
        horse_ride(&h2, &w2, 1, {0, 0, 1})
        if !h2.on_floor { left_floor = true }
    }
    testing.expect(t, h2.pos.y < start_y - 1 && h2.on_floor && !left_floor)
    testing.expectf(t, h2.pos.z > -10 && horse_near(h2.pos.y, 0.01, 0.03), "downhill at %v start %v reason %v speed %v", h2.pos, start_y, h2.stop_reason, h2.speed)
    engine.r3d_world_destroy(&w2)
}

@(test)
test_horse3d_riderless_airborne_horse_falls_and_lands :: proc(t: ^testing.T) {
    w := horse_flat_world()
    defer engine.r3d_world_destroy(&w)
    h := horse_at(&w, {0, 3, 0}, 0, false)
    testing.expect(t, !h.on_floor)
    landed := false
    for _ in 0 ..< 120 {
        engine.r3d_horse_update(&h, &w, {}, 1.0 / 60.0)
        if h.on_floor { landed = true; break }
    }
    testing.expectf(t, landed, "riderless horse remained airborne at %v", h.pos)
    testing.expect(t, horse_near(h.pos.y, 0.01, 0.002))
}

@(test)
test_horse3d_riderless_halts_then_quiet_parks :: proc(t: ^testing.T) {
    w := horse_flat_world()
    defer engine.r3d_world_destroy(&w)
    h := horse_at(&w)
    horse_ride(&h, &w, 200, {0, 0, -1}, []int{5, 6})
    testing.expect(t, h.speed > 5)
    h.rider = false
    engine.r3d_horse_update(&h, &w, {}, 1.0 / 60.0)
    testing.expect(t, h.gait == .Halt)
    for _ in 0 ..< 89 { engine.r3d_horse_update(&h, &w, {}, 1.0 / 60.0) }
    testing.expect(t, h.speed < 0.01 && h.gait == .Halt)
    parked := h.pos
    steps := h.physics_steps
    queries := w.queries
    phase := h.anim.time_s
    parked_count := h.parked_steps
    for _ in 0 ..< 30 { engine.r3d_horse_update(&h, nil, {}, 1.0 / 60.0) }
    testing.expectf(t, h.pos == parked, "parked pos %v want %v", h.pos, parked)
    testing.expectf(t, h.parked && h.parked_steps == parked_count + 30, "parked %v count %v", h.parked, h.parked_steps)
    testing.expect(t, h.physics_steps == steps && w.queries == queries)
    testing.expect(t, h.actual_speed == 0 && h.vel == [3]f32{} && h.anim.time_s > phase)
}

@(test)
test_horse3d_fixed_substep_determinism :: proc(t: ^testing.T) {
    w := horse_flat_world()
    defer engine.r3d_world_destroy(&w)
    a := horse_at(&w, {0, 0, 40})
    b := horse_at(&w, {0, 0, 40})
    for frame in 0 ..< 120 {
        steer := frame < 60 ? [3]f32{0, 0, -1} : linalg.normalize([3]f32{0.4, 0, -1})
        up := frame == 5 || frame == 30 || frame == 70
        input := engine.R3D_Horse_Input{steer = steer, gait_up = up}
        engine.r3d_horse_step(&a, &w, input, 1.0 / 30.0)
        engine.r3d_horse_step(&b, &w, input, 1.0 / 60.0)
        input.gait_up = false
        engine.r3d_horse_step(&b, &w, input, 1.0 / 60.0)
        horse_expect_same(t, &a, &b)
    }
    c := horse_at(&w, {0, 0, 40})
    d := horse_at(&w, {0, 0, 40})
    for frame in 0 ..< 120 {
        steer := frame < 60 ? [3]f32{0, 0, -1} : linalg.normalize([3]f32{0.4, 0, -1})
        up := frame == 5 || frame == 30 || frame == 70
        input := engine.R3D_Horse_Input{steer = steer, gait_up = up}
        engine.r3d_horse_step(&c, &w, input, 1.0 / 60.0)
        engine.r3d_horse_step(&d, &w, input, 1.0 / 60.0)
        horse_expect_same(t, &c, &d)
    }
}

@(test)
test_horse3d_four_gait_animation_description :: proc(t: ^testing.T) {
    expected_walk := [5]f32{0, 1, 2.0 / 3.0, 1.0 / 3.0, 0}
    expected_gallop := [5]f32{0, 0, 1.0 / 3.0, 2.0 / 3.0, 1}
    for i in 0 ..< 5 {
        h := engine.r3d_horse_default()
        h.rider = true
        engine.r3d_horse_set_gait(&h, engine.R3D_Horse_Gait(i))
        h.speed = engine.r3d_horse_target_speed(h.gait)
        engine.r3d_horse_animate(&h, 0)
        engine.r3d_horse_animate(&h, 0.2)
        testing.expect(t, h.anim.gait == engine.R3D_Horse_Gait(i))
        testing.expect(t, horse_near(h.anim.idle_weight, i == 0 ? 1 : 0, 1e-6))
        testing.expect(t, horse_near(h.anim.walk_weight, expected_walk[i], 1e-6))
        testing.expect(t, horse_near(h.anim.gallop_weight, expected_gallop[i], 1e-6))
        testing.expect(t, h.anim.rate == 1)
        testing.expect(t, h.anim.synthetic == (i == 2 || i == 3))
        for j in 0 ..< 4 {
            want := i > 0 && j == i - 1 ? f32(1) : 0
            testing.expect(t, horse_near(h.anim.gait_weights[j], want, 1e-6))
        }
    }
    h := engine.r3d_horse_default()
    engine.r3d_horse_set_gait(&h, .Canter)
    h.speed = 0.1
    engine.r3d_horse_animate(&h, 0.2)
    testing.expect(t, h.anim.idle_weight == 1 && h.anim.rate == 1)
    h.speed = 3.5
    h.halt_s = 0
    engine.r3d_horse_animate(&h, 0.2)
    testing.expect(t, h.anim.rate == 0.5)
    h.speed = 20
    engine.r3d_horse_animate(&h, 0.2)
    testing.expect(t, horse_near(h.anim.rate, 1.4, 1e-6))
    h.halt_s = engine.R3D_HORSE_HALT_CLIP_S
    engine.r3d_horse_animate(&h, 0)
    engine.r3d_horse_animate(&h, 0.2)
    testing.expect(t, h.anim.halt && h.anim.idle_weight > 0 && h.anim.rate == 1)
}

@(test)
test_horse3d_animation_time_stays_bounded :: proc(t: ^testing.T) {
    h := engine.r3d_horse_default()
    for _ in 0 ..< 70_000 {
        engine.r3d_horse_animate(&h, 1.0 / 60.0)
    }
    testing.expect(t, h.anim_time_s >= 0 && h.anim_time_s < engine.R3D_HORSE_ANIM_TIME_WRAP_S)
    testing.expect(t, h.anim_previous_time_s >= 0 && h.anim_previous_time_s < engine.R3D_HORSE_ANIM_TIME_WRAP_S)
}

@(test)
test_horse3d_real_asset_budget_when_present :: proc(t: ^testing.T) {
    path := "examples/templar_valley/assets/fetched/horse.glb"
    if !os.exists(path) { return }
    model, ok := engine.r3d_model_load(path)
    defer engine.r3d_model_destroy(&model)
    testing.expect(t, ok)
    if !ok { return }
    triangles := 0
    for p in model.prims { triangles += len(p.indices) / 3 }
    testing.expect_value(t, triangles, 2182)
    testing.expect(t, len(model.skins) > 0)
    if len(model.skins) > 0 { testing.expect_value(t, len(model.skins[0].joints), 50) }
    testing.expect(t, engine.r3d_anim_find_clip(model.clips[:], "Idle") >= 0)
    testing.expect(t, engine.r3d_anim_find_clip(model.clips[:], "Walk") >= 0)
    testing.expect(t, engine.r3d_anim_find_clip(model.clips[:], "Gallop") >= 0)
}

// The horse mesh's head and nose reach ~1.70 m ahead of the root at 1.5-2.4 m
// (king.glb horse scaled to the 1.55 m back): the body capsules end at 1.1 m,
// so without the head proxy the nose went ~0.6 m into walls and props.
@(test)
test_horse3d_head_stays_out_of_walls_and_props :: proc(t: ^testing.T) {
    // full wall ahead, every gait
    for taps in ([][]int{{}, {10}, {10, 11, 12}}) {
        w := horse_flat_world()
        tris: [dynamic]engine.R3D_Tri
        horse_add_box(&tris, {-10, 0, -30.5}, {10, 4, -30})
        engine.r3d_world_add_mesh(&w, tris)
        h := horse_at(&w)
        horse_ride(&h, &w, 900, {0, 0, -1}, taps)
        nose := -h.pos.z + engine.R3D_HORSE_HEAD_REACH
        testing.expectf(t, nose <= 30.0 + 1e-3, "nose %.3f past the wall at 30 (taps %v)", nose, taps)
        engine.r3d_world_destroy(&w)
    }
    // a head-high beam (a fence rail or a hay rack: 1.6-2.0 m) that the body passes under
    w := horse_flat_world()
    tris: [dynamic]engine.R3D_Tri
    horse_add_box(&tris, {-10, 1.6, -20.3}, {10, 2.0, -20})
    engine.r3d_world_add_mesh(&w, tris)
    h := horse_at(&w, {}, 0, false)
    horse_ride(&h, &w, 900, {0, 0, -1}, []int{10})
    testing.expectf(t, -h.pos.z + engine.R3D_HORSE_HEAD_REACH <= 20.0 + 1e-3, "riderless head through a 1.6 m rail: pos %v", h.pos)
    // the head proxy never counts as floor: standing with the head over a low wall keeps the hooves down
    w2 := horse_flat_world()
    tris2: [dynamic]engine.R3D_Tri
    horse_add_box(&tris2, {-10, 0, -2.2}, {10, 1.6, -1.2})
    engine.r3d_world_add_mesh(&w2, tris2)
    h2 := horse_at(&w2)
    testing.expectf(t, abs(h2.pos.y) < 0.05 && h2.on_floor, "placed horse lifted by its head: %v", h2.pos)
    engine.r3d_world_destroy(&w)
    engine.r3d_world_destroy(&w2)
}

// Sliding along a wall under an eave: the low-clearance probe looks along the
// facing, which points into the wall while the horse slides sideways, so the
// rider's head used to pass under an eave 2.3 m up. The ridden horse must
// stop where the head column first meets the overhang.
@(test)
test_horse3d_rider_head_clearance_while_sliding :: proc(t: ^testing.T) {
    for ridden in ([2]bool{true, false}) {
        w := horse_flat_world()
        tris: [dynamic]engine.R3D_Tri
        horse_add_box(&tris, {-60, 0, -6}, {60, 6, -5})       // wall
        horse_add_box(&tris, {-60, 2.3, -5}, {-8, 2.5, -3.2}) // eave on its left part
        engine.r3d_world_add_mesh(&w, tris)
        h := horse_at(&w, {}, 0, ridden)
        steer := linalg.normalize([3]f32{-1, 0, -1})
        under := 0
        for i in 0 ..< 900 {
            engine.r3d_horse_step(&h, &w, {steer = steer, gait_up = i == 10 || i == 11}, 1.0 / 60.0)
            _, _, hit := engine.r3d_raycast(&w, h.pos + {0, 0.3, 0}, {0, 1, 0}, engine.r3d_horse_rider_clearance() - 0.3, h.mask)
            if hit { under += 1 }
        }
        if ridden {
            testing.expectf(t, under == 0, "rider under the eave for %d steps (pos %v)", under, h.pos)
            testing.expectf(t, h.pos.x > -9 && h.pos.x < -4, "stopped at %v (expected near the eave edge x=-8)", h.pos)
        } else {
            testing.expectf(t, h.pos.x < -12, "riderless horse should pass under (pos %v)", h.pos)
        }
        engine.r3d_world_destroy(&w)
    }
}

// Gait-down is part of the horse input (one path for pad B / Ctrl and the
// stick-magnitude drop): one step slower per press, a single press is not
// repeated across the sub-steps of a long frame.
@(test)
test_horse3d_gait_down_input :: proc(t: ^testing.T) {
    w := horse_flat_world()
    defer engine.r3d_world_destroy(&w)
    h := horse_at(&w, {0, 0, 0}, 0, true)
    for i in 0 ..< 30 { engine.r3d_horse_step(&h, &w, {steer = {0, 0, -1}, gait_up = i == 2 || i == 4}, 1.0 / 60.0) }
    start := h.gait
    testing.expectf(t, int(start) >= 2, "gait %v", start)
    engine.r3d_horse_step(&h, &w, {steer = {0, 0, -1}, gait_down = true}, 1.0 / 60.0)
    testing.expect(t, int(h.gait) == int(start) - 1)
    // a 0.2 s frame sub-steps; the press still counts once
    engine.r3d_horse_step(&h, &w, {steer = {0, 0, -1}, gait_down = true}, 0.2)
    testing.expect(t, int(h.gait) == int(start) - 2)
}

