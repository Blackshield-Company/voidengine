package voidengine_test

import "core:testing"
import engine "../src/core"

@(test)
test_hex_round_trips :: proc(t: ^testing.T) {
    kinds := [4]engine.Hex_Grid_Kind{engine.HEX_POINTY_ODD, engine.HEX_POINTY_EVEN, engine.HEX_FLAT_ODD, engine.HEX_FLAT_EVEN}
    for k in kinds {
        for row in -7 ..= 7 {
            for col in -7 ..= 7 {
                h := engine.hex_from_offset({col, row}, k)
                testing.expect_value(t, engine.hex_to_offset(h, k), [2]int{col, row})
            }
        }
        // offset neighbours are at distance 1 and six of them
        h := engine.hex_from_offset({3, 4}, k)
        for d in 0 ..< 6 { testing.expect_value(t, engine.hex_distance(h, engine.hex_neighbor(h, d)), 1) }
        // pixel round trip at every centre, and near the edge inside the hex
        l := engine.Hex_Layout{grid = k, size = {20, 17}, origin = {100, 60}}
        for q in -6 ..= 6 {
            for r in -6 ..= 6 {
                hh := engine.Hex{q, r}
                c := engine.hex_to_pixel(l, hh)
                testing.expect_value(t, engine.hex_from_pixel(l, c), hh)
                corners := engine.hex_corners(l, hh)
                for cr in corners {
                    inside := c + (cr - c) * 0.9
                    testing.expect_value(t, engine.hex_from_pixel(l, inside), hh)
                }
            }
        }
    }
    // rotation: six steps come back, distance kept
    h := engine.Hex{3, -1}
    testing.expect_value(t, engine.hex_rotate(h, 6), h)
    testing.expect_value(t, engine.hex_length(engine.hex_rotate(h, 1)), engine.hex_length(h))
}

@(test)
test_hex_distance_ring_line_range :: proc(t: ^testing.T) {
    a := engine.Hex{0, 0}
    testing.expect_value(t, engine.hex_distance(a, {3, -1}), 3)
    testing.expect_value(t, engine.hex_distance(a, {-2, -2}), 4)
    for r in 0 ..= 5 {
        ring := engine.hex_ring({2, 1}, r, context.temp_allocator)
        testing.expect_value(t, len(ring), r == 0 ? 1 : 6 * r)
        seen := make(map[engine.Hex]bool, context.temp_allocator)
        for h in ring {
            testing.expect_value(t, engine.hex_distance(h, {2, 1}), r)
            testing.expect(t, !seen[h])
            seen[h] = true
        }
        area := engine.hex_range({2, 1}, r, context.temp_allocator)
        testing.expect_value(t, len(area), 1 + 3 * r * (r + 1))
    }
    // lines: distance + 1 hexes, each a step from the previous, ends included
    b := engine.Hex{5, -2}
    line := engine.hex_line(a, b, context.temp_allocator)
    testing.expect_value(t, len(line), engine.hex_distance(a, b) + 1)
    testing.expect_value(t, line[0], a)
    testing.expect_value(t, line[len(line) - 1], b)
    for i in 1 ..< len(line) { testing.expect_value(t, engine.hex_distance(line[i - 1], line[i]), 1) }
}

@(test)
test_hex_astar_optimal :: proc(t: ^testing.T) {
    W, H :: 24, 18
    cost := make([]u8, W * H, context.temp_allocator)
    rng := engine.rng_make(5)
    for &c in cost {
        x := engine.rng_range_i(&rng, 0, 9)
        c = x == 0 ? 0 : (x < 3 ? 3 : 1) // walls, mud, road
    }
    g := engine.Hex_Grid{w = W, h = H, kind = engine.HEX_POINTY_ODD, cost = cost}
    for trial in 0 ..< 30 {
        s := engine.hex_from_offset({engine.rng_range_i(&rng, 0, W - 1), engine.rng_range_i(&rng, 0, H - 1)}, g.kind)
        e := engine.hex_from_offset({engine.rng_range_i(&rng, 0, W - 1), engine.rng_range_i(&rng, 0, H - 1)}, g.kind)
        cost[engine.hex_grid_index(&g, s)] = 1
        cost[engine.hex_grid_index(&g, e)] = 1
        path, total, ok := engine.hex_path(&g, s, e, allocator = context.temp_allocator)
        dist := engine.hex_reach(&g, s, allocator = context.temp_allocator)
        want := dist[engine.hex_grid_index(&g, e)]
        testing.expectf(t, ok == (want >= 0), "trial %d: A* %v, Dijkstra %d", trial, ok, want)
        if !ok { continue }
        // optimal: equal to Dijkstra; a real path of neighbours through open hexes
        testing.expectf(t, i32(total) == want, "trial %d: A* %d vs Dijkstra %d", trial, total, want)
        sum := 0
        for i in 1 ..< len(path) {
            testing.expect_value(t, engine.hex_distance(path[i - 1], path[i]), 1)
            c := cost[engine.hex_grid_index(&g, path[i])]
            testing.expect(t, c != 0)
            sum += int(c)
        }
        testing.expect_value(t, sum, total)
    }
    // A blocked start is not a valid source, just like a blocked goal.
    for &c in cost { c = 1 }
    blocked := engine.hex_from_offset({0, 0}, g.kind)
    goal := engine.hex_from_offset({2, 2}, g.kind)
    cost[engine.hex_grid_index(&g, blocked)] = engine.HEX_BLOCKED
    path, total, ok := engine.hex_path(&g, blocked, goal, allocator = context.temp_allocator)
    testing.expect(t, !ok && len(path) == 0 && total == 0)
    dist := engine.hex_reach(&g, blocked, allocator = context.temp_allocator)
    for d in dist { testing.expect_value(t, d, i32(-1)) }
}

