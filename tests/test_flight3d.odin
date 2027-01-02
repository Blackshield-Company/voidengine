package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(private = "file")
DT :: f32(1.0 / 60)

@(private = "file")
deg :: proc(d: f32) -> f32 { return math.to_radians(d) }

// The lift curve: the slope, the peak at the stall, the drop past it, the
// drag rise, flaps, and the stall speed against the trim.
@(test)
test_fly_lift_curve_and_stall :: proc(t: ^testing.T) {
    af := engine.fly_airframe_trainer()
    slope := (engine.fly_lift_coefficient(&af, deg(4)) - engine.fly_lift_coefficient(&af, deg(0))) / deg(4)
    testing.expectf(t, abs(slope - af.cl_alpha) < 0.02 * af.cl_alpha, "slope %v", slope)
    peak, at := f32(0), f32(0)
    for i in 0 ..= 600 {
        a := deg(f32(i) * 0.05)
        cl := engine.fly_lift_coefficient(&af, a)
        if cl > peak { peak, at = cl, a }
    }
    testing.expectf(t, at >= af.stall_alpha - deg(0.5) && at <= af.stall_alpha + af.stall_width, "peak at %v deg", math.to_degrees(at))
    testing.expect(t, engine.fly_lift_coefficient(&af, af.stall_alpha + deg(10)) < 0.75 * peak)
    // the negative side stalls too
    testing.expect(t, engine.fly_lift_coefficient(&af, -af.stall_alpha - deg(10)) > engine.fly_lift_coefficient(&af, -af.stall_alpha))
    // drag climbs past the stall
    cd5 := engine.fly_drag_coefficient(&af, deg(5), engine.fly_lift_coefficient(&af, deg(5)))
    cd25 := engine.fly_drag_coefficient(&af, deg(25), engine.fly_lift_coefficient(&af, deg(25)))
    testing.expectf(t, cd25 > 3 * cd5, "cd 5 %v 25 %v", cd5, cd25)
    // flaps: more lift at the same alpha, an earlier stall, more drag
    testing.expect(t, engine.fly_lift_coefficient(&af, deg(5), 1) > engine.fly_lift_coefficient(&af, deg(5)) + 0.4)
    testing.expect(t, engine.fly_drag_coefficient(&af, deg(5), 0.5, 1) > engine.fly_drag_coefficient(&af, deg(5), 0.5, 0))
    // the stall speed: level flight 5 % above it trims below the stall angle, 10 % under it cannot
    vs := engine.fly_stall_speed(&af)
    testing.expectf(t, vs > 24 && vs < 29, "stall speed %v", vs)
    testing.expect(t, engine.fly_trim(&af, vs * 1.05, 0).ok)
    testing.expect(t, !engine.fly_trim(&af, vs * 0.9, 0).ok)
}

// Trimmed level flight stays level: the trim solver and the step agree.
@(test)
test_fly_trim_level_flight :: proc(t: ^testing.T) {
    af := engine.fly_airframe_trainer()
    for v in ([]f32{40, 50, 60}) {
        c := engine.fly_craft_flying(af, {0, 500, 0}, 0.3, v)
        tr := engine.fly_trim(&c.af, v, 500)
        testing.expect(t, tr.ok)
        ctl := engine.Fly_Controls{pitch = tr.elevator / af.elevator_max, throttle = tr.throttle}
        for _ in 0 ..< 60 * 30 { engine.fly_step(&c, ctl, DT) }
        testing.expectf(t, abs(c.pos.y - 500) < 2, "%v m/s: altitude %v", v, c.pos.y)
        testing.expectf(t, abs(c.airspeed - v) < 0.5, "%v m/s: speed %v", v, c.airspeed)
        testing.expect(t, abs(engine.fly_bank(&c)) < deg(1))
    }
}

