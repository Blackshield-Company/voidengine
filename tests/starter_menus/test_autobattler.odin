package voidengine_test

// The auto battler starter (examples/autobattler): buying, the bench, three
// copies merging into a star, selling and rerolling; battles that are a pure
// function of the boards and the seed (the clients replay them); pieces on
// the wire; and whole matches over loopback UDP with two headless clients
// against the listen server (the good pilot wins with every replayed battle
// matching the server, the bad pilot loses).

import "core:testing"
import ve "voidengine:core"
import ab "../../examples/autobattler"

@(test)
test_autobattler_shop_and_merge :: proc(t: ^testing.T) {
    m: ab.Match
    ab.match_init(&m, 5)
    defer ab.match_destroy(&m)
    p := &m.players[0]
    p.gold = 20
    for &s in p.shop { s = 0 } // five Squires
    testing.expect(t, ab.cmd_apply(&m, 0, {kind = .Buy, slot = 0}))
    testing.expect(t, ab.cmd_apply(&m, 0, {kind = .Buy, slot = 1}))
    testing.expect_value(t, len(p.board), 2)
    testing.expect(t, ab.cmd_apply(&m, 0, {kind = .Buy, slot = 2}))
    // three Squires became one with two stars
    testing.expect_value(t, len(p.board), 1)
    testing.expect_value(t, p.board[0].star, u8(2))
    testing.expect(t, .Merge in m.events[0])
    testing.expect_value(t, p.gold, 17)
    testing.expect(t, !ab.cmd_apply(&m, 0, {kind = .Buy, slot = 2}), "a sold slot")
    // to the bench and back, sell for what it cost
    testing.expect(t, ab.cmd_apply(&m, 0, {kind = .Toggle, slot = 0}))
    testing.expect_value(t, len(p.board), 0)
    testing.expect_value(t, p.bench[0].star, u8(2))
    testing.expect(t, ab.cmd_apply(&m, 0, {kind = .Toggle, slot = 0}))
    testing.expect_value(t, len(p.board), 1)
    testing.expect(t, ab.cmd_apply(&m, 0, {kind = .Sell, slot = 0}))
    testing.expect_value(t, p.gold, 20)
    testing.expect(t, ab.cmd_apply(&m, 0, {kind = .Reroll}))
    testing.expect_value(t, p.gold, 20 - ab.REROLL_COST)
    p.gold = 0
    testing.expect(t, !ab.cmd_apply(&m, 0, {kind = .Reroll}), "no gold, no reroll")
    testing.expect(t, ab.match_check(&m) == "", ab.match_check(&m))
}

@(test)
test_autobattler_battles :: proc(t: ^testing.T) {
    strong := []ab.Piece{{7, 2}, {4, 2}, {5, 1}} // Warden, Knight, Pyromancer
    weak := []ab.Piece{{0, 1}, {1, 1}}           // Squire, Archer
    h: [2]u64
    for k in 0 ..< 2 {
        b: ab.Battle
        r := ab.battle_run(&b, strong, weak, 42)
        ab.battle_destroy(&b)
        testing.expect_value(t, r.winner, 0)
        testing.expect(t, r.left[0] > 0 && r.left[1] == 0)
        h[k] = r.hash
    }
    testing.expect_value(t, h[0], h[1])
    // the other way round: the strong side still wins (side 1 now)
    b: ab.Battle
    b.record = true
    r := ab.battle_run(&b, weak, strong, 42)
    testing.expect_value(t, r.winner, 1)
    testing.expect_value(t, len(b.frames), r.steps + 1)
    testing.expect(t, len(b.shots) > 0)
    ab.battle_destroy(&b)
    // the formation: melee in the front row, ranged at the back
    cells: [dynamic][2]int
    defer delete(cells)
    ab.formation([]ab.Piece{{0, 1}, {1, 1}}, &cells)
    testing.expect_value(t, cells[0].y, 0)
    testing.expect_value(t, cells[1].y, ab.BOARD_D - 1)
    // an empty board loses at once
    e: ab.Battle
    r2 := ab.battle_run(&e, nil, weak, 1)
    ab.battle_destroy(&e)
    testing.expect_value(t, r2.winner, 1)
    testing.expect_value(t, r2.steps, 0)
}

@(test)
test_autobattler_wire :: proc(t: ^testing.T) {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    ab.write_pieces(&w, []ab.Piece{{3, 1}, {8, 3}})
    ve.ser_write_u8(&w, 77)
    r := ve.ser_reader(w.buf[:])
    out: [dynamic]ab.Piece
    defer delete(out)
    ab.read_pieces(&r, &out)
    testing.expect_value(t, len(out), 2)
    testing.expect(t, out[1].kind == 8 && out[1].star == 3)
    testing.expect_value(t, ve.ser_read_u8(&r), u8(77)) // nothing over-read
}

@(test)
test_autobattler_online_matches :: proc(t: ^testing.T) {
    good := ab.match_run(9, .Good, ab.CHECK_COND)
    testing.expect(t, good.ok, good.why)
    testing.expect(t, good.won, "the good pilot is last standing")
    testing.expect(t, good.replays > 10 && good.mismatches == 0, "every battle replayed on the clients matches the server")
    testing.expect_value(t, good.rejected, 0)
    bad := ab.match_run(9, .Idle, ab.CHECK_COND)
    testing.expect(t, bad.ok, bad.why)
    testing.expect(t, !bad.won && bad.place > 1)
}
