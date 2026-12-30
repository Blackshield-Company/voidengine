package flight

// "Skyline Rings": a flight starter on the engine's flight model
// (src/core/flight3d.odin). Valley run: take off from the runway and fly
// eight rings down a winding valley in order (arcade assist on; T flies the
// raw airframe). Orbit gates: a 6DOF craft through eight gates among rocks,
// 4,000 km out (floating origin). Win: through the finish ring. Lose: a
// crash or the time limit. C switches the chase and cockpit cameras.
//
//   flight                          play in a window: the title (V picks the course), then fly.
//   flight --seed N                 headless: the good pilot flies both courses (must win; the orbit
//                                   must rebase the floating origin), the bad pilot crashes in the
//                                   valley, invariants every step, every run twice for identical
//                                   hashes; then the scripted input check.
//   flight --input-check [--seed N] headless: only the scripted input check (valley win, Play again,
//                                   valley crash, Title, the course action, orbit win, Title).
//   flight --shot out.ppm [--size WxH] [--course valley|orbit] [--cam chase|cockpit] [--at SECONDS]
//          [--menu title|pause|settings|controls] [--result win|lose]
//          [--sky dawn|noon|dusk|night|HOUR] [--weather clear|cloudy|rain|storm|snow|fog]
//                                   one frame offscreen (SDL_VIDEODRIVER=offscreen)
//   flight --daynight [--sky H] [--weather W]  in a window: the valley under a running clock and weather (sky.odin)
// Prints one FLIGHT line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Skyline Rings"

Shot :: struct {
    path:   string,
    course: Course,
    cam:    Cam_Mode,
    at:     f32,
    menu:   int,
    result: ve.Game_Outcome,
    // genre Phase 5: day-night and weather over the valley (sky.odin)
    sky_hour: f32, // -1: the course look as before
    weather:  int, // -1: clear for a shot, the weather machine with --daynight
    daynight: bool,
}

input_check_line :: proc(seed: u64) -> (ok: bool, line: string) {
    a := input_check(seed)
    b := input_check(seed)
    ok = a.ok && b.ok && a.hash == b.hash
    why := a.why
    if a.ok && !b.ok { why = b.why }
    if a.ok && b.ok && a.hash != b.hash { why = "input check rerun differs" }
    line = fmt.tprintf("input_check=%s,%s,%s rings=%d,%d,%d restarts=%d frames=%d play_hash=%x rerun_match=%v%s%s",
        ve.game_outcome_name(a.outcomes[0]), ve.game_outcome_name(a.outcomes[1]), ve.game_outcome_name(a.outcomes[2]),
        a.rings[0], a.rings[1], a.rings[2], a.restarts, a.frames, a.hash, a.hash == b.hash, len(why) > 0 ? " why=" : "", why)
    return
}

run_headless :: proc(seed: u64) -> bool {
    why := ""
    runs: [3]Run
    names := [3]string{"valley", "orbit", "valley_bad"}
    for k in 0 ..< 3 {
        course := k == 1 ? Course.Orbit : Course.Valley
        a := fly_run(seed, course, k < 2)
        b := fly_run(seed, course, k < 2)
        runs[k] = a
        if why != "" { continue }
        switch {
        case k < 2 && a.outcome != .Win: why = fmt.tprintf("%s: the good pilot did not win (%s, rings %d)", names[k], a.why, a.rings)
        case k == 2 && (a.outcome != .Lose || a.why == "out of time"): why = fmt.tprintf("%s: the bad pilot did not crash (%s)", names[k], a.why)
        case k == 1 && a.rebases == 0: why = "orbit: the floating origin never rebased"
        case a.hash != b.hash: why = fmt.tprintf("%s: rerun differs", names[k])
        }
    }
    iok, iline := input_check_line(seed)
    if why == "" && !iok { why = "input check" }
    ok := why == ""
    fmt.printfln("FLIGHT seed=%d valley=%s,%.1fs,rings=%d,top=%.0fkmh,step_us=%.1f orbit=%s,%.1fs,gates=%d,rebases=%d,step_us=%.1f bad=%s(%s) %s %s%s",
        seed, ve.game_outcome_name(runs[0].outcome), runs[0].time, runs[0].rings, runs[0].top * 3.6, runs[0].step_us,
        ve.game_outcome_name(runs[1].outcome), runs[1].time, runs[1].rings, runs[1].rebases, runs[1].step_us,
        ve.game_outcome_name(runs[2].outcome), runs[2].why, iline, ok ? "OK" : "FAIL ", ok ? "" : why)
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
    shot := Shot{at = -1, menu = -1, sky_hour = -1, weather = -1}
    course := Course.Valley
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
        case args[i] == "--course" && has:
            i += 1
            switch args[i] {
            case "valley": course = .Valley
            case "orbit": course = .Orbit
            case: fmt.eprintln("--course: valley or orbit"); os.exit(2)
            }
        case args[i] == "--cam" && has:
            i += 1
            switch args[i] {
            case "chase": shot.cam = .Chase
            case "cockpit": shot.cam = .Cockpit
            case: fmt.eprintln("--cam: chase or cockpit"); os.exit(2)
            }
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
        case args[i] == "--sky" && has:
            i += 1
            h, ok := sky_hour_from_string(args[i])
            if !ok {
                v, vok := strconv.parse_f32(args[i])
                if !vok || v < 0 || v >= 24 { fmt.eprintln("--sky: dawn, noon, dusk, night or an hour 0..24"); os.exit(2) }
                h = v
            }
            shot.sky_hour = h
        case args[i] == "--weather" && has:
            i += 1
            shot.weather = -1
            for name, k in ve.WEATHER_NAMES { if strings.equal_fold(name, args[i]) { shot.weather = int(k) } }
            if shot.weather < 0 { fmt.eprintln("--weather: clear, cloudy, rain, storm, snow or fog"); os.exit(2) }
        case args[i] == "--daynight": shot.daynight = true
        case args[i] == "--size" && has:
            i += 1
            parts := strings.split(args[i], "x", context.temp_allocator)
            if len(parts) == 2 {
                w, _ := strconv.parse_int(parts[0]); h, _ := strconv.parse_int(parts[1])
                width, height = i32(w), i32(h)
            }
        case:
            fmt.eprintln("usage: flight [--seed N] [--input-check] [--shot FILE.ppm [--size WxH] [--course valley|orbit] [--cam chase|cockpit] [--at SECONDS] [--menu title|pause|settings|controls] [--result win|lose] [--sky dawn|noon|dusk|night|HOUR] [--weather W]] [--daynight] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    shot.course = course
    if only_input {
        ok, line := input_check_line(seed)
        fmt.printfln("FLIGHT seed=%d %s %s", seed, line, ok ? "OK" : "FAIL")
        os.exit(ok ? 0 : 1)
    }
    if len(shot.path) > 0 || !headless {
        run_window(width, height, seed, shot)
        os.exit(0)
    }
    os.exit(run_headless(seed) ? 0 : 1)
}
