package voidengine

// ============================================================================
// flight3d: aircraft and spacecraft (prefix fly_). One craft is one rigid
// body with its own integrator, like R3D_Vehicle: the forces are the model.
// World conventions as everywhere in 3D: metres, Y up; a craft's body frame
// has +X to the right, +Y up and the nose along -Z (an R3D_Camera with yaw 0
// looks the same way).
//
//   c := ve.fly_craft_make(ve.fly_airframe_trainer(), pos, yaw)   // on the ground, or set c.vel
//   c.ground, c.ground_user = my_height_proc, &terrain            // nil: flat ground at y = 0
//   ctl := ve.Fly_Controls{pitch = 0.2, roll = 0, yaw = 0, throttle = 0.8}
//   ve.fly_step(&c, ctl, 1.0 / 60)
//   c.pos, c.rot, c.airspeed, c.alpha, c.stalled, c.crashed
//
// Atmosphere mode: lift and drag from the angle of attack with a stall
// (our own curve: linear, then blended to a flat plate past the stall angle),
// induced drag from the aspect ratio, side force and the stability
// derivatives for pitch, roll and yaw, elevator / aileron / rudder with
// servo rates, flaps, thrust that falls with speed, gravity, density by
// altitude. Landing gear: three spring-damper legs against the ground
// callback, rolling resistance, brakes, nose-wheel steering, lateral grip;
// crash points (wing tips, tail, nose, belly) and hard landings set crashed.
// Fly_Assist turns the stick into an arcade aircraft (rate commands,
// auto-level, coordinated rudder, stall guard). Fly_Autopilot holds bank or
// heading, altitude and speed (AI pilots, tests).
// Space mode: Newtonian 6DOF with thrusters per axis and torque per axis;
// flight assist turns the stick into velocity and turn-rate commands (zero
// stick stops the drift and the spin), without it thrust is thrust.
// fly_space_steer turns a wanted direction and velocity into assisted space
// controls (AI pilots, autopilots); Fly_Dock_Port / fly_dock_check say how a
// craft stands to a station's docking slot (inside, aligned, slow: docked).
// Fly_Origin is a floating origin: local f32 positions near the camera, an
// f64 offset for the rest, rebased when the craft strays far.
// ============================================================================

import "core:math"
import "core:math/linalg"

FLY_G :: f32(9.81)
FLY_RHO0 :: f32(1.225) // sea-level air density, kg/m^3
FLY_SUBSTEPS :: 4      // per fly_step: gear springs are stiff

Fly_Mode :: enum u8 { Atmosphere, Space }

// The aerodynamic and mass description of an aircraft (one per type).
Fly_Airframe :: struct {
    mass:        f32,    // kg
    inertia:     [3]f32, // body axes x (pitch), y (yaw), z (roll), kg m^2
    wing_area:   f32,    // m^2
    span, chord: f32,    // m
    oswald:      f32,    // span efficiency (induced drag)
    // lift curve (radians)
    cl0, cl_alpha: f32,  // CL at zero alpha, slope per radian
    stall_alpha: f32,    // the linear part ends here
    stall_width: f32,    // blend to the flat plate over this many radians
    cl_flat:     f32,    // post-stall: CL = cl_flat * sin(2 alpha)
    cd0:         f32,    // parasitic drag
    cd_stall:    f32,    // extra drag past the stall: cd_stall * sin^2(alpha)
    // flaps (0..1)
    flap_cl, flap_cd, flap_stall: f32,
    // side force and moments (stability derivatives, per radian; rates non-dimensional)
    cy_beta:     f32,
    cm0, cm_alpha, cm_q, cm_elevator: f32, // pitch
    cl_beta, cl_p, cl_aileron: f32,          // roll (positive: right wing down)
    cn_beta, cn_r, cn_rudder: f32,           // yaw (positive: nose right)
    // controls
    elevator_max, aileron_max, rudder_max: f32, // radians
    servo_rate:  f32,    // radians per second the surfaces move
    // engine
    thrust_max:  f32,    // N at zero speed, sea level
    thrust_fade: f32,    // thrust falls by this share per 100 m/s
    spool_time:  f32,    // seconds to follow the throttle (first order)
    // landing gear (body frame), the springs and the ground
    gear:        [3][3]f32, // nose, left main, right main (wheel contact points)
    gear_k, gear_c: f32,    // spring N/m and damper N s/m per leg
    gear_travel: f32,       // m of compression before the leg bottoms out (a crash)
    steer_max:   f32,       // nose-wheel angle at full rudder, radians
    roll_mu, brake_mu, side_mu: f32,
    crash_sink:  f32,       // m/s of sink at a wheel that breaks the gear
    crash_points: [6][3]f32, // body points that must never touch the ground
    // space mode
    thrust_axes: [3]f32,    // N per axis: x strafe, y vertical, z forward / back
    torque_axes: [3]f32,    // N m per axis: pitch, yaw, roll
    assist_speed: f32,      // m/s at full stick with flight assist
    assist_rate: [3]f32,    // rad/s at full stick with flight assist (pitch, yaw, roll)
}