@(test)
test_hex_fov_symmetric :: proc(t: ^testing.T) {
    W, H :: 20, 16
    cost := make([]u8, W * H, context.temp_allocator)
    opaque := make([]bool, W * H, context.temp_allocator)
    rng := engine.rng_make(9)
    for i in 0 ..< W * H { opaque[i] = engine.rng_chance(&rng, 0.18); cost[i] = 1 }
    g := engine.Hex_Grid{w = W, h = H, kind = engine.HEX_FLAT_EVEN, cost = cost, opaque = opaque}
    vis_a := make([]bool, W * H, context.temp_allocator)
    vis_b := make([]bool, W * H, context.temp_allocator)
    for _ in 0 ..< 40 {
        a := engine.hex_grid_hex(&g, engine.rng_range_i(&rng, 0, W * H - 1))
        b := engine.hex_grid_hex(&g, engine.rng_range_i(&rng, 0, W * H - 1))
        if opaque[engine.hex_grid_index(&g, a)] || opaque[engine.hex_grid_index(&g, b)] { continue }
        engine.hex_fov(&g, a, 8, vis_a)
        engine.hex_fov(&g, b, 8, vis_b)
        testing.expect_value(t, vis_a[engine.hex_grid_index(&g, b)], vis_b[engine.hex_grid_index(&g, a)])
    }
    // nothing opaque: everything in the radius is seen
    for &o in opaque { o = false }
    c := engine.hex_from_offset({10, 8}, g.kind)
    n := engine.hex_fov(&g, c, 3, vis_a)
    testing.expect_value(t, n, 1 + 3 * 3 * 4)
}

@(test)
test_tactics_on_hex :: proc(t: ^testing.T) {
    m := engine.tactics_map_make_hex(10, 8)
    defer engine.tactics_map_destroy(&m)
    team := []u8{0, 1}
    start := [2]int{4, 4}
    m.occupant[engine.tactics_index(&m, start)] = 0
    r := engine.tactics_reach(&m, start, 2, team, context.temp_allocator)
    reached := 0
    for c in r.cost { if c >= 0 { reached += 1 } }
    testing.expect_value(t, reached, 1 + 6 + 12) // a hex range of 2
    n, k := engine.tactics_neighbors(&m, start)
    testing.expect_value(t, k, 6)
    for q in n[:k] { testing.expect_value(t, engine.tactics_distance(&m, start, q), 1) }
    // square maps keep the old answers
    sq := engine.tactics_map_make(10, 8)
    defer engine.tactics_map_destroy(&sq)
    _, k4 := engine.tactics_neighbors(&sq, start)
    testing.expect_value(t, k4, 4)
    testing.expect_value(t, engine.tactics_distance(&sq, {0, 0}, {2, 3}), 5)
    // an enemy blocks the hex path; range uses hex distance with line of sight
    m.occupant[engine.tactics_index(&m, {6, 4})] = 1
    testing.expect(t, engine.tactics_in_range(&m, start, {6, 4}, 1, 2, false))
    m.opaque[engine.tactics_index(&m, {5, 4})] = true
    testing.expect(t, !engine.tactics_in_range(&m, start, {6, 4}, 1, 2, true))
}

@(test)
test_iso_pick_round_trip :: proc(t: ^testing.T) {
    for kind in engine.Iso_Kind {
        p := engine.Iso_Proj{kind = kind, tile = {64, 32}, origin = {400, 40}, level_px = 16}
        for y in 0 ..< 12 {
            for x in 0 ..< 14 {
                c := engine.iso_to_screen(p, {x, y})
                tt, ok := engine.iso_pick(p, c, 14, 12)
                testing.expect(t, ok)
                testing.expect_value(t, tt, [2]int{x, y})
                // well inside the diamond, toward each corner
                for cr in engine.iso_diamond(p, {x, y}) {
                    got := engine.iso_from_screen(p, c + (cr - c) * 0.85)
                    testing.expectf(t, got == [2]int{x, y}, "%v (%d,%d): corner pick %v", kind, x, y, got)
                }
            }
        }
        // draw order covers every tile once and never puts a nearer tile first
        order := engine.iso_draw_order(p, 14, 12, context.temp_allocator)
        testing.expect_value(t, len(order), 14 * 12)
        for i in 1 ..< len(order) {
            testing.expect(t, engine.iso_depth(p, order[i - 1]) <= engine.iso_depth(p, order[i]))
        }
    }
    // raised tiles: the raised top face picks its tile
    p := engine.Iso_Proj{kind = .Diamond, tile = {64, 32}, origin = {400, 120}, level_px = 16}
    heights := make([]i32, 8 * 8, context.temp_allocator)
    heights[3 * 8 + 4] = 2
    c := engine.iso_to_screen(p, {4, 3}, 2)
    tt, ok := engine.iso_pick_heights(p, c, 8, 8, heights)
    testing.expect(t, ok)
    testing.expect_value(t, tt, [2]int{4, 3})
    flat := engine.iso_to_screen(p, {1, 1})
    tt, ok = engine.iso_pick_heights(p, flat, 8, 8, heights)
    testing.expect_value(t, tt, [2]int{1, 1})
}
