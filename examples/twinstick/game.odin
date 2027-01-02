package twinstick

// Simulation: a neon arena with pillars. The player moves with one stick and
// aims / fires with the other; waves of chasers and shooters come through
// the four gates. Fixed 60 Hz, deterministic from the seed.

import "core:math"
import ve "voidengine:core"

TILE :: f32(16)
STEP :: f32(1.0 / 60)

ARENA := [?]string{
    "##############..##############",
    "#............................#",
    "#............................#",
    "#....##..............##......#",
    "#....##..............##......#",
    "#............................#",
    "#...........####.............#",
    "..............................",
    "..............................",
    "#...........####.............#",
    "#............................#",
    "#....##..............##......#",
    "#....##..............##......#",
    "#............................#",
    "#............................#",
    "#............................#",
    "##############..##############",
}

// spawn points just outside the four gates
GATES := [4][2]f32{{15 * 16, -12}, {15 * 16, 17 * 16 + 12}, {-12, 8 * 16}, {30 * 16 + 12, 8 * 16}}

Enemy :: struct {
    body:   ve.Rect2,
    mover:  ve.Topdown_Mover,
    hp:     f32,
    kind:   u8, // 0 chaser, 1 shooter
    reload: f32,
    flash:  f32,
    alive:  bool,
}

Sim_Event :: enum u8 { Fire, Enemy_Hit, Enemy_Down, Player_Hit, Wave, Wall_Hit, Dash }

Sim :: struct {
    grid:    ve.Collision_Grid,
    nav:     ve.Nav_Grid,
    body:    ve.Rect2,
    mover:   ve.Topdown_Mover,
    hp:      ve.Health,
    aim:     [2]f32,
    reload:  f32,
    enemies: [dynamic]Enemy,
    shots:   ve.Projectile2D_Pool, // player (team 0) and enemy (team 1) bullets
    waves:   ve.Wave_Spawner,
    rng:     ve.Rng,
    steps:   int,
    score:   int,
    kills:   int,
    events:  bit_set[Sim_Event],
    hits:    [dynamic]ve.Projectile2D_Hit,    // this step (for effects)
    impacts: [dynamic]ve.Projectile2D_Impact, // this step
    done:    bool,
}

Sim_Input :: struct {
    move: [2]f32,
    aim:  [2]f32, // unit or zero (keep the last aim)
    fire: bool,
    dash: bool,
}

WAVES := [?]ve.Wave_Def{
    {count = 6, interval = 0.45, kind = 0},
    {count = 4, interval = 0.8, kind = 1},
    {count = 12, interval = 0.3, kind = 2}, // mixed
    {count = 8, interval = 0.5, kind = 2, timeout = 25},
}

PLAYER_PARAMS :: ve.Topdown_Params{max_speed = 120, accel = 1400, friction = 1600, dash_speed = 330, dash_time = 0.12, dash_cooldown = 0.8, knock_decay = 10}
CHASER_PARAMS :: ve.Topdown_Params{max_speed = 58, accel = 500, friction = 500, knock_decay = 8}
SHOOTER_PARAMS :: ve.Topdown_Params{max_speed = 44, accel = 400, friction = 400, knock_decay = 8}
BULLET_SPEED :: f32(380)
ENEMY_BULLET_SPEED :: f32(130)

sim_init :: proc(s: ^Sim, seed: u64) {
    s.grid = ve.collision_grid_from_strings(ARENA[:], TILE)
    s.grid.edge_solid = false // the gates open onto the outside
    s.nav = ve.topdown_nav_from_grid(&s.grid)
    s.body = {15 * TILE - 5, 8 * TILE + 20, 10, 10}
    s.hp = ve.health_make(8)
    s.aim = {1, 0}
    s.rng = ve.rng_make(seed)
    s.waves = ve.wave_spawner_make(WAVES[:], 1.0)
}

sim_destroy :: proc(s: ^Sim) {
    ve.collision_grid_destroy(&s.grid)
    ve.nav_grid_destroy(&s.nav)
    delete(s.enemies)
    ve.projectile2d_destroy(&s.shots)
    delete(s.hits); delete(s.impacts)
    s^ = {}
}

alive :: proc(s: ^Sim) -> int {
    n := 0
    for &e in s.enemies { if e.alive { n += 1 } }
    return n
}