// The pilot's inputs. Atmosphere: pitch (+ nose up), roll (+ right wing
// down), yaw (+ nose right) in -1..1, throttle 0..1, flaps 0..1, brake 0..1.
// Space: move (x right, y up, z forward) and turn (pitch, yaw, roll as
// above) in -1..1.
Fly_Controls :: struct {
    pitch, roll, yaw: f32,
    throttle, flaps, brake: f32,
    move: [3]f32,
    turn: [3]f32,
}

// Arcade help: the stick commands rates, the wings level themselves, the
// rudder keeps the turn coordinated, the stick cannot pull past the stall.
Fly_Assist :: struct {
    enabled:     bool,
    rate_mode:   bool,
    roll_rate, pitch_rate: f32, // rad/s at full stick (rate_mode)
    auto_level:  bool,
    coordinate:  bool,
    stall_guard: bool,
    guard_margin: f32, // radians below the stall angle the guard holds
}

Fly_Craft :: struct {
    af:        Fly_Airframe,
    mode:      Fly_Mode,
    pos:       [3]f32,  // local (see Fly_Origin), m
    rot:       R3D_Quat, // body to world
    vel:       [3]f32,  // world, m/s
    omega:     [3]f32,  // body frame, rad/s
    wind:      [3]f32,  // world, m/s
    gravity:   f32,     // m/s^2 (space mode: 0 by default)
    assist:    Fly_Assist,
    space_assist: bool, // flight assist in space mode
    ground:    proc(user: rawptr, x, z: f32) -> (h: f32, n: [3]f32), // nil: flat at y = 0
    ground_user: rawptr,
    // state
    elevator, aileron, rudder, flaps: f32, // surface angles now (radians; flaps 0..1)
    thrust:    f32,     // N now
    // read-outs (after each step)
    airspeed, alpha, beta: f32,
    cl, cd:    f32,
    lift, drag: f32,    // N
    g_load:    f32,     // along the body's up axis, in g
    stalled:   bool,
    on_ground: bool,
    gear_contact: [3]bool,
    gear_load: [3]f32,
    agl:       f32,     // height of the craft's origin over the ground
    crashed:   bool,
    crash_reason: string,
    steps:     int,
}

// A light trainer: forgiving, stalls at 15 degrees near 26 m/s, cruises at 50 to 60 m/s.
fly_airframe_trainer :: proc() -> (a: Fly_Airframe) {
    a = {
        mass = 1100, inertia = {1800, 2600, 1300},
        wing_area = 16, span = 11, chord = 1.5, oswald = 0.8,
        cl0 = 0.25, cl_alpha = 5.0, stall_alpha = math.to_radians(f32(15)), stall_width = math.to_radians(f32(4)), cl_flat = 0.9,
        cd0 = 0.03, cd_stall = 1.2,
        flap_cl = 0.45, flap_cd = 0.035, flap_stall = math.to_radians(f32(2)),
        cy_beta = -0.6,
        cm0 = 0.05, cm_alpha = -1.0, cm_q = -12, cm_elevator = 1.2,
        cl_beta = -0.08, cl_p = -0.5, cl_aileron = 0.2,
        cn_beta = 0.12, cn_r = -0.15, cn_rudder = 0.09,
        elevator_max = 0.4, aileron_max = 0.35, rudder_max = 0.4, servo_rate = 2.5,
        thrust_max = 3200, thrust_fade = 0.5, spool_time = 0.8,
        gear = {{0, -1.05, -1.8}, {-1.2, -1.1, 0.3}, {1.2, -1.1, 0.3}},
        gear_k = 60000, gear_c = 6500, gear_travel = 0.45, steer_max = math.to_radians(f32(25)),
        roll_mu = 0.02, brake_mu = 0.6, side_mu = 0.8, crash_sink = 4.5,
        crash_points = {{-5.5, 0, 0.2}, {5.5, 0, 0.2}, {0, 1.4, 5.0}, {0, -0.2, -2.4}, {0, -0.75, 0}, {0, 0, 4.8}}, // wing tips, fin, nose, belly, tail
        thrust_axes = {9000, 9000, 18000}, torque_axes = {4000, 4000, 3000},
        assist_speed = 120, assist_rate = {1.2, 0.9, 2.0},
    }
    return
}

// An arcade plane: more thrust and control power, a gentler stall.
fly_airframe_arcade :: proc() -> (a: Fly_Airframe) {
    a = fly_airframe_trainer()
    a.thrust_max = 6000
    a.thrust_fade = 0.35
    a.cl_aileron = 0.32
    a.cm_elevator = 1.6
    a.cn_rudder = 0.12
    a.cl_flat = 1.1
    a.stall_width = math.to_radians(f32(6))
    a.servo_rate = 4
    return
}

fly_assist_arcade :: proc() -> Fly_Assist {
    return {enabled = true, rate_mode = true, roll_rate = 1.6, pitch_rate = 0.6, auto_level = true, coordinate = true, stall_guard = true, guard_margin = math.to_radians(f32(2))}
}

// A craft at rest on its wheels at ground position pos (y: the ground under
// it), nose toward yaw (0 = -Z, positive turns toward +X).
fly_craft_make :: proc(af: Fly_Airframe, pos: [3]f32, yaw: f32 = 0) -> (c: Fly_Craft) {
    c.af = af
    c.rot = r3d_quat_axis_angle({0, 1, 0}, -yaw)
    c.gravity = FLY_G
    // the static sag of the gear: the mains carry most of the weight
    lowest := min(af.gear[0].y, af.gear[1].y, af.gear[2].y)
    sag := af.mass * FLY_G / (3 * max(af.gear_k, 1))
    c.pos = pos + {0, -lowest - sag, 0}
    c.thrust = 0
    return
}

