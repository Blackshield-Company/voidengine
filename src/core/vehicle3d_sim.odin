package voidengine

// ============================================================================
// vehicle3d_sim: the simulation model of R3D_Vehicle (model = .Sim). The
// suspension rays, loads and chassis pitch / roll of vehicle3d.odin stay; the
// planar part becomes four wheels with their own spin and tyre forces, an
// engine with a torque curve and a rev limiter, a clutch, a gearbox (auto or
// manual, with shift times), a differential (open, locked, limited slip) on
// RWD, FWD or AWD, engine braking, aerodynamic downforce and drag. The arcade
// model (r3d_vehicle_default) is unchanged and stays the default.
//
//   car := ve.r3d_vehicle_sim_default({0, 1, 0})        // a 1300 kg RWD coupe
//   car.throttle, car.brake, car.steer = 1, 0, 0
//   car.sim.shift_up = true                             // manual: one step
//   ve.r3d_vehicle_step(&car, &world, 1.0 / 120)
//   car.sim.rpm, car.sim.gear, car.sim.slip_ratio[2]    // telemetry
//
// The tyre curve (our own shape): with u = slip / peak slip,
//     f(u) = u (2 - u)                                  for u <= 1
//     f(u) = s + (1 - s) exp(-k (u - 1)^2)              for u > 1
// a parabola that rises with slope 2 to the peak 1 at u = 1 and leaves it
// flat, then a bell that sinks to the sliding share s (slide_x / slide_y) at
// a rate k (falloff). The longitudinal slip is the slip ratio
// (wheel speed - ground speed) / ground speed, the lateral one tan(slip
// angle) over tan(peak angle). Combined slip: the two normalised slips form a
// vector of length rho; the tyre gives f(rho) of its grip along that vector,
// split by the vector's direction, so (Fx / mu_x Fz)^2 + (Fy / mu_y Fz)^2 =
// f(rho)^2 <= 1: a friction ellipse, never more grip than the peak.
// Load sensitivity: mu falls by load_sens per unit of load over the nominal
// load (a heavily loaded tyre grips less per newton). Surface grip: an
// optional callback gives a multiplier at each wheel's contact.
//
// Wheel spin is integrated with implicit damping (the tyre's slope at zero
// slip as a stiffness), in eight substeps per step: stable at walking pace
// and at 250 km/h. Deterministic for the same inputs.
// ============================================================================

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"

R3D_Vehicle_Model :: enum u8 { Arcade, Sim }
R3D_Drive :: enum u8 { RWD, FWD, AWD }
R3D_Diff :: enum u8 { Open, Locked, Limited_Slip }
R3D_Gear_Mode :: enum u8 { Auto, Manual }

R3D_VEH_MAX_CURVE :: 12
R3D_VEH_MAX_GEARS :: 8
R3D_VEH_SUBSTEPS :: 8

R3D_Engine :: struct {
    curve:        [R3D_VEH_MAX_CURVE][2]f32, // (rpm, N m) at full throttle, rpm rising
    curve_n:      int,
    idle_rpm:     f32,
    redline_rpm:  f32,
    limiter_rpm:  f32, // fuel cut at and above
    brake_torque: f32, // engine braking at the redline, N m (falls with rpm)
    inertia:      f32, // kg m^2: how fast it revs out of gear
}

R3D_Gearbox :: struct {
    ratios:        [R3D_VEH_MAX_GEARS]f32,
    count:         int,
    reverse:       f32, // a positive ratio; reverse turns the wheels backwards
    final_drive:   f32,
    efficiency:    f32,
    shift_time:    f32, // s without drive while a shift happens
    mode:          R3D_Gear_Mode,
    up_rpm:        f32, // auto: shift up at
    down_rpm:      f32, // auto: shift down below
    clutch_torque: f32, // N m the clutch carries
    launch_rpm:    f32, // the clutch slips to hold the engine here at a start
}

R3D_Tyre :: struct {
    mu_x, mu_y:     f32, // peak friction along / across
    peak_slip:      f32, // slip ratio of the peak
    peak_angle:     f32, // slip angle of the peak (rad)
    slide_x, slide_y: f32, // share of the peak left far past it
    falloff:        f32, // how fast the curve sinks past the peak
    load_sens:      f32, // mu lost per unit of load over nominal_load
    nominal_load:   f32, // N
    radius:         f32,
    inertia:        f32, // kg m^2 per wheel
    rolling:        f32, // rolling resistance coefficient
}

