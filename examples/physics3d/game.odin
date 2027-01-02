package physics3d

// Simulation on the engine's rigid bodies (rigid3d + rigid3d_shapes), fixed
// 60 Hz step, deterministic. Two scenes share one Scene type:
//   - the demo scene (scene_init): a tower of crates, a pyramid, a log pile
//     and loose stones on a triangle-mesh floor, a heavy ball thrown into the
//     tower two seconds in. `--check` proves stacking, sleeping, toppling and
//     bit-for-bit reruns on it.
//   - the game levels (level_build): a launcher, a raised stand built from
//     static boxes, crates, logs and target blocks. Sim is the game: aim, charge,
//     launch a heavy ball, wait for the pile to settle, count the targets down.

import "core:hash"
import "core:math"
import "core:math/linalg"
import "core:mem"
import ve "voidengine:core"

STEP :: f32(1) / 60
THROW_AT :: 2.0 // seconds (demo scene)
CRATE :: f32(0.25) // half size (demo scene)
LOG_R, LOG_H :: f32(0.14), f32(0.9)
BALL_R :: f32(0.3)
BALL_MASS :: f32(40)

Kind :: enum { Crate, Log, Ball, Stone, Target, Rock, Statue, Plank, Door, Wheel, Pin }

// A static box of level geometry (collision triangles + drawn as a scaled cube).
Box :: struct { lo, hi: [3]f32 }

Scene :: struct {
    world:  ve.R3D_Collision_World,
    bodies: ve.R3D_Body_World,
    kinds:  [dynamic]Kind,
    boxes:  [dynamic]Box, // static level geometry over the floor
    tower:  [8]int,
    time:   f32,
    thrown: bool,
    // genre Phase 4: the gate yard level and the lab scenes
    pit:      int,     // trigger index of the pit behind the stand (-1)
    pit_glow: f32,     // 1 when a target just fell in, fading
    pit_count: int,    // targets that fell in
    lab:      string,  // "" or the lab scene's name
    trail:    [dynamic][4]f32, // ccd lab: x, y, z and 1 = swept ball, 0 = plain ball
    seesaw, gate: int, // joint indices (-1)
}

floor_tris :: proc(tris: ^[dynamic]ve.R3D_Tri, half: f32) {
    for x := -half; x < half; x += 4 {
        for z := -half; z < half; z += 4 {
            append(tris, ve.r3d_tri_make({x, 0, z}, {x, 0, z + 4}, {x + 4, 0, z + 4}, 1),
                         ve.r3d_tri_make({x, 0, z}, {x + 4, 0, z + 4}, {x + 4, 0, z}, 1))
        }
    }
}

box_tris :: proc(tris: ^[dynamic]ve.R3D_Tri, b: Box) {
    l, h := b.lo, b.hi
    v := [8][3]f32{{l.x, l.y, l.z}, {h.x, l.y, l.z}, {h.x, l.y, h.z}, {l.x, l.y, h.z}, {l.x, h.y, l.z}, {h.x, h.y, l.z}, {h.x, h.y, h.z}, {l.x, h.y, h.z}}
    faces := [5][4]int{{4, 7, 6, 5}, {0, 1, 5, 4}, {1, 2, 6, 5}, {2, 3, 7, 6}, {3, 0, 4, 7}} // top and sides, wound outward
    for f in faces {
        append(tris, ve.r3d_tri_make(v[f[0]], v[f[1]], v[f[2]], 1), ve.r3d_tri_make(v[f[0]], v[f[2]], v[f[3]], 1))
    }
}

// The collision world of a level: the floor and the static boxes.
level_world :: proc(sc: ^Scene) {
    tris: [dynamic]ve.R3D_Tri
    floor_tris(&tris, 60)
    for b in sc.boxes { box_tris(&tris, b) }
    ve.r3d_world_add_mesh(&sc.world, tris)
    ve.scene_level_collide(&studio_level, &sc.world, 1)
}

// A copy of a level scene to try a shot on (the scripted player).
scene_clone :: proc(src: ^Scene) -> (c: Scene) {
    c.bodies = ve.r3d_bodies_clone(&src.bodies) // hulls, compounds, joints, triggers too
    c.kinds = clone_dyn(src.kinds)
    c.pit, c.seesaw, c.gate = src.pit, src.seesaw, src.gate
    c.boxes = clone_dyn(src.boxes)
    c.time, c.thrown = src.time, src.thrown
    level_world(&c)
    return
}