// In the air: level, at speed along the nose, nose up by the trim alpha.
fly_craft_flying :: proc(af: Fly_Airframe, pos: [3]f32, yaw, speed: f32) -> (c: Fly_Craft) {
    c = fly_craft_make(af, pos, yaw)
    c.pos = pos
    t := fly_trim(&c.af, speed, pos.y)
    c.rot = r3d_quat_mul(r3d_quat_axis_angle({0, 1, 0}, -yaw), r3d_quat_axis_angle({1, 0, 0}, t.alpha))
    c.vel = [3]f32{math.sin(yaw), 0, -math.cos(yaw)} * speed
    c.elevator = t.elevator
    c.thrust = t.throttle * fly_thrust_available(&c.af, speed, pos.y)
    return
}

fly_forward :: proc(c: ^Fly_Craft) -> [3]f32 { return r3d_quat_rotate(c.rot, {0, 0, -1}) }
fly_up :: proc(c: ^Fly_Craft) -> [3]f32 { return r3d_quat_rotate(c.rot, {0, 1, 0}) }
fly_right :: proc(c: ^Fly_Craft) -> [3]f32 { return r3d_quat_rotate(c.rot, {1, 0, 0}) }

// Air density at an altitude (exponential, scale height 8500 m).
fly_density :: proc(altitude: f32) -> f32 { return FLY_RHO0 * math.exp(-max(altitude, 0) / 8500) }

// The lift coefficient at an angle of attack (radians) with flaps 0..1.
fly_lift_coefficient :: proc(af: ^Fly_Airframe, alpha: f32, flaps: f32 = 0) -> f32 {
    stall := af.stall_alpha - af.flap_stall * flaps
    lin := af.cl0 + af.flap_cl * flaps + af.cl_alpha * alpha
    flat := af.cl_flat * math.sin(2 * alpha)
    return lin + (flat - lin) * fly_stall_blend(af, alpha, stall)
}

// 0 below the stall, 1 once fully stalled (either sign of alpha).
fly_stall_blend :: proc(af: ^Fly_Airframe, alpha, stall: f32) -> f32 {
    a := abs(alpha)
    w := max(af.stall_width, 1e-3)
    u := clamp((a - stall) / w, 0, 1)
    return u * u * (3 - 2 * u)
}

// The drag coefficient at an angle of attack with this lift coefficient.
fly_drag_coefficient :: proc(af: ^Fly_Airframe, alpha, cl: f32, flaps: f32 = 0) -> f32 {
    ar := af.span * af.span / max(af.wing_area, 1e-3)
    s := fly_stall_blend(af, alpha, af.stall_alpha - af.flap_stall * flaps)
    sa := math.sin(alpha)
    return af.cd0 + af.flap_cd * flaps + cl * cl / (math.PI * af.oswald * ar) + s * af.cd_stall * sa * sa
}

// Thrust at full throttle at a speed and altitude.
fly_thrust_available :: proc(af: ^Fly_Airframe, speed, altitude: f32) -> f32 {
    return af.thrust_max * max(1 - af.thrust_fade * speed / 100, 0.1) * fly_density(altitude) / FLY_RHO0
}

// The slowest level flight (clean): lift at the top of the curve equals the weight.
fly_stall_speed :: proc(af: ^Fly_Airframe, altitude: f32 = 0) -> f32 {
    cl_max := f32(0)
    for i in 0 ..= 400 {
        a := f32(i) / 400 * af.stall_alpha * 2
        cl_max = max(cl_max, fly_lift_coefficient(af, a))
    }
    return math.sqrt(2 * af.mass * FLY_G / (fly_density(altitude) * af.wing_area * cl_max))
}

Fly_Trim :: struct {
    alpha, elevator, throttle: f32,
    ok: bool, // alpha below the stall and the throttle within 0..1
}

// Steady level flight at a speed: the alpha where lift plus the thrust's lift
// share carry the weight, the thrust that matches the drag, the elevator for
// no pitching moment.
fly_trim :: proc(af: ^Fly_Airframe, speed, altitude: f32) -> (t: Fly_Trim) {
    q := 0.5 * fly_density(altitude) * speed * speed
    W := af.mass * FLY_G
    excess :: proc(af: ^Fly_Airframe, q, W, a: f32) -> f32 {
        cl := fly_lift_coefficient(af, a)
        D := q * af.wing_area * fly_drag_coefficient(af, a, cl)
        return q * af.wing_area * cl + D * math.tan(a) - W
    }
    lo, hi := f32(math.to_radians(f32(-8))), af.stall_alpha
    if excess(af, q, W, hi) < 0 { t.alpha = hi; return } // too slow to fly level
    for _ in 0 ..< 60 {
        mid := (lo + hi) / 2
        if excess(af, q, W, mid) > 0 { hi = mid } else { lo = mid }
    }
    t.alpha = (lo + hi) / 2
    cl := fly_lift_coefficient(af, t.alpha)
    D := q * af.wing_area * fly_drag_coefficient(af, t.alpha, cl)
    T := D / math.cos(t.alpha)
    t.throttle = T / fly_thrust_available(af, speed, altitude)
    t.elevator = -(af.cm0 + af.cm_alpha * t.alpha) / af.cm_elevator
    t.ok = t.alpha < af.stall_alpha && t.throttle <= 1 && abs(t.elevator) <= af.elevator_max
    return
}

