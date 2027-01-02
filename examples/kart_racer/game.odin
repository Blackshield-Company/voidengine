package kart_racer

// Simulation: a seeded closed track over a hill, six cars on the raycast
// vehicle (vehicle3d.odin). Car 0 is the player's when Race.player is 0; the
// others (and car 0 in AI-only races) drive themselves: pure pursuit toward a
// look-ahead point on the centre line, braking for the corners ahead from the
// grip limit (v = sqrt(mu g R)) scaled by a per-driver skill, swinging to the
// other side of a slower car to pass. Cars bump each other (circle push in
// the ground plane). Laps count from progress along the centre line, so
// cutting a corner or driving backwards does not count. Fixed 120 Hz,
// deterministic from the seed.

import "core:math"
import "core:math/linalg"
import "core:mem"
import ve "voidengine:core"

N_PTS :: 480
HILL :: f32(3.5) // m
HALF_W :: f32(7) // track half width, m
CARS :: 6
HZ :: 120
DT :: f32(1) / HZ
GROUND :: f32(150)
RECOVER_S :: f32(3) // off the track or upside down this long: back on the centre line
DNF_S :: f32(45)    // after the leader finishes, the rest have this long
MAX_HUMANS :: 4     // local split-screen players

Track :: struct {
    pts:    [N_PTS][2]f32, // centre line (x, z)
    s:      [N_PTS + 1]f32, // arc length at each point
    length: f32,
    max_v:  [N_PTS]f32, // grip-limited corner speed at each point
    hill:   [2]f32,
}

Car :: struct {
    v:         ve.R3D_Vehicle,
    skill:     f32,
    seg:       int, // nearest centre-line point
    laps:      int,
    lap_start: f32,
    best_lap:  f32,
    last_lap:  f32,
    finished:  f32, // race time at the finish (0 = running)
    off_track: int, // ticks with the car centre off the tarmac
    max_air:   f32,
    lane:      f32, // lateral offset from the centre line it aims for (+ = left), m
    recover_t: f32, // seconds off the track / upside down (player races)
    resets:    int,
}

// What the player's controls ask of car 0 this step (player_input in menus.odin).
Player_Input :: struct {
    shift_up, shift_down: bool, // the sim car's manual gearbox (presses)
    accel, decel: f32,  // 0..1: throttle; brake, then reverse when stopped
    steer:        f32,  // -1..1, positive = right
    handbrake:    bool,
    reset:        bool, // back on the track now
    camera:       bool, // next camera
}

Race_Event :: enum u8 { Bump, Lap, Finish, Reset, Offroad }

Race :: struct {
    track:     Track,
    world:     ve.R3D_Collision_World,
    cars:      [CARS]Car,
    t:         f32,
    bumps:     int,
    order:     [CARS]int,
    overtakes: int, // rank changes between running cars
    player:    int, // car driven by Player_Input, -1 = AI-only race
    pin:       Player_Input,
    humans:    int, // cars 0 ..< humans are driven by local players (pin, pins[1..]); 0 in AI-only races
    pins:      [MAX_HUMANS]Player_Input, // players 2..4 (player 1 is pin)
    wrong:     [MAX_HUMANS]bool,          // each local player's wrong-way warning
    pevents:   [MAX_HUMANS]bit_set[Race_Event], // each local player's events this step (rumble, HUD)
    laps:      int,
    leader_t:  f32, // race time the first car finished (0 = nobody yet)
    wrong_way: bool,
    events:    bit_set[Race_Event],
    sim:       bool, // car 0 (the player's) is the sim car (vehicle3d_sim: gears, tyre slip) instead of the kart
}

// The sim car's setup (engine vehicle setup file, docs/VEHICLES.md): the
// player's car when "Sim car" is picked on the title (C key there / --car sim).
SIM_CAR_JSON :: #load("data/sim_car.json", string)

// A car at pos facing yaw: the arcade kart, or for the player's seat in a sim
// race the sim car from data/sim_car.json (manual gears).
car_vehicle :: proc(r: ^Race, i: int, pos: [3]f32, yaw: f32) -> ve.R3D_Vehicle {
    if r.sim && i == 0 && r.player == 0 {
        v, errs := ve.r3d_vehicle_setup_parse(SIM_CAR_JSON, pos, yaw)
        assert(len(errs) == 0, "data/sim_car.json does not load")
        return v
    }
    return ve.r3d_vehicle_default(pos, yaw)
}

