package voidengine_test

import "core:math"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(private="file")
flat :: proc(w: ^engine.R3D_Collision_World) {
    tris: [dynamic]engine.R3D_Tri
    S :: f32(4000)
    append(&tris, engine.r3d_tri_make({-S, 0, -S}, {-S, 0, S}, {S, 0, S}, 1), engine.r3d_tri_make({-S, 0, -S}, {S, 0, S}, {S, 0, -S}, 1))
    engine.r3d_world_add_mesh(w, tris)
}

@(private="file")
settle :: proc(v: ^engine.R3D_Vehicle, w: ^engine.R3D_Collision_World) {
    for _ in 0 ..< 120 { engine.r3d_vehicle_step(v, w, 1.0 / 120) }
}

// Time to 100 km/h at full throttle on the auto box (s).
@(private="file")
run_0_100 :: proc(v: ^engine.R3D_Vehicle, w: ^engine.R3D_Collision_World) -> f32 {
    settle(v, w)
    v.throttle = 1
    for i in 0 ..< 120 * 30 {
        engine.r3d_vehicle_step(v, w, 1.0 / 120)
        if v.vx >= 100 / 3.6 { return f32(i + 1) / 120 }
    }
    return 999
}

@(test)
test_vehicle_sim_engine_and_gears :: proc(t: ^testing.T) {
    v := engine.r3d_vehicle_sim_default({0, 0.7, 0})
    S := &v.sim
    // the torque curve: points and a linear blend between them, none past the end
    testing.expect_value(t, engine.r3d_engine_torque(&S.engine, 4000), 300)
    testing.expect(t, abs(engine.r3d_engine_torque(&S.engine, 2500) - 260) < 0.01)
    testing.expect_value(t, engine.r3d_engine_torque(&S.engine, 9000), 0)
    // ratios: gear 3 = 1.6 * 3.7; reverse negative; neutral 0
    testing.expect(t, abs(engine.r3d_gear_ratio(&S.gearbox, 3) - 5.92) < 1e-4)
    testing.expect(t, engine.r3d_gear_ratio(&S.gearbox, -1) < 0)
    testing.expect_value(t, engine.r3d_gear_ratio(&S.gearbox, 0), 0)
    // road speed at the redline in 1st: 7000 rpm / (3.4 * 3.7) * 2 pi / 60 * 0.32 m
    want := f32(7000) / (3.4 * 3.7) * math.TAU / 60 * 0.32
    testing.expect(t, abs(engine.r3d_gear_speed(&v, 1, 7000) - want) < 1e-3)
    testing.expect(t, abs(engine.r3d_gear_rpm(&v, 1, want) - 7000) < 0.5)
    // each gear is taller than the one before
    for g in 2 ..= S.gearbox.count { testing.expect(t, engine.r3d_gear_speed(&v, g, 7000) > engine.r3d_gear_speed(&v, g - 1, 7000)) }
}

