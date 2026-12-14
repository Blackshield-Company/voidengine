package voidengine_test

// The 4X starter (examples/fourx): a seeded sequence of turns played by the
// autopilot through the same input frames a player gives is identical on a
// rerun and differs on another seed; the win and loss rules (every rival
// capital taken, the player's capital lost, the score at the turn limit).

import "core:testing"
import fourx "../../examples/fourx"

@(private = "file")
fourx_play_turns :: proc(seed: u64, turns: int) -> (hash: u64, turn: int) {
    w: fourx.World
    fourx.world_init(&w, seed)
    defer fourx.world_destroy(&w)
    ps: fourx.Pilot
    defer fourx.pilot_destroy(&ps)
    for k := 0; k < 200_000 && !w.over && w.turn <= turns; k += 1 {
        fourx.sim_apply(&w, fourx.good_pilot(&w, &ps))
        free_all(context.temp_allocator)
    }
    return fourx.world_hash(&w), w.turn
}

@(test)
test_fourx_seeded_turns_deterministic :: proc(t: ^testing.T) {
    a, ta := fourx_play_turns(7, 25)
    b, tb := fourx_play_turns(7, 25)
    c, _ := fourx_play_turns(8, 25)
    testing.expect(t, ta > 25 && ta == tb, "the pilot plays past turn 25")
    testing.expect_value(t, a, b)
    testing.expect(t, a != c, "another seed plays another game")
}

@(test)
test_fourx_win_and_loss_rules :: proc(t: ^testing.T) {
    {
        // take both rival capitals: domination
        w: fourx.World
        fourx.world_init(&w, 3)
        defer fourx.world_destroy(&w)
        testing.expect_value(t, fourx.world_check(&w), "")
        for f in 1 ..< fourx.FACTIONS {
            for c, ci in w.cities {
                if c.capital_of == f && c.faction == f { fourx.capture(&w, ci, fourx.PLAYER); break }
            }
        }
        testing.expect(t, w.over && w.winner == fourx.PLAYER, "every rival capital taken wins")
        testing.expect_value(t, w.win_kind, "domination")
    }
    {
        // the player's capital falls: lost at once
        w: fourx.World
        fourx.world_init(&w, 3)
        defer fourx.world_destroy(&w)
        for c, ci in w.cities {
            if c.capital_of == fourx.PLAYER { fourx.capture(&w, ci, 1); break }
        }
        testing.expect(t, w.over && w.winner != fourx.PLAYER, "the capital falling loses")
        testing.expect(t, !w.alive[fourx.PLAYER], "the player's faction is gone")
    }
    {
        // the bad pilot (ends every turn) never wins
        w: fourx.World
        fourx.world_init(&w, 5)
        defer fourx.world_destroy(&w)
        _, why := fourx.autoplay(&w, false)
        testing.expect_value(t, why, "")
        testing.expect(t, w.over && w.winner != fourx.PLAYER, "idling loses")
    }
}
