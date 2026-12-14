package shmup

// Simulation: a vertical shooter. The ship flies at the bottom of a tall
// view; five waves of fighters come down in patterns (straight runs, sine
// weavers, divers, zigzaggers, turrets that stop and fire), then the boss.
// Shooting down a carrier drops a power-up (weapon level 1-3) or a bomb.
// A hit costs a life and a weapon level; a bomb clears every enemy bullet and
// hurts everything on screen. Fixed 60 Hz, deterministic from the seed.
// The bullet-hell mode (hell.odin) skips the waves: the boss alone, its
// patterns from emitters into a pooled bullet store.

import "core:math"
import "core:time"
import ve "voidengine:core"

STEP :: f32(1.0 / 60)
VIEW_W, VIEW_H :: 300, 400

LIVES :: 3
BOMBS :: 2
SHIP_SPEED :: f32(150)
FOCUS_SPEED :: f32(65)
SHIP_HIT_R :: f32(2.5)   // the hurtbox is the cockpit, not the wings
SHIP_BODY_R :: f32(9)    // pickups and enemy bodies touch this
BULLET_SPEED :: f32(430)
MARGIN :: f32(40)        // bullets and enemies beyond this are gone
BOSS_HP :: 420

Kind :: enum u8 { Straight, Sine, Dive, Zigzag, Turret, Boss }

Enemy :: struct {
    pos, vel: [2]f32,
    origin:   f32, // the x a weaver swings around
    t:        f32,
    hp:       int,
    max_hp:   int,
    kind:     Kind,
    reload:   f32,
    flash:    f32,
    carrier:  bool, // drops a pickup
    alive:    bool,
}

Bullet :: struct {
    pos, vel: [2]f32,
    team:     u8, // 0 player, 1 enemy
    dmg:      int,
    alive:    bool,
}

Pickup_Kind :: enum u8 { Power, Bomb }

Pickup :: struct {
    pos:   [2]f32,
    kind:  Pickup_Kind,
    alive: bool,
}

Wave_Def :: struct {
    kind:     Kind,
    count:    int,
    interval: f32,
    hp:       int,
}

// Five waves, then the boss (wave index len(WAVES)).
WAVES := [?]Wave_Def{
    {.Straight, 10, 0.45, 2},
    {.Sine, 10, 0.5, 3},
    {.Dive, 9, 0.55, 3},
    {.Zigzag, 10, 0.45, 4},
    {.Turret, 6, 1.1, 10},
}

Sim_Event :: enum u8 { Fire, Enemy_Hit, Enemy_Down, Player_Hit, Pickup, Bomb, Wave, Boss, Boss_Down, Game_Over }

Sim :: struct {
    pos:      [2]f32,
    lives:    int,
    bombs:    int,
    weapon:   int, // 1..3
    invuln:   f32,
    reload:   f32,
    enemies:  [dynamic]Enemy,
    bullets:  [dynamic]Bullet,
    pickups:  [dynamic]Pickup,
    rng:      ve.Rng,
    wave:     int, // index into WAVES; len(WAVES) is the boss
    spawned:  int,
    spawn_t:  f32,
    rest_t:   f32, // pause between waves
    boss:     int, // index of the boss in enemies, -1 none
    steps:    int,
    score:    int,
    kills:    int,
    hits:     int, // lives lost
    bombs_used: int,
    shots:    int,
    events:   bit_set[Sim_Event],
    blasts:   [dynamic][2]f32, // where enemies died this step (effects)
    sparks:   [dynamic][2]f32, // where bullets hit this step (effects)
    won, lost: bool,
    hell_on:  bool, // bullet-hell mode (hell.odin)
    hell:     Hell,
}

Sim_Input :: struct {
    move:  [2]f32, // -1..1 each, length <= 1
    fire:  bool,
    focus: bool,
    bomb:  bool, // pressed this step
}

sim_init :: proc(s: ^Sim, seed: u64) {
    s^ = {}
    s.pos = {VIEW_W / 2, VIEW_H - 46}
    s.lives = LIVES
    s.bombs = BOMBS
    s.weapon = 1
    s.rng = ve.rng_make(seed)
    s.rest_t = 1.5
    s.boss = -1
}