@(test)
test_vehicle_sim_tyre_curve :: proc(t: ^testing.T) {
    v := engine.r3d_vehicle_sim_default({})
    T := &v.sim.tyre
    // the normalised curve: 0 at 0, peak 1 at u = 1, falls toward the slide share, never above 1
    testing.expect_value(t, engine.r3d_tyre_curve(0, 0.7, 0.5), 0)
    testing.expect_value(t, engine.r3d_tyre_curve(1, 0.7, 0.5), 1)
    best, best_u: f32
    for i in 0 ..= 400 {
        u := f32(i) / 50
        f := engine.r3d_tyre_curve(u, 0.7, 0.5)
        testing.expect(t, f <= 1 + 1e-6)
        if f > best { best, best_u = f, u }
    }
    testing.expect(t, abs(best_u - 1) < 0.021)
    testing.expect(t, abs(engine.r3d_tyre_curve(50, 0.7, 0.5) - 0.7) < 1e-3)
    // longitudinal peak at the peak slip ratio: mu_x * load
    load := T.nominal_load
    peak_x, peak_s: f32
    for i in 1 ..= 100 {
        s := f32(i) / 200
        fx, _ := engine.r3d_tyre_force(T, s, 0, load, 1)
        if fx > peak_x { peak_x, peak_s = fx, s }
    }
    testing.expect(t, abs(peak_s - T.peak_slip) < 0.006)
    testing.expect(t, abs(peak_x - T.mu_x * load) < 1)
    // lateral peak at the peak angle, opposing the slip
    peak_y, peak_a: f32
    for i in 1 ..= 100 {
        a := f32(i) / 200
        _, fy := engine.r3d_tyre_force(T, 0, a, load, 1)
        testing.expect(t, fy <= 0)
        if -fy > peak_y { peak_y, peak_a = -fy, a }
    }
    testing.expect(t, abs(peak_a - T.peak_angle) < 0.006)
    testing.expect(t, abs(peak_y - T.mu_y * load) < 1)
    // combined slip: inside the friction ellipse everywhere, on it at the peak
    for i in 0 ..< 24 {
        th := f32(i) / 24 * math.TAU
        for r in ([]f32{0.5, 1, 2, 4}) {
            s := r * T.peak_slip * math.cos(th)
            a := math.atan(r * math.tan(T.peak_angle) * math.sin(th))
            fx, fy := engine.r3d_tyre_force(T, s, a, load, 1)
            e := (fx / (T.mu_x * load)) * (fx / (T.mu_x * load)) + (fy / (T.mu_y * load)) * (fy / (T.mu_y * load))
            testing.expect(t, e <= 1 + 1e-4)
            if r == 1 { testing.expect(t, abs(e - 1) < 1e-3) }
        }
    }
    // braking while cornering leaves less side force than cornering alone
    _, fy_alone := engine.r3d_tyre_force(T, 0, T.peak_angle, load, 1)
    _, fy_both := engine.r3d_tyre_force(T, -T.peak_slip, T.peak_angle, load, 1)
    testing.expect(t, abs(fy_both) < abs(fy_alone) * 0.8)
    // load sensitivity: twice the load gives less than twice the grip; a surface scales it
    fx1, _ := engine.r3d_tyre_force(T, T.peak_slip, 0, load, 1)
    fx2, _ := engine.r3d_tyre_force(T, T.peak_slip, 0, 2 * load, 1)
    fxg, _ := engine.r3d_tyre_force(T, T.peak_slip, 0, load, 0.5)
    testing.expect(t, fx2 < 2 * fx1 && fx2 > 1.7 * fx1)
    testing.expect(t, abs(fxg - fx1 * 0.5) < 0.01)
}

@(test)
test_vehicle_sim_diff_split :: proc(t: ^testing.T) {
    // open: half each whatever the wheels do
    l, r := engine.r3d_diff_split(.Open, 1000, 50, 10, 60, 0.3)
    testing.expect_value(t, l, 500)
    testing.expect_value(t, r, 500)
    // limited slip: torque moves to the slower wheel, capped at preload + ratio * torque
    l, r = engine.r3d_diff_split(.Limited_Slip, 1000, 50, 10, 60, 0.3)
    testing.expect(t, abs(l + r - 1000) < 1e-3)
    testing.expect(t, r > l)
    testing.expect(t, abs((r - l) - 360) < 1e-3)
    // small speed difference: a proportional bias under the cap
    l, r = engine.r3d_diff_split(.Limited_Slip, 1000, 10.5, 10, 60, 0.3)
    testing.expect(t, abs((r - l) - 20) < 1e-3)
    // locked: one speed for both wheels on a split-grip surface (one side on ice)
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    flat(&w)
    ice :: proc(user: rawptr, p: [3]f32) -> f32 { return p.x > 0 ? 0.15 : 1 } // the left side (x > 0 at yaw 0) on ice
    spin_gap :: proc(w: ^engine.R3D_Collision_World, diff: engine.R3D_Diff) -> (gap, speed: f32) {
        v := engine.r3d_vehicle_sim_default({0, 0.7, 0})
        v.sim.diff = diff
        v.sim.grip = ice
        settle(&v, w)
        v.throttle = 1
        for _ in 0 ..< 240 { engine.r3d_vehicle_step(&v, w, 1.0 / 120) }
        return abs(v.sim.omega[2] - v.sim.omega[3]), v.vx
    }
    g_open, s_open := spin_gap(&w, .Open)
    g_lsd, s_lsd := spin_gap(&w, .Limited_Slip)
    g_lock, s_lock := spin_gap(&w, .Locked)
    testing.expect(t, g_lock < 1e-3)
    testing.expect(t, g_open > g_lsd)
    testing.expect(t, s_lsd > s_open && s_lock > s_open) // more drive reaches the grippy side
}

