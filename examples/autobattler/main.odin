package autobattler

// Auto battler starter (genre Phase 7, online): Clockwork Brawl. Four
// players buy units from a shop each round, put them on a board and watch
// them fight another player's board by themselves; three copies merge into
// a stronger star, two units of a trait turn its bonus on, a lost battle
// costs health. Last one standing wins. Always online: a listen server and
// two clients in this process over sealed UDP on 127.0.0.1 (you and a bot
// client; two server bots), turn based over reliable messages; each client
// replays its battles from the two boards and a seed and checks the result
// hash against the server's.
// Engine systems: net_session, net_secure, net_udp, game_flow, game_menu,
// input_actions, rng, serialize, ui, game_sfx.
//
//   autobattler                          play in a window: Title, then a match; Esc / pad Start pauses, F3 the network panel
//   autobattler --seed N                 headless: the good pilot wins a match (rerun identical, every battle
//                                        replayed on the clients matches the server), the bad pilot loses one,
//                                        then the scripted input check (matches until a win, Play again, a loss, Title)
//   autobattler --input-check [--seed N] the scripted input check alone
//   autobattler --sweep A B              both pilots over seeds A..B
//   autobattler --bench [--seed N]       command round trips and bandwidth at 50 / 100 / 200 ms RTT, 0 / 5 / 20 % loss
//   autobattler --shot out.bmp [--seed N] [--round R] [--at shop|battle] [--menu title|pause|settings|controls] [--result win|lose] [--net-stats]
//                                        one frame without a window (software renderer)
//   --net-lag MS --net-loss PCT          the simulated link for the window and shots
// Prints one AUTOBATTLER summary line; exit code 1 if a check failed.

import "core:fmt"
import "core:os"
import "core:strconv"
import ve "voidengine:core"

TITLE :: "Clockwork Brawl"

main :: proc() {
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot := ""
    round := 5
    battle := true
    shot_menu := -1
    outcome := ve.Game_Outcome.None
    headless, only_input, bench := false, false, false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--input-check": only_input = true
        case args[i] == "--bench": bench = true
        case args[i] == "--net-stats": net_stats_on = true
        case args[i] == "--net-lag" && i + 1 < len(args): i += 1; v, _ := strconv.parse_f64(args[i]); net_cond.latency_ms = max(v, 0); net_cond.jitter_ms = max(v, 0) / 8
        case args[i] == "--net-loss" && i + 1 < len(args): i += 1; v, _ := strconv.parse_f64(args[i]); net_cond.loss = f32(clamp(v, 0, 90) / 100)
        case args[i] == "--sweep" && i + 2 < len(args):
            a, _ := strconv.parse_u64(args[i + 1])
            b, _ := strconv.parse_u64(args[i + 2])
            os.exit(run_sweep(a, b) ? 0 : 1)
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--round" && i + 1 < len(args): i += 1; round, _ = strconv.parse_int(args[i]); round = clamp(round, 1, 12)
        case args[i] == "--at" && i + 1 < len(args):
            i += 1
            if args[i] != "shop" && args[i] != "battle" { fmt.eprintln("--at: shop or battle"); os.exit(2) }
            battle = args[i] == "battle"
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
            fmt.eprintln("usage: autobattler [--seed N] [--input-check] [--sweep A B] [--bench] [--net-lag MS] [--net-loss PCT] [--shot FILE.bmp [--round R] [--at shop|battle] [--menu title|pause|settings|controls] [--result win|lose] [--net-stats]]")
            os.exit(2)
        }
    }
    ok := true
    if len(shot) > 0 {
        ok = render_shot(shot, seed, round, battle, shot_menu, outcome)
        if !ok { fmt.eprintln("autobattler: cannot write", shot) }
    } else if bench {
        run_bench(ve.rng_seed_derive(seed, 0))
    } else if only_input {
        ok = report_input(seed)
    } else if headless {
        ok = run_headless(seed)
    } else {
        run_window(seed)
    }
    os.exit(ok ? 0 : 1)
}