R3D_Vehicle_Sim :: struct {
    engine:  R3D_Engine,
    gearbox: R3D_Gearbox,
    tyre:    R3D_Tyre,
    drive:   R3D_Drive,
    diff:    R3D_Diff,
    awd_front:       f32, // AWD: torque share to the front axle
    lsd_preload:     f32, // N m the limited slip moves at no drive torque
    lsd_ratio:       f32, // share of the axle torque it may move on top
    downforce:       f32, // N per (m/s)^2
    downforce_front: f32, // share on the front axle
    brake_front:     f32, // brake balance (share of brake_force at the front)
    traction_control: f32, // driven-wheel slip ratio the throttle is cut above (0 = off)
    mass_height:     f32, // centre of mass above the ground, m (load transfer)
    roll_front:      f32, // share of the sideways load transfer the front axle takes (anti-roll bars: > 0.5 = understeer)
    rear_grip:       f32, // the rear tyres' grip over the front's (wider rear tyres: > 1 = understeer at the limit)
    grip:      proc(user: rawptr, p: [3]f32) -> f32, // surface grip at a contact (nil = 1)
    grip_user: rawptr,
    // state
    gear:       int,  // -1 reverse, 0 neutral, 1 .. count
    next_gear:  int,
    shift_t:    f32,  // > 0 while shifting
    rpm:        f32,
    clutch:     f32,  // 1 engaged, < 1 slipping
    limiter:    bool, // on the limiter this step
    omega:      [4]f32, // wheel spin rad/s (FL, FR, RL, RR)
    slip_ratio: [4]f32,
    slip_angle: [4]f32,
    fx, fy:     [4]f32, // tyre forces in each wheel's frame, N
    load:       [4]f32,
    surface:    [4]f32,
    engine_torque, drive_torque: f32,
    tc_scale:   f32,  // throttle share traction control lets through (1 = none cut)
    accel:      [2]f32, // body-frame acceleration of the last step (forward, left), m/s^2: load transfer
    shifts:     int,
    // inputs (set before a step)
    shift_up, shift_down: bool, // manual: one press each
    handbrake:  f32,
}

// ---------------------------------------------------------------------------
// The pieces (pure functions, tested on their own)
// ---------------------------------------------------------------------------

// Full-throttle torque at rpm (linear between the curve points, 0 outside).
r3d_engine_torque :: proc(e: ^R3D_Engine, rpm: f32) -> f32 {
    n := e.curve_n
    if n == 0 || rpm < 0 { return 0 }
    if rpm <= e.curve[0][0] { return e.curve[0][1] * rpm / max(e.curve[0][0], 1) }
    for i in 1 ..< n {
        if rpm <= e.curve[i][0] {
            a, b := e.curve[i - 1], e.curve[i]
            t := (rpm - a[0]) / max(b[0] - a[0], 1e-3)
            return a[1] + (b[1] - a[1]) * t
        }
    }
    return 0
}

// The normalised tyre curve f(u) of a normalised slip u >= 0 (see the top).
r3d_tyre_curve :: proc(u, slide, falloff: f32) -> f32 {
    if u <= 1 { return u * (2 - u) }
    d := u - 1
    return slide + (1 - slide) * math.exp(-falloff * d * d)
}

// Tyre forces (along, across the wheel) for a slip ratio and a slip angle
// at a load, on a surface; the lateral force opposes the slip angle.
r3d_tyre_force :: proc(t: ^R3D_Tyre, slip_ratio, slip_angle, load, grip: f32) -> (fx, fy: f32) {
    if load <= 0 { return 0, 0 }
    sens := clamp(1 - t.load_sens * (load / max(t.nominal_load, 1) - 1), 0.5, 1.2)
    sx := slip_ratio / max(t.peak_slip, 1e-4)
    sy := math.tan(clamp(slip_angle, -1.5, 1.5)) / max(math.tan(t.peak_angle), 1e-4)
    rho := math.sqrt(sx * sx + sy * sy)
    if rho < 1e-6 { return 0, 0 }
    // the sliding share blends between the two directions
    wx, wy := abs(sx) / rho, abs(sy) / rho
    slide := t.slide_x * wx * wx + t.slide_y * wy * wy
    f := r3d_tyre_curve(rho, slide, t.falloff)
    fx = f * sx / rho * t.mu_x * load * grip * sens
    fy = -f * sy / rho * t.mu_y * load * grip * sens
    return
}

// Gear ratio including the final drive (0 in neutral, negative in reverse).
r3d_gear_ratio :: proc(g: ^R3D_Gearbox, gear: int) -> f32 {
    switch {
    case gear == -1: return -g.reverse * g.final_drive
    case gear >= 1 && gear <= g.count: return g.ratios[gear - 1] * g.final_drive
    }
    return 0
}

// Road speed (m/s) at an engine rpm in a gear, and the rpm at a road speed.
r3d_gear_speed :: proc(v: ^R3D_Vehicle, gear: int, rpm: f32) -> f32 {
    r := r3d_gear_ratio(&v.sim.gearbox, gear)
    if r == 0 { return 0 }
    return rpm * math.TAU / 60 / abs(r) * v.sim.tyre.radius
}

r3d_gear_rpm :: proc(v: ^R3D_Vehicle, gear: int, speed: f32) -> f32 {
    return abs(speed) / v.sim.tyre.radius * abs(r3d_gear_ratio(&v.sim.gearbox, gear)) * 60 / math.TAU
}

// Split an axle's drive torque between its left and right wheel. Open: half
// each. Limited slip: half each, plus a transfer from the faster wheel to the
// slower one up to preload + ratio * |torque|. Locked: half each here; the
// step then gives both wheels one speed.
r3d_diff_split :: proc(diff: R3D_Diff, torque, omega_l, omega_r, preload, ratio: f32) -> (tl, tr: f32) {
    tl, tr = torque * 0.5, torque * 0.5
    if diff == .Limited_Slip {
        cap := preload + ratio * abs(torque)
        bias := clamp((omega_l - omega_r) * 40, -cap, cap) // faster left wheel: torque moves right
        tl -= bias * 0.5
        tr += bias * 0.5
    }
    return
}

// ---------------------------------------------------------------------------
// Presets
// ---------------------------------------------------------------------------

