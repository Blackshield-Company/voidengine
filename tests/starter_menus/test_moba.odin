package voidengine_test

// The MOBA starter (examples/moba): towers in lane order with their
// protection rules, auto attacks and the abilities kit (costs, cooldowns,
// a cast time), deaths, respawns and levels, the input on the wire, and
// whole matches over loopback UDP with two headless clients against the
// listen server (the good pilot wins with an exact prediction after the
// quiet phase, the bad pilot loses).

import "core:testing"
import mb "../../examples/moba"

@(test)
test_moba_map_and_towers :: proc(t: ^testing.T) {
    w: mb.World
    mb.world_init(&w, 3)
    defer mb.world_destroy(&w)
    testing.expect_value(t, len(w.units), mb.TOWERS)
    testing.expect(t, mb.world_check(&w) == "", mb.world_check(&w))
    // team 0 top lane: inner (index 0) then outer (index 1)
    testing.expect_value(t, w.units[0].tier, u8(0))
    testing.expect(t, !mb.attackable(&w, 0), "the inner tower waits for the outer one")
    testing.expect(t, mb.attackable(&w, 1))
    nexus := mb.TOWERS - 2
    testing.expect_value(t, w.units[nexus].kind, mb.Kind.Nexus)
    testing.expect(t, !mb.attackable(&w, nexus), "the nexus waits for an inner tower")
    w.units[1].hp = 0
    testing.expect(t, mb.attackable(&w, 0))
    w.units[0].hp = 0
    testing.expect(t, mb.attackable(&w, nexus))
    // lanes run from the blue base to the red base
    for l in mb.Lane {
        testing.expect(t, mb.dist(mb.lane_point(l, 0), mb.BASE[0]) < 0.01)
        testing.expect(t, mb.dist(mb.lane_point(l, mb.lane_len(l)), mb.BASE[1]) < 0.01)
        testing.expect(t, abs(mb.lane_progress(l, mb.lane_point(l, 20)) - 20) < 0.01)
    }
}

@(test)
test_moba_combat_and_levels :: proc(t: ^testing.T) {
    w: mb.World
    mb.world_init(&w, 4)
    defer mb.world_destroy(&w)
    ins: [mb.HEROES]mb.Hero_Input
    // put a blue and a red hero face to face mid map
    a, b := &w.heroes[0], &w.heroes[2]
    a.pos, b.pos = {40, 40}, {43, 40}
    hp0 := b.hp
    ins[0].attack = true
    mb.world_step(&w, ins[:])
    testing.expect(t, b.hp < hp0, "the auto attack hits")
    ins[0].attack = false
    // Flare: mana paid, cooldown started, damage done
    mana := a.mana
    hp1 := b.hp
    ins[0].ability[0] = true
    mb.world_step(&w, ins[:])
    ins[0].ability[0] = false
    testing.expect(t, a.mana < mana - 39, "Flare costs 40 mana")
    testing.expect(t, a.cd[0] > 0.9, "and starts its cooldown")
    testing.expect(t, b.hp < hp1 - 100)
    testing.expect(t, !mb.hero_ready(a, 0))
    // Cinderfall (after the global cooldown) lands after its cast time
    for _ in 0 ..< 30 { mb.world_step(&w, ins[:]) }
    ins[0].ability[3] = true
    mb.world_step(&w, ins[:])
    ins[0].ability[3] = false
    testing.expect(t, a.casting)
    hp2 := b.hp
    for _ in 0 ..< 40 { mb.world_step(&w, ins[:]) }
    testing.expect(t, !a.casting)
    testing.expect(t, b.hp < hp2 - 200, "the fire fell on the red hero")
    // a kill: the red hero falls, the blue one gets the kill and levels
    lv := a.level
    mb.damage(&w, mb.Foe{true, 2}, 5000, 0)
    mb.world_step(&w, ins[:])
    testing.expect(t, !mb.hero_alive(b))
    testing.expect_value(t, a.kills, 1)
    testing.expect_value(t, b.deaths, 1)
    testing.expect(t, a.level > lv)
    // the respawn at the fountain, full health
    for k := 0; k < 60 * 30 && !mb.hero_alive(b); k += 1 { mb.world_step(&w, ins[:]) }
    testing.expect(t, mb.hero_alive(b))
    testing.expect(t, mb.dist(b.pos, mb.FOUNTAIN[1]) < 3)
    testing.expect(t, b.hp >= b.hpmax - 0.01)
    testing.expect(t, mb.world_check(&w) == "")
}

@(test)
test_moba_wire :: proc(t: ^testing.T) {
    in_ := mb.Hero_Input{move = {0.5, -1}, attack = true, ability = {false, true, false, true}}
    out := mb.input_decode(mb.input_encode(in_))
    testing.expect(t, abs(out.move.x - 0.5) < 1e-3 && abs(out.move.y + 1) < 1e-3)
    testing.expect(t, out.attack && !out.ability[0] && out.ability[1] && !out.ability[2] && out.ability[3])
    // the shared movement rule: speed per second, the map's edge
    p := mb.hero_move({1, 1}, {-1, 0}, 6)
    testing.expect(t, abs(p.x - (1 - 6 * mb.DT)) < 1e-5)
    testing.expect_value(t, mb.hero_move({0.6, 40}, {-1, 0}, 6).x, f32(0.5))
}

@(test)
test_moba_online_matches :: proc(t: ^testing.T) {
    good := mb.match_run(11, .Good, mb.CHECK_COND)
    testing.expect(t, good.ok, good.why)
    testing.expect_value(t, good.joined, 2)
    testing.expect_value(t, good.winner, 0)
    testing.expect(t, good.exact, "prediction == server after the quiet phase")
    testing.expect_value(t, good.rejected, 0)
    testing.expect_value(t, good.unsent, 0)
    testing.expect(t, good.corrections > 0 && good.interp_delay > 0.05, "corrections happen, interpolation runs behind")
    bad := mb.match_run(11, .Idle, mb.CHECK_COND, quiet_at = 0)
    testing.expect(t, bad.ok, bad.why)
    testing.expect_value(t, bad.winner, 1)
}
