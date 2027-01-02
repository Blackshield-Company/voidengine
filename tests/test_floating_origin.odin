package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
Shift_Log :: struct { total: [3]f32, calls: int }

// Walk 100 km east in 1 m steps: local positions stay small, f32 precision
// holds at the millimetre, world positions are exact in f64, hooks see every
// shift, and the shifts are snapped.
@(test)
test_floating_origin_long_walk :: proc(t: ^testing.T) {
    o := engine.World_Origin{threshold = 1024, snap = 64}
    defer engine.world_origin_destroy(&o)
    log: Shift_Log
    engine.world_origin_add_hook(&o, proc(shift: [3]f32, user: rawptr) {
        l := (^Shift_Log)(user)
        l.total += shift
        l.calls += 1
    }, &log)
    player := [3]f32{0, 10, 0}
    marker := [][3]f32{{5, 0, 0}} // a prop the caller owns, 5 m east of the start
    for step in 1 ..= 100_000 {
        player.x += 1
        if shift, ok := engine.world_origin_update(&o, player); ok {
            player -= shift
            engine.world_origin_shift_points(marker, shift)
            testing.expect(t, i64(shift.x) % 64 == 0 && shift.y == 0 && shift.z == 0)
        }
        testing.expect(t, abs(player.x) <= 1025)
        _ = step
    }
    w := engine.local_to_world(&o, player)
    testing.expectf(t, w.x == 100_000 && w.y == 10, "world %v", w)
    testing.expect(t, log.calls == o.rebases && o.rebases > 90)
    testing.expect(t, f64(log.total.x) == o.offset.x)
    // the prop's world position survived every rebase exactly
    testing.expect(t, engine.local_to_world(&o, marker[0]).x == 5)
    // sub-millimetre local precision near the player, 100 km out
    near := engine.world_to_local(&o, {100_000.0004, 10, 0})
    testing.expect(t, abs(f64(near.x) - (100_000.0004 - o.offset.x)) < 1e-4)
    // no rebase inside the threshold
    _, again := engine.world_origin_update(&o, {10, 0, 0})
    testing.expect(t, !again)
}
