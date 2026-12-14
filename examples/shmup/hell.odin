package shmup

// Bullet-hell mode (--hell): one boss, four phases of bullet patterns. The
// enemy bullets live in a pool (a slice of slots and a free list: no search
// for a free slot, no allocation once warm), fired by emitters (spiral, fan,
// aimed, ring) that each phase sets up. Hits and grazes ask for the bullets
// near the ship: through the engine's uniform grid (spatial_grid.odin) built
// over the live bullets, or by one pass over the pool. The grid's build is
// itself a pass, so it only pays when a step asks many questions: measured
// (--hell-bench), one ship's two queries a step are cheaper as a pass, and
// from about eight probes a step the grid wins. HELL_GRID_PROBES picks; both
// paths give the same bullets (the bench checks). A graze (a bullet passing within GRAZE_R of
// the ship without touching it) scores and fills the bomb gauge. A phase
// ends when its share of the boss's hit points is gone, or after its time
// (no bonus); clearing a phase turns every bullet on screen into points.

import "core:fmt"
import "core:math"
import "core:time"
import ve "voidengine:core"

HELL_LIVES :: 5
GRAZE_R :: f32(13)
HELL_CELL :: f32(12)
PHASE_HP :: 420
PHASE_TIME :: f32(45)
GRAZE_BOMB :: 120 // grazes for a bomb
HELL_GRID_PROBES :: 8 // queries a step from which the grid pays (--hell-bench); the game asks 2

Emitter_Kind :: enum u8 { Spiral, Fan, Aimed, Ring }

Emitter :: struct {
    kind:   Emitter_Kind,
    arms:   int,     // spiral arms, fan / ring bullets per volley, aimed shots per burst
    every:  f32,     // seconds between volleys
    speed:  f32,
    spin:   f32,     // radians per second (spiral), per volley (ring)
    spread: f32,     // fan: radians from edge to edge
    offset: [2]f32,  // from the boss
    color:  u8,
    t:      f32,
    angle:  f32,
}

Hell_Bullet :: struct {
    pos, vel: [2]f32,
    r:        f32,
    color:    u8,
    grazed:   bool,
    alive:    bool,
}

Phase_Def :: struct {
    name:     string,
    emitters: [4]Emitter,
    count:    int,
}

PHASES := [4]Phase_Def{
    {"Twin spirals", {
        {kind = .Spiral, arms = 6, every = 0.07, speed = 68, spin = 1.6, color = 0},
        {kind = .Spiral, arms = 6, every = 0.09, speed = 54, spin = -1.25, color = 1},
        {}, {}}, 2},
    {"Fans and rings", {
        {kind = .Fan, arms = 9, every = 0.55, speed = 105, spread = 1.15, color = 2},
        {kind = .Ring, arms = 32, every = 0.95, speed = 58, spin = 0.13, color = 1},
        {}, {}}, 2},
    {"Flower", {
        {kind = .Ring, arms = 40, every = 0.5, speed = 52, spin = 0.21, color = 3},
        {kind = .Spiral, arms = 3, every = 0.05, speed = 96, spin = 2.6, color = 0},
        {}, {}}, 2},
    {"Storm", {
        {kind = .Spiral, arms = 6, every = 0.09, speed = 72, spin = 2.0, color = 0},
        {kind = .Aimed, arms = 3, every = 0.9, speed = 135, color = 2, offset = {-26, 10}},
        {kind = .Aimed, arms = 3, every = 0.9, speed = 135, color = 2, offset = {26, 10}},
        {kind = .Ring, arms = 40, every = 1.3, speed = 66, spin = 0.1, color = 1}}, 4},
}

Hell :: struct {
    bullets:  [dynamic]Hell_Bullet,
    free:     [dynamic]i32,
    live:     int,
    peak:     int,
    fired:    int,
    grid:     ve.Spatial_Grid,
    pts:      [dynamic][2]f32,
    ids:      [dynamic]i32,
    near:     [dynamic]i32,
    use_grid: bool, // index the bullets (many probes a step); else one pass per query
    phase:    int,
    phase_t:  f32,
    emitters: [4]Emitter,
    count:    int,
    graze:    int,
    gauge:    int,
    cleared:  int, // phases 1-3 beaten before their time ran out (the last one: the boss down)
    step_us:  f64,
}

hell_init :: proc(h: ^Hell, rng: ^ve.Rng) {
    reserve(&h.bullets, 2048)
    hell_set_phase(h, 0, rng)
}