hill_h :: proc(t: ^Track, x, z: f32) -> f32 {
    d := linalg.length([2]f32{x, z} - t.hill)
    return HILL * math.exp(-(d * d) / (2 * 22 * 22))
}

track_make :: proc(t: ^Track, seed: u64) {
    rng := ve.rng_make(seed)
    a := ve.rng_range_f(&rng, 10, 18)
    b := ve.rng_range_f(&rng, 5, 10)
    pa := ve.rng_range_f(&rng, 0, math.TAU)
    pb := ve.rng_range_f(&rng, 0, math.TAU)
    for i in 0 ..< N_PTS {
        th := f32(i) / N_PTS * math.TAU
        r := 85 + a * math.sin(2 * th + pa) + b * math.cos(3 * th + pb)
        t.pts[i] = {math.cos(th) * r * 1.25, math.sin(th) * r * 0.8}
    }
    for i in 0 ..< N_PTS { t.s[i + 1] = t.s[i] + linalg.length(t.pts[(i + 1) % N_PTS] - t.pts[i]) }
    t.length = t.s[N_PTS]
    // radius of curvature from three points 8 apart, then speed limit
    for i in 0 ..< N_PTS {
        p0, p1, p2 := t.pts[(i - 8 + N_PTS) % N_PTS], t.pts[i], t.pts[(i + 8) % N_PTS]
        A, B, C := linalg.length(p1 - p0), linalg.length(p2 - p1), linalg.length(p2 - p0)
        cross := abs((p1.x - p0.x) * (p2.y - p0.y) - (p1.y - p0.y) * (p2.x - p0.x))
        R := cross > 1e-4 ? A * B * C / (2 * cross) : 1e4
        t.max_v[i] = min(math.sqrt(0.65 * 9.8 * R), 40) // under the tyre limit: pure pursuit lags and the car understeers
    }
    // the hill sits on the straightest stretch (a crest, not a banked corner), away from the start
    best := N_PTS / 3
    for i in N_PTS / 6 ..< N_PTS * 5 / 6 { if t.max_v[i] > t.max_v[best] { best = i } }
    t.hill = t.pts[best]
}

GROUND_STEP :: f32(4)

// Flat ground with the hill, as one triangle grid (render.odin draws the same grid).
ground_build :: proc(r: ^Race) {
    tris: [dynamic]ve.R3D_Tri
    n := int(2 * GROUND / GROUND_STEP)
    for j in 0 ..< n {
        for i in 0 ..< n {
            x0, z0 := -GROUND + f32(i) * GROUND_STEP, -GROUND + f32(j) * GROUND_STEP
            x1, z1 := x0 + GROUND_STEP, z0 + GROUND_STEP
            p := [4][3]f32{{x0, hill_h(&r.track, x0, z0), z0}, {x1, hill_h(&r.track, x1, z0), z0}, {x0, hill_h(&r.track, x0, z1), z1}, {x1, hill_h(&r.track, x1, z1), z1}}
            append(&tris, ve.r3d_tri_make(p[0], p[2], p[3], 1), ve.r3d_tri_make(p[0], p[3], p[1], 1))
        }
    }
    ve.r3d_world_add_mesh(&r.world, tris)
    ve.scene_level_collide(&studio_level, &r.world, 1)
}

xz :: proc(p: [3]f32) -> [2]f32 { return {p.x, p.z} }

track_left :: proc(t: ^Track, i: int) -> [2]f32 {
    d := linalg.normalize(t.pts[(i + 1) % N_PTS] - t.pts[i])
    return {d.y, -d.x}
}

// Signed distance from the centre line at point i (+ = left).
lateral :: proc(t: ^Track, p: [2]f32, i: int) -> f32 { return linalg.dot(p - t.pts[i], track_left(t, i)) }

nearest_seg :: proc(t: ^Track, p: [2]f32, hint: int) -> int {
    best, bd := hint, max(f32)
    for k in -20 ..= 40 { // search ahead of the last known point (and a little behind)
        i := (hint + k + N_PTS) % N_PTS
        if d := linalg.length2(t.pts[i] - p); d < bd { bd = d; best = i }
    }
    return best
}

