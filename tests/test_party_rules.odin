package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

// Party RPG rules: dice notation and ranges, d20 checks where advantage beats
// a normal roll beats disadvantage (and match the chance formula), natural
// 20 / 1 on attacks, initiative order / skipping the dead / rounds / joining,
// a navmesh path clipped to a movement budget, selection and formation, and
// the pause-and-turn switch.
@(test)
test_party_rules_dice_initiative_budget_modes :: proc(t: ^testing.T) {
    d, ok := engine.dice_parse("2d6+3")
    testing.expect(t, ok && d == engine.Dice{2, 6, 3})
    d, ok = engine.dice_parse("d20")
    testing.expect(t, ok && d == engine.Dice{1, 20, 0})
    d, ok = engine.dice_parse("1d8-1")
    testing.expect(t, ok && d == engine.Dice{1, 8, -1})
    d, ok = engine.dice_parse(" 4 ")
    testing.expect(t, ok && d == engine.Dice{0, 0, 4})
    _, ok = engine.dice_parse("2x6")
    testing.expect(t, !ok)
    _, ok = engine.dice_parse("d")
    testing.expect(t, !ok)
    r := engine.rng_make(42)
    d, _ = engine.dice_parse("3d4+1")
    seen_min, seen_max := false, false
    for _ in 0 ..< 2000 {
        v := engine.dice_roll(&r, d)
        testing.expect(t, v >= engine.dice_min(d) && v <= engine.dice_max(d))
        seen_min ||= v == 4
        seen_max ||= v == 13
    }
    testing.expect(t, seen_min && seen_max)

    // advantage > normal > disadvantage, near the formula
    N :: 6000
    wins: [3]int
    for mode, mi in ([3]engine.Roll_Mode{.Normal, .Advantage, .Disadvantage}) {
        for _ in 0 ..< N {
            c := engine.d20_check(&r, 3, 14, mode)
            if c.success { wins[mi] += 1 }
            testing.expect(t, c.total == c.kept + 3)
            if mode == .Advantage { testing.expect(t, c.kept == max(c.rolls[0], c.rolls[1])) }
            if mode == .Disadvantage { testing.expect(t, c.kept == min(c.rolls[0], c.rolls[1])) }
        }
        p := engine.d20_chance(3, 14, mode)
        testing.expectf(t, abs(f32(wins[mi]) / N - p) < 0.03, "%v: %v vs %v", mode, f32(wins[mi]) / N, p)
    }
    testing.expect(t, wins[1] > wins[0] && wins[0] > wins[2])
    testing.expect_value(t, engine.d20_chance(3, 14, .Normal), f32(0.5))
    testing.expect_value(t, engine.roll_mode_from(2, 1), engine.Roll_Mode.Normal)
    testing.expect_value(t, engine.roll_mode_from(1, 0), engine.Roll_Mode.Advantage)
    testing.expect_value(t, engine.ability_modifier(15), 2)
    testing.expect_value(t, engine.ability_modifier(9), -1)
    // naturals on attacks: a 20 hits armour 99, a 1 misses armour 0
    hit20, miss1 := false, false
    for _ in 0 ..< 400 {
        c := engine.d20_attack(&r, 0, 99)
        if c.natural_20 { testing.expect(t, c.success); hit20 = true } else { testing.expect(t, !c.success) }
        c2 := engine.d20_attack(&r, 0, 0)
        if c2.natural_1 { testing.expect(t, !c2.success); miss1 = true } else { testing.expect(t, c2.success) }
    }
    testing.expect(t, hit20 && miss1)

    // initiative
    it: engine.Initiative
    defer engine.initiative_destroy(&it)
    engine.initiative_roll(&it, &r, {10, 11, 12, 13}, {2, 0, 5, 0})
    for i in 1 ..< len(it.order) {
        a, b := it.order[i - 1], it.order[i]
        testing.expect(t, a.roll > b.roll || (a.roll == b.roll && (a.bonus > b.bonus || (a.bonus == b.bonus && a.actor < b.actor))))
    }
    alive := make([]bool, 20, context.temp_allocator)
    for i in 10 ..< 14 { alive[i] = true }
    first := engine.initiative_actor(&it)
    alive[it.order[1].actor] = false // the second in line dies before its turn
    nxt := engine.initiative_next(&it, alive)
    testing.expect_value(t, nxt, it.order[2].actor)
    engine.initiative_next(&it, alive)
    testing.expect_value(t, engine.initiative_next(&it, alive), first) // wrapped
    testing.expect_value(t, it.round, 2)
    // a latecomer with the best roll goes first next round, the current actor keeps its turn
    engine.initiative_join(&it, 14, 99, 0)
    alive[14] = true
    testing.expect_value(t, engine.initiative_actor(&it), first)
    testing.expect_value(t, it.order[0].actor, 14)

    // movement budget: clip a known path, then on a navmesh
    path := [][3]f32{{0, 0, 0}, {3, 0, 0}, {3, 0, 4}}
    clip, used := engine.nav_path_clip(path, 5)
    testing.expect(t, len(clip) == 3 && abs(used - 5) < 1e-4 && abs(clip[2].z - 2) < 1e-4)
    delete(clip)
    clip, used = engine.nav_path_clip(path, 100)
    testing.expect(t, len(clip) == 3 && abs(used - 7) < 1e-4)
    delete(clip)
    tris := make([dynamic]engine.R3D_Tri, context.temp_allocator)
    append(&tris, engine.r3d_tri_make({-10, 0, -10}, {-10, 0, 10}, {10, 0, 10}, 1), engine.r3d_tri_make({-10, 0, -10}, {10, 0, 10}, {10, 0, -10}, 1))
    m, built := engine.nav_mesh_build_tris(tris[:], {-11, -1, -11}, {11, 3, 11})
    testing.expect(t, built)
    defer engine.nav_mesh_destroy(&m)
    bp, bused, reached, found := engine.nav_mesh_path_budget(&m, {-6, 0, 0}, {6, 0, 0}, 9)
    defer delete(bp)
    testing.expect(t, found && !reached && abs(bused - 9) < 1e-3)
    testing.expect(t, abs(bp[len(bp) - 1].x - 3) < 0.05)
    bp2, _, reached2, _ := engine.nav_mesh_path_budget(&m, {-6, 0, 0}, {-2, 0, 0}, 9)
    defer delete(bp2)
    testing.expect(t, reached2)

    // party: select, add, formation behind the leader
    p: engine.Party
    defer engine.party_destroy(&p)
    append(&p.members, 3, 4, 5, 6)
    engine.party_select(&p, 2)
    testing.expect(t, engine.party_selected_count(&p) == 1 && p.leader == 2)
    engine.party_select(&p, 0, additive = true)
    testing.expect(t, engine.party_selected_count(&p) == 2 && p.leader == 0)
    engine.party_select_all(&p)
    testing.expect_value(t, engine.party_selected_count(&p), 4)
    slots := engine.party_formation({0, 0, 0}, 0, 3)
    for s in slots { testing.expect(t, s.z < 0) } // behind a leader facing +Z
    testing.expect(t, slots[0] != slots[1] && abs(slots[0].x + slots[1].x) < 1e-4)
    _ = math.PI

    // pause and turns
    e: engine.Encounter
    engine.encounter_toggle_pause(&e)
    testing.expect(t, e.mode == .Paused && !engine.encounter_realtime(&e))
    engine.encounter_toggle_pause(&e)
    engine.encounter_update(&e, false, 2)
    testing.expect(t, e.mode == .Explore && !e.changed)
    engine.encounter_update(&e, true, 2)
    testing.expect(t, e.mode == .Turns && e.changed && e.fights == 1)
    engine.encounter_toggle_pause(&e) // no pausing out of turns
    testing.expect_value(t, e.mode, engine.Encounter_Mode.Turns)
    engine.encounter_update(&e, true, 1)
    testing.expect_value(t, e.mode, engine.Encounter_Mode.Turns)
    engine.encounter_update(&e, false, 0)
    testing.expect(t, e.mode == .Explore && e.changed)
}
