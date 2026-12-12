package __NAME__

// The simulation: a platformer hero on a tile level, stepped at a fixed
// 60 Hz with no window. main.odin runs it headless for `--smoke`; render.odin
// only reads it (engine docs/ai/CONVENTIONS.md: determinism).

import ve "voidengine:core"

STEP :: f32(1.0 / 60)
TILE :: f32(16)

// '#' solid, '=' one-way platform, '/' '\' slopes, '.' empty, 'P' start,
// 'C' a pickup, 'H' a hazard that chases the player along its row.
LEVEL := [?]string{
    "########################################",
    "#......................................#",
    "#......................................#",
    "#..................====................#",
    "#............C.........................#",
    "#...........====..............###......#",
    "#.............................###......#",
    "#.......................//....###......#",
    "#..P......C......C.....///....H........#",
    "#####.....##########################...#",
    "#####.....##########################...#",
    "#####=====##########################===#",
    "########################################",
}

Sim_Input :: struct {
    move_x: f32, // -1..1
    jump:   bool, // pressed this step
    jump_held: bool,
    drop:   bool, // fall through one-way platforms
}

PLAYER_HP :: f32(100)
TOUCH_DAMAGE :: f32(25)
HAZARD_SPEED :: f32(60) // px per second

Sim_Event :: enum u8 { Pickup, Hurt, Respawn }

Sim :: struct {
    grid:    ve.Collision_Grid,
    params:  ve.Platformer_Params,
    state:   ve.Platformer_State,
    body:    ve.AABB,
    time:    f32,
    steps:   int,
    jumps:   int,
    // lesson 1: pickups
    pickups: [dynamic]ve.Trigger2D, // one per 'C'
    inv:     ve.Inventory,
    // lesson 2: health and a hazard
    start:   [2]f32,
    hp:      ve.Health,
    hazard:  ve.AABB,
    brain:   ve.Foe_Brain,
    deaths:  int,
    events:  bit_set[Sim_Event], // this step only, for sound and HUD (not saved)
}

sim_init :: proc(s: ^Sim) {
    s.grid = ve.collision_grid_from_strings(LEVEL[:], TILE)
    s.grid.edge_solid = true
    s.params = ve.platformer_default_params()
    s.state.facing = 1
    start := [2]f32{2 * TILE, 2 * TILE}
    for row, y in LEVEL {
        for c, x in row {
            at := [2]f32{f32(x) * TILE, f32(y) * TILE}
            switch c {
            case 'P': start = at
            case 'C': append(&s.pickups, ve.trigger2d_make("coin", ve.Rect2{at.x + 2, at.y + 2, 12, 12}, once = true))
            case 'H':
                s.hazard = ve.AABB{at.x + 2, at.y + 4, 12, 12}
                s.brain = ve.foe_brain_make({at.x, 0, 0})
                s.brain.aggro_range, s.brain.attack_range, s.brain.leash = 120, 0, 160
            }
        }
    }
    s.body = ve.AABB{start.x + 3, start.y + 2, 10, 14}
    s.start = {s.body.x, s.body.y}
    s.hp = ve.health_make(PLAYER_HP)
}

sim_destroy :: proc(s: ^Sim) {
    ve.collision_grid_destroy(&s.grid)
    delete(s.pickups)
    ve.inventory_destroy(&s.inv)
}

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    delta, jumped := ve.platformer_update(&s.params, &s.state,
        ve.Platformer_Input{move_x = in_.move_x, jump_pressed = in_.jump, jump_held = in_.jump_held}, STEP)
    if jumped { s.jumps += 1 }
    res := ve.body_move(&s.grid, &s.body, delta, ve.Move_Options{grounded = s.state.grounded, snap_down = 6, drop_through = in_.drop})
    ve.platformer_apply_move(&s.state, res)

    // lesson 1: walking into a pickup adds it to the inventory (once each)
    for ev in ve.triggers2d_update(s.pickups[:], s.body) {
        if ev.kind == .Enter {
            ve.inventory_add(&s.inv, s.pickups[ev.trigger].name)
            s.events += {.Pickup}
        }
    }

    // lesson 2: the hazard chases along its row while it sees the player,
    // goes home past its leash, and hurts on touch
    centre := proc(b: ve.AABB) -> [3]f32 { return {b.x + b.w / 2, 0, 0} }
    sees := abs(s.body.y - s.hazard.y) < 3 * TILE
    move, _ := ve.foe_brain_step(&s.brain, centre(s.hazard), centre(s.body), sees, false, false, STEP)
    s.hazard.x += move.x * HAZARD_SPEED * STEP
    if ve.rect2_overlaps(s.hazard, s.body) {
        if applied, _ := ve.health_damage(&s.hp, TOUCH_DAMAGE, invuln = 1); applied > 0 {
            s.events += {.Hurt}
            s.state.vel = {s.body.x < s.hazard.x ? -160 : 160, -180} // knocked back and up
        }
    }
    ve.health_tick(&s.hp, STEP)
    if s.hp.dead { // back to the start with full health; pickups stay taken
        s.body.x, s.body.y = s.start.x, s.start.y
        s.state = {facing = 1}
        s.hp = ve.health_make(PLAYER_HP)
        s.deaths += 1
        s.events += {.Respawn}
    }

    s.time += STEP
    s.steps += 1
}

