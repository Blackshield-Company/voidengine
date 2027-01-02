package voidengine

// ============================================================================
// water3d: water bodies, the wave height query, buoyancy, a boat and
// swimming (genre Phase 8, docs/OPEN-WORLD.md).
//
// Bodies: an ocean (an endless plane at `level` with up to four directional
// sine waves), lakes (a rectangle at a level, a little chop) and rivers (a
// rectangle with a current). Waves are sums of sines, so the height at a
// point is exact (no inversion of a displaced grid) and the GPU water
// (gl3d_water.odin) evaluates the same function from the same parameters:
// what floats on the CPU sits on the surface that is drawn. Wave phases are
// taken in world coordinates (f64) and wrapped, so they stay smooth however
// far the floating origin has moved; water_origin_hook keeps the bodies'
// rectangles and the offset in step with world_origin_update.
//
// Buoyancy (Water_Buoy): a body carries columns (points on its local bottom,
// each standing for an area and a height); the submerged part of each column
// gives an upward force rho * g * volume at the column, plus drag on the
// column's velocity relative to the water (and its current) and angular
// damping, all scaled by how deep the body sits. An upright box settles at
// draft = mass / (rho * area). Applied as impulses before r3d_bodies_step.
//
// Boat (Water_Boat): a buoyant rigid body driven like R3D_Vehicle
// (throttle / brake / steer): a propeller at the stern pushes along the hull
// while in the water, a rudder turns it in proportion to the water flowing
// past, and the keel resists sideways motion.
//
// Swimming: r3d_kcc_swim_step wraps the on-foot controller: chest deep it
// swims (no gravity, floats with the head out, swim_speed, dive / rise),
// shallow it walks again.
// ============================================================================

import "core:math"
import "core:math/linalg"

WATER_RHO :: f32(1000) // kg / m^3
WATER_MAX_WAVES :: 4

Water_Kind :: enum u8 { Ocean, Lake, River }

Water_Wave :: struct {
    dir:        [2]f32, // travel direction (x, z), normalised on add
    amplitude:  f32,    // metres
    wavelength: f32,    // metres
    speed:      f32,    // m/s (0: deep-water speed sqrt(g * L / 2pi))
}

Water_Body :: struct {
    kind:    Water_Kind,
    level:   f32,      // rest height (world y = local y)
    rect:    [4]f32,   // lakes / rivers: local x0, z0, x1, z1 (follows rebases)
    flow:    [2]f32,   // river current, m/s (x, z)
    waves:   [WATER_MAX_WAVES]Water_Wave,
    n_waves: int,
    tint:    [3]f32,   // deep water colour (the GL view)
    clarity: f32,      // metres of visibility (the GL view's depth tint and underwater fog)
}

Water_World :: struct {
    bodies: [dynamic]Water_Body,
    time:   f64,       // seconds (water_step)
    offset: [2]f64,    // world x, z of local (0, 0) (water_origin_hook)
}

water_destroy :: proc(ww: ^Water_World) { delete(ww.bodies); ww^ = {} }

water_add_ocean :: proc(ww: ^Water_World, level: f32, waves: []Water_Wave = nil) -> int {
    b := Water_Body{kind = .Ocean, level = level, tint = {0.015, 0.07, 0.11}, clarity = 9}
    src := waves
    if src == nil { src = WATER_OCEAN_DEFAULT[:] }
    for w in src[:min(len(src), WATER_MAX_WAVES)] { water_body_add_wave(&b, w) }
    append(&ww.bodies, b)
    return len(ww.bodies) - 1
}

// A lake or river over a local rectangle (x0, z0, x1, z1).
water_add_volume :: proc(ww: ^Water_World, kind: Water_Kind, level: f32, rect: [4]f32, flow: [2]f32 = {}) -> int {
    b := Water_Body{kind = kind, level = level, rect = rect, flow = flow, tint = {0.03, 0.1, 0.09}, clarity = 6}
    water_body_add_wave(&b, {dir = {0.8, 0.6}, amplitude = 0.03, wavelength = 3.1})
    water_body_add_wave(&b, {dir = {-0.4, 0.9}, amplitude = 0.02, wavelength = 1.7})
    append(&ww.bodies, b)
    return len(ww.bodies) - 1
}

