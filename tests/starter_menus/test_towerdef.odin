package voidengine_test

// The tower defense starter (examples/towerdef): the road runs from the west
// edge to the keep, build / upgrade / sell prices, a bolt shoots the raider
// furthest along (found through the grid), a cannon shell hits a crowd, frost
// halves speed, a leak costs lives and ends the valley at zero, calling a
// wave early pays, and a pilot's valley is identical on a rerun.

import "core:testing"
import td "../../examples/towerdef"

@(private = "file")
grass_near :: proc(w: ^td.World, d: f32) -> [2]int {
    p := td.road_point(w, d)
    c := [2]int{int(p.x), int(p.y)}
    for r in 1 ..= 3 {
        for dy in -r ..= r {
            for dx in -r ..= r {
                q := c + {dx, dy}
                if td.buildable(w, q) { return q }
            }
        }
    }
    return {-1, -1}
}

@(test)
test_towerdef_road_and_prices :: proc(t: ^testing.T) {
    w: td.World
    td.world_init(&w, 5)
    defer td.world_destroy(&w)
    testing.expect(t, w.road[0].x < 0, "the road starts off the west edge")
    last := w.road[len(w.road) - 1]
    testing.expect_value(t, td.tile(&w, {int(last.x), int(last.y)}), td.Tile.Keep)
    for i in 1 ..< len(w.road) - 1 {
        q := w.road[i]
        testing.expect_value(t, td.tile(&w, {int(q.x), int(q.y)}), td.Tile.Road)
    }
    // build, upgrade, sell
    w.cursor = grass_near(&w, 8)
    gold := w.gold
    testing.expect(t, td.build(&w))
    testing.expect_value(t, w.gold, gold - td.TOWERS[.Bolt].cost)
    up := td.upgrade_cost(w.towers[0])
    testing.expect(t, td.build(&w), "upgrade")
    testing.expect_value(t, w.towers[0].level, 2)
    testing.expect_value(t, w.gold, gold - td.TOWERS[.Bolt].cost - up)
    back := td.sell_value(w.towers[0])
    testing.expect_value(t, back, (td.TOWERS[.Bolt].cost + up) * 3 / 5)
    testing.expect(t, td.sell(&w))
    testing.expect_value(t, len(w.towers), 0)
    // no building on the road, nor without gold
    q := w.road[3]
    w.cursor = {int(q.x), int(q.y)}
    testing.expect(t, !td.build(&w))
    w.cursor = grass_near(&w, 8)
    w.gold = 10
    testing.expect(t, !td.build(&w))
    testing.expect(t, td.world_check(&w) == "")
}

@(test)
test_towerdef_targets :: proc(t: ^testing.T) {
    w: td.World
    td.world_init(&w, 9)
    defer td.world_destroy(&w)
    w.gap_t = 1000 // no waves
    w.cursor = grass_near(&w, 10)
    testing.expect(t, td.build(&w))
    // three raiders in range, one further along: the bolt hits it
    ids := [3]f32{9.6, 10.4, 10.0}
    for d, i in ids { append(&w.raiders, td.Raider{kind = .Brute, hp = 500, maxhp = 500, d = d, id = u32(i + 1)}); w.spawned += 1 }
    td.world_tick(&w)
    testing.expect(t, w.raiders[1].hp < 500 && w.raiders[0].hp == 500 && w.raiders[2].hp == 500, "the leader takes the bolt")
    // a cannon shell hits all three (they stand within its splash)
    w.towers[0].kind = .Cannon
    w.towers[0].cool = 0
    for &r in w.raiders { r.hp = 500 }
    td.world_tick(&w)
    hit := 0
    for r in w.raiders { if r.hp < 500 { hit += 1 } }
    testing.expect_value(t, hit, 3)
    // frost: half speed while chilled
    w.towers[0].kind = .Frost
    w.towers[0].cool = 0
    d0 := w.raiders[0].d
    td.world_tick(&w)
    chilled := w.raiders[0].chill > 0 || w.raiders[1].chill > 0 || w.raiders[2].chill > 0
    testing.expect(t, chilled)
    testing.expect(t, w.raiders[0].d - d0 <= td.RAIDERS[.Brute].speed * td.DT + 1e-4)
}

@(test)
test_towerdef_leak_and_end :: proc(t: ^testing.T) {
    w: td.World
    td.world_init(&w, 2)
    defer td.world_destroy(&w)
    w.gap_t = 1000
    // calling the wave early pays for the time left
    gold := w.gold
    testing.expect(t, td.call_wave(&w))
    testing.expect_value(t, w.gold, gold + 1000 * td.EARLY_BONUS)
    testing.expect(t, !td.call_wave(&w), "not while a wave runs")
    clear(&w.queue)
    clear(&w.raiders)
    w.spawned = 0
    w.lives = 3
    append(&w.raiders, td.Raider{kind = .Brute, hp = 50, maxhp = 50, d = w.road_len - 0.41, id = 99})
    w.spawned = 1
    td.world_tick(&w)
    testing.expect_value(t, w.lives, 1)
    testing.expect_value(t, w.leaked, 1)
    append(&w.raiders, td.Raider{kind = .Grunt, hp = 50, maxhp = 50, d = w.road_len - 0.41, id = 100})
    w.spawned += 1
    td.world_tick(&w)
    testing.expect(t, w.over && !w.won, "no lives: the valley is lost")
    testing.expect(t, td.world_check(&w) == "")
}

@(test)
test_towerdef_pilot_rerun :: proc(t: ^testing.T) {
    hashes: [2]u64
    for k in 0 ..< 2 {
        w: td.World
        td.world_init(&w, 17)
        defer td.world_destroy(&w)
        _, why := td.autoplay(&w, true)
        testing.expect(t, why == "", why)
        testing.expect(t, w.won, "the good pilot holds the keep")
        hashes[k] = td.world_hash(&w)
    }
    testing.expect_value(t, hashes[0], hashes[1])
}