// ---------------------------------------------------------------------------
// The step
// ---------------------------------------------------------------------------

fly_step :: proc(c: ^Fly_Craft, ctl: Fly_Controls, dt: f32) {
    if dt <= 0 || c.crashed { return }
    c.steps += 1
    h := dt / FLY_SUBSTEPS
    for _ in 0 ..< FLY_SUBSTEPS {
        if c.crashed { break }
        switch c.mode {
        case .Atmosphere: fly_substep_air(c, ctl, h)
        case .Space: fly_substep_space(c, ctl, h)
        }
    }
}

// The surfaces move toward the commanded angles at the servo rate.
@(private = "file")
fly_servo :: proc(now, want, rate, h: f32) -> f32 {
    d := want - now
    m := rate * h
    return now + clamp(d, -m, m)
}

// The stick after the arcade assist (or as it is).
fly_assisted :: proc(c: ^Fly_Craft, ctl: Fly_Controls) -> (pitch, roll, yaw: f32) {
    pitch, roll, yaw = ctl.pitch, ctl.roll, ctl.yaw
    a := &c.assist
    if !a.enabled { return }
    p, q, r := -c.omega.z, c.omega.x, -c.omega.y // roll right, pitch up, yaw right
    bank := fly_bank(c)
    if a.rate_mode {
        want_p := ctl.roll * a.roll_rate
        if a.auto_level && abs(ctl.roll) < 0.05 { want_p = clamp(-bank * 1.5, -a.roll_rate, a.roll_rate) }
        roll = clamp((want_p - p) * 1.2, -1, 1)
        want_q := ctl.pitch * a.pitch_rate
        // in a bank the stick's neutral holds the turn: add the pitch rate a level turn needs
        if abs(ctl.pitch) < 0.05 && c.airspeed > 1 { want_q = FLY_G / c.airspeed * (1 / max(math.cos(bank), 0.3) - math.cos(bank)) }
        pitch = clamp(c.elevator / max(c.af.elevator_max, 1e-3) + (want_q - q) * 1.5, -1, 1)
    } else if a.auto_level && abs(ctl.roll) < 0.05 {
        roll = clamp(-bank * 1.2 - p * 0.6, -1, 1)
    }
    if a.coordinate { yaw = clamp(ctl.yaw + c.beta * 4 - r * 0.2, -1, 1) }
    if a.stall_guard {
        // past the guard angle the stick cannot ask for more elevator than holds that alpha
        af := &c.af
        lim := af.stall_alpha - af.flap_stall * c.flaps - a.guard_margin
        if c.alpha > lim - math.to_radians(f32(4)) {
            hold := -(af.cm0 + af.cm_alpha * lim) / af.cm_elevator / max(af.elevator_max, 1e-3)
            pitch = min(pitch, hold - q * 0.4 - max(c.alpha - lim, 0) * 20)
        }
    }
    return
}

@(private = "file")
fly_substep_air :: proc(c: ^Fly_Craft, ctl: Fly_Controls, h: f32) {
    af := &c.af
    pitch, roll, yaw := fly_assisted(c, ctl)
    c.elevator = fly_servo(c.elevator, clamp(pitch, -1, 1) * af.elevator_max, af.servo_rate, h)
    c.aileron = fly_servo(c.aileron, clamp(roll, -1, 1) * af.aileron_max, af.servo_rate, h)
    c.rudder = fly_servo(c.rudder, clamp(yaw, -1, 1) * af.rudder_max, af.servo_rate, h)
    c.flaps = fly_servo(c.flaps, clamp(ctl.flaps, 0, 1), 0.5, h)
    // the air in the body frame
    inv := r3d_quat_conj(c.rot)
    air := c.vel - c.wind
    vb := r3d_quat_rotate(inv, air)
    V := linalg.length(vb)
    c.airspeed = V
    rho := fly_density(c.pos.y)
    qd := 0.5 * rho * V * V
    force := [3]f32{0, -c.gravity * af.mass, 0} // world
    moment: [3]f32                              // body
    if V > 0.5 {
        u := -vb.z
        c.alpha = math.atan2(-vb.y, u)
        c.beta = math.asin(clamp(vb.x / V, -1, 1))
        c.cl = fly_lift_coefficient(af, c.alpha, c.flaps)
        c.cd = fly_drag_coefficient(af, c.alpha, c.cl, c.flaps)
        stall := af.stall_alpha - af.flap_stall * c.flaps
        c.stalled = abs(c.alpha) > stall
        S := af.wing_area
        vdir := vb / V
        lift_dir := linalg.normalize0(linalg.cross([3]f32{1, 0, 0}, vdir))
        c.lift = qd * S * c.cl
        c.drag = qd * S * c.cd
        fb := lift_dir * c.lift - vdir * c.drag + [3]f32{1, 0, 0} * (qd * S * af.cy_beta * c.beta)
        force += r3d_quat_rotate(c.rot, fb)
        // moments (non-dimensional rates)
        p, q, r := -c.omega.z, c.omega.x, -c.omega.y
        ph, qh, rh := p * af.span / (2 * V), q * af.chord / (2 * V), r * af.span / (2 * V)
        a_eff := clamp(c.alpha, -af.stall_alpha * 1.5, af.stall_alpha * 1.5) // the tail keeps working past the stall
        Cm := af.cm0 + af.cm_alpha * a_eff + af.cm_q * qh + af.cm_elevator * c.elevator
        Cl := af.cl_beta * c.beta + af.cl_p * ph + af.cl_aileron * c.aileron * (1 - 0.6 * fly_stall_blend(af, c.alpha, stall))
        Cn := af.cn_beta * c.beta + af.cn_r * rh + af.cn_rudder * c.rudder
        moment = {qd * S * af.chord * Cm, -qd * S * af.span * Cn, -qd * S * af.span * Cl}
    } else {
        c.alpha, c.beta, c.cl, c.cd, c.lift, c.drag, c.stalled = 0, 0, 0, 0, 0, 0, false
    }
    // the engine
    want := clamp(ctl.throttle, 0, 1) * fly_thrust_available(af, V, c.pos.y)
    c.thrust += (want - c.thrust) * min(h / max(af.spool_time, 1e-3), 1)
    force += fly_forward(c) * c.thrust
    // the ground
    gf, gm := fly_ground(c, ctl, h)
    force += gf
    moment += gm
    fly_integrate(c, force, moment, h)
    fly_crash_check(c)
}

