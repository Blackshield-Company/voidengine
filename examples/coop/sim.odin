package coop

// The game: the players, one team, hold the lantern in the middle of a
// walled yard against ten waves that come through the gates, one gate a
// player. Each player shoots the nearest creature in reach (auto-aim) and
// can dash. Crawlers are quick, brutes are slow and tough, spitters lob
// acid that lands where it was aimed after a moment (the circle shows
// where). A player at 0 health goes down and bleeds out in 20 s unless a
// teammate stands by them for 2 s (a revive); one who bleeds out is back at
// the next wave. The team loses when the lantern breaks or everyone is down
// at once; it wins when the tenth wave is cleared.
//
// The server steps this World; a client draws a World of its own (`view`)
// filled from snapshots (online.odin); the bots read either one through the
// same fields.

import "core:fmt"
import "core:math"
import ve "voidengine:core"

HZ :: 60
DT :: f32(1.0 / 60)
MAP_W :: f32(64)
MAP_H :: f32(34)
MAX_PLAYERS :: 4
WAVES :: 10
LANTERN :: [2]f32{32, 17}
LANTERN_HP :: f32(1100)
PLAYER_HP :: f32(120)
SPEED :: f32(6)
DASH_SPEED :: f32(3) // times SPEED
DASH_TIME :: f32(0.2)
DASH_COOL :: f32(3)
SHOOT_RANGE :: f32(12)
SHOOT_COOL :: f32(0.18)
SHOOT_DMG :: f32(14)
REVIVE_R :: f32(1.8)
REVIVE_TIME :: f32(2)
BLEED_TIME :: f32(20)
WAVE_BREAK :: f32(5)
FIRST_ENEMY_ID :: 100

GATES := [MAX_PLAYERS][2]f32{{1, 17}, {32, 1}, {63, 17}, {32, 33}} // west, north, east, south
GATE_NAME := [MAX_PLAYERS]string{"west", "north", "east", "south"}

Enemy_Kind :: enum u8 { Crawler, Brute, Spitter }

Enemy_Def :: struct {
    hp, speed, dmg, reach, cool: f32,
    radius: f32,
}

ENEMIES := [Enemy_Kind]Enemy_Def{
    .Crawler = {hp = 36, speed = 4.6, dmg = 7, reach = 0.9, cool = 0.7, radius = 0.45},
    .Brute = {hp = 160, speed = 2.2, dmg = 20, reach = 1.2, cool = 1.4, radius = 0.8},
    .Spitter = {hp = 50, speed = 2.8, dmg = 18, reach = 9, cool = 2.6, radius = 0.5},
}

Enemy :: struct {
    id:    u32,
    kind:  Enemy_Kind,
    gate:  u8,
    pos:   [2]f32,
    hp:    f32,
    maxhp: f32,
    cool:  f32,
    face:  f32,
}

Lob :: struct {
    at:  [2]f32,
    t:   f32, // seconds until it lands
    dmg: f32,
}

LOB_TIME :: f32(0.8)
LOB_R :: f32(1.6)

Player :: struct {
    pos:      [2]f32,
    face:     f32,
    hp:       f32,
    dash_t:   f32, // > 0 while dashing
    dash_cd:  f32,
    cool:     f32,
    down:     bool,
    dead:     bool, // bled out: back at the next wave
    bleed:    f32,  // seconds left while down
    revive:   f32,  // revive progress (s)
    active:   bool, // a seat in this match
    kills:    int,
    revives:  int,
    downs:    int,
    ev:       bit_set[Event], // since its client's last snapshot
}

player_up :: proc "contextless" (p: ^Player) -> bool { return p.active && !p.down && !p.dead }

Event :: enum u8 { Shot, Dash, Hit, Kill, Down, Revive, Bleed_Out, Lob, Splash, Lantern_Hit, Wave, Clear, Won, Lost }

Fx_Kind :: enum u8 { Tracer, Splash, Burst, Revive }

Fx :: struct {
    kind:     Fx_Kind,
    from, to: [2]f32,
    t:        f32,
}