clone_dyn :: proc(a: [dynamic]$T) -> (b: [dynamic]T) {
    b = make([dynamic]T, len(a))
    copy(b[:], a[:])
    return
}

// Bodies that fell off the edge of the world stop there (no endless fall).
park_fallen :: proc(sc: ^Scene) {
    for &b in sc.bodies.bodies {
        if b.pos.y < KILL_Y && !b.sleeping {
            b.vel, b.ang_vel = {}, {}
            b.pos.y = KILL_Y
            b.sleeping = true
        }
    }
}

scene_add :: proc(s: ^Scene, k: Kind, i: int) -> int { append(&s.kinds, k); return i }

// The demo scene (`--check`, `--at`): unchanged from the rigid-body sample.
scene_init :: proc(s: ^Scene) {
    // the floor: a 40 x 40 m grid of triangles (the collision world owns them)
    tris: [dynamic]ve.R3D_Tri
    floor_tris(&tris, 20)
    ve.r3d_world_add_mesh(&s.world, tris)
    ve.r3d_bodies_init(&s.bodies)
    for i in 0 ..< 8 {
        s.tower[i] = scene_add(s, .Crate, ve.r3d_body_add_box(&s.bodies, {-1.5, CRATE + f32(i) * 2 * CRATE, 0}, {CRATE, CRATE, CRATE}, 6))
    }
    for row in 0 ..< 4 {
        for k in 0 ..< 4 - row {
            x := 1.2 + f32(k) * 2.04 * CRATE + f32(row) * 1.02 * CRATE
            scene_add(s, .Crate, ve.r3d_body_add_box(&s.bodies, {x, CRATE + f32(row) * 2 * CRATE, -1.6}, {CRATE, CRATE, CRATE}, 6))
        }
    }
    along_x := ve.r3d_quat_axis_angle({0, 0, 1}, math.PI / 2)
    for i in 0 ..< 3 {
        scene_add(s, .Log, ve.r3d_body_add_capsule(&s.bodies, {1.6, LOG_R, 1.2 + f32(i) * 2.02 * LOG_R}, LOG_R, LOG_H, 25, rot = along_x))
    }
    for i in 0 ..< 2 {
        scene_add(s, .Log, ve.r3d_body_add_capsule(&s.bodies, {1.6, LOG_R * 2.75, 1.2 + LOG_R * 1.01 + f32(i) * 2.02 * LOG_R}, LOG_R, LOG_H, 25, rot = along_x))
    }
    for i in 0 ..< 4 {
        a := f32(i) * 1.7
        scene_add(s, .Stone, ve.r3d_body_add(&s.bodies, {-3.5 + math.cos(a) * 0.8, 0.6 + f32(i) * 0.5, 1.8 + math.sin(a) * 0.8}, 0.12, 3))
    }
}

scene_destroy :: proc(s: ^Scene) {
    ve.r3d_bodies_destroy(&s.bodies)
    ve.r3d_world_destroy(&s.world)
    delete(s.kinds)
    delete(s.boxes)
    delete(s.trail)
    s^ = {}
    s.pit, s.seesaw, s.gate = -1, -1, -1
}

throw_ball :: proc(s: ^Scene, from, vel: [3]f32) -> int {
    i := ve.r3d_body_add(&s.bodies, from, BALL_R, BALL_MASS, vel = vel)
    s.bodies.bodies[i].restitution = 0.2
    append(&s.kinds, Kind.Ball)
    return i
}

scene_step :: proc(s: ^Scene) {
    if !s.thrown && s.time >= THROW_AT {
        // at the tower's upper half, from the left
        throw_ball(s, {-8, 1.5, 0.05}, {13, 2.2, 0})
        s.thrown = true
    }
    ve.r3d_bodies_step(&s.bodies, &s.world, STEP)
    s.time += STEP
}