// The gear legs: spring-damper normal force, rolling, braking and side grip;
// returns the world force and the body moment.
@(private = "file")
fly_ground :: proc(c: ^Fly_Craft, ctl: Fly_Controls, h: f32) -> (force, moment: [3]f32) {
    af := &c.af
    gh, gn := fly_ground_at(c, c.pos.x, c.pos.z)
    c.agl = c.pos.y - gh
    c.on_ground = false
    for i in 0 ..< 3 {
        c.gear_contact[i] = false
        c.gear_load[i] = 0
        r := r3d_quat_rotate(c.rot, af.gear[i])
        p := c.pos + r
        hy, n := fly_ground_at(c, p.x, p.z)
        depth := (hy - p.y) * n.y
        if depth <= 0 { continue }
        vp := c.vel + linalg.cross(r3d_quat_rotate(c.rot, c.omega), r)
        vn := linalg.dot(vp, n)
        if depth > af.gear_travel { c.crashed, c.crash_reason = true, "the gear collapsed"; return }
        if vn < -af.crash_sink { c.crashed, c.crash_reason = true, "hard landing"; return }
        N := max(af.gear_k * depth - af.gear_c * vn, 0)
        c.gear_contact[i] = true
        c.gear_load[i] = N
        c.on_ground = true
        // the wheel's rolling direction on the ground (the nose wheel steers)
        fwd := fly_forward(c)
        if i == 0 {
            steer := -clamp(ctl.yaw, -1, 1) * af.steer_max * clamp(1 - c.airspeed / 40, 0.2, 1)
            fwd = r3d_quat_rotate(r3d_quat_axis_angle(n, steer), fwd)
        }
        fwd = linalg.normalize0(fwd - n * linalg.dot(fwd, n))
        side := linalg.cross(fwd, n)
        vt := vp - n * vn
        vl, vs := linalg.dot(vt, fwd), linalg.dot(vt, side)
        mu := af.roll_mu + (i == 0 ? 0 : af.brake_mu * clamp(ctl.brake, 0, 1))
        fl := -N * mu * vl / (abs(vl) + 0.3)
        fs := -N * af.side_mu * vs / (abs(vs) + 0.3)
        f := n * N + fwd * fl + side * fs
        force += f
        moment += r3d_quat_rotate(r3d_quat_conj(c.rot), linalg.cross(r, f))
    }
    return
}

fly_ground_at :: proc(c: ^Fly_Craft, x, z: f32) -> (h: f32, n: [3]f32) {
    if c.ground == nil { return 0, {0, 1, 0} }
    return c.ground(c.ground_user, x, z)
}

@(private = "file")
fly_crash_check :: proc(c: ^Fly_Craft) {
    if c.crashed { return }
    for p in c.af.crash_points {
        w := c.pos + r3d_quat_rotate(c.rot, p)
        hy, _ := fly_ground_at(c, w.x, w.z)
        if w.y < hy { c.crashed, c.crash_reason = true, "struck the ground"; return }
    }
}

// Rigid-body integration: world force, body moment (with the gyroscopic term).
@(private = "file")
fly_integrate :: proc(c: ^Fly_Craft, force, moment: [3]f32, h: f32) {
    I := c.af.inertia
    acc := force / c.af.mass
    c.vel += acc * h
    w := c.omega
    gyro := linalg.cross(w, w * I)
    c.omega += (moment - gyro) / I * h
    c.pos += c.vel * h
    wq := r3d_quat_rotate(c.rot, c.omega) // world
    dq := r3d_quat_mul(R3D_Quat{wq.x, wq.y, wq.z, 0}, c.rot)
    c.rot = r3d_quat_normalize(c.rot + dq * (0.5 * h))
    up := fly_up(c)
    c.g_load = linalg.dot(acc + [3]f32{0, c.gravity, 0}, up) / FLY_G
}