// The bullet-hell mode: five lives, power 2, the boss from the start.
sim_init_hell :: proc(s: ^Sim, seed: u64) {
    sim_init(s, seed)
    s.hell_on = true
    s.lives = HELL_LIVES
    s.weapon = 2
    s.wave = len(WAVES)
    s.rest_t = 1.2
    hell_init(&s.hell, &s.rng)
}

sim_destroy :: proc(s: ^Sim) {
    hell_destroy(&s.hell)
    delete(s.enemies); delete(s.bullets); delete(s.pickups)
    delete(s.blasts); delete(s.sparks)
    s^ = {}
}

sim_done :: proc(s: ^Sim) -> bool { return s.won || s.lost }

alive_enemies :: proc(s: ^Sim) -> int {
    n := 0
    for &e in s.enemies { if e.alive { n += 1 } }
    return n
}

boss_fraction :: proc(s: ^Sim) -> f32 {
    if s.boss < 0 { return 0 }
    b := &s.enemies[s.boss]
    return b.alive ? f32(b.hp) / f32(b.max_hp) : 0
}

@(private = "file")
add_bullet :: proc(s: ^Sim, b: Bullet) {
    for &o in s.bullets { if !o.alive { o = b; return } }
    append(&s.bullets, b)
}

@(private = "file")
add_enemy :: proc(s: ^Sim, e: Enemy) -> int {
    for &o, i in s.enemies { if !o.alive && i != s.boss { o = e; return i } }
    append(&s.enemies, e)
    return len(s.enemies) - 1
}

@(private = "file")
enemy_fire :: proc(s: ^Sim, from: [2]f32, dir: [2]f32, speed: f32) {
    l := max(math.sqrt(dir.x * dir.x + dir.y * dir.y), 1e-4)
    add_bullet(s, {pos = from, vel = dir / l * speed, team = 1, dmg = 1, alive = true})
}

@(private = "file")
spawn :: proc(s: ^Sim, def: Wave_Def) {
    e := Enemy{kind = def.kind, hp = def.hp, max_hp = def.hp, alive = true}
    e.reload = ve.rng_range_f(&s.rng, 0.8, 2.2)
    e.carrier = s.spawned % 5 == 4 // every fifth drops something
    x := ve.rng_range_f(&s.rng, 30, VIEW_W - 30)
    switch def.kind {
    case .Straight: e.pos = {x, -16}; e.vel = {0, 70}
    case .Sine: e.pos = {x, -16}; e.origin = x; e.vel = {0, 55}
    case .Dive: e.pos = {x, -16}; e.vel = {0, 40}
    case .Zigzag:
        e.pos = {s.spawned % 2 == 0 ? 20 : VIEW_W - 20, -16}
        e.vel = {s.spawned % 2 == 0 ? 70 : -70, 50}
    case .Turret: e.pos = {x, -20}; e.vel = {0, 60}; e.reload = 1.2; e.origin = 64 + f32(s.spawned % 3) * 24
    case .Boss:
    }
    add_enemy(s, e)
}

@(private = "file")
spawn_boss :: proc(s: ^Sim) {
    hp := s.hell_on ? PHASE_HP * len(PHASES) : BOSS_HP
    s.boss = add_enemy(s, Enemy{kind = .Boss, pos = {VIEW_W / 2, -40}, vel = {0, 30}, hp = hp, max_hp = hp, reload = 1.5, alive = true})
    s.events += {.Boss}
}

@(private = "file")
step_waves :: proc(s: ^Sim) {
    if s.wave > len(WAVES) { return }
    if s.wave == len(WAVES) { // the boss
        if s.boss < 0 {
            s.rest_t -= STEP
            if s.rest_t <= 0 { spawn_boss(s) }
        }
        return
    }
    def := WAVES[s.wave]
    if s.spawned >= def.count {
        if alive_enemies(s) > 0 { return }
        s.rest_t -= STEP
        if s.rest_t <= 0 {
            s.wave += 1
            s.spawned = 0
            s.spawn_t = 0
            s.rest_t = s.wave == len(WAVES) ? 2.5 : 1.2
            s.events += {.Wave}
        }
        return
    }
    if s.rest_t > 0 { s.rest_t -= STEP; return }
    s.spawn_t -= STEP
    if s.spawn_t <= 0 {
        spawn(s, def)
        s.spawned += 1
        s.spawn_t = def.interval
    }
}