FX_LIFE := [Fx_Kind]f32{.Tracer = 0.1, .Splash = 0.4, .Burst = 0.3, .Revive = 0.6}

World :: struct {
    seed:     u64,
    seats:    int,
    players:  [MAX_PLAYERS]Player,
    enemies:  [dynamic]Enemy, // in id order
    lobs:     [dynamic]Lob,
    fx:       [dynamic]Fx,
    log:      [dynamic]string,
    lantern:  f32,
    wave:     int,
    to_spawn: [MAX_PLAYERS][dynamic]Enemy_Kind, // queued per gate
    spawn_t:  f32,
    break_t:  f32, // > 0 between waves
    next_id:  u32,
    t:        f32,
    over:     bool,
    won:      bool,
    frozen:   bool, // the online check's quiet phase: only the players move
    view:     bool,
    me:       int,
    events:   bit_set[Event],
    rng:      ve.Rng,
    frame:    int,
    killed:   int,
    left:     int, // a view: creatures left in the wave (from the extras)
}

world_init :: proc(w: ^World, seed: u64, seats: int, view := false) {
    w.seed, w.seats, w.view, w.me = seed, clamp(seats, 1, MAX_PLAYERS), view, -1
    w.lantern = LANTERN_HP
    w.next_id = FIRST_ENEMY_ID
    w.rng = ve.rng_make(ve.rng_seed_derive(seed, 5))
    for i in 0 ..< w.seats {
        p := &w.players[i]
        p.active, p.hp = true, PLAYER_HP
        p.pos = LANTERN + (GATES[i] - LANTERN) * 0.25
    }
    w.break_t = 3
}

world_destroy :: proc(w: ^World) {
    delete(w.enemies)
    delete(w.lobs)
    delete(w.fx)
    for q in w.to_spawn { delete(q) }
    for s in w.log { delete(s) }
    delete(w.log)
    w^ = {}
}

log_push :: proc(w: ^World, s: string) {
    if w.view { append(&w.log, fmt.aprint(s)) }
}

dist :: proc "contextless" (a, b: [2]f32) -> f32 {
    d := b - a
    return math.sqrt(d.x * d.x + d.y * d.y)
}

dir_to :: proc "contextless" (a, b: [2]f32) -> [2]f32 {
    d := b - a
    l := math.sqrt(d.x * d.x + d.y * d.y)
    return l > 1e-4 ? d / l : {}
}

Player_Input :: struct {
    move:  [2]f32,
    shoot: bool,
    dash:  bool,
}

// The one movement rule, on the server and in a client's prediction: walk,
// or dash (a burst in the move direction), inside the yard.
player_move :: proc "contextless" (pos: [2]f32, dash_t, dash_cd: ^f32, in_: Player_Input) -> [2]f32 {
    d := in_.move
    l := math.sqrt(d.x * d.x + d.y * d.y)
    if l > 1 { d /= l }
    if in_.dash && dash_cd^ <= 0 && l > 0.2 { dash_t^, dash_cd^ = DASH_TIME, DASH_COOL }
    speed := SPEED
    if dash_t^ > 0 { speed *= DASH_SPEED; dash_t^ = max(dash_t^ - DT, 0) }
    dash_cd^ = max(dash_cd^ - DT, 0)
    p := pos + d * speed * DT
    return {clamp(p.x, 1, MAP_W - 1), clamp(p.y, 1, MAP_H - 1)}
}

// The nearest living creature within r of p (-1 none).
nearest_enemy :: proc(w: ^World, p: [2]f32, r: f32) -> int {
    best, bi := r, -1
    for &e, i in w.enemies {
        if d := dist(e.pos, p); d <= best { best, bi = d, i }
    }
    return bi
}

fx_add :: proc(w: ^World, kind: Fx_Kind, from, to: [2]f32) { append(&w.fx, Fx{kind = kind, from = from, to = to}) }