// player: the car the player drives (0), or -1 for an AI-only race;
// humans: how many local players drive (cars 0 ..< humans, split screen).
race_make :: proc(r: ^Race, seed: u64, laps: int, player := -1, humans := 1, sim := false) {
    r.player = player
    r.sim = sim && player == 0 && humans <= 1
    r.humans = player >= 0 ? clamp(humans, 1, MAX_HUMANS) : 0
    r.laps = max(laps, 1)
    track_make(&r.track, seed)
    ground_build(r)
    rng := ve.rng_stream(seed, 7)
    t := &r.track
    for &c, i in r.cars {
        // two by two on the centre line behind the start
        row, col := i / 2, f32(i % 2) * 2 - 1
        k := N_PTS - 4 - row * 7
        gd := t.pts[(k + 1) % N_PTS] - t.pts[k]
        gf := linalg.normalize(gd)
        p := t.pts[k] + [2]f32{gf.y, -gf.x} * col * 2.5
        c.v = car_vehicle(r, i, {p.x, hill_h(t, p.x, p.y) + 0.7, p.y}, math.atan2(gd.x, gd.y))
        c.skill = 0.86 + 0.1 * ve.rng_f32(&rng)
        c.seg = nearest_seg(t, p, N_PTS - 10)
        c.laps = -1 // the grid is behind the line: crossing it starts lap 0
        r.order[i] = i
    }
}

race_destroy :: proc(r: ^Race) {
    ve.r3d_world_destroy(&r.world)
    r^ = {}
}

// The AI driver: sets c.v.steer / throttle / brake.
drive :: proc(r: ^Race, c: ^Car) {
    t := &r.track
    p := xz(c.v.pos)
    speed := ve.r3d_vehicle_speed(&c.v)
    look := 4 + speed * 0.3
    // look-ahead point along the centre line
    k := c.seg
    acc: f32 = 0
    for acc < look { acc += linalg.length(t.pts[(k + 1) % N_PTS] - t.pts[k]); k = (k + 1) % N_PTS }
    // overtaking: a slower car in our lane within reach ahead -> take the other side
    lane_goal: f32 = 0
    for &o in r.cars {
        if &o == c { continue }
        ds := t.s[o.seg] - t.s[c.seg]
        if ds < -t.length / 2 { ds += t.length } else if ds > t.length / 2 { ds -= t.length }
        if ds <= 0 || ds > 14 { continue }
        their := lateral(t, xz(o.v.pos), o.seg)
        if abs(their - c.lane) < 2.6 { lane_goal = their >= 0 ? -3 : 3; break }
    }
    step_l := 1.5 * DT
    c.lane += min(max(lane_goal - c.lane, -step_l), step_l)
    target := t.pts[k] + track_left(t, k) * c.lane
    fwd := xz(ve.r3d_vehicle_forward(&c.v))
    to := target - p
    // pure pursuit: curvature 2 sin(alpha) / L, steer = atan(wheelbase * curvature)
    alpha := math.atan2(fwd.x * to.y - fwd.y * to.x, linalg.dot(fwd, to))
    L := linalg.length(to)
    wb := c.v.cg_front + c.v.cg_rear
    steer := math.atan(wb * 2 * math.sin(alpha) / max(L, 1))
    if abs(alpha) > math.PI / 2 { steer = math.copy_sign(f32(1), alpha) } // target behind (spun): full lock toward it
    c.v.steer = min(max(-steer / c.v.max_steer, -1), 1) // alpha < 0 = target on the left (x-z cross product); positive steer = left
    // the slowest corner speed within braking distance
    want := f32(40)
    d: f32 = 0
    j := c.seg
    for d < 60 {
        brake_room := math.sqrt(t.max_v[j] * t.max_v[j] + 2 * 7 * d)
        want = min(want, brake_room)
        d += linalg.length(t.pts[(j + 1) % N_PTS] - t.pts[j])
        j = (j + 1) % N_PTS
    }
    want *= c.finished > 0 ? 0.55 : c.skill
    // recovery: wide of the tarmac or pointing the wrong way -> slow down and steer back
    if linalg.length(t.pts[c.seg] - p) > HALF_W * 0.7 { want = min(want, 12) }
    if abs(alpha) > math.PI / 2 { want = min(want, 5) }
    if speed < want { c.v.throttle = min((want - speed) * 0.6 + 0.3, 1); c.v.brake = 0 } else { c.v.throttle = 0; c.v.brake = min((speed - want) * 0.3, 1) }
}

// Steering is softened with speed so keys and sticks stay controllable at
// 40 m/s; the scripted pilot divides by the same factor.
steer_scale :: proc(speed: f32) -> f32 { return 1 - 0.55 * min(speed / 40, 1) }

