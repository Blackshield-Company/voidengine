package flight

// The flying, on the engine's flight model (src/core/flight3d.odin). Two
// courses:
//   Valley: take off from the runway, fly the eight rings down a winding
//           valley in order; the last one is the finish. Atmosphere mode
//           with the arcade assist on (T turns it off: the raw airframe).
//   Orbit:  a 6DOF craft in space, eight gates among the rocks, 4,000 km
//           from the world's origin: the floating origin keeps it exact.
// Win: through the finish. Lose: a crash (the ground, a hard landing, a
// rock) or the time limit. Sim is everything but drawing; one sim_step is
// one fixed 1/60 s frame.

import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

STEP :: f32(1) / 60

Course :: enum u8 { Valley, Orbit }

COURSE_NAMES := [Course]string{.Valley = "Valley run", .Orbit = "Orbit gates"}
TIME_LIMIT := [Course]f32{.Valley = 200, .Orbit = 180}

RINGS :: 8
RING_R :: f32(18)     // valley rings
GATE_R :: f32(26)     // orbit gates
SHIP_R :: f32(5)      // the craft against rocks
RUNWAY_Y :: f32(8)
RUNWAY_HALF :: [2]f32{15, 360} // x, z half sizes
RUNWAY_Z :: f32(60)   // its centre (it runs along z)
LEVEL_AT :: [3]f32{0, RUNWAY_Y, RUNWAY_Z} // the Level tab's origin: the middle of the runway (the valley only)
START_Z :: f32(380)   // the craft starts here, nose toward -z
ORBIT_AT :: [3]f64{4.2e6, 1.5e6, -3.1e6} // the orbit course in world metres

Ring :: struct {
    world:  [3]f64,
    normal: [3]f32, // the way through
    radius: f32,
}

Rock :: struct {
    world:  [3]f64,
    radius: f32,
}

Sim_Event :: enum u8 { Ring, Missed, Crash, Liftoff, Touchdown, Stall, Assist, Rebase, Win, Lose }

// What the player asks for this step (from the action map, or a pilot).
Sim_Input :: struct {
    pitch, roll, yaw: f32, // -1..1
    throttle: f32,         // -1..1: lower / raise the throttle
    strafe, lift: f32,     // space: sideways and up / down thrust
    brake:  bool,          // wheel brakes; space: reverse thrust
    flaps:  bool,          // press: flaps down / up
    assist: bool,          // press: arcade assist (valley) or flight assist (orbit) on / off
}

Sim :: struct {
    seed:     u64,
    course:   Course,
    craft:    ve.Fly_Craft,
    origin:   ve.Fly_Origin,
    hf:       ve.R3D_Heightfield,
    rings:    [RINGS]Ring,
    rocks:    [dynamic]Rock,
    next:     int,       // the ring to fly through
    side:     f32,       // which side of the next ring's plane the craft was on
    throttle: f32,
    flaps:    bool,
    assist:   bool,
    time:     f32,
    steps:    int,
    outcome:  ve.Game_Outcome,
    why:      string,
    events:   bit_set[Sim_Event],
    shift:    [3]f32,    // this step's floating-origin shift (the camera follows it)
    was_ground, was_stalled: bool,
    top_speed, max_g: f32,
    missed:   int,
}

// ---------------------------------------------------------------------------
// The valley
// ---------------------------------------------------------------------------

HF_SIZE :: 241
HF_SPACING :: f32(25)
HF_ORIGIN :: [2]f32{-3000, -5300}

// The valley floor's centre line: x as a function of z (the course runs to -z).
valley_x :: proc(z: f32) -> f32 {
    d := max(-z, 0)
    return 350 * math.sin(d / 1100) * smooth01(d / 600)
}

smooth01 :: proc(u: f32) -> f32 {
    v := clamp(u, 0, 1)
    return v * v * (3 - 2 * v)
}

// A cheap hash noise in -1..1 (value noise on a lattice, smoothed).
noise2 :: proc(x, z: f32, seed: u32) -> f32 {
    h :: proc(i, j: i32, seed: u32) -> f32 {
        n := u32(i) * 374761393 + u32(j) * 668265263 + seed * 2246822519
        n = (n ~ (n >> 13)) * 1274126177
        return f32(n & 0xffff) / 32767.5 - 1
    }
    xi, zi := i32(math.floor(x)), i32(math.floor(z))
    fx, fz := smooth01(x - f32(xi)), smooth01(z - f32(zi))
    a := math.lerp(h(xi, zi, seed), h(xi + 1, zi, seed), fx)
    b := math.lerp(h(xi, zi + 1, seed), h(xi + 1, zi + 1, seed), fx)
    return math.lerp(a, b, fz)
}

