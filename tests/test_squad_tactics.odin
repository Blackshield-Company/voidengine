package voidengine_test

import "core:testing"
import engine "../src/core"

// Squad tactics with cover: cover faces the shooter, flanks are seen, hit
// chance falls with cover and range and rises with height, AP pays for moves
// and dashes, shooting ends the turn, overwatch fires once at a unit stepping
// into view, a blocked line (fire_check) lands in the cover, and an AI battle
// is deterministic, ends with a winner and survives a save / load.
@(test)
test_squad_tactics_cover_hit_ap_overwatch :: proc(t: ^testing.T) {
    m := engine.squad_map_make(10, 10)
    defer engine.squad_map_destroy(&m)
    // a half wall east of (4,4), a full wall north of it (y-1)
    engine.squad_map_set_obstacle(&m, {5, 4}, .Half, 30)
    engine.squad_map_set_obstacle(&m, {4, 3}, .Full)
    testing.expect_value(t, m.grid.cost[4 * 10 + 5], u8(0))
    testing.expect(t, m.grid.opaque[3 * 10 + 4])
    testing.expect(t, !m.grid.opaque[4 * 10 + 5])
    c, fl := engine.squad_cover(&m, {4, 4}, {9, 4}) // shooter due east: half wall
    testing.expect_value(t, c, engine.Squad_Cover.Half)
    testing.expect(t, !fl)
    c, fl = engine.squad_cover(&m, {4, 4}, {8, 0}) // north-east: the full wall faces it too
    testing.expect_value(t, c, engine.Squad_Cover.Full)
    c, fl = engine.squad_cover(&m, {4, 4}, {0, 8}) // south-west: flanked
    testing.expect_value(t, c, engine.Squad_Cover.None)
    testing.expect(t, fl)
    c, fl = engine.squad_cover(&m, {1, 8}, {0, 0}) // open ground: no cover, not "flanked"
    testing.expect(t, c == .None && !fl)

    r := engine.SQUAD_HIT_DEFAULTS
    open := engine.squad_hit_chance(&m, r, 70, 0, {0, 8}, {4, 4})
    half := engine.squad_hit_chance(&m, r, 70, 0, {9, 4}, {4, 4})
    testing.expect_value(t, half.cover_mod, -r.half_cover)
    testing.expect(t, open.flanked && open.crit > half.crit)
    m.height[4 * 10 + 9] = 1 // the same shot from a rooftop
    high := engine.squad_hit_chance(&m, r, 70, 0, {9, 4}, {4, 4})
    testing.expect_value(t, high.chance, half.chance + r.height_bonus)
    m.height[4 * 10 + 9] = 0
    near := engine.squad_hit_chance(&m, r, 70, 0, {1, 2}, {1, 3})
    far := engine.squad_hit_chance(&m, r, 70, 0, {0, 0}, {9, 9})
    testing.expect(t, near.range_mod > 0 && far.range_mod < 0 && near.chance > far.chance)
    mv := engine.squad_hit_chance(&m, r, 70, 0, {9, 4}, {4, 4}, moving = true)
    testing.expect(t, mv.cover_mod == 0 && mv.reaction_mod == -r.reaction_penalty)
    // peek: the full wall at (4,3) blocks (4,4) -> (4,0); leaning out to (3,4) clears it
    origin, ok := engine.squad_line_of_fire(&m, {4, 4}, {4, 0}, 14)
    testing.expect(t, ok && origin != [2]int{4, 4})

    testing.expect_value(t, engine.squad_move_ap(0, 5), 0)
    testing.expect_value(t, engine.squad_move_ap(5, 5), 1)
    testing.expect_value(t, engine.squad_move_ap(6, 5), 2)
    testing.expect_value(t, engine.squad_move_ap(11, 5), -1)

    // battle: overwatch catches a runner
    {
        b: engine.Squad_Battle
        engine.squad_battle_init(&b, 12, 8, 7)
        defer engine.squad_battle_destroy(&b)
        b.rules.reaction_penalty = 0
        runner := engine.squad_add_unit(&b, {name = "runner", team = 0, tile = {0, 0}, hp = 50, aim = 70, mobility = 6, damage = {3, 3}})
        watcher := engine.squad_add_unit(&b, {name = "watcher", team = 1, tile = {10, 6}, hp = 10, aim = 100, mobility = 6, damage = {4, 4}})
        for x in 0 ..< 12 { engine.squad_map_set_obstacle(&b.m, {x, 3}, .Full) } // a wall row...
        engine.squad_map_set_obstacle(&b.m, {2, 3}, .None) // ...with a gap
        engine.squad_battle_start(&b, 2)
        testing.expect(t, !engine.squad_can_shoot(&b, runner, watcher)) // behind the wall
        // team 1 must not act in team 0's phase
        testing.expect(t, !engine.squad_action_overwatch(&b, watcher))
        engine.squad_end_phase(&b)
        testing.expect(t, engine.squad_action_overwatch(&b, watcher))
        testing.expect_value(t, b.units[watcher].ap, 0)
        engine.squad_end_phase(&b)
        testing.expect_value(t, b.units[runner].ap, engine.SQUAD_AP)
        testing.expect(t, !engine.squad_action_move(&b, runner, {11, 7})) // too far for 2 AP
        testing.expect(t, engine.squad_action_move(&b, runner, {2, 5})) // through the gap, into view
        testing.expect_value(t, b.reactions, 1)
        testing.expect(t, !b.units[watcher].overwatch) // one shot only
        testing.expect_value(t, b.units[runner].hp, 46)
        testing.expect_value(t, b.units[runner].tile, [2]int{2, 5})
        testing.expect_value(t, b.units[runner].ap, 0) // 7 tiles = a dash
        testing.expect_value(t, b.m.grid.occupant[5 * 12 + 2], runner)
    }
    // shooting ends the turn; a blocked line lands in the cover and breaks it
    {
        b: engine.Squad_Battle
        engine.squad_battle_init(&b, 8, 3, 1)
        defer engine.squad_battle_destroy(&b)
        b.rules.min_chance, b.rules.max_chance = 100, 100
        a := engine.squad_add_unit(&b, {team = 0, tile = {0, 1}, hp = 10, aim = 100, mobility = 4, damage = {10, 10}})
        d := engine.squad_add_unit(&b, {team = 1, tile = {6, 1}, hp = 10, aim = 50, mobility = 4, damage = {1, 1}})
        engine.squad_map_set_obstacle(&b.m, {5, 1}, .Half, 8)
        engine.squad_battle_start(&b, 2)
        Fake :: struct { calls: int }
        fake: Fake
        b.fire_user = &fake
        b.fire_check = proc(user: rawptr, b: ^engine.Squad_Battle, origin, to: [2]int) -> ([2]int, bool) {
            f := cast(^Fake)user
            f.calls += 1
            return {5, 1}, f.calls < 2 // the sight check passes, the shot itself meets the cover
        }
        testing.expect(t, engine.squad_action_shoot(&b, a, d))
        testing.expect_value(t, b.units[a].ap, 0)
        testing.expect(t, !engine.squad_action_shoot(&b, a, d))
        testing.expect_value(t, fake.calls, 2)
        testing.expect_value(t, b.units[d].hp, 10)
        testing.expect_value(t, b.cover_hits, 1)
        testing.expect_value(t, engine.squad_obstacle_at(&b.m, {5, 1}), engine.Squad_Cover.None) // 10 dmg > 8 hp
        testing.expect_value(t, b.m.grid.cost[1 * 8 + 5], u8(1))
    }
    // AI vs AI: deterministic, a winner, save / load replays
    run :: proc(seed: u64, save_at: int, saved: ^[dynamic]u8, load: bool) -> (hash: u64, winner, rounds: int) {
        b: engine.Squad_Battle
        engine.squad_battle_init(&b, 14, 10, seed)
        defer engine.squad_battle_destroy(&b)
        for p in ([][2]int{{4, 2}, {4, 6}, {9, 3}, {9, 7}}) { engine.squad_map_set_obstacle(&b.m, p, .Half, 20) }
        for p in ([][2]int{{6, 4}, {7, 5}}) { engine.squad_map_set_obstacle(&b.m, p, .Full) }
        b.m.height[5 * 14 + 2] = 1
        for i in 0 ..< 3 {
            engine.squad_add_unit(&b, {team = 0, tile = {1, 2 + i * 3}, hp = 9, aim = 70, defense = 0, mobility = 5, damage = {3, 5}})
            engine.squad_add_unit(&b, {team = 1, tile = {12, 2 + i * 3}, hp = 9, aim = 65, defense = 5, mobility = 5, damage = {3, 5}})
        }
        engine.squad_battle_start(&b, 2)
        for phase := 0; phase < 200 && engine.squad_winner(&b) < 0; phase += 1 {
            if phase == save_at {
                if load {
                    engine.squad_battle_load(&b, saved[:])
                } else {
                    w: engine.Ser_Writer
                    engine.squad_battle_write(&b, &w)
                    append(saved, ..w.buf[:])
                    engine.ser_writer_destroy(&w)
                }
            }
            engine.squad_ai_phase(&b)
        }
        // nobody stands on cover or on another unit
        for u, i in b.units {
            if !u.alive { continue }
            assert(engine.squad_obstacle_at(&b.m, u.tile) == .None)
            assert(b.m.grid.occupant[engine.tactics_index(&b.m.grid, u.tile)] == i)
        }
        return engine.squad_battle_hash(&b), engine.squad_winner(&b), b.turn.round
    }
    saved: [dynamic]u8
    defer delete(saved)
    h1, w1, rounds := run(3, 6, &saved, false)
    h2, w2, _ := run(3, -1, &saved, false)
    h3, _, _ := run(3, 6, &saved, true) // loading the same state at the same point changes nothing
    testing.expect(t, w1 >= 0 && rounds < 100)
    testing.expect_value(t, h1, h2)
    testing.expect_value(t, w1, w2)
    testing.expect_value(t, h3, h1)
}

