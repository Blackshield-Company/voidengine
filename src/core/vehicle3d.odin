package voidengine

// ============================================================================
// vehicle3d — a raycast vehicle for racing / driving (G4): four suspension
// rays into the collision world (spring + damper per wheel, so the body
// rides, pitches and rolls over the ground), and a planar "bicycle" tyre
// model for the handling: linear cornering stiffness saturating at mu * load
// per axle, engine force, brakes, aerodynamic drag and rolling resistance.
// Steering follows Ackermann geometry at low speed (turn radius ~ wheelbase /
// tan(steer)) and grip-limited understeer at high speed. This arcade model
// (no wheel spin, no gearbox) is the default; model = .Sim switches the planar
// part to vehicle3d_sim.odin (drivetrain, gearbox, differential, tyre curves,
// aero). Deterministic fixed step.
// ============================================================================

import "core:math"
import "core:math/linalg"

R3D_Vehicle :: struct {
    // tuning
    mass, yaw_inertia:     f32,
    cg_front, cg_rear:     f32, // CG to front / rear axle (wheelbase = sum)
    half_track:            f32,
    cg_height:             f32, // chassis origin above the ground at rest
    corner_stiff_f, corner_stiff_r: f32, // N/rad per axle
    mu:                    f32,
    engine_force, brake_force: f32,
    drag, rolling:         f32,
    max_steer:             f32, // rad
    spring, damper:        f32, // per wheel, N/m and N s/m
    rest_len, max_len:     f32, // suspension ray: rest and maximum length below the chassis
    mask:                  u32,
    // state
    pos:                   [3]f32, // chassis origin
    yaw:                   f32,    // heading: forward = (sin yaw, 0, cos yaw)
    vx, vy:                f32,    // forward / lateral (left) speed, m/s
    vz:                    f32,    // vertical speed
    yaw_rate:              f32,
    pitch, roll:           f32,    // visual, from the wheel contacts
    compress:              [4]f32, // per wheel (FL, FR, RL, RR), m
    grounded:              int,    // wheels touching
    // inputs (set each step)
    throttle, brake, steer: f32, // throttle 0..1 (negative = reverse), brake 0..1, steer -1..1 (positive = left)
    // simulation model (vehicle3d_sim.odin; .Arcade ignores it)
    model:                 R3D_Vehicle_Model,
    sim:                   R3D_Vehicle_Sim,
}

r3d_vehicle_default :: proc(pos: [3]f32, yaw: f32 = 0) -> R3D_Vehicle {
    return {
        mass = 1200, yaw_inertia = 1500,
        cg_front = 1.2, cg_rear = 1.4, half_track = 0.8, cg_height = 0.6,
        corner_stiff_f = 80000, corner_stiff_r = 90000, mu = 1.0,
        engine_force = 6000, brake_force = 12000,
        drag = 0.43, rolling = 13,
        max_steer = 0.55,
        spring = 35000, damper = 3500, rest_len = 0.6, max_len = 0.9,
        mask = 0xffffffff,
        pos = pos, yaw = yaw,
    }
}

r3d_vehicle_forward :: proc "contextless" (v: ^R3D_Vehicle) -> [3]f32 { return {math.sin(v.yaw), 0, math.cos(v.yaw)} }
r3d_vehicle_left    :: proc "contextless" (v: ^R3D_Vehicle) -> [3]f32 { return {math.cos(v.yaw), 0, -math.sin(v.yaw)} }
r3d_vehicle_speed   :: proc "contextless" (v: ^R3D_Vehicle) -> f32 { return math.sqrt(v.vx * v.vx + v.vy * v.vy) }