// Space: thrusters along the body axes and torques about them.
@(private = "file")
fly_substep_space :: proc(c: ^Fly_Craft, ctl: Fly_Controls, h: f32) {
    af := &c.af
    I := af.inertia
    inv := r3d_quat_conj(c.rot)
    vb := r3d_quat_rotate(inv, c.vel)
    // body-frame force: x right, y up, -z forward
    thrust: [3]f32
    torque: [3]f32
    // turn: pitch up about +X, yaw right about -Y, roll right about -Z
    turn_axis := [3]f32{clamp(ctl.turn.x, -1, 1), -clamp(ctl.turn.y, -1, 1), -clamp(ctl.turn.z, -1, 1)}
    mv := [3]f32{clamp(ctl.move.x, -1, 1), clamp(ctl.move.y, -1, 1), -clamp(ctl.move.z, -1, 1)}
    if c.space_assist {
        TAU :: f32(0.25)
        want_v := mv * af.assist_speed
        for k in 0 ..< 3 { thrust[k] = clamp((want_v[k] - vb[k]) * af.mass / TAU, -af.thrust_axes[k], af.thrust_axes[k]) }
        rates := [3]f32{af.assist_rate.x, af.assist_rate.y, af.assist_rate.z}
        want_w := turn_axis * rates
        for k in 0 ..< 3 { torque[k] = clamp((want_w[k] - c.omega[k]) * I[k] / TAU, -af.torque_axes[k], af.torque_axes[k]) }
    } else {
        thrust = mv * af.thrust_axes
        torque = turn_axis * [3]f32{af.torque_axes.x, af.torque_axes.y, af.torque_axes.z}
    }
    c.thrust = linalg.length(thrust)
    force := r3d_quat_rotate(c.rot, thrust) + [3]f32{0, -c.gravity * af.mass, 0}
    fly_integrate(c, force, torque, h)
    c.airspeed = linalg.length(c.vel)
    c.alpha, c.beta, c.cl, c.cd, c.lift, c.drag, c.stalled, c.on_ground = 0, 0, 0, 0, 0, 0, false, false
}

// Switch a craft to space mode (no air, no gravity unless set after) or back.
fly_set_mode :: proc(c: ^Fly_Craft, mode: Fly_Mode) {
    c.mode = mode
    c.gravity = mode == .Space ? 0 : FLY_G
}

// ---------------------------------------------------------------------------
// Attitude read-outs
// ---------------------------------------------------------------------------

// Bank angle (radians, + right wing down), from the body's right axis.
fly_bank :: proc(c: ^Fly_Craft) -> f32 {
    f := fly_forward(c)
    r := fly_right(c)
    // the level right axis for this heading
    lr := linalg.normalize0(linalg.cross(f, [3]f32{0, 1, 0}))
    if lr == {} { return 0 }
    lu := linalg.cross(lr, f)
    return math.atan2(-linalg.dot(r, lu), linalg.dot(r, lr))
}

// Pitch of the nose above the horizon (radians).
fly_pitch :: proc(c: ^Fly_Craft) -> f32 { return math.asin(clamp(fly_forward(c).y, -1, 1)) }

// Heading of the nose (radians, 0 = -Z, positive toward +X), the R3D_Camera yaw.
fly_heading :: proc(c: ^Fly_Craft) -> f32 {
    f := fly_forward(c)
    return math.atan2(f.x, -f.z)
}

// An R3D_Camera looking along the craft (yaw, pitch and roll), from a point in the body frame.
fly_cockpit_camera :: proc(c: ^Fly_Craft, eye: [3]f32, cam: ^R3D_Camera) {
    cam.position = c.pos + r3d_quat_rotate(c.rot, eye)
    f := fly_forward(c)
    cam.yaw = math.atan2(f.x, -f.z)
    cam.pitch = math.asin(clamp(f.y, -1, 1))
    cam.roll = 0
    r0, u0, _ := r3d_camera_basis(cam)
    u := fly_up(c)
    cam.roll = math.atan2(linalg.dot(u, r0), linalg.dot(u, u0))
}

// A chase camera: behind and above the craft, following its heading and
// part of its bank, smoothed by lag (seconds). Call once per frame.
Fly_Chase :: struct {
    distance, height, lag, roll_share: f32,
    pos:  [3]f32,
    look: [3]f32,
    set:  bool,
}

fly_chase_default :: proc() -> Fly_Chase { return {distance = 16, height = 4, lag = 0.18, roll_share = 0.5} }