spawn :: proc(s: ^Sim, kind: u8) {
    k := kind
    if k == 2 { k = ve.rng_chance(&s.rng, 0.35) ? 1 : 0 }
    g := GATES[ve.rng_range_i(&s.rng, 0, 3)]
    r := k == 1 ? f32(7) : f32(6)
    e := Enemy{body = {g.x - r, g.y - r, 2 * r, 2 * r}, hp = k == 1 ? 3 : 2, kind = k, alive = true, reload = ve.rng_range_f(&s.rng, 0.8, 1.6)}
    // reuse a dead slot so indices stay small (hit masks)
    for &o in s.enemies { if !o.alive { o = e; return } }
    append(&s.enemies, e)
}

in_arena :: proc(r: ve.Rect2) -> bool { return r.x > 0 && r.y > 0 && r.x + r.w < 30 * TILE && r.y + r.h < 17 * TILE }

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    clear(&s.hits); clear(&s.impacts)
    s.steps += 1
    if s.done { return }
    ve.health_tick(&s.hp, STEP)
    if in_.aim != {} { s.aim = in_.aim }
    dashes := s.mover.dashes
    ve.topdown_step(&s.mover, &s.body, &s.grid, in_.move, in_.dash, PLAYER_PARAMS, STEP)
    if s.mover.dashes != dashes { s.events += {.Dash} }
    // keep the player inside the arena (the gates are for enemies)
    s.body.x = clamp(s.body.x, 2, 30 * TILE - s.body.w - 2)
    s.body.y = clamp(s.body.y, 2, 17 * TILE - s.body.h - 2)
    pc := ve.topdown_centre(s.body)
    s.reload -= STEP
    if in_.fire && s.reload <= 0 {
        s.reload = 1.0 / 9
        ve.projectile2d_fire(&s.shots, pc + s.aim * 7, s.aim, BULLET_SPEED, 2, 1, 1.2, 0)
        s.events += {.Fire}
    }
    // waves
    n, kind, started := ve.wave_spawner_step(&s.waves, STEP, alive(s))
    if started { s.events += {.Wave} }
    for _ in 0 ..< n { spawn(s, kind) }
    // enemies
    for &e in s.enemies {
        if !e.alive { continue }
        e.flash = max(e.flash - STEP, 0)
        ec := ve.topdown_centre(e.body)
        d := pc - ec
        l := max(math.sqrt(d.x * d.x + d.y * d.y), 1e-3)
        want := ve.topdown_seek(&s.nav, ec, pc, 2) // round the pillars
        params := CHASER_PARAMS
        if e.kind == 1 {
            params = SHOOTER_PARAMS
            // keep a ring around the player, circling
            if l < 90 { want = -d / l } else if l < 130 { want = {-d.y / l, d.x / l} }
            e.reload -= STEP
            if e.reload <= 0 && l < 220 && in_arena(e.body) {
                e.reload = 1.7
                ve.projectile2d_fire(&s.shots, ec, d, ENEMY_BULLET_SPEED, 3, 1, 3, 1, 0, 1)
            }
        }
        if !in_arena(e.body) { // come in through the gate first
            want = [2]f32{15 * TILE, 8.5 * TILE} - ec
            want /= max(math.sqrt(want.x * want.x + want.y * want.y), 1e-3)
        }
        // separation: do not stack on other enemies
        for &o in s.enemies {
            if !o.alive || &o == &e { continue }
            sd := ec - ve.topdown_centre(o.body)
            sl2 := sd.x * sd.x + sd.y * sd.y
            if sl2 < 14 * 14 { want += sl2 > 1e-4 ? sd / math.sqrt(sl2) * 0.8 : {0.8, 0} }
        }
        ve.topdown_step(&e.mover, &e.body, &s.grid, ve.topdown_input_dir(want), false, params, STEP)
        if ve.rect2_overlaps(e.body, s.body) {
            if applied, _ := ve.health_damage(&s.hp, 1, 0.7); applied > 0 {
                ve.topdown_knockback(&s.mover, ec, pc, 260)
                s.events += {.Player_Hit}
            }
        }
    }
    // bullets
    imp := ve.projectile2d_step(&s.shots, &s.grid, STEP)
    if len(imp) > 0 { s.events += {.Wall_Hit}; append(&s.impacts, ..imp) }
    targets := make([]ve.Circle2, len(s.enemies) + 1, context.temp_allocator)
    for &e, i in s.enemies {
        if e.alive { targets[i] = {pos = ve.topdown_centre(e.body), radius = e.body.w / 2, team = 1} }
    }
    targets[len(s.enemies)] = {pos = pc, radius = 4, team = 0} // a small hurtbox
    for h in ve.projectile2d_collide(&s.shots, targets) {
        append(&s.hits, h)
        if h.target == len(s.enemies) {
            if applied, _ := ve.health_damage(&s.hp, 1, 0.7); applied > 0 { s.events += {.Player_Hit} }
            continue
        }
        e := &s.enemies[h.target]
        e.hp -= h.damage
        e.flash = 0.08
        ve.topdown_knockback(&e.mover, h.pos - h.vel * 0.01, ve.topdown_centre(e.body), 90)
        s.events += {.Enemy_Hit}
        if e.hp <= 0 && e.alive {
            e.alive = false
            s.kills += 1
            s.score += e.kind == 1 ? 250 : 100
            s.events += {.Enemy_Down}
        }
    }
    if ve.wave_spawner_done(&s.waves) && alive(s) == 0 { s.done = true }
}