hell_destroy :: proc(h: ^Hell) {
    delete(h.bullets); delete(h.free)
    ve.spatial_grid_destroy(&h.grid)
    delete(h.pts); delete(h.ids); delete(h.near)
    h^ = {}
}

// Phase p's emitters, varied by the seed: start angles, the turn of the
// spirals and rings, speeds within 8 %.
hell_set_phase :: proc(h: ^Hell, p: int, rng: ^ve.Rng) {
    h.phase = p
    h.phase_t = 0
    h.emitters = PHASES[min(p, len(PHASES) - 1)].emitters
    h.count = PHASES[min(p, len(PHASES) - 1)].count
    flip: f32 = ve.rng_chance(rng, 0.5) ? -1 : 1
    for k in 0 ..< h.count {
        e := &h.emitters[k]
        e.angle = ve.rng_range_f(rng, 0, math.TAU)
        e.spin *= flip
        e.speed *= ve.rng_range_f(rng, 0.92, 1.08)
        e.t = ve.rng_range_f(rng, 0, e.every)
    }
}

// A bullet from the pool: a freed slot if there is one, else a new one.
hell_fire :: proc(h: ^Hell, pos, vel: [2]f32, r: f32, color: u8) {
    b := Hell_Bullet{pos = pos, vel = vel, r = r, color = color, alive = true}
    if n := len(h.free); n > 0 {
        i := h.free[n - 1]
        pop(&h.free)
        h.bullets[i] = b
    } else {
        append(&h.bullets, b)
    }
    h.live += 1
    h.fired += 1
    h.peak = max(h.peak, h.live)
}

hell_kill :: proc(h: ^Hell, i: int) {
    if !h.bullets[i].alive { return }
    h.bullets[i].alive = false
    append(&h.free, i32(i))
    h.live -= 1
}

// Every bullet within radius r of c (r < 0: all) goes; returns how many.
hell_clear :: proc(h: ^Hell, c: [2]f32, r: f32) -> (n: int) {
    for &b, i in h.bullets {
        if !b.alive { continue }
        d := b.pos - c
        if r < 0 || d.x * d.x + d.y * d.y < r * r { hell_kill(h, i); n += 1 }
    }
    return
}

emit :: proc(h: ^Hell, e: ^Emitter, from, ship: [2]f32) {
    at := from + e.offset
    r := e.kind == .Aimed ? f32(3.5) : f32(3)
    switch e.kind {
    case .Spiral:
        for k in 0 ..< e.arms {
            a := e.angle + f32(k) / f32(e.arms) * math.TAU
            hell_fire(h, at, {math.cos(a), math.sin(a)} * e.speed, r, e.color)
        }
    case .Ring:
        e.angle += e.spin
        for k in 0 ..< e.arms {
            a := e.angle + f32(k) / f32(e.arms) * math.TAU
            hell_fire(h, at, {math.cos(a), math.sin(a)} * e.speed, r, e.color)
        }
    case .Fan:
        to := ship - at
        a0 := math.atan2(to.y, to.x)
        for k in 0 ..< e.arms {
            a := a0 + (f32(k) / f32(max(e.arms - 1, 1)) - 0.5) * e.spread
            hell_fire(h, at, {math.cos(a), math.sin(a)} * e.speed, r, e.color)
        }
    case .Aimed:
        to := ship - at
        l := max(math.sqrt(to.x * to.x + to.y * to.y), 1)
        for k in 0 ..< e.arms { hell_fire(h, at - to / l * f32(k) * 7, to / l * e.speed, r, e.color) }
    }
}

// One step of the pattern: emitters fire, bullets move, leave or hit.
// Returns the hits on the ship (the caller hurts it) and counts grazes.
hell_step :: proc(s: ^Sim, boss_pos: [2]f32, firing: bool) -> (hits: int) {
    h := &s.hell
    h.phase_t += STEP
    if firing {
        for k in 0 ..< h.count {
            e := &h.emitters[k]
            if e.kind == .Spiral { e.angle += e.spin * STEP }
            e.t -= STEP
            if e.t <= 0 { emit(h, e, boss_pos, s.pos); e.t += e.every }
        }
    }
    for &b, i in h.bullets {
        if !b.alive { continue }
        b.pos += b.vel * STEP
        if b.pos.y < -MARGIN || b.pos.y > VIEW_H + MARGIN || b.pos.x < -MARGIN || b.pos.x > VIEW_W + MARGIN { hell_kill(h, i) }
    }
    hell_index(h)
    hell_near(h, s.pos, GRAZE_R + 4)
    for i in h.near {
        b := &h.bullets[i]
        d := b.pos - s.pos
        l2 := d.x * d.x + d.y * d.y
        hr := SHIP_HIT_R + b.r
        if l2 < hr * hr {
            hell_kill(h, int(i))
            hits += 1
        } else if !b.grazed && l2 < (GRAZE_R + b.r) * (GRAZE_R + b.r) {
            b.grazed = true
            h.graze += 1
            h.gauge += 1
            s.score += 20
        }
    }
    return
}