// A level turn at a held bank: the turn rate is g tan(bank) / V.
@(test)
test_fly_turn_rate :: proc(t: ^testing.T) {
    af := engine.fly_airframe_trainer()
    for bank_deg in ([]f32{20, 30, 45}) {
        c := engine.fly_craft_flying(af, {0, 600, 0}, 0, 50)
        ap := engine.fly_autopilot_make(600, 50)
        ap.bank = deg(bank_deg)
        turned := f32(0)
        last := engine.fly_heading(&c)
        for i in 0 ..< 60 * 30 {
            engine.fly_step(&c, engine.fly_autopilot(&ap, &c, DT), DT)
            h := engine.fly_heading(&c)
            d := h - last
            for d > math.PI { d -= 2 * math.PI }
            for d < -math.PI { d += 2 * math.PI }
            last = h
            if i >= 60 * 15 { turned += d }
        }
        rate := turned / 15
        want := engine.FLY_G * math.tan(deg(bank_deg)) / c.airspeed
        testing.expectf(t, abs(rate - want) < 0.05 * want, "bank %v: rate %v want %v", bank_deg, rate, want)
        testing.expectf(t, abs(c.pos.y - 600) < 10, "bank %v: altitude %v", bank_deg, c.pos.y)
        testing.expect(t, !c.crashed)
    }
}

// Past the stall angle the raw airframe stalls; the arcade assist holds it off.
@(test)
test_fly_stall_and_assist :: proc(t: ^testing.T) {
    af := engine.fly_airframe_trainer()
    {
        c := engine.fly_craft_flying(af, {0, 800, 0}, 0, 45)
        stalled := false
        for _ in 0 ..< 60 * 15 { engine.fly_step(&c, {pitch = 1, throttle = 0.2}, DT); stalled |= c.stalled }
        testing.expect(t, stalled)
    }
    {
        c := engine.fly_craft_flying(af, {0, 800, 0}, 0, 45)
        c.assist = engine.fly_assist_arcade()
        top := f32(0)
        for _ in 0 ..< 60 * 15 { engine.fly_step(&c, {pitch = 1, throttle = 0.2}, DT); top = max(top, c.alpha) }
        testing.expectf(t, top < af.stall_alpha, "arcade alpha %v", math.to_degrees(top))
    }
    // the arcade assist levels the wings when the stick is let go
    {
        c := engine.fly_craft_flying(engine.fly_airframe_arcade(), {0, 800, 0}, 0, 55)
        c.assist = engine.fly_assist_arcade()
        for _ in 0 ..< 60 { engine.fly_step(&c, {roll = 1, throttle = 0.6}, DT) }
        testing.expect(t, engine.fly_bank(&c) > deg(30))
        for _ in 0 ..< 60 * 4 { engine.fly_step(&c, {throttle = 0.6}, DT) }
        testing.expectf(t, abs(engine.fly_bank(&c)) < deg(3), "bank %v", math.to_degrees(engine.fly_bank(&c)))
        testing.expect(t, abs(c.pos.y - 800) < 40)
    }
}