// The player's controls on car c: throttle; brake while rolling forward, then
// reverse; throttle while rolling back brakes first.
apply_player :: proc(c: ^Car, pin: Player_Input) {
    v := &c.v
    v.steer = clamp(-pin.steer * steer_scale(ve.r3d_vehicle_speed(v)), -1, 1)
    if v.model == .Sim {
        // the sim car: throttle and brake pedals as they are, the handbrake locks the rear,
        // gears by press (stopped, brake picks reverse and throttle first: engine side)
        v.sim.shift_up, v.sim.shift_down = pin.shift_up, pin.shift_down
        v.sim.handbrake = pin.handbrake ? 1 : 0
        switch {
        case pin.decel > 0.05 && v.vx > 0.5: v.throttle, v.brake = 0, pin.decel     // braking
        case pin.decel > 0.05:               v.throttle, v.brake = -pin.decel, 0    // stopped: reverse
        case pin.accel > 0.02 && v.vx < -0.5: v.throttle, v.brake = 0, pin.accel    // rolling back: brake first
        case:                                v.throttle, v.brake = pin.accel, 0
        }
        return
    }
    switch {
    case pin.handbrake:
        v.throttle, v.brake = 0, 1
    case pin.decel > 0.05 && v.vx > 0.5:
        v.throttle, v.brake = 0, pin.decel
    case pin.decel > 0.05:
        v.throttle, v.brake = -pin.decel * 0.6, 0
    case pin.accel > 0.02 && v.vx < -0.5:
        v.throttle, v.brake = 0, pin.accel
    case:
        v.throttle, v.brake = pin.accel, 0
    }
}

// Put car c back on the centre line at its last progress, facing along the track.
reset_car :: proc(r: ^Race, c: ^Car) {
    t := &r.track
    k := c.seg
    p := t.pts[k]
    d := t.pts[(k + 1) % N_PTS] - p
    idx := 0
    for &o, j in r.cars { if &o == c { idx = j } }
    c.v = car_vehicle(r, idx, {p.x, hill_h(t, p.x, p.y) + 0.7, p.y}, math.atan2(d.x, d.y))
    c.lane = 0
    c.recover_t = 0
    c.resets += 1
}

step :: proc(r: ^Race) {
    r.t += DT
    r.pevents = {}
    r.wrong_way = false
    r.wrong = {}
    for &c, i in r.cars {
        if i < r.humans && c.finished == 0 {
            pin := i == 0 ? &r.pin : &r.pins[i]
            apply_player(&c, pin^)
            if pin.reset { reset_car(r, &c); r.pevents[i] += {.Reset} }
            pin.reset = false
        } else {
            drive(r, &c) // finished cars keep driving a slow cool-down lap instead of parking on the line
        }
        ve.r3d_vehicle_step(&c.v, &r.world, DT)
        ve.scene_level_push_vehicle(&studio_level, &c.v, 0.9)
        ground := hill_h(&r.track, c.v.pos.x, c.v.pos.z)
        c.max_air = max(c.max_air, c.v.pos.y - ground - c.v.rest_len - 0.2)
        prev := c.seg
        c.seg = nearest_seg(&r.track, xz(c.v.pos), c.seg)
        if linalg.length(r.track.pts[c.seg] - xz(c.v.pos)) > 3 * HALF_W { // lost: search the whole line
            for p, k in r.track.pts { if linalg.length2(p - xz(c.v.pos)) < linalg.length2(r.track.pts[c.seg] - xz(c.v.pos)) { c.seg = k } }
            if c.seg < N_PTS / 4 && prev > N_PTS * 3 / 4 || c.seg > N_PTS * 3 / 4 && prev < N_PTS / 4 { prev = c.seg } // no lap from a jump
        }
        off := linalg.length(r.track.pts[c.seg] - xz(c.v.pos)) > HALF_W
        if c.finished == 0 && off { c.off_track += 1 }
        // crossing point 0 forward = a lap
        if prev > N_PTS * 3 / 4 && c.seg < N_PTS / 4 {
            c.laps += 1
            if c.laps > 0 {
                lap := r.t - c.lap_start
                c.last_lap = lap
                c.best_lap = c.best_lap == 0 ? lap : min(c.best_lap, lap)
                if i < r.humans && c.laps < r.laps { r.pevents[i] += {.Lap} }
            }
            c.lap_start = r.t
        } else if prev < N_PTS / 4 && c.seg > N_PTS * 3 / 4 {
            c.laps -= 1 // backed over the line
        }
        if c.finished == 0 && c.laps >= r.laps {
            c.finished = r.t
            if r.leader_t == 0 { r.leader_t = r.t }
            if i < r.humans { r.pevents[i] += {.Finish} }
        }
        if r.player < 0 { continue }
        // player races: off the tarmac or upside down for RECOVER_S, back on the line
        upset := abs(c.v.roll) > 1.1 || abs(c.v.pitch) > 1.0 || c.v.grounded == 0
        far := linalg.length(r.track.pts[c.seg] - xz(c.v.pos)) > HALF_W + 2
        c.recover_t = far || upset ? c.recover_t + DT : 0
        if i < r.humans && far && c.finished == 0 { r.pevents[i] += {.Offroad} }
        if c.recover_t > RECOVER_S {
            reset_car(r, &c)
            if i < r.humans { r.pevents[i] += {.Reset} }
        }
        if i < r.humans && c.finished == 0 {
            k := c.seg
            dir := linalg.normalize(r.track.pts[(k + 1) % N_PTS] - r.track.pts[k])
            r.wrong[i] = linalg.dot(dir, xz(ve.r3d_vehicle_forward(&c.v))) < -0.3 && ve.r3d_vehicle_speed(&c.v) > 3
        }
    }
    // bumps: circle push, equal share, scrub a little speed
    for i in 0 ..< CARS {
        for j in i + 1 ..< CARS {
            a, b := &r.cars[i].v, &r.cars[j].v
            d := xz(b.pos) - xz(a.pos)
            l := linalg.length(d)
            if l < 2.2 && l > 1e-4 {
                push := d / l * (2.2 - l) * 0.5
                a.pos.x -= push.x; a.pos.z -= push.y
                b.pos.x += push.x; b.pos.z += push.y
                a.vx *= 0.995; b.vx *= 0.995
                r.bumps += 1
                if i < r.humans { r.pevents[i] += {.Bump} }
                if j < r.humans { r.pevents[j] += {.Bump} }
            }
        }
    }
    // player 1's events and warning are the race's (sound, the one-player HUD)
    if r.humans > 0 { r.events += r.pevents[0]; r.wrong_way = r.wrong[0] }
}