scene_hash :: proc(s: ^Scene, h0: u64 = 0) -> u64 {
    h := h0
    for &b in s.bodies.bodies {
        h = hash.fnv64a(mem.ptr_to_bytes(&b.pos), h)
        h = hash.fnv64a(mem.ptr_to_bytes(&b.rot), h)
    }
    return h
}

// ---------------------------------------------------------------------------
// The game: levels, launcher, shots
// ---------------------------------------------------------------------------

B :: f32(0.3)                    // block half size (crates and targets)
LAUNCHER :: [3]f32{-6, 1.0, 0}   // the barrel's pivot
BARREL :: f32(1.1)               // pivot to muzzle
STAND_LO :: [2]f32{6.6, -1.8}    // the stand's footprint (x, z): small, so a block knocked off it falls
STAND_HI :: [2]f32{9.8, 1.8}
STAND_TOP :: f32(1.5)
SHOTS :: 4
MIN_SPEED, MAX_SPEED :: f32(5), f32(20) // m/s at power 0 and 1
CHARGE_STEPS :: 72              // steps from empty to full power (1.2 s)
CHARGE :: f32(1) / CHARGE_STEPS  // power gained per held step
YAW_RATE, PITCH_RATE :: f32(0.8), f32(0.6) // rad/s at full stick
YAW_MAX :: f32(0.6)
PITCH_MIN, PITCH_MAX :: f32(-0.05), f32(1.25)
SETTLE_MIN, SETTLE_MAX :: f32(0.8), f32(4) // seconds after a launch before the count
KILL_Y :: f32(-3)               // below the floor: parked (off the edge of the world)
CLEAR_PAUSE :: f32(1.5)          // seconds the "level clear" banner holds

Level_Def :: struct {
    name:  string,
    stand: f32, // a target is down when it falls below this height or leaves the footprint
}

LEVELS := [?]Level_Def{
    {name = "The tower", stand = STAND_TOP},
    {name = "Over the wall", stand = STAND_TOP},
    {name = "The ledge", stand = 2.5},
    {name = "The gate yard", stand = STAND_TOP},
}

PIT_AT :: [3]f32{11.2, 0.6, 0}   // the pit behind the stand (a trigger zone)
PIT_HALF :: [3]f32{1.0, 0.6, 2.2}

// A rock: a convex hull of points jittered on an ellipsoid (seeded).
rock_points :: proc(r: ^ve.Rng, size: [3]f32) -> (p: [14][3]f32) {
    dirs := [14][3]f32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1},
                       {0.6, 0.6, 0.6}, {-0.6, 0.6, 0.6}, {0.6, -0.6, 0.6}, {-0.6, -0.6, 0.6},
                       {0.6, 0.6, -0.6}, {-0.6, 0.6, -0.6}, {0.6, -0.6, -0.6}, {-0.6, -0.6, -0.6}}
    for d, i in dirs { p[i] = d * size * ve.rng_range_f(r, 0.85, 1.1) }
    p[3].y = -size.y // a flat-ish base so it can stand
    return
}

Phase :: enum u8 { Aim, Flight, Clear, Over }

Sim_Event :: enum u8 { Launch, Impact, Target_Down, Level_Clear, Win, Lose, Restart, Pit }

Sim :: struct {
    scene:      Scene,
    seed:       u64,
    level:      int,
    phase:      Phase,
    yaw, pitch: f32,
    power:      f32,
    charging:   bool,
    shots_left: int,
    targets:    [dynamic]int, // body indices of this level's targets
    down:       [dynamic]bool,
    ball:       int,          // the ball in flight (-1)
    ball_speed: f32,          // last step's ball speed (impact sound)
    flight_t:   f32,
    clear_t:    f32,
    outcome:    ve.Game_Outcome,
    steps:      int,
    shots_fired, targets_down: int, // whole run
    events:     bit_set[Sim_Event],
}

Player_Input :: struct {
    aim:     [2]f32, // yaw rate, pitch rate (1 = the full stick rate; the mouse may go to 4)
    fire:    bool,   // held: charge; let go: launch
    restart: bool,   // pressed: this level again with all its shots
}

