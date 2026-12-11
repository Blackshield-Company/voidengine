package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
parse_map :: proc(rows: []string) -> (opaque: []bool, w, h: int) {
    h = len(rows); w = len(rows[0])
    opaque = make([]bool, w * h)
    for r, y in rows { for x in 0 ..< w { opaque[y * w + x] = r[x] == '#' } }
    return
}

@(test)
test_grid_fov_room_and_pillar :: proc(t: ^testing.T) {
    rows := []string{
        "###########",
        "#.........#",
        "#.........#",
        "#....#....#",
        "#.........#",
        "#.........#",
        "###########",
    }
    opaque, w, h := parse_map(rows)
    defer delete(opaque)
    vis := make([]bool, w * h)
    defer delete(vis)
    // from the left of the pillar: everything but the shadow behind it
    n := engine.grid_fov_compute(opaque, w, h, 2, 3, 0, vis)
    testing.expect(t, n > 0)
    testing.expect(t, vis[3 * w + 5])  // the pillar itself is lit
    testing.expect(t, !vis[3 * w + 6] && !vis[3 * w + 7] && !vis[3 * w + 9]) // straight behind it
    testing.expect(t, vis[1 * w + 9] && vis[5 * w + 9])  // the far corners
    for x in 0 ..< w { testing.expect(t, vis[0 * w + x] || x == 0 || x == w - 1) } // the top wall is lit
    // an open room with no pillar: every tile, walls included
    opaque[3 * w + 5] = false
    n = engine.grid_fov_compute(opaque, w, h, 2, 3, 0, vis)
    lit := 0
    for y in 0 ..< h { for x in 0 ..< w { if (x != 0 && x != w - 1) || (y != 0 && y != h - 1) { if vis[y * w + x] { lit += 1 } } } }
    testing.expectf(t, lit == w * h - 4, "lit %d of %d (corners excluded)", lit, w * h - 4)
    // radius limit
    n = engine.grid_fov_compute(opaque, w, h, 2, 3, 2, vis)
    testing.expect(t, vis[3 * w + 4] && !vis[3 * w + 5] && !vis[3 * w + 9])
}

@(test)
test_grid_fov_symmetric :: proc(t: ^testing.T) {
    W, H :: 24, 18
    opaque := make([]bool, W * H)
    defer delete(opaque)
    rng := engine.rng_make(0x5eed)
    for &o in opaque { o = engine.rng_chance(&rng, 0.22) }
    vis_a := make([]bool, W * H)
    defer delete(vis_a)
    vis_b := make([]bool, W * H)
    defer delete(vis_b)
    floors := make([dynamic]int, context.temp_allocator)
    for o, i in opaque { if !o { append(&floors, i) } }
    pairs, asym, seen := 0, 0, 0
    for a in floors {
        engine.grid_fov_compute(opaque, W, H, a % W, a / W, 0, vis_a)
        for b in floors {
            if b <= a { continue }
            engine.grid_fov_compute(opaque, W, H, b % W, b / W, 0, vis_b)
            pairs += 1
            if vis_a[b] { seen += 1 }
            if vis_a[b] != vis_b[a] { asym += 1 }
            if pairs > 20000 { break }
        }
        if pairs > 20000 { break }
    }
    testing.expectf(t, asym == 0, "%d asymmetric pairs of %d", asym, pairs)
    testing.expectf(t, seen > pairs / 20, "only %d of %d pairs see each other: map too closed", seen, pairs)
}