// On the ground: resting on the gear, a take-off roll, a landing, a hard
// landing, a dive, nose-wheel steering.
@(test)
test_fly_ground_handling :: proc(t: ^testing.T) {
    af := engine.fly_airframe_trainer()
    c := engine.fly_craft_make(af, {0, 0, 0}, 0)
    for _ in 0 ..< 120 { engine.fly_step(&c, {}, DT) }
    load := c.gear_load[0] + c.gear_load[1] + c.gear_load[2]
    testing.expectf(t, abs(load - af.mass * engine.FLY_G) < 0.01 * af.mass * engine.FLY_G, "gear load %v", load)
    testing.expect(t, c.on_ground && !c.crashed)
    // take off: full throttle, rotate to 8 degrees above 30 m/s
    lift_off := f32(-1)
    for _ in 0 ..< 60 * 60 {
        ctl := engine.Fly_Controls{throttle = 1}
        if c.airspeed > 30 { ctl.pitch = clamp((deg(8) - engine.fly_pitch(&c)) * 4 - c.omega.x * 0.5, -1, 1) }
        engine.fly_step(&c, ctl, DT)
        if lift_off < 0 && !c.on_ground && c.airspeed > 20 { lift_off = -c.pos.z }
        if c.crashed || c.pos.y > 60 { break }
    }
    testing.expectf(t, lift_off > 150 && lift_off < 600, "lift-off after %v m", lift_off)
    testing.expect(t, !c.crashed && abs(c.pos.x) < 1)
    // a gentle landing stops on the brakes; a hard one breaks the gear
    for sink in ([]f32{1.5, 7}) {
        l := engine.fly_craft_flying(af, {0, 3, 0}, 0, 35)
        l.vel.y = -sink
        stopped := false
        for _ in 0 ..< 60 * 60 {
            engine.fly_step(&l, {pitch = 0.2, brake = l.on_ground ? 1 : 0}, DT)
            if l.crashed { break }
            if l.on_ground && l.airspeed < 0.5 { stopped = true; break }
        }
        if sink < 2 {
            testing.expect(t, stopped && !l.crashed)
        } else {
            testing.expect(t, l.crashed)
            testing.expect_value(t, l.crash_reason, "hard landing")
        }
    }
    // a dive into the ground
    d := engine.fly_craft_flying(af, {0, 60, 0}, 0, 50)
    for _ in 0 ..< 60 * 20 { engine.fly_step(&d, {pitch = -1, throttle = 1}, DT); if d.crashed { break } }
    testing.expect(t, d.crashed)
    // taxi: the rudder steers the nose wheel
    s := engine.fly_craft_make(af, {0, 0, 0}, 0)
    for _ in 0 ..< 60 * 6 { engine.fly_step(&s, {throttle = 0.5}, DT) }
    h0 := engine.fly_heading(&s)
    for _ in 0 ..< 60 * 2 { engine.fly_step(&s, {throttle = 0.3, yaw = 1}, DT) }
    testing.expectf(t, engine.fly_heading(&s) - h0 > deg(20), "taxi turn %v", math.to_degrees(engine.fly_heading(&s) - h0))
    testing.expect(t, s.on_ground && !s.crashed)
}

// Space: without assist the craft keeps its momentum and its spin's angular
// momentum; with assist zero stick stops both; full stick reaches the
// assist speed and turn rate.
@(test)
test_fly_space_6dof :: proc(t: ^testing.T) {
    af := engine.fly_airframe_trainer()
    c := engine.fly_craft_make(af, {0, 0, 0}, 0)
    engine.fly_set_mode(&c, .Space)
    c.omega = {0.5, 0.3, -0.8}
    c.vel = {10, -3, 4}
    v0 := c.vel
    L0 := linalg.length(engine.r3d_quat_rotate(c.rot, c.omega * af.inertia))
    for _ in 0 ..< 60 * 10 { engine.fly_step(&c, {}, DT) }
    testing.expect(t, linalg.length(c.vel - v0) < 1e-3)
    L1 := linalg.length(engine.r3d_quat_rotate(c.rot, c.omega * af.inertia))
    testing.expectf(t, abs(L1 - L0) < 0.01 * L0, "angular momentum %v -> %v", L0, L1)
    // flight assist: stopped within the time the thrusters need (plus the controller's tail)
    c.space_assist = true
    need := f32(0)
    for k in 0 ..< 3 { need = max(need, abs(c.omega[k]) * af.inertia[k] / af.torque_axes[k]) }
    stopped := f32(-1)
    for i in 0 ..< 60 * 10 {
        engine.fly_step(&c, {}, DT)
        if stopped < 0 && linalg.length(c.omega) < 0.01 && linalg.length(c.vel) < 0.05 { stopped = f32(i + 1) * DT }
    }
    testing.expectf(t, stopped > 0 && stopped < need + 1.5, "stopped after %v (thrusters need %v)", stopped, need)
    // full forward stick: the assist speed along the nose; full yaw: the assist rate
    for _ in 0 ..< 60 * 15 { engine.fly_step(&c, {move = {0, 0, 1}}, DT) }
    testing.expectf(t, abs(linalg.length(c.vel) - af.assist_speed) < 1, "speed %v", linalg.length(c.vel))
    testing.expect(t, linalg.dot(linalg.normalize(c.vel), engine.fly_forward(&c)) > 0.999)
    for _ in 0 ..< 60 * 3 { engine.fly_step(&c, {move = {0, 0, 1}, turn = {0, 1, 0}}, DT) }
    testing.expectf(t, abs(-c.omega.y - af.assist_rate.y) < 0.02, "yaw rate %v", -c.omega.y)
    // without assist the same stick keeps accelerating
    c.space_assist = false
    c.omega = {}
    v1 := c.vel
    for _ in 0 ..< 60 { engine.fly_step(&c, {move = {0, 0, 1}}, DT) }
    dv := c.vel - v1
    testing.expectf(t, abs(linalg.length(dv) - af.thrust_axes.z / af.mass) < 0.01, "thrust 1 s: %v", linalg.length(dv))
    testing.expect(t, linalg.dot(linalg.normalize(dv), engine.fly_forward(&c)) > 0.9999)
}

