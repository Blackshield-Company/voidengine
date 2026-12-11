package voidengine_test

import "core:testing"
import engine "../src/core"

// 2000 wandering entities, 8 moving clients, 150 updates: every client's
// visible set equals a brute-force model with the same hysteresis rule, the
// enter / leave events replayed on a mirror give the same sets, removed
// entities leave, and the grid checks far fewer pairs than all of them.
@(test)
test_aoi_matches_brute_force :: proc(t: ^testing.T) {
    w: engine.Aoi_World
    engine.aoi_init(&w, 32, 4)
    defer engine.aoi_destroy(&w)
    rng := engine.rng_make(4242)
    N :: 2000
    C :: 8
    pos: [N][2]f32
    alive: [N]bool
    for i in 0 ..< N {
        pos[i] = {engine.rng_range_f(&rng, 0, 1000), engine.rng_range_f(&rng, 0, 1000)}
        alive[i] = true
        engine.aoi_set(&w, u32(i), pos[i])
    }
    cpos: [C][2]f32
    model, mirror: [C]map[u32]bool
    defer for c in 0 ..< C { delete(model[c]); delete(mirror[c]) }
    for c in 0 ..< C {
        cpos[c] = {engine.rng_range_f(&rng, 100, 900), engine.rng_range_f(&rng, 100, 900)}
        testing.expect_value(t, engine.aoi_add_client(&w, cpos[c], 60), c)
    }
    bad, enters, leaves, max_checked := 0, 0, 0, 0
    for step in 0 ..< 150 {
        for i in 0 ..< N {
            if !alive[i] { continue }
            pos[i] += {engine.rng_range_f(&rng, -3, 3), engine.rng_range_f(&rng, -3, 3)}
            engine.aoi_set(&w, u32(i), pos[i])
        }
        if step == 75 { for i in 0 ..< N { if i % 10 == 0 { alive[i] = false; engine.aoi_remove(&w, u32(i)) } } }
        for c in 0 ..< C {
            cpos[c] += {engine.rng_range_f(&rng, -6, 6), engine.rng_range_f(&rng, -6, 6)}
            engine.aoi_move_client(&w, c, cpos[c])
        }
        for ev in engine.aoi_update(&w) {
            if ev.enter { mirror[ev.client][ev.entity] = true; enters += 1 } else { delete_key(&mirror[ev.client], ev.entity); leaves += 1 }
        }
        max_checked = max(max_checked, w.checked)
        // brute-force model
        for c in 0 ..< C {
            for i in 0 ..< N {
                id := u32(i)
                d := pos[i] - cpos[c]
                d2 := d.x * d.x + d.y * d.y
                r: f32 = model[c][id] ? 64 : 60
                vis := alive[i] && d2 <= r * r
                if vis { model[c][id] = true } else { delete_key(&model[c], id) }
            }
            if len(model[c]) != len(mirror[c]) || len(model[c]) != len(w.clients[c].visible) { bad += 1; continue }
            for id in model[c] { if !mirror[c][id] || !w.clients[c].visible[id] { bad += 1; break } }
        }
    }
    testing.expectf(t, bad == 0, "%d client-steps differ from the model", bad)
    testing.expect(t, enters > 0 && leaves > 0)
    testing.expectf(t, max_checked < N * C / 4, "grid checked %d pairs (all: %d)", max_checked, N * C)
}

// An entity pacing across the edge enters once (hysteresis), leaves once
// when it really goes.
@(test)
test_aoi_hysteresis :: proc(t: ^testing.T) {
    w: engine.Aoi_World
    engine.aoi_init(&w, 16, 4)
    defer engine.aoi_destroy(&w)
    c := engine.aoi_add_client(&w, {0, 0}, 50)
    n_in, n_out := 0, 0
    count :: proc(evs: []engine.Aoi_Event, n_in, n_out: ^int) { for e in evs { if e.enter { n_in^ += 1 } else { n_out^ += 1 } } }
    for k in 0 ..< 40 {
        x: f32 = k % 2 == 0 ? 49 : 52 // in, just out (inside the hysteresis band)
        engine.aoi_set(&w, 7, {x, 0})
        count(engine.aoi_update(&w), &n_in, &n_out)
    }
    testing.expect(t, n_in == 1 && n_out == 0)
    engine.aoi_set(&w, 7, {60, 0})
    count(engine.aoi_update(&w), &n_in, &n_out)
    testing.expect_value(t, n_out, 1)
    engine.aoi_remove_client(&w, c)
    testing.expect_value(t, len(engine.aoi_update(&w)), 0)
}
