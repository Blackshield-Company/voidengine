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