WATER_OCEAN_DEFAULT := [3]Water_Wave{
    {dir = {1, 0.25}, amplitude = 0.35, wavelength = 22},
    {dir = {0.6, -0.8}, amplitude = 0.18, wavelength = 9.5},
    {dir = {-0.3, 1}, amplitude = 0.08, wavelength = 4.3},
}

water_body_add_wave :: proc(b: ^Water_Body, w: Water_Wave) {
    if b.n_waves >= WATER_MAX_WAVES { return }
    ww := w
    l := linalg.length(ww.dir)
    ww.dir = l > 1e-6 ? ww.dir / l : {1, 0}
    if ww.wavelength <= 0 { ww.wavelength = 10 }
    if ww.speed <= 0 { ww.speed = math.sqrt(9.81 * ww.wavelength / math.TAU) }
    b.waves[b.n_waves] = ww
    b.n_waves += 1
}

water_step :: proc(ww: ^Water_World, dt: f32) { ww.time += f64(dt) }

// Floating origin: keep the rectangles local and the wave phases world-true.
water_origin_hook :: proc(shift: [3]f32, user: rawptr) {
    ww := (^Water_World)(user)
    ww.offset += {f64(shift.x), f64(shift.z)}
    for &b in ww.bodies {
        if b.kind != .Ocean { b.rect -= {shift.x, shift.z, shift.x, shift.z} }
    }
}

// The phase of wave w at local (x, z), from world coordinates in f64,
// wrapped to [0, 2pi) (the GL view gets the same per-wave phase base).
water_wave_phase :: proc "contextless" (ww: ^Water_World, w: ^Water_Wave, x, z: f32) -> f32 {
    k := math.TAU / f64(w.wavelength)
    wx := ww.offset.x + f64(x)
    wz := ww.offset.y + f64(z)
    p := k * (f64(w.dir.x) * wx + f64(w.dir.y) * wz - f64(w.speed) * ww.time)
    return f32(p - math.floor(p / math.TAU) * math.TAU)
}

// The base phase of wave i at local (0, 0) (the GL view adds k * dot(dir, local)).
water_wave_phase0 :: proc "contextless" (ww: ^Water_World, b: ^Water_Body, i: int) -> f32 {
    return water_wave_phase(ww, &b.waves[i], 0, 0)
}

@(private="file")
body_contains :: proc "contextless" (b: ^Water_Body, x, z: f32) -> bool {
    if b.kind == .Ocean { return true }
    return x >= b.rect[0] && x <= b.rect[2] && z >= b.rect[1] && z <= b.rect[3]
}

// Surface height of one body at local (x, z) and its slope (dh/dx, dh/dz).
water_body_height :: proc "contextless" (ww: ^Water_World, b: ^Water_Body, x, z: f32) -> (h: f32, slope: [2]f32) {
    h = b.level
    for i in 0 ..< b.n_waves {
        w := &b.waves[i]
        ph := water_wave_phase(ww, w, x, z)
        k := math.TAU / w.wavelength
        h += w.amplitude * math.sin(ph)
        c := w.amplitude * k * math.cos(ph)
        slope += {c * w.dir.x, c * w.dir.y}
    }
    return
}

// How fast the surface of one body rises at local (x, z) (m/s).
water_body_rise :: proc "contextless" (ww: ^Water_World, b: ^Water_Body, x, z: f32) -> (v: f32) {
    for i in 0 ..< b.n_waves {
        w := &b.waves[i]
        ph := water_wave_phase(ww, w, x, z)
        v -= w.amplitude * (math.TAU / w.wavelength) * w.speed * math.cos(ph)
    }
    return
}

Water_Sample :: struct {
    ok:     bool,     // over water
    body:   int,
    height: f32,      // surface y
    normal: [3]f32,
    flow:   [2]f32,   // current
}

// The water at local (x, z): the highest body containing the point (a lake
// above the sea wins inside its rectangle).
water_sample :: proc "contextless" (ww: ^Water_World, x, z: f32) -> (s: Water_Sample) {
    best := f32(0)
    for &b, i in ww.bodies {
        if !body_contains(&b, x, z) { continue }
        pri := b.kind == .Ocean ? -max(f32) : b.level
        if s.ok && pri <= best { continue }
        best = pri
        h, sl := water_body_height(ww, &b, x, z)
        s = {ok = true, body = i, height = h, normal = linalg.normalize([3]f32{-sl.x, 1, -sl.y}), flow = b.flow}
    }
    return
}