// A 1300 kg rear-drive coupe: 300 N m peak, six speeds, limited slip, road tyres.
r3d_vehicle_sim_default :: proc(pos: [3]f32, yaw: f32 = 0) -> R3D_Vehicle {
    v := r3d_vehicle_default(pos, yaw)
    v.model = .Sim
    v.mass, v.yaw_inertia = 1300, 1900
    v.cg_front, v.cg_rear, v.half_track, v.cg_height = 1.25, 1.35, 0.78, 0.6
    v.drag, v.rolling = 0.38, 0
    v.brake_force = 11000
    v.max_steer = 0.5
    S := &v.sim
    S.engine = R3D_Engine{idle_rpm = 900, redline_rpm = 7000, limiter_rpm = 7200, brake_torque = 70, inertia = 0.25}
    curve := [?][2]f32{{1000, 190}, {2000, 240}, {3000, 280}, {4000, 300}, {5000, 300}, {6000, 285}, {7000, 255}, {7600, 220}}
    for c, i in curve { S.engine.curve[i] = c }
    S.engine.curve_n = len(curve)
    S.gearbox = R3D_Gearbox{reverse = 3.2, final_drive = 3.7, efficiency = 0.88, shift_time = 0.25, mode = .Auto,
                            up_rpm = 6800, down_rpm = 3000, clutch_torque = 420, launch_rpm = 2800}
    ratios := [?]f32{3.4, 2.2, 1.6, 1.25, 1.0, 0.82}
    for r, i in ratios { S.gearbox.ratios[i] = r }
    S.gearbox.count = len(ratios)
    S.tyre = R3D_Tyre{mu_x = 1.15, mu_y = 1.05, peak_slip = 0.1, peak_angle = 0.14, slide_x = 0.75, slide_y = 0.8,
                      falloff = 0.5, load_sens = 0.08, nominal_load = 3200, radius = 0.32, inertia = 1.1, rolling = 0.012}
    S.drive, S.diff = .RWD, .Limited_Slip
    S.awd_front, S.lsd_preload, S.lsd_ratio = 0.4, 60, 0.3
    S.downforce, S.downforce_front = 0.6, 0.45
    S.brake_front = 0.7
    S.traction_control = 0.12
    S.mass_height, S.roll_front = 0.45, 0.7
    S.rear_grip = 1.1
    S.tc_scale = 1
    S.gear, S.next_gear, S.rpm, S.clutch = 1, 1, S.engine.idle_rpm, 1
    S.surface = {1, 1, 1, 1}
    return v
}

// ---------------------------------------------------------------------------
// The step
// ---------------------------------------------------------------------------

@(private = "file")
driven :: proc(S: ^R3D_Vehicle_Sim, i: int) -> bool {
    switch S.drive {
    case .RWD: return i >= 2
    case .FWD: return i < 2
    case .AWD: return true
    }
    return false
}

@(private = "file")
start_shift :: proc(S: ^R3D_Vehicle_Sim, to: int) {
    if to == S.gear || S.shift_t > 0 { return }
    S.next_gear = max(min(to, S.gearbox.count), -1)
    S.shift_t = max(S.gearbox.shift_time, 1e-4)
    S.shifts += 1
}

// Gear selection once per step: manual presses, the auto box, reverse.
@(private = "file")
gearbox_update :: proc(v: ^R3D_Vehicle, dt: f32) {
    S := &v.sim
    G := &S.gearbox
    if S.shift_t > 0 {
        S.shift_t -= dt
        if S.shift_t <= 0 { S.shift_t = 0; S.gear = S.next_gear }
    }
    if G.mode == .Manual {
        if S.shift_up { start_shift(S, S.gear + 1) }
        if S.shift_down { start_shift(S, S.gear - 1) }
        // stopped: the throttle's sign picks reverse or first (as a driver would, not a press each)
        if S.shift_t == 0 && abs(v.vx) < 0.5 {
            if v.throttle < -0.05 && S.gear >= 0 { start_shift(S, -1) }
            if v.throttle > 0.05 && S.gear == -1 { start_shift(S, 1) }
        }
    } else if S.shift_t == 0 {
        road := r3d_gear_rpm(v, S.gear, v.vx) // the decisions follow road speed, not wheel spin
        switch {
        case v.throttle < 0 && v.vx < 0.5 && S.gear != -1: start_shift(S, -1) // reverse asked, stopped
        case S.gear == -1 && v.throttle > 0: start_shift(S, 1)
        case S.gear == 0 && v.throttle > 0: start_shift(S, 1)
        case S.gear >= 1 && S.gear < G.count && road > G.up_rpm && v.throttle > 0: start_shift(S, S.gear + 1)
        case S.gear > 1 && road < G.down_rpm && r3d_gear_rpm(v, S.gear - 1, v.vx) < G.up_rpm * 0.92: start_shift(S, S.gear - 1)
        }
    }
    S.shift_up, S.shift_down = false, false
}