@(private = "file")
step_enemy :: proc(s: ^Sim, e: ^Enemy) {
    e.t += STEP
    e.flash = max(e.flash - STEP, 0)
    to := s.pos - e.pos
    switch e.kind {
    case .Straight:
    case .Sine: e.pos.x = e.origin + math.sin(e.t * 2.6) * 50
    case .Dive: if e.t > 1.1 && e.vel.y < 180 { e.vel.y += 260 * STEP; e.vel.x = clamp(to.x, -60, 60) }
    case .Zigzag: if e.pos.x < 16 || e.pos.x > VIEW_W - 16 { e.vel.x = -e.vel.x; e.pos.x = clamp(e.pos.x, 16, VIEW_W - 16) }
    case .Turret: // parks on its row, fires, leaves after a while
        if e.t > 9 { e.vel = {0, 50} } else if e.pos.y > e.origin { e.vel = {0, 0} }
    case .Boss:
        if e.pos.y < 70 { e.vel = {0, 30} } else { e.vel = {math.sin(e.t * 0.7) * (s.hell_on ? 34 : 60), 0} }
        e.pos.x = clamp(e.pos.x, 50, VIEW_W - 50)
    }
    e.pos += e.vel * STEP
    if s.hell_on && e.kind == .Boss { return } // its patterns come from the emitters
    // fire
    e.reload -= STEP
    if e.reload > 0 || e.pos.y < 8 || e.pos.y > VIEW_H * 0.6 { return }
    switch e.kind {
    case .Straight, .Zigzag:
        enemy_fire(s, e.pos, {0, 1}, 95); e.reload = ve.rng_range_f(&s.rng, 1.8, 3.0)
    case .Sine, .Dive:
        enemy_fire(s, e.pos, to, 100); e.reload = ve.rng_range_f(&s.rng, 1.8, 3.2)
    case .Turret: // an aimed fan of three
        a := math.atan2(to.y, to.x)
        for k in -1 ..= 1 { enemy_fire(s, e.pos, {math.cos(a + f32(k) * 0.28), math.sin(a + f32(k) * 0.28)}, 90) }
        e.reload = 1.6
    case .Boss:
        if e.pos.y < 70 { return }
        phase2 := e.hp * 2 < e.max_hp
        if int(e.t / 4) % 2 == 0 { // a slow ring with a gap aimed at the ship
            n := phase2 ? 14 : 11
            a0 := math.atan2(to.y, to.x)
            for k in 0 ..< n {
                a := a0 + (f32(k) + 0.5) / f32(n) * 2 * math.PI
                enemy_fire(s, e.pos, {math.cos(a), math.sin(a)}, 70)
            }
            e.reload = phase2 ? 1.1 : 1.4
        } else { // aimed bursts from the wings
            for side in ([2]f32{-26, 26}) { enemy_fire(s, e.pos + {side, 10}, s.pos - (e.pos + {side, 10}), 120) }
            e.reload = phase2 ? 0.45 : 0.6
        }
    }
}

@(private = "file")
hurt_player :: proc(s: ^Sim) {
    if s.invuln > 0 || s.lost { return }
    s.lives -= 1
    s.hits += 1
    s.weapon = max(1, s.weapon - 1)
    s.invuln = 2
    s.events += {.Player_Hit}
    for &b in s.bullets { // a little room to recover
        d := b.pos - s.pos
        if b.team == 1 && d.x * d.x + d.y * d.y < 60 * 60 { b.alive = false }
    }
    if s.hell_on { hell_clear(&s.hell, s.pos, 70) }
    if s.lives <= 0 {
        s.lost = true
        s.events += {.Game_Over}
    }
}

