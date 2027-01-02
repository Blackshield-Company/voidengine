package wreckyard

// The simulation, without the renderer: a walled yard with destructible
// cover (fracture3d: brick walls pre-fractured into Voronoi cells, concrete
// pillars cut into slabs; a support graph drops what loses its footing), four
// cars on the raycast vehicle (vehicle3d) ramming each other and smashing
// through the cover; broken pieces are rigid bodies (rigid3d) in a pooled
// debris budget, shoved by the cars.
//
// Rule: last car standing. A car loses health from hits: what a car hits
// with its front costs it a third of what the car it hits loses; hitting the
// yard's outer barrier (past 4 m/s) or cover hurts too; your car is plated
// against rams (ARMOUR). Win when every other car is a wreck; lose when yours
// is. At TIME_LIMIT the car with the most health wins.
//
// sim_step is the only thing that changes the yard: fixed steps, the same
// input gives the same fight, run after run.

import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

STEP :: f32(1.0 / 60)
YARD :: f32(36)          // half size of the yard (the barrier's inner face)
CARS :: 4
CAR_R :: f32(1.35)       // the cars collide as circles in the ground plane
HP_MAX :: f32(100)
TIME_LIMIT :: f32(150)
CAR_DMG :: f32(1.7)      // health per m/s of closing speed for the car that is hit
FRONT_SHARE :: f32(0.33) // ... a front that hits takes this share
WALL_DMG :: f32(1.7)     // per m/s into the barrier past 4 m/s
COVER_DMG :: f32(0.5)    // per m/s into cover
PIECE_DMG :: f32(70)     // piece health per m/s of a hit
HIT_GAP :: f32(0.45)     // seconds between two hits of the same pair
ARMOUR :: f32(0.6)       // your car is plated against rams: it takes this share of what another car does to it
BARRIER_H :: f32(1.4)    // the concrete round the yard ...
FENCE_H :: f32(4.5)      // ... and the mesh fence over it (debris stays in)

CAR_NAMES := [CARS]string{"You", "Rust", "Viper", "Brick"}

Sim_Event :: enum { Hit, Crash, Smash, Wreck, Debris, Win, Lose }

Sim_Input :: struct {
    throttle: f32, // -1..1
    steer:    f32, // -1..1, positive left
    brake:    bool,
}

Car :: struct {
    v:        ve.R3D_Vehicle,
    hp:       f32,
    dead:     bool,
    flash:    f32,
    // the drivers (the other cars, and the pilots)
    target:   int,
    grudge:   int,   // the car that hit it last
    stuck:    f32,
    reverse:  f32,
    dealt:    f32,   // damage done to other cars
    smashed:  int,   // cover pieces broken
}

Sim :: struct {
    seed:     u64,
    col:      ve.R3D_Collision_World,
    bw:       ve.R3D_Body_World,
    fw:       ve.Frac_World,
    cars:     [CARS]Car,
    gap:      [CARS][CARS]f32,
    time:     f32,
    steps:    int,
    outcome:  ve.Game_Outcome,
    why:      string,
    events:   bit_set[Sim_Event],
    breaks:   [dynamic]ve.Frac_Event, // this step's breaks (chips, decals)
    winner:   int,
    hits:     int,
}

// The yard's floor and barrier as triangles (the debris lands and stops on them).
@(private="file")
yard_tris :: proc() -> [dynamic]ve.R3D_Tri {
    tris := make([dynamic]ve.R3D_Tri)
    quad :: proc(tris: ^[dynamic]ve.R3D_Tri, a, b, c, d: [3]f32) {
        append(tris, ve.r3d_tri_make(a, c, b, 0xffffffff), ve.r3d_tri_make(a, d, c, 0xffffffff))
    }
    E :: YARD + 200
    quad(&tris, {-E, 0, -E}, {E, 0, -E}, {E, 0, E}, {-E, 0, E})
    H :: FENCE_H
    // the four barrier faces, facing in (the concrete and the fence over it)
    quad(&tris, {-YARD, 0, -YARD}, {-YARD, H, -YARD}, {YARD, H, -YARD}, {YARD, 0, -YARD})
    quad(&tris, {YARD, 0, YARD}, {YARD, H, YARD}, {-YARD, H, YARD}, {-YARD, 0, YARD})
    quad(&tris, {-YARD, 0, YARD}, {-YARD, H, YARD}, {-YARD, H, -YARD}, {-YARD, 0, -YARD})
    quad(&tris, {YARD, 0, -YARD}, {YARD, H, -YARD}, {YARD, H, YARD}, {YARD, 0, YARD})
    return tris
}

