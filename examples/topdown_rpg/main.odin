package topdown_rpg

// Top-down action / RPG starter (2D genre kit): a hero in a torch-lit cellar
// talks to the warden, fights slimes (melee, knockback, dash), takes the key
// the last slime drops, opens the iron door and leaves by the stairs.
// Engine systems: topdown2d.odin (mover, dash, knockback, facing, melee box,
// seek on A*), collision2d (tiles), pathfind (nav grid), gameplay (health,
// attack timeline), light2d (torches with wall shadows), post2d (bloom +
// grade), particles (sparks, dust), ui (hearts, key, dialogue box, menus),
// save, audio (a mixer with generated effects and a drone), settings and
// rebinding (menus.odin: title, pause, settings and controls pages).
//
//   topdown_rpg                       play in a window: title menu first; WASD / arrows / stick, J attack,
//                                     Space dash, E talk, F5 save, F9 load, F7 post, F8 lights,
//                                     Esc pause menu (settings, controls, quit)
//   topdown_rpg --seed N [--steps N]  headless: the autopilot plays it; checks nobody is ever inside a
//                                     wall, the run finishes (talk, all slimes, key, door, exit), a rerun
//                                     is hash-identical and a mid-run save/load replays to the same end
//                                     (no window, no audio)
//   topdown_rpg --shot out.bmp [--at start|fight|door] [--menu title|pause|settings|controls]
//               [--post LOOK|off] [--lights on|off]
//                                     render one frame offscreen (software renderer), optionally a menu page;
//                                     bare --menu means pause and --controls means --menu controls
// Prints one TOPDOWN summary line; exit code 1 if an invariant broke.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Cellar Key"
APP_ID :: "topdown_rpg" // window app id, report name and per-user data folder (saves, settings)
VIEW_W, VIEW_H :: 480, 270

post_look := "templar_dusk"
lights_on := true

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start(APP_ID) { return }
    seed := u64(1)
    steps := 60 * 120
    shot, at := "", "fight"
    shot_menu := -1
    headless := false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--steps" && i + 1 < len(args): i += 1; steps, _ = strconv.parse_int(args[i]); headless = true
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args): i += 1; at = args[i]
        case args[i] == "--post" && i + 1 < len(args): i += 1; post_look = args[i]
        case args[i] == "--lights" && i + 1 < len(args): i += 1; lights_on = args[i] != "off"
        case args[i] == "--menu":
            shot_menu = int(Page.Pause) // flag-only form, same as the 2D template
            if i + 1 < len(args) && !strings.has_prefix(args[i + 1], "--") {
                page, parsed := ve.game_menu_page_from_string(args[i + 1])
                if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
                shot_menu = int(page)
                i += 1
            }
        case args[i] == "--controls":
            shot_menu = int(Page.Controls)
        case:
            fmt.eprintln("usage: topdown_rpg [--seed N] [--steps N] [--shot FILE.bmp [--at start|fight|door] [--menu [title|pause|settings|controls]|--controls]] [--post LOOK|off] [--lights on|off]")
            os.exit(2)
        }
    }
    ok := true
    if headless { ok = run_headless(seed, steps) }
    if len(shot) > 0 { ok = render_shot(shot, at, seed, shot_menu) && ok }
    if !headless && len(shot) == 0 { run_window(seed) }
    os.exit(ok ? 0 : 1)
}

run_headless :: proc(seed: u64, steps: int) -> bool {
    run :: proc(seed: u64, steps: int, save_at: int, save: ^[dynamic]u8) -> (s: Sim, why: string) {
        sim_init(&s, seed)
        for i in 0 ..< steps {
            if i == save_at {
                w: ve.Ser_Writer
                sim_save(&s, &w)
                append(save, ..w.buf[:])
                ve.ser_writer_destroy(&w)
            }
            in_ := autopilot(&s)
            sim_step(&s, in_)
            if ok, w := sim_check(&s); !ok { return s, w }
            if s.done { break }
        }
        return s, ""
    }
    saved: [dynamic]u8
    defer delete(saved)
    a, why := run(seed, steps, 300, &saved) // save mid-fight
    defer sim_destroy(&a)
    b, _ := run(seed, steps, -1, nil)
    defer sim_destroy(&b)
    ok := why == ""
    if !a.done && ok { ok, why = false, "did not finish" }
    if a.talked == false || a.kills != len(a.slimes) || a.key_state != 3 { ok = false; if why == "" { why = "objectives missing" } }
    ha, hb := sim_hash(&a), sim_hash(&b)
    if ha != hb { ok = false; if why == "" { why = "rerun differs" } }
    // save/load: a fresh sim loads the save taken at step 300 and plays on
    c: Sim
    sim_init(&c, seed)
    defer sim_destroy(&c)
    if len(saved) == 0 || !sim_load(&c, saved[:]) { ok = false; if why == "" { why = "save did not load" } } else {
        for c.steps < steps && !c.done { sim_step(&c, autopilot(&c)) }
        if sim_hash(&c) != ha { ok = false; if why == "" { why = "save/load replay differs" } }
    }
    fmt.printfln("TOPDOWN seed=%d steps=%d (%.1f s) kills=%d/%d hp=%.0f/%.0f hits_taken=%d dashes=%d key=%d exit=%v hash=%16x %s%s",
        seed, a.steps, f32(a.steps) * STEP, a.kills, len(a.slimes), a.hero.hp.hp, a.hero.hp.max_hp, a.hero.hp.hits_taken,
        a.hero.mover.dashes, a.key_state, a.done, ha, ok ? "OK" : "FAIL ", why)
    return ok
}
