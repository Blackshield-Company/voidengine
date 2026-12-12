package __NAME__

// The simulation: a platformer hero on a tile level, stepped at a fixed
// 60 Hz with no window. main.odin runs it headless for `--smoke`; render.odin
// only reads it (engine docs/ai/CONVENTIONS.md: determinism).

import ve "voidengine:core"

STEP :: f32(1.0 / 60)
TILE :: f32(16)

// '#' solid, '=' one-way platform, '/' '\' slopes, '.' empty, 'P' start.
LEVEL := [?]string{
    "########################################",
    "#......................................#",
    "#......................................#",
    "#..................====................#",
    "#......................................#",
    "#...........====..............###......#",
    "#.............................###......#",
    "#.......................//....###......#",
    "#..P...................///.............#",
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

Sim :: struct {
    grid:   ve.Collision_Grid,
    params: ve.Platformer_Params,
    state:  ve.Platformer_State,
    body:   ve.AABB,
    time:   f32,
    steps:  int,
    jumps:  int,
}

sim_init :: proc(s: ^Sim) {
    s.grid = ve.collision_grid_from_strings(LEVEL[:], TILE)
    s.grid.edge_solid = true
    s.params = ve.platformer_default_params()
    s.state.facing = 1
    start := [2]f32{2 * TILE, 2 * TILE}
    for row, y in LEVEL {
        for c, x in row { if c == 'P' { start = {f32(x) * TILE, f32(y) * TILE} } }
    }
    s.body = ve.AABB{start.x + 3, start.y + 2, 10, 14}
}

sim_destroy :: proc(s: ^Sim) {
    ve.collision_grid_destroy(&s.grid)
}

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    delta, jumped := ve.platformer_update(&s.params, &s.state,
        ve.Platformer_Input{move_x = in_.move_x, jump_pressed = in_.jump, jump_held = in_.jump_held}, STEP)
    if jumped { s.jumps += 1 }
    res := ve.body_move(&s.grid, &s.body, delta, ve.Move_Options{grounded = s.state.grounded, snap_down = 6, drop_through = in_.drop})
    ve.platformer_apply_move(&s.state, res)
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
    if r.err { return false }
    s.body = ve.AABB{b[0], b[1], b[2], b[3]}
    s.state, s.time, s.steps, s.jumps = st, t, steps, jumps
    return true
}
