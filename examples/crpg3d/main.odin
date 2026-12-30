package crpg3d

// "Millbrook Road": a 3D party RPG sample on the engine's party rules
// (party_rules.odin), navmesh, perception and dialogue scripts. A party of
// four walks the village in real time (formation behind the leader on the
// navmesh), talks to Ilse and forces the shrine chest (dialogue scripts with
// d20 skill checks, advantage and disadvantage), then nears the bandit camp:
// once a bandit's sight cone holds them long enough the game drops into
// turns (initiative, a movement budget per turn on navmesh paths, d20
// attacks against armour, heals), and back to real time when the road is
// clear; the gate ends it. Realistic look: generated PBR surfaces, dusk sun
// and a campfire, cascaded shadows, sky, fog, grade.
//
//   crpg3d --seed N                headless autopilot to the end, invariants,
//                                  rerun hash, mid-fight save / load replay
//   crpg3d --seed N --shot F.ppm   one frame offscreen (SDL_VIDEODRIVER=offscreen)
//          [--at explore|talk|fight] [--size WxH] [--look NAME]
//          [--menu title|pause|settings|controls]
//   crpg3d [--seed N]              play in a window, title first; Esc menu
//
// Prints one CRPG3D line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Millbrook Road"
LOOK :: "templar_dusk"
MAX_STEPS :: 30000
SAVE_TURN :: 5 // fight turn of the headless save / load replay

// What was built in Studio's Level tab: the pieces and terrain of the scene the
// game was started with (docs/LEVEL-TOOLS.md). Empty without any.
studio_level: ve.Scene_Level

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot, look, at := "", LOOK, "fight"
    shot_menu := -1
    width, height := i32(1280), i32(720)
    headless := false
    args := os.args[1:]
    studio_level = ve.scene_level_load_args(os.args)
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        has := i + 1 < len(args)
        switch {
        case a == "--seed" && has: i += 1; seed = u64(num(args[i])); headless = true
        case a == "--shot" && has: i += 1; shot = args[i]
        case ve.render_settings_flag(a) && has: i += 1 // --gi / --refl / --quality / --scene: render_settings_load_args
        case a == "--menu" && has:
            i += 1
            page, ok := ve.game_menu_page_from_string(args[i])
            if !ok { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case a == "--at" && has: i += 1; at = args[i]
        case a == "--look" && has: i += 1; look = args[i]
        case a == "--play": headless = false
        case a == "--size" && has:
            i += 1
            if wh := strings.split(args[i], "x", context.temp_allocator); len(wh) == 2 {
                width, height = i32(num(wh[0])), i32(num(wh[1]))
            }
        case:
            fmt.eprintln("usage: crpg3d [--seed N] [--shot FILE.ppm [--at explore|talk|fight] [--size WxH] [--look NAME] [--menu title|pause|settings|controls]] [--play] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if len(shot) > 0 || !headless { os.exit(run_window(width, height, seed, shot, at, look, shot_menu) ? 0 : 1) }
    os.exit(headless_check(seed) ? 0 : 1)
}

run_to_end :: proc(s: ^Sim) {
    for !sim_done(s) && s.steps < MAX_STEPS { sim_step(s) }
}

headless_check :: proc(seed: u64) -> bool {
    a, b, c, d: Sim
    if !sim_init(&a, seed) { return false }
    defer sim_destroy(&a)
    modes := [3]int{} // explore steps, turns, transitions seen
    last := a.enc.mode
    for !sim_done(&a) && a.steps < MAX_STEPS {
        sim_step(&a)
        if a.enc.mode != last { modes[2] += 1; last = a.enc.mode }
    }
    sim_init(&b, seed); defer sim_destroy(&b)
    run_to_end(&b)
    rerun := sim_hash(&a) == sim_hash(&b)
    // save mid-fight, load into a fresh sim, play out
    sim_init(&c, seed); defer sim_destroy(&c)
    for !sim_done(&c) && c.steps < MAX_STEPS && !(c.enc.mode == .Turns && c.turns == SAVE_TURN) { sim_step(&c) }
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_write(&c, &w)
    sim_init(&d, seed); defer sim_destroy(&d)
    loaded := sim_load(&d, w.buf[:])
    run_to_end(&d)
    replay := loaded && sim_hash(&d) == sim_hash(&a)
    party := 0
    for m in a.party.members { if a.actors[m].alive { party += 1 } }
    used := 0
    for t in a.things { if t.used { used += 1 } }
    ok := sim_done(&a) && a.flags[.Done] == 1 && a.flags[.Quest] == 1 && a.enc.fights == 1 && modes[2] == 2 &&
        hostiles_left(&a) == 0 && used == len(a.things) && party > 0 && rerun && replay && len(a.bad) == 0 && len(d.bad) == 0
    fmt.printfln("CRPG3D seed=%d done=%v time=%.1fs fights=%d rounds=%d turns=%d attacks=%d hits=%d crits=%d heals=%d checks=%d passed=%d chest=%d reward=%d party_up=%d/4 hash=%x rerun_match=%v save_replay=%v%s",
        seed, a.flags[.Done] == 1, a.time, a.enc.fights, a.init.round, a.turns, a.attacks, a.hits, a.crits, a.heals, a.checks, a.passes,
        a.flags[.Chest], a.flags[.Reward], party, sim_hash(&a), rerun, replay, ok ? "" : " FAIL")
    for m in a.bad { fmt.eprintln("  invariant:", m) }
    for m in d.bad { fmt.eprintln("  invariant (after load):", m) }
    if !ok { for l in a.log[max(0, len(a.log) - 12):] { fmt.eprintln("  log:", l) } }
    return ok
}