@(private = "file")
kill :: proc(s: ^Sim, e: ^Enemy) {
    e.alive = false
    s.kills += 1
    append(&s.blasts, e.pos)
    s.events += {.Enemy_Down}
    switch e.kind {
    case .Straight, .Sine: s.score += 100
    case .Dive, .Zigzag: s.score += 150
    case .Turret: s.score += 400
    case .Boss:
        s.score += 10000 + s.lives * 2000 + s.bombs * 1000
        s.won = true
        s.events += {.Boss_Down}
        for &b in s.bullets { if b.team == 1 { b.alive = false } }
        if s.hell_on { s.score += 500 * hell_clear(&s.hell, {}, -1) / 10 }
    }
    if e.carrier {
        kind := Pickup_Kind.Power
        if s.weapon >= 3 || ve.rng_chance(&s.rng, 0.25) { kind = .Bomb }
        append(&s.pickups, Pickup{pos = e.pos, kind = kind, alive = true})
    }
}

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    clear(&s.blasts); clear(&s.sparks)
    s.steps += 1
    if sim_done(s) { return }
    s.invuln = max(s.invuln - STEP, 0)
    // the ship
    speed := in_.focus ? FOCUS_SPEED : SHIP_SPEED
    mv := in_.move
    if l := math.sqrt(mv.x * mv.x + mv.y * mv.y); l > 1 { mv /= l }
    s.pos += mv * speed * STEP
    s.pos.x = clamp(s.pos.x, 10, VIEW_W - 10)
    s.pos.y = clamp(s.pos.y, 40, VIEW_H - 14)
    s.reload -= STEP
    if in_.fire && s.reload <= 0 {
        s.reload = 1.0 / 11
        s.shots += 1
        s.events += {.Fire}
        add_bullet(s, {pos = s.pos + {0, -10}, vel = {0, -BULLET_SPEED}, dmg = 1, alive = true})
        if s.weapon >= 2 {
            add_bullet(s, {pos = s.pos + {-6, -6}, vel = {0, -BULLET_SPEED}, dmg = 1, alive = true})
            add_bullet(s, {pos = s.pos + {6, -6}, vel = {0, -BULLET_SPEED}, dmg = 1, alive = true})
        }
        if s.weapon >= 3 {
            add_bullet(s, {pos = s.pos + {-8, -4}, vel = {-90, -BULLET_SPEED * 0.95}, dmg = 1, alive = true})
            add_bullet(s, {pos = s.pos + {8, -4}, vel = {90, -BULLET_SPEED * 0.95}, dmg = 1, alive = true})
        }
    }
    if in_.bomb && s.bombs > 0 {
        s.bombs -= 1
        s.bombs_used += 1
        s.events += {.Bomb}
        s.invuln = max(s.invuln, 1)
        for &b in s.bullets { if b.team == 1 { b.alive = false } }
        if s.hell_on { hell_clear(&s.hell, {}, -1) }
        for &e in s.enemies {
            if !e.alive || e.pos.y < 0 { continue }
            e.hp -= e.kind == .Boss ? 25 : 8
            e.flash = 0.2
            if e.hp <= 0 { kill(s, &e) }
        }
    }
    step_waves(s)
    for &e in s.enemies {
        if !e.alive { continue }
        step_enemy(s, &e)
        if e.pos.y > VIEW_H + MARGIN || e.pos.x < -MARGIN || e.pos.x > VIEW_W + MARGIN { e.alive = false; continue } // got away
        d := e.pos - s.pos
        r := enemy_radius(e.kind) + SHIP_HIT_R + 3
        if d.x * d.x + d.y * d.y < r * r { // ramming hurts both
            hurt_player(s)
            if e.kind != .Boss { e.hp = 0; kill(s, &e) }
        }
    }
    // bullets
    for &b in s.bullets {
        if !b.alive { continue }
        b.pos += b.vel * STEP
        if b.pos.y < -MARGIN || b.pos.y > VIEW_H + MARGIN || b.pos.x < -MARGIN || b.pos.x > VIEW_W + MARGIN { b.alive = false; continue }
        if b.team == 1 {
            d := b.pos - s.pos
            if d.x * d.x + d.y * d.y < (SHIP_HIT_R + 2) * (SHIP_HIT_R + 2) {
                b.alive = false
                hurt_player(s)
            }
            continue
        }
        for &e in s.enemies {
            if !e.alive || e.pos.y < -8 { continue }
            d := b.pos - e.pos
            r := enemy_radius(e.kind) + 2
            if d.x * d.x + d.y * d.y > r * r { continue }
            b.alive = false
            e.hp -= b.dmg
            if e.kind != .Boss { e.flash = 0.06 } // the boss is under fire all the time: only bombs flash it
            append(&s.sparks, b.pos)
            s.events += {.Enemy_Hit}
            if e.hp <= 0 { kill(s, &e) }
            break
        }
    }
    if s.hell_on { step_hell(s) }
    // pickups drift down
    for &p in s.pickups {
        if !p.alive { continue }
        p.pos.y += 45 * STEP
        if p.pos.y > VIEW_H + MARGIN { p.alive = false; continue }
        d := p.pos - s.pos
        if d.x * d.x + d.y * d.y < (SHIP_BODY_R + 7) * (SHIP_BODY_R + 7) {
            p.alive = false
            s.events += {.Pickup}
            s.score += 250
            switch p.kind {
            case .Power: s.weapon = min(s.weapon + 1, 3)
            case .Bomb: s.bombs = min(s.bombs + 1, 3)
            }
        }
    }
}