// Engine rpm, torque and the drive torque at the wheels from the driven
// wheels' spin (call each substep).
@(private = "file")
drivetrain_torque :: proc(v: ^R3D_Vehicle, h: f32) -> f32 {
    S := &v.sim
    E, G := &S.engine, &S.gearbox
    throttle := abs(v.throttle)
    if S.gear == -1 && v.throttle > 0 { throttle = 0 }
    if S.gear >= 1 && v.throttle < 0 { throttle = 0 }
    // traction control: cut the throttle while a driven wheel spins past the target slip
    want := f32(1)
    if S.traction_control > 0 {
        spin: f32
        for i in 0 ..< 4 { if driven(S, i) { spin = max(spin, abs(S.slip_ratio[i])) } }
        want = clamp(1 - (spin - S.traction_control) / S.traction_control, 0.05, 1)
    }
    S.tc_scale += (want - S.tc_scale) * min(h * 15, 1)
    throttle *= S.tc_scale
    ratio := S.shift_t > 0 ? 0 : r3d_gear_ratio(G, S.gear)
    S.limiter = false
    if ratio == 0 {
        // out of gear: the engine revs freely toward what the throttle asks; mid-shift it
        // falls (or rises) to the next gear's speed
        target := E.idle_rpm + throttle * (E.redline_rpm - E.idle_rpm)
        if S.shift_t > 0 && S.next_gear != 0 {
            target = max(r3d_gear_rpm(v, S.next_gear, v.vx), E.idle_rpm)
        }
        S.rpm += (target - S.rpm) * min(h * 6, 1)
        S.clutch, S.engine_torque, S.drive_torque = 0, 0, 0
        return 0
    }
    w, n := f32(0), 0
    for i in 0 ..< 4 { if driven(S, i) { w += S.omega[i]; n += 1 } }
    w /= f32(max(n, 1))
    wheel_rpm := w * ratio * 60 / math.TAU // engine rpm the wheels turn it at (negative: backwards)
    te: f32
    if wheel_rpm < G.launch_rpm && throttle > 0.02 {
        // the clutch slips: the engine is held at the launch rpm, the clutch carries what it can
        S.rpm = max(wheel_rpm, E.idle_rpm + (G.launch_rpm - E.idle_rpm) * throttle)
        te = min(throttle * r3d_engine_torque(E, S.rpm), G.clutch_torque)
        S.clutch = clamp(wheel_rpm / max(S.rpm, 1), 0, 1)
    } else if wheel_rpm < E.idle_rpm {
        S.rpm, S.clutch = E.idle_rpm, 0 // rolling slower than idle with no throttle: declutched
        te = 0
    } else {
        S.rpm, S.clutch = wheel_rpm, 1
        // the limiter cuts the fuel over the last 100 rpm below limiter_rpm (no bouncing past it)
        cut := clamp((E.limiter_rpm - S.rpm) / 100, 0, 1)
        S.limiter = cut < 1
        te = throttle * cut * r3d_engine_torque(E, S.rpm) - (1 - throttle * cut) * E.brake_torque * S.rpm / max(E.redline_rpm, 1)
    }
    S.engine_torque = te
    S.drive_torque = te * ratio * G.efficiency
    return S.drive_torque
}

