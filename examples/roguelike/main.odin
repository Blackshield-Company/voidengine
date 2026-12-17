package roguelike

// Roguelite starter (2D genre kit, genre Phase 5) on the engine's procedural
// generation kit (src/core/pcg_level.odin, pcg_wfc.odin, docs/PROCGEN.md),
// grid FOV and fog, the energy turn scheduler and A*: five floors, each a
// different generated layout (rooms, a BSP keep, caves, tunnels, a crypt with
// the amulet's shrine), monsters from a spawn table bought with a budget that
// grows with depth, loot from a weighted table at Poisson-disk spots, stairs at
// the farthest point, meta unlocks that carry over between runs (save.odin).
// Win: take the Amulet of the Deep on floor 5. Lose: the hero dies.
// Engine systems: pcg (layouts, prefabs, connectivity, tables, curves),
// grid_fov (FOV, fog, turns), pathfind, game_flow (round, result screen,
// scripted input), game_menu (title, pause, settings, controls),
// input_actions, save, text (Unicode glyphs), post2d, light2d, particles, ui,
// game_sfx.
//
//   roguelike                     play in a window: Title, then a run (arrows / numpad / hjklyubn move and
//                                 attack, . wait, Q drink, G take the stairs, F5 / F9 save / load, Esc pauses)
//   roguelike --seed N [--turns N] headless: every floor of the first run is checked (connected, stairs and
//                                 amulet reachable), the good pilot plays a run (a rerun is hash-identical; a
//                                 save taken at turn SAVE_AT loads into a fresh game and replays to the same
//                                 end), the meta save round-trips, then the scripted input check (runs until a
//                                 win, Play again, a loss, Title)
//   roguelike --input-check [--seed N] the scripted input check alone
//   roguelike --shot out.bmp [--seed N] [--at play|floor2] [--menu title|pause|settings|controls] [--result win|lose]
//                                 one frame without a window (software renderer)
// Prints one ROGUELIKE summary line; exit code 1 if an invariant broke.
// Starter: tools/new-game.sh --kind roguelike.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:time"
import ve "voidengine:core"

TITLE :: "Deepwell"

SAVE_AT :: 150

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed: u64 = 7
    max_turns := RUN_TURN_LIMIT
    shot, at := "", "play"
    shot_menu := -1
    outcome := ve.Game_Outcome.None
    headless, only_input := false, false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--turns" && i + 1 < len(args): i += 1; v, _ := strconv.parse_int(args[i]); max_turns = v; headless = true
        case args[i] == "--input-check": only_input = true
        case args[i] == "--sweep" && i + 2 < len(args):
            a, _ := strconv.parse_u64(args[i + 1])
            b, _ := strconv.parse_u64(args[i + 2])
            os.exit(run_sweep(a, b) ? 0 : 1)
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args):
            i += 1
            at = args[i]
            if at != "play" && at != "floor2" { fmt.eprintln("--at: play or floor2"); os.exit(2) }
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
            fmt.eprintln("usage: roguelike [--seed N] [--turns N] [--input-check] [--shot FILE.bmp [--at play|floor2] [--menu title|pause|settings|controls] [--result win|lose]]")
            os.exit(2)
        }
    }
    ok := true
    if len(shot) > 0 {
        ok = render_shot(shot, at, seed, shot_menu, outcome)
        if !ok { fmt.eprintln("roguelike: cannot write", shot) }
    } else if only_input {
        ok = report_input(seed)
    } else if headless {
        ok = run_headless(seed, max_turns)
    } else {
        run_window(seed)
    }
    os.exit(ok ? 0 : 1)
}

report_input :: proc(seed: u64) -> bool {
    a := input_check(seed)
    b := input_check(seed)
    ok := a.ok && a.hash == b.hash
    fmt.printfln("ROGUELIKE input-check seed=%d frames=%d input_check=win,lose runs_to_win=%d wins=%d losses=%d restarts=%d titles=%d unlocks=%v hash=%16x rerun_match=%v %s%s",
        seed, a.frames, a.runs, a.wins, a.losses, a.restarts, a.titles, a.unlocks, a.hash, a.hash == b.hash, ok ? "OK" : "FAIL ", a.why)
    return ok
}

