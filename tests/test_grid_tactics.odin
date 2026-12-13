package voidengine_test

import "core:testing"
import engine "../src/core"

// Grid tactics: reach respects move points and terrain costs, passes allies,
// is blocked by enemies and never ends on an occupied tile; paths are
// contiguous and cost what reach says; ranged attacks need line of sight
// across opaque tiles; team phases skip wiped-out teams and count rounds.
@(test)
test_grid_tactics_reach_range_turns :: proc(t: ^testing.T) {
    m := engine.tactics_map_make(7, 5)
    defer engine.tactics_map_destroy(&m)
    // row 2: a forest (cost 2) at x=2, a wall (impassable, opaque) at x=4
    m.cost[2 * 7 + 2] = 2
    m.cost[2 * 7 + 4] = 0
    m.opaque[2 * 7 + 4] = true
    team := []u8{0, 0, 1}
    m.occupant[2 * 7 + 0] = 0 // mover at (0, 2)
    m.occupant[2 * 7 + 1] = 1 // ally right next to it
    m.occupant[1 * 7 + 3] = 2 // enemy at (3, 1)
    r := engine.tactics_reach(&m, {0, 2}, 3, team)
    defer engine.tactics_reach_destroy(&r)
    idx :: proc(x, y: int) -> int { return y * 7 + x }
    testing.expect_value(t, r.cost[idx(1, 2)], i32(1))     // through the ally's tile...
    testing.expect(t, !r.can_stop[idx(1, 2)])             // ...but not stopping on it
    testing.expect_value(t, r.cost[idx(2, 2)], i32(3))     // forest costs 2
    testing.expect_value(t, r.cost[idx(3, 2)], i32(-1))    // 4 > 3 move points
    testing.expect_value(t, r.cost[idx(3, 1)], i32(-1))    // the enemy's tile
    testing.expect(t, r.can_stop[idx(0, 2)])               // staying is allowed
    testing.expect_value(t, r.cost[idx(2, 1)], i32(3))     // around the forest: (0,1) (1,1) (2,1)
    // the enemy blocks: with more move the tile behind it is reached the long way
    r2 := engine.tactics_reach(&m, {0, 2}, 10, team)
    defer engine.tactics_reach_destroy(&r2)
    testing.expect_value(t, r2.cost[idx(4, 1)], i32(7))    // not through (3,1): (1,2) (1,1) (2,1) (2,0) (3,0) (4,0) (4,1)
    path := engine.tactics_path(&m, &r2, {4, 1})
    defer delete(path)
    testing.expect(t, len(path) > 0 && path[0] == [2]int{0, 2} && path[len(path) - 1] == [2]int{4, 1})
    total := i32(0)
    for i in 1 ..< len(path) {
        testing.expect_value(t, engine.tactics_manhattan(path[i - 1], path[i]), 1)
        testing.expect(t, path[i] != [2]int{3, 1})
        total += i32(m.cost[idx(path[i].x, path[i].y)])
    }
    testing.expect_value(t, total, r2.cost[idx(4, 1)])

    // ranges and line of sight
    testing.expect(t, engine.tactics_in_range(&m, {3, 2}, {5, 2}, 2, 3, false))
    testing.expect(t, !engine.tactics_in_range(&m, {3, 2}, {5, 2}, 2, 3, true)) // the wall at (4, 2)
    testing.expect(t, engine.tactics_in_range(&m, {3, 3}, {5, 3}, 2, 3, true))
    testing.expect(t, !engine.tactics_in_range(&m, {3, 3}, {4, 3}, 2, 3, false)) // too close
    // moving
    testing.expect(t, engine.tactics_move(&m, {0, 2}, {0, 1}))
    testing.expect(t, !engine.tactics_move(&m, {0, 1}, {1, 2})) // occupied
    testing.expect_value(t, m.occupant[idx(0, 1)], 0)

    // phases: team 1 has nobody alive -> blue again, next round
    turn: engine.Tactics_Turn
    defer engine.tactics_turn_destroy(&turn)
    engine.tactics_turn_begin(&turn, 2, 3)
    alive := []bool{true, true, false}
    testing.expect_value(t, engine.tactics_turn_next_unit(&turn, team, alive), 0)
    turn.acted[0] = true
    testing.expect_value(t, engine.tactics_turn_next_unit(&turn, team, alive), 1)
    turn.acted[1] = true
    testing.expect_value(t, engine.tactics_turn_next_unit(&turn, team, alive), -1)
    engine.tactics_turn_end_phase(&turn, team, alive)
    testing.expect_value(t, turn.team, 0)
    testing.expect_value(t, turn.round, 2)
    testing.expect(t, !turn.acted[0])
}