// The planar model of the sim: wheels, tyres, drivetrain, body (vehicle3d.odin
// calls it with the suspension loads).
vehicle_sim_planar :: proc(v: ^R3D_Vehicle, load_in: [4]f32, wheel_pos: [4][3]f32, dt: f32, gravity: f32) {
    S := &v.sim
    T := &S.tyre
    gearbox_update(v, dt)
    offs := [4][2]f32{{v.cg_front, v.half_track}, {v.cg_front, -v.half_track}, {-v.cg_rear, v.half_track}, {-v.cg_rear, -v.half_track}}
    // aerodynamic downforce on the tyres (and on the chassis)
    down := S.downforce * v.vx * v.vx
    load := load_in
    grounded := v.grounded > 0
    for i in 0 ..< 4 {
        if load[i] <= 0 { continue }
        share := i < 2 ? S.downforce_front * 0.5 : (1 - S.downforce_front) * 0.5
        load[i] += down * share
    }
    v.vz -= down / v.mass * dt * (grounded ? 1 : 0)
    for i in 0 ..< 4 {
        S.surface[i] = 1
        if S.grip != nil && load[i] > 0 { S.surface[i] = S.grip(S.grip_user, wheel_pos[i]) }
    }
    axle_grip := [4]f32{1, 1, S.rear_grip, S.rear_grip}
    // load transfer: the suspension rays give the static share; acceleration moves load to the
    // rear axle and braking to the front, cornering to the outer side (cg_height over wheelbase / track)
    if grounded {
        L := v.cg_front + v.cg_rear
        dx := v.mass * S.accel[0] * S.mass_height / L * 0.5
        dy := v.mass * S.accel[1] * S.mass_height / (2 * v.half_track)
        df, dr := dy * S.roll_front, dy * (1 - S.roll_front)
        transfer := [4]f32{-dx - df, -dx + df, dx - dr, dx + dr}
        for i in 0 ..< 4 { if load[i] > 0 { load[i] = max(load[i] + transfer[i], 0) } }
    }
    S.load = load
    vx0, vy0 := v.vx, v.vy
    delta := clamp(v.steer, -1, 1) * v.max_steer
    h := dt / R3D_VEH_SUBSTEPS
    R := T.radius
    for _ in 0 ..< R3D_VEH_SUBSTEPS {
        drive := drivetrain_torque(v, h)
        // drive torque per wheel through the differentials
        wt: [4]f32
        switch S.drive {
        case .RWD: wt[2], wt[3] = r3d_diff_split(S.diff, drive, S.omega[2], S.omega[3], S.lsd_preload, S.lsd_ratio)
        case .FWD: wt[0], wt[1] = r3d_diff_split(S.diff, drive, S.omega[0], S.omega[1], S.lsd_preload, S.lsd_ratio)
        case .AWD:
            wt[0], wt[1] = r3d_diff_split(S.diff, drive * S.awd_front, S.omega[0], S.omega[1], S.lsd_preload, S.lsd_ratio)
            wt[2], wt[3] = r3d_diff_split(S.diff, drive * (1 - S.awd_front), S.omega[2], S.omega[3], S.lsd_preload, S.lsd_ratio)
        }
        sum_x, sum_y, mz: f32
        for i in 0 ..< 4 {
            o := offs[i]
            d := i < 2 ? delta : 0
            cl, sl := math.cos(d), math.sin(d)
            vlc := v.vx - v.yaw_rate * o.y // contact velocity in the car frame (yaw rate positive = left turn)
            vtc := v.vy + v.yaw_rate * o.x
            vl := vlc * cl + vtc * sl // in the wheel frame
            vt := -vlc * sl + vtc * cl
            vd := max(abs(vl), 1)
            // brakes (and the handbrake on the rear), never turning a wheel backwards
            tb := v.brake * v.brake_force * 0.5 * R * (i < 2 ? S.brake_front : 1 - S.brake_front)
            if i >= 2 { tb += S.handbrake * v.brake_force * 0.6 * R }
            fz := grounded ? load[i] : 0
            s := (S.omega[i] * R - vl) / vd
            fx, _ := r3d_tyre_force(T, s, math.atan2(vt, vd), fz, S.surface[i] * axle_grip[i]) // combined slip
            stiff := 2 * T.mu_x * fz * S.surface[i] * axle_grip[i] / max(T.peak_slip, 1e-4) * R * R / (T.inertia * vd)
            w := S.omega[i] + h * (wt[i] - fx * R) / T.inertia / (1 + h * stiff)
            stop := h * tb / T.inertia
            if abs(w) <= stop { w = 0 } else { w -= math.sign(w) * stop }
            S.omega[i] = w
        }
        if S.diff == .Locked { // one speed for both wheels of a driven axle
            if driven(S, 0) { m := (S.omega[0] + S.omega[1]) * 0.5; S.omega[0], S.omega[1] = m, m }
            if driven(S, 2) { m := (S.omega[2] + S.omega[3]) * 0.5; S.omega[2], S.omega[3] = m, m }
        }
        for i in 0 ..< 4 {
            o := offs[i]
            d := i < 2 ? delta : 0
            cl, sl := math.cos(d), math.sin(d)
            vlc := v.vx - v.yaw_rate * o.y
            vtc := v.vy + v.yaw_rate * o.x
            vl := vlc * cl + vtc * sl
            vt := -vlc * sl + vtc * cl
            vd := max(abs(vl), 1)
            s := (S.omega[i] * R - vl) / vd
            a := math.atan2(vt, vd)
            fz := grounded ? load[i] : 0
            fx, fy := r3d_tyre_force(T, s, a, fz, S.surface[i] * axle_grip[i])
            S.slip_ratio[i], S.slip_angle[i], S.fx[i], S.fy[i] = s, a, fx, fy
            cx := fx * cl - fy * sl // back to the car frame
            cy := fx * sl + fy * cl
            sum_x += cx
            sum_y += cy
            mz += o.x * cy - o.y * cx
        }
        // drag and rolling resistance
        sum_x -= v.drag * v.vx * abs(v.vx)
        if grounded { sum_x -= T.rolling * v.mass * gravity * clamp(v.vx, -1, 1) }
        ax := sum_x / v.mass + v.vy * v.yaw_rate
        ay := sum_y / v.mass - v.vx * v.yaw_rate
        v.vx += ax * h
        v.vy += ay * h
        v.yaw_rate += mz / v.yaw_inertia * h
        v.yaw += v.yaw_rate * h
        fwd, left := r3d_vehicle_forward(v), r3d_vehicle_left(v)
        v.pos += (fwd * v.vx + left * v.vy) * h
    }
    // the acceleration felt by the body (for the next step's load transfer), smoothed a little
    ax := (v.vx - vx0) / dt - v.vy * v.yaw_rate
    ay := (v.vy - vy0) / dt + v.vx * v.yaw_rate
    S.accel += ([2]f32{ax, ay} - S.accel) * min(dt * 20, 1)
    v.pos.y += v.vz * dt
}