player_step :: proc(w: ^World, i: int, in_: Player_Input) {
    p := &w.players[i]
    if !p.active { return }
    if p.dead { return }
    if p.down {
        p.bleed -= DT
        // a teammate by them revives
        helped := false
        for &q, j in w.players { if j != i && player_up(&q) && dist(q.pos, p.pos) <= REVIVE_R { helped = true } }
        p.revive = helped ? p.revive + DT : max(p.revive - DT * 0.5, 0)
        if p.revive >= REVIVE_TIME {
            p.down, p.revive, p.hp = false, 0, PLAYER_HP * 0.5
            p.ev += {.Revive}
            w.events += {.Revive}
            fx_add(w, .Revive, p.pos, p.pos)
            for &q, j in w.players { if j != i && player_up(&q) && dist(q.pos, p.pos) <= REVIVE_R { q.revives += 1; break } }
        } else if p.bleed <= 0 {
            p.down, p.dead = false, true
            p.ev += {.Bleed_Out}
            w.events += {.Bleed_Out}
        }
        return
    }
    cd_was := p.dash_cd
    p.pos = player_move(p.pos, &p.dash_t, &p.dash_cd, in_)
    if p.dash_cd > cd_was { p.ev += {.Dash} }
    if in_.move.x * in_.move.x + in_.move.y * in_.move.y > 0.04 { p.face = math.atan2(in_.move.y, in_.move.x) }
    p.cool = max(p.cool - DT, 0)
    if in_.shoot && p.cool <= 0 {
        if k := nearest_enemy(w, p.pos, SHOOT_RANGE); k >= 0 {
            e := &w.enemies[k]
            e.hp -= SHOOT_DMG
            p.face = math.atan2(e.pos.y - p.pos.y, e.pos.x - p.pos.x)
            fx_add(w, .Tracer, p.pos, e.pos)
            p.cool = SHOOT_COOL
            p.ev += {.Shot}
            if e.hp <= 0 { p.kills += 1 }
        }
    }
}

hurt_player :: proc(w: ^World, i: int, dmg: f32) {
    p := &w.players[i]
    if !player_up(p) { return }
    p.hp -= dmg
    p.ev += {.Hit}
    if p.hp <= 0 {
        p.hp, p.down, p.bleed, p.revive = 0, true, BLEED_TIME, 0
        p.downs += 1
        p.ev += {.Down}
        w.events += {.Down}
    }
}

enemy_step :: proc(w: ^World, i: int) {
    e := &w.enemies[i]
    d := ENEMIES[e.kind]
    e.cool = max(e.cool - DT, 0)
    // the nearest player standing within 5 (spitters: in their reach), else the lantern
    aggro := e.kind == .Spitter ? d.reach : f32(5)
    target := LANTERN
    tp := -1
    best := aggro
    for &p, j in w.players {
        if !player_up(&p) { continue }
        if dd := dist(p.pos, e.pos); dd <= best { best, tp, target = dd, j, p.pos }
    }
    reach := d.reach + (tp < 0 ? 1.4 : 0.4)
    if dist(e.pos, target) <= reach {
        if e.cool <= 0 {
            e.cool = d.cool
            if e.kind == .Spitter {
                append(&w.lobs, Lob{at = target, t = LOB_TIME, dmg = d.dmg})
                w.events += {.Lob}
            } else if tp >= 0 {
                hurt_player(w, tp, d.dmg)
            } else {
                w.lantern = max(w.lantern - d.dmg, 0)
                w.events += {.Lantern_Hit}
            }
        }
        e.face = math.atan2(target.y - e.pos.y, target.x - e.pos.x)
        return
    }
    v := dir_to(e.pos, target)
    e.pos += v * d.speed * DT
    e.face = math.atan2(v.y, v.x)
}

