package wreckyard

// "Wreckyard": a destructible vehicle arena starter on the engine's raycast
// vehicle (vehicle3d.odin) and breakable structures (fracture3d.odin,
// docs/DESTRUCTION.md): four cars in a walled yard of brick walls and
// concrete pillars that break into pieces, fall when nothing holds them up
// and lie about as debris the cars shove aside. Ram the others nose first;
// last car standing wins.
//
//   wreckyard                          play in a window: the title, then play.
//   wreckyard --seed N                 headless: the good pilot must be the last car standing, the bad
//                                      pilot drives into the barrier until it is a wreck (must lose),
//                                      invariants every step, every run twice for identical hashes; the
//                                      break check (a wall's base knocked out the same way twice breaks the same
//                                      way, the support graph lets go of the rest); then the input check.
//   wreckyard --input-check [--seed N] headless: only the scripted input check.
//   wreckyard --shot out.ppm [--size WxH] [--at SECONDS] [--view fracture] [--menu title|pause|settings|controls] [--result win|lose]
//                                      one frame offscreen (SDL_VIDEODRIVER=offscreen)
// Prints one WRECK line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Wreckyard"

Shot :: struct {
    path:   string,
    at:     f32,
    menu:   int,
    result: ve.Game_Outcome,
    view:   string, // "fracture": a wall the moment a car smashes through it
}

run_headless :: proc(seed: u64) -> bool {
    why := ""
    good := play_run(seed, true)
    good2 := play_run(seed, true)
    bad := play_run(seed, false)
    bad2 := play_run(seed, false)
    bc := break_check(seed)
    switch {
    case good.outcome != .Win: why = fmt.tprintf("the good pilot did not win (%s at %.0f s)", good.why, good.time)
    case good.smashed == 0 && good.breaks == 0: why = "nothing was smashed"
    case bad.outcome != .Lose || bad.why != "wrecked": why = fmt.tprintf("the bad pilot was not wrecked (%s)", bad.why)
    case good.hash != good2.hash || bad.hash != bad2.hash: why = "rerun differs"
    case !bc.ok: why = fmt.tprintf("break check: %s", bc.why)
    }
    iok, iline := input_check_line(seed)
    if why == "" && !iok { why = "input check" }
    ok := why == ""
    fmt.printfln("WRECK seed=%d good=%s(%s),%.1fs,hp=%.0f,dealt=%.0f,smashed=%d,breaks=%d,falls=%d,debris_peak=%d,evicted=%d,hits=%d,step_us=%.1f bad=%s(%s,%.0fs) break=%s,%d,%d %s %s%s",
        seed, ve.game_outcome_name(good.outcome), good.why, good.time, good.hp, good.dealt, good.smashed, good.breaks, good.falls, good.peak, good.evicted, good.hits, good.step_us,
        ve.game_outcome_name(bad.outcome), bad.why, bad.time, bc.ok ? "ok" : "FAIL", bc.broke, bc.fell, iline, ok ? "OK" : "FAIL ", ok ? "" : why)
    return ok
}

// What was built in Studio's Level tab: the pieces and terrain of the scene the
// game was started with (docs/LEVEL-TOOLS.md). Empty without any.
studio_level: ve.Scene_Level

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    only_input, headless := false, false
    seed := u64(1)
    shot := Shot{at = -1, menu = -1}
    width, height: i32 = 1280, 720
    args := os.args
    studio_level = ve.scene_level_load_args(os.args)
    for i := 1; i < len(args); i += 1 {
        has := i + 1 < len(args)
        switch {
        case args[i] == "--input-check": only_input = true
        case args[i] == "--seed" && has: i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--shot" && has: i += 1; shot.path = args[i]
        case ve.render_settings_flag(args[i]) && has: i += 1 // --gi / --refl / --quality / --scene: render_settings_load_args
        case args[i] == "--at" && has: i += 1; v, _ := strconv.parse_f32(args[i]); shot.at = max(v, 0)
        case args[i] == "--view" && has: i += 1; shot.view = args[i]
        case args[i] == "--menu" && has:
            i += 1
            page, ok := ve.game_menu_page_from_string(args[i])
            if !ok { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot.menu = int(page)
        case args[i] == "--result" && has:
            i += 1
            o, ok := ve.game_outcome_from_string(args[i])
            if !ok || o == .Draw { fmt.eprintln("--result: win or lose"); os.exit(2) }
            shot.result = o
        case args[i] == "--size" && has:
            i += 1
            parts := strings.split(args[i], "x", context.temp_allocator)
            if len(parts) == 2 {
                w, _ := strconv.parse_int(parts[0]); h, _ := strconv.parse_int(parts[1])
                width, height = i32(w), i32(h)
            }
        case:
            fmt.eprintln("usage: wreckyard [--seed N] [--input-check] [--shot FILE.ppm [--size WxH] [--at SECONDS] [--view fracture] [--menu title|pause|settings|controls] [--result win|lose]] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if only_input {
        ok, line := input_check_line(seed)
        fmt.printfln("WRECK seed=%d %s %s", seed, line, ok ? "OK" : "FAIL")
        os.exit(ok ? 0 : 1)
    }
    if len(shot.path) > 0 || !headless {
        run_window(width, height, seed, shot)
        os.exit(0)
    }
    os.exit(run_headless(seed) ? 0 : 1)
}
