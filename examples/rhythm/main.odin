package rhythm

// Rhythm starter: four lanes, one generated song (a count-in, then a synth
// pulse at 120 BPM) and its chart in data/chart.json. Starter: tools/new-game.sh
// --kind rhythm.
//
//   rhythm                         play in a window: D F J K (or the arrows, or the pad) on the notes as
//                                  they reach the line; hold the long ones. Esc / pad Start pauses.
//                                  Settings -> Calibrate timing sets your audio and video offsets.
//   rhythm --seed N                headless: the scripted checks (check.odin); prints one RHYTHM line
//   rhythm --seed N --shot out.bmp [--view title|play|results|calibration] [--menu title|pause|settings|controls]
//                                  one frame rendered offscreen
//
// Timing is read from the audio stream's sample clock (ve.Audio_Stream), with
// presses stamped by their input events; see docs/RHYTHM.md.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

game: Session
sfx: ve.Game_Sfx

main :: proc() {
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(0)
    shot := ""
    view := "play"
    shot_menu := -1
    headless := false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v; headless = true
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--view" && i + 1 < len(args): i += 1; view = args[i]
        case args[i] == "--menu" && i + 1 < len(args):
            i += 1
            page, parsed := ve.game_menu_page_from_string(args[i])
            if !parsed { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
            shot_menu = int(page)
        case:
            fmt.eprintln("usage: rhythm [--seed N] [--shot FILE.bmp [--view title|play|results|calibration] [--menu title|pause|settings|controls]]")
            os.exit(2)
        }
    }
    if len(shot) > 0 {
        ok := true
        if headless { ok = run_headless(seed) } // the check, then the frame (as the samples run it)
        ok = render_shot(shot, seed, view, shot_menu) && ok
        os.exit(ok ? 0 : 1)
    }
    if headless { os.exit(run_headless(seed) ? 0 : 1) }

    config := ve.EngineConfig{
        title = TITLE,
        width = SCREEN_W,
        height = SCREEN_H,
        target_fps = 60.0,
        enable_hot_reload = false,
        asset_path = "assets",
        app_id = APP_ID,
    }
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    e.game_api = ve.GameAPI{
        init = proc(e: ^ve.Engine) {
            if ve.game_sfx_init(&sfx, &e.audio) {
                ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.4, gap = 0.04, bus = .Ui)
            }
            if !session_init(&game, ve.game_data_dir("voidengine", APP_ID), &e.audio) {
                fmt.eprintln("rhythm: the chart did not load")
                e.running = false
                return
            }
            ve.game_menu_load(&game.menu, &sfx.mixer, e.window)
        },
        update = proc(e: ^ve.Engine, dt: f64) {
            if session_frame(&game, &e.input, 1, &sfx.mixer, e.window) { ve.game_sfx_play(&sfx, "click") }
            ve.game_sfx_step(&sfx, f32(dt))
            if game.quit { e.running = false }
        },
        render = proc(e: ^ve.Engine, renderer: ^SDL.Renderer) {
            draw_frame(&game, renderer)
        },
        shutdown = proc(e: ^ve.Engine) {
            session_destroy(&game)
            if hud_ready { ve.ui_destroy(&hud_ui); hud_ready = false }
        },
        handle_event = proc(e: ^ve.Engine, event: ^SDL.Event) -> bool {
            ve.rhythm_input_record(&game.log, event) // presses are judged at their timestamps
            return true
        },
    }
    ve.engine_run(e)
}

// One frame offscreen (software renderer), after the scripted player got
// there: play (in the dense second half, mixed judgements), results (the
// result screen of that run), calibration (half way through the audio
// phase), or title.
render_shot :: proc(path: string, seed: u64, view: string, shot_menu: int) -> bool {
    surf := SDL.CreateRGBSurfaceWithFormat(0, SCREEN_W, SCREEN_H, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    s := &game
    if !session_init(s, "") { return false }
    defer session_destroy(s)
    r: Run
    jit := u32(seed) + 1
    switch view {
    case "title":
    case "play":
        drive(s, {press = true, jitter = jit, stop_at = s.chart.length * 0.62}, &r)
        s.pop = 0.5
    case "results":
        drive(s, {press = true, jitter = jit}, &r)
    case "calibration":
        input: ve.InputState
        calibration_open(s)
        period := 60 / CAL_BPM
        beat := 1
        offs := [?]f64{38, 52, 41, 47, 30}
        for _ in 0 ..< 60 * 10 {
            ve.input_script_frame(&input)
            t_end := ve.audio_stream_time(&s.stream) + 1.0 / 60
            base := f64(s.cal_start) / f64(s.stream.rate)
            if beat <= len(offs) {
                at := base + f64(beat) * period + offs[beat - 1] / 1000
                if at <= t_end {
                    ve.rhythm_input_script(&s.log, &s.controls, &input, LANE_ACTIONS[0], ve.audio_stream_virtual_ms(&s.stream, at))
                    beat += 1
                }
            }
            session_frame(s, &input)
            if beat > len(offs) && cal_flash(s) > 0.6 { break } // on a flash
        }
    case:
        fmt.eprintln("--view: title, play, results or calibration")
        return false
    }
    if shot_menu >= 0 { ve.game_menu_open(&s.menu, ve.Game_Menu_Page(shot_menu)) }
    defer ve.ui_draw_sdl_release()
    draw_frame(s, ren)
    if hud_ready { ve.ui_destroy(&hud_ui); hud_ready = false }
    SDL.RenderPresent(ren)
    ok := SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
    game = {}
    return ok
}
