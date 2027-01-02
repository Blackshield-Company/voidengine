package voidengine_test

// The colony starter (examples/colony): the valley has a camp with trees,
// rock and berries in reach, orders go only where they fit, a chopped tree
// becomes wood in the store, a heater warms and burns wood only while
// someone is by it, the winter kills a camp with no heater, and a pilot's
// colony is identical on a rerun.

import "core:testing"
import col "../../examples/colony"

@(test)
test_colony_valley_and_orders :: proc(t: ^testing.T) {
    w: col.World
    col.world_init(&w, 4)
    defer col.world_destroy(&w)
    testing.expect_value(t, col.tile(&w, w.camp), col.Tile.Camp)
    testing.expect_value(t, len(w.settlers), col.SETTLERS)
    _, ok_tree := col.nearest_tile(&w, .Tree, .Chop)
    _, ok_rock := col.nearest_tile(&w, .Rock, .Mine)
    testing.expect(t, ok_tree && ok_rock, "trees and rock in reach of the camp")
    // a chop order goes on a tree, not on open ground
    tree, _ := col.nearest_tile(&w, .Tree, .Chop)
    w.cursor, w.tool = tree, .Chop
    testing.expect(t, col.designate(&w))
    testing.expect(t, !col.designate(&w), "the same order twice")
    w.cursor = w.camp + {1, 0}
    testing.expect(t, !col.designate(&w), "chop on open ground")
    w.tool = .Bed
    testing.expect(t, col.designate(&w))
    w.cursor = w.camp
    testing.expect(t, !col.designate(&w), "nothing on the camp fire")
    testing.expect(t, col.world_check(&w) == "")
}

@(test)
test_colony_chop_to_store :: proc(t: ^testing.T) {
    w: col.World
    col.world_init(&w, 6)
    defer col.world_destroy(&w)
    tree, ok := col.nearest_tile(&w, .Tree, .Chop)
    testing.expect(t, ok)
    w.cursor, w.tool = tree, .Chop
    col.designate(&w)
    wood := w.wood
    for _ in 0 ..< 60 * 60 {
        col.world_tick(&w)
        if col.tile(&w, tree) == .Ground && w.wood > wood { break }
    }
    testing.expect_value(t, col.tile(&w, tree), col.Tile.Ground)
    testing.expect(t, w.wood >= wood + 5, "the wood reached the store")
    testing.expect(t, col.world_check(&w) == "")
}

@(test)
test_colony_heater :: proc(t: ^testing.T) {
    w: col.World
    col.world_init(&w, 8)
    defer col.world_destroy(&w)
    h := w.camp + {2, 0}
    w.tiles[col.idx(h)] = .Heater
    // summer noon: not cold, nothing burns
    wood := w.wood
    col.world_tick(&w)
    testing.expect_value(t, w.wood, wood)
    // winter: it burns while settlers stand by it, and warms them
    ve_clock := &w.env.clock
    ve_clock.day = 3 * col.DAYS_PER_SEASON
    w.day = ve_clock.day
    for &s in w.settlers { s.warmth = 50 }
    col.world_tick(&w)
    testing.expect(t, col.cold(&w) > 0)
    testing.expect_value(t, w.wood, wood - 1)
    testing.expect(t, col.heat_at(&w, w.settlers[0].pos) || col.heat_at(&w, w.settlers[1].pos))
    // nobody near: it keeps its wood
    for &s in w.settlers { s.pos = {0.5, 0.5}; s.alive = false }
    w.fuel[col.idx(h)] = 0
    wood = w.wood
    col.world_tick(&w)
    testing.expect_value(t, w.wood, wood)
}

@(test)
test_colony_pilots :: proc(t: ^testing.T) {
    hashes: [2]u64
    for k in 0 ..< 2 {
        w: col.World
        col.world_init(&w, 21)
        defer col.world_destroy(&w)
        _, why := col.autoplay(&w, true)
        testing.expect(t, why == "", why)
        testing.expect(t, w.won, "the good pilot reaches spring")
        hashes[k] = col.world_hash(&w)
    }
    testing.expect_value(t, hashes[0], hashes[1])
    bad: col.World
    col.world_init(&bad, 21)
    defer col.world_destroy(&bad)
    col.autoplay(&bad, false)
    testing.expect(t, bad.over && !bad.won, "no heaters: the winter takes the camp")
    testing.expect(t, bad.day >= 3 * col.DAYS_PER_SEASON, "and only in winter")
}
