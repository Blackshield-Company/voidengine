package voidengine_test

import "core:testing"
import engine "../src/core"

@(test)
test_grid_dungeon :: proc(t: ^testing.T) {
    for seed in ([]u64{1, 2, 3, 77, 0xdeadbeef}) {
        d := engine.dungeon_generate(64, 40, seed)
        defer engine.dungeon_destroy(&d)
        testing.expectf(t, len(d.rooms) >= 6, "seed %v: %d rooms", seed, len(d.rooms))
        floor := 0
        for w in d.wall { if !w { floor += 1 } }
        // every floor tile is reachable from the first room (connected)
        c := engine.dungeon_room_center(d.rooms[0])
        testing.expectf(t, engine.dungeon_reachable(&d, c.x, c.y) == floor, "seed %v: disconnected", seed)
        // the border is solid
        for x in 0 ..< d.w { testing.expect(t, d.wall[x] && d.wall[(d.h - 1) * d.w + x]) }
        for y in 0 ..< d.h { testing.expect(t, d.wall[y * d.w] && d.wall[y * d.w + d.w - 1]) }
        // deterministic
        e := engine.dungeon_generate(64, 40, seed)
        defer engine.dungeon_destroy(&e)
        same := len(e.rooms) == len(d.rooms)
        for wv, i in d.wall { if e.wall[i] != wv { same = false } }
        testing.expect(t, same)
    }
}