level_build :: proc(s: ^Sim) {
    sc := &s.scene
    scene_destroy(sc)
    clear(&s.targets)
    clear(&s.down)
    ve.r3d_bodies_init(&sc.bodies)
    // a little seeded jitter of where each pile stands (whole piles move together)
    rng := ve.rng_make(s.seed * 31 + u64(s.level) + 1)
    jit :: proc(r: ^ve.Rng) -> [3]f32 { return {ve.rng_range_f(r, -0.06, 0.06), 0, ve.rng_range_f(r, -0.12, 0.12)} }
    append(&sc.boxes, Box{{STAND_LO.x, 0, STAND_LO.y}, {STAND_HI.x, STAND_TOP, STAND_HI.y}})
    append(&sc.boxes, Box{{LAUNCHER.x - 0.6, 0, -0.6}, {LAUNCHER.x + 0.6, LAUNCHER.y - 0.35, 0.6}}) // the launcher's plinth
    block :: proc(s: ^Sim, k: Kind, p: [3]f32) {
        i := ve.r3d_body_add_box(&s.scene.bodies, p, {B, B, B}, k == .Target ? 4 : 8)
        scene_add(&s.scene, k, i)
        if k == .Target { append(&s.targets, i); append(&s.down, false) }
    }
    top := STAND_TOP
    switch s.level {
    case 0: // a tower with two targets in it, one more beside it behind a crate
        o := [3]f32{8.5, 0, -0.2} + jit(&rng)
        kinds := [5]Kind{.Crate, .Crate, .Target, .Crate, .Target}
        for k, i in kinds { block(s, k, o + {0, top + B + f32(i) * 2 * B * 1.001, 0}) }
        o2 := [3]f32{9.3, 0, 1.0} + jit(&rng)
        block(s, .Crate, o2 + {-0.75, top + B, 0})
        block(s, .Target, o2 + {0, top + B, 0})
    case 1: // a pyramid behind a wall: the shot has to lob over it
        append(&sc.boxes, Box{{STAND_LO.x, STAND_TOP, STAND_LO.y}, {STAND_LO.x + 0.4, STAND_TOP + 1.1, STAND_HI.y}})
        o := [3]f32{8.9, 0, 0} + jit(&rng)
        rows := [3][3]Kind{{.Crate, .Crate, .Crate}, {.Target, .Crate, {}}, {.Target, {}, {}}}
        for row in 0 ..< 3 {
            for k in 0 ..< 3 - row {
                z := (f32(k) - f32(2 - row) / 2) * 2 * B * 1.02
                block(s, rows[row][k], o + {0, top + B + f32(row) * 2 * B * 1.001, z})
            }
        }
    case 3: // the gate yard: hull rocks on a hinged seesaw, a statue (a compound) behind a hinged gate, a pit behind the stand
        append(&sc.boxes, Box{{7.95, top, -1.2}, {8.25, top + 0.25, -0.6}}) // the seesaw's pivot block
        plank := ve.r3d_body_add_box(&sc.bodies, {8.1, top + 0.32, -0.9}, {1.2, 0.06, 0.3}, 6)
        scene_add(sc, .Plank, plank)
        sc.seesaw = ve.r3d_body_joint_hinge(&sc.bodies, plank, -1, {8.1, top + 0.29, -0.9}, {0, 0, 1}, -0.32, 0.32)
        for i in 0 ..< 2 {
            pts := rock_points(&rng, {0.26, 0.2, 0.24})
            h, _ := ve.r3d_hull_add(&sc.bodies, pts[:])
            x := i == 0 ? f32(9.0) : f32(7.25)
            rk := ve.r3d_body_add_hull(&sc.bodies, h, {x, top + 0.62, -0.9}, 5)
            scene_add(sc, .Rock, rk)
            append(&s.targets, rk); append(&s.down, false)
        }
        // the gate: a wooden panel on a vertical hinge at its left post, opening away from the launcher
        append(&sc.boxes, Box{{6.95, top, 0.15}, {7.1, top + 1.3, 0.3}}) // the post
        door := ve.r3d_body_add_box(&sc.bodies, {7.02, top + 0.6, 0.78}, {0.04, 0.55, 0.45}, 10)
        scene_add(sc, .Door, door)
        sc.gate = ve.r3d_body_joint_hinge(&sc.bodies, door, -1, {7.02, top + 0.6, 0.31}, {0, 1, 0}, -0.05, 1.6)
        statue := ve.r3d_body_add_compound(&sc.bodies, []ve.R3D_Compound_Part{
            {shape = .Box, pos = {0, 0.22, 0}, half = {0.22, 0.22, 0.22}, mass = 5},
            {shape = .Box, pos = {0, 0.62, 0}, half = {0.1, 0.18, 0.1}, mass = 1.5},
            {shape = .Sphere, pos = {0, 0.95, 0}, radius = 0.16, mass = 1.2},
        }, {8.3, top, 0.8} + jit(&rng) * {0.5, 0, 0.3})
        scene_add(sc, .Statue, statue)
        append(&s.targets, statue); append(&s.down, false)
        sc.pit = ve.r3d_trigger_add_box(&sc.bodies, PIT_AT, PIT_HALF)
    case 2: // targets on a ledge, a pile of logs in front of them
        append(&sc.boxes, Box{{8.2, STAND_TOP, STAND_LO.y}, {STAND_HI.x, 2.5, STAND_HI.y}})
        across := ve.r3d_quat_axis_angle({1, 0, 0}, math.PI / 2) // logs lie along z
        R :: f32(0.2)
        H :: f32(1.1)
        o := [3]f32{8.72, 0, 0} + jit(&rng) * {0.5, 0, 0.5}
        for i in 0 ..< 2 {
            scene_add(sc, .Log, ve.r3d_body_add_capsule(&sc.bodies, o + {(f32(i) - 0.5) * 2.02 * R, 2.5 + R, 0}, R, H, 30, rot = across))
        }
        scene_add(sc, .Log, ve.r3d_body_add_capsule(&sc.bodies, o + {0, 2.5 + R * 2.75, 0}, R, H, 30, rot = across))
        t := [3]f32{9.48, 0, 0} + jit(&rng) * {0, 0, 0.5}
        for z in ([3]f32{-1.0, 0, 1.0}) { block(s, .Target, t + {0, 2.5 + B, z}) }
    }
    level_world(sc)
    s.phase = .Aim
    s.shots_left = SHOTS
    s.ball = -1
    s.power = 0
    s.charging = false
    s.flight_t = 0
    // let the piles settle into contact before the first shot (part of the build)
    for _ in 0 ..< 30 { ve.r3d_bodies_step(&sc.bodies, &sc.world, STEP) }
}