yaw_quat :: proc(yaw: f32) -> ve.R3D_Quat { return ve.r3d_quat_axis_angle({0, 1, 0}, yaw) }

// What a structure is (the renderer colours them): 0 brick (the walls, the middle block), 1 a concrete pillar.
WALLS :: 6
PILLARS :: 4
cover_kind :: proc "contextless" (structure: int) -> int { return structure >= WALLS && structure < WALLS + PILLARS ? 1 : 0 }

sim_init :: proc(s: ^Sim, seed: u64) {
    s.seed = seed
    ve.r3d_bodies_init(&s.bw)
    ve.r3d_world_add_mesh(&s.col, yard_tris())
    ve.scene_level_collide(&studio_level, &s.col, 0xffffffff)
    d := ve.frac_desc_default()
    d.max_debris = 64
    d.lifetime = 14
    ve.frac_world_init(&s.fw, d)
    ve.frac_attach(&s.fw, &s.col)
    // the cover: a ring of brick walls round the middle, pillars between the cars' corners
    rng := ve.rng_make(seed * 0x9E3779B97F4A7C15 + 17)
    for i in 0 ..< WALLS {
        a := f32(i) / f32(WALLS) * math.TAU + ve.rng_range_f(&rng, -0.15, 0.15)
        r := ve.rng_range_f(&rng, 12, 17)
        half := [3]f32{ve.rng_range_f(&rng, 2.4, 3.4), 1.2, 0.3}
        pos := [3]f32{math.sin(a) * r, half.y, math.cos(a) * r}
        yaw := a + math.PI / 2 // across the way in
        ve.frac_add_box_voronoi(&s.fw, half, pos, yaw_quat(yaw), 12, seed + u64(i) * 31)
    }
    for i in 0 ..< PILLARS {
        a := f32(i) / PILLARS * math.TAU // between the cars' corners
        r := ve.rng_range_f(&rng, 22, 26)
        half := [3]f32{0.8, 1.6, 0.8}
        pos := [3]f32{math.sin(a) * r, half.y, math.cos(a) * r}
        ve.frac_add_box_cuts(&s.fw, half, pos, yaw_quat(a), 4, seed + 100 + u64(i))
    }
    // a low block in the middle
    {
        half := [3]f32{1.6, 0.7, 1.6}
        ve.frac_add_box_voronoi(&s.fw, half, {0, half.y, 0}, yaw_quat(0.4), 10, seed + 200)
    }
    // the cars at the four corners, facing the middle
    for &c, i in s.cars {
        a := f32(i) / CARS * math.TAU + math.PI / 4
        p := [3]f32{math.sin(a) * 29, 0.75, math.cos(a) * 29}
        c = Car{v = ve.r3d_vehicle_default(p, a + math.PI), hp = HP_MAX, target = -1, grudge = -1}
        c.v.engine_force = 7000
        c.v.max_steer = 0.6
    }
    s.winner = -1
}

sim_destroy :: proc(s: ^Sim) {
    ve.frac_world_destroy(&s.fw)
    ve.r3d_bodies_destroy(&s.bw)
    ve.r3d_world_destroy(&s.col)
    delete(s.breaks)
    s^ = {}
}

xz :: proc "contextless" (p: [3]f32) -> [2]f32 { return {p.x, p.z} }

// World velocity of a car in the ground plane.
car_vel :: proc(v: ^ve.R3D_Vehicle) -> [2]f32 {
    return xz(ve.r3d_vehicle_forward(v) * v.vx + ve.r3d_vehicle_left(v) * v.vy)
}

@(private="file")
car_set_vel :: proc(v: ^ve.R3D_Vehicle, w: [2]f32) {
    f := xz(ve.r3d_vehicle_forward(v))
    l := xz(ve.r3d_vehicle_left(v))
    v.vx = linalg.dot(w, f)
    v.vy = linalg.dot(w, l)
}

// Damage a car; the wreck event once.
@(private="file")
hurt :: proc(s: ^Sim, i: int, amount: f32, by: int) {
    c := &s.cars[i]
    if c.dead || amount <= 0 { return }
    amount := amount
    if i == 0 && by >= 0 { amount *= ARMOUR } // plated against rams, not against the barrier
    c.hp -= amount
    c.flash = 0.25
    if by >= 0 { c.grudge = by; s.cars[by].dealt += amount }
    if c.hp <= 0 {
        c.hp = 0
        c.dead = true
        s.events += {.Wreck}
    }
}