wave_start :: proc(w: ^World) {
    w.wave += 1
    n := 2 + w.wave
    for g in 0 ..< w.seats {
        q := &w.to_spawn[g]
        clear(q)
        for k in 0 ..< n {
            kind := Enemy_Kind.Crawler
            if w.wave >= 3 && k % 4 == 3 { kind = .Brute }
            if w.wave >= 2 && k % 3 == 2 { kind = .Spitter }
            append(q, kind)
        }
    }
    // the fallen are back, the standing patch up
    for &p, i in w.players {
        if !p.active { continue }
        if player_up(&p) { p.hp = min(p.hp + PLAYER_HP * 0.5, PLAYER_HP) }
        if !p.dead { continue }
        p.dead, p.hp = false, PLAYER_HP
        p.pos = LANTERN + (GATES[i] - LANTERN) * 0.2
    }
    w.spawn_t = 0
    w.events += {.Wave}
}

spawn_tick :: proc(w: ^World) {
    w.spawn_t -= DT
    if w.spawn_t > 0 { return }
    w.spawn_t = 0.7
    hp_k := 1 + 0.05 * f32(w.wave - 1)
    for g in 0 ..< w.seats {
        q := &w.to_spawn[g]
        if len(q) == 0 { continue }
        kind := q[0]
        ordered_remove(q, 0)
        d := ENEMIES[kind]
        jitter := [2]f32{ve.rng_range_f(&w.rng, -1.5, 1.5), ve.rng_range_f(&w.rng, -1.5, 1.5)}
        if g % 2 == 0 { jitter.x = 0 } else { jitter.y = 0 }
        append(&w.enemies, Enemy{id = w.next_id, kind = kind, gate = u8(g), pos = GATES[g] + jitter, hp = d.hp * hp_k, maxhp = d.hp * hp_k})
        w.next_id += 1
    }
}

queued :: proc(w: ^World) -> (n: int) {
    for q in w.to_spawn { n += len(q) }
    return
}

world_step :: proc(w: ^World, ins: []Player_Input) {
    if w.over { return }
    w.frame += 1
    if w.frozen {
        for i in 0 ..< w.seats {
            p := &w.players[i]
            if player_up(p) { p.pos = player_move(p.pos, &p.dash_t, &p.dash_cd, ins[i]) }
        }
        return
    }
    w.t += DT
    if w.break_t > 0 {
        w.break_t -= DT
        if w.break_t <= 0 { wave_start(w) }
    } else {
        spawn_tick(w)
    }
    for i in 0 ..< w.seats { player_step(w, i, ins[i]) }
    for i in 0 ..< len(w.enemies) { enemy_step(w, i) }
    // acid lands
    for i := len(w.lobs) - 1; i >= 0; i -= 1 {
        l := &w.lobs[i]
        l.t -= DT
        if l.t > 0 { continue }
        for j in 0 ..< w.seats { if dist(w.players[j].pos, l.at) <= LOB_R { hurt_player(w, j, l.dmg) } }
        if dist(LANTERN, l.at) <= LOB_R + 1 { w.lantern = max(w.lantern - l.dmg, 0); w.events += {.Lantern_Hit} }
        fx_add(w, .Splash, l.at, l.at)
        w.events += {.Splash}
        ordered_remove(&w.lobs, i)
    }
    for i := len(w.enemies) - 1; i >= 0; i -= 1 {
        if w.enemies[i].hp > 0 { continue }
        fx_add(w, .Burst, w.enemies[i].pos, w.enemies[i].pos)
        ordered_remove(&w.enemies, i)
        w.killed += 1
        w.events += {.Kill}
    }
    for &f in w.fx { f.t += DT }
    for i := len(w.fx) - 1; i >= 0; i -= 1 { if w.fx[i].t >= FX_LIFE[w.fx[i].kind] { ordered_remove(&w.fx, i) } }
    if w.break_t <= 0 && w.wave > 0 && len(w.enemies) == 0 && queued(w) == 0 {
        w.events += {.Clear}
        if w.wave >= WAVES { w.over, w.won = true, true; return }
        w.break_t = WAVE_BREAK
    }
    standing := 0
    for i in 0 ..< w.seats { if player_up(&w.players[i]) { standing += 1 } }
    if w.lantern <= 0 || standing == 0 { w.over, w.won = true, false }
}

