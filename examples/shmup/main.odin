package shmup

// Vertical shooter starter (2D genre kit): fly up through five waves of
// fighters (straight runs, sine weavers, divers, zigzaggers, parked turrets)
// to the dreadnought. Three lives, two bombs, power-ups from the carriers.
// Win: the dreadnought is destroyed. Lose: the last life is gone.
// Engine systems: game_flow (round, result screen, scripted input),
// game_menu (title, pause, settings, controls), input_actions (rebindable
// keys and pad), post2d (neon bloom), particles, ui, game_sfx.
//
//   shmup                              play in a window: Title, then play; Esc / pad Start pauses
//   shmup --seed N [--steps N]         headless: the autopilot plays to the end (must win; no ship,
//                                      bullet or enemy out of bounds; a rerun is hash-identical), then
//                                      the scripted input check (win, Play again, lose, Title)
//   shmup --input-check [--seed N]     the scripted input check alone
//   shmup --shot out.bmp [--at wave1|wave3|boss] [--menu title|pause|settings|controls] [--result win|lose]
//                                      one frame without a window (software renderer)
//   shmup --hell [...]                 the bullet-hell mode (hell.odin): one boss, four phases of
//                                      patterns; with --shot, --at phase1..phase4. --seed N checks
//                                      the waves and then the bullet-hell mode (autopilot must win,
//                                      the bad pilot must lose, a rerun is hash-identical)
//   shmup --hell-bench                 pattern bullets against the step cost (grid and brute force)
// Prints one SHMUP summary line; exit code 1 if an invariant broke.

import "core:fmt"
import "core:os"
import "core:strconv"
import ve "voidengine:core"

TITLE :: "Starfall Run"

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    steps := 60 * 300
    shot, at := "", "wave3"
    shot_menu := -1
    outcome := ve.Game_Outcome.None
    headless, only_input := false, false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--steps" && i + 1 < len(args): i += 1; steps, _ = strconv.parse_int(args[i]); headless = true
        case args[i] == "--input-check": only_input = true
        case args[i] == "--hell": hell_mode = true
        case args[i] == "--hell-bench": os.exit(hell_bench() ? 0 : 1)
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args): i += 1; at = args[i]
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
            fmt.eprintln("usage: shmup [--hell] [--seed N] [--steps N] [--input-check] [--hell-bench] [--shot FILE.bmp [--at wave1|wave3|boss|phase1..phase4] [--menu title|pause|settings|controls] [--result win|lose]]")
            os.exit(2)
        }
    }
    ok := true
    if len(shot) > 0 {
        ok = render_shot(shot, at, seed, shot_menu, outcome)
        if !ok { fmt.eprintln("shmup: cannot write", shot) }
    } else if only_input {
        ok = report_input(seed)
    } else if headless {
        ok = run_headless(seed, steps)
        ok = run_hell(seed) && ok
    } else {
        run_window(seed)
    }
    os.exit(ok ? 0 : 1)
}

report_input :: proc(seed: u64) -> bool {
    a := input_check(seed)
    b := input_check(seed)
    ok := a.ok && a.hash == b.hash
    fmt.printfln("SHMUP input-check seed=%d frames=%d input_check=win,lose wins=%d losses=%d restarts=%d titles=%d scores=%d/%d hash=%16x rerun_match=%v %s%s",
        seed, a.frames, a.wins, a.losses, a.restarts, a.titles, a.win_score, a.lose_score, a.hash, a.hash == b.hash, ok ? "OK" : "FAIL ", a.why)
    return ok
}

run_headless :: proc(seed: u64, steps: int) -> bool {
    run :: proc(seed: u64, steps: int) -> (s: Sim, why: string) {
        sim_init(&s, seed)
        for _ in 0 ..< steps {
            sim_step(&s, autopilot(&s))
            if ok, w := sim_check(&s); !ok { return s, w }
            if sim_done(&s) { break }
        }
        return s, ""
    }
    a, why := run(seed, steps)
    defer sim_destroy(&a)
    b, _ := run(seed, steps)
    defer sim_destroy(&b)
    if why == "" && !a.won { why = a.lost ? "the autopilot lost" : "the dreadnought still flies" }
    ha := sim_hash(&a)
    if ha != sim_hash(&b) && why == "" { why = "rerun differs" }
    ic := input_check(seed)
    ic2 := input_check(seed)
    if why == "" && !ic.ok { why = fmt.tprintf("input check: %s", ic.why) }
    if why == "" && ic.hash != ic2.hash { why = "input check rerun differs" }
    ok := why == ""
    fmt.printfln("SHMUP seed=%d steps=%d (%.1f s) waves=%d/%d boss=%s kills=%d score=%d lives=%d/%d bombs_used=%d shots=%d hash=%16x rerun_match=%v input_check=win,lose wins=%d losses=%d restarts=%d %s%s",
        seed, a.steps, f32(a.steps) * STEP, min(a.wave, len(WAVES)), len(WAVES), a.won ? "down" : "alive", a.kills, a.score, a.lives, LIVES,
        a.bombs_used, a.shots, ha, ha == sim_hash(&b), ic.wins, ic.losses, ic.restarts, ok ? "OK" : "FAIL ", why)
    return ok
}