water_height :: proc "contextless" (ww: ^Water_World, x, z: f32) -> (h: f32, ok: bool) {
    s := water_sample(ww, x, z)
    return s.height, s.ok
}

// How deep local point p is under the surface (negative above it, or when
// there is no water).
water_depth :: proc "contextless" (ww: ^Water_World, p: [3]f32) -> f32 {
    s := water_sample(ww, p.x, p.z)
    if !s.ok { return -1e9 }
    return s.height - p.y
}

// ---------------------------------------------------------------------------
// Buoyancy

Water_Buoy :: struct {
    columns:   [dynamic][3]f32, // local points on the body's bottom
    area:      f32,             // m^2 per column
    height:    f32,             // column height (m): the hull's depth
    drag:      f32,             // linear drag per submerged m^3 (N s / m per m^3)
    heave:     f32,             // vertical damping against the surface's motion, N s / m per m^2 of wet column
    lat_drag:  f32,             // extra drag across the body's local x (a keel; 0 = drag)
    ang_damp:  f32,             // 1/s at full immersion
    // last application
    submerged: f32,             // m^3
    force:     f32,             // N up
    in_water:  int,             // columns touching water
}

water_buoy_destroy :: proc(b: ^Water_Buoy) { delete(b.columns); b^ = {} }

// Columns on an n x m grid under a box body of half extents `half`.
water_buoy_box :: proc(half: [3]f32, nx := 3, nz := 5) -> (b: Water_Buoy) {
    for j in 0 ..< nz {
        for i in 0 ..< nx {
            x := -half.x + (f32(i) + 0.5) / f32(nx) * 2 * half.x
            z := -half.z + (f32(j) + 0.5) / f32(nz) * 2 * half.z
            append(&b.columns, [3]f32{x, -half.y, z})
        }
    }
    b.area = 4 * half.x * half.z / f32(nx * nz)
    b.height = 2 * half.y
    b.drag = 600
    b.heave = 1500
    b.ang_damp = 1.2
    return
}

@(private="file")
water_inv_inertia_mul :: proc(b: ^R3D_Body, v: [3]f32) -> [3]f32 {
    if b.inv_mass == 0 { return {} }
    q := b.rot
    if q == {} { q = R3D_QUAT_IDENTITY }
    l := r3d_quat_rotate(r3d_quat_conj(q), v)
    return r3d_quat_rotate(q, l * b.inv_inertia)
}

