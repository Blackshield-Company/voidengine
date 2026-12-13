package voidengine_test

import "core:testing"
import engine "../src/core"

// Metroidvania pieces: an air jump fires once per jump and refreshes on the
// ground; the dash moves flat at dash speed and is gated by the ability; a
// wall jump pushes away from the wall; the progression check orders pickups
// and fails when a gate cannot open; the room map marks cells.
@(test)
test_metroidvania_moves_progression_map :: proc(t: ^testing.T) {
    p := engine.platformer_default_params()
    mp := engine.PLATFORMER_MOVES_DEFAULT
    DT :: f32(1) / 60
    s := engine.Platformer_State{facing = 1}
    ms := engine.Platformer_Moves_State{abilities = {air_jumps = 1}, air_jumps_left = 1} // as after leaving the ground
    // in the air, falling, no coyote time: one air jump, then none
    s.vel.y = 50
    _, ev := engine.platformer_moves_update(&p, &mp, &s, &ms, {jump_pressed = true, jump_held = true}, DT)
    testing.expect(t, .Air_Jump in ev)
    testing.expect(t, s.vel.y < 0)
    s.vel.y = 50
    _, ev = engine.platformer_moves_update(&p, &mp, &s, &ms, {jump_pressed = true, jump_held = true}, DT)
    testing.expect(t, .Air_Jump not_in ev)
    s.grounded = true
    engine.platformer_moves_update(&p, &mp, &s, &ms, {}, DT)
    testing.expect_value(t, ms.air_jumps_left, 1)

    // dash needs the ability; then flat at dash speed
    s = {facing = -1, grounded = true}
    _, ev = engine.platformer_moves_update(&p, &mp, &s, &ms, {dash_pressed = true}, DT)
    testing.expect(t, .Dash not_in ev)
    ms.abilities.dash = true
    d: [2]f32
    d, ev = engine.platformer_moves_update(&p, &mp, &s, &ms, {dash_pressed = true}, DT)
    testing.expect(t, .Dash in ev)
    testing.expect(t, abs(d.x + mp.dash_speed * DT) < 1e-3 && d.y == 0)
    testing.expect(t, engine.platformer_dashing(&ms))

    // wall jump away from a wall on the right
    s = {facing = 1, vel = {0, 40}}
    ms = {abilities = {wall_jump = true}}
    _, ev = engine.platformer_moves_update(&p, &mp, &s, &ms, {move_x = 1, jump_pressed = true, jump_held = true, wall_dir = 1}, DT)
    testing.expect(t, .Wall_Jump in ev)
    testing.expect(t, s.vel.x < 0 && s.vel.y < 0)

    // wall_dir from the grid
    g := engine.collision_grid_from_strings({"....#", "....#", "....#", "#####"}, 16)
    defer engine.collision_grid_destroy(&g)
    testing.expect_value(t, engine.platformer_wall_dir(&g, {54, 10, 10, 20}), 1)
    testing.expect_value(t, engine.platformer_wall_dir(&g, {20, 10, 10, 20}), 0)

    // progression: 0 -a- 1 (needs 2), 0 - 2 (free), pickup in 2 gives 2, pickup in 1 gives 4, 1 -> 3 needs 4
    links := []engine.Progress_Link{{from = 0, to = 1, needs = 2}, {from = 0, to = 2}, {from = 1, to = 3, needs = 4}}
    pickups := []engine.Progress_Pickup{{room = 1, gives = 4}, {room = 2, gives = 2}}
    rep := engine.progression_check(4, 0, 0, links, pickups)
    defer engine.progress_report_destroy(&rep)
    testing.expect(t, rep.ok)
    testing.expect_value(t, len(rep.order), 2)
    if len(rep.order) == 2 { testing.expect_value(t, rep.order[0], 1); testing.expect_value(t, rep.order[1], 0) }
    testing.expect_value(t, rep.have, u32(6))
    bad := engine.progression_check(4, 0, 0, links, pickups[:1]) // the key to room 1 is missing
    defer engine.progress_report_destroy(&bad)
    testing.expect(t, !bad.ok)
    testing.expect(t, !bad.reachable[1] && !bad.reachable[3] && bad.reachable[2])
    drop := []engine.Progress_Link{{from = 0, to = 1, one_way = true}}
    dr := engine.progression_check(2, 1, 0, drop, nil)
    defer engine.progress_report_destroy(&dr)
    testing.expect(t, !dr.reachable[0]) // can't climb back up a drop

    layout := []engine.Map_Room{{cell = {0, 0}, size = {2, 1}}, {cell = {2, 0}, size = {1, 2}}}
    m := engine.room_map_make(layout)
    defer engine.room_map_destroy(&m)
    testing.expect(t, !engine.room_map_visited(&m, 1))
    engine.room_map_explore(&m, 1, {0.5, 0.9})
    engine.room_map_explore(&m, 1, {0.5, 0.95})
    c, total := engine.room_map_explored(&m, 1)
    testing.expect_value(t, c, 1)
    testing.expect_value(t, total, 2)
    testing.expect(t, m.explored[m.first[1] + 1]) // the lower cell
    engine.room_map_explore(&m, 0, {1.5, -1}) // clamped into the room
    testing.expect(t, m.explored[1])
}