r3d_vehicle_step :: proc(v: ^R3D_Vehicle, w: ^R3D_Collision_World, dt: f32, gravity: f32 = 9.8) {
    fwd := r3d_vehicle_forward(v)
    left := r3d_vehicle_left(v)
    // --- suspension: one ray per wheel from the chassis down
    offs := [4][2]f32{{v.cg_front, v.half_track}, {v.cg_front, -v.half_track}, {-v.cg_rear, v.half_track}, {-v.cg_rear, -v.half_track}}
    fz: f32
    v.grounded = 0
    load: [4]f32
    hit_y: [4]f32
    // the ray origins follow the chassis pitch / roll from the last contacts, so on a slope every
    // wheel keeps its share of the load (a level chassis would hang the downhill axle in the air
    // and lose its grip: no steering downhill)
    tp, tr := math.tan(v.pitch), math.tan(v.roll)
    for o, i in offs {
        origin := v.pos + fwd * o.x + left * o.y + {0, o.x * tp + o.y * tr, 0}
        t, _, hit := r3d_raycast(w, origin, {0, -1, 0}, v.max_len, v.mask)
        if !hit { hit_y[i] = origin.y - v.max_len; v.compress[i] = 0; continue }
        c := v.rest_len - t
        rate := (c - v.compress[i]) / dt
        v.compress[i] = c
        f := max(v.spring * c + v.damper * rate, 0)
        load[i] = f
        fz += f
        hit_y[i] = origin.y - t
        v.grounded += 1
    }
    v.vz += (fz / v.mass - gravity) * dt
    // pitch / roll from the contact heights (visual)
    front := (hit_y[0] + hit_y[1]) * 0.5; rear := (hit_y[2] + hit_y[3]) * 0.5
    lft := (hit_y[0] + hit_y[2]) * 0.5; rgt := (hit_y[1] + hit_y[3]) * 0.5
    if v.grounded > 0 {
        v.pitch = math.atan2(front - rear, v.cg_front + v.cg_rear)
        v.roll = math.atan2(lft - rgt, 2 * v.half_track)
    }
    if v.model == .Sim {
        wpos: [4][3]f32
        for o, i in offs { wpos[i] = v.pos + fwd * o.x + left * o.y; wpos[i].y = hit_y[i] }
        vehicle_sim_planar(v, load, wpos, dt, gravity)
        return
    }
    // --- planar tyre model (only with wheels on the ground)
    nf := load[0] + load[1]
    nr := load[2] + load[3]
    delta := clamp(v.steer, -1, 1) * v.max_steer
    fx: f32 = 0
    fyf, fyr: f32
    if v.grounded > 0 {
        vxs := max(abs(v.vx), 1.0) // low-speed regularisation of the slip angles
        sgn: f32 = v.vx >= 0 ? 1 : -1
        slip_f := math.atan2(v.vy + v.cg_front * v.yaw_rate, vxs) - delta * sgn
        slip_r := math.atan2(v.vy - v.cg_rear * v.yaw_rate, vxs)
        fyf = clamp(-v.corner_stiff_f * slip_f, -v.mu * nf, v.mu * nf)
        fyr = clamp(-v.corner_stiff_r * slip_r, -v.mu * nr, v.mu * nr)
        fx = v.throttle * v.engine_force
        if v.brake > 0 && abs(v.vx) > 0.01 { fx -= sgn * min(v.brake * v.brake_force, abs(v.vx) * v.mass / dt) }
        fx -= v.drag * v.vx * abs(v.vx) + v.rolling * v.vx
    }
    // body-frame accelerations (vy is to the left, yaw_rate positive = turning left)
    ax := (fx - fyf * math.sin(delta)) / v.mass + v.vy * v.yaw_rate
    ay := (fyf * math.cos(delta) + fyr) / v.mass - v.vx * v.yaw_rate
    v.vx += ax * dt
    v.vy += ay * dt
    if v.grounded > 0 {
        v.yaw_rate += (v.cg_front * fyf * math.cos(delta) - v.cg_rear * fyr) / v.yaw_inertia * dt
        // at a crawl the slip model is stiff: follow the kinematic yaw rate directly
        if abs(v.vx) < 1 { v.yaw_rate = v.vx * math.tan(delta) / (v.cg_front + v.cg_rear); v.vy *= 0.5 }
    }
    v.yaw += v.yaw_rate * dt
    fwd = r3d_vehicle_forward(v)
    left = r3d_vehicle_left(v)
    v.pos += (fwd * v.vx + left * v.vy) * dt
    v.pos.y += v.vz * dt
}