sim_init :: proc(s: ^Sim, seed: u64, level := 0) {
    s.seed = seed
    s.level = level
    s.yaw, s.pitch = 0, 0.35
    s.outcome = .None
    level_build(s)
}

sim_destroy :: proc(s: ^Sim) {
    scene_destroy(&s.scene)
    delete(s.targets)
    delete(s.down)
    s^ = {}
}

aim_dir :: proc(yaw, pitch: f32) -> [3]f32 {
    return {math.cos(pitch) * math.cos(yaw), math.sin(pitch), math.cos(pitch) * math.sin(yaw)}
}

muzzle :: proc(yaw, pitch: f32) -> [3]f32 { return LAUNCHER + aim_dir(yaw, pitch) * BARREL }

launch_speed :: proc(power: f32) -> f32 { return MIN_SPEED + clamp(power, 0, 1) * (MAX_SPEED - MIN_SPEED) }

target_is_down :: proc(s: ^Sim, i: int) -> bool { return body_is_down(&s.scene.bodies.bodies[s.targets[i]], LEVELS[s.level].stand) }

// Down: below the stand's top, or its centre past the footprint; a statue
// (a compound body) also when it lies toppled.
body_is_down :: proc(b: ^ve.R3D_Body, stand: f32) -> bool {
    p := b.pos
    if p.y < stand - 0.05 { return true }
    if b.shape == .Compound && ve.r3d_quat_rotate(b.rot, {0, 1, 0}).y < 0.5 { return true }
    return p.x < STAND_LO.x || p.x > STAND_HI.x || p.z < STAND_LO.y || p.z > STAND_HI.y
}

targets_left :: proc(s: ^Sim) -> int {
    n := 0
    for d in s.down { if !d { n += 1 } }
    return n
}

all_asleep :: proc(s: ^Sim) -> bool {
    for &b in s.scene.bodies.bodies {
        if !b.sleeping { return false }
    }
    return true
}

