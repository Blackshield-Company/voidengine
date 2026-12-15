package coop

// Co-op starter (genre Phase 7, online): Lantern Watch. Three players, one
// team, hold the lantern in the middle of a walled yard against ten waves
// of crawlers, brutes and acid spitters that come through the gates, one
// gate a player. Shots aim themselves at the nearest creature in reach; a
// dash gets you out of trouble. A player at 0 health goes down and bleeds
// out in 20 s unless a teammate stands by them for 2 s; the fallen are back
// at the next wave. Lose the lantern or the whole team at once and it is
// over; clear the tenth wave to win. The match is always online and
// server-authoritative: a listen server and three clients in this process
// over sealed UDP on 127.0.0.1 (engine net_session.odin): you and two bot
// clients, or with --couch you and a second local player (keypad) and one
// bot. Your movement and dash are predicted and reconciled, teammates and
// creatures interpolated from 20 Hz snapshots.
// Engine systems: net_session, net_secure, net_snapshot, netcode, game_flow,
// game_menu, input_actions, post2d, ui, game_sfx.
//
//   coop                          play in a window: Title, then a match; Esc / pad Start pauses, F3 the network panel
//   coop --couch                  the same with a second local player on the keypad (8 4 5 6 move, 0 shoot, . dash)
//   coop --seed N                 headless: the good pilot wins a match (a rerun must be identical, every
//                                 invariant holds every tick, the prediction is exact after a quiet phase),
//                                 the bad pilot loses one, then the scripted input check (matches until a
//                                 win, Play again, a loss, Title)
//   coop --input-check [--seed N] the scripted input check alone
//   coop --sweep A B              both pilots over seeds A..B
//   coop --bench [--seed N]       prediction / interpolation / bandwidth at 50 / 100 / 200 ms RTT, 0 / 5 / 20 % loss
//   coop --shot out.bmp [--seed N] [--time S] [--menu title|pause|settings|controls] [--result win|lose] [--net-stats]
//                                 one frame without a window (software renderer)
//   --net-lag MS --net-loss PCT   the simulated link (one way latency, loss) for the window and shots
// Prints one COOP summary line; exit code 1 if a check failed.

import "core:fmt"
import "core:os"
import "core:strconv"
import ve "voidengine:core"

TITLE :: "Lantern Watch"

main :: proc() {
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot := ""
    at := f32(90)
    shot_menu := -1
    outcome := ve.Game_Outcome.None
    headless, only_input, bench, couch := false, false, false, false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--input-check": only_input = true
        case args[i] == "--bench": bench = true
        case args[i] == "--couch": couch = true
        case args[i] == "--net-stats": net_stats_on = true
        case args[i] == "--net-lag" && i + 1 < len(args): i += 1; v, _ := strconv.parse_f64(args[i]); net_cond.latency_ms = max(v, 0); net_cond.jitter_ms = max(v, 0) / 8
        case args[i] == "--net-loss" && i + 1 < len(args): i += 1; v, _ := strconv.parse_f64(args[i]); net_cond.loss = f32(clamp(v, 0, 90) / 100)
        case args[i] == "--sweep" && i + 2 < len(args):
            a, _ := strconv.parse_u64(args[i + 1])
            b, _ := strconv.parse_u64(args[i + 2])
            os.exit(run_sweep(a, b) ? 0 : 1)
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--time" && i + 1 < len(args): i += 1; v, _ := strconv.parse_f64(args[i]); at = f32(clamp(v, 1, 600))
        case args[i] == "--menu" && i + 1 < len(args):
            i += 1
            page, parsed := ve.game_menu_page_from_string(args[i])
            if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case args[i] == "--result" && i + 1 < len(args):
            i += 1
            o, parsed := ve.game_outcome_from_string(args[i])
            if !parsed || o == .Draw { fmt.eprintln("--result: win or lose"); os.exit(2) }
            outcome = o
        case:
            fmt.eprintln("usage: coop [--couch] [--seed N] [--input-check] [--sweep A B] [--bench] [--net-lag MS] [--net-loss PCT] [--shot FILE.bmp [--time S] [--menu title|pause|settings|controls] [--result win|lose] [--net-stats]]")
            os.exit(2)
        }
    }
    ok := true
    if len(shot) > 0 {
        ok = render_shot(shot, seed, at, shot_menu, outcome)
        if !ok { fmt.eprintln("coop: cannot write", shot) }
    } else if bench {
        run_bench(ve.rng_seed_derive(seed, 0))
    } else if only_input {
        ok = report_input(seed)
    } else if headless {
        ok = run_headless(seed)
    } else {
        run_window(seed, couch)
    }
    os.exit(ok ? 0 : 1)
}
