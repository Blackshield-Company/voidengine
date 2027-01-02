package ashen_keep

// The simulation: a templar and the keep's guard on a tile level, stepped at a
// fixed 60 Hz with no window. main.odin runs it headless for `--smoke`;
// render.odin only reads it (and the events of the last steps for sound and
// HUD).

import "core:math"
import ve "voidengine:core"

STEP :: f32(1.0 / 60)
TILE :: f32(16)

// '#' stone, '=' one-way ledge, '/' '\' slopes, '.' air. Markers (air to the
// collision grid): 'P' start, 'E' the guard, 'I' the relic; decor: 'T' torch,
// 'W' window, 'B' banner. The keep's hall starts at the wall in column 30.
LEVEL := [?]string{
    "..............................##############################################################",
    "..............................##############################################################",
    "..............................##############################################################",
    "..............................##############################################################",
    "..............................#............................................................#",
    "..............................#.....................B...............B...........B..........#",
    "..............................#.....W.......W...............W..............................#",
    "..............................#............................................................#",
    "..............................#............................................................#",
    "..............................#............................................................#",
    "..............................#............................................................#",
    "...........................................................................................#",
    "....................................T...........======..T.............T...I...T............#",
    "..........====.................................................../#################........#",
    "................................................................/##################........#",
    ".................#............................E................/###################........#",
    "....P...........##.../######################################################################",
    "############################################################################################",
    "############################################################################################",
    "############################################################################################",
}

HALL_X :: 30 // first column of the hall (interior backdrop from here)

BODY_W, BODY_H :: f32(10), f32(22)
PLAYER_HP :: f32(100)
FOE_HP :: f32(90)
RESPAWN_S :: f32(2.5)
// reach in px; height 0 = the body's height
PLAYER_SWORD :: ve.Attack_Def{windup = 0.12, active = 0.12, recovery = 0.22, damage = 18, reach = 20}
FOE_SWORD :: ve.Attack_Def{windup = 0.42, active = 0.12, recovery = 0.5, damage = 12, reach = 18}

Sim_Input :: struct {
    move_x:    f32, // -1..1
    jump:      bool, // pressed this step
    jump_held: bool,
    drop:      bool, // fall through one-way ledges
    attack:    bool,
}

Sim_Event :: enum u8 { Swing, Foe_Swing, Hit_Foe, Hit_Player, Foe_Died, Player_Died, Respawn, Pickup, Jump, Land }

Fighter :: struct {
    body:   ve.AABB,
    state:  ve.Platformer_State,
    hp:     ve.Health,
    atk:    ve.Attack_State,
    hurt_s: f32,
    dead_s: f32,
}

Sim :: struct {
    grid:     ve.Collision_Grid,
    params:   ve.Platformer_Params,
    foe_params: ve.Platformer_Params,
    start:    [2]f32, // feet position
    player:   Fighter,
    foe:      Fighter,
    brain:    ve.Foe_Brain,
    triggers: [dynamic]ve.Trigger2D,
    relic:    ve.Rect2,
    inv:      ve.Inventory,
    deaths:   int,
    jumps:    int,
    time:     f32,
    steps:    int,
    events:   bit_set[Sim_Event], // this step only (not saved)
}

fighter_make :: proc(feet: [2]f32, hp: f32) -> (f: Fighter) {
    f.body = ve.AABB{feet.x - BODY_W / 2, feet.y - BODY_H, BODY_W, BODY_H}
    f.state.facing = 1
    f.hp = ve.health_make(hp)
    f.hurt_s = 99
    return
}

marker :: proc(c: u8) -> (feet: [2]f32, ok: bool) {
    for row, y in LEVEL {
        for x in 0 ..< len(row) {
            if row[x] == c { return {(f32(x) + 0.5) * TILE, f32(y + 1) * TILE}, true }
        }
    }
    return
}

sim_init :: proc(s: ^Sim) {
    s.grid = ve.collision_grid_from_strings(LEVEL[:], TILE)
    s.grid.edge_solid = true
    s.params = ve.platformer_default_params()
    s.foe_params = s.params
    s.foe_params.run_speed = 95
    s.start, _ = marker('P')
    s.player = fighter_make(s.start, PLAYER_HP)
    foe_at, _ := marker('E')
    s.foe = fighter_make(foe_at, FOE_HP)
    s.foe.state.facing = -1
    s.brain = ve.foe_brain_make({foe_at.x, 0, 0})
    s.brain.aggro_range = 140
    s.brain.attack_range = 22
    s.brain.leash = 260
    s.brain.cooldown = 0.6
    relic_at, _ := marker('I')
    s.relic = {relic_at.x - 7, relic_at.y - 12, 14, 11}
    append(&s.triggers, ve.trigger2d_make("relic", {relic_at.x - 10, relic_at.y - 20, 20, 20}, once = true))
}

