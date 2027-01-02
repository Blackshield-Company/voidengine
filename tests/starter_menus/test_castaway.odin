package voidengine_test

// The survival crafting starter (examples/castaway): the stew needs the
// campfire, a gathered prop is an edit of its cell, the island saves and
// loads with its camp (also after its cells unload), the good pilot lasts
// three nights and the bad one does not, a rerun is identical, and whole
// rounds play through the game's own bindings.

import "core:testing"
import cw "../../examples/castaway"
import ve "voidengine:core"

@(test)
test_castaway_stew_needs_the_fire :: proc(t: ^testing.T) {
    s := new(cw.Sim)
    defer free(s)
    cw.sim_init(s, 2)
    defer cw.sim_destroy(s)
    ve.inventory_add(&s.inv, "berries", 3)
    cw.sim_step(s, {craft = 4})
    testing.expect_value(t, ve.inventory_count(&s.inv, "stew"), 0)
    ve.inventory_add(&s.inv, "campfire kit", 1)
    cw.sim_step(s, {build = true})
    testing.expect(t, .Fire in s.built, "the campfire stands")
    cw.sim_step(s, {craft = 4})
    testing.expect_value(t, ve.inventory_count(&s.inv, "stew"), 1)
    testing.expect_value(t, ve.inventory_count(&s.inv, "berries"), 0)
}

@(test)
test_castaway_gathering_is_an_edit :: proc(t: ^testing.T) {
    s := new(cw.Sim)
    defer free(s)
    cw.sim_init(s, 4)
    defer cw.sim_destroy(s)
    pl := cw.Pilot{good = true}
    for i := 0; i < 60 * 120 && s.gathered[0] + s.gathered[1] + s.gathered[2] + s.gathered[3] == 0; i += 1 {
        cw.sim_step(s, cw.pilot_input(&pl, s))
    }
    testing.expect(t, len(s.ws.edits) > 0, "taking a prop is an edit of its cell")
    testing.expect(t, len(s.inv.stacks) > 0, "something went into the bag")
}

@(test)
test_castaway_island_save_and_pilots :: proc(t: ^testing.T) {
    c := cw.island_check(3)
    testing.expect(t, c.ok, c.why)
    a := cw.play_run(1, true)
    b := cw.play_run(1, true)
    testing.expectf(t, a.outcome == .Win, "the good pilot was rescued (%v %s at %v s)", a.outcome, a.why, a.time)
    testing.expect_value(t, a.nights, cw.NIGHTS_TO_WIN)
    testing.expect_value(t, a.hash, b.hash)
    bad := cw.play_run(1, false)
    testing.expect(t, bad.outcome == .Lose, "the bad pilot was lost")
}

@(test)
test_castaway_input_check :: proc(t: ^testing.T) {
    c := cw.input_check(2)
    testing.expect(t, c.ok, c.why)
}
