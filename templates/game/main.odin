package __NAME__

// __TITLE__: a game on Void Engine (made from the engine's templates/game).
//
//   ./__NAME__                  play (WASD / left stick, Shift run, Space jump, Q/E turn the camera, Esc menu)
//   ./__NAME__ --smoke 600      run 600 simulation steps headless (no window) and check invariants
//   ./__NAME__ --shot out.ppm [--menu title|pause|settings|controls]   render one frame to a PPM and exit
//   ./__NAME__ --shot out.ppm --at 4   the same, that many seconds into the smoke route (walking, running)
//   (a bare --menu keeps meaning pause; --controls is a shortcut for --menu controls)
//   ./__NAME__ --size 1600x900
//   ./__NAME__ --look neon_night  another look for this run (LOOK below is the default)
//   ./__NAME__ --hot            take the game code from game.so and reload it when rebuilt (make hot, hot.odin)
//   ./__NAME__ --reload-check A.so B.so  hot reload without a window (make reload-check)
//   ./__NAME__ --hot-check A.so B.so out.ppm  play on A.so, reload B.so mid-run, shoot a frame (make hot-check)
//
// Layout: game.odin = simulation (headless, deterministic; the level is
// scenes/level.vscene.json, editable in Studio), render.odin =
// drawing and HUD, assets/ = files loaded at run time (found next to the
// executable or in the working directory: ve.game_enter_dir).

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:math/linalg"
import ve "voidengine:core"

TITLE :: "__TITLE__"

// Rendering: a named look and a quality tier (Low, Medium, High, Epic). Looks:
// neutral_day (default), neon_night (sci-fi), templar_dusk, templar_night,
// templar_rain, clear_day, or your own (ve.r3d_look_register); the engine's
// docs/RENDERING-LOOK.md. Change it here or try one with --look NAME.
LOOK :: "neutral_day"
QUALITY :: ve.R3D_Quality.Medium

CONTROLS :: `
move_up: W UP PAD_DPAD_UP
move_down: S DOWN PAD_DPAD_DOWN
move_left: A LEFT PAD_DPAD_LEFT
move_right: D RIGHT PAD_DPAD_RIGHT
run: LSHIFT PAD_X PAD_TRIGGERLEFT
jump: SPACE PAD_A
turn_left: Q PAD_LEFTSHOULDER
turn_right: E PAD_RIGHTSHOULDER
look_drag: MOUSE_RIGHT
pause: ESCAPE PAD_START
save: F5
load: F9
# analog axes: keys reach them through the actions above (+ / - side), sticks
# directly (a leading - inverts, *k scales); the mouse turns while look_drag is held
axis move_side: -move_left +move_right PAD_LEFTX
axis move_ahead: -move_down +move_up -PAD_LEFTY
axis turn: -turn_left +turn_right PAD_RIGHTX
axis mouse_look: MOUSE_X*0.25
` + ve.UI_MENU_CONTROLS_DEFAULT

// Actions players can rebind on the controls page (menus.odin); "pause" stays
// on Esc / pad Start so the menu is always reachable.
// Axes listed here rebind to a stick or the mouse.
REBINDABLE := [?]string{"move_up", "move_down", "move_left", "move_right", "move_ahead", "move_side", "run", "jump", "turn_left", "turn_right", "turn", "look_drag", "mouse_look", "save", "load"}

