package futsal

// "Boardside Five": five-a-side indoor football (sports starter). You play
// the Reds: the team-mate nearest the ball is yours (or the one you switch
// to); everyone else follows the team AI. One period of 4:00 game time; most
// goals at full time wins, level is a draw. Kick-off after every goal.
// Engine systems: rigid3d (the ball), crowd (players), the shared menus,
// round flow and result screen (game_menu, game_flow), gl3d (PBR, shadows,
// sky, grade), ui, game_sfx.
//
//   futsal                           play in a window: Title, then the match
//   futsal --seed N [--seconds N] [--map FILE.bmp]
//                                    headless: the AI-vs-AI match twice (rerun
//                                    hash-identical, the ball never leaves the
//                                    arena or sinks) and the scripted input
//                                    check (a won and a lost match through the
//                                    real controls, Play again, back to Title)
//   futsal --input-check [--seed N]  headless: the input check alone
//   futsal --shot FILE.ppm [--size WxH] [--menu title|pause|settings|controls]
//          [--result win|lose|draw]  one frame offscreen (SDL_VIDEODRIVER=offscreen)
//
// Prints one FUTSAL line; exit code 1 on a broken invariant.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import ve "voidengine:core"

TITLE :: "Boardside Five"

// What was built in Studio's Level tab: the pieces and terrain of the scene the
// game was started with (docs/LEVEL-TOOLS.md). Empty without any.
studio_level: ve.Scene_Level

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed: u64 = 1
    seconds := 240
    shot, map_path := "", ""
    shot_menu := -1
    shot_result := ve.Game_Outcome.None
    width, height := i32(1280), i32(720)
    headless, only_input := false, false
    args := os.args
    studio_level = ve.scene_level_load_args(os.args)
    for i := 1; i < len(args); i += 1 {
        a := args[i]
        has := i + 1 < len(args)
        switch {
        case a == "--seed" && has: i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case a == "--seconds" && has: i += 1; v, _ := strconv.parse_int(args[i]); seconds = max(v, 1); headless = true
        case a == "--input-check": only_input = true
        case a == "--shot" && has: i += 1; shot = args[i]
        case ve.render_settings_flag(a) && has: i += 1 // --gi / --refl / --quality / --scene: render_settings_load_args
        case a == "--map" && has: i += 1; map_path = args[i]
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
            fmt.eprintln("usage: futsal [--seed N] [--seconds N] [--map FILE.bmp] [--input-check] [--shot FILE.ppm [--size WxH] [--menu title|pause|settings|controls] [--result win|lose|draw]] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE]")
            os.exit(2)
        }
    }
    if len(shot) > 0 { os.exit(run_window(width, height, seed, shot, shot_menu, shot_result) ? 0 : 1) }
    if only_input {
        start := time.now()
        a := input_check(seed)
        b := input_check(seed)
        ok := a.ok && a.hash == b.hash
        fmt.printfln("FUTSAL seed=%d %s rerun_match=%v (%.1f s) %s%s", seed, input_line(&a), a.hash == b.hash,
            time.duration_seconds(time.since(start)), ok ? "OK" : "FAIL ", ok ? "" : a.why)
        os.exit(ok ? 0 : 1)
    }
    if headless || len(map_path) > 0 {
        os.exit(headless_check(seed, seconds, map_path) ? 0 : 1)
    }
    run_window(width, height, seed, "", -1, .None)
}

input_line :: proc(c: ^Input_Check) -> string {
    names := make([dynamic]string, context.temp_allocator)
    for i in 0 ..< c.nout { append(&names, ve.game_outcome_name(c.outcomes[i])) }
    return fmt.tprintf("input_check=%s scores=%d-%d,%d-%d restarts=%d titles=%d frames=%d",
        strings.join(names[:], ",", context.temp_allocator), c.scores[0][0], c.scores[0][1], c.scores[1][0], c.scores[1][1], c.restarts, c.titles, c.frames)
}

headless_check :: proc(seed: u64, seconds: int, map_path: string) -> bool {
    start := time.now()
    ai := ai_check(seed, seconds)
    m := ai.m
    defer { match_destroy(m); free(m) }
    a := input_check(seed)
    b := input_check(seed)
    in_ok := a.ok && a.hash == b.hash
    if !a.ok { fmt.eprintln("input check:", a.why) }
    if a.hash != b.hash { fmt.eprintln("input check: rerun differs") }
    saved := true
    if len(map_path) > 0 { saved = render_map(m, ai.rerun, map_path) }
    ok := ai.ok && in_ok && saved
    tot := max(m.poss[0] + m.poss[1], 1e-3)
    fmt.printfln("FUTSAL seed=%d time=%ds score=%d-%d shots=%d/%d passes=%d/%d turnovers=%d/%d possession=%d/%d ball_min_y=%.3f out=%.2f hash=%x rerun_match=%v %s input_rerun=%v (%.1f s) %s",
        seed, seconds, m.score[0], m.score[1], m.shots[0], m.shots[1], m.passes[0], m.passes[1], m.turnovers[0], m.turnovers[1],
        int(100 * m.poss[0] / tot), int(100 * m.poss[1] / tot), m.min_y, m.max_out, ai.hash, ai.rerun, input_line(&a), a.hash == b.hash,
        time.duration_seconds(time.since(start)), ok ? "OK" : "FAIL")
    return ok
}