// The pattern, its phases and the hits it lands (hell.odin does the bullets).
@(private = "file")
step_hell :: proc(s: ^Sim) {
    h := &s.hell
    if s.boss < 0 || !s.enemies[s.boss].alive { return }
    b := &s.enemies[s.boss]
    // the phase follows the hit points; a phase that runs out of time is skipped
    want := min((b.max_hp - b.hp) / PHASE_HP, len(PHASES) - 1)
    timed := false
    if want == h.phase && h.phase < len(PHASES) - 1 && h.phase_t > PHASE_TIME { // the last phase has no clock
        b.hp = b.max_hp - (h.phase + 1) * PHASE_HP
        want = h.phase + 1
        timed = true
    }
    if want != h.phase {
        if !timed { h.cleared += 1; s.score += 3000 }
        s.score += 10 * hell_clear(h, {}, -1) // every bullet on screen into points
        hell_set_phase(h, want, &s.rng)
        s.events += {.Wave}
        s.invuln = max(s.invuln, 0.8)
    }
    t0 := time.tick_now()
    hits := hell_step(s, b.pos + {0, 14}, b.pos.y >= 70)
    h.step_us = time.duration_microseconds(time.tick_since(t0))
    for _ in 0 ..< hits { hurt_player(s) }
    if h.gauge >= GRAZE_BOMB { h.gauge -= GRAZE_BOMB; s.bombs = min(s.bombs + 1, 3) }
}

enemy_radius :: proc(k: Kind) -> f32 {
    switch k {
    case .Straight, .Sine: return 9
    case .Dive, .Zigzag: return 8
    case .Turret: return 12
    case .Boss: return 30
    }
    return 8
}

sim_hash :: proc(s: ^Sim) -> u64 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    ve.ser_write_f32(&w, s.pos.x); ve.ser_write_f32(&w, s.pos.y)
    for v in ([]int{s.lives, s.bombs, s.weapon, s.score, s.kills, s.steps, s.wave, s.shots}) { ve.ser_write_i32(&w, i32(v)) }
    for &e in s.enemies { ve.ser_write_f32(&w, e.pos.x); ve.ser_write_f32(&w, e.pos.y); ve.ser_write_i32(&w, i32(e.hp)); ve.ser_write_bool(&w, e.alive) }
    for &b in s.bullets { if b.alive { ve.ser_write_f32(&w, b.pos.x); ve.ser_write_f32(&w, b.pos.y) } }
    if s.hell_on {
        for v in ([]int{s.hell.live, s.hell.fired, s.hell.graze, s.hell.phase}) { ve.ser_write_i32(&w, i32(v)) }
        for &b in s.hell.bullets { if b.alive { ve.ser_write_f32(&w, b.pos.x); ve.ser_write_f32(&w, b.pos.y) } }
    }
    return ve.ser_hash(w.buf[:])
}