// The time from rest to 100 km/h the engine, gears and tyres allow: full
// throttle, the auto box's shift points and shift time, the driven axle's
// static load (plus the load transfer of the acceleration) times mu_x, drag,
// downforce and rolling resistance, the wheels' inertia. A 1D estimate the
// full step is checked against.
r3d_vehicle_predict_0_100 :: proc(v: ^R3D_Vehicle, gravity: f32 = 9.8) -> f32 {
    S := v.sim
    G := &S.gearbox
    E := &S.engine
    T := &S.tyre
    dt := f32(1) / 1000
    spd, t, acc: f32
    gear := 1
    shift_t: f32
    L := v.cg_front + v.cg_rear
    for spd < 100 / 3.6 && t < 60 {
        f: f32
        if shift_t > 0 {
            shift_t -= dt
            if shift_t <= 0 { gear += 1 }
        } else {
            ratio := r3d_gear_ratio(G, gear)
            rpm := spd / T.radius * ratio * 60 / math.TAU
            if rpm > G.up_rpm && gear < G.count { shift_t = G.shift_time } else {
                te := min(r3d_engine_torque(E, max(rpm, G.launch_rpm)), G.clutch_torque)
                if rpm >= E.limiter_rpm { te = 0 }
                f = te * ratio * G.efficiency / T.radius
            }
        }
        // traction of the driven axle
        weight := v.mass * gravity + S.downforce * spd * spd
        front := weight * v.cg_rear / L - v.mass * acc * S.mass_height / L
        rear := weight - front
        grip_of :: proc(T: ^R3D_Tyre, axle, mul: f32) -> f32 {
            sens := clamp(1 - T.load_sens * (axle * 0.5 / max(T.nominal_load, 1) - 1), 0.5, 1.2)
            return T.mu_x * sens * axle * mul
        }
        traction: f32
        switch S.drive {
        case .RWD: traction = grip_of(T, rear, S.rear_grip)
        case .FWD: traction = grip_of(T, front, 1)
        case .AWD: traction = min(grip_of(T, front, 1) / max(S.awd_front, 1e-3), grip_of(T, rear, S.rear_grip) / max(1 - S.awd_front, 1e-3))
        }
        f = min(f, traction)
        f -= v.drag * spd * spd + T.rolling * v.mass * gravity
        acc = f / (v.mass + 4 * T.inertia / (T.radius * T.radius))
        spd += acc * dt
        t += dt
    }
    return t
}

// ---------------------------------------------------------------------------
// Setup files (format "vehicle", version 1; docs/VEHICLES.md)
// ---------------------------------------------------------------------------

R3D_VEHICLE_MAX_ERRORS :: 32

@(private = "file")
Vp :: struct { errs: [dynamic]string }

@(private = "file")
vp_fail :: proc(p: ^Vp, format: string, args: ..any) {
    if p.errs == nil { p.errs = make([dynamic]string, context.temp_allocator) }
    if len(p.errs) < R3D_VEHICLE_MAX_ERRORS { append(&p.errs, fmt.aprintf(format, ..args, allocator = context.temp_allocator)) }
}

@(private = "file")
vp_known :: proc(p: ^Vp, where_: string, obj: json.Object, fields: []string) {
    unknown := make([dynamic]string, context.temp_allocator)
    for k in obj {
        found := false
        for f in fields { if f == k { found = true; break } }
        if !found { append(&unknown, k) }
    }
    for i in 1 ..< len(unknown) { for j := i; j > 0 && unknown[j] < unknown[j - 1]; j -= 1 { unknown[j], unknown[j - 1] = unknown[j - 1], unknown[j] } }
    for k in unknown { vp_fail(p, "%s: unknown field %q (known: %s)", where_, k, strings.join(fields, ", ", context.temp_allocator)) }
}

@(private = "file")
vp_num :: proc(p: ^Vp, where_: string, obj: json.Object, key: string, dst: ^f32, lo: f32 = 0, hi: f32 = max(f32), above := false) {
    v, has := obj[key]
    if !has { return }
    x: f32
    #partial switch n in v {
    case json.Integer: x = f32(n)
    case json.Float: x = f32(n)
    case:
        vp_fail(p, "%s.%s: expected a number", where_, key)
        return
    }
    if above && x <= lo { vp_fail(p, "%s.%s: %v must be more than %v", where_, key, x, lo); return }
    if x < lo || x > hi {
        if hi == max(f32) { vp_fail(p, "%s.%s: %v must be %v or more", where_, key, x, lo) } else { vp_fail(p, "%s.%s: %v is outside %v..%v", where_, key, x, lo, hi) }
        return
    }
    dst^ = x
}

@(private = "file")
vp_enum :: proc(p: ^Vp, where_: string, obj: json.Object, key: string, names: []string) -> int {
    v, has := obj[key]
    if !has { return -1 }
    s, ok := v.(json.String)
    if !ok { vp_fail(p, "%s.%s: expected a string", where_, key); return -1 }
    for n, i in names { if n == s { return i } }
    vp_fail(p, "%s.%s: unknown value %q (%s)", where_, key, s, strings.join(names, ", ", context.temp_allocator))
    return -1
}

@(private = "file")
vp_obj :: proc(p: ^Vp, where_: string, obj: json.Object, key: string) -> (json.Object, bool) {
    v, has := obj[key]
    if !has { return nil, false }
    o, ok := v.(json.Object)
    if !ok { vp_fail(p, "%s.%s: expected an object", where_, key); return nil, false }
    return o, true
}

