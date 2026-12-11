package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

// A rod pendulum (L = 2 m, released at 30 deg) swings with the textbook
// period 2 pi sqrt(L/g) (1 + theta^2 / 16) and keeps its length and most of
// its amplitude.
@(test)
test_joint_pendulum_period :: proc(t: ^testing.T) {
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    bw.sleep_speed = 0
    L := f32(2)
    th := math.to_radians(f32(30))
    anchor := [3]f32{0, 5, 0}
    b := engine.r3d_body_add(&bw, anchor + {L * math.sin(th), -L * math.cos(th), 0}, 0.1)
    engine.r3d_joint_add(&bw, b, -1, anchor = anchor)
    DT :: f32(1.0 / 240)
    crossings: [dynamic]f32
    defer delete(crossings)
    prev_x := bw.bodies[b].pos.x
    max_len_err := f32(0)
    last_amp := f32(0)
    for i in 1 ..= 240 * 12 {
        engine.r3d_bodies_step(&bw, nil, DT)
        p := bw.bodies[b].pos
        max_len_err = max(max_len_err, abs(linalg.length(p - anchor) - L))
        if prev_x > 0 && p.x <= 0 { append(&crossings, f32(i) * DT) } // right-to-left crossings: one per period
        if i > 240 * 10 { last_amp = max(last_amp, p.x) }
        prev_x = p.x
    }
    want := 2 * math.PI * math.sqrt(L / 9.8) * (1 + th * th / 16)
    period := (crossings[len(crossings) - 1] - crossings[0]) / f32(len(crossings) - 1)
    testing.expectf(t, abs(period - want) / want < 0.02, "period %v want %v", period, want)
    testing.expectf(t, max_len_err < 0.005, "length error %v m", max_len_err)
    amp0 := L * math.sin(th)
    testing.expectf(t, last_amp > amp0 * 0.85, "amplitude %v of %v after 12 s", last_amp, amp0)
}

// A 10-link chain released horizontally swings with every link at its length; a rope shorter than its rest length does not pull (free fall
// until taut).
@(test)
test_joint_chain_and_slack_rope :: proc(t: ^testing.T) {
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    anchor := [3]f32{0, 10, 0}
    prev := -1
    first := -1
    for i in 0 ..< 10 {
        b := engine.r3d_body_add(&bw, anchor + {f32(i + 1) * 0.5, 0, 0}, 0.1) // starts horizontal
        if prev < 0 { engine.r3d_joint_add(&bw, b, -1, 0.5, anchor = anchor); first = b } else { engine.r3d_joint_add(&bw, b, prev, 0.5) }
        prev = b
    }
    // no air drag: it swings for good; links must hold their length all along, the end can never
    // drop below the full chain length under the anchor, and it does pass under it
    worst := f32(0)
    lowest := f32(100)
    crossed := false
    for _ in 0 ..< 240 * 20 {
        engine.r3d_bodies_step(&bw, nil, 1.0 / 240)
        for j in bw.joints {
            A := bw.bodies[j.a].pos
            B := j.b >= 0 ? bw.bodies[j.b].pos : j.anchor
            worst = max(worst, abs(linalg.length(A - B) - 0.5))
        }
        e := bw.bodies[prev].pos
        lowest = min(lowest, e.y)
        if e.x < 0 { crossed = true }
    }
    testing.expectf(t, worst < 0.02, "link length error %v", worst)
    testing.expectf(t, lowest > 10 - 5 - 0.05, "chain end dropped to %v", lowest)
    testing.expect(t, crossed, "the chain never swung past the anchor")
    _ = first
    // slack rope: 3 m rope, body 1 m below the anchor, dropped
    r: engine.R3D_Body_World
    engine.r3d_bodies_init(&r)
    defer engine.r3d_bodies_destroy(&r)
    b := engine.r3d_body_add(&r, {0, 9, 0}, 0.1)
    engine.r3d_joint_add(&r, b, -1, 3, rope = true, anchor = {0, 10, 0})
    DT :: f32(1.0 / 240)
    for _ in 0 ..< 120 { engine.r3d_bodies_step(&r, nil, DT) } // 0.5 s: still slack (taut after ~0.64 s)
    free_v := 9.8 * f32(0.5)
    testing.expectf(t, abs(r.bodies[b].vel.y + free_v) < 0.05, "slack rope pulled: vy %v want %v", r.bodies[b].vel.y, -free_v)
    for _ in 0 ..< 240 * 3 { engine.r3d_bodies_step(&r, nil, DT) }
    testing.expectf(t, abs(linalg.length(r.bodies[b].pos - [3]f32{0, 10, 0}) - 3) < 0.01, "rope length %v", linalg.length(r.bodies[b].pos - [3]f32{0, 10, 0}))
}
