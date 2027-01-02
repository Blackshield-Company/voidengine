package topdown_rpg

// Simulation: a walled keep cellar seen from above. The hero talks to the
// warden, clears the slimes (melee with knockback), takes the key the last
// one drops, opens the iron door and leaves by the stairs. Abilities, the
// bag and the quests are in kit.odin. Fixed 60 Hz, deterministic from the
// seed (slime starts and wander), saveable.

import "core:math"
import ve "voidengine:core"

TILE :: f32(16)
STEP :: f32(1.0 / 60)

// '#' wall, '.' floor, 'P' hero start, 'N' warden, 'S' slime, 'D' iron door
// (solid until opened with the key), 'X' stairs out, 'T' wall torch (floor
// tile lit from the wall above), 'w' shallow water (walkable, slower for slimes).
LEVEL := [?]string{
    "########################################",
    "#......T.......#.......T.......#.......#",
    "#..............#...............#.......#",
    "#..P...........#.......S.......#...X...#",
    "#..............#...............#.......#",
    "#.....N........................#.......#",
    "#..............#.......ww......#.......#",
    "#..............#......wwww.....#.......#",
    "#######..#######.......ww......D.......#",
    "#......T.......#...............#.......#",
    "#..............#..S........S...#.......#",
    "#..............#...............#####.###",
    "#.......S......#.......T.......#.......#",
    "#..............................#.......#",
    "#..............#...............#...T...#",
    "#..............#...............#.......#",
    "########################################",
}

Actor :: struct {
    body:   ve.Rect2,
    mover:  ve.Topdown_Mover,
    hp:     ve.Health,
    atk:    ve.Attack_State,
    hitmask: u64, // targets this swing already hit
    hurt_s: f32,
    home:   [2]f32,
    wander: [2]f32,
    think:  f32,
}

Sim_Event :: enum u8 {
    Swing, Hit_Slime, Slime_Died, Hero_Hurt, Key_Drop, Key_Taken, Door_Open, Talk, Dash, Exit,
    Mend, Battle_Cry, Ember, Cast_Begin, Ability_Refused, Buff_End, Burn, Drink, Drink_Refused, Loot, Gift, Quest_Step, Quest_Done,
}

Hit_Kind :: enum u8 { Melee, Burn, Heal }

// A number to float over someone this step (the HUD's damage numbers).
Hit :: struct {
    pos:    [2]f32,
    amount: f32, // < 0 damage, > 0 healing
    kind:   Hit_Kind,
    target: int, // -1 the hero, else a slime
}

Sim :: struct {
    grid:     ve.Collision_Grid,
    nav:      ve.Nav_Grid,
    hero:     Actor,
    slimes:   [dynamic]Actor,
    warden:   ve.Rect2,
    door:     [2]int, // tile
    exit:     ve.Rect2,
    key_pos:  [2]f32,
    key_state: u8, // 0 not dropped, 1 on the floor, 2 carried, 3 used
    talked:   bool,
    done:     bool,
    steps:    int,
    rng:      ve.Rng,
    events:   bit_set[Sim_Event], // this step only
    kills:    int,
    // the kit (kit.odin)
    bag:      ve.Inv_Grid,
    quests:   ve.Quest_Log,
    hero_c:   ve.Caster,
    slime_c:  [dynamic]ve.Caster,
    hits:     [16]Hit, // this step only
    nhits:    int,
    refused:  ve.Ability_Check, // the last refused ability (Ability_Refused)
    casts:    [3]int, // abilities fired per slot (the summary line; not saved)
}

Sim_Input :: struct {
    move:   [2]f32,
    attack: bool,
    dash:   bool,
    talk:   bool,
    ability: int,  // 1..3: use the ability in that slot (0 none)
    drink:  bool,  // a healing draught from the bag
}

HERO_PARAMS :: ve.Topdown_Params{max_speed = 92, accel = 1000, friction = 1200, dash_speed = 250, dash_time = 0.14, dash_cooldown = 0.7, knock_decay = 10}
SLIME_PARAMS :: ve.Topdown_Params{max_speed = 52, accel = 340, friction = 400, knock_decay = 7}
HERO_SWING :: ve.Attack_Def{windup = 0.05, active = 0.1, recovery = 0.16, damage = 1, reach = 15}