sim_hash :: proc(s: ^Sim) -> u64 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    for v in ([]f32{s.body.x, s.body.y, s.mover.vel.x, s.mover.vel.y, s.hp.hp, s.aim.x, s.aim.y}) { ve.ser_write_f32(&w, v) }
    for &e in s.enemies { ve.ser_write_f32(&w, e.body.x); ve.ser_write_f32(&w, e.body.y); ve.ser_write_f32(&w, e.hp); ve.ser_write_bool(&w, e.alive) }
    for b in s.shots.items { ve.ser_write_f32(&w, b.pos.x); ve.ser_write_f32(&w, b.pos.y) }
    ve.ser_write_i32(&w, i32(s.score)); ve.ser_write_i32(&w, i32(s.steps))
    return ve.ser_hash(w.buf[:])
}

// ---------------------------------------------------------------------------
// Autopilot: aim with lead at the nearest enemy and fire; keep away from
// enemies and their bullets, drift back to the middle, dash out of trouble.
// ---------------------------------------------------------------------------

autopilot :: proc(s: ^Sim) -> (in_: Sim_Input) {
    pc := ve.topdown_centre(s.body)
    seen, any := -1, -1
    best_seen, best_any := f32(1e9), f32(1e9)
    for &e, i in s.enemies {
        if !e.alive || !in_arena(e.body) { continue }
        ec := ve.topdown_centre(e.body)
        d := ec - pc
        l := d.x * d.x + d.y * d.y
        if l < best_any { best_any, any = l, i }
        if l < best_seen && ve.nav_line_clear(&s.nav, ve.nav_cell_of(&s.nav, pc), ve.nav_cell_of(&s.nav, ec)) { best_seen, seen = l, i }
    }
    push: [2]f32
    for &e in s.enemies {
        if !e.alive { continue }
        d := pc - ve.topdown_centre(e.body)
        l2 := max(d.x * d.x + d.y * d.y, 1)
        if l2 < 110 * 110 { push += d / l2 * 60 }
    }
    for b in s.shots.items {
        if b.team == 0 { continue }
        d := pc - b.pos
        l2 := max(d.x * d.x + d.y * d.y, 1)
        if l2 < 50 * 50 { push += {-b.vel.y, b.vel.x} / max(math.sqrt(b.vel.x * b.vel.x + b.vel.y * b.vel.y), 1) * (d.x * -b.vel.y + d.y * b.vel.x > 0 ? 1.5 : -1.5) }
    }
    home := [2]f32{15 * TILE, 8.5 * TILE} - pc
    push += home * 0.004
    // circle-strafe a little so chasers string out
    push += {-home.y, home.x} * 0.0015
    if seen < 0 && any >= 0 { // nobody in sight: go round the pillars toward the nearest
        push += ve.topdown_seek(&s.nav, pc, ve.topdown_centre(s.enemies[any].body), 8) * 1.2
    }
    in_.move = ve.topdown_input_dir(push * 2)
    if seen >= 0 {
        e := &s.enemies[seen]
        in_.aim = ve.aim2d_lead(pc, ve.topdown_centre(e.body), e.mover.vel + e.mover.knock, BULLET_SPEED)
        in_.fire = true
    }
    in_.dash = best_any < 30 * 30
    return
}

sim_check :: proc(s: ^Sim) -> (bool, string) {
    if ve.collision_box_blocked(&s.grid, s.body) { return false, "player inside a pillar" }
    for &e in s.enemies {
        if e.alive && in_arena(e.body) && ve.collision_box_blocked(&s.grid, e.body) { return false, "enemy inside a pillar" }
    }
    for b in s.shots.items {
        tx, ty := i32(math.floor(b.pos.x / TILE)), i32(math.floor(b.pos.y / TILE))
        if ve.collision_grid_get(&s.grid, tx, ty) == .Solid { return false, "bullet inside a wall" }
    }
    if s.hp.dead { return false, "player died" }
    return true, ""
}