// The terrain: a winding valley floor, ridges either side, the runway flat.
terrain_height :: proc(x, z: f32) -> f32 {
    d := abs(x - valley_x(z))
    floor := RUNWAY_Y + noise2(x / 300, z / 300, 7) * 4
    walls := max(d - 170, 0)
    h := floor + walls * 0.42 + smooth01(walls / 400) * (noise2(x / 420, z / 420, 3) * 110 + 90)
    h += noise2(x / 90, z / 90, 11) * 6 * smooth01(walls / 60)
    // the runway's apron: flat, blended out over 60 m
    rx := max(abs(x) - RUNWAY_HALF.x - 25, 0)
    rz := max(abs(z - RUNWAY_Z) - RUNWAY_HALF.y - 25, 0)
    flat := 1 - smooth01(max(rx, rz) / 60)
    return math.lerp(h, RUNWAY_Y, flat)
}

valley_build :: proc(s: ^Sim) {
    s.hf = ve.r3d_heightfield_make(HF_SIZE, HF_SPACING, HF_ORIGIN)
    for j in 0 ..< HF_SIZE {
        for i in 0 ..< HF_SIZE {
            s.hf.heights[j * HF_SIZE + i] = terrain_height(HF_ORIGIN.x + f32(i) * HF_SPACING, HF_ORIGIN.y + f32(j) * HF_SPACING)
        }
    }
    ALT := [RINGS]f32{55, 75, 95, 85, 115, 100, 80, 65}
    for k in 0 ..< RINGS {
        z := -650 - f32(k) * 560
        x := valley_x(z)
        ground := ve.r3d_hf_height(&s.hf, x, z)
        // the way through: along the valley
        ahead := [3]f32{valley_x(z - 20) - x, 0, -20}
        s.rings[k] = {world = {f64(x), f64(ground + ALT[k]), f64(z)}, normal = linalg.normalize(ahead), radius = k == RINGS - 1 ? RING_R * 1.4 : RING_R}
    }
}

ground_proc :: proc(user: rawptr, x, z: f32) -> (h: f32, n: [3]f32) {
    hf := cast(^ve.R3D_Heightfield)user
    h, n = ve.r3d_hf_height(hf, x, z), ve.r3d_hf_normal(hf, x, z)
    // Level tab pieces are ground too: land on a flat top, crash into a side
    // (a craft cannot fly under one)
    if !ve.scene_level_empty(&studio_level) {
        lv := &studio_level
        from := [3]f32{x - LEVEL_AT.x, lv.hi.y + 1, z - LEVEL_AT.z}
        if t, up, hit := ve.r3d_raycast(&lv.col, from, {0, -1, 0}, lv.hi.y - lv.lo.y + 2, 0xffffffff); hit && from.y - t + LEVEL_AT.y > h { h, n = from.y - t + LEVEL_AT.y, up }
    }
    return
}

// ---------------------------------------------------------------------------
// The orbit course
// ---------------------------------------------------------------------------

// Rocks between the gates, never within reach of the straight lines from
// gate to gate (or the start): the seed moves them, the course stays flyable.
orbit_build :: proc(s: ^Sim) {
    s.origin = ve.Fly_Origin{offset = ORBIT_AT, threshold = 1000}
    dirs := [RINGS][3]f32{{0, 0, -1}, {0.35, 0.1, -1}, {0.5, 0.3, -0.8}, {0.2, 0.4, -1}, {-0.3, 0.15, -1}, {-0.5, -0.2, -0.8}, {-0.2, -0.35, -1}, {0.1, 0, -1}}
    p := [3]f64{}
    for k in 0 ..< RINGS {
        d := linalg.normalize(dirs[k])
        p += [3]f64{f64(d.x), f64(d.y), f64(d.z)} * 620
        s.rings[k] = {world = ORBIT_AT + p, normal = d, radius = k == RINGS - 1 ? GATE_R * 1.4 : GATE_R}
    }
    rng := s.seed * 0x9E3779B97F4A7C15 + 0x632BE59BD9B4E5
    rnd :: proc(r: ^u64) -> f32 {
        r^ = r^ * 6364136223846793005 + 1442695040888963407
        return f32(r^ >> 40) / f32(1 << 24)
    }
    tries := 0
    for len(s.rocks) < 40 && tries < 4000 {
        tries += 1
        // somewhere around the course's bounding box
        c := [3]f32{rnd(&rng) * 1600 - 800, rnd(&rng) * 1100 - 450, -rnd(&rng) * 5200 + 200}
        r := 14 + rnd(&rng) * 38
        clear_ := true
        prev := [3]f32{}
        for k in 0 ..< RINGS {
            g := local_of(&s.origin, s.rings[k].world)
            // distances are in the course frame (the origin offset is ORBIT_AT here)
            if seg_dist(c, prev, g) < r + 110 { clear_ = false; break }
            prev = g
        }
        if clear_ { append(&s.rocks, Rock{world = ORBIT_AT + {f64(c.x), f64(c.y), f64(c.z)}, radius = r}) }
    }
}