world_hash :: proc(w: ^World) -> u64 {
    s: ve.Ser_Writer
    defer ve.ser_writer_destroy(&s)
    ve.ser_write_f32(&s, w.t)
    ve.ser_write_f32(&s, w.lantern)
    ve.ser_write_i32(&s, i32(w.wave))
    for &p in w.players {
        ve.ser_write_f32(&s, p.pos.x); ve.ser_write_f32(&s, p.pos.y); ve.ser_write_f32(&s, p.hp)
        ve.ser_write_i32(&s, i32(p.kills)); ve.ser_write_i32(&s, i32(p.downs))
    }
    for &e in w.enemies { ve.ser_write_u32(&s, e.id); ve.ser_write_f32(&s, e.pos.x); ve.ser_write_f32(&s, e.pos.y); ve.ser_write_f32(&s, e.hp) }
    return ve.ser_hash(s.buf[:])
}

world_check :: proc(w: ^World) -> string {
    if w.lantern < 0 || w.lantern > LANTERN_HP { return "lantern health" }
    for &p, i in w.players {
        if !p.active { continue }
        if p.pos.x < 0 || p.pos.y < 0 || p.pos.x > MAP_W || p.pos.y > MAP_H { return fmt.tprintf("player %d left the yard", i) }
        if p.hp < 0 || p.hp > PLAYER_HP { return fmt.tprintf("player %d health %.1f", i, p.hp) }
        if p.down && p.dead { return "down and dead at once" }
    }
    for &e, i in w.enemies {
        if e.hp <= 0 { return "a dead creature still in" }
        if i > 0 && w.enemies[i - 1].id >= e.id { return "creatures out of id order" }
        if e.pos.x < -1 || e.pos.y < -1 || e.pos.x > MAP_W + 1 || e.pos.y > MAP_H + 1 { return "a creature left the yard" }
    }
    return ""
}

// --- the bots --------------------------------------------------------------------

Skill :: enum u8 {
    Good, // holds its gate, kites, dashes to and revives a downed teammate
    Idle, // the bad pilot: stands still and never shoots
}

Brain :: struct {
    t: int,
}

guard_point :: proc(i: int) -> [2]f32 { return LANTERN + (GATES[i] - LANTERN) * 0.4 }

// What a bot does this tick, from what it can see of w.
brain_input :: proc(w: ^World, i: int, b: ^Brain, skill: Skill) -> (in_: Player_Input) {
    b.t += 1
    p := &w.players[i]
    if !player_up(p) || skill == .Idle || w.over { return }
    gp := guard_point(i)
    // a downed teammate: go to them when the own gate is quiet or they are close
    for &q, j in w.players {
        if j == i || !q.active || !q.down { continue }
        // only the nearest teammate standing goes; the others hold their gates
        nearest := true
        for &o, k in w.players {
            if k == i || k == j || !player_up(&o) { continue }
            if dk, di := dist(o.pos, q.pos), dist(p.pos, q.pos); dk < di || (dk == di && k < i) { nearest = false }
        }
        if !nearest { continue }
        quiet := nearest_enemy(w, gp, 7) < 0
        if quiet || dist(q.pos, p.pos) < 6 || q.bleed < 8 {
            if dist(q.pos, p.pos) > REVIVE_R * 0.6 {
                in_.move = dir_to(p.pos, q.pos)
                in_.dash = dist(q.pos, p.pos) > 8
            }
            in_.shoot = true
            return
        }
    }
    in_.shoot = true
    // kite: back off a melee creature that is close
    if k := nearest_enemy(w, p.pos, 2.2); k >= 0 && w.enemies[k].kind != .Spitter {
        away := dir_to(w.enemies[k].pos, p.pos)
        to_gp := dir_to(p.pos, gp)
        in_.move = away * 0.8 + to_gp * 0.3
        if p.hp < PLAYER_HP * 0.4 { in_.dash = true }
        return
    }
    // step out of landing acid
    for &l in w.lobs {
        if dist(l.at, p.pos) < LOB_R + 0.3 { in_.move = dir_to(l.at, p.pos); return }
    }
    if dist(p.pos, gp) > 1 { in_.move = dir_to(p.pos, gp) }
    return
}