fly_chase_update :: proc(ch: ^Fly_Chase, c: ^Fly_Craft, cam: ^R3D_Camera, dt: f32) {
    f := fly_forward(c)
    // follow the flight path when moving, the nose when slow
    dir := c.airspeed > 5 ? linalg.normalize0(c.vel) : f
    want := c.pos - dir * ch.distance + fly_up(c) * ch.height * 0.5 + [3]f32{0, ch.height * 0.5, 0}
    look := c.pos + f * 10
    k := ch.lag > 0 ? 1 - math.exp(-dt / ch.lag) : 1
    if !ch.set { ch.pos, ch.look, ch.set = want, look, true }
    ch.pos += (want - ch.pos) * k
    ch.look += (look - ch.look) * k
    // keep the camera over the ground
    gh, _ := fly_ground_at(c, ch.pos.x, ch.pos.z)
    ch.pos.y = max(ch.pos.y, gh + 1.5)
    d := linalg.normalize0(ch.look - ch.pos)
    cam.position = ch.pos
    cam.yaw = math.atan2(d.x, -d.z)
    cam.pitch = math.asin(clamp(d.y, -1, 1))
    cam.roll = fly_bank(c) * ch.roll_share
}

// ---------------------------------------------------------------------------
// Autopilot
// ---------------------------------------------------------------------------

// Holds a bank angle (or flies a heading through bank), an altitude through
// the pitch, and a speed through the throttle. Works on the raw airframe
// (assist off) and with the assist on.
Fly_Autopilot :: struct {
    heading:  f32,  // radians (used when use_heading)
    use_heading: bool,
    bank:     f32,  // radians, + right (when not use_heading)
    max_bank: f32,
    altitude: f32,
    climb_max: f32, // m/s
    speed:    f32,
    // state
    i_alt:    f32,
}

fly_autopilot_make :: proc(altitude, speed: f32) -> Fly_Autopilot {
    return {altitude = altitude, speed = speed, max_bank = math.to_radians(f32(35)), climb_max = 8}
}

fly_autopilot :: proc(ap: ^Fly_Autopilot, c: ^Fly_Craft, dt: f32) -> (ctl: Fly_Controls) {
    want_bank := ap.bank
    if ap.use_heading {
        d := ap.heading - fly_heading(c)
        for d > math.PI { d -= 2 * math.PI }
        for d < -math.PI { d += 2 * math.PI }
        want_bank = clamp(d * 1.6, -ap.max_bank, ap.max_bank)
    }
    bank := fly_bank(c)
    p, q := -c.omega.z, c.omega.x
    ctl.roll = clamp((want_bank - bank) * 2.0 - p * 0.9, -1, 1)
    // altitude -> climb rate -> pitch: the flight path angle we want, then the alpha on top
    climb := clamp((ap.altitude - c.pos.y) * 0.25, -ap.climb_max, ap.climb_max)
    V := max(c.airspeed, 1)
    gamma_want := math.asin(clamp(climb / V, -0.5, 0.5))
    gamma := math.asin(clamp(c.vel.y / V, -1, 1))
    ap.i_alt = clamp(ap.i_alt + (gamma_want - gamma) * dt, -0.3, 0.3)
    // the elevator to hold the needed alpha (load factor in the bank) plus the path error
    n := 1 / max(math.cos(bank), 0.4)
    qd := 0.5 * fly_density(c.pos.y) * V * V
    cl_need := n * c.af.mass * FLY_G * math.cos(gamma) / max(qd * c.af.wing_area, 1)
    a_need := (cl_need - c.af.cl0) / c.af.cl_alpha + (gamma_want - gamma) * 1.5 + ap.i_alt * 2
    a_need = clamp(a_need, -0.1, c.af.stall_alpha - math.to_radians(f32(2)))
    de := -(c.af.cm0 + c.af.cm_alpha * a_need) / c.af.cm_elevator + (a_need - c.alpha) * 1.2 - q * 0.15
    ctl.pitch = clamp(de / c.af.elevator_max, -1, 1)
    ctl.yaw = clamp(c.beta * 3, -1, 1)
    t := fly_trim(&c.af, max(ap.speed, 10), c.pos.y)
    ctl.throttle = clamp(t.throttle + (ap.speed - V) * 0.08, 0, 1)
    return
}

// ---------------------------------------------------------------------------
// Space steering and docking
// ---------------------------------------------------------------------------

// Controls for a space craft with flight assist on (space_assist): the nose
// turns toward want_dir (and the top toward want_up when it is not zero) and
// the craft asks for want_vel (world, m/s; the assist caps it at the
// airframe's assist_speed). gain: turn rate per radian of error.
fly_space_steer :: proc(c: ^Fly_Craft, want_dir: [3]f32, want_vel: [3]f32, want_up := [3]f32{}, gain: f32 = 2.5) -> (ctl: Fly_Controls) {
    inv := r3d_quat_conj(c.rot)
    af := &c.af
    if linalg.length(want_dir) > 1e-6 {
        d := r3d_quat_rotate(inv, linalg.normalize(want_dir))
        pitch_err := math.atan2(d.y, -d.z)
        yaw_err := math.atan2(d.x, -d.z)
        ctl.turn.x = clamp(pitch_err * gain / max(af.assist_rate.x, 1e-3), -1, 1)
        ctl.turn.y = clamp(yaw_err * gain / max(af.assist_rate.y, 1e-3), -1, 1)
    }
    if linalg.length(want_up) > 1e-6 {
        u := r3d_quat_rotate(inv, linalg.normalize(want_up))
        roll_err := math.atan2(u.x, u.y)
        ctl.turn.z = clamp(roll_err * gain / max(af.assist_rate.z, 1e-3), -1, 1)
    }
    vb := r3d_quat_rotate(inv, want_vel) / max(af.assist_speed, 1e-3)
    ctl.move = {clamp(vb.x, -1, 1), clamp(vb.y, -1, 1), clamp(-vb.z, -1, 1)}
    return
}