// The floating origin keeps metre-level motion exact 10,000 km out, where a
// plain f32 position cannot move at all.
@(test)
test_fly_floating_origin :: proc(t: ^testing.T) {
    af := engine.fly_airframe_trainer()
    FAR :: f64(1e7)
    o := engine.Fly_Origin{offset = {FAR, 0, 0}}
    c := engine.fly_craft_make(af, {}, 0)
    engine.fly_set_mode(&c, .Space)
    c.pos = {}
    c.vel = {0.5, 0, 0}
    raw := c
    raw.pos = {f32(FAR), 0, 0}
    for _ in 0 ..< 600 {
        engine.fly_step(&c, {}, DT)
        engine.fly_step(&raw, {}, DT)
        engine.fly_origin_follow(&o, &c)
    }
    w := engine.fly_origin_to_world(&o, c.pos)
    testing.expectf(t, abs(w.x - FAR - 5) < 1e-3, "moved %v", w.x - FAR)
    testing.expect(t, f64(raw.pos.x) - FAR < 1) // the raw f32 position is stuck
    // a rebase past the threshold: the local position comes back near zero, the world one is kept
    c.pos = {2500.25, 10, -3}
    before := engine.fly_origin_to_world(&o, c.pos)
    shift, moved := engine.fly_origin_follow(&o, &c)
    testing.expect(t, moved && shift.x == 2500 && o.rebases == 1)
    after := engine.fly_origin_to_world(&o, c.pos)
    testing.expect(t, linalg.length(after - before) < 1e-6)
    testing.expect(t, linalg.length(engine.fly_origin_to_local(&o, before) - c.pos) < 1e-4)
}

