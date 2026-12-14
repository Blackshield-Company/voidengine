package voidengine_test

import "core:testing"
import engine "../src/core"

// Every curve starts at 0 and ends at 1; the families that neither overshoot
// nor bounce rise monotonically; Bounce stays inside 0..1; Back and Elastic
// overshoot.
@(test)
test_tween_ease_curves :: proc(t: ^testing.T) {
    for e in engine.Ease {
        testing.expectf(t, abs(engine.ease(e, 0)) < 1e-5, "%v(0) = %v", e, engine.ease(e, 0))
        testing.expectf(t, abs(engine.ease(e, 1) - 1) < 1e-5, "%v(1) = %v", e, engine.ease(e, 1))
        overshoots := e >= .Back_In && e <= .Elastic_In_Out
        if overshoots { continue }
        bounces := e >= .Bounce_In
        prev := f32(-1)
        for i in 0 ..= 200 {
            v := engine.ease(e, f32(i) / 200)
            testing.expectf(t, bounces || v >= prev - 1e-5, "%v not monotonic at %d", e, i)
            testing.expect(t, v >= -1e-5 && v <= 1 + 1e-5)
            prev = v
        }
    }
    testing.expect(t, engine.ease(.Back_Out, 0.6) > 1)
    testing.expect(t, engine.ease(.Back_In, 0.2) < 0)
    min_e := f32(1)
    for i in 0 ..= 100 { min_e = min(min_e, engine.ease(.Elastic_In, f32(i) / 100)) }
    testing.expect(t, min_e < 0)
    testing.expect_value(t, engine.ease(.Linear, 0.25), 0.25)
    testing.expect_value(t, engine.ease(.Quad_In, 2), 1) // clamped
    testing.expect(t, abs(engine.ease(.Sine_In_Out, 0.5) - 0.5) < 1e-5)
    testing.expect_value(t, engine.ease_color({0, 0, 0, 255}, {255, 100, 0, 255}, .Linear, 0.5), engine.Ui_Color{128, 50, 0, 255})
}

// A tween writes its target each step and lands exactly on the end value;
// a delay holds it; timescale stretches it.
@(test)
test_tween_basic_delay_timescale :: proc(t: ^testing.T) {
    ts: engine.Tweens
    engine.tweens_init(&ts, 8)
    defer engine.tweens_destroy(&ts)
    x: f32 = -5
    id := engine.tween_f32(&ts, &x, 0, 10, 1, .Linear)
    testing.expect_value(t, x, 0) // the start value at once
    for _ in 0 ..< 4 { engine.tweens_step(&ts, 0.125) }
    testing.expect_value(t, x, 5)
    for _ in 0 ..< 4 { engine.tweens_step(&ts, 0.125) }
    testing.expect_value(t, x, 10)
    testing.expect(t, engine.tween_finished(&ts, id))
    engine.tweens_step(&ts, 0.125)
    testing.expect(t, engine.tween_finished(&ts, id)) // its slot is free now: still reads finished
    testing.expect_value(t, engine.tweens_active(&ts), 0)

    p: [2]f32
    d := engine.tween_vec2(&ts, &p, {0, 0}, {4, 8}, 0.5, .Linear, delay = 0.25)
    engine.tweens_step(&ts, 0.125)
    testing.expect_value(t, p, [2]f32{0, 0}) // in its delay
    engine.tweens_step(&ts, 0.25)            // 0.125 past the delay
    testing.expect_value(t, p, [2]f32{1, 2})
    ts.timescale = 0.5
    engine.tweens_step(&ts, 0.25) // counts as 0.125
    testing.expect_value(t, p, [2]f32{2, 4})
    ts.timescale = 1
    engine.tweens_step(&ts, 0.25)
    testing.expect_value(t, p, [2]f32{4, 8})
    testing.expect(t, engine.tween_finished(&ts, d))
}