seg_dist :: proc(p, a, b: [3]f32) -> f32 {
    ab := b - a
    t := clamp(linalg.dot(p - a, ab) / max(linalg.dot(ab, ab), 1e-6), 0, 1)
    return linalg.length(p - (a + ab * t))
}

local_of :: proc(o: ^ve.Fly_Origin, w: [3]f64) -> [3]f32 { return ve.fly_origin_to_local(o, w) }

// ---------------------------------------------------------------------------
// The round
// ---------------------------------------------------------------------------

sim_init :: proc(s: ^Sim, seed: u64, course: Course) {
    s^ = {seed = seed, course = course, assist = true}
    switch course {
    case .Valley:
        valley_build(s)
        s.craft = ve.fly_craft_make(ve.fly_airframe_arcade(), {0, RUNWAY_Y, START_Z}, 0)
        s.craft.ground, s.craft.ground_user = ground_proc, &s.hf
        s.craft.assist = ve.fly_assist_arcade()
    case .Orbit:
        orbit_build(s)
        s.craft = ve.fly_craft_make(ve.fly_airframe_trainer(), {}, 0)
        s.craft.pos = {}
        ve.fly_set_mode(&s.craft, .Space)
        s.craft.space_assist = true
    }
    s.side = ring_side(s)
    s.was_ground = s.craft.on_ground
}

sim_destroy :: proc(s: ^Sim) {
    ve.r3d_heightfield_destroy(&s.hf)
    delete(s.rocks)
}

// The craft's side of the next ring's plane (+ before it).
ring_side :: proc(s: ^Sim) -> f32 {
    if s.next >= RINGS { return 0 }
    r := &s.rings[s.next]
    return -linalg.dot(s.craft.pos - local_of(&s.origin, r.world), r.normal)
}

controls_for :: proc(s: ^Sim, in_: Sim_Input) -> (ctl: ve.Fly_Controls) {
    ctl.pitch, ctl.roll, ctl.yaw = in_.pitch, in_.roll, in_.yaw
    ctl.throttle = s.throttle
    ctl.flaps = s.flaps ? 1 : 0
    ctl.brake = in_.brake ? 1 : 0
    if s.course == .Orbit {
        ctl.turn = {in_.pitch, in_.yaw, in_.roll}
        ctl.move = {in_.strafe, in_.lift, in_.brake ? -1 : s.throttle}
    }
    return
}

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    s.shift = {}
    if s.outcome != .None { return }
    s.steps += 1
    s.time += STEP
    c := &s.craft
    s.throttle = clamp(s.throttle + in_.throttle * 0.6 * STEP, 0, 1)
    if in_.flaps { s.flaps = !s.flaps }
    if in_.assist {
        s.assist = !s.assist
        c.assist.enabled = s.assist
        c.space_assist = s.assist
        s.events += {.Assist}
    }
    ve.fly_step(c, controls_for(s, in_), STEP)
    s.top_speed = max(s.top_speed, c.airspeed)
    if !c.on_ground { s.max_g = max(s.max_g, abs(c.g_load)) }
    if s.course == .Orbit {
        if shift, moved := ve.fly_origin_follow(&s.origin, c); moved { s.shift = shift; s.events += {.Rebase} }
        for &r in s.rocks {
            if linalg.length(c.pos - local_of(&s.origin, r.world)) < r.radius + SHIP_R { c.crashed, c.crash_reason = true, "hit a rock" }
        }
    } else {
        if c.on_ground != s.was_ground { s.events += {c.on_ground ? .Touchdown : .Liftoff} }
        if c.stalled && !s.was_stalled { s.events += {.Stall} }
        s.was_ground, s.was_stalled = c.on_ground, c.stalled
        // leaving the map is a crash into the hills
        if c.pos.x < HF_ORIGIN.x + 100 || c.pos.z < HF_ORIGIN.y + 100 || c.pos.x > HF_ORIGIN.x + f32(HF_SIZE - 1) * HF_SPACING - 100 {
            c.crashed, c.crash_reason = true, "flew off the map"
        }
    }
    // the next ring: crossing its plane inside the radius
    if s.next < RINGS {
        side := ring_side(s)
        if s.side > 0 && side <= 0 {
            r := &s.rings[s.next]
            off := c.pos - local_of(&s.origin, r.world)
            off -= r.normal * linalg.dot(off, r.normal)
            if linalg.length(off) <= r.radius {
                s.next += 1
                s.events += {.Ring}
                side = ring_side(s)
            } else {
                s.missed += 1
                s.events += {.Missed}
            }
        }
        s.side = side
    }
    switch {
    case c.crashed:
        s.outcome, s.why = .Lose, c.crash_reason
        s.events += {.Crash, .Lose}
    case s.next >= RINGS:
        s.outcome, s.why = .Win, "through the finish"
        s.events += {.Win}
    case s.time >= TIME_LIMIT[s.course]:
        s.outcome, s.why = .Lose, "out of time"
        s.events += {.Lose}
    }
}

