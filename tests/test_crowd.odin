package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(private="file")
run_crowd :: proc(c: ^engine.Crowd, secs: f32) -> f32 {
    t: f32
    for t < secs && !engine.crowd_all_arrived(c) { engine.crowd_step(c, 1.0 / 30); t += 1.0 / 30 }
    return t
}

@(test)
test_crowd_lines_cross :: proc(t: ^testing.T) {
    c: engine.Crowd
    engine.crowd_init(&c)
    defer engine.crowd_destroy(&c)
    // two columns of 8 swap sides through each other
    for i in 0 ..< 8 {
        z := f32(i) * 1.2 - 4.2
        engine.crowd_add(&c, {-8, z}, {8, z})
        engine.crowd_add(&c, {8, z + 0.3}, {-8, z + 0.3})
    }
    secs := run_crowd(&c, 60)
    testing.expectf(t, engine.crowd_all_arrived(&c), "not all arrived after %.1f s", secs)
    for a in c.agents { testing.expect(t, linalg.length(a.goal - a.pos) < 0.6) }
    // the straight path is 16 m at 1.5 m/s (10.7 s): detours must stay reasonable
    testing.expectf(t, secs < 30, "took %.1f s", secs)
    testing.expectf(t, c.min_gap > -0.12, "worst overlap %.3f m", -c.min_gap)
}

@(test)
test_crowd_antipodal_circle :: proc(t: ^testing.T) {
    c: engine.Crowd
    engine.crowd_init(&c)
    defer engine.crowd_destroy(&c)
    N :: 12
    for i in 0 ..< N {
        a := f32(i) / N * math.TAU
        p := [2]f32{math.cos(a), math.sin(a)} * 6
        engine.crowd_add(&c, p, -p)
    }
    secs := run_crowd(&c, 60)
    testing.expectf(t, engine.crowd_all_arrived(&c), "not all arrived after %.1f s", secs)
    testing.expectf(t, c.min_gap > -0.12, "worst overlap %.3f m", -c.min_gap)
    // deterministic: the same setup ends in the same place
    d: engine.Crowd
    engine.crowd_init(&d)
    defer engine.crowd_destroy(&d)
    for i in 0 ..< N {
        a := f32(i) / N * math.TAU
        p := [2]f32{math.cos(a), math.sin(a)} * 6
        engine.crowd_add(&d, p, -p)
    }
    run_crowd(&d, 60)
    for a, i in c.agents { testing.expect(t, a.pos == d.agents[i].pos) }
}

@(test)
test_crowd_parked_obstacle :: proc(t: ^testing.T) {
    c: engine.Crowd
    engine.crowd_init(&c)
    defer engine.crowd_destroy(&c)
    // an agent already at its goal sits on the straight line; the walker goes around
    engine.crowd_add(&c, {0, 0}, {0, 0})
    w := engine.crowd_add(&c, {-6, 0.05}, {6, 0})
    run_crowd(&c, 30)
    testing.expect(t, c.agents[w].arrived)
    testing.expect(t, linalg.length(c.agents[0].pos) < 0.3) // barely nudged
    testing.expectf(t, c.min_gap > -0.12, "worst overlap %.3f m", -c.min_gap)
}
