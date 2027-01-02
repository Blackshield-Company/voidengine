package voidengine_test

// The space trading starter (examples/starlane): the ship starts docked,
// trading moves prices and credits, the cruise drive is mass locked near a
// station, the docking computer flies the ship into a slot across floating
// origin rebases, the good pilot pays off the ship and the bad one breaks the
// hull, reruns are identical, and whole rounds play through the bindings.

import "core:testing"
import sl "../../examples/starlane"
import ve "voidengine:core"

@(test)
test_starlane_trade_and_mass_lock :: proc(t: ^testing.T) {
    s := new(sl.Sim)
    defer free(s)
    sl.sim_init(s, 2)
    defer sl.sim_destroy(s)
    testing.expect_value(t, s.docked, 0)
    m := &s.stations[0].market
    ore := ve.trade_find(m, "ore")
    ask := ve.trade_ask(m, ore)
    sl.sim_step(s, {good = 1})
    sl.sim_step(s, {buy = true})
    testing.expect_value(t, ve.inventory_count(&s.hold, "ore"), 5)
    testing.expect(t, s.credits < sl.START_CREDITS && ve.trade_ask(m, ore) >= ask)
    // ore sells for less where it is made than where it is wanted
    testing.expect(t, ve.trade_bid(m, ore) < ve.trade_bid(&s.stations[1].market, ore))
    sl.sim_step(s, {undock = true})
    testing.expect_value(t, s.docked, -1)
    sl.sim_step(s, {cruise = true})
    testing.expect(t, !s.cruise, "mass locked next to the station")
}

@(test)
test_starlane_autodock_across_rebases :: proc(t: ^testing.T) {
    s := new(sl.Sim)
    defer free(s)
    sl.sim_init(s, 3)
    defer sl.sim_destroy(s)
    sl.sim_step(s, {undock = true})
    // put the ship 6 km off Corvin Works, behind it, and hand over to the docking computer
    s.nav = 1
    at := s.stations[1].world + {-3000, 800, -5000}
    s.craft.pos = ve.fly_origin_to_local(&s.origin, at)
    s.craft.vel = {}
    for _ in 0 ..< 3 { if sh, moved := ve.fly_origin_follow(&s.origin, &s.craft); !moved { break } else { _ = sh } }
    rebases := s.origin.rebases
    sl.sim_step(s, {autodock = true})
    testing.expect(t, s.autodock, "the docking computer took over")
    for i := 0; i < 60 * 300 && s.docked < 0; i += 1 {
        sl.sim_step(s, {})
        ok, why := sl.sim_check(s)
        if !ok { testing.fail_now(t, why) }
    }
    testing.expect_value(t, s.docked, 1)
    testing.expect(t, s.origin.rebases > rebases, "the approach moved the floating origin")
    testing.expect_value(t, s.hull, sl.HULL)
}

@(test)
test_starlane_pilots_and_rerun :: proc(t: ^testing.T) {
    a := sl.play_run(1, true)
    b := sl.play_run(1, true)
    testing.expectf(t, a.outcome == .Win, "the good pilot paid off the ship (%v %s, %d credits at %v s)", a.outcome, a.why, a.credits, a.time)
    testing.expect(t, a.docks >= 4 && a.rebases > 0)
    testing.expect_value(t, a.hash, b.hash)
    bad := sl.play_run(1, false)
    testing.expect(t, bad.outcome == .Lose && bad.why == "hull breached", "the bad pilot broke the hull")
}

@(test)
test_starlane_input_check :: proc(t: ^testing.T) {
    c := sl.input_check(2)
    testing.expect(t, c.ok, c.why)
}