alive_count :: proc(s: ^Sim) -> int {
    n := 0
    for &c in s.cars { if !c.dead { n += 1 } }
    return n
}

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    clear(&s.breaks)
    if s.outcome != .None { return }
    s.steps += 1
    s.time += STEP
    // drive: the player's car from the input, the others drive themselves
    for &c, i in s.cars {
        c.flash = max(c.flash - STEP, 0)
        if c.dead { c.v.throttle, c.v.steer, c.v.brake = 0, 0, 0.6; continue }
        if i == 0 {
            c.v.throttle, c.v.steer, c.v.brake = clamp(in_.throttle, -1, 1), clamp(in_.steer, -1, 1), in_.brake ? 1 : 0
        } else {
            t, st, br := drive(s, i)
            c.v.throttle, c.v.steer, c.v.brake = t, st, br
        }
    }
    for &c in s.cars {
        ve.r3d_vehicle_step(&c.v, &s.col, STEP)
        ve.scene_level_push_vehicle(&studio_level, &c.v, CAR_R)
    }
    // the barrier: push back in, bounce, hurt
    for &c, i in s.cars {
        lim := YARD - CAR_R
        for axis in 0 ..< 2 {
            idx := axis == 0 ? 0 : 2
            p := c.v.pos[idx]
            if abs(p) <= lim { continue }
            n: [2]f32
            n[axis] = p > 0 ? -1 : 1
            c.v.pos[idx] = p > 0 ? lim : -lim
            w := car_vel(&c.v)
            vn := linalg.dot(w, n)
            if vn < 0 {
                w -= n * vn * 1.35
                car_set_vel(&c.v, w)
                if -vn > 4 { hurt(s, i, (-vn - 4) * WALL_DMG, -1); s.events += {.Crash} }
            }
        }
    }
    // cover: intact pieces as boxes; a hard hit breaks them
    for &c, i in s.cars {
        cp := xz(c.v.pos)
        for pi in 0 ..< len(s.fw.pieces) {
            p := &s.fw.pieces[pi]
            if p.state != .Static { continue }
            if p.hi.y < c.v.pos.y - 0.4 || p.lo.y > c.v.pos.y + 0.9 { continue }
            q := [2]f32{clamp(cp.x, p.lo.x, p.hi.x), clamp(cp.y, p.lo.z, p.hi.z)}
            d := cp - q
            l := linalg.length(d)
            if l >= CAR_R || l < 1e-5 { continue }
            n := d / l
            w := car_vel(&c.v)
            vn := linalg.dot(w, n)
            if vn < -2.5 {
                hit := [3]f32{q.x, c.v.pos.y + 0.3, q.y}
                broke := ve.frac_damage(&s.fw, &s.bw, hit, 1.3, -vn * PIECE_DMG, push = -vn * 0.45)
                if !c.dead { hurt(s, i, -vn * COVER_DMG, -1) }
                if broke > 0 {
                    c.smashed += broke
                    c.v.vx *= 0.7 // smashed through, slowed
                    s.events += {.Smash}
                    break
                }
                s.events += {.Crash}
            }
            c.v.pos.x += n.x * (CAR_R - l)
            c.v.pos.z += n.y * (CAR_R - l)
            if vn < 0 { car_set_vel(&c.v, w - n * vn * 1.25) }
        }
    }
    // car against car: push apart, trade momentum, the car hit side-on loses most
    for i in 0 ..< CARS {
        for j in i + 1 ..< CARS {
            a, b := &s.cars[i], &s.cars[j]
            s.gap[i][j] = max(s.gap[i][j] - STEP, 0)
            d := xz(b.v.pos) - xz(a.v.pos)
            l := linalg.length(d)
            if l >= 2 * CAR_R || l < 1e-5 { continue }
            n := d / l
            push := n * (2 * CAR_R - l) * 0.5
            a.v.pos.x -= push.x; a.v.pos.z -= push.y
            b.v.pos.x += push.x; b.v.pos.z += push.y
            wa, wb := car_vel(&a.v), car_vel(&b.v)
            closing := linalg.dot(wa - wb, n)
            if closing <= 0 { continue }
            // equal masses: swap the normal parts, some lost
            imp := closing * 0.8
            car_set_vel(&a.v, wa - n * imp)
            car_set_vel(&b.v, wb + n * imp)
            if closing < 2 || s.gap[i][j] > 0 { continue }
            s.gap[i][j] = HIT_GAP
            // a front pointing into the contact takes only a share
            fa := linalg.dot(xz(ve.r3d_vehicle_forward(&a.v)), n) > 0.6
            fb := linalg.dot(xz(ve.r3d_vehicle_forward(&b.v)), -n) > 0.6
            hurt(s, i, closing * CAR_DMG * (fa ? FRONT_SHARE : 1), j)
            hurt(s, j, closing * CAR_DMG * (fb ? FRONT_SHARE : 1), i)
            s.hits += 1
            s.events += {.Hit}
        }
    }
    // debris: loose pieces near a car are shoved along
    for &sl in s.fw.slots {
        if sl.piece < 0 { continue }
        body := &s.bw.bodies[sl.body]
        for &c in s.cars {
            d := xz(body.pos) - xz(c.v.pos)
            l := linalg.length(d)
            if l > CAR_R + 0.5 || body.pos.y > c.v.pos.y + 1.4 || l < 1e-4 { continue }
            w := car_vel(&c.v)
            n := d / l
            if linalg.dot(w, n) <= 0.5 { continue }
            nv := w * 0.9 + n * 2
            body.vel = {nv.x, max(body.vel.y, 1.5), nv.y}
            body.sleeping = false
            c.v.vx *= 0.985
            s.events += {.Debris}
        }
    }
    ve.r3d_bodies_step(&s.bw, &s.col, STEP)
    ve.frac_step(&s.fw, &s.bw, STEP)
    for ev in s.fw.events { if ev.kind == .Break || ev.kind == .Fall { append(&s.breaks, ev) } }
    ve.frac_events_clear(&s.fw)
    // the result
    switch {
    case s.cars[0].dead:
        s.outcome, s.why = .Lose, "wrecked"
        s.events += {.Lose}
    case alive_count(s) == 1:
        s.outcome, s.why, s.winner = .Win, "last car standing", 0
        s.events += {.Win}
    case s.time >= TIME_LIMIT:
        best := 0
        for &c, i in s.cars { if !c.dead && c.hp > s.cars[best].hp { best = i } }
        s.winner = best
        if best == 0 { s.outcome, s.why = .Win, "most health at the bell"; s.events += {.Win} } else { s.outcome, s.why = .Lose, "outlasted at the bell"; s.events += {.Lose} }
    }
}