// Destructible cover: a blast hits every unit in its radius whatever the
// cover, blows the cover there away (indestructible objects stay), uses the
// thrower's blast and AP, and needs range and a line; a fire_check that says
// "blocked" hides the target from shots and overwatch alike.
@(test)
test_squad_tactics_blast_destroys_cover :: proc(t: ^testing.T) {
    b: engine.Squad_Battle
    engine.squad_battle_init(&b, 14, 6, 2)
    defer engine.squad_battle_destroy(&b)
    b.rules.blast_damage = {4, 4}
    thrower := engine.squad_add_unit(&b, {team = 0, tile = {1, 2}, hp = 10, aim = 70, mobility = 4, damage = {3, 3}, blasts = 1})
    a := engine.squad_add_unit(&b, {team = 1, tile = {7, 2}, hp = 10, aim = 50, mobility = 4, damage = {1, 1}})
    c := engine.squad_add_unit(&b, {team = 1, tile = {7, 3}, hp = 3, aim = 50, mobility = 4, damage = {1, 1}})
    far := engine.squad_add_unit(&b, {team = 1, tile = {12, 2}, hp = 10, aim = 50, mobility = 4, damage = {1, 1}})
    engine.squad_map_set_obstacle(&b.m, {6, 2}, .Half, 20) // cover in front of a
    engine.squad_map_set_obstacle(&b.m, {6, 3}, .Full)     // stone: does not break
    engine.squad_battle_start(&b, 2)
    cv, _ := engine.squad_cover(&b.m, {7, 2}, {1, 2})
    testing.expect_value(t, cv, engine.Squad_Cover.Half)
    testing.expect(t, !engine.squad_can_blast(&b, thrower, {12, 2})) // out of range (11 > 9)
    testing.expect(t, engine.squad_action_blast(&b, thrower, {7, 2}))
    testing.expect_value(t, b.units[a].hp, 6)          // cover did not help
    testing.expect(t, !b.units[c].alive)               // 3 hp, 4 damage
    testing.expect_value(t, b.units[far].hp, 10)
    testing.expect_value(t, engine.squad_obstacle_at(&b.m, {6, 2}), engine.Squad_Cover.None) // blown away
    testing.expect_value(t, engine.squad_obstacle_at(&b.m, {6, 3}), engine.Squad_Cover.Full) // stone stays
    cv, _ = engine.squad_cover(&b.m, {7, 2}, {1, 2})
    testing.expect_value(t, cv, engine.Squad_Cover.None)
    testing.expect(t, b.units[thrower].blasts == 0 && b.units[thrower].ap == 0)
    testing.expect_value(t, b.blasts, 1)
    // a geometry check that blocks everything hides every target
    b.fire_check = proc(user: rawptr, b: ^engine.Squad_Battle, origin, to: [2]int) -> ([2]int, bool) { return to, false }
    engine.squad_end_phase(&b); engine.squad_end_phase(&b)
    testing.expect(t, !engine.squad_visible(&b, {1, 2}, {7, 2}))
    testing.expect(t, !engine.squad_can_shoot(&b, thrower, a))
}
