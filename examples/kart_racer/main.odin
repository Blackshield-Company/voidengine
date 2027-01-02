package kart_racer

// "Ridgeline Sprint": a 3D lap racer on the raycast vehicle (vehicle3d.odin:
// spring / damper suspension rays into the collision world, bicycle tyre
// model with grip saturation). You drive car 0 from pole against five AI
// drivers over three laps of a seeded closed track that crosses a hill:
// finish in the top three to win. A 3-2-1 countdown holds the grid; leave the
// tarmac or roll over for three seconds (or press reset) and the car is put
// back on the centre line. Laps count from progress along the centre line,
// so cutting a corner or driving backwards does not count.
//
//   kart_racer                        play in a window (Title, race, result, Play again)
//   kart_racer --seed N [--laps N] [--map FILE.bmp]
//                                     headless: six AI cars race twice (hash-identical,
//                                     every car finishes on the track), then the scripted
//                                     player check: Title -> Play -> a win -> Play again
//                                     -> a loss -> Title, twice, hash-identical; then the
//                                     local multiplayer check (two players, split screen)
//                                     and the sim car check (V on the title, manual gears: must win)
//   kart_racer --input-check [--seed N]   the scripted player check alone
//   kart_racer --shot FILE.ppm [--size WxH] [--menu title|pause|settings|controls]
//                                     [--result win|lose|draw] [--cam chase|bumper]
//                                     [--players 2-4] [--join]
//                                     one frame offscreen (SDL_VIDEODRIVER=offscreen);
//                                     --players N: a split-screen race, --join: the join screen,
//                                     --audio-debug: the 3D engine sounds' readout (also in a window)
//   kart_racer --car sim|kart             the player's car: the GT sim car (engine vehicle3d_sim:
//                                     manual gears, tyre slip, telemetry HUD; data/sim_car.json)
//                                     or the arcade kart (default); V on the title switches it
//   kart_racer --shot F --car sim --tyre-plot   the sim car's tyre curves drawn large
//
// Prints one RACE summary line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "Ridgeline Sprint"

start_sim := false // --car sim

// What was built in Studio's Level tab: the pieces and terrain of the scene the
// game was started with (docs/LEVEL-TOOLS.md). Empty without any.
studio_level: ve.Scene_Level

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed: u64 = 4
    laps := LAPS
    shot, map_path := "", ""
    shot_menu := -1
    shot_result := ve.Game_Outcome.None
    cam := 0
    players, join := 1, false
    width, height := i32(1280), i32(720)
    headless, only_input := false, false
    args := os.args[1:]
    studio_level = ve.scene_level_load_args(os.args)
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        has := i + 1 < len(args)
        switch {
        case a == "--seed" && has: i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case a == "--laps" && has: i += 1; v, _ := strconv.parse_int(args[i]); laps = max(v, 1)
        case a == "--shot" && has: i += 1; shot = args[i]
        case ve.render_settings_flag(a) && has: i += 1 // --gi / --refl / --quality / --scene: render_settings_load_args
        case a == "--map" && has: i += 1; map_path = args[i]
        case a == "--input-check": only_input = true
        case a == "--cam" && has: i += 1; cam = args[i] == "bumper" ? 1 : 0
        case a == "--players" && has: i += 1; v, _ := strconv.parse_int(args[i]); players = clamp(v, 1, MAX_HUMANS)
        case a == "--join": join = true
        case a == "--audio-debug": audio_debug = true
        case a == "--tyre-plot": tyre_plot = true
        case a == "--car" && has:
            i += 1
            if args[i] != "sim" && args[i] != "kart" { fmt.eprintln("--car: sim or kart"); os.exit(2) }
            start_sim = args[i] == "sim"
        case a == "--menu" && has:
            i += 1
            page, ok := ve.game_menu_page_from_string(args[i])
            if !ok { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case a == "--result" && has:
            i += 1
            o, ok := ve.game_outcome_from_string(args[i])
            if !ok { fmt.eprintln("--result: win, lose or draw"); os.exit(2) }
            shot_result = o
        case a == "--size" && has:
            i += 1
            if wh := strings.split(args[i], "x", context.temp_allocator); len(wh) == 2 {
                w, _ := strconv.parse_int(wh[0]); h, _ := strconv.parse_int(wh[1])
                width, height = i32(max(w, 64)), i32(max(h, 64))
            }
        case:
            fmt.eprintln("usage: kart_racer [--seed N] [--laps N] [--map FILE.bmp] [--input-check] [--shot FILE.ppm [--size WxH] [--menu title|pause|settings|controls] [--result win|lose|draw] [--cam chase|bumper] [--players 2-4] [--join] [--audio-debug] [--tyre-plot]] [--car sim|kart] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if only_input { os.exit(input_check_only(seed) ? 0 : 1) }
    if len(shot) > 0 {
        os.exit(run_window(width, height, seed, laps, Shot{path = shot, menu = shot_menu, result = shot_result, cam = cam, players = players, join = join}) ? 0 : 1)
    }
    if headless { os.exit(headless_check(seed, laps, map_path) ? 0 : 1) }
    run_window(width, height, seed, laps, {menu = -1})
}