// The other cars: each has a rival among the others (Rust after Viper, Viper
// after Brick, Brick after Rust) and settles that first, but swerves for any
// car that comes within 9 m, or for the car that hit it last when it is
// close; with the rival wrecked, the nearest car. Aim ahead of the target,
// full throttle; back out when stuck.
@(private="file")
drive :: proc(s: ^Sim, i: int) -> (throttle, steer, brake: f32) {
    c := &s.cars[i]
    if c.target < 0 || s.cars[c.target].dead || s.steps % 30 == i * 7 {
        rival := i % (CARS - 1) + 1 // 1 -> 2, 2 -> 3, 3 -> 1
        best, bd := -1, f32(1e9)
        for &o, j in s.cars {
            if j == i || o.dead { continue }
            d := linalg.length(xz(o.v.pos) - xz(c.v.pos))
            if d < 9 { d *= 0.2 }
            if j == c.grudge && d < 15 { d *= 0.5 }
            if j == rival { d *= 0.15 }
            if d < bd { best, bd = j, d }
        }
        c.target = best
    }
    if c.target < 0 { return 0, 0, 1 }
    return steer_to(s, i, xz(s.cars[c.target].v.pos) + car_vel(&s.cars[c.target].v) * 0.5)
}

// Steer car i at a point: full throttle when it roughly faces it, back out of a jam.
steer_to :: proc(s: ^Sim, i: int, at: [2]f32) -> (throttle, steer, brake: f32) {
    c := &s.cars[i]
    if c.reverse > 0 {
        c.reverse -= STEP
        return -0.8, c.reverse > 0.5 ? 1 : -1, 0
    }
    speed := ve.r3d_vehicle_speed(&c.v)
    c.stuck = speed < 1.2 ? c.stuck + STEP : 0
    if c.stuck > 1.2 { c.stuck = 0; c.reverse = 1.1 }
    d := at - xz(c.v.pos)
    want := math.atan2(d.x, d.y)
    diff := want - c.v.yaw
    for diff > math.PI { diff -= math.TAU }
    for diff < -math.PI { diff += math.TAU }
    steer = clamp(diff * 2.2, -1, 1)
    throttle = abs(diff) < 1.1 ? 1 : 0.8
    // from a standstill full lock scrubs the push away (the front tyres plough): open the lock as speed builds
    lock := clamp(0.35 + speed * 0.2, 0.35, 1)
    steer = clamp(steer, -lock, lock)
    return throttle, steer, 0
}