@(test)
test_vehicle_sim_shifts :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    flat(&w)
    // auto: shifts up through the box under full throttle, never past the limiter, one at a time
    v := engine.r3d_vehicle_sim_default({0, 0.7, 0})
    settle(&v, &w)
    v.throttle = 1
    last_gear := v.sim.gear
    max_rpm: f32
    for _ in 0 ..< 120 * 25 {
        engine.r3d_vehicle_step(&v, &w, 1.0 / 120)
        testing.expect(t, v.sim.gear >= last_gear && v.sim.gear <= last_gear + 1)
        last_gear = v.sim.gear
        max_rpm = max(max_rpm, v.sim.rpm)
    }
    testing.expect(t, v.sim.gear >= 5)
    testing.expect(t, max_rpm <= v.sim.engine.limiter_rpm + 50)
    // lifting off: engine braking slows the car more than rolling in neutral
    a := v
    b := v
    a.throttle, b.throttle = 0, 0
    b.sim.gearbox.mode = .Manual
    b.sim.gear, b.sim.next_gear = 0, 0
    a.sim.gearbox.mode = .Manual
    for _ in 0 ..< 240 { engine.r3d_vehicle_step(&a, &w, 1.0 / 120); engine.r3d_vehicle_step(&b, &w, 1.0 / 120) }
    testing.expect(t, a.vx < b.vx - 0.3)
    // manual: no shift without a press; a press takes shift_time with no drive, then the next gear
    m := engine.r3d_vehicle_sim_default({0, 0.7, 0})
    m.sim.gearbox.mode = .Manual
    settle(&m, &w)
    m.throttle = 1
    on_limiter := false
    for _ in 0 ..< 120 * 4 {
        engine.r3d_vehicle_step(&m, &w, 1.0 / 120)
        on_limiter ||= m.sim.limiter
    }
    testing.expect_value(t, m.sim.gear, 1)
    testing.expect(t, on_limiter)
    testing.expect(t, m.sim.rpm <= m.sim.engine.limiter_rpm + 50)
    m.sim.shift_up = true
    engine.r3d_vehicle_step(&m, &w, 1.0 / 120)
    testing.expect(t, m.sim.shift_t > 0)
    testing.expect_value(t, m.sim.drive_torque, 0)
    steps := int(m.sim.gearbox.shift_time * 120) + 2
    for _ in 0 ..< steps { engine.r3d_vehicle_step(&m, &w, 1.0 / 120) }
    testing.expect_value(t, m.sim.gear, 2)
    testing.expect_value(t, m.sim.shifts, 1)
    // reverse: the auto box picks it when stopped with the throttle negative, and the car backs up
    r := engine.r3d_vehicle_sim_default({0, 0.7, 0})
    settle(&r, &w)
    r.throttle = -0.6
    for _ in 0 ..< 240 { engine.r3d_vehicle_step(&r, &w, 1.0 / 120) }
    testing.expect_value(t, r.sim.gear, -1)
    testing.expect(t, r.vx < -1)
}

@(test)
test_vehicle_sim_0_100_and_layouts :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    flat(&w)
    for drive in engine.R3D_Drive {
        v := engine.r3d_vehicle_sim_default({0, 0.7, 0})
        v.sim.drive = drive
        want := engine.r3d_vehicle_predict_0_100(&v)
        got := run_0_100(&v, &w)
        testing.expectf(t, abs(got - want) < want * 0.12, "%v 0-100: simulated %.2f s, computed %.2f s", drive, got, want)
        testing.expect(t, abs(v.pos.x) < 0.5) // straight
    }
    // top speed in the top gear is where drag meets the engine; the car never exceeds the gear's redline speed
    v := engine.r3d_vehicle_sim_default({0, 0.7, 0})
    settle(&v, &w)
    v.throttle = 1
    for _ in 0 ..< 120 * 30 { engine.r3d_vehicle_step(&v, &w, 1.0 / 120) }
    top := engine.r3d_gear_speed(&v, v.sim.gearbox.count, v.sim.engine.limiter_rpm)
    testing.expect(t, v.vx < top + 1)
    testing.expect(t, v.vx > 45) // over 160 km/h
    // a corner: steady left turn holds a radius and grips; arcade model untouched by the sim fields
    c := engine.r3d_vehicle_sim_default({0, 0.7, 0})
    settle(&c, &w)
    for _ in 0 ..< 120 * 6 {
        c.throttle = clamp((15 - c.vx) * 0.3, 0, 1)
        engine.r3d_vehicle_step(&c, &w, 1.0 / 120)
    }
    c.steer = 0.3
    for _ in 0 ..< 120 * 4 {
        c.throttle = clamp((15 - c.vx) * 0.3, 0, 1)
        engine.r3d_vehicle_step(&c, &w, 1.0 / 120)
    }
    testing.expect(t, c.yaw_rate > 0.2)
    testing.expect(t, abs(c.vy) < 2)
}