sim_destroy :: proc(s: ^Sim) {
    ve.collision_grid_destroy(&s.grid)
    delete(s.triggers)
    ve.inventory_destroy(&s.inv)
}

// Move one fighter with platformer physics; returns whether it jumped and landed.
fighter_move :: proc(s: ^Sim, f: ^Fighter, p: ^ve.Platformer_Params, move_x: f32, jump, jump_held, drop: bool) -> (jumped, landed: bool) {
    was := f.state.grounded
    delta, j := ve.platformer_update(p, &f.state, ve.Platformer_Input{move_x = move_x, jump_pressed = jump, jump_held = jump_held}, STEP)
    res := ve.body_move(&s.grid, &f.body, delta, ve.Move_Options{grounded = f.state.grounded, snap_down = 6, drop_through = drop})
    ve.platformer_apply_move(&f.state, res)
    return j, !was && f.state.grounded
}

centre_x :: proc(b: ve.AABB) -> f32 { return b.x + b.w / 2 }

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    p, foe := &s.player, &s.foe

    // player
    mx := p.hp.dead ? 0 : in_.move_x
    if !p.hp.dead && in_.attack && ve.attack_start(&p.atk, PLAYER_SWORD) {
        s.events += {.Swing}
        // turn to the guard when it is right behind
        d := centre_x(foe.body) - centre_x(p.body)
        if !foe.hp.dead && abs(d) < 40 { p.state.facing = math.sign(d) }
    }
    if ve.attack_busy(&p.atk) && p.state.grounded { mx *= 0.2 }
    face := p.state.facing
    jumped, landed := fighter_move(s, p, &s.params, mx, !p.hp.dead && in_.jump, in_.jump_held, in_.drop)
    if ve.attack_busy(&p.atk) { p.state.facing = face } // no turning mid-swing
    if jumped { s.jumps += 1; s.events += {.Jump} }
    if landed { s.events += {.Land} }

    // guard: the brain sees along the floor (x only)
    dy := abs((p.body.y + p.body.h) - (foe.body.y + foe.body.h))
    sees := !p.hp.dead && dy < 40 && abs(centre_x(p.body) - centre_x(foe.body)) < s.brain.aggro_range
    move, attack := ve.foe_brain_step(&s.brain, {centre_x(foe.body), 0, 0}, {centre_x(p.body), 0, 0}, sees, ve.attack_busy(&foe.atk), foe.hp.dead, STEP)
    fmx: f32
    if !foe.hp.dead {
        fmx = ve.attack_busy(&foe.atk) ? 0 : move.x
        if attack && ve.attack_start(&foe.atk, FOE_SWORD) { s.events += {.Foe_Swing} }
        if s.brain.state == .Attack || ve.attack_busy(&foe.atk) {
            d := centre_x(p.body) - centre_x(foe.body)
            if foe.atk.phase != .Active && abs(d) > 1 { foe.state.facing = math.sign(d) }
        }
    }
    fface := foe.state.facing
    fighter_move(s, foe, &s.foe_params, fmx, false, false, false)
    if fmx == 0 || ve.attack_busy(&foe.atk) { foe.state.facing = fface }

    // swings
    if _, hitting := ve.attack_step(&p.atk, STEP); hitting && !foe.hp.dead {
        targets := [1]ve.Rect2{foe.body}
        for _ in ve.melee_rect2d_hits(ve.melee_rect2d(p.body, p.state.facing, p.atk.def), targets[:], &p.atk.hit_mask) {
            if applied, killed := ve.health_damage(&foe.hp, p.atk.def.damage); applied > 0 {
                s.events += {.Hit_Foe}
                foe.hurt_s = 0
                foe.state.vel.x += p.state.facing * 140 // knock back
                if killed { s.events += {.Foe_Died}; foe.atk = {} }
            }
        }
    }
    if _, hitting := ve.attack_step(&foe.atk, STEP); hitting && !p.hp.dead && !foe.hp.dead {
        targets := [1]ve.Rect2{p.body}
        for _ in ve.melee_rect2d_hits(ve.melee_rect2d(foe.body, foe.state.facing, foe.atk.def), targets[:], &foe.atk.hit_mask) {
            if applied, killed := ve.health_damage(&p.hp, foe.atk.def.damage); applied > 0 {
                s.events += {.Hit_Player}
                p.hurt_s = 0
                p.state.vel.x += foe.state.facing * 160
                if killed { s.events += {.Player_Died}; s.deaths += 1; p.atk = {} }
            }
        }
    }
    for f in ([]^Fighter{p, foe}) {
        ve.health_tick(&f.hp, STEP)
        f.hurt_s += STEP
        if f.hp.dead { f.dead_s += STEP } else { f.dead_s = 0 }
    }
    if p.hp.dead && p.dead_s >= RESPAWN_S {
        p^ = fighter_make(s.start, PLAYER_HP)
        if !foe.hp.dead { foe.hp = ve.health_make(FOE_HP); s.brain.state = .Return }
        s.events += {.Respawn}
    }

    // pickups
    if !p.hp.dead {
        for ev in ve.triggers2d_update(s.triggers[:], p.body) {
            if ev.kind == .Enter && s.triggers[ev.trigger].name == "relic" {
                ve.inventory_add(&s.inv, "relic")
                s.events += {.Pickup}
            }
        }
    }
    s.time += STEP
    s.steps += 1
}