// Buoyancy, drag and damping on body `bi` for one step (before r3d_bodies_step).
water_buoy_apply :: proc(ww: ^Water_World, bw: ^R3D_Body_World, bi: int, buoy: ^Water_Buoy, dt: f32, gravity: f32 = 9.81) {
    B := &bw.bodies[bi]
    buoy.submerged, buoy.force, buoy.in_water = 0, 0, 0
    if B.inv_mass == 0 || B.disabled { return }
    q := B.rot
    if q == {} { q = R3D_QUAT_IDENTITY }
    up := r3d_quat_rotate(q, {0, 1, 0})
    // the keel's sideways axis, horizontal (a rolling hull must not turn its
    // heave into a sideways push)
    sx := r3d_quat_rotate(q, {1, 0, 0})
    side := linalg.normalize([3]f32{sx.x, 0, sx.z} + {0, 0, 1e-6})
    fz := r3d_quat_rotate(q, {0, 0, 1})
    keel := linalg.normalize([3]f32{fz.x, 0, fz.z} + {1e-6, 0, 0})
    mass := 1 / B.inv_mass
    n := f32(len(buoy.columns))
    total_frac := f32(0)
    for c in buoy.columns {
        r := r3d_quat_rotate(q, c)
        p := B.pos + r
        s := water_sample(ww, p.x, p.z)
        if !s.ok { continue }
        // the column from its foot along the body's up axis: how much is under the surface
        dy := max(up.y, 0.2)
        sub := clamp((s.height - p.y) / dy, 0, buoy.height)
        if sub <= 0 { continue }
        buoy.in_water += 1
        vol := sub * buoy.area
        frac := sub / max(buoy.height, 1e-3)
        total_frac += frac
        buoy.submerged += vol
        f := [3]f32{0, WATER_RHO * gravity * vol, 0}
        buoy.force += f.y
        // drag on the column's velocity through the water
        vp := B.vel + linalg.cross(B.ang_vel, r) - {s.flow.x, 0, s.flow.y}
        fd := -vp * buoy.drag * vol
        if buoy.heave > 0 {
            rise := water_body_rise(ww, &ww.bodies[s.body], p.x, p.z)
            fd.y -= (vp.y - rise) * buoy.heave * buoy.area
        }
        if buoy.lat_drag > 0 {
            lat := linalg.dot(vp, side)
            fd -= side * lat * (buoy.lat_drag - buoy.drag) * vol
        }
        // keep the drag impulse below what stops the column's share of mass
        lim := mass / n / dt
        imp_d := fd * dt
        if linalg.length(fd) * dt > linalg.length(vp) * lim * dt { imp_d = -vp * lim * dt }
        imp := f * dt + imp_d
        // the force acts at the centre of the column's wet part (the centre
        // of buoyancy: a box stays upright while the metacentre is above its
        // centre of mass)
        rc := r + up * (sub * 0.5)
        // the drag along the keel acts on the hull's centre line (no yaw
        // from one side sitting deeper as it rolls)
        along := keel * linalg.dot(imp, keel)
        B.vel += imp * B.inv_mass
        B.ang_vel += water_inv_inertia_mul(B, linalg.cross(rc, imp - along))
    }
    if total_frac > 0 {
        k := clamp(buoy.ang_damp * (f32(buoy.in_water) / n) * dt, 0, 1)
        B.ang_vel *= 1 - k
        r3d_body_wake(B)
    }
}

// ---------------------------------------------------------------------------
// Boat

Water_Boat :: struct {
    body:      int,     // in the R3D_Body_World
    buoy:      Water_Buoy,
    half:      [3]f32,
    thrust:    f32,     // N at full throttle
    reverse:   f32,     // N at full brake (backwards)
    turn_rate: f32,     // rad/s at full steer once moving (the rudder)
    yaw_response: f32,  // 1/s: how fast the yaw rate follows the rudder (and holds the course)
    // inputs (the R3D_Vehicle convention)
    throttle, brake, steer: f32, // 0..1, 0..1, -1..1 (positive = left)
    // state
    speed:     f32,     // forward, m/s
    heading:   f32,     // yaw (forward = (sin, 0, cos), like R3D_Vehicle)
    prop_wet:  bool,
}

// A boat hull (a box) of mass kg at local pos, heading yaw.
water_boat_make :: proc(bw: ^R3D_Body_World, pos: [3]f32, yaw: f32, half: [3]f32 = {1.2, 0.6, 3.0}, mass: f32 = 1800) -> (b: Water_Boat) {
    rot := r3d_quat_axis_angle({0, 1, 0}, yaw)
    b.body = r3d_body_add_box(bw, pos, half, mass, rot)
    bw.bodies[b.body].friction = 0.4
    b.half = half
    b.buoy = water_buoy_box(half, 3, 6)
    b.buoy.drag = 260
    b.buoy.lat_drag = 2600
    b.buoy.ang_damp = 3.0
    b.thrust = mass * 2.6
    b.reverse = mass * 1.2
    b.turn_rate = 0.55
    b.yaw_response = 2.5
    return
}

water_boat_destroy :: proc(b: ^Water_Boat) { water_buoy_destroy(&b.buoy) }

water_boat_forward :: proc(bw: ^R3D_Body_World, b: ^Water_Boat) -> [3]f32 {
    q := bw.bodies[b.body].rot
    if q == {} { q = R3D_QUAT_IDENTITY }
    return r3d_quat_rotate(q, {0, 0, 1})
}

