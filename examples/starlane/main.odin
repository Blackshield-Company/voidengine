package starlane

// "Starlane": a space trading starter on the engine's 6DOF flight code
// (flight3d.odin: space mode with flight assist, fly_space_steer, docking
// ports) and market kit (trade.odin). Three stations about 200 km apart,
// 300,000 km out from the world's origin: a floating origin keeps the ship's
// numbers small. Cruise between them, dock (by hand or with the docking
// computer), buy what a station makes and sell it where it is wanted. Win: pay
// off the ship. Lose: break the hull, run dry far out, or run out of time.
//
//   starlane                          play in a window: the title, then trade.
//   starlane --seed N                 headless: the good pilot trades until the ship is paid off
//                                     (must win, dock four times and rebase the floating origin),
//                                     the bad pilot rams a station (must lose), invariants every
//                                     step, every run twice for identical hashes; then the input check.
//   starlane --input-check [--seed N] headless: only the scripted input check.
//   starlane --shot out.ppm [--size WxH] [--at SECONDS] [--menu title|pause|settings|controls] [--result win|lose]
//                                     one frame offscreen (SDL_VIDEODRIVER=offscreen)
// Prints one STARLANE line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Starlane"

Shot :: struct {
    path:   string,
    at:     f32,
    menu:   int,
    result: ve.Game_Outcome,
}

input_check_line :: proc(seed: u64) -> (ok: bool, line: string) {
    a := input_check(seed)
    b := input_check(seed)
    ok = a.ok && b.ok && a.hash == b.hash
    why := a.why
    if a.ok && !b.ok { why = b.why }
    if a.ok && b.ok && a.hash != b.hash { why = "input check rerun differs" }
    line = fmt.tprintf("input_check=%s,%s credits=%d,%d restarts=%d frames=%d play_hash=%x rerun_match=%v%s%s",
        ve.game_outcome_name(a.outcomes[0]), ve.game_outcome_name(a.outcomes[1]), a.credits[0], a.credits[1], a.restarts, a.frames, a.hash, a.hash == b.hash,
        len(why) > 0 ? " why=" : "", why)
    return
}

run_headless :: proc(seed: u64) -> bool {
    why := ""
    good := play_run(seed, true)
    good2 := play_run(seed, true)
    bad := play_run(seed, false)
    bad2 := play_run(seed, false)
    switch {
    case good.outcome != .Win: why = fmt.tprintf("the good pilot did not win (%s, credits %d at %.0f s)", good.why, good.credits, good.time)
    case good.docks < 4: why = "the good pilot docked fewer than four times"
    case good.rebases == 0: why = "the floating origin never rebased"
    case bad.outcome != .Lose || bad.why != "hull breached": why = fmt.tprintf("the bad pilot did not break the hull (%s)", bad.why)
    case good.hash != good2.hash || bad.hash != bad2.hash: why = fmt.tprintf("rerun differs (%x %x, %x %x)", good.hash, good2.hash, bad.hash, bad2.hash)
    }
    iok, iline := input_check_line(seed)
    if why == "" && !iok { why = "input check" }
    ok := why == ""
    fmt.printfln("STARLANE seed=%d good=%s,%.1fs,credits=%d,docks=%d,trades=%d,km=%.0f,top=%.0fm/s,hull=%.0f,rebases=%d,step_us=%.1f bad=%s(%s,%.1fs) %s %s%s",
        seed, ve.game_outcome_name(good.outcome), good.time, good.credits, good.docks, good.trades, good.km, good.top, good.hull, good.rebases, good.step_us,
        ve.game_outcome_name(bad.outcome), bad.why, bad.time, iline, ok ? "OK" : "FAIL ", ok ? "" : why)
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
            fmt.eprintln("usage: starlane [--seed N] [--input-check] [--shot FILE.ppm [--size WxH] [--at SECONDS] [--menu title|pause|settings|controls] [--result win|lose]] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if only_input {
        ok, line := input_check_line(seed)
        fmt.printfln("STARLANE seed=%d %s %s", seed, line, ok ? "OK" : "FAIL")
        os.exit(ok ? 0 : 1)
    }
    if len(shot.path) > 0 || !headless {
        run_window(width, height, seed, shot)
        os.exit(0)
    }
    os.exit(run_headless(seed) ? 0 : 1)
}
