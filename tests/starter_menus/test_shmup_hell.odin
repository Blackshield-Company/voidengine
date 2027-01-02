package voidengine_test

// The shmup's bullet-hell mode (examples/shmup/hell.odin): the bullet pool
// reuses freed slots, each emitter fires its volley, the grid and the pass
// find the same bullets, a graze counts once per bullet, a hit costs a life,
// and the autopilot's run is identical on a rerun.

import "core:math"
import "core:testing"
import sh "../../examples/shmup"

@(test)
test_shmup_hell_pool :: proc(t: ^testing.T) {
    s: sh.Sim
    sh.sim_init_hell(&s, 3)
    defer sh.sim_destroy(&s)
    h := &s.hell
    for k in 0 ..< 10 { sh.hell_fire(h, {f32(k * 10), 100}, {0, 10}, 3, 0) }
    testing.expect_value(t, h.live, 10)
    sh.hell_kill(h, 2); sh.hell_kill(h, 5)
    testing.expect_value(t, h.live, 8)
    sh.hell_fire(h, {1, 1}, {}, 3, 0)
    sh.hell_fire(h, {2, 2}, {}, 3, 0)
    testing.expect_value(t, len(h.bullets), 10) // the freed slots, no growth
    testing.expect_value(t, h.live, 10)
    testing.expect_value(t, len(h.free), 0)
    // a ring fires its arms, a fan its arms, an aimed burst its count
    for kind in sh.Emitter_Kind {
        before := h.fired
        e := sh.Emitter{kind = kind, arms = 9, every = 1, speed = 50, spread = 1}
        sh.emit(h, &e, {150, 80}, s.pos)
        testing.expectf(t, h.fired - before == 9, "%v fired %d", kind, h.fired - before)
    }
    ok, why := sh.sim_check(&s)
    testing.expect(t, ok, why)
}

@(test)
test_shmup_hell_grid_equals_pass :: proc(t: ^testing.T) {
    s: sh.Sim
    sh.sim_init_hell(&s, 5)
    defer sh.sim_destroy(&s)
    h := &s.hell
    for k in 0 ..< 600 {
        a := f32(k) * 0.37
        sh.hell_fire(h, {150 + math.cos(a) * f32(k % 150), 200 + math.sin(a) * f32(k % 190)}, {}, 3, 0)
    }
    probes := [?][2]f32{{150, 200}, {30, 380}, {290, 10}, {150, 360}}
    for p in probes {
        h.use_grid = true
        sh.hell_index(h)
        sh.hell_near(h, p, 40)
        a := make(map[i32]bool, context.temp_allocator)
        for k in h.near { a[k] = true }
        h.use_grid = false
        sh.hell_near(h, p, 40)
        testing.expect_value(t, len(h.near), len(a))
        for k in h.near { testing.expect(t, a[k]) }
    }
}

@(test)
test_shmup_hell_graze_and_hit :: proc(t: ^testing.T) {
    s: sh.Sim
    sh.sim_init_hell(&s, 9)
    defer sh.sim_destroy(&s)
    h := &s.hell
    // one bullet passing 9 px beside the ship: a graze, once
    sh.hell_fire(h, s.pos + {9, -40}, {0, 120}, 3, 0)
    for _ in 0 ..< 60 { sh.hell_step(&s, {150, -500}, false) }
    testing.expect_value(t, h.graze, 1)
    // one straight at it: a hit
    sh.hell_fire(h, s.pos + {0, -30}, {0, 120}, 3, 0)
    hits := 0
    for _ in 0 ..< 30 { hits += sh.hell_step(&s, {150, -500}, false) }
    testing.expect_value(t, hits, 1)
}

@(test)
test_shmup_hell_rerun :: proc(t: ^testing.T) {
    hashes: [2]u64
    for k in 0 ..< 2 {
        s: sh.Sim
        sh.sim_init_hell(&s, 4)
        defer sh.sim_destroy(&s)
        for i := 0; i < 60 * 300 && !sh.sim_done(&s); i += 1 { sh.sim_step(&s, sh.autopilot(&s)) }
        testing.expect(t, s.won, "the autopilot breaks the pattern")
        hashes[k] = sh.sim_hash(&s)
    }
    testing.expect_value(t, hashes[0], hashes[1])
}