@(test)
test_turn_scheduler :: proc(t: ^testing.T) {
    s: engine.Turn_Scheduler
    defer engine.turn_destroy(&s)
    engine.turn_add(&s, 1, 100) // the player
    engine.turn_add(&s, 2, 200) // a fast bat
    engine.turn_add(&s, 3, 50)  // a slow zombie
    engine.turn_add(&s, 4, 0)   // a statue never acts
    counts: [5]int
    order := make([dynamic]u32, context.temp_allocator)
    for _ in 0 ..< 700 {
        id, ok := engine.turn_next(&s)
        testing.expect(t, ok)
        counts[id] += 1
        if len(order) < 7 { append(&order, id) }
        engine.turn_spend(&s, id)
    }
    // 100 ticks of time: 200 + 100 + 50 actions
    testing.expectf(t, counts[2] == 2 * counts[1] && counts[1] == 2 * counts[3] && counts[4] == 0, "counts %v", counts)
    // first tick: the bat (most energy), then the player wins the 100/100 tie by
    // insertion order, then the bat again; the zombie waits two ticks
    testing.expectf(t, order[0] == 2 && order[1] == 1 && order[2] == 2 && order[3] != 3, "order %v", order[:])
    testing.expect(t, engine.turn_remove(&s, 2))
    testing.expect(t, !engine.turn_remove(&s, 2))
    // determinism: a second scheduler with the same actors yields the same sequence
    a, b: engine.Turn_Scheduler
    defer engine.turn_destroy(&a)
    defer engine.turn_destroy(&b)
    for sch in ([]^engine.Turn_Scheduler{&a, &b}) { engine.turn_add(sch, 7, 130); engine.turn_add(sch, 8, 70); engine.turn_add(sch, 9, 100) }
    for _ in 0 ..< 300 {
        x, _ := engine.turn_next(&a); y, _ := engine.turn_next(&b)
        testing.expect_value(t, x, y)
        engine.turn_spend(&a, x); engine.turn_spend(&b, y)
    }
    // nobody able to act
    z: engine.Turn_Scheduler
    defer engine.turn_destroy(&z)
    engine.turn_add(&z, 1, 0)
    _, zok := engine.turn_next(&z)
    testing.expect(t, !zok)
}

@(test)
test_fog_of_war :: proc(t: ^testing.T) {
    rows := []string{
        "....................",
        "....................",
        "..........#.........",
        "..........#.........",
        "..........#.........",
        "....................",
    }
    opaque, w, h := parse_map(rows)
    defer delete(opaque)
    fog: engine.Fog_Map
    engine.fog_init(&fog, w, h)
    defer engine.fog_destroy(&fog)
    testing.expect_value(t, engine.fog_at(&fog, 0, 0), engine.Fog_State.Unexplored)
    // a scout at the west edge, sight 6
    engine.fog_begin(&fog)
    engine.fog_reveal(&fog, opaque, 2, 3, 6)
    testing.expect_value(t, engine.fog_at(&fog, 5, 3), engine.Fog_State.Visible)
    testing.expect_value(t, engine.fog_at(&fog, 12, 3), engine.Fog_State.Unexplored) // out of range
    // it walks east past the wall: the west side becomes Explored, the far side Visible,
    // and the shadow of the wall back toward the start stays as it was
    engine.fog_begin(&fog)
    engine.fog_reveal(&fog, opaque, 13, 3, 6)
    testing.expect_value(t, engine.fog_at(&fog, 5, 3), engine.Fog_State.Explored)
    testing.expect_value(t, engine.fog_at(&fog, 16, 3), engine.Fog_State.Visible)
    testing.expect_value(t, engine.fog_at(&fog, 8, 3), engine.Fog_State.Explored) // behind the wall from 13
    // two units union their sight
    engine.fog_begin(&fog)
    engine.fog_reveal(&fog, opaque, 2, 3, 3)
    engine.fog_reveal(&fog, opaque, 17, 3, 3)
    testing.expect(t, engine.fog_at(&fog, 2, 1) == .Visible && engine.fog_at(&fog, 17, 1) == .Visible)
    testing.expect_value(t, engine.fog_at(&fog, 10, 0), engine.Fog_State.Explored)
    testing.expect_value(t, engine.fog_at(&fog, -1, 0), engine.Fog_State.Unexplored)
}
