package fourx

// 4X starter (2D genre kit, genre Phase 5): explore, expand, exploit and
// exterminate on a generated hex map. The map comes from the engine's
// procedural kit (pcg_biome.odin: height, moisture and temperature into
// biomes; Poisson-disk resources) laid on a hex grid (grid_hex.odin: offset
// coordinates, neighbours, distance, A*, reach, field of view, pixel
// picking). Three factions: you and two rivals with the same rules and an AI.
// Found cities with settlers, work the land (food grows cities, production
// builds units, gold scores), fight with warriors, archers and knights under
// a fog of war. Win: take every rival capital, or have the best score at
// turn 90. Lose: your capital falls, or a rival out-scores you.
// Engine systems: grid_hex, pcg (biomes, Poisson disk, sub-seeds), game_flow
// (round, result screen, scripted input), game_menu (title, pause, settings,
// controls), input_actions (keys, mouse, pad, rebinding), post2d, ui, game_sfx.
//
//   fourx                         play in a window: Title, then a game; Esc / pad Start pauses
//   fourx --seed N                headless: the good pilot plays a game (a rerun must be identical, every
//                                 invariant holds every frame), the bad pilot loses one, then the scripted
//                                 input check (games until a win, Play again, a loss, Title)
//   fourx --input-check [--seed N] the scripted input check alone
//   fourx --shot out.bmp [--seed N] [--turn T] [--menu title|pause|settings|controls] [--result win|lose]
//                                 one frame without a window (software renderer)
// Prints one FOURX summary line; exit code 1 if an invariant broke.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:time"
import ve "voidengine:core"

TITLE :: "Shardlands"

main :: proc() {
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot := ""
    at_turn := 24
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
        case args[i] == "--turn" && i + 1 < len(args): i += 1; at_turn, _ = strconv.parse_int(args[i])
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
            fmt.eprintln("usage: fourx [--seed N] [--input-check] [--shot FILE.bmp [--turn T] [--menu title|pause|settings|controls] [--result win|lose]]")
            os.exit(2)
        }
    }
    ok := true
    if len(shot) > 0 {
        ok = render_shot(shot, seed, at_turn, shot_menu, outcome)
        if !ok { fmt.eprintln("fourx: cannot write", shot) }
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
    fmt.printfln("FOURX input-check seed=%d frames=%d input_check=win,lose games_to_win=%d win=%s wins=%d losses=%d restarts=%d titles=%d hash=%16x rerun_match=%v %s%s",
        seed, a.frames, a.games, a.win_kind, a.wins, a.losses, a.restarts, a.titles, a.hash, a.hash == b.hash, ok ? "OK" : "FAIL ", a.why)
    return ok
}

// AI turn cost: time of end_turn (the rivals' turns and the round) over a game.
run_headless :: proc(seed: u64) -> bool {
    gs := ve.rng_seed_derive(seed, 0)
    play :: proc(seed: u64, good: bool) -> (w: World, frames: int, why: string, turn_ms: f64) {
        world_init(&w, seed)
        ps: Pilot
        defer pilot_destroy(&ps)
        t: time.Duration
        turns := 0
        for frames = 0; frames < 400_000 && !w.over; frames += 1 {
            in_ := good ? good_pilot(&w, &ps) : bad_pilot(&w, frames)
            t0 := time.tick_now()
            acted := sim_apply(&w, in_)
            if in_.end_turn { t += time.tick_since(t0); turns += 1 }
            if acted { if s := world_check(&w); s != "" { why = s; return } }
            free_all(context.temp_allocator)
        }
        if !w.over { why = "the game did not end" }
        turn_ms = turns > 0 ? time.duration_milliseconds(t) / f64(turns) : 0
        return
    }
    a, fa, why, turn_ms := play(gs, true)
    defer world_destroy(&a)
    b, _, _, _ := play(gs, true)
    defer world_destroy(&b)
    bad, _, why_bad, _ := play(gs, false)
    defer world_destroy(&bad)
    if why == "" { why = why_bad }
    ha := world_hash(&a)
    if why == "" && ha != world_hash(&b) { why = "rerun differs" }
    if why == "" && bad.winner == PLAYER { why = "the bad pilot won" }
    ic := input_check(seed)
    ic2 := input_check(seed)
    if why == "" && !ic.ok { why = fmt.tprintf("input check: %s", ic.why) }
    if why == "" && ic.hash != ic2.hash { why = "input check rerun differs" }
    ok := why == ""
    fmt.printfln("FOURX seed=%d frames=%d turn=%d winner=%d (%s) cities=%d/%d/%d score=%d/%d/%d turn_ms=%.2f bad_end=turn %d (%s) hash=%16x rerun_match=%v input_check=win,lose games_to_win=%d wins=%d losses=%d %s%s",
        seed, fa, a.turn, a.winner, a.win_kind, count_cities(&a, 0), count_cities(&a, 1), count_cities(&a, 2), score(&a, 0), score(&a, 1), score(&a, 2),
        turn_ms, bad.turn, bad.win_kind, ha, ha == world_hash(&b), ic.games, ic.wins, ic.losses, ok ? "OK" : "FAIL ", why)
    return ok
}

// --sweep A B: the good and the bad pilot over seeds A..B.
run_sweep :: proc(a, b: u64) -> bool {
    wins, losses, n, stalls := 0, 0, 0, 0
    first := ""
    for s in a ..= b {
        for good in ([2]bool{true, false}) {
            w: World
            world_init(&w, ve.rng_seed_derive(s, 0))
            _, why := autoplay(&w, good)
            if why != "" { stalls += 1; if first == "" { first = fmt.aprintf("seed %d good=%v: %s", s, good, why) } }
            if good && w.winner == PLAYER { wins += 1 }
            if !good && w.winner != PLAYER { losses += 1 }
            world_destroy(&w)
        }
        n += 1
    }
    fmt.printfln("FOURX sweep seeds=%d..%d good_wins=%d/%d bad_losses=%d/%d broken=%d %s", a, b, wins, n, losses, n, stalls, first)
    return stalls == 0
}