main :: proc() {
    // As game.so (hot reload) the runtime calls main when the library is
    // loaded; the host is already running, so there is nothing to start.
    when ODIN_BUILD_MODE == .Dynamic { return }
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("__NAME__") { return }
    smoke := 0
    shot := ""
    shot_at: f32 // --shot: seconds into the smoke route (0: the start)
    look := LOOK
    shot_menu, hot := -1, false // shot_menu: a Page (menus.odin) to show in the shot
    reload_a, reload_b, hot_a, hot_b := "", "", "", ""
    width, height: i32 = 1280, 720
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--smoke" && i + 1 < len(args):
            i += 1; smoke, _ = strconv.parse_int(args[i])
        case args[i] == "--shot" && i + 1 < len(args):
            i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args):
            i += 1; shot_at, _ = strconv.parse_f32(args[i])
        case args[i] == "--menu":
            shot_menu = int(Page.Pause) // legacy flag-only form
            if i + 1 < len(args) && !strings.has_prefix(args[i + 1], "--") {
                page, ok := ve.game_menu_page_from_string(args[i + 1])
                if !ok { fmt.eprintln("--menu: title, pause, settings or controls"); os.exit(2) }
                shot_menu = int(page)
                i += 1
            }
        case args[i] == "--controls":
            shot_menu = int(Page.Controls)
        case args[i] == "--hot":
            hot = true
        case args[i] == "--reload-check" && i + 2 < len(args):
            reload_a, reload_b = args[i + 1], args[i + 2]
            i += 2
        case args[i] == "--hot-check" && i + 3 < len(args):
            hot_a, hot_b, shot = args[i + 1], args[i + 2], args[i + 3]
            i += 3
        case ve.render_settings_flag(args[i]) && i + 1 < len(args):
            i += 1 // --gi / --refl / --quality / --scene: render_settings_load_args (render.odin)
        case args[i] == "--look" && i + 1 < len(args):
            i += 1; look = args[i]
        case args[i] == "--size" && i + 1 < len(args):
            i += 1
            parts := strings.split(args[i], "x", context.temp_allocator)
            if len(parts) == 2 {
                w, _ := strconv.parse_int(parts[0]); h, _ := strconv.parse_int(parts[1])
                width, height = i32(w), i32(h)
            }
        case:
            fmt.eprintln("usage: __NAME__ [--smoke N] [--shot FILE.ppm [--at SECONDS] [--menu [title|pause|settings|controls]|--controls]] [--size WxH] [--look NAME] [--gi on|off] [--refl on|off] [--quality auto|TIER] [--scene FILE] [--hot] [--reload-check A.so B.so] [--hot-check A.so B.so FILE.ppm]")
            os.exit(2)
        }
    }
    if !ve.game_enter_dir("assets") {
        fmt.eprintln("__NAME__: assets/ not found next to the executable or in the working directory")
        os.exit(1)
    }
    if smoke > 0 { os.exit(run_smoke(smoke) ? 0 : 1) }
    if len(reload_a) > 0 { os.exit(run_reload_check(reload_a, reload_b, 600) ? 0 : 1) }
    if len(hot_a) > 0 { os.exit(run_window(width, height, shot, look, -1, true, hot_a, hot_b) ? 0 : 1) }
    run_window(width, height, shot, look, shot_menu, hot, shot_at = shot_at)
}

// Scripted input for the smoke run: walk a square, run, jump.
smoke_input :: proc(step: int) -> (in_: Sim_Input) {
    phase := (step / 120) % 4
    dirs := [4][2]f32{{0, 1}, {1, 0}, {0, -1}, {-1, 0}}
    in_.move = dirs[phase]
    in_.run = (step / 240) % 2 == 1
    in_.jump = step % 90 == 45
    return
}

run_smoke :: proc(steps: int) -> bool {
    s: Sim
    if err := sim_init(&s); len(err) > 0 { fmt.eprintln("__NAME__:", LEVEL_FILE, err); return false }
    defer sim_destroy(&s)
    ok := true
    travelled: f32
    prev := s.player.pos
    half := steps / 2
    saved: Sim_Snapshot
    for i in 0 ..< steps {
        if i == half { saved = smoke_save(&s) }
        sim_step(&s, smoke_input(i))
        p := s.player.pos
        d := p - prev
        travelled += linalg.length(d.xz)
        prev = p
        if p.y < -0.5 || p.y > 5 || abs(p.x) > 30 || abs(p.z) > 30 { ok = false }
    }
    if travelled < 1 { ok = false }
    end := s.player.pos
    if !smoke_load_and_replay(&s, saved, half, steps) || s.player.pos != end { ok = false; fmt.eprintln("SMOKE: save/load replay diverged") }
    fmt.printfln("SMOKE __NAME__ steps=%d pos=(%.2f, %.2f, %.2f) travelled=%.1f m jumps=%d %s",
        s.steps, s.player.pos.x, s.player.pos.y, s.player.pos.z, travelled, s.player.jumps, ok ? "OK" : "FAIL")
    return ok
}

// Save/load check for --smoke: a save written to disk mid-run, loaded back and
// replayed with the same input must end exactly where the run ended.
Sim_Snapshot :: struct { dir: string }

smoke_save :: proc(s: ^Sim) -> Sim_Snapshot {
    tmp, _ := os.temp_directory(context.temp_allocator)
    dir := fmt.tprintf("%s/__NAME__-smoke", tmp)
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_save(s, &w)
    if ve.save_write(dir, "smoke", SAVE_MAGIC, SAVE_VERSION, "smoke", w.buf[:]) != .None { return {} }
    return {dir = dir}
}

smoke_load_and_replay :: proc(s: ^Sim, snap: Sim_Snapshot, from, to: int) -> bool {
    if len(snap.dir) == 0 { return false }
    defer os.remove_all(snap.dir)
    slot, err := ve.save_read(snap.dir, "smoke", SAVE_MAGIC)
    if err != .None { return false }
    defer ve.save_slot_destroy(&slot)
    if slot.version != SAVE_VERSION || !sim_load(s, slot.payload) { return false }
    for i in from ..< to { sim_step(s, smoke_input(i)) }
    return true
}
