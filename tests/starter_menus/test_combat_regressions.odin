package voidengine_test

import "core:sync"
import "core:testing"
import cb "../../examples/card_battle"
import tactics "../../examples/tactics"
import topdown "../../examples/topdown_rpg"
import ve "voidengine:core"

// Topdown's ability database is shared, so its sims cannot run in parallel tests.
topdown_test_mutex: sync.Mutex

@(test)
test_card_turn_player_death_precedes_victory :: proc(t: ^testing.T) {
    s := new(cb.Sim)
    defer free(s)
    cb.sim_init(s, 1)
    defer cb.sim_destroy(s)
    s.hp = 1
    s.enemies[0].intent = 0 // the first attack is lethal
    s.enemies[1].hp = 1
    s.enemies[1].burn = 1 // the second enemy dies later in the same turn
    testing.expect(t, cb.end_turn(s))
    testing.expect_value(t, s.phase, cb.Phase.Lost)
    testing.expect_value(t, s.hp, 0)
}

@(test)
test_tactics_rejected_action_is_atomic :: proc(t: ^testing.T) {
    s := new(tactics.Sim)
    defer free(s)
    tactics.sim_init(s, 1)
    defer tactics.sim_destroy(s)
    for &occ in s.tmap.occupant { occ = ve.TACTICS_NONE }
    for &alive in s.alive { alive = false }
    attacker := &s.units[0]
    target := &s.units[4]
    attacker.pos = {1, 1}
    attacker.alive = true
    target.pos = {10, 10}
    target.alive = true
    s.alive[0], s.alive[4] = true, true
    s.tmap.occupant[1 * tactics.MAP_W + 1] = 0
    s.tmap.occupant[10 * tactics.MAP_W + 10] = 4
    act := tactics.Action{unit = 0, to = {1, 2}, target = 4} // legal move, impossible attack
    testing.expect(t, !tactics.sim_act(s, act))
    testing.expect_value(t, attacker.pos, [2]int{1, 1})
    testing.expect_value(t, s.tmap.occupant[1 * tactics.MAP_W + 1], 0)
    testing.expect_value(t, s.tmap.occupant[2 * tactics.MAP_W + 1], ve.TACTICS_NONE)
    testing.expect(t, !s.turn.acted[0] && s.actions == 0)
    testing.expect(t, !tactics.sim_act(s, {unit = -1, to = {0, 0}, target = -1}))
    testing.expect(t, !tactics.sim_act(s, {unit = 0, to = {1, 2}, target = len(s.units)}))
}

@(test)
test_topdown_load_restores_closed_and_open_doors :: proc(t: ^testing.T) {
    sync.mutex_lock(&topdown_test_mutex)
    defer sync.mutex_unlock(&topdown_test_mutex)
    s := new(topdown.Sim)
    defer free(s)
    topdown.sim_init(s, 1)
    defer topdown.sim_destroy(s)
    s.key_state = 2
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    topdown.sim_save(s, &w)
    // Simulate opening the door after the save, then load the older closed state.
    s.key_state = 3
    ve.collision_grid_set(&s.grid, i32(s.door.x), i32(s.door.y), .Empty)
    ve.nav_set(&s.nav, s.door, 1)
    testing.expect(t, topdown.sim_load(s, w.buf[:]))
    testing.expect(t, s.key_state == 2 && ve.collision_grid_get(&s.grid, i32(s.door.x), i32(s.door.y)) == .Solid)
    testing.expect_value(t, ve.nav_cost(&s.nav, s.door), ve.NAV_BLOCKED)
    // The forward transition restores the open state too.
    ve.ser_writer_destroy(&w)
    s.key_state = 3
    topdown.sim_save(s, &w)
    s.key_state = 2
    ve.collision_grid_set(&s.grid, i32(s.door.x), i32(s.door.y), .Solid)
    ve.nav_set(&s.nav, s.door, ve.NAV_BLOCKED)
    testing.expect(t, topdown.sim_load(s, w.buf[:]))
    testing.expect(t, s.key_state == 3 && ve.collision_grid_get(&s.grid, i32(s.door.x), i32(s.door.y)) == .Empty)
    testing.expect_value(t, ve.nav_cost(&s.nav, s.door), u8(1))
}
