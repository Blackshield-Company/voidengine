package physpuzzle

// Physics puzzle starter (2D genre kit) on the engine's 2D rigid-body world
// (src/core/physics2d.odin): each level is a machine with a ball; place the
// few pieces you are given (planks, a ramp, a bumper, a weight) in the build
// area, then press Go and watch the physics. Goal: the ball in the cup, or
// every domino down. Three tries a level. Win: every level cleared. Lose: a
// level's tries are gone.
// Engine systems: physics2d (bodies, joints, sensors, queries), game_flow
// (round, result screen, scripted input), game_menu (title, pause, settings,
// controls), input_actions (rebindable keys, mouse and pad), post2d,
// particles, ui, game_sfx.
//
//   physpuzzle                          play in a window: Title, then play; Esc / pad Start pauses
//   physpuzzle --seed N                 headless: every level alone (the solution clears it, no pieces
//                                       fail it), the good pilot plays the session (must win; a rerun is
//                                       hash-identical), then the scripted input check (win, Play again,
//                                       lose, Title)
//   physpuzzle --input-check [--seed N] the scripted input check alone
//   physpuzzle --shot out.bmp [--at build|run] [--level 1..3] [--menu title|pause|settings|controls] [--result win|lose]
//                                       one frame without a window (software renderer)
// Prints one PHYSPUZZLE summary line; exit code 1 if an invariant broke.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:time"
import ve "voidengine:core"

TITLE :: "Tumble Works"

main :: proc() {
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot, at := "", "run"
    level := 3
    shot_menu := -1
    outcome := ve.Game_Outcome.None
    headless, only_input := false, false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--input-check": only_input = true
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args):
            i += 1
            at = args[i]
            if at != "build" && at != "run" { fmt.eprintln("--at: build or run"); os.exit(2) }
        case args[i] == "--level" && i + 1 < len(args): i += 1; level, _ = strconv.parse_int(args[i])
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
            fmt.eprintln("usage: physpuzzle [--seed N] [--input-check] [--shot FILE.bmp [--at build|run] [--level 1..3] [--menu title|pause|settings|controls] [--result win|lose]]")
            os.exit(2)
        }
    }
    ok := true
    if len(shot) > 0 {
        ok = render_shot(shot, at, level, seed, shot_menu, outcome)
        if !ok { fmt.eprintln("physpuzzle: cannot write", shot) }
    } else if only_input {
        ok = report_input(seed)
    } else if headless {
        ok = run_headless(seed)
    } else {
        run_window(seed)
    }
    os.exit(ok ? 0 : 1)
}

report_input :: proc(seed: u64) -> bool {
    a := input_check(seed)
    b := input_check(seed)
    ok := a.ok && a.hash == b.hash
    fmt.printfln("PHYSPUZZLE input-check seed=%d frames=%d input_check=win,lose wins=%d losses=%d restarts=%d titles=%d runs=%d/%d hash=%16x rerun_match=%v %s%s",
        seed, a.frames, a.wins, a.losses, a.restarts, a.titles, a.win_runs, a.lose_runs, a.hash, a.hash == b.hash, ok ? "OK" : "FAIL ", a.why)
    return ok
}

run_headless :: proc(seed: u64) -> bool {
    run :: proc(seed: u64) -> (s: Sim, why: string, run_us: f64) {
        sim_init(&s, seed)
        runs := 0
        t: time.Duration
        for i := 0; i < 60 * 600 && !sim_done(&s); i += 1 {
            in_ := good_pilot(&s)
            running := s.phase == .Run
            t0 := time.tick_now()
            sim_step(&s, in_)
            if running { t += time.tick_since(t0); runs += 1 }
            if ok, w := sim_check(&s); !ok { return s, w, 0 }
        }
        return s, "", runs > 0 ? time.duration_microseconds(t) / f64(runs) : 0
    }
    reports, why := level_reports()
    a, why_a, step_us := run(seed)
    defer sim_destroy(&a)
    b, _, _ := run(seed)
    defer sim_destroy(&b)
    if why == "" { why = why_a }
    if why == "" && !a.won { why = a.lost ? "the good pilot lost" : "the session did not end" }
    ha := sim_hash(&a)
    if ha != sim_hash(&b) && why == "" { why = "rerun differs" }
    ic := input_check(seed)
    ic2 := input_check(seed)
    if why == "" && !ic.ok { why = fmt.tprintf("input check: %s", ic.why) }
    if why == "" && ic.hash != ic2.hash { why = "input check rerun differs" }
    ok := why == ""
    times := fmt.tprintf("%.1f/%.1f/%.1f", reports[0].run_t, reports[1].run_t, reports[2].run_t)
    fmt.printfln("PHYSPUZZLE seed=%d steps=%d (%.1f s) levels=%d/%d runs=%d pieces=%d solved=%v empty_fail=%v partial_fail=%v run_s=%s step_us=%.1f hash=%16x rerun_match=%v input_check=win,lose wins=%d losses=%d restarts=%d %s%s",
        seed, a.steps, f32(a.steps) * STEP, a.won ? len(LEVELS) : a.level, len(LEVELS), a.tries_used, a.pieces_used,
        reports[0].solved && reports[1].solved && reports[2].solved, reports[0].empty_fails && reports[1].empty_fails && reports[2].empty_fails,
        reports[1].partial_fails && reports[2].partial_fails, times, step_us, ha, ha == sim_hash(&b), ic.wins, ic.losses, ic.restarts, ok ? "OK" : "FAIL ", why)
    return ok
}