sim_init :: proc(s: ^Sim, seed: u64) {
    s.grid = ve.collision_grid_from_strings(LEVEL[:], TILE)
    s.grid.edge_solid = true
    s.rng = ve.rng_make(seed)
    for row, y in LEVEL {
        for c, x in row {
            p := [2]f32{f32(x) * TILE, f32(y) * TILE}
            switch c {
            case 'P':
                s.hero = Actor{body = {p.x + 2, p.y + 2, 12, 12}, hp = ve.health_make(6)}
            case 'S':
                a := Actor{body = {p.x + 2, p.y + 3, 12, 11}, hp = ve.health_make(3)}
                // seeded jitter so each seed plays a little differently
                a.body.x += ve.rng_range_f(&s.rng, -2, 2)
                a.home = ve.topdown_centre(a.body)
                a.think = ve.rng_range_f(&s.rng, 0, 1)
                append(&s.slimes, a)
            case 'N': s.warden = {p.x + 2, p.y + 1, 12, 14}
            case 'D': s.door = {x, y}; ve.collision_grid_set(&s.grid, i32(x), i32(y), .Solid)
            case 'X': s.exit = {p.x, p.y, TILE, TILE}
            }
        }
    }
    // the warden stands in the way: solid
    ve.collision_grid_set(&s.grid, i32(s.warden.x / TILE), i32(s.warden.y / TILE), .Solid)
    s.nav = ve.topdown_nav_from_grid(&s.grid)
    // shallow water costs slimes (and the hero's planner) more
    for row, y in LEVEL { for c, x in row { if c == 'w' { ve.nav_set(&s.nav, {x, y}, 4) } } }
    s.hero.mover.facing = {1, 0}
    kit_sim_init(s)
}

sim_destroy :: proc(s: ^Sim) {
    ve.collision_grid_destroy(&s.grid)
    ve.nav_grid_destroy(&s.nav)
    kit_sim_destroy(s)
    delete(s.slimes)
    s^ = {}
}

alive_slimes :: proc(s: ^Sim) -> int {
    n := 0
    for &a in s.slimes { if !a.hp.dead { n += 1 } }
    return n
}