// Two runs with the same inputs give the same craft; the camera's roll
// leaves roll 0 as it was and turns the basis about the view direction.
@(test)
test_fly_determinism_and_camera :: proc(t: ^testing.T) {
    run :: proc() -> u64 {
        c := engine.fly_craft_make(engine.fly_airframe_trainer(), {0, 0, 0}, 0.4)
        c.assist = engine.fly_assist_arcade()
        for i in 0 ..< 60 * 40 {
            ctl := engine.Fly_Controls{throttle = 1, pitch = c.airspeed > 32 ? 0.4 : 0, roll = math.sin(f32(i) * 0.01)}
            engine.fly_step(&c, ctl, DT)
        }
        return engine.fly_hash(&c)
    }
    testing.expect_value(t, run(), run())
    cam := engine.R3D_Camera{yaw = 0.3, pitch = -0.2}
    r0, u0, f0 := engine.r3d_camera_basis(&cam)
    testing.expect(t, engine.r3d_camera_view(&cam) == engine.r3d_camera_view(&engine.R3D_Camera{yaw = 0.3, pitch = -0.2}))
    cam.roll = math.PI / 2
    r1, u1, f1 := engine.r3d_camera_basis(&cam)
    testing.expect(t, linalg.length(f1 - f0) < 1e-6)
    testing.expect(t, linalg.length(u1 - r0) < 1e-5)  // rolled right: up leans to the old right
    testing.expect(t, linalg.length(r1 + u0) < 1e-5)  // and the right side points down
    // the cockpit camera matches the craft's attitude
    c := engine.fly_craft_flying(engine.fly_airframe_trainer(), {0, 300, 0}, 0.5, 50)
    c.rot = engine.r3d_quat_mul(c.rot, engine.r3d_quat_axis_angle({0, 0, -1}, 0.6)) // bank right 0.6
    cc: engine.R3D_Camera
    engine.fly_cockpit_camera(&c, {}, &cc)
    _, up, fwd := engine.r3d_camera_basis(&cc)
    testing.expect(t, linalg.length(fwd - engine.fly_forward(&c)) < 1e-4)
    testing.expect(t, linalg.length(up - engine.fly_up(&c)) < 1e-4)
    testing.expect(t, abs(engine.fly_bank(&c) - 0.6) < 1e-3)
}

// fly_space_steer flies a craft from 600 m off a station, side on, into the
// docking slot: the dock check reports it docked only once it is inside,
// aligned and slow; a fast pass through the slot is not docked.
@(test)
test_fly_space_dock :: proc(t: ^testing.T) {
    af := engine.fly_airframe_trainer()
    c := engine.fly_craft_make(af, {}, 0)
    engine.fly_set_mode(&c, .Space)
    c.space_assist = true
    port := engine.Fly_Dock_Port{pos = {200, 40, -300}, normal = linalg.normalize([3]f32{1, 0, 1}), up = {0, 1, 0}, half = {14, 8, 20}}
    c.pos = port.pos + {-600, 30, 100}
    st := engine.fly_dock_check(&c, port)
    testing.expect(t, !st.inside && !st.docked)
    mouth := port.pos + port.normal * port.half.z
    docked := -1
    for i in 0 ..< 60 * 120 {
        st = engine.fly_dock_check(&c, port)
        if st.docked { docked = i; break }
        // out to a point 150 m in front of the mouth, then in along the axis
        approach := mouth + port.normal * 150
        to := approach - c.pos
        want: [3]f32
        if st.lateral > 10 || st.along < 0 && st.lateral > 6 {
            want = linalg.normalize0(to) * min(linalg.length(to) * 0.4, 100)
        } else {
            off := c.pos - port.pos
            off -= port.normal * linalg.dot(off, port.normal) // off the axis
            want = -port.normal * clamp(st.along * 0.08 + 3, 3, 12) - off * 0.5
        }
        dir := st.lateral > 10 && linalg.length(to) > 60 ? to : -port.normal
        engine.fly_step(&c, engine.fly_space_steer(&c, dir, want, port.up), DT)
    }
    testing.expectf(t, docked > 0, "docked (along %v lateral %v angle %v speed %v)", st.along, st.lateral, st.angle, st.speed)
    testing.expect(t, st.inside && st.aligned && st.slow)
    // the same spot, too fast: not docked
    c.vel = -port.normal * 20
    st = engine.fly_dock_check(&c, port)
    testing.expect(t, st.inside && !st.slow && !st.docked)
    // nose the wrong way: not aligned
    c.vel = {}
    c.rot = engine.r3d_quat_axis_angle({0, 1, 0}, math.PI) * c.rot
    st = engine.fly_dock_check(&c, port)
    testing.expect(t, !st.aligned && !st.docked)
}
