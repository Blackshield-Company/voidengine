package __NAME__

// The simulation: a platformer hero collects every coin in a room and leaves
// by the door, stepped at a fixed
// 60 Hz with no window. main.odin runs it headless for `--smoke`; render.odin
// only reads it (engine docs/ai/CONVENTIONS.md: determinism).

import ve "voidengine:core"

STEP :: f32(1.0 / 60)
TILE :: f32(16)

// '#' solid, '=' one-way platform, '/' '\' slopes, '.' empty,
// 'P' start, 'C' a coin, 'D' the top of the door (two tiles tall),
// 'W' a window (only drawn, art.odin).
LEVEL := [?]string{
    "##############################",
    "#............................#",
    "#......W.............W.......#",
    "#............................#",
    "#.............D..............#",
    "#.C......C.................C.#",
    "#===........######.......====#",
    "#......................C.....#",
    "#.....====............/#######",
    "#..P.............C.../########",
    "##############################",
    "##############################",
}

Sim_Input :: struct {
    move_x: f32, // -1..1
    jump:   bool, // pressed this step
    jump_held: bool,
    drop:   bool, // fall through one-way platforms
}

Sim_Event :: enum u8 { Pickup, Door_Open, Win }

Sim :: struct {
    grid:   ve.Collision_Grid,
    params: ve.Platformer_Params,
    state:  ve.Platformer_State,
    body:   ve.AABB,
    time:   f32,
    steps:  int,
    jumps:  int,
    coins:  [dynamic]ve.Trigger2D, // one per 'C', disabled once taken
    bag:    ve.Inventory,          // what the hero holds, counted by name
    door:   ve.AABB,
    won:    bool,
    events: bit_set[Sim_Event],    // this step only, for sound and effects (not saved)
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
            case 'C': append(&s.coins, ve.trigger2d_make("coin", ve.Rect2{at.x + 2, at.y + 2, 12, 12}, once = true))
            case 'D': s.door = ve.AABB{at.x, at.y, TILE, 2 * TILE}
            }
        }
    }
    s.body = ve.AABB{start.x + 3, start.y + 2, 10, 14}
}

sim_destroy :: proc(s: ^Sim) {
    ve.collision_grid_destroy(&s.grid)
    delete(s.coins)
    ve.inventory_destroy(&s.bag)
}

// The door opens once every coin is in the bag.
door_open :: proc(s: ^Sim) -> bool { return ve.inventory_count(&s.bag, "coin") >= len(s.coins) }

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.steps += 1
    s.events = {}
    if s.won { return } // the room is done; render.odin starts a new game
    delta, jumped := ve.platformer_update(&s.params, &s.state,
        ve.Platformer_Input{move_x = in_.move_x, jump_pressed = in_.jump, jump_held = in_.jump_held}, STEP)
    if jumped { s.jumps += 1 }
    res := ve.body_move(&s.grid, &s.body, delta, ve.Move_Options{grounded = s.state.grounded, snap_down = 6, drop_through = in_.drop})
    ve.platformer_apply_move(&s.state, res)
    s.time += STEP
    // walking into a coin puts it in the bag (once each)
    for ev in ve.triggers2d_update(s.coins[:], s.body) {
        if ev.kind != .Enter { continue }
        ve.inventory_add(&s.bag, s.coins[ev.trigger].name)
        s.events += {.Pickup}
        if door_open(s) { s.events += {.Door_Open} }
    }
    if door_open(s) && ve.rect2_overlaps(s.door, s.body) {
        s.won = true
        s.events += {.Win}
    }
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
    ve.trigger2d_state_write(w, s.coins[:])
    ve.inventory_write(w, &s.bag)
    ve.ser_write_bool(w, s.won)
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
    // into scratch copies first, so a damaged save changes nothing
    coins := make([]ve.Trigger2D, len(s.coins), context.temp_allocator)
    copy(coins, s.coins[:])
    if !ve.trigger2d_state_read(&r, coins) { return false }
    bag: ve.Inventory
    if !ve.inventory_read(&r, &bag) { ve.inventory_destroy(&bag); return false }
    won := ve.ser_read_bool(&r)
    if r.err { ve.inventory_destroy(&bag); return false }
    s.body = ve.AABB{b[0], b[1], b[2], b[3]}
    s.state, s.time, s.steps, s.jumps, s.won = st, t, steps, jumps, won
    copy(s.coins[:], coins)
    ve.inventory_destroy(&s.bag)
    s.bag = bag
    return true
}