// Invariants after every step.
sim_check :: proc(s: ^Sim) -> (bool, string) {
    if s.pos.x < 0 || s.pos.x > VIEW_W || s.pos.y < 0 || s.pos.y > VIEW_H { return false, "ship left the view" }
    for &b in s.bullets {
        if b.alive && (b.pos.y < -MARGIN || b.pos.y > VIEW_H + MARGIN || b.pos.x < -MARGIN || b.pos.x > VIEW_W + MARGIN) { return false, "bullet beyond the margin" }
    }
    for &e in s.enemies {
        if e.alive && (e.hp <= 0 || e.pos.y > VIEW_H + MARGIN) { return false, "dead or lost enemy still alive" }
    }
    if s.hell_on {
        live := 0
        for &b in s.hell.bullets {
            if !b.alive { continue }
            live += 1
            if b.pos.y < -MARGIN || b.pos.y > VIEW_H + MARGIN || b.pos.x < -MARGIN || b.pos.x > VIEW_W + MARGIN { return false, "pattern bullet beyond the margin" }
        }
        if live != s.hell.live || live + len(s.hell.free) != len(s.hell.bullets) { return false, "bullet pool count off" }
    }
    if s.lives < 0 || s.lives > (s.hell_on ? HELL_LIVES : LIVES) || s.weapon < 1 || s.weapon > 3 || s.bombs < 0 { return false, "counter out of range" }
    if s.won && s.lost { return false, "won and lost" }
    return true, ""
}

// ---------------------------------------------------------------------------
// Pilots. The good one lines up under its target and holds fire while it
// steers away from bullets it predicts will pass close, bombing only when a
// hit looks certain. The bad one never fires and flies at the nearest enemy.
// ---------------------------------------------------------------------------

autopilot :: proc(s: ^Sim) -> (in_: Sim_Input) {
    if s.hell_on { return hell_autopilot(s) }
    in_.fire = true
    // the target: the boss, else the lowest enemy on screen, else the middle
    tx := f32(VIEW_W / 2)
    best := f32(-1e9)
    for &e in s.enemies {
        if !e.alive || e.pos.y < 0 { continue }
        y := e.kind == .Boss ? f32(1e6) : e.pos.y
        if y > best { best, tx = y, e.pos.x }
    }
    for &p in s.pickups { if p.alive && p.pos.y > s.pos.y - 120 && abs(p.pos.x - s.pos.x) < 90 { tx = p.pos.x } }
    home := [2]f32{tx, VIEW_H - 50}
    want := (home - s.pos) / 30
    // dodge: bullets whose path comes near over the next 0.6 s
    danger, close := f32(0), 0
    dodge: [2]f32
    for &b in s.bullets {
        if !b.alive || b.team != 1 { continue }
        for k in 1 ..= 6 {
            t := f32(k) * 0.1
            p := b.pos + b.vel * t
            d := s.pos - p
            l2 := d.x * d.x + d.y * d.y
            if l2 > 26 * 26 { continue }
            l := max(math.sqrt(l2), 0.5)
            w := (1 - l / 26) * (1.2 - t)
            side := d.x
            if abs(side) < 0.5 { side = s.pos.x < VIEW_W / 2 ? 1 : -1 } // straight down at us: step aside
            dodge += {math.sign(side) * 2.2, d.y / l * 0.6} * w * 3
            danger += w
            if k <= 2 && l < 9 { close += 1 }
            break
        }
    }
    for &e in s.enemies { // do not ram
        if !e.alive { continue }
        d := s.pos - e.pos
        r := enemy_radius(e.kind) + 22
        if l2 := d.x * d.x + d.y * d.y; l2 < r * r {
            l := max(math.sqrt(l2), 0.5)
            dodge += d / l * 2.5
            danger += 0.5
        }
    }
    v := want + dodge
    if danger > 0.2 { v = dodge + want * 0.2 }
    if l := math.sqrt(v.x * v.x + v.y * v.y); l > 1 { v /= l }
    in_.move = v
    in_.focus = danger > 0.2 && danger < 1.2 // fine steps through a gap
    in_.bomb = close >= 2 && s.invuln <= 0 && s.bombs > 0
    return
}

bad_pilot :: proc(s: ^Sim) -> (in_: Sim_Input) {
    best, bd := -1, f32(1e18)
    for &e, i in s.enemies {
        if !e.alive || e.pos.y < 0 { continue }
        d := e.pos - s.pos
        if l := d.x * d.x + d.y * d.y; l < bd { bd, best = l, i }
    }
    if best >= 0 {
        d := s.enemies[best].pos - s.pos
        l := max(math.sqrt(d.x * d.x + d.y * d.y), 1)
        in_.move = d / l
    }
    return
}
