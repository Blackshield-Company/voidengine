package topdown_rpg

// On-screen controls (engine input_touch.odin): a floating stick on the left
// for move_x / move_y, Attack, Dash, Talk and Drink in an arc on the right,
// and a pause button at the top. They feed the action map, so the game reads
// them like keys or a pad. Shown when a touch screen is used (Settings >
// Touch controls: Auto), always (On; the mouse then acts as a finger) or never
// (Off); hidden while a menu or the bag is open (menus take taps as clicks).
//
// touch_check (run by --seed) plays with synthetic finger events through
// game_update: start from the title, the stick walks the hero both ways,
// the Attack button swings, Dash dashes, the pause button opens the menu;
// with Touch controls Off the same fingers do nothing.

import "core:fmt"
import "core:os"
import "core:strings"
import ve "voidengine:core"

touch_setup :: proc(vc: ^ve.Touch_Controls) {
    ve.touch_controls_default(vc, {VIEW_W, VIEW_H}, "move_x", "move_y", {"attack", "dash", "talk", "drink"}, {"Atk", "Dash", "Talk", "Drink"})
    ve.touch_controls_add_button(vc, {VIEW_W / 2, 14}, 11, "pause", "II")
    vc.visible = false
}

// Before the game reads its actions: show or hide the controls and let them
// claim fingers.
touch_step :: proc(g: ^Game) {
    t := &g.e.input.touch
    ve.input_touch_set_screen(t, {VIEW_W, VIEW_H}) // the view's pixels (the renderer scales the window to it)
    mode := g.menu.settings.touch_controls
    t.from_mouse = mode == .On
    g.touch.visible = ve.touch_controls_shown(mode, t.any_touch) && !g.menu.open && g.kit.panel == .None
    ve.touch_controls_update(&g.touch, &g.e.input)
}

touch_draw :: proc(g: ^Game, ui: ^ve.Ui) {
    ve.touch_controls_draw(ui, &g.touch, 1)
}

// ---------------------------------------------------------------------------
// The scripted touch check
// ---------------------------------------------------------------------------

@(private = "file")
Finger :: struct { id: i64, ph: ve.Touch_Phase, pos: [2]f32 }

@(private = "file")
touch_frame :: proc(g: ^Game, ms: ^u32, fingers: ..Finger) {
    in_ := &g.e.input
    ve.input_script_frame(in_)
    for f in fingers {
        ev := ve.input_touch_sdl_event(&in_.touch, f.id, f.ph, f.pos, ms^)
        ve.input_process_event(in_, &ev)
    }
    game_update(g.e, f64(STEP))
    ms^ += 16
}

@(private = "file")
touch_tap :: proc(g: ^Game, ms: ^u32, id: i64, at: [2]f32) {
    touch_frame(g, ms, {id, .Down, at})
    touch_frame(g, ms, {id, .Up, at})
    touch_frame(g, ms)
}

// Hold the stick dir (unit) for frames; returns how far the hero went.
@(private = "file")
touch_walk :: proc(g: ^Game, ms: ^u32, dir: [2]f32, frames: int) -> [2]f32 {
    p0 := ve.topdown_centre(g.sim.hero.body)
    base := [2]f32{70, 200}
    touch_frame(g, ms, {1, .Down, base})
    for i in 0 ..< frames { touch_frame(g, ms, {1, .Move, base + dir * (f32(min(i + 1, 4)) * 10)}) }
    touch_frame(g, ms, {1, .Up, base + dir * 40})
    for _ in 0 ..< 10 { touch_frame(g, ms) }
    return ve.topdown_centre(g.sim.hero.body) - p0
}

touch_check :: proc(seed: u64) -> bool {
    e := new(ve.Engine)
    defer free(e)
    g := new(Game)
    defer free(g)
    g.e, g.seed = e, seed
    e.user_data = g
    base, _ := os.temp_directory(context.temp_allocator)
    if len(base) == 0 { base = "." }
    g.data_dir = fmt.aprintf("%s/%s-touch-check-%d-%d", strings.trim_right(base, "/\\"), APP_ID, os.get_pid(), seed)
    defer { os.remove_all(g.data_dir); delete(g.data_dir) }
    game_setup(g, nil)
    defer game_teardown(g)
    g.mixer = ve.audio_mixer_make()
    settings_load(g)
    menu_open(g, .Title)
    why := ""
    fail :: proc(why: ^string, msg: string) { if why^ == "" { why^ = msg } }
    ms := u32(1000)
    for i := 0; g.menu.open && i < 20; i += 1 { ve.input_script_frame(&e.input); ve.input_script_hold(&g.controls, &e.input, "menu_confirm"); game_update(e, f64(STEP)); touch_frame(g, &ms) }
    if g.menu.open { fail(&why, "the title did not start the game") }
    // Auto: hidden until a finger touches the screen
    if g.touch.visible { fail(&why, "the controls showed before any touch") }
    // the stick walks the hero right, then left (and claims its finger: no gestures)
    right := touch_walk(g, &ms, {1, 0}, 40)
    if !g.touch.visible { fail(&why, "the controls did not show after a touch") }
    left := touch_walk(g, &ms, {-1, 0}, 40)
    if right.x < 8 || left.x > -8 { fail(&why, fmt.tprintf("the stick did not walk the hero (right %.1f, left %.1f)", right.x, left.x)) }
    // the Attack button swings, Dash dashes
    atk := g.touch.buttons[0].centre
    touch_frame(g, &ms, {2, .Down, atk})
    swung := ve.attack_busy(&g.sim.hero.atk)
    touch_frame(g, &ms, {2, .Up, atk})
    for _ in 0 ..< 40 { touch_frame(g, &ms) }
    if !swung { fail(&why, "the Attack button did not swing") }
    dashes := g.sim.hero.mover.dashes
    dash := g.touch.buttons[1].centre
    touch_frame(g, &ms, {3, .Down, {70, 200}}, {4, .Down, dash}) // walking and dashing at once
    touch_frame(g, &ms, {3, .Move, {100, 200}})
    touch_frame(g, &ms, {3, .Up, {100, 200}}, {4, .Up, dash})
    for _ in 0 ..< 10 { touch_frame(g, &ms) }
    if g.sim.hero.mover.dashes == dashes { fail(&why, "the Dash button did not dash") }
    // the pause button opens the menu, which hides the controls
    touch_tap(g, &ms, 5, g.touch.buttons[g.touch.n_buttons - 1].centre)
    paused := g.menu.open && ve.game_menu_page(&g.menu) == .Pause
    if !paused { fail(&why, "the pause button did not pause") }
    if g.touch.visible { fail(&why, "the controls stayed over the menu") }
    for i := 0; g.menu.open && i < 20; i += 1 { ve.input_script_frame(&e.input); ve.input_script_hold(&g.controls, &e.input, "pause"); game_update(e, f64(STEP)); touch_frame(g, &ms) }
    // Off: the same fingers do nothing
    g.menu.settings.touch_controls = .Off
    off := touch_walk(g, &ms, {1, 0}, 30)
    if g.touch.visible || abs(off.x) > 0.5 { fail(&why, "Touch controls Off still moved the hero") }
    ok := why == ""
    fmt.printfln("TOUCH seed=%d stick_right=%.1f stick_left=%.1f attack=%v dashes=%d paused=%v off_moved=%.1f %s%s",
        seed, right.x, left.x, swung, g.sim.hero.mover.dashes - dashes, paused, off.x, ok ? "OK" : "FAIL ", why)
    return ok
}
