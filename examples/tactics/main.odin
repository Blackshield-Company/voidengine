package tactics

// Turn-based tactics starter (2D genre kit): blue and red squads on a grid of
// plains, forest, hills, walls, water and a bridge. Units move within their
// move points, then attack in range; defenders strike back; terrain gives
// cover; archers and spells need line of sight.
// Engine systems: grid_tactics (reach with move costs and blockers, paths,
// ranges with line of sight, distance fields, team phases), rng, serialize /
// save, post2d, ui.
//
//   tactics                         play blue in a window (click a unit, click a blue tile to move, click a red
//                                   unit to attack or the unit again to wait; E ends the phase; Esc pause)
//   tactics --seed N                headless: both sides on the AI; checks every action is legal (reachable,
//                                   free tile, in range), occupancy stays consistent, the battle ends, a rerun
//                                   is hash-identical and a save taken mid-battle replays to the same end
//   tactics --shot out.bmp [--at N] [--menu title|pause|settings|controls]
//                                   render the battle after N actions (default 14) with the next unit's move
//                                   and attack range, offscreen
// Prints one TACTICS summary line; exit code 1 if an invariant broke.

import "core:fmt"
import "core:os"
import "core:strconv"
import ve "voidengine:core"

TITLE :: "Ford Skirmish"
VIEW_W, VIEW_H :: 480, 270

post_look := "neutral_day"

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot := ""
    at := 14
    shot_menu := -1
    headless := false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args): i += 1; at, _ = strconv.parse_int(args[i])
        case args[i] == "--post" && i + 1 < len(args): i += 1; post_look = args[i]
        case args[i] == "--menu" && i + 1 < len(args):
            i += 1
            page, parsed := ve.game_menu_page_from_string(args[i])
            if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case:
            fmt.eprintln("usage: tactics [--seed N] [--shot FILE.bmp [--at ACTIONS] [--menu title|pause|settings|controls]] [--post LOOK|off]")
            os.exit(2)
        }
    }
    ok := true
    if headless { ok = run_headless(seed) }
    if len(shot) > 0 { ok = render_shot(shot, at, seed, shot_menu) && ok }
    if !headless && len(shot) == 0 { run_window(seed) }
    os.exit(ok ? 0 : 1)
}

MAX_ROUNDS :: 40
SAVE_AT :: 12

run_headless :: proc(seed: u64) -> bool {
    run :: proc(seed: u64, save: ^[dynamic]u8) -> (s: Sim, why: string) {
        sim_init(&s, seed)
        for s.winner < 0 && s.turn.round <= MAX_ROUNDS {
            if save != nil && s.actions == SAVE_AT && len(save) == 0 {
                w: ve.Ser_Writer
                sim_save(&s, &w)
                append(save, ..w.buf[:])
                ve.ser_writer_destroy(&w)
            }
            if !sim_ai_step(&s) { return s, "illegal action" }
            if ok, w := sim_check(&s); !ok { return s, w }
            free_all(context.temp_allocator)
        }
        return s, ""
    }
    saved: [dynamic]u8
    defer delete(saved)
    a, why := run(seed, &saved)
    defer sim_destroy(&a)
    b, _ := run(seed, nil)
    defer sim_destroy(&b)
    ok := why == ""
    if ok && a.winner < 0 { ok, why = false, "no winner" }
    ha := sim_hash(&a)
    if ha != sim_hash(&b) { ok = false; if why == "" { why = "rerun differs" } }
    c: Sim
    sim_init(&c, seed)
    defer sim_destroy(&c)
    if len(saved) == 0 || !sim_load(&c, saved[:]) { ok = false; if why == "" { why = "save did not load" } } else {
        for c.winner < 0 && c.turn.round <= MAX_ROUNDS { if !sim_ai_step(&c) { break } }
        if sim_hash(&c) != ha { ok = false; if why == "" { why = "save/load replay differs" } }
    }
    left := [2]int{}
    for &u in a.units { if u.alive { left[u.team] += 1 } }
    fmt.printfln("TACTICS seed=%d rounds=%d actions=%d winner=%s left=blue %d / red %d hash=%16x %s%s",
        seed, a.turn.round, a.actions, a.winner == 0 ? "blue" : a.winner == 1 ? "red" : "none", left[0], left[1], ha, ok ? "OK" : "FAIL ", why)
    return ok
}