// A docking port: a box-shaped slot in a station. pos is the slot's centre
// (local, like the craft), normal points out of the mouth, up is the slot's
// up; half: half sizes across (x), up (y) and along the normal (z).
Fly_Dock_Port :: struct {
    pos:       [3]f32,
    normal, up: [3]f32,
    half:      [3]f32,
    vel:       [3]f32, // the station's velocity (world)
    max_speed: f32,    // m/s relative (default 6)
    max_angle: f32,    // radians the nose may be off -normal (default 15 degrees)
    max_roll:  f32,    // radians the top may be off up (default 30 degrees; < 0: any roll)
}

Fly_Dock_Status :: struct {
    along:   f32,  // the craft's distance out of the mouth along the normal (< 0: inside the slot)
    lateral: f32,  // its distance off the slot's axis
    closing: f32,  // its speed into the slot (along -normal), m/s
    speed:   f32,  // its speed relative to the station
    angle:   f32,  // the nose off -normal, radians
    roll:    f32,  // the top off the slot's up, radians
    inside:  bool, // the craft's origin is within the slot box
    aligned: bool, // within max_angle (and max_roll)
    slow:    bool, // within max_speed
    docked:  bool, // inside, aligned and slow
}

fly_dock_check :: proc(c: ^Fly_Craft, port: Fly_Dock_Port) -> (st: Fly_Dock_Status) {
    n := linalg.normalize0(port.normal)
    up := linalg.normalize0(port.up - n * linalg.dot(port.up, n))
    side := linalg.cross(up, n)
    d := c.pos - port.pos
    local := [3]f32{linalg.dot(d, side), linalg.dot(d, up), linalg.dot(d, n)}
    st.along = local.z - port.half.z
    st.lateral = linalg.length(local.xy)
    rel := c.vel - port.vel
    st.closing = -linalg.dot(rel, n)
    st.speed = linalg.length(rel)
    st.angle = math.acos(clamp(linalg.dot(fly_forward(c), -n), -1, 1))
    st.roll = math.acos(clamp(linalg.dot(fly_up(c), up), -1, 1))
    st.inside = abs(local.x) <= port.half.x && abs(local.y) <= port.half.y && abs(local.z) <= port.half.z
    max_speed := port.max_speed > 0 ? port.max_speed : 6
    max_angle := port.max_angle > 0 ? port.max_angle : math.to_radians(f32(15))
    max_roll := port.max_roll != 0 ? port.max_roll : math.to_radians(f32(30))
    st.aligned = st.angle <= max_angle && (max_roll < 0 || st.roll <= max_roll)
    st.slow = st.speed <= max_speed
    st.docked = st.inside && st.aligned && st.slow
    return
}

// ---------------------------------------------------------------------------
// Floating origin
// ---------------------------------------------------------------------------

// Positions near the action stay small f32 numbers; offset (f64) says where
// the local origin is in the whole world. When the craft goes past
// threshold, the origin moves to it: shift everything local by the returned
// amount (it is subtracted from every local position).
Fly_Origin :: struct {
    offset:    [3]f64,
    threshold: f32, // metres from the local origin before a rebase (default 2000)
    rebases:   int,
}

// The shift to apply when pos is too far out (and whether there is one).
// The shift is whole metres, so offsets stay exact.
fly_origin_check :: proc(o: ^Fly_Origin, pos: [3]f32) -> (shift: [3]f32, moved: bool) {
    th := o.threshold > 0 ? o.threshold : 2000
    if linalg.length(pos) < th { return }
    shift = {math.round(pos.x), math.round(pos.y), math.round(pos.z)}
    o.offset += {f64(shift.x), f64(shift.y), f64(shift.z)}
    o.rebases += 1
    return shift, true
}

// Rebase around a craft: moves it and returns the shift for everything else.
fly_origin_follow :: proc(o: ^Fly_Origin, c: ^Fly_Craft) -> (shift: [3]f32, moved: bool) {
    shift, moved = fly_origin_check(o, c.pos)
    if moved { c.pos -= shift }
    return
}

fly_origin_to_world :: proc(o: ^Fly_Origin, p: [3]f32) -> [3]f64 { return o.offset + {f64(p.x), f64(p.y), f64(p.z)} }

fly_origin_to_local :: proc(o: ^Fly_Origin, p: [3]f64) -> [3]f32 {
    d := p - o.offset
    return {f32(d.x), f32(d.y), f32(d.z)}
}

// ---------------------------------------------------------------------------
// Checks
// ---------------------------------------------------------------------------

// A hash of the craft's state (determinism checks).
fly_hash :: proc(c: ^Fly_Craft) -> u64 {
    h := u64(14695981039346656037)
    mix :: proc(h: u64, v: f32) -> u64 { return (h ~ u64(transmute(u32)v)) * 1099511628211 }
    for v in c.pos { h = mix(h, v) }
    for v in c.vel { h = mix(h, v) }
    for v in c.rot { h = mix(h, v) }
    for v in c.omega { h = mix(h, v) }
    h = mix(h, c.thrust)
    return h
}
