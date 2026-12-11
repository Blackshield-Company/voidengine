package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
MOVES := []engine.Fight_Move{
    // jab: 4 startup, 2 active, 7 recovery: +4 on hit, +2 on block
    {startup = 4, active = 2, recovery = 7, hitbox = {{0.3, 0.9}, {1.1, 1.3}}, damage = 30, hitstun = 12, blockstun = 10, pushback = 0.2, chip = 0},
    // heavy: slow, long reach, chip damage
    {startup = 12, active = 4, recovery = 20, hitbox = {{0.3, 0.6}, {1.8, 1.2}}, damage = 90, hitstun = 22, blockstun = 16, pushback = 0.5, chip = 8},
}

@(private="file")
pair :: proc(gap: f32) -> (a, b: engine.Fighter) {
    hurt := engine.Fight_Box{{-0.35, 0}, {0.35, 1.7}}
    a = {pos = {0, 0}, facing = 1, hurtbox = hurt, health = 1000, move = -1}
    b = {pos = {gap, 0}, facing = -1, hurtbox = hurt, health = 1000, move = -1}
    return
}

// Steps until both are actionable; returns the frame each became free.
@(private="file")
until_free :: proc(a, b: ^engine.Fighter) -> (fa, fb: int) {
    fa, fb = -1, -1
    for i in 1 ..< 200 {
        engine.fight_step(a, b, MOVES)
        if fa < 0 && engine.fight_actionable(a) { fa = i }
        if fb < 0 && engine.fight_actionable(b) { fb = i }
        if fa >= 0 && fb >= 0 { return }
    }
    return
}

@(test)
test_fight_frame_data :: proc(t: ^testing.T) {
    // the jab connects on frame startup + 1
    a, b := pair(1.0)
    testing.expect(t, engine.fight_start(&a, 0))
    hit_frame := -1
    for i in 1 ..< 20 {
        ev := engine.fight_step(&a, &b, MOVES)
        if ev.a_hit { hit_frame = i; break }
    }
    testing.expect_value(t, hit_frame, 5)
    testing.expect_value(t, b.health, 970)
    testing.expect(t, b.state == .Hitstun && b.pos.x > 1.0) // pushed back
    testing.expect(t, !engine.fight_start(&a, 0))          // busy: no cancel
    // advantage measured in the sim matches the formula, on hit and on block
    for blocked in ([]bool{false, true}) {
        for mi in 0 ..< 2 {
            x, y := pair(mi == 0 ? 1.0 : 1.6)
            y.blocking = blocked
            engine.fight_start(&x, mi)
            for i in 0 ..< 40 { if engine.fight_step(&x, &y, MOVES).a_hit { break }; _ = i }
            fa, fb := until_free(&x, &y)
            got := fb - fa
            want := engine.fight_advantage(MOVES[mi], blocked)
            testing.expectf(t, got == want, "move %d blocked %v: sim %+d formula %+d", mi, blocked, got, want)
            if blocked { testing.expect_value(t, y.health, 1000 - MOVES[mi].chip) }
        }
    }
    // the jab whiffs out of range, connects once only, and the heavy reaches further
    c, d := pair(2.0)
    engine.fight_start(&c, 0)
    for _ in 0 ..< 20 { testing.expect(t, !engine.fight_step(&c, &d, MOVES).a_hit) }
    e, f := pair(2.0)
    engine.fight_start(&e, 1)
    hits := 0
    for _ in 0 ..< 40 { if engine.fight_step(&e, &f, MOVES).a_hit { hits += 1 } }
    testing.expect_value(t, hits, 1)
}

@(test)
test_fight_trade_and_facing :: proc(t: ^testing.T) {
    // both jab on the same frame: they trade
    a, b := pair(1.0)
    engine.fight_start(&a, 0)
    engine.fight_start(&b, 0)
    traded := false
    for _ in 0 ..< 10 {
        ev := engine.fight_step(&a, &b, MOVES)
        if ev.a_hit || ev.b_hit { traded = ev.a_hit && ev.b_hit; break }
    }
    testing.expect(t, traded && a.health == 970 && b.health == 970)
    testing.expect(t, a.pos.x < 0 && b.pos.x > 1.0) // pushed apart
    // the hitbox mirrors with facing
    l := engine.Fighter{pos = {5, 0}, facing = -1}
    w := engine.fight_box_world(&l, MOVES[0].hitbox)
    testing.expect(t, w.min.x == 5 - 1.1 && w.max.x == 5 - 0.3)
    // a fighter in the middle of their own move cannot block
    x, y := pair(1.0)
    y.blocking = true
    engine.fight_start(&y, 1) // heavy startup: y is committed
    engine.fight_start(&x, 0)
    for _ in 0 ..< 10 { if engine.fight_step(&x, &y, MOVES).a_hit { break } }
    testing.expect(t, y.state == .Hitstun && y.health == 970)
}