// Invariants every step.
sim_check :: proc(s: ^Sim) -> (bool, string) {
    c := &s.craft
    for v in c.pos { if !(abs(v) < 1e5) { return false, "the craft's position blew up" } }
    for v in c.vel { if !(abs(v) < 1e4) { return false, "the craft's speed blew up" } }
    if abs(linalg.length(c.rot) - 1) > 1e-3 { return false, "the craft's rotation is not a unit quaternion" }
    if s.course == .Orbit && linalg.length(c.pos) > s.origin.threshold + 50 { return false, "the floating origin fell behind" }
    if s.course == .Valley && !c.crashed {
        h := ve.r3d_hf_height(&s.hf, c.pos.x, c.pos.z)
        if c.pos.y < h - 0.5 { return false, "the craft went under the ground" }
    }
    return true, ""
}

sim_hash :: proc(s: ^Sim) -> u64 {
    h := ve.fly_hash(&s.craft)
    h = (h ~ u64(s.next)) * 1099511628211
    h = (h ~ u64(s.steps)) * 1099511628211
    h = (h ~ u64(s.origin.rebases)) * 1099511628211
    return h
}

// ---------------------------------------------------------------------------
// Pilots (the headless check, the scripted input check and the shots)
// ---------------------------------------------------------------------------

Pilot :: struct {
    good: bool,
    ap:   ve.Fly_Autopilot,
    set:  bool,
}

// The good pilot flies the raw airframe (it turns the assist off first) with
// the engine's autopilot: take off, then heading and height for the next
// ring. In orbit it points the nose at the next gate with flight assist on.
// The bad pilot pushes the nose down from the start.
pilot_input :: proc(pl: ^Pilot, s: ^Sim) -> (in_: Sim_Input) {
    c := &s.craft
    if !pl.good {
        in_.pitch = -1
        in_.throttle = 1
        return
    }
    if s.course == .Orbit {
        if !s.assist { in_.assist = s.steps % 2 == 0; return }
        if s.next >= RINGS { return }
        r := &s.rings[s.next]
        // aim a little past the gate's centre, along its way through
        to := local_of(&s.origin, r.world) + r.normal * 40 - c.pos
        d := ve.r3d_quat_rotate(ve.r3d_quat_conj(c.rot), linalg.normalize(to)) // in the body frame
        in_.pitch = clamp(d.y * 3, -1, 1)
        in_.yaw = clamp(d.x * 3, -1, 1)
        in_.roll = 0
        aligned := -d.z
        want := aligned > 0.97 ? f32(0.7) : aligned > 0.8 ? f32(0.35) : f32(0.15)
        in_.throttle = clamp((want - s.throttle) * 20, -1, 1)
        return
    }
    if s.assist { in_.assist = s.steps % 2 == 0; return }
    if !pl.set { pl.ap = ve.fly_autopilot_make(60, 55); pl.ap.use_heading = true; pl.set = true }
    in_.throttle = 1
    if c.on_ground || c.pos.y < RUNWAY_Y + 20 {
        // the take-off roll: rotate to 8 degrees above 30 m/s
        if c.airspeed > 30 { in_.pitch = clamp((math.to_radians(f32(8)) - ve.fly_pitch(c)) * 4 - c.omega.x * 0.5, -1, 1) }
        return
    }
    if s.next >= RINGS { return }
    r := &s.rings[s.next]
    p := local_of(&s.origin, r.world)
    // through the ring: head for a point on its axis a little before it
    lead := p - r.normal * clamp(linalg.length((p - c.pos).xz) * 0.35 - 40, 0, 120)
    pl.ap.heading = math.atan2(lead.x - c.pos.x, -(lead.z - c.pos.z))
    pl.ap.altitude = p.y
    ctl := ve.fly_autopilot(&pl.ap, c, STEP)
    in_.pitch, in_.roll, in_.yaw = ctl.pitch, ctl.roll, ctl.yaw
    in_.throttle = clamp((ctl.throttle - s.throttle) * 20, -1, 1)
    return
}