// A sim vehicle from a setup file: r3d_vehicle_sim_default with the file's
// values on top (the error strings live in the temp allocator). Every error names its place (`vehicle.gearbox.ratios[2]: 0
// must be more than 0`); a file with any error gives the default and the errors.
r3d_vehicle_setup_parse :: proc(text: string, pos: [3]f32 = {}, yaw: f32 = 0) -> (v: R3D_Vehicle, errs: []string) {
    v = r3d_vehicle_sim_default(pos, yaw)
    p: Vp
    root, err := json.parse_string(text, allocator = context.temp_allocator)
    if err != nil { vp_fail(&p, "vehicle: not JSON (%v)", err); return v, p.errs[:] }
    obj, ok := root.(json.Object)
    if !ok { vp_fail(&p, "vehicle: expected an object"); return v, p.errs[:] }
    W :: "vehicle"
    vp_known(&p, W, obj, {"format", "version", "name", "mass", "yaw_inertia", "cg_front", "cg_rear", "half_track", "cg_height", "max_steer",
        "spring", "damper", "rest_len", "max_len", "drag", "downforce", "downforce_front", "brake_force", "brake_front",
        "drive", "diff", "awd_front", "lsd_preload", "lsd_ratio", "traction_control", "mass_height", "roll_front", "rear_grip", "engine", "gearbox", "tyre"})
    fmt_name, _ := obj["format"].(json.String)
    if fmt_name != "vehicle" { vp_fail(&p, "vehicle.format: must be \"vehicle\"") }
    if ver, has := obj["version"]; has {
        n: f64 = -1
        #partial switch x in ver {
        case json.Integer: n = f64(x)
        case json.Float: n = f64(x)
        }
        if n != 1 { vp_fail(&p, "vehicle.version: only version 1 is known") }
    }
    vp_num(&p, W, obj, "mass", &v.mass, 1, above = true)
    vp_num(&p, W, obj, "yaw_inertia", &v.yaw_inertia, 1, above = true)
    vp_num(&p, W, obj, "cg_front", &v.cg_front, 0, above = true)
    vp_num(&p, W, obj, "cg_rear", &v.cg_rear, 0, above = true)
    vp_num(&p, W, obj, "half_track", &v.half_track, 0, above = true)
    vp_num(&p, W, obj, "cg_height", &v.cg_height, 0)
    vp_num(&p, W, obj, "max_steer", &v.max_steer, 0, 1.2)
    vp_num(&p, W, obj, "spring", &v.spring, 0, above = true)
    vp_num(&p, W, obj, "damper", &v.damper, 0)
    vp_num(&p, W, obj, "rest_len", &v.rest_len, 0, above = true)
    vp_num(&p, W, obj, "max_len", &v.max_len, 0, above = true)
    vp_num(&p, W, obj, "drag", &v.drag, 0)
    vp_num(&p, W, obj, "brake_force", &v.brake_force, 0)
    S := &v.sim
    vp_num(&p, W, obj, "downforce", &S.downforce, 0)
    vp_num(&p, W, obj, "downforce_front", &S.downforce_front, 0, 1)
    vp_num(&p, W, obj, "brake_front", &S.brake_front, 0, 1)
    vp_num(&p, W, obj, "awd_front", &S.awd_front, 0, 1)
    vp_num(&p, W, obj, "lsd_preload", &S.lsd_preload, 0)
    vp_num(&p, W, obj, "lsd_ratio", &S.lsd_ratio, 0, 1)
    vp_num(&p, W, obj, "traction_control", &S.traction_control, 0, 1)
    vp_num(&p, W, obj, "mass_height", &S.mass_height, 0, 3)
    vp_num(&p, W, obj, "roll_front", &S.roll_front, 0, 1)
    vp_num(&p, W, obj, "rear_grip", &S.rear_grip, 0.5, 2)
    if d := vp_enum(&p, W, obj, "drive", {"rwd", "fwd", "awd"}); d >= 0 { S.drive = R3D_Drive(d) }
    if d := vp_enum(&p, W, obj, "diff", {"open", "locked", "lsd"}); d >= 0 { S.diff = R3D_Diff(d) }
    if e, has := vp_obj(&p, W, obj, "engine"); has {
        WE :: "vehicle.engine"
        vp_known(&p, WE, e, {"curve", "idle_rpm", "redline_rpm", "limiter_rpm", "brake_torque", "inertia"})
        vp_num(&p, WE, e, "idle_rpm", &S.engine.idle_rpm, 100)
        vp_num(&p, WE, e, "redline_rpm", &S.engine.redline_rpm, 500)
        vp_num(&p, WE, e, "limiter_rpm", &S.engine.limiter_rpm, 500)
        vp_num(&p, WE, e, "brake_torque", &S.engine.brake_torque, 0)
        vp_num(&p, WE, e, "inertia", &S.engine.inertia, 0, above = true)
        if c, hc := e["curve"]; hc {
            arr, is_arr := c.(json.Array)
            if !is_arr || len(arr) < 2 || len(arr) > R3D_VEH_MAX_CURVE {
                vp_fail(&p, "%s.curve: expected 2 to %d [rpm, N m] points", WE, R3D_VEH_MAX_CURVE)
            } else {
                S.engine.curve_n = 0
                last := f32(-1)
                for item, i in arr {
                    pair, is_pair := item.(json.Array)
                    if !is_pair || len(pair) != 2 { vp_fail(&p, "%s.curve[%d]: expected [rpm, N m]", WE, i); continue }
                    vals: [2]f32
                    for k in 0 ..< 2 {
                        #partial switch n in pair[k] {
                        case json.Integer: vals[k] = f32(n)
                        case json.Float: vals[k] = f32(n)
                        case: vp_fail(&p, "%s.curve[%d]: expected [rpm, N m]", WE, i)
                        }
                    }
                    if vals[0] <= last { vp_fail(&p, "%s.curve[%d]: rpm %v must rise (after %v)", WE, i, vals[0], last) }
                    if vals[1] < 0 { vp_fail(&p, "%s.curve[%d]: torque %v must be 0 or more", WE, i, vals[1]) }
                    last = vals[0]
                    S.engine.curve[S.engine.curve_n] = vals
                    S.engine.curve_n += 1
                }
            }
        }
        if S.engine.limiter_rpm < S.engine.redline_rpm { vp_fail(&p, "%s.limiter_rpm: %v must be the redline (%v) or more", WE, S.engine.limiter_rpm, S.engine.redline_rpm) }
        if S.engine.idle_rpm >= S.engine.redline_rpm { vp_fail(&p, "%s.idle_rpm: %v must be under the redline (%v)", WE, S.engine.idle_rpm, S.engine.redline_rpm) }
    }
    if g, has := vp_obj(&p, W, obj, "gearbox"); has {
        WG :: "vehicle.gearbox"
        vp_known(&p, WG, g, {"ratios", "reverse", "final_drive", "efficiency", "shift_time", "mode", "up_rpm", "down_rpm", "clutch_torque", "launch_rpm"})
        G := &S.gearbox
        vp_num(&p, WG, g, "reverse", &G.reverse, 0, above = true)
        vp_num(&p, WG, g, "final_drive", &G.final_drive, 0, above = true)
        vp_num(&p, WG, g, "efficiency", &G.efficiency, 0.1, 1)
        vp_num(&p, WG, g, "shift_time", &G.shift_time, 0, 3)
        vp_num(&p, WG, g, "up_rpm", &G.up_rpm, 100)
        vp_num(&p, WG, g, "down_rpm", &G.down_rpm, 100)
        vp_num(&p, WG, g, "clutch_torque", &G.clutch_torque, 0, above = true)
        vp_num(&p, WG, g, "launch_rpm", &G.launch_rpm, 0)
        if m := vp_enum(&p, WG, g, "mode", {"auto", "manual"}); m >= 0 { G.mode = R3D_Gear_Mode(m) }
        if r, hr := g["ratios"]; hr {
            arr, is_arr := r.(json.Array)
            if !is_arr || len(arr) < 1 || len(arr) > R3D_VEH_MAX_GEARS {
                vp_fail(&p, "%s.ratios: expected 1 to %d ratios", WG, R3D_VEH_MAX_GEARS)
            } else {
                G.count = len(arr)
                for item, i in arr {
                    x: f32
                    #partial switch n in item {
                    case json.Integer: x = f32(n)
                    case json.Float: x = f32(n)
                    case: vp_fail(&p, "%s.ratios[%d]: expected a number", WG, i); continue
                    }
                    if x <= 0 { vp_fail(&p, "%s.ratios[%d]: %v must be more than 0", WG, i, x) }
                    if i > 0 && x >= G.ratios[i - 1] { vp_fail(&p, "%s.ratios[%d]: %v must be below the gear before (%v)", WG, i, x, G.ratios[i - 1]) }
                    G.ratios[i] = x
                }
            }
        }
        if G.down_rpm >= G.up_rpm { vp_fail(&p, "%s.down_rpm: %v must be under up_rpm (%v)", WG, G.down_rpm, G.up_rpm) }
    }
    if t, has := vp_obj(&p, W, obj, "tyre"); has {
        WT :: "vehicle.tyre"
        vp_known(&p, WT, t, {"mu_x", "mu_y", "peak_slip", "peak_angle", "slide_x", "slide_y", "falloff", "load_sens", "nominal_load", "radius", "inertia", "rolling"})
        T := &S.tyre
        vp_num(&p, WT, t, "mu_x", &T.mu_x, 0, 4)
        vp_num(&p, WT, t, "mu_y", &T.mu_y, 0, 4)
        vp_num(&p, WT, t, "peak_slip", &T.peak_slip, 0, 1, above = true)
        vp_num(&p, WT, t, "peak_angle", &T.peak_angle, 0, 1, above = true)
        vp_num(&p, WT, t, "slide_x", &T.slide_x, 0, 1)
        vp_num(&p, WT, t, "slide_y", &T.slide_y, 0, 1)
        vp_num(&p, WT, t, "falloff", &T.falloff, 0)
        vp_num(&p, WT, t, "load_sens", &T.load_sens, 0, 1)
        vp_num(&p, WT, t, "nominal_load", &T.nominal_load, 0, above = true)
        vp_num(&p, WT, t, "radius", &T.radius, 0, 2, above = true)
        vp_num(&p, WT, t, "inertia", &T.inertia, 0, above = true)
        vp_num(&p, WT, t, "rolling", &T.rolling, 0, 0.5)
    }
    if len(p.errs) > 0 { return r3d_vehicle_sim_default(pos, yaw), p.errs[:] }
    S.gear, S.next_gear, S.rpm = 1, 1, S.engine.idle_rpm
    return v, nil
}

r3d_vehicle_setup_load :: proc(path: string, pos: [3]f32 = {}, yaw: f32 = 0) -> (v: R3D_Vehicle, errs: []string) {
    data, err := os.read_entire_file_from_path(path, context.temp_allocator)
    if err != nil {
        e := make([]string, 1, context.temp_allocator)
        e[0] = fmt.aprintf("%s: cannot read (%v)", path, err, allocator = context.temp_allocator)
        return r3d_vehicle_sim_default(pos, yaw), e
    }
    return r3d_vehicle_setup_parse(string(data), pos, yaw)
}
