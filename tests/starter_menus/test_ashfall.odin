package voidengine_test

// The extraction starter (examples/ashfall): opening a crate is an edit of
// its cell and fills the bag (never past its capacity), the lift needs the
// husks away, the good pilot extracts with loot across rebases and the bad
// one falls, reruns are identical, the stash banks an extraction, saves and
// loads from a temp folder and loses only a lost raid's bag, and whole raids
// play through the game's own bindings.

import "core:math/linalg"
import "core:testing"
import af "../../examples/ashfall"
import testutil "../testutil"
import ve "voidengine:core"

@(test)
test_ashfall_crates_and_the_lift :: proc(t: ^testing.T) {
    s := new(af.Sim)
    defer free(s)
    af.sim_init(s, 4)
    defer af.sim_destroy(s)
    // the nearest crate: walk the player next to it and hold interact
    h, ok := af.crate_near(s, s.kcc.pos, af.SEARCH_R)
    testing.expect(t, ok, "a crate near the drop")
    if !ok { return }
    d := s.kcc.pos - h.pos
    d.y = 0
    s.kcc.pos = h.pos + linalg.normalize(d) * 1.4 + {0, 0.5, 0}
    for _ in 0 ..< 90 { af.sim_step(s, {interact = true}) }
    testing.expect_value(t, s.crates, 1)
    testing.expect(t, af.bag_count(&s.bag) >= 1, "the crate went into the bag")
    testing.expect(t, len(s.ws.edits) > 0, "opening a crate is an edit of its cell")
    // the bag never goes past its capacity
    ve.inventory_add(&s.bag, "scrap", af.BAG_CAP - af.bag_count(&s.bag))
    if h2, ok2 := af.crate_near(s, s.kcc.pos, af.SEARCH_R); ok2 {
        s.kcc.pos = h2.pos + {1.4, 0.5, 0}
        for _ in 0 ..< 90 { af.sim_step(s, {interact = true}) }
        testing.expect_value(t, af.bag_count(&s.bag), af.BAG_CAP)
    }
    // the lift: blocked while a husk is close, then out
    pad := s.lifts[0]
    s.kcc.pos = pad + {0, 1, 0}
    s.foes[0].pos = pad + {3, 0, 0}
    s.foes[0].brain.aggro_range = 0
    for _ in 0 ..< 240 { af.sim_step(s, {interact = true}) }
    testing.expect(t, s.outcome == .None, "no lift with a husk on the pad")
    s.foes[0].hp.dead = true
    for _ in 0 ..< 240 { af.sim_step(s, {interact = true}) }
    testing.expect_value(t, s.outcome, ve.Game_Outcome.Win)
}

@(test)
test_ashfall_pilots_and_stash :: proc(t: ^testing.T) {
    a := af.play_run(1, true)
    b := af.play_run(1, true)
    testing.expectf(t, a.outcome == .Win, "the good pilot extracted (%v %s at %v s)", a.outcome, a.why, a.time)
    testing.expect(t, a.value > 0 && a.rebases > 0)
    testing.expect_value(t, a.hash, b.hash)
    bad := af.play_run(1, false)
    testing.expect(t, bad.outcome == .Lose, "the bad pilot fell")
    dir := testutil.test_tmpdir(t, "ashfall_stash")
    c := af.stash_check(2, dir)
    testing.expect(t, c.ok, c.why)
}

@(test)
test_ashfall_input_check :: proc(t: ^testing.T) {
    c := af.input_check(3)
    testing.expect(t, c.ok, c.why)
}