// Repeat counts plays; yoyo goes back and forth and ends where the play
// count says; forever never ends; cancel stops with or without snapping.
@(test)
test_tween_repeat_yoyo_cancel :: proc(t: ^testing.T) {
    ts: engine.Tweens
    engine.tweens_init(&ts, 8)
    defer engine.tweens_destroy(&ts)
    v: f32
    id := engine.tween_f32(&ts, &v, 0, 1, 0.5, .Linear)
    engine.tween_repeat(&ts, id, 2, yoyo = true) // three plays: up, down, up
    seen_down := false
    for i in 0 ..< 12 {
        engine.tweens_step(&ts, 0.125)
        if i == 5 { testing.expect_value(t, v, 0.5); seen_down = true } // halfway down the second play
    }
    testing.expect(t, seen_down)
    testing.expect_value(t, v, 1)
    testing.expect_value(t, engine.tween_plays(&ts, id), 3)
    testing.expect(t, engine.tween_finished(&ts, id))

    w: f32
    yo := engine.tween_f32(&ts, &w, 0, 1, 0.25, .Linear)
    engine.tween_repeat(&ts, yo, 1, yoyo = true) // up then down: ends at the start
    for _ in 0 ..< 4 { engine.tweens_step(&ts, 0.125) }
    testing.expect_value(t, w, 0)

    f: f32
    forever := engine.tween_f32(&ts, &f, 0, 1, 0.25, .Linear)
    engine.tween_repeat(&ts, forever, -1, yoyo = true)
    for _ in 0 ..< 100 { engine.tweens_step(&ts, 0.125) }
    testing.expect(t, !engine.tween_finished(&ts, forever))
    testing.expect_value(t, engine.tween_plays(&ts, forever), 50)
    engine.tween_cancel(&ts, forever)
    testing.expect(t, engine.tween_finished(&ts, forever))

    c: f32
    cid := engine.tween_f32(&ts, &c, 0, 7, 1, .Linear)
    engine.tweens_step(&ts, 0.125)
    engine.tween_cancel(&ts, cid, snap = true)
    testing.expect_value(t, c, 7)
}

// Sequences: steps one after another (each begins on the step after the one
// before it ends), joined tweens in parallel, waits; callbacks fire once.
@(test)
test_tween_sequence_timing :: proc(t: ^testing.T) {
    ts: engine.Tweens
    engine.tweens_init(&ts, 16)
    defer engine.tweens_destroy(&ts)
    a, b, c: f32
    done := 0
    seq := engine.tween_sequence(&ts)
    // put the later step in a lower slot first: order in the pool must not matter
    later := engine.tween_f32(&ts, &c, 0, 1, 0.25, .Linear)
    first := engine.tween_f32(&ts, &a, 0, 1, 0.5, .Linear)
    engine.tween_seq_add(&seq, first)
    engine.tween_seq_join(&seq, engine.tween_f32(&ts, &b, 0, 1, 0.25, .Linear))
    engine.tween_seq_wait(&seq, 0.25)
    engine.tween_seq_add(&seq, later)
    engine.tween_on_done(&ts, later, proc(user: rawptr, id: engine.Tween_Id) { (^int)(user)^ += 1 }, &done)
    steps := 0
    c_started := -1
    for !engine.tween_seq_done(&seq) && steps < 100 {
        engine.tweens_step(&ts, 0.125)
        steps += 1
        if c > 0 && c_started < 0 { c_started = steps }
        if steps == 2 { testing.expect(t, b == 1 && a == 0.5) } // joined: b runs alongside a
        if steps <= 6 { testing.expect_value(t, c, 0) }
    }
    // a ends at step 4, the wait runs steps 5-6, c moves from step 7 and ends at 8
    testing.expect_value(t, c_started, 7)
    testing.expect_value(t, steps, 8)
    testing.expect_value(t, c, 1)
    testing.expect_value(t, done, 1)
    // no allocation in steady state: the pool reuses its slots
    for _ in 0 ..< 200 {
        x: f32
        engine.tween_f32(&ts, &x, 0, 1, 0.125)
        engine.tweens_step(&ts, 0.125)
        engine.tweens_step(&ts, 0.125)
    }
    testing.expect_value(t, ts.grown, 0)
    testing.expect(t, len(ts.items) <= 16)
}

// Determinism: the same steps give the same values bit for bit.
@(test)
test_tween_deterministic :: proc(t: ^testing.T) {
    run :: proc() -> [3]f32 {
        ts: engine.Tweens
        engine.tweens_init(&ts, 8)
        defer engine.tweens_destroy(&ts)
        a, b: f32
        col: [4]f32
        engine.tween_f32(&ts, &a, 0, 3, 0.7, .Elastic_Out)
        id := engine.tween_f32(&ts, &b, 1, -1, 0.3, .Bounce_In_Out)
        engine.tween_repeat(&ts, id, -1, true)
        engine.tween_vec4(&ts, &col, {0, 0, 0, 255}, {255, 64, 32, 0}, 0.9, .Back_In_Out)
        for _ in 0 ..< 37 { engine.tweens_step(&ts, 1.0 / 60) }
        return {a, b, col[1]}
    }
    testing.expect_value(t, run(), run())
}
