package towerdef

// Tower defense starter (2D genre kit, genre Phase 6): Ford of Ashes.
// Raiders walk one seeded road from the west edge to the keep in the east;
// build bolt, cannon, frost and spire towers on the grass beside it, upgrade
// and sell them, call waves early for gold. Hold the keep through fifteen
// waves. Towers find targets through the engine's uniform grid
// (spatial_grid.odin), rebuilt over the raiders each step.
// Engine systems: spatial_grid, game_flow (round, result screen, scripted
// input), game_menu (title, pause, settings, controls), input_actions (keys,
// pad, rebinding, key repeat), post2d, ui, game_sfx.
//
//   towerdef                          play in a window: Title, then a valley; Esc / pad Start pauses
//   towerdef --seed N                 headless: the good pilot holds a valley (a rerun must be identical,
//                                     every invariant holds every frame), the bad pilot loses one, then
//                                     the scripted input check (valleys until a win, Play again, a loss, Title)
//   towerdef --input-check [--seed N] the scripted input check alone
//   towerdef --sweep A B              both pilots over seeds A..B
//   towerdef --shot out.bmp [--seed N] [--wave W] [--menu title|pause|settings|controls] [--result win|lose]
//                                     one frame without a window (software renderer)
// Prints one TOWERDEF summary line; exit code 1 if an invariant broke.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:time"
import ve "voidengine:core"

TITLE :: "Ford of Ashes"

main :: proc() {
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot := ""
    wave := 9
    shot_menu := -1
    outcome := ve.Game_Outcome.None
    headless, only_input := false, false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--input-check": only_input = true
        case args[i] == "--sweep" && i + 2 < len(args):
            a, _ := strconv.parse_u64(args[i + 1])
            b, _ := strconv.parse_u64(args[i + 2])
            os.exit(run_sweep(a, b) ? 0 : 1)
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--wave" && i + 1 < len(args): i += 1; wave, _ = strconv.parse_int(args[i]); wave = clamp(wave, 1, WAVES)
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
            fmt.eprintln("usage: towerdef [--seed N] [--input-check] [--sweep A B] [--shot FILE.bmp [--wave W] [--menu title|pause|settings|controls] [--result win|lose]]")
            os.exit(2)
        }
    }
    ok := true
    if len(shot) > 0 {
        ok = render_shot(shot, seed, wave, shot_menu, outcome)
        if !ok { fmt.eprintln("towerdef: cannot write", shot) }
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
    fmt.printfln("TOWERDEF input-check seed=%d frames=%d input_check=win,lose games_to_win=%d wins=%d losses=%d restarts=%d titles=%d hash=%16x rerun_match=%v %s%s",
        seed, a.frames, a.games, a.wins, a.losses, a.restarts, a.titles, a.hash, a.hash == b.hash, ok ? "OK" : "FAIL ", a.why)
    return ok
}

run_headless :: proc(seed: u64) -> bool {
    gs := ve.rng_seed_derive(seed, 0)
    // the good pilot, timed per step (the pilot itself excluded)
    a: World
    world_init(&a, gs)
    defer world_destroy(&a)
    ps: Pilot
    why := ""
    t: time.Duration
    frames, most := 0, 0
    for ; frames < 200_000 && !a.over; frames += 1 {
        in_ := good_pilot(&a, &ps)
        t0 := time.tick_now()
        sim_apply(&a, in_)
        t += time.tick_since(t0)
        most = max(most, len(a.raiders))
        if s := world_check(&a); s != "" { why = s; break }
        free_all(context.temp_allocator)
    }
    pilot_destroy(&ps)
    if why == "" && !a.over { why = "the valley did not end" }
    step_us := frames > 0 ? time.duration_microseconds(t) / f64(frames) : 0
    ha := world_hash(&a)
    b: World
    world_init(&b, gs)
    defer world_destroy(&b)
    if _, w2 := autoplay(&b, true); why == "" && w2 != "" { why = w2 }
    if why == "" && world_hash(&b) != ha { why = "rerun differs" }
    bad: World
    world_init(&bad, gs)
    defer world_destroy(&bad)
    _, why_bad := autoplay(&bad, false)
    if why == "" { why = why_bad }
    if why == "" && bad.won { why = "the bad pilot won" }
    ic := input_check(seed)
    ic2 := input_check(seed)
    if why == "" && !ic.ok { why = fmt.tprintf("input check: %s", ic.why) }
    if why == "" && ic.hash != ic2.hash { why = "input check rerun differs" }
    ok := why == ""
    fmt.printfln("TOWERDEF seed=%d frames=%d won=%v wave=%d lives=%d towers=%d killed=%d leaked=%d most_on_road=%d gold=%d step_us=%.2f bad_wave=%d hash=%16x rerun_match=%v input_check=win,lose games_to_win=%d wins=%d losses=%d %s%s",
        seed, frames, a.won, a.wave, a.lives, len(a.towers), a.killed, a.leaked, most, a.gold, step_us, bad.wave, ha, ha == world_hash(&b), ic.games, ic.wins, ic.losses, ok ? "OK" : "FAIL ", why)
    return ok
}

// --sweep A B: the good and the bad pilot over seeds A..B.
run_sweep :: proc(a, b: u64) -> bool {
    wins, losses, n, broken := 0, 0, 0, 0
    first := ""
    min_lives := LIVES
    for s in a ..= b {
        for good in ([2]bool{true, false}) {
            w: World
            world_init(&w, ve.rng_seed_derive(s, 0))
            _, why := autoplay(&w, good)
            if why != "" { broken += 1; if first == "" { first = fmt.aprintf("seed %d good=%v: %s", s, good, why) } }
            if good && w.won { wins += 1; min_lives = min(min_lives, w.lives) }
            if good && !w.won && first == "" { first = fmt.aprintf("seed %d: the good pilot lost in wave %d", s, w.wave) }
            if !good && !w.won { losses += 1 }
            world_destroy(&w)
        }
        n += 1
    }
    fmt.printfln("TOWERDEF sweep seeds=%d..%d good_wins=%d/%d bad_losses=%d/%d fewest_lives=%d broken=%d %s", a, b, wins, n, losses, n, min_lives, broken, first)
    return broken == 0
}