// The grid over the live bullets (ids map grid points back to pool slots).
hell_index :: proc(h: ^Hell) {
    clear(&h.pts); clear(&h.ids)
    if !h.use_grid { return }
    for b, i in h.bullets {
        if !b.alive { continue }
        append(&h.pts, b.pos)
        append(&h.ids, i32(i))
    }
    ve.spatial_grid_build_bounds(&h.grid, h.pts[:], HELL_CELL, {-MARGIN, -MARGIN}, {VIEW_W + MARGIN, VIEW_H + MARGIN})
}

// Pool slots of the bullets within r of p (into h.near).
hell_near :: proc(h: ^Hell, p: [2]f32, r: f32) {
    if !h.use_grid {
        clear(&h.near)
        for b, i in h.bullets {
            if !b.alive { continue }
            d := b.pos - p
            if d.x * d.x + d.y * d.y <= r * r { append(&h.near, i32(i)) }
        }
        return
    }
    ve.spatial_grid_query(&h.grid, h.pts[:], p, r, &h.near, sorted = false)
    for &k in h.near { k = h.ids[k] }
}

// The autopilot for the pattern: seventeen candidate moves (eight ways at
// full and at focus speed, or stay), each flown for half a second against
// the nearby bullets moving straight on; the cheapest wins: near misses cost
// a lot, a hit everything; then being under the boss and low on the screen.
hell_autopilot :: proc(s: ^Sim) -> (in_: Sim_Input) {
    h := &s.hell
    in_.fire = true
    tx := f32(VIEW_W / 2)
    if s.boss >= 0 && s.enemies[s.boss].alive { tx = s.enemies[s.boss].pos.x }
    hell_near(h, s.pos, 110)
    near := h.near[:]
    best_cost := f32(1e30)
    STEPS :: 10
    DT_LOOK :: f32(0.05)
    for c in 0 ..< 17 {
        dir: [2]f32
        speed := SHIP_SPEED
        if c < 16 {
            a := f32(c % 8) / 8 * math.TAU
            dir = {math.cos(a), math.sin(a)}
            if c >= 8 { speed = FOCUS_SPEED }
        }
        cost: f32
        p := s.pos
        for k in 1 ..= STEPS {
            t := f32(k) * DT_LOOK
            p += dir * speed * DT_LOOK
            p.x = clamp(p.x, 10, VIEW_W - 10)
            p.y = clamp(p.y, 40, VIEW_H - 14)
            w := 1.6 - t
            for i in near {
                b := h.bullets[i]
                q := b.pos + b.vel * t
                d := q - p
                l2 := d.x * d.x + d.y * d.y
                hr := SHIP_HIT_R + b.r + 2.5
                if l2 < hr * hr { cost += 1000 * w } else if l2 < 18 * 18 { cost += (18 * 18 - l2) / (18 * 18) * 6 * w }
            }
        }
        // where to be: under the boss, low, away from the walls
        cost += abs(p.x - tx) * 0.06 + abs(p.y - (VIEW_H - 70)) * 0.03
        if p.x < 24 || p.x > VIEW_W - 24 { cost += 2 }
        if cost < best_cost { best_cost, in_.move, in_.focus = cost, dir, c >= 8 }
    }
    in_.bomb = best_cost >= 900 && s.invuln <= 0 && s.bombs > 0
    return
}