dist :: proc(a, b: [2]f32) -> f32 { d := a - b; return math.sqrt(d.x * d.x + d.y * d.y) }

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    s.nhits = 0
    ve.quest_events_clear(&s.quests)
    s.steps += 1
    if s.done { return }
    h := &s.hero
    hc := ve.topdown_centre(h.body)
    ve.health_tick(&h.hp, STEP)
    h.hurt_s += STEP
    // talk to the warden when next to him
    if in_.talk && dist(hc, ve.topdown_centre(s.warden)) < 26 {
        s.talked = true
        s.events += {.Talk}
    }
    kit_step(s, in_)
    if h.hp.dead { return }
    // attack
    if in_.attack && ve.attack_start(&h.atk, HERO_SWING) { h.hitmask = 0; s.events += {.Swing} }
    _, hitting := ve.attack_step(&h.atk, STEP)
    move := ve.attack_busy(&h.atk) ? in_.move * 0.35 : in_.move
    dashes := h.mover.dashes
    params := HERO_PARAMS
    params.max_speed *= ve.stat_get(&abl, &s.hero_c, STAT.speed) // battle cry
    ve.topdown_step(&h.mover, &h.body, &s.grid, move, in_.dash, params, STEP)
    if h.mover.dashes != dashes { s.events += {.Dash} }
    hc = ve.topdown_centre(h.body)
    if hitting {
        hb := ve.topdown_melee_rect(h.body, h.mover.facing, HERO_SWING.reach, 16)
        for &a, i in s.slimes {
            if a.hp.dead || i >= 64 || h.hitmask & (u64(1) << uint(i)) != 0 { continue }
            if !ve.rect2_overlaps(hb, a.body) { continue }
            h.hitmask |= u64(1) << uint(i)
            dmg := ve.stat_get(&abl, &s.hero_c, STAT.attack) // the blade and the battle cry
            applied, killed := ve.health_damage(&a.hp, dmg, 0.2)
            ve.topdown_knockback(&a.mover, hc, ve.topdown_centre(a.body), 260)
            a.hurt_s = 0
            s.events += {.Hit_Slime}
            if applied > 0 { hit_push(s, ve.topdown_centre(a.body) + {0, -8}, -applied, .Melee, i) }
            if killed { slime_down(s, i) }
        }
    }
    // slimes: wander near home; chase the hero when they see him close by
    for &a in s.slimes {
        if a.hp.dead { continue }
        a.hurt_s += STEP
        ve.health_tick(&a.hp, STEP)
        ac := ve.topdown_centre(a.body)
        want: [2]f32
        sees := dist(ac, hc) < 7 * TILE && ve.nav_line_clear(&s.nav, ve.nav_cell_of(&s.nav, ac), ve.nav_cell_of(&s.nav, hc))
        if sees {
            want = ve.topdown_seek(&s.nav, ac, hc, 4)
        } else {
            a.think -= STEP
            if a.think <= 0 {
                a.think = ve.rng_range_f(&s.rng, 0.8, 2.0)
                a.wander = a.home + {ve.rng_range_f(&s.rng, -24, 24), ve.rng_range_f(&s.rng, -24, 24)}
            }
            want = ve.topdown_seek(&s.nav, ac, a.wander, 3) * 0.5
        }
        if a.hurt_s < 0.25 { want = {} } // stunned while knocked back
        ve.topdown_step(&a.mover, &a.body, &s.grid, want, false, SLIME_PARAMS, STEP)
        // contact damage
        if ve.rect2_overlaps(a.body, h.body) && a.hurt_s > 0.3 {
            if applied, _ := ve.health_damage(&h.hp, 1, 0.8); applied > 0 {
                ve.topdown_knockback(&h.mover, ve.topdown_centre(a.body), hc, 200)
                h.hurt_s = 0
                s.events += {.Hero_Hurt}
                hit_push(s, hc + {0, -10}, -applied, .Melee, -1)
            }
        }
    }
    // key, door, exit
    if s.key_state == 1 && dist(hc, s.key_pos) < 12 { s.key_state = 2; s.events += {.Key_Taken} }
    if s.key_state == 2 {
        dc := [2]f32{(f32(s.door.x) + 0.5) * TILE, (f32(s.door.y) + 0.5) * TILE}
        if dist(hc, dc) < 22 {
            s.key_state = 3
            ve.collision_grid_set(&s.grid, i32(s.door.x), i32(s.door.y), .Empty)
            ve.nav_set(&s.nav, s.door, 1)
            s.events += {.Door_Open}
        }
    }
    if s.key_state == 3 && ve.rect2_overlaps(h.body, s.exit) { s.done = true; s.events += {.Exit} }
    kit_quests(s)
}

// ---------------------------------------------------------------------------
// Save / load (everything that changes; the level is rebuilt from LEVEL)
// ---------------------------------------------------------------------------

SAVE_MAGIC :: u32(0x52504454) // "TDPR"
SAVE_VERSION :: u32(2) // 2: the bag, the quests and the casters

actor_write :: proc(w: ^ve.Ser_Writer, a: ^Actor) {
    for v in ([]f32{a.body.x, a.body.y, a.mover.vel.x, a.mover.vel.y, a.mover.knock.x, a.mover.knock.y,
        a.mover.facing.x, a.mover.facing.y, a.mover.dash_t, a.mover.dash_cd, a.hurt_s, a.home.x, a.home.y,
        a.wander.x, a.wander.y, a.think, a.atk.t}) { ve.ser_write_f32(w, v) }
    ve.ser_write_u8(w, u8(a.atk.phase))
    ve.ser_write_u64(w, a.hitmask)
    ve.ser_write_i32(w, i32(a.mover.dashes))
    ve.health_write(w, &a.hp)
}

actor_read :: proc(r: ^ve.Ser_Reader, a: ^Actor) {
    f := [17]^f32{&a.body.x, &a.body.y, &a.mover.vel.x, &a.mover.vel.y, &a.mover.knock.x, &a.mover.knock.y,
        &a.mover.facing.x, &a.mover.facing.y, &a.mover.dash_t, &a.mover.dash_cd, &a.hurt_s, &a.home.x, &a.home.y,
        &a.wander.x, &a.wander.y, &a.think, &a.atk.t}
    for p in f { p^ = ve.ser_read_f32(r) }
    a.atk.phase = ve.Attack_Phase(ve.ser_read_u8(r))
    if a.atk.phase != .Idle { a.atk.def = HERO_SWING } // only the hero swings
    a.hitmask = ve.ser_read_u64(r)
    a.mover.dashes = int(ve.ser_read_i32(r))
    ve.health_read(r, &a.hp)
}

