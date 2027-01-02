package modkit

// "Wisp Keep": a mod kit starter. A small wave game whose numbers live in
// data/game.json and whose rules can be extended by runtime mods (the
// engine's mod.odin and script.odin, docs/MODDING.md). It ships with one
// example mod, mods/ember_rules: a data patch (faster, hotter wisps, a fifth
// wave, a longer reach) and a script (every fifth kill heals, an ember brute
// joins every second wave). Copy it to start your own.
//
//   modkit                          play in a window: the title, then play (mods from mods/ beside the sources).
//   modkit --seed N                 headless: the good pilot must hold the keep and the bad pilot must be
//                                   overrun, with the example mod and without mods, every run twice for
//                                   identical hashes; the mod check (found, patched, scripted, nothing
//                                   reported); then the input check.
//   modkit --input-check [--seed N] headless: only the scripted input check.
//   modkit --mods DIR               the mods folder (default: mods/ beside the sources)
//   modkit --no-mods                play the game as shipped
//   modkit --shot out.ppm [--size WxH] [--at SECONDS] [--view mods] [--menu title|pause|settings|controls] [--result win|lose]
//                                   one frame offscreen (SDL_VIDEODRIVER=offscreen); --view mods shows the mods panel
// Prints one KEEP line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Wisp Keep"

Shot :: struct {
    path:   string,
    at:     f32,
    menu:   int,
    result: ve.Game_Outcome,
    view:   string, // "mods": the mods panel over a round with the example mod's rule on screen
}

run_headless :: proc(seed: u64, mods_dir: string) -> bool {
    why := ""
    good := play_run(seed, true, mods_dir)
    good2 := play_run(seed, true, mods_dir)
    bad := play_run(seed, false, mods_dir)
    bad2 := play_run(seed, false, mods_dir)
    plain := play_run(seed, true, "")
    plain_bad := play_run(seed, false, "")
    mc := Mod_Check{ok = true}
    if len(mods_dir) > 0 { mc = mod_check(seed, mods_dir) }
    switch {
    case good.outcome != .Win: why = fmt.tprintf("the good pilot did not hold the keep (%s at %.0f s, wave %d)", good.why, good.time, good.wave)
    case bad.outcome != .Lose || bad.why != "overrun": why = fmt.tprintf("the bad pilot was not overrun (%s)", bad.why)
    case plain.outcome != .Win: why = fmt.tprintf("without mods the good pilot did not hold the keep (%s, wave %d)", plain.why, plain.wave)
    case plain_bad.outcome != .Lose: why = "without mods the bad pilot was not overrun"
    case good.hash != good2.hash || bad.hash != bad2.hash: why = "rerun differs"
    case !mc.ok: why = fmt.tprintf("mod check: %s", mc.why)
    case len(mods_dir) > 0 && (good.heal <= 0 || good.spawns == 0): why = "the example mod's rule never fired (no heal or no scripted brute)"
    case good.errors > 0: why = "a script reported errors"
    case good.waves == plain.waves && len(mods_dir) > 0: why = "the mod did not change the waves"
    }
    iok, iline := input_check_line(seed, mods_dir)
    if why == "" && !iok { why = "input check" }
    ok := why == ""
    fmt.printfln("KEEP seed=%d good=%s(%s),%.1fs,hp=%.0f,kills=%d,waves=%d,healed=%.0f,mod_spawns=%d,script_peak=%d,step_us=%.1f bad=%s(%s,%.0fs) plain=%s,%d/%d,%.1fs mods=%d/%d,scripts=%d,load_us=%.0f,%s %s %s%s",
        seed, ve.game_outcome_name(good.outcome), good.why, good.time, good.hp, good.kills, good.waves, good.heal, good.spawns, good.peak, good.step_us,
        ve.game_outcome_name(bad.outcome), bad.why, bad.time, ve.game_outcome_name(plain.outcome), plain.wave, plain.waves, plain.time,
        mc.active, mc.found, mc.scripts, mc.load_us, mc.ok ? "ok" : "FAIL", iline, ok ? "OK" : "FAIL ", ok ? "" : why)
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
    mods_dir := mods_dir_default()
    width, height: i32 = 1280, 720
    args := os.args
    studio_level = ve.scene_level_load_args(os.args)
    for i := 1; i < len(args); i += 1 {
        has := i + 1 < len(args)
        switch {
        case args[i] == "--input-check": only_input = true
        case args[i] == "--no-mods": mods_dir = ""
        case args[i] == "--mods" && has: i += 1; mods_dir = args[i]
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
            fmt.eprintln("usage: modkit [--seed N] [--input-check] [--mods DIR | --no-mods] [--shot FILE.ppm [--size WxH] [--at SECONDS] [--view mods] [--menu title|pause|settings|controls] [--result win|lose]] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    mods_dir = strings.clone(mods_dir)
    if only_input {
        ok, line := input_check_line(seed, mods_dir)
        fmt.printfln("KEEP seed=%d %s %s", seed, line, ok ? "OK" : "FAIL")
        os.exit(ok ? 0 : 1)
    }
    if len(shot.path) > 0 || !headless {
        run_window(width, height, seed, shot, mods_dir)
        os.exit(0)
    }
    os.exit(run_headless(seed, mods_dir) ? 0 : 1)
}