@(test)
test_vehicle_sim_determinism :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    flat(&w)
    run :: proc(w: ^engine.R3D_Collision_World) -> engine.R3D_Vehicle {
        v := engine.r3d_vehicle_sim_default({0, 0.7, 0})
        v.sim.gearbox.mode = .Manual
        for i in 0 ..< 120 * 12 {
            v.throttle = i % 400 < 300 ? 1 : 0
            v.brake = i % 400 >= 340 ? 0.8 : 0
            v.steer = math.sin(f32(i) * 0.01) * 0.6
            v.sim.shift_up = i % 240 == 100
            v.sim.shift_down = i % 400 == 390
            v.sim.handbrake = i % 600 > 560 ? 1 : 0
            engine.r3d_vehicle_step(&v, w, 1.0 / 120)
        }
        return v
    }
    a := run(&w)
    b := run(&w)
    testing.expect(t, a.pos == b.pos && a.yaw == b.yaw && a.sim.omega == b.sim.omega && a.sim.rpm == b.sim.rpm)
    testing.expect(t, abs(a.pos.x) + abs(a.pos.z) > 20)
}

@(test)
test_vehicle_setup_file :: proc(t: ^testing.T) {
    good := `{"format": "vehicle", "version": 1, "mass": 900, "drive": "fwd", "diff": "open",
        "engine": {"curve": [[1000, 100], [4000, 150], [6500, 120]], "redline_rpm": 6500, "limiter_rpm": 6600},
        "gearbox": {"ratios": [3.2, 2.0, 1.4, 1.0], "mode": "manual", "up_rpm": 6200, "down_rpm": 2500},
        "tyre": {"mu_x": 0.9, "radius": 0.29}}`
    v, errs := engine.r3d_vehicle_setup_parse(good)
    testing.expectf(t, len(errs) == 0, "errors: %v", errs)
    testing.expect_value(t, v.model, engine.R3D_Vehicle_Model.Sim)
    testing.expect_value(t, v.mass, 900)
    testing.expect_value(t, v.sim.drive, engine.R3D_Drive.FWD)
    testing.expect_value(t, v.sim.diff, engine.R3D_Diff.Open)
    testing.expect_value(t, v.sim.engine.curve_n, 3)
    testing.expect_value(t, v.sim.gearbox.count, 4)
    testing.expect_value(t, v.sim.gearbox.mode, engine.R3D_Gear_Mode.Manual)
    testing.expect_value(t, v.sim.tyre.radius, 0.29)
    bad := `{"format": "vehicle", "mass": -3, "drive": "6wd", "wings": 2,
        "engine": {"curve": [[1000, 100], [900, 150]]},
        "gearbox": {"ratios": [3.2, 0, 1.4], "efficiency": 7},
        "tyre": {"mu_x": "lots"}}`
    _, errs = engine.r3d_vehicle_setup_parse(bad)
    joined := strings.join(errs, "\n", context.temp_allocator)
    for want in ([]string{"vehicle.mass:", "vehicle.drive: unknown value \"6wd\"", "vehicle: unknown field \"wings\"",
                          "vehicle.engine.curve[1]: rpm 900 must rise", "vehicle.gearbox.ratios[1]:", "vehicle.gearbox.efficiency:",
                          "vehicle.tyre.mu_x: expected a number"}) {
        testing.expectf(t, strings.contains(joined, want), "missing %q in:\n%s", want, joined)
    }
    _, errs = engine.r3d_vehicle_setup_parse("[1, 2")
    testing.expect(t, len(errs) == 1 && strings.has_prefix(errs[0], "vehicle: not JSON"))
}
