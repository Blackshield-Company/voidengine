package metroidvania

// Metroidvania starter (2D genre kit): five rooms under a flooded bell
// tower. A shrine in the Gallery grants the dash, which breaks the cracked
// wall west of the Hall; a shrine in the Cistern grants the double jump,
// which reaches the Shaft's ledge and the way up to the bell. The map fills
// in as rooms are explored.
// Engine systems: metroidvania (dash, air jumps, wall jump on the platformer
// controller; progression check over ability-gated links; room map), rooms
// (doors, fade transitions), collision2d, platformer, light2d, post2d,
// particles, ui.
//
//   metroidvania                        play in a window (arrows / A D move, Z / Space jump, X / Shift dash,
//                                       M map, F5 / F9 save / load, Esc pause)
//   metroidvania --seed N               headless: the progression check proves every room and shrine is
//                                       reachable (dash before double jump), then the autopilot plays the
//                                       route; the gates hold (no Cistern before the dash, no ledge or
//                                       belfry before the double jump), nobody ends inside a wall, the bell
//                                       rings, every room shows on the map, a rerun is hash-identical and a
//                                       save taken mid-route replays to the same end
//   metroidvania --shot out.bmp [--at S]  render S seconds into the autopilot's run (default 14), offscreen;
//                                          --menu title|pause|settings|controls overlays a menu
// Prints one METROID summary line; exit code 1 if an invariant broke.
// (The seed only names the run: the route is fixed. It is there so the
// sample takes the same flags as the others.)

import "core:fmt"
import "core:os"
import "core:strconv"
import ve "voidengine:core"

TITLE :: "Bellwater"
VIEW_W, VIEW_H :: 480, 272

post_look := "templar_dusk"

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot := ""
    at := f32(14)
    shot_menu := -1
    headless := false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args): i += 1; v, _ := strconv.parse_f32(args[i]); at = v
        case args[i] == "--post" && i + 1 < len(args): i += 1; post_look = args[i]
        case args[i] == "--menu" && i + 1 < len(args):
            i += 1
            page, parsed := ve.game_menu_page_from_string(args[i])
            if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case:
            fmt.eprintln("usage: metroidvania [--seed N] [--shot FILE.bmp [--at SECONDS] [--menu title|pause|settings|controls]] [--post LOOK|off]")
            os.exit(2)
        }
    }
    ok := true
    if headless { ok = run_headless(seed) }
    if len(shot) > 0 { ok = render_shot(shot, at, seed, shot_menu) && ok }
    if !headless && len(shot) == 0 { run_window(seed) }
    os.exit(ok ? 0 : 1)
}

TIME_LIMIT :: f32(120)
SAVE_AT :: 1200 // steps (20 s)

run_headless :: proc(seed: u64) -> bool {
    ok := true
    why := ""
    rep := ve.progression_check(len(Room_Id), int(Room_Id.Hall), 0, LINKS, PICKUPS)
    defer ve.progress_report_destroy(&rep)
    if !rep.ok { ok, why = false, "progression check: a room or shrine is unreachable" }
    if ok && (len(rep.order) != 2 || rep.order[0] != 0) { ok, why = false, "progression check: the dash must come first" }
    // without the dash nothing past the cracked wall is reachable
    no_dash := ve.progression_check(len(Room_Id), int(Room_Id.Hall), 0, LINKS, PICKUPS[1:])
    defer ve.progress_report_destroy(&no_dash)
    if ok && no_dash.reachable[int(Room_Id.Cistern)] { ok, why = false, "progression check: the cracked wall does not gate" }

    run :: proc(save: ^[dynamic]u8) -> (s: Sim, why: string) {
        sim_init(&s)
        for !s.rang {
            if s.time > TIME_LIMIT { return s, "the bell never rang" }
            if save != nil && len(save) == 0 && s.steps >= SAVE_AT && !ve.room_transition_busy(&s.rt) {
                w: ve.Ser_Writer
                sim_save(&s, &w)
                append(save, ..w.buf[:])
                ve.ser_writer_destroy(&w)
            }
            inp, w := auto_input(&s)
            if w != "" { return s, w }
            sim_step(&s, inp)
            auto_advance(&s)
            if ok, w2 := sim_check(&s); !ok { return s, w2 }
        }
        return s, ""
    }
    saved: [dynamic]u8
    defer delete(saved)
    a, w := run(&saved)
    defer sim_destroy(&a)
    if ok && w != "" { ok, why = false, w }
    b, _ := run(nil)
    defer sim_destroy(&b)
    ha := sim_hash(&a)
    if ok && ha != sim_hash(&b) { ok, why = false, "rerun differs" }
    rooms_seen := 0
    for r in Room_Id { if ve.room_map_visited(&a.map_, int(r)) { rooms_seen += 1 } }
    if ok && rooms_seen != len(Room_Id) { ok, why = false, "a room is missing from the map" }
    c: Sim
    sim_init(&c)
    defer sim_destroy(&c)
    if len(saved) == 0 || !sim_load(&c, saved[:]) { if ok { ok, why = false, "save did not load" } } else {
        for !c.rang && c.time <= TIME_LIMIT {
            inp, _ := auto_input(&c)
            sim_step(&c, inp)
            auto_advance(&c)
        }
        if ok && sim_hash(&c) != ha { ok, why = false, "save/load replay differs" }
    }
    fmt.printfln("METROID seed=%d rooms=%d/%d map=%d shrines=%d order=dash,double wall=%s bell=%s time=%.2fs doors=%d hash=%16x %s%s",
        seed, rooms_seen, len(Room_Id), explored_cells(&a), int(a.got[0]) + int(a.got[1]), a.broken[.Hall] ? "broken" : "intact",
        a.rang ? "rang" : "silent", a.time, a.doors_used, ha, ok ? "OK" : "FAIL ", why)
    return ok
}

explored_cells :: proc(s: ^Sim) -> int {
    n := 0
    for e in s.map_.explored { if e { n += 1 } }
    return n
}