// --seed N (after the waves): the bullet-hell mode, autopilot and bad pilot.
run_hell :: proc(seed: u64) -> bool {
    play :: proc(seed: u64, good: bool) -> (s: Sim, why: string, worst_us: f64) {
        sim_init_hell(&s, seed)
        for k := 0; k < 60 * 300 && !sim_done(&s); k += 1 {
            sim_step(&s, good ? autopilot(&s) : bad_pilot(&s))
            worst_us = max(worst_us, s.hell.step_us)
            if ok, w := sim_check(&s); !ok { return s, w, worst_us }
        }
        return s, "", worst_us
    }
    a, why, worst := play(seed, true)
    defer sim_destroy(&a)
    b, _, _ := play(seed, true)
    defer sim_destroy(&b)
    bad, why_bad, _ := play(seed, false)
    defer sim_destroy(&bad)
    if why == "" && !a.won { why = a.lost ? "the autopilot lost the pattern" : "the boss still stands" }
    if why == "" && sim_hash(&a) != sim_hash(&b) { why = "rerun differs" }
    if why == "" { why = why_bad }
    if why == "" && !bad.lost { why = "the bad pilot survived" }
    ok := why == ""
    fmt.printfln("SHMUP hell seed=%d steps=%d (%.1f s) phases=%d cleared=%d lives=%d/%d bombs_used=%d grazes=%d fired=%d peak_bullets=%d pool=%d worst_pattern_step_us=%.1f score=%d bad_phase=%d hash=%16x rerun_match=%v %s%s",
        seed, a.steps, f32(a.steps) * STEP, len(PHASES), a.hell.cleared + (a.won ? 1 : 0), max(a.lives, 0), HELL_LIVES, a.bombs_used, a.hell.graze, a.hell.fired, a.hell.peak, len(a.hell.bullets),
        worst, a.score, bad.hell.phase + 1, sim_hash(&a), sim_hash(&a) == sim_hash(&b), ok ? "OK" : "FAIL ", why)
    return ok
}

// --hell-bench: N pattern bullets drifting through the view (wrapped at the
// edges so the count holds). Per step: move, index (grid only), then Q
// queries of 17 px around probes spread over the lower screen (Q = 2: one
// ship, hit and graze; Q = 32: a crowd of probes), timed with the grid and
// with a pass over the pool; the found bullets must be the same.
hell_bench :: proc() -> bool {
    COUNTS := [?]int{500, 1000, 2000, 4000, 8000, 16000}
    PROBES := [?]int{2, 8, 32}
    fmt.printfln("SHMUP hell-bench build=%s (300 steps per case; queries of %.0f px)", ODIN_DEBUG ? "debug" : "release", GRAZE_R + 4)
    ok := true
    for n in COUNTS {
        for q in PROBES {
            res: [2]f64
            hits: [2]int
            for brute in 0 ..< 2 {
                s: Sim
                sim_init_hell(&s, 7)
                h := &s.hell
                h.use_grid = brute == 0
                rng := ve.rng_make(99)
                for _ in 0 ..< n {
                    p := [2]f32{ve.rng_range_f(&rng, 0, VIEW_W), ve.rng_range_f(&rng, 0, VIEW_H)}
                    a := ve.rng_range_f(&rng, 0, math.TAU)
                    hell_fire(h, p, {math.cos(a), math.sin(a)} * ve.rng_range_f(&rng, 20, 80), 3, u8(len(h.bullets) & 3))
                }
                STEPS :: 300
                t0 := time.tick_now()
                for _ in 0 ..< STEPS {
                    for &b in h.bullets { // wrap: the count holds
                        b.pos += b.vel * STEP
                        if b.pos.x < 0 { b.pos.x += VIEW_W } else if b.pos.x > VIEW_W { b.pos.x -= VIEW_W }
                        if b.pos.y < 0 { b.pos.y += VIEW_H } else if b.pos.y > VIEW_H { b.pos.y -= VIEW_H }
                    }
                    hell_index(h)
                    for k in 0 ..< q {
                        p := [2]f32{f32(20 + (k * 37) % (VIEW_W - 40)), VIEW_H - 30 - f32((k * 53) % 160)}
                        hell_near(h, p, GRAZE_R + 4)
                        hits[brute] += len(h.near)
                    }
                }
                res[brute] = time.duration_microseconds(time.tick_since(t0)) / STEPS
                sim_destroy(&s)
            }
            if hits[0] != hits[1] { ok = false }
            fmt.printfln("SHMUP hell-bench bullets=%d queries=%d step_us_grid=%.1f step_us_pass=%.1f found=%d/%d equal=%v", n, q, res[0], res[1], hits[0], hits[1], hits[0] == hits[1])
        }
    }
    return ok
}