run_headless :: proc(seed: u64, max_turns: int) -> bool {
    why := ""
    // every floor of the first run
    t0 := time.tick_now()
    fwhy, cells, monsters := floor_report(ve.rng_seed_derive(seed, 0))
    gen_ms := time.duration_milliseconds(time.tick_since(t0)) / FLOORS
    if fwhy != "" { why = fwhy }
    // the good pilot's run, twice, and a save / load replay
    run :: proc(seed: u64, max_turns: int, save: ^[dynamic]u8) -> (g: ^Game, why: string) {
        g = new(Game)
        game_init(g, seed)
        for g.turns < max_turns && !game_over(g) {
            if save != nil && len(save) == 0 && g.turns == SAVE_AT {
                w: ve.Ser_Writer
                game_save(g, &w)
                append(save, ..w.buf[:])
                ve.ser_writer_destroy(&w)
            }
            if w := autoplay(g, true, g.turns + 1); w != "" { return g, w }
        }
        return
    }
    rs := ve.rng_seed_derive(seed, 0)
    saved: [dynamic]u8
    defer delete(saved)
    a, wa := run(rs, max_turns, &saved)
    defer { game_destroy(a); free(a) }
    b, _ := run(rs, max_turns, nil)
    defer { game_destroy(b); free(b) }
    if why == "" { why = wa }
    if why == "" && !game_over(a) { why = "the pilot run did not finish" }
    if why == "" && len(saved) == 0 { why = "no mid-run save" }
    ha := game_hash(a)
    if why == "" && ha != game_hash(b) { why = "rerun differs" }
    replay := "none"
    if len(saved) > 0 {
        c := new(Game)
        defer { game_destroy(c); free(c) }
        if !game_load(c, saved[:]) {
            if why == "" { why = "save did not load" }
        } else {
            for c.turns < max_turns && !game_over(c) { autoplay(c, true, c.turns + 1) }
            replay = "replayed"
            if why == "" && game_hash(c) != ha { why = "save/load replay differs" }
        }
    }
    // the meta save round-trips and unlocks follow their rules
    m: Meta
    earned := meta_after_run(&m, a)
    blob := meta_encode(m, context.temp_allocator)
    m2, mok := meta_decode(blob)
    if why == "" && (!mok || m2 != m) { why = "meta save does not round-trip" }
    if why == "" && a.depth >= 2 && .Satchel not_in earned { why = "reaching floor 2 did not unlock the satchel" }
    ic := input_check(seed)
    ic2 := input_check(seed)
    if why == "" && !ic.ok { why = fmt.tprintf("input check: %s", ic.why) }
    if why == "" && ic.hash != ic2.hash { why = "input check rerun differs" }
    ok := why == ""
    fmt.printfln("ROGUELIKE seed=%d floors=%d floor_cells=%v monsters=%v gen_ms=%.2f turns=%d depth=%d won=%v hero_hp=%d kills=%d gold=%d potions_drunk=%d save=%s hash=%16x rerun_match=%v meta=%s unlocks=%v input_check=win,lose runs_to_win=%d wins=%d losses=%d %s%s",
        seed, FLOORS, cells, monsters, gen_ms, a.turns, a.depth, a.won, max(a.actors[0].hp, 0), a.kills, a.gold, a.quaffs, replay, ha, ha == game_hash(b),
        meta_summary(m), m.unlocks, ic.runs, ic.wins, ic.losses, ok ? "OK" : "FAIL ", why)
    return ok
}

// --sweep A B: every floor of run 0 of seeds A..B (connectivity, stairs,
// amulet), generation time per floor, and how the good and bad pilots fare.
run_sweep :: proc(a, b: u64) -> bool {
    floors_ok, floors, good_wins, bad_losses, runs := 0, 0, 0, 0, 0
    stalls := 0
    gen: time.Duration
    first_bad := ""
    for s in a ..= b {
        rs := ve.rng_seed_derive(s, 0)
        t0 := time.tick_now()
        why, _, _ := floor_report(rs)
        gen += time.tick_since(t0)
        floors += FLOORS
        if why == "" { floors_ok += FLOORS } else if first_bad == "" { first_bad = fmt.aprintf("seed %d: %s", s, why) }
        for good in ([2]bool{true, false}) {
            g := new(Game)
            game_init(g, rs)
            w := autoplay(g, good)
            if w != "" && first_bad == "" { first_bad = fmt.aprintf("seed %d: %s", s, w) }
            if !game_over(g) { stalls += 1; fmt.eprintfln("stall seed %d good=%v depth %d turns %d", s, good, g.depth, g.turns) }
            if good && g.won { good_wins += 1 }
            if !good && !g.actors[0].alive { bad_losses += 1 }
            game_destroy(g)
            free(g)
            free_all(context.temp_allocator)
        }
        runs += 1
    }
    fmt.printfln("ROGUELIKE sweep seeds=%d..%d floors_connected=%d/%d (%.1f%%) gen_ms_per_floor=%.3f good_wins=%d/%d bad_losses=%d/%d stalls=%d %s",
        a, b, floors_ok, floors, 100 * f64(floors_ok) / f64(max(floors, 1)), time.duration_milliseconds(gen) / f64(max(floors, 1)), good_wins, runs, bad_losses, runs, stalls, first_bad)
    return floors_ok == floors && stalls == 0
}