// Invariants after every step.
sim_check :: proc(s: ^Sim) -> (ok: bool, why: string) {
    for &c in s.cars {
        if c.hp < 0 || c.hp > HP_MAX { return false, "health out of range" }
        if abs(c.v.pos.x) > YARD + 0.01 || abs(c.v.pos.z) > YARD + 0.01 { return false, "a car left the yard" }
        if c.v.pos.y < -1 || c.v.pos.y > 20 { return false, "a car fell through or flew off" }
        if math.is_nan(c.v.pos.x) || math.is_nan(c.v.vx) { return false, "a car's state went NaN" }
    }
    if s.fw.stats.live > s.fw.desc.max_debris { return false, "the debris budget overflowed" }
    for &sl in s.fw.slots {
        if sl.piece < 0 { continue }
        b := &s.bw.bodies[sl.body]
        if b.pos.y < -2 { return false, "debris fell through the yard" }
    }
    return true, ""
}

sim_hash :: proc(s: ^Sim) -> u64 {
    h := ve.frac_hash(&s.fw, &s.bw)
    for &c in s.cars {
        q := [6]i32{i32(c.v.pos.x * 1000), i32(c.v.pos.y * 1000), i32(c.v.pos.z * 1000), i32(c.v.yaw * 1000), i32(c.hp * 100), i32(c.smashed)}
        h = ve.ser_hash(([^]u8)(&q)[:size_of(q)], h)
    }
    return h
}

// Pieces intact / all (the cover still standing).
cover_left :: proc(s: ^Sim) -> (intact, total: int) {
    for &p in s.fw.pieces {
        if p.gen > 0 { continue }
        total += 1
        if p.state == .Static { intact += 1 }
    }
    return
}

// ---------------------------------------------------------------------------
// The scripted pilots (checks, shots). The good one lurks round the edge
// while the others fight, meets a car coming for it nose first and finishes
// off damaged cars, backs out of jams. The bad one drives
// flat out into the barrier, again and again.

Pilot :: struct {
    good:   bool,
    target: int,
    back:   f32,
}

pilot_input :: proc(pl: ^Pilot, s: ^Sim) -> (in_: Sim_Input) {
    if s.outcome != .None { return }
    c := &s.cars[0]
    if !pl.good {
        // the nearest barrier, straight at it; back off and go again
        p := xz(c.v.pos)
        at := [2]f32{p.x > 0 ? YARD + 5 : -YARD - 5, p.y}
        if abs(p.y) > abs(p.x) { at = {p.x, p.y > 0 ? YARD + 5 : -YARD - 5} }
        if pl.back > 0 {
            pl.back -= STEP
            return {throttle = -1}
        }
        if abs(p.x) > YARD - CAR_R - 0.2 || abs(p.y) > YARD - CAR_R - 0.2 { pl.back = 3.4 }
        t, st, _ := steer_to(s, 0, at)
        return {throttle = t, steer = st}
    }
    // the barrier coming up fast: brake and turn for the middle (it hurts past 4 m/s)
    if ahead := xz(c.v.pos) + car_vel(&c.v) * 0.9; abs(ahead.x) > YARD - 4 || abs(ahead.y) > YARD - 4 {
        _, st, _ := steer_to(s, 0, {0, 0})
        return {throttle = 0.3, steer = st, brake = ve.r3d_vehicle_speed(&c.v) > 7}
    }
    // a car coming for us: face it (a nose takes a third of a hit)
    threat, td := -1, f32(11)
    for &o, j in s.cars {
        if j == 0 || o.dead || o.target != 0 { continue }
        d := linalg.length(xz(o.v.pos) - xz(c.v.pos))
        if d < td { threat, td = j, d }
    }
    weakest, wh := -1, f32(1e9)
    for &o, j in s.cars {
        if j == 0 || o.dead { continue }
        if o.hp < wh { weakest, wh = j, o.hp }
    }
    switch {
    case threat >= 0: pl.target = threat
    case alive_count(s) <= 2 && wh < c.hp - 15: pl.target = weakest // one left and weaker: finish it off
    case: pl.target = -1                                    // else lurk round the edge while they fight
    }
    if pl.target < 0 {
        p := xz(c.v.pos)
        a := math.atan2(p.x, p.y) + 0.45
        t, st, _ := steer_to(s, 0, [2]f32{math.sin(a), math.cos(a)} * 29)
        return {throttle = t * 0.5, steer = st} // easy: the barrier hurts
    }
    o := &s.cars[pl.target]
    t, st, _ := steer_to(s, 0, xz(o.v.pos) + car_vel(&o.v) * 0.35)
    return {throttle = t, steer = st}
}