// One step of the boat's forces (then water_buoy_apply runs inside; call
// r3d_bodies_step afterwards).
water_boat_step :: proc(ww: ^Water_World, bw: ^R3D_Body_World, b: ^Water_Boat, dt: f32) {
    water_buoy_apply(ww, bw, b.body, &b.buoy, dt)
    B := &bw.bodies[b.body]
    q := B.rot
    if q == {} { q = R3D_QUAT_IDENTITY }
    fwd := r3d_quat_rotate(q, {0, 0, 1})
    up := r3d_quat_rotate(q, {0, 1, 0})
    flat := linalg.normalize([3]f32{fwd.x, 0, fwd.z} + {1e-6, 0, 0})
    b.heading = math.atan2(flat.x, flat.z)
    b.speed = linalg.dot(B.vel, flat)
    stern := r3d_quat_rotate(q, {0, -b.half.y, -b.half.z * 0.95})
    sp := B.pos + stern
    b.prop_wet = water_depth(ww, sp) > 0
    if !b.prop_wet || up.y < 0.3 { return }
    push := clamp(b.throttle, 0, 1) * b.thrust - clamp(b.brake, 0, 1) * b.reverse
    B.vel += flat * push * dt * B.inv_mass
    // the rudder: water flowing past it turns the hull; with the rudder
    // centred it holds the course against the waves (the yaw rate follows
    // the rudder's rate, which needs way on: none when stopped)
    way := clamp(abs(b.speed) / 3, 0, 1) * math.sign(b.speed + 0.01)
    target := clamp(b.steer, -1, 1) * b.turn_rate * way
    k := clamp(b.yaw_response * dt * max(abs(way), 0.3), 0, 1)
    B.ang_vel.y += (target - B.ang_vel.y) * k
}

// A helm for a course (AI boats, autopilots, tests): the steer that turns
// the boat toward `heading` (rad, the boat's convention) and holds it there
// against the waves.
water_boat_steer_to :: proc(b: ^Water_Boat, heading: f32, gain: f32 = 2.5) -> f32 {
    e := heading - b.heading
    for e > math.PI { e -= math.TAU }
    for e < -math.PI { e += math.TAU }
    return clamp(e * gain, -1, 1)
}

// ---------------------------------------------------------------------------
// Swimming (the on-foot controller, kcc3d.odin)

KCC_SWIM_ENTER :: f32(1.25) // feet this far under the surface: swim
KCC_SWIM_LEAVE :: f32(1.0)  // ... and walk again above this
KCC_SWIM_FLOAT :: f32(1.4)  // swimming feet float this far under the surface (head out)

// One step on foot with water: wish is the r3d_kcc_wish velocity; rise is
// -1..1 (dive / surface). Returns whether the character swims this step.
// The water at the feet comes from ww (nil: never swims).
r3d_kcc_swim_step :: proc(k: ^R3D_Kcc, w: ^R3D_Collision_World, ww: ^Water_World, wish: [3]f32, rise: f32, dt: f32) -> bool {
    depth := f32(-1e9)
    flow := [2]f32{}
    if ww != nil {
        s := water_sample(ww, k.pos.x, k.pos.z)
        if s.ok { depth = s.height - k.pos.y; flow = s.flow }
    }
    if !k.swimming && depth > KCC_SWIM_ENTER { k.swimming = true; k.swim_entries += 1 }
    if k.swimming && depth < KCC_SWIM_LEAVE { k.swimming = false }
    if !k.swimming {
        r3d_kcc_step(k, w, wish, dt)
        return false
    }
    // swimming: no gravity, float with the head out, swim speed, the current carries
    sp := k.swim_speed > 0 ? k.swim_speed : 2.2
    hw := [3]f32{wish.x, 0, wish.z}
    if l := linalg.length(hw); l > sp { hw *= sp / l }
    hw += {flow.x, 0, flow.y}
    target := depth - KCC_SWIM_FLOAT // > 0: the feet are deeper than floating
    k.vel.y = clamp(target * 2.5, -1.5, 1.5) + clamp(rise, -1, 1) * 1.4
    g, snap := k.gravity, k.snap_len
    k.gravity, k.snap_len = 0, 0
    k.jump_buffer_s = 0
    r3d_kcc_step(k, w, hw, dt)
    k.gravity, k.snap_len = g, snap
    k.on_floor = false
    k.swim_s += dt
    return true
}
