package castaway

// "Castaway": a survival crafting starter on the engine's open-world stack
// (docs/OPEN-WORLD.md): an island streamed round you (world_stream.odin,
// gl3d_world.odin) under a running clock and weather (env_time.odin,
// env_weather.odin). Gather wood, stone and berries from the island itself
// (taken props are per-cell edits), craft with recipes (craft.odin), keep
// fed and warm, build a shelter and a campfire (placed as world props, kept
// in the island's save). Win: three nights survived with a shelter. Lose:
// starved, or the cold of nights and storms away from shelter and fire.
//
//   castaway                          play in a window: the title (C continues the saved island), then survive.
//   castaway --seed N                 headless: the good pilot lasts three nights (must win, across
//                                     rebases), the bad pilot stands on the beach (must lose), the
//                                     island check (save, load, unload / reload: the camp and the felled
//                                     trees stay), every run twice for identical hashes; then the input check.
//   castaway --input-check [--seed N] headless: only the scripted input check.
//   castaway --shot out.ppm [--size WxH] [--at SECONDS] [--hour H] [--weather W]
//            [--menu title|pause|settings|controls] [--result win|lose]
//                                     one frame offscreen (SDL_VIDEODRIVER=offscreen)
// Prints one CASTAWAY line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Castaway"

Shot :: struct {
    path:    string,
    at:      f32,
    hour:    f32, // -1: as played
    weather: int, // -1: as played
    menu:    int,
    result:  ve.Game_Outcome,
}

input_check_line :: proc(seed: u64) -> (ok: bool, line: string) {
    a := input_check(seed)
    b := input_check(seed)
    ok = a.ok && b.ok && a.hash == b.hash
    why := a.why
    if a.ok && !b.ok { why = b.why }
    if a.ok && b.ok && a.hash != b.hash { why = "input check rerun differs" }
    line = fmt.tprintf("input_check=%s,%s nights=%d,%d saves=%d restarts=%d frames=%d play_hash=%x rerun_match=%v%s%s",
        ve.game_outcome_name(a.outcomes[0]), ve.game_outcome_name(a.outcomes[1]), a.nights[0], a.nights[1], a.saves, a.restarts, a.frames, a.hash, a.hash == b.hash,
        len(why) > 0 ? " why=" : "", why)
    return
}

run_headless :: proc(seed: u64) -> bool {
    why := ""
    good := play_run(seed, true)
    good2 := play_run(seed, true)
    bad := play_run(seed, false)
    bad2 := play_run(seed, false)
    isl := island_check(seed)
    switch {
    case good.outcome != .Win: why = fmt.tprintf("the good pilot was not rescued (%s, nights %d)", good.why, good.nights)
    case bad.outcome != .Lose: why = "the bad pilot did not lose"
    case good.hash != good2.hash || bad.hash != bad2.hash: why = fmt.tprintf("rerun differs (good %x %x, bad %x %x)", good.hash, good2.hash, bad.hash, bad2.hash)
    case !isl.ok: why = isl.why
    }
    iok, iline := input_check_line(seed)
    if why == "" && !iok { why = "input check" }
    ok := why == ""
    fmt.printfln("CASTAWAY seed=%d good=%s,%.0fs,nights=%d,built=%d,gathered=%d,hp=%.0f,hunger=%.0f,rebases=%d,primes=%d,step_us=%.1f bad=%s(%s,%.0fs) island=%s,save=%dB/%.0fus,load=%.1fms %s %s%s",
        seed, ve.game_outcome_name(good.outcome), good.time, good.nights, good.built, good.gathered, good.hp, good.hunger, good.rebases, good.primes, good.step_us,
        ve.game_outcome_name(bad.outcome), bad.why, bad.time, isl.ok ? "ok" : "FAIL", isl.save_bytes, isl.save_us, isl.load_ms, iline, ok ? "OK" : "FAIL ", ok ? "" : why)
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
    shot := Shot{at = -1, hour = -1, weather = -1, menu = -1}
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
        case args[i] == "--hour" && has:
            i += 1
            v, ok := strconv.parse_f32(args[i])
            if !ok || v < 0 || v >= 24 { fmt.eprintln("--hour: 0..24"); os.exit(2) }
            shot.hour = v
        case args[i] == "--weather" && has:
            i += 1
            for name, k in ve.WEATHER_NAMES { if strings.equal_fold(name, args[i]) { shot.weather = int(k) } }
            if shot.weather < 0 { fmt.eprintln("--weather: clear, cloudy, rain, storm, snow or fog"); os.exit(2) }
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
            fmt.eprintln("usage: castaway [--seed N] [--input-check] [--shot FILE.ppm [--size WxH] [--at SECONDS] [--hour H] [--weather W] [--menu title|pause|settings|controls] [--result win|lose]] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if only_input {
        ok, line := input_check_line(seed)
        fmt.printfln("CASTAWAY seed=%d %s %s", seed, line, ok ? "OK" : "FAIL")
        os.exit(ok ? 0 : 1)
    }
    if len(shot.path) > 0 || !headless {
        run_window(width, height, seed, shot)
        os.exit(0)
    }
    os.exit(run_headless(seed) ? 0 : 1)
}