@(test)
test_fight_motion_inputs :: proc(t: ^testing.T) {
    in_: engine.Fight_Input
    P :: u32(1)
    // numpad from stick + facing: down-forward when facing left is stick down-left
    testing.expect_value(t, engine.fight_numpad(1, -1, 1), u8(3))
    testing.expect_value(t, engine.fight_numpad(-1, -1, -1), u8(3))
    testing.expect_value(t, engine.fight_numpad(0, 0, 1), u8(5))
    testing.expect_value(t, engine.fight_numpad(-1, 0, 1), u8(4))
    // 2, 3, 6 + punch over a few frames: a fireball
    for d in ([]u8{5, 2, 2, 3, 6, 6}) { engine.fight_input_push(&in_, d, 0) }
    engine.fight_input_push(&in_, 6, P)
    testing.expect(t, engine.fight_input_motion(&in_, "236", P))
    testing.expect(t, !engine.fight_input_motion(&in_, "214", P))
    testing.expect(t, engine.fight_input_motion(&in_, "", P)) // a plain press
    // buffered: still there 3 frames later (holding the button is not a new press)
    for _ in 0 ..< 3 { engine.fight_input_push(&in_, 5, P) }
    testing.expect(t, engine.fight_input_motion(&in_, "236", P))
    engine.fight_input_push(&in_, 5, P)
    testing.expect(t, !engine.fight_input_motion(&in_, "236", P)) // buffer (4) ran out
    // too slow: the motion spread over more than the window does not count
    slow: engine.Fight_Input
    for d in ([]u8{2}) { engine.fight_input_push(&slow, d, 0) }
    for _ in 0 ..< 14 { engine.fight_input_push(&slow, 3, 0) }
    engine.fight_input_push(&slow, 6, P)
    testing.expect(t, !engine.fight_input_motion(&slow, "236", P))
    // consume: one input, one move
    quick: engine.Fight_Input
    for d in ([]u8{2, 3}) { engine.fight_input_push(&quick, d, 0) }
    engine.fight_input_push(&quick, 6, P)
    testing.expect(t, engine.fight_input_motion(&quick, "236", P))
    engine.fight_input_consume(&quick)
    testing.expect(t, !engine.fight_input_motion(&quick, "236", P))
}

@(private="file")
CANCEL_MOVES := []engine.Fight_Move{
    // jab (+4 on hit), cancellable into the special (move 2) on contact, up to 3 recovery frames in
    {startup = 4, active = 2, recovery = 7, hitbox = {{0.3, 0.9}, {1.1, 1.3}}, damage = 30, hitstun = 12, blockstun = 10, pushback = 0.2, cancel_into = 1 << 2, cancel_window = 3},
    // heavy: not in the jab's cancel list
    {startup = 12, active = 4, recovery = 20, hitbox = {{0.3, 0.6}, {1.8, 1.2}}, damage = 90, hitstun = 22, blockstun = 16, pushback = 0.5, chip = 8},
    // special: 6 startup, too slow to link after the jab (+4), so it only combos as a cancel
    {startup = 6, active = 3, recovery = 15, hitbox = {{0.3, 0.6}, {1.7, 1.3}}, damage = 60, hitstun = 18, blockstun = 12, pushback = 0.4},
}

@(test)
test_fight_cancels_and_combo :: proc(t: ^testing.T) {
    hurt := engine.Fight_Box{{-0.35, 0}, {0.35, 1.7}}
    mk :: proc(hurt: engine.Fight_Box, gap: f32) -> (a, b: engine.Fighter) {
        a = {pos = {0, 0}, facing = 1, hurtbox = hurt, health = 1000, move = -1}
        b = {pos = {gap, 0}, facing = -1, hurtbox = hurt, health = 1000, move = -1}
        return
    }
    // jab hits, cancel into the special on the hit frame: a true combo (defender still in hitstun)
    {
        a, b := mk(hurt, 1.0)
        engine.fight_start(&a, 0)
        testing.expect(t, !engine.fight_cancel(&a, CANCEL_MOVES, 2)) // not connected yet
        for _ in 0 ..< 10 { if engine.fight_step(&a, &b, CANCEL_MOVES).a_hit { break } }
        testing.expect_value(t, b.combo, 1)
        testing.expect(t, !engine.fight_cancel(&a, CANCEL_MOVES, 1)) // heavy not in the cancel list
        testing.expect(t, engine.fight_cancel(&a, CANCEL_MOVES, 2))
        landed := false
        for _ in 0 ..< 12 {
            if engine.fight_step(&a, &b, CANCEL_MOVES).a_hit { landed = true; break }
        }
        testing.expect(t, landed)
        testing.expect_value(t, b.combo, 2)
        testing.expect_value(t, b.health, 1000 - 30 - 60)
        until := 0
        for until < 60 && b.state == .Hitstun { engine.fight_step(&a, &b, CANCEL_MOVES); until += 1 }
        testing.expect_value(t, b.combo, 0) // reset once free
    }
    // same special as a link after the jab recovers: the defender is free first, so it is a fresh hit (combo 1)
    {
        a, b := mk(hurt, 1.0)
        engine.fight_start(&a, 0)
        for _ in 0 ..< 10 { if engine.fight_step(&a, &b, CANCEL_MOVES).a_hit { break } }
        for _ in 0 ..< 20 { if engine.fight_actionable(&a) { break }; engine.fight_step(&a, &b, CANCEL_MOVES) }
        testing.expect(t, engine.fight_start(&a, 2))
        landed := false
        for _ in 0 ..< 12 { if engine.fight_step(&a, &b, CANCEL_MOVES).a_hit { landed = true; break } }
        testing.expect(t, landed)
        testing.expect_value(t, b.combo, 1)
    }
    // a whiffed jab cannot be cancelled; a connected one only inside the window
    {
        a, b := mk(hurt, 3.0)
        engine.fight_start(&a, 0)
        for _ in 0 ..< 8 { engine.fight_step(&a, &b, CANCEL_MOVES) } // into recovery, never connected
        testing.expect(t, !engine.fight_cancel(&a, CANCEL_MOVES, 2))
        c, d := mk(hurt, 1.0)
        engine.fight_start(&c, 0)
        for _ in 0 ..< 10 { if engine.fight_step(&c, &d, CANCEL_MOVES).a_hit { break } }
        for c.state != .Recovery { engine.fight_step(&c, &d, CANCEL_MOVES) }
        for c.frame < 3 { engine.fight_step(&c, &d, CANCEL_MOVES) }
        testing.expect(t, !engine.fight_cancel(&c, CANCEL_MOVES, 2)) // window closed
        testing.expect(t, c.move == 0)
    }
}
