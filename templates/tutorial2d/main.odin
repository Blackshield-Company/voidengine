package __NAME__

// __TITLE__: a 2D game on Void Engine (the finished docs/TUTORIAL.md: the 2D template
// plus a hazard, health and their HUD and sound; made from templates/tutorial2d).
//
//   ./__NAME__                  play (A/D or arrows / left stick, Space jump, S+Space drop, Esc menu)
//   ./__NAME__ --smoke 600      run 600 simulation steps headless and check invariants
//   ./__NAME__ --shot out.bmp [--at STEP] [--menu title|pause|settings|controls]
//                               render one frame without a window (software renderer) and exit;
//                               --at: how many steps into the smoke run
//                               (a bare --menu keeps meaning pause; --controls means --menu controls)
//
// Layout: game.odin = simulation, render.odin = window, drawing and HUD,
// art.odin = the pictures (pixel rows and tiles, no image files), assets/ = files loaded at run time (found by ve.game_enter_dir).

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ve "voidengine:core"

TITLE :: "__TITLE__"
VIEW_W, VIEW_H :: 640, 360 // internal resolution, scaled to the window
ZOOM :: 2 // screen pixels per world pixel: the camera sees VIEW / ZOOM of the level
SHOT_STEP :: 45 // the step of the smoke run that --shot shows

CONTROLS :: `
left: A LEFT PAD_DPAD_LEFT
right: D RIGHT PAD_DPAD_RIGHT
down: S DOWN PAD_DPAD_DOWN
jump: SPACE W UP PAD_A
pause: ESCAPE PAD_START
save: F5
load: F9
# the stick and the keys above as one analog axis
axis move: -left +right PAD_LEFTX
# menus (ve.ui_menu_nav_actions): confirm is Enter / pad A, not Space (jump)
menu_up: UP W PAD_DPAD_UP
menu_down: DOWN S PAD_DPAD_DOWN
menu_left: LEFT A PAD_DPAD_LEFT
menu_right: RIGHT D PAD_DPAD_RIGHT
menu_confirm: RETURN KP_ENTER PAD_A PAD_START
menu_back: ESCAPE BACKSPACE PAD_B
`

// Actions players can rebind on the controls page (menus.odin); "pause" stays
// on Esc / pad Start so the menu is always reachable.
// Axes listed here rebind to a stick or the mouse.
REBINDABLE := [?]string{"left", "right", "move", "down", "jump", "save", "load"}

main :: proc() {
    // Crash and bug reports (engine src/core/report.odin): a panic or failed assert
    // writes voidengine-report-<time>.txt to attach to an issue; --dump-report
    // writes one and exits, VOIDENGINE_REPORT=1 writes one at exit.
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("__NAME__") { return }
    smoke := 0
    shot := ""
    shot_at := SHOT_STEP
    shot_menu := -1 // a Page (menus.odin) to show in the shot
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--smoke" && i + 1 < len(args):
            i += 1; smoke, _ = strconv.parse_int(args[i])
        case args[i] == "--shot" && i + 1 < len(args):
            i += 1; shot = args[i]
        case args[i] == "--at" && i + 1 < len(args):
            i += 1; shot_at, _ = strconv.parse_int(args[i])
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
        case:
            fmt.eprintln("usage: __NAME__ [--smoke N] [--shot FILE.bmp [--at STEP] [--menu [title|pause|settings|controls]|--controls]]")
            os.exit(2)
        }
    }
    if !ve.game_enter_dir("assets") {
        fmt.eprintln("__NAME__: assets/ not found next to the executable or in the working directory")
        os.exit(1)
    }
    if smoke > 0 { os.exit(run_smoke(smoke) ? 0 : 1) }
    if len(shot) > 0 { os.exit(render_shot(shot, shot_at, shot_menu) ? 0 : 1) }
    run_window()
}

// Scripted input for the smoke run: a route through LEVEL that takes every
// coin and leaves by the door. After a change to the level, lead it anew.
Smoke_Leg :: struct { steps: int, move_x: f32, jump: bool } // jump: at the start of the leg
SMOKE_ROUTE := [?]Smoke_Leg{
    {33, 1, false}, {40, 1, true}, {89, 1, false},    // right along the floor and up the hill
    {40, 1, true},                                    // the plank on the right
    {36, -1, false}, {30, -1, true}, {62, -1, false}, // back along the floor
    {28, -1, true}, {9, -1, false}, {28, -1, true},   // up both planks on the left
    {12, 1, false}, {40, 1, true}, {3, 1, false}, {36, 1, true}, {40, 1, false}, // to the ledge and the door
}

smoke_input :: proc(step: int) -> (in_: Sim_Input) {
    at := step
    for leg in SMOKE_ROUTE {
        if at < leg.steps {
            in_.move_x = leg.move_x
            in_.jump = leg.jump && at == 0
            in_.jump_held = leg.jump
            return
        }
        at -= leg.steps
    }
    return // the route is over: stand still
}

// Never inside a wall. On a slope the body stands on its middle, so at the top
// a corner of its feet dips into the next tile by up to half its width. Only
// there, with a slope tile under the middle of the feet, is that allowed.
smoke_in_wall :: proc(s: ^Sim) -> bool {
    b := s.body
    feet_x, feet_y := i32((b.x + b.w / 2) / TILE), i32((b.y + b.h - ve.COLLISION_EPS) / TILE)
    if ve.is_slope(ve.collision_grid_get(&s.grid, feet_x, feet_y)) { b.h -= b.w / 2 }
    return ve.collision_box_blocked(&s.grid, b)
}

run_smoke :: proc(steps: int) -> bool {
    s: Sim
    sim_init(&s)
    defer sim_destroy(&s)
    ok := true
    min_x, max_x := s.body.x, s.body.x
    half := steps / 2
    saved: Sim_Snapshot
    for i in 0 ..< steps {
        if i == half { saved = smoke_save(&s) }
        sim_step(&s, smoke_input(i))
        if smoke_in_wall(&s) { ok = false }
        min_x = min(min_x, s.body.x); max_x = max(max_x, s.body.x)
    }
    if max_x - min_x < 4 * TILE || s.jumps == 0 { ok = false }
    coins := ve.inventory_count(&s.bag, "coin")
    if coins == 0 { ok = false } // the run must pick something up
    end := s.body
    if !smoke_load_and_replay(&s, saved, half, steps) || s.body != end { ok = false; fmt.eprintln("SMOKE: save/load replay diverged") }
    fmt.printfln("SMOKE __NAME__ steps=%d pos=(%.1f, %.1f) range=%.0f px jumps=%d coins=%d/%d won=%v hp=%.0f deaths=%d %s",
        s.steps, s.body.x, s.body.y, max_x - min_x, s.jumps, coins, len(s.coins), s.won, s.hp.hp, s.deaths, ok ? "OK" : "FAIL")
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