// Saves: the state that sim_step changes, in a versioned container
// (ve.save_write / ve.save_read). Bump SAVE_VERSION when the layout changes
// and add a ve.Save_Migration step for the old one.
SAVE_MAGIC :: u32(0x4D41_4732) // "2GAM"
SAVE_VERSION :: u32(1)

sim_save :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    for v in ([4]f32{s.body.x, s.body.y, s.body.w, s.body.h}) { ve.ser_write_f32(w, v) }
    st := s.state
    ve.ser_write_f32(w, st.vel.x); ve.ser_write_f32(w, st.vel.y)
    ve.ser_write_bool(w, st.grounded); ve.ser_write_bool(w, st.rising)
    ve.ser_write_f32(w, st.coyote_timer); ve.ser_write_f32(w, st.buffer_timer); ve.ser_write_f32(w, st.facing)
    ve.ser_write_f32(w, s.time)
    ve.ser_write_i32(w, i32(s.steps)); ve.ser_write_i32(w, i32(s.jumps))
    // lessons 1 and 2
    ve.trigger2d_state_write(w, s.pickups[:])
    ve.inventory_write(w, &s.inv)
    ve.health_write(w, &s.hp)
    ve.ser_write_f32(w, s.hazard.x)
    ve.foe_brain_write(w, &s.brain)
    ve.ser_write_i32(w, i32(s.deaths))
}

sim_load :: proc(s: ^Sim, payload: []u8) -> bool {
    r := ve.ser_reader(payload)
    b: [4]f32
    for &v in b { v = ve.ser_read_f32(&r) }
    st: ve.Platformer_State
    st.vel.x = ve.ser_read_f32(&r); st.vel.y = ve.ser_read_f32(&r)
    st.grounded = ve.ser_read_bool(&r); st.rising = ve.ser_read_bool(&r)
    st.coyote_timer = ve.ser_read_f32(&r); st.buffer_timer = ve.ser_read_f32(&r); st.facing = ve.ser_read_f32(&r)
    t := ve.ser_read_f32(&r)
    steps := int(ve.ser_read_i32(&r)); jumps := int(ve.ser_read_i32(&r))
    // lessons 1 and 2: read into scratch copies, so a damaged save changes nothing
    pickups := make([]ve.Trigger2D, len(s.pickups), context.temp_allocator)
    copy(pickups, s.pickups[:])
    if !ve.trigger2d_state_read(&r, pickups) { return false }
    inv: ve.Inventory
    if !ve.inventory_read(&r, &inv) { ve.inventory_destroy(&inv); return false }
    hp: ve.Health
    ve.health_read(&r, &hp)
    hazard_x := ve.ser_read_f32(&r)
    brain := s.brain // the save holds the brain's state; its ranges and home come from sim_init
    ve.foe_brain_read(&r, &brain)
    deaths := int(ve.ser_read_i32(&r))
    if r.err { ve.inventory_destroy(&inv); return false }
    s.body = ve.AABB{b[0], b[1], b[2], b[3]}
    s.state, s.time, s.steps, s.jumps = st, t, steps, jumps
    copy(s.pickups[:], pickups)
    ve.inventory_destroy(&s.inv)
    s.inv = inv
    s.hp, s.hazard.x, s.brain, s.deaths = hp, hazard_x, brain, deaths
    return true
}
