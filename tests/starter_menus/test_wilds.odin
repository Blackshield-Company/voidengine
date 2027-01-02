package voidengine_test

// The open-world action starter (examples/wilds): the hero walks on the
// streamed island with the cells round it loaded, the floating origin keeps
// the beacons and raiders in place, a beacon stays dark while its raiders
// stand, the good pilot wins (riding the horse) and the bad one falls, and
// a rerun is identical.

import "core:math/linalg"
import "core:testing"
import wl "../../examples/wilds"
import ve "voidengine:core"

@(test)
test_wilds_rebase_keeps_the_world :: proc(t: ^testing.T) {
    s := new(wl.Sim)
    defer free(s)
    wl.sim_init(s, 3)
    defer wl.sim_destroy(s)
    // the beacons' world positions before and after travel
    before: [wl.BEACONS][3]f64
    for b, i in s.beacons { before[i] = ve.world_stream_world_pos(&s.ws, b.pos) }
    pl := wl.Pilot{good = true}
    for s.ws.stats.rebases < 2 && s.time < 200 && s.outcome == .None {
        wl.sim_step(s, wl.pilot_input(&pl, s))
        ok, why := wl.sim_check(s)
        if !ok { testing.fail_now(t, why) }
    }
    testing.expect(t, s.ws.stats.rebases >= 2, "the origin moved twice")
    for b, i in s.beacons {
        w := ve.world_stream_world_pos(&s.ws, b.pos)
        testing.expectf(t, linalg.length(w - before[i]) < 1e-3, "beacon %d moved: %v -> %v", i, before[i], w)
    }
    p := wl.player_pos(s)
    testing.expect(t, ve.world_stream_cell(&s.ws, ve.world_stream_key_at_local(&s.ws, p)) != nil, "the hero's cell is loaded")
}

@(test)
test_wilds_beacon_needs_a_clear_hill :: proc(t: ^testing.T) {
    s := new(wl.Sim)
    defer free(s)
    wl.sim_init(s, 5)
    defer wl.sim_destroy(s)
    b := &s.beacons[0]
    // stand at the beacon holding interact: its raiders still stand, it stays dark
    s.kcc.pos = b.pos + {1, 1, 0}
    testing.expect(t, wl.beacon_guarded(s, 0))
    for &f in s.foes { if f.beacon == 0 { f.brain.aggro_range = 0 } } // they ignore us for the test
    for _ in 0 ..< 120 { wl.sim_step(s, {interact = true}) }
    testing.expect(t, !b.lit, "a guarded beacon stays dark")
    for &f in s.foes { if f.beacon == 0 { f.hp.dead = true } }
    for _ in 0 ..< 120 { wl.sim_step(s, {interact = true}) }
    testing.expect(t, b.lit, "a cleared beacon lights")
    testing.expect_value(t, ve.quest_state(&s.quest, "beacons"), ve.Quest_State.Active)
}

@(test)
test_wilds_pilots_and_rerun :: proc(t: ^testing.T) {
    a := wl.play_run(1, true)
    b := wl.play_run(1, true)
    testing.expectf(t, a.outcome == .Win, "the good pilot lit the island (%v %s at %v s)", a.outcome, a.why, a.time)
    testing.expect_value(t, a.hash, b.hash)
    testing.expect(t, a.ridden > 50, "the horse carried the hero")
    bad := wl.play_run(1, false)
    testing.expect(t, bad.outcome == .Lose, "the bad pilot fell")
}

@(test)
test_wilds_input_check :: proc(t: ^testing.T) {
    c := wl.input_check(2)
    testing.expect(t, c.ok, c.why)
}