// f64: finished cars rank by time on a scale where f32 could not tell 0.2 s apart
progress :: proc(r: ^Race, i: int) -> f64 {
    c := &r.cars[i]
    if c.finished > 0 { return 1e9 - f64(c.finished) }
    return f64(c.laps) * f64(r.track.length) + f64(r.track.s[c.seg])
}

// 1-based race position of car i right now.
position_of :: proc(r: ^Race, i: int) -> int {
    n := 1
    me := progress(r, i)
    for j in 0 ..< CARS { if j != i && progress(r, j) > me { n += 1 } }
    return n
}

race_hash :: proc(r: ^Race) -> u64 {
    buf: [dynamic]u8
    defer delete(buf)
    for &c in r.cars { append(&buf, ..mem.ptr_to_bytes(&c.v.pos)); append(&buf, ..mem.ptr_to_bytes(&c.v.yaw)); append(&buf, ..mem.ptr_to_bytes(&c.finished)) }
    return ve.ser_hash(buf[:])
}

// Re-ranks the running field; every pair that swapped since the last check is an overtake.
count_overtakes :: proc(r: ^Race) {
    prev := r.order
    sort_order(r)
    if r.t < 5 { return } // the start sorts itself out
    for a in 0 ..< CARS {
        for b in a + 1 ..< CARS {
            ca, cb := prev[a], prev[b] // ca was ahead of cb
            if r.cars[ca].finished > 0 || r.cars[cb].finished > 0 { continue }
            for k in 0 ..< CARS { if r.order[k] == cb { r.overtakes += 1; break } else if r.order[k] == ca { break } }
        }
    }
}

// insertion sort by progress (descending), stable and allocation-free
sort_order :: proc(r: ^Race) {
    for i in 1 ..< CARS {
        for j := i; j > 0 && progress(r, r.order[j]) > progress(r, r.order[j - 1]); j -= 1 {
            r.order[j], r.order[j - 1] = r.order[j - 1], r.order[j]
        }
    }
}

// An AI-only race to the end (every car finished, or a time limit).
run :: proc(r: ^Race) {
    for r.t < f32(r.laps) * 60 + 60 {
        step(r)
        all := true
        for &c in r.cars { if c.finished == 0 { all = false } }
        if all { break }
        if int(r.t * HZ) % (HZ / 2) == 0 { count_overtakes(r) }
    }
    sort_order(r)
}
