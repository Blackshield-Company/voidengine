package voidengine_test

import "core:testing"
import engine "../src/core"

// Every town can be reached from the start: on its shortest route no node is
// above OVERWORLD_ROUTE_DANGER. Seed 7 with the campaign sample's map size is
// the world that used to hide its far towns behind a chain of danger-5 camps.
@(test)
test_overworld_towns_reachable :: proc(t: ^testing.T) {
    for seed in u64(1) ..= 40 {
        w: engine.Overworld
        defer { delete(w.nodes); delete(w.roads) }
        engine.overworld_generate(&w, seed, 14, 160, 160 * 0.14, 16)
        for nd, i in w.nodes {
            if i == 0 || nd.kind != .Town { continue }
            path, _, ok := engine.overworld_route(&w, 0, i, context.temp_allocator)
            testing.expectf(t, ok, "seed %d: town %d has no route", seed, i)
            worst := 0
            for p in path { worst = max(worst, w.nodes[p].danger) }
            testing.expectf(t, worst <= engine.OVERWORLD_ROUTE_DANGER, "seed %d: town %d behind danger %d", seed, i, worst)
        }
    }
}