relic_taken :: proc(s: ^Sim) -> bool { return ve.inventory_count(&s.inv, "relic") > 0 }

// Saves: everything sim_step changes, in a versioned container (ve.save_write /
// ve.save_read). Bump SAVE_VERSION when the layout changes and add a
// ve.Save_Migration step for the old one.
SAVE_MAGIC :: u32(0x4B4E5341) // "ASNK"
SAVE_VERSION :: u32(1)

fighter_write :: proc(w: ^ve.Ser_Writer, f: ^Fighter) {
    for v in ([4]f32{f.body.x, f.body.y, f.body.w, f.body.h}) { ve.ser_write_f32(w, v) }
    st := f.state
    ve.ser_write_f32(w, st.vel.x); ve.ser_write_f32(w, st.vel.y)
    ve.ser_write_bool(w, st.grounded); ve.ser_write_bool(w, st.rising)
    ve.ser_write_f32(w, st.coyote_timer); ve.ser_write_f32(w, st.buffer_timer); ve.ser_write_f32(w, st.facing)
    ve.health_write(w, &f.hp)
    ve.attack_write(w, &f.atk)
    ve.ser_write_f32(w, f.hurt_s); ve.ser_write_f32(w, f.dead_s)
}

fighter_read :: proc(r: ^ve.Ser_Reader, f: ^Fighter, def: ve.Attack_Def) {
    b: [4]f32
    for &v in b { v = ve.ser_read_f32(r) }
    f.body = ve.AABB{b[0], b[1], b[2], b[3]}
    st: ve.Platformer_State
    st.vel.x = ve.ser_read_f32(r); st.vel.y = ve.ser_read_f32(r)
    st.grounded = ve.ser_read_bool(r); st.rising = ve.ser_read_bool(r)
    st.coyote_timer = ve.ser_read_f32(r); st.buffer_timer = ve.ser_read_f32(r); st.facing = ve.ser_read_f32(r)
    f.state = st
    ve.health_read(r, &f.hp)
    ve.attack_read(r, &f.atk, def)
    f.hurt_s = ve.ser_read_f32(r); f.dead_s = ve.ser_read_f32(r)
}

sim_save :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    fighter_write(w, &s.player)
    fighter_write(w, &s.foe)
    ve.foe_brain_write(w, &s.brain)
    ve.trigger2d_state_write(w, s.triggers[:])
    ve.inventory_write(w, &s.inv)
    ve.ser_write_i32(w, i32(s.deaths)); ve.ser_write_i32(w, i32(s.jumps))
    ve.ser_write_f32(w, s.time); ve.ser_write_i32(w, i32(s.steps))
}

// Loads into scratch copies first, so a damaged save leaves the game as it was.
sim_load :: proc(s: ^Sim, payload: []u8) -> bool {
    r := ve.ser_reader(payload)
    p, foe, brain := s.player, s.foe, s.brain
    fighter_read(&r, &p, PLAYER_SWORD)
    fighter_read(&r, &foe, FOE_SWORD)
    ve.foe_brain_read(&r, &brain)
    trig := make([]ve.Trigger2D, len(s.triggers), context.temp_allocator)
    copy(trig, s.triggers[:])
    if !ve.trigger2d_state_read(&r, trig) { return false }
    inv: ve.Inventory
    if !ve.inventory_read(&r, &inv) { ve.inventory_destroy(&inv); return false }
    deaths := int(ve.ser_read_i32(&r)); jumps := int(ve.ser_read_i32(&r))
    t := ve.ser_read_f32(&r); steps := int(ve.ser_read_i32(&r))
    if r.err { ve.inventory_destroy(&inv); return false }
    s.player, s.foe, s.brain = p, foe, brain
    copy(s.triggers[:], trig)
    ve.inventory_destroy(&s.inv)
    s.inv = inv
    s.deaths, s.jumps, s.time, s.steps = deaths, jumps, t, steps
    return true
}