sim_step :: proc(s: ^Sim, in_: Player_Input) {
    s.events = {}
    s.steps += 1
    if s.outcome != .None { return }
    if in_.restart && s.phase != .Clear {
        level_build(s)
        s.events += {.Restart}
        return
    }
    // aiming works in every phase (line up the next shot while this one lands)
    s.yaw = clamp(s.yaw + clamp(in_.aim.x, -4, 4) * YAW_RATE * STEP, -YAW_MAX, YAW_MAX)
    s.pitch = clamp(s.pitch + clamp(in_.aim.y, -4, 4) * PITCH_RATE * STEP, PITCH_MIN, PITCH_MAX)
    switch s.phase {
    case .Aim:
        if in_.fire {
            s.charging = true
            s.power = min(s.power + CHARGE, 1)
        } else if s.charging {
            d := aim_dir(s.yaw, s.pitch)
            s.ball = throw_ball(&s.scene, muzzle(s.yaw, s.pitch), d * launch_speed(s.power))
            s.ball_speed = launch_speed(s.power)
            s.charging = false
            s.shots_left -= 1
            s.shots_fired += 1
            s.flight_t = 0
            s.phase = .Flight
            s.events += {.Launch}
        }
    case .Flight:
        s.flight_t += STEP
    case .Clear:
        s.clear_t -= STEP
        if s.clear_t <= 0 {
            s.level += 1
            level_build(s)
            return
        }
    case .Over:
    }
    ve.r3d_bodies_step(&s.scene.bodies, &s.scene.world, STEP)
    park_fallen(&s.scene)
    // the pit (a trigger zone): a target entering it lights it up
    s.scene.pit_glow = max(s.scene.pit_glow - STEP * 0.8, 0)
    for e in s.scene.bodies.trigger_events {
        if int(e.trigger) != s.scene.pit || e.kind != .Enter { continue }
        for tb in s.targets { if int(e.body) == tb { s.scene.pit_glow = 1; s.scene.pit_count += 1; s.events += {.Pit} } }
    }
    if s.ball >= 0 {
        v := linalg.length(s.scene.bodies.bodies[s.ball].vel)
        if s.ball_speed - v > 2.5 { s.events += {.Impact} }
        s.ball_speed = v
    }
    for &d, i in s.down {
        if !d && target_is_down(s, i) {
            d = true
            s.targets_down += 1
            s.events += {.Target_Down}
        }
    }
    if s.phase == .Flight && ((s.flight_t >= SETTLE_MIN && all_asleep(s)) || s.flight_t >= SETTLE_MAX) {
        s.power = 0
        s.ball = -1
        switch {
        case targets_left(s) == 0 && s.level + 1 >= len(LEVELS):
            s.phase = .Over
            s.outcome = .Win
            s.events += {.Level_Clear, .Win}
        case targets_left(s) == 0:
            s.phase = .Clear
            s.clear_t = CLEAR_PAUSE
            s.events += {.Level_Clear}
        case s.shots_left == 0:
            s.phase = .Over
            s.outcome = .Lose
            s.events += {.Lose}
        case:
            s.phase = .Aim
        }
    }
}

sim_hash :: proc(s: ^Sim) -> u64 {
    h := scene_hash(&s.scene)
    vals := [?]f32{s.yaw, s.pitch, s.power, f32(s.level), f32(s.shots_left), f32(s.steps), f32(s.targets_down)}
    v := vals
    return hash.fnv64a(mem.slice_to_bytes(v[:]), h)
}

// Invariants in play: nothing non-finite, nothing sunk through the floor or
// the stand while resting.
sim_check :: proc(s: ^Sim) -> (bool, string) {
    for &b in s.scene.bodies.bodies {
        if !(abs(b.pos.x) < 1e5 && abs(b.pos.y) < 1e5 && abs(b.pos.z) < 1e5) { return false, "a body left the world" }
        if b.sleeping && b.pos.y < 0.05 && b.pos.y > KILL_Y + 0.5 && abs(b.pos.x) < 58 && abs(b.pos.z) < 58 { return false, "a body sank into the floor" }
    }
    return true, ""
}
