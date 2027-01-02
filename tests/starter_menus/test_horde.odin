package voidengine_test

// The horde starter (examples/horde): the foes and the crowd stay in step
// as they spawn and die, the weapons' grid finds what a pass over every foe
// finds, a level-up offer pauses the round until a pick, the good pilot
// holds until dawn and the bad one falls, and a rerun is identical.

import "core:math/linalg"
import "core:testing"
import hd "../../examples/horde"

@(test)
test_horde_foes_and_grid :: proc(t: ^testing.T) {
    s: hd.Sim
    hd.sim_init(&s, 4)
    defer hd.sim_destroy(&s)
    pl := hd.Pilot{good = true}
    for s.time < 40 && s.outcome == .None {
        hd.sim_step(&s, hd.pilot_input(&pl, &s))
        ok, why := hd.sim_check(&s)
        if !ok { testing.fail_now(t, why) }
    }
    testing.expect(t, s.kills > 20, "the weapons felled foes")
    testing.expect_value(t, len(s.foes), len(s.crowd.agents))
    // the grid query equals a pass over every foe
    c := s.player.pos
    for r in ([?]f32{1.5, 4, 9}) {
        got := hd.foes_near(&s, c, r)
        n := 0
        for a in s.crowd.agents { if linalg.length(a.pos - c) <= r { n += 1 } }
        testing.expectf(t, len(got) == n, "radius %v: grid %d, pass %d", r, len(got), n)
    }
}

@(test)
test_horde_level_offer_pauses :: proc(t: ^testing.T) {
    s: hd.Sim
    hd.sim_init(&s, 9)
    defer hd.sim_destroy(&s)
    s.player.xp = s.player.next_xp
    hd.sim_step(&s, {})
    testing.expect(t, s.choosing, "a level-up opens an offer")
    testing.expect_value(t, s.player.level, 2)
    tm := s.time
    for _ in 0 ..< 10 { hd.sim_step(&s, {}) }
    testing.expect_value(t, s.time, tm) // the round waits for the pick
    u := s.offer[1]
    hd.sim_step(&s, {pick = 2})
    testing.expect(t, !s.choosing, "the pick closes the offer")
    testing.expect_value(t, s.player.ups[u], 1)
    testing.expect(t, s.offer[0] != s.offer[1] && s.offer[1] != s.offer[2] && s.offer[0] != s.offer[2], "three different upgrades")
}

@(test)
test_horde_pilots_and_rerun :: proc(t: ^testing.T) {
    a := hd.play_run(1, true)
    b := hd.play_run(1, true)
    testing.expectf(t, a.outcome == .Win, "the good pilot held until dawn (%v %s at %v s)", a.outcome, a.why, a.time)
    testing.expect_value(t, a.hash, b.hash)
    testing.expect(t, a.peak > 300, "hundreds of foes at once")
    bad := hd.play_run(1, false)
    testing.expect(t, bad.outcome == .Lose, "the bad pilot fell")
}

@(test)
test_horde_input_check :: proc(t: ^testing.T) {
    c := hd.input_check(2)
    testing.expect(t, c.ok, c.why)
}