sim_save :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    actor_write(w, &s.hero)
    ve.ser_write_u32(w, u32(len(s.slimes)))
    for &a in s.slimes { actor_write(w, &a) }
    ve.ser_write_f32(w, s.key_pos.x); ve.ser_write_f32(w, s.key_pos.y)
    ve.ser_write_u8(w, s.key_state)
    ve.ser_write_bool(w, s.talked); ve.ser_write_bool(w, s.done)
    ve.ser_write_i32(w, i32(s.steps)); ve.ser_write_i32(w, i32(s.kills))
    for v in s.rng.s { ve.ser_write_u64(w, v) }
    kit_save(s, w)
}

// Load into a sim made by sim_init (same level).
sim_load :: proc(s: ^Sim, data: []u8) -> bool {
    r := ve.ser_reader(data)
    return sim_read(s, &r)
}

sim_read :: proc(s: ^Sim, r: ^ve.Ser_Reader) -> bool {
    actor_read(r, &s.hero)
    n := int(ve.ser_read_u32(r))
    if n != len(s.slimes) { return false }
    for &a in s.slimes { actor_read(r, &a) }
    s.key_pos.x = ve.ser_read_f32(r); s.key_pos.y = ve.ser_read_f32(r)
    s.key_state = ve.ser_read_u8(r)
    s.talked = ve.ser_read_bool(r); s.done = ve.ser_read_bool(r)
    s.steps = int(ve.ser_read_i32(r)); s.kills = int(ve.ser_read_i32(r))
    for &v in s.rng.s { v = ve.ser_read_u64(r) }
    if !kit_load(s, r) { return false }
    if s.key_state == 3 {
        ve.collision_grid_set(&s.grid, i32(s.door.x), i32(s.door.y), .Empty)
        ve.nav_set(&s.nav, s.door, 1)
    }
    return !r.err
}

sim_hash :: proc(s: ^Sim) -> u64 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_save(s, &w)
    return ve.ser_hash(w.buf[:])
}

// ---------------------------------------------------------------------------
// Autopilot (headless runs and shots): talk, clear the slimes, key, door, out
// ---------------------------------------------------------------------------

// use_kit: also the bag (equip the iron blade), abilities and draughts.
autopilot :: proc(s: ^Sim, use_kit := true) -> (in_: Sim_Input) {
    if use_kit { autopilot_kit(s, &in_) }
    h := &s.hero
    hc := ve.topdown_centre(h.body)
    goal: [2]f32
    switch {
    case !s.talked:
        goal = ve.topdown_centre(s.warden) + {0, 16}
        if dist(hc, ve.topdown_centre(s.warden)) < 24 { in_.talk = true; return }
    case alive_slimes(s) > 0:
        best := f32(1e9)
        for &a in s.slimes {
            if a.hp.dead { continue }
            d := dist(hc, ve.topdown_centre(a.body))
            if d < best { best = d; goal = ve.topdown_centre(a.body) }
        }
        if best < 24 {
            // face it and swing
            d := goal - hc
            in_.move = d / max(dist(goal, hc), 1e-3) * 0.2
            in_.attack = !ve.attack_busy(&h.atk)
            return
        }
    case s.key_state == 1:
        goal = s.key_pos
    case s.key_state == 2:
        goal = {(f32(s.door.x) - 0.5) * TILE, (f32(s.door.y) + 0.5) * TILE}
    case:
        goal = ve.topdown_centre(s.exit)
    }
    in_.move = ve.topdown_seek(&s.nav, hc, goal, 2)
    in_.dash = dist(hc, goal) > 6 * TILE && s.steps % 90 == 0
    return
}

sim_check :: proc(s: ^Sim) -> (ok: bool, why: string) {
    if ve.collision_box_blocked(&s.grid, s.hero.body) { return false, "hero inside a wall" }
    for &a in s.slimes {
        if !a.hp.dead && ve.collision_box_blocked(&s.grid, a.body) { return false, "slime inside a wall" }
    }
    if s.hero.hp.dead { return false, "hero died" }
    return true, ""
}
