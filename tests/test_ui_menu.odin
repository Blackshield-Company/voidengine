package voidengine_test

import "core:os"
import "core:fmt"
import "core:testing"
import SDL "vendor:sdl2"
import engine "../src/core"

// The cursor wraps and skips disabled items; Enter on an action activates it,
// Escape is a Back event.
@(test)
test_ui_menu_navigation :: proc(t: ^testing.T) {
    m: engine.Ui_Menu
    engine.ui_menu_open(&m, 7)
    items := [?]engine.Ui_Menu_Item{
        engine.ui_menu_action("Continue", disabled = true),
        engine.ui_menu_action("New game"),
        engine.ui_menu_action("Settings"),
        engine.ui_menu_action("Quit"),
    }
    ev := engine.ui_menu_step(&m, items[:], {})
    testing.expect_value(t, ev.kind, engine.Ui_Menu_Event_Kind.None)
    testing.expect_value(t, m.cursor[0], 1) // moved off the disabled first item
    engine.ui_menu_step(&m, items[:], {up = true})
    testing.expect_value(t, m.cursor[0], 3) // wraps past the disabled item to the end
    engine.ui_menu_step(&m, items[:], {down = true})
    testing.expect_value(t, m.cursor[0], 1)
    ev = engine.ui_menu_step(&m, items[:], {down = true, confirm = true})
    testing.expect_value(t, ev.kind, engine.Ui_Menu_Event_Kind.Activate)
    testing.expect_value(t, ev.item, 2)
    ev = engine.ui_menu_step(&m, items[:], {back = true})
    testing.expect_value(t, ev.kind, engine.Ui_Menu_Event_Kind.Back)
    testing.expect_value(t, ev.item, -1)
    testing.expect_value(t, engine.ui_menu_page(&m), 7)
}

// Toggles flip, sliders step and clamp (Enter wraps to the start), choices
// cycle both ways; each change is a Change event.
@(test)
test_ui_menu_values :: proc(t: ^testing.T) {
    m: engine.Ui_Menu
    engine.ui_menu_open(&m, 0)
    full := false
    vol: f32 = 0.9
    q := 0
    names := [?]string{"Low", "Medium", "High"}
    items := [?]engine.Ui_Menu_Item{
        engine.ui_menu_toggle("Fullscreen", &full),
        engine.ui_menu_slider("Music", &vol, 0, 1, 0.1),
        engine.ui_menu_choice("Quality", &q, names[:]),
        engine.ui_menu_back(),
    }
    ev := engine.ui_menu_step(&m, items[:], {confirm = true})
    testing.expect_value(t, ev.kind, engine.Ui_Menu_Event_Kind.Change)
    testing.expect(t, full)
    engine.ui_menu_step(&m, items[:], {down = true})
    ev = engine.ui_menu_step(&m, items[:], {right = true})
    testing.expect_value(t, ev.kind, engine.Ui_Menu_Event_Kind.Change)
    testing.expect_value(t, vol, f32(1)) // 0.9 + 0.1, clamped at hi
    engine.ui_menu_step(&m, items[:], {right = true})
    testing.expect_value(t, vol, f32(1))
    engine.ui_menu_step(&m, items[:], {confirm = true})
    testing.expect_value(t, vol, f32(0)) // Enter past the top wraps to lo
    engine.ui_menu_step(&m, items[:], {down = true})
    engine.ui_menu_step(&m, items[:], {left = true})
    testing.expect_value(t, q, 2) // wraps backwards
    engine.ui_menu_step(&m, items[:], {confirm = true})
    testing.expect_value(t, q, 0)
    engine.ui_menu_step(&m, items[:], {down = true})
    ev = engine.ui_menu_step(&m, items[:], {confirm = true})
    testing.expect_value(t, ev.kind, engine.Ui_Menu_Event_Kind.Back)
    testing.expect_value(t, ev.item, 3)
}

// Sub-pages keep the parent's cursor; pop on the first page does nothing.
// Drawing records row rects; the pointer hovers and clicks rows.
@(test)
test_ui_menu_pages_and_pointer :: proc(t: ^testing.T) {
    m: engine.Ui_Menu
    engine.ui_menu_open(&m, 1)
    top := [?]engine.Ui_Menu_Item{engine.ui_menu_action("Resume"), engine.ui_menu_action("Settings"), engine.ui_menu_action("Quit")}
    engine.ui_menu_step(&m, top[:], {down = true})
    testing.expect(t, engine.ui_menu_push(&m, 2))
    testing.expect_value(t, engine.ui_menu_page(&m), 2)
    testing.expect_value(t, m.cursor[m.depth], 0)
    testing.expect(t, engine.ui_menu_pop(&m))
    testing.expect_value(t, engine.ui_menu_page(&m), 1)
    testing.expect_value(t, m.cursor[m.depth], 1)
    testing.expect(t, !engine.ui_menu_pop(&m))

    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    engine.ui_hud_begin(&ui)
    engine.ui_menu_draw(&ui, &m, "Paused", top[:], {640, 360})
    cmds := engine.ui_end(&ui)
    testing.expect(t, len(cmds) > 10)
    testing.expect_value(t, m.nrows, 3)
    r := m.rows[2]
    testing.expect(t, r.y > m.rows[1].y && r.w > 0)
    centre := [2]f32{r.x + r.w / 2, r.y + r.h / 2}
    engine.ui_menu_step(&m, top[:], {pointer = centre, pointer_moved = true})
    testing.expect_value(t, m.cursor[0], 2)
    ev := engine.ui_menu_step(&m, top[:], {pointer = {m.rows[0].x + 4, m.rows[0].y + 4}, click = true})
    testing.expect_value(t, ev.kind, engine.Ui_Menu_Event_Kind.Activate)
    testing.expect_value(t, ev.item, 0)
}

// Settings text round-trips; unknown keys are ignored, missing keys keep
// defaults, values clamp, a bad line is reported but the rest applies.
@(test)
test_game_settings_text :: proc(t: ^testing.T) {
    s := engine.Game_Settings{master = 0.5, music = 0.25, sfx = 0.75, fullscreen = true}
    text := engine.game_settings_to_text(s, context.temp_allocator)
    back, ok := engine.game_settings_from_text(text)
    testing.expect(t, ok)
    testing.expect_value(t, back, s)
    got, ok2 := engine.game_settings_from_text("# comment\nmusic 2\nbrightness 0.3\nfullscreen maybe\nsfx=0.4\n")
    testing.expect(t, !ok2)
    testing.expect_value(t, got.music, f32(1))
    testing.expect_value(t, got.sfx, f32(0.4))
    testing.expect_value(t, got.master, engine.GAME_SETTINGS_DEFAULT.master)
    testing.expect(t, !got.fullscreen)
    mixer := engine.audio_mixer_make()
    engine.game_settings_apply_audio(s, &mixer)
    testing.expect_value(t, mixer.master, f32(0.5))
    testing.expect_value(t, mixer.bus[.Music], f32(0.25))
    testing.expect_value(t, mixer.bus[.Ui], f32(0.75))
}

// Settings and controls are written next to each other and read back; a
// missing file gives the defaults.
@(test)
test_game_settings_files :: proc(t: ^testing.T) {
    dir := test_tmpfile(test_tmpdir(t, "game_settings"), "cfg")
    s0, found0 := engine.game_settings_load(dir)
    testing.expect(t, !found0)
    testing.expect_value(t, s0, engine.GAME_SETTINGS_DEFAULT)
    controls: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&controls)
    engine.input_action_map_load_text(&controls, "jump: SPACE PAD_A\npause: ESCAPE\n")
    s := engine.Game_Settings{master = 0.8, music = 0.3, sfx = 0.6}
    testing.expect(t, engine.game_settings_save(dir, s, &controls))
    engine.input_action_bind_key(&controls, "jump", .J)
    other: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&other)
    engine.input_action_map_load_text(&other, "jump: K\nduck: C\n")
    got, found := engine.game_settings_load(dir, &other)
    testing.expect(t, found)
    testing.expect_value(t, got, s)
    a := engine.input_action_find(&other, "jump")
    testing.expect(t, a != nil && a.nkeys == 1 && a.keys[0] == .SPACE)
    testing.expect(t, engine.input_action_find(&other, "pause") != nil)
    d := engine.input_action_find(&other, "duck") // not in the file: keeps its default
    testing.expect(t, d != nil && d.nkeys == 1 && d.keys[0] == .C)
}

// Controls screens: readable binding text; merging a saved file replaces only
// the actions it names and rejects a bad file whole.
@(test)
test_input_binding_text_and_merge :: proc(t: ^testing.T) {
    m: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&m)
    engine.input_action_map_load_text(&m, "jump: SPACE W PAD_A\nrun: LSHIFT\nmenu: PAD_START\nnone:\n")
    testing.expect_value(t, engine.input_action_binding_text(&m, "jump"), "Space, W  ·  Pad A")
    testing.expect_value(t, engine.input_action_binding_text(&m, "run"), "Left Shift")
    testing.expect_value(t, engine.input_action_binding_text(&m, "menu"), "Pad Start")
    testing.expect_value(t, engine.input_action_binding_text(&m, "none"), "-")
    testing.expect_value(t, engine.input_action_binding_text(&m, "missing"), "-")
    ok, line := engine.input_action_map_merge_text(&m, "jump: J\nbogus: NOT_A_KEY\n")
    testing.expect(t, !ok)
    testing.expect_value(t, line, 2)
    testing.expect_value(t, engine.input_action_binding_text(&m, "jump"), "Space, W  ·  Pad A") // unchanged
    ok, _ = engine.input_action_map_merge_text(&m, "jump: J PAD_B\ncrouch: C\n")
    testing.expect(t, ok)
    testing.expect_value(t, engine.input_action_binding_text(&m, "jump"), "J  ·  Pad B")
    testing.expect_value(t, engine.input_action_binding_text(&m, "run"), "Left Shift")
    testing.expect_value(t, engine.input_action_binding_text(&m, "crouch"), "C")
}

// Panel placement: the zero anchor is today's centred panel (never above the
// margin), the other anchors keep the margin from their edges, offset moves it.
@(test)
test_ui_menu_panel_placement :: proc(t: ^testing.T) {
    screen := [2]f32{640, 360}
    size := [2]f32{300, 120}
    testing.expect_value(t, engine.ui_menu_panel_pos(screen, size, .Center), [2]f32{170, 120})
    testing.expect_value(t, engine.ui_menu_panel_pos(screen, {300, 357}, .Center), [2]f32{170, 8}) // taller than the screen: margin
    testing.expect_value(t, engine.ui_menu_panel_pos(screen, {301, 121}, .Center), [2]f32{170, 120}) // rounded (169.5, 119.5)
    testing.expect_value(t, engine.ui_menu_panel_pos(screen, size, .Top), [2]f32{170, 8})
    testing.expect_value(t, engine.ui_menu_panel_pos(screen, size, .Bottom), [2]f32{170, 232})
    testing.expect_value(t, engine.ui_menu_panel_pos(screen, size, .Left), [2]f32{8, 120})
    testing.expect_value(t, engine.ui_menu_panel_pos(screen, size, .Right), [2]f32{332, 120})
    testing.expect_value(t, engine.ui_menu_panel_pos(screen, size, .Top_Left), [2]f32{8, 8})
    testing.expect_value(t, engine.ui_menu_panel_pos(screen, size, .Bottom_Right), [2]f32{332, 232})
    testing.expect_value(t, engine.ui_menu_panel_pos(screen, size, .Center, {0, 70}), [2]f32{170, 190})
    testing.expect_value(t, engine.ui_menu_panel_pos(screen, size, .Bottom_Left, {12, -4.4}), [2]f32{20, 228})
    // the default style keeps the centred placement
    testing.expect_value(t, engine.UI_MENU_STYLE_DEFAULT.anchor, engine.Ui_Menu_Anchor.Center)
    testing.expect_value(t, engine.UI_MENU_STYLE_DEFAULT.offset, [2]f32{})
}

// Menu keys through the action map: without menu actions it is
// ui_menu_nav_keys; with them confirm can leave out Space (the game's attack)
// and the menu follows rebinding.
@(test)
test_ui_menu_nav_actions :: proc(t: ^testing.T) {
    press :: proc(in_: ^engine.InputState, sc: SDL.Scancode) { in_^ = {}; in_.keys[int(sc)] = true }
    in_: engine.InputState
    empty: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&empty)
    for sc in ([?]SDL.Scancode{.SPACE, .RETURN, .W, .DOWN, .ESCAPE, .A, .X}) {
        press(&in_, sc)
        testing.expect_value(t, engine.ui_menu_nav_actions(&in_, &empty), engine.ui_menu_nav_keys(&in_))
        testing.expect_value(t, engine.ui_menu_nav_actions(&in_, nil), engine.ui_menu_nav_keys(&in_))
    }
    // the default controls text gives the same keys
    defaults: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&defaults)
    engine.input_action_map_load_text(&defaults, engine.UI_MENU_CONTROLS_DEFAULT)
    for sc in ([?]SDL.Scancode{.SPACE, .RETURN, .KP_ENTER, .W, .S, .LEFT, .D, .ESCAPE, .BACKSPACE, .X}) {
        press(&in_, sc)
        testing.expect_value(t, engine.ui_menu_nav_actions(&in_, &defaults), engine.ui_menu_nav_keys(&in_))
    }
    // a game whose attack is Space: confirm is Enter only, back is Escape only
    game: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&game)
    engine.input_action_map_load_text(&game, "attack: SPACE\nmenu_confirm: RETURN PAD_A\nmenu_back: ESCAPE\nmenu_up: I\n")
    press(&in_, .SPACE)
    testing.expect(t, !engine.ui_menu_nav_actions(&in_, &game).confirm, "Space must not confirm")
    press(&in_, .RETURN)
    testing.expect(t, engine.ui_menu_nav_actions(&in_, &game).confirm)
    press(&in_, .BACKSPACE)
    testing.expect(t, !engine.ui_menu_nav_actions(&in_, &game).back)
    press(&in_, .I) // rebound up
    testing.expect(t, engine.ui_menu_nav_actions(&in_, &game).up)
    press(&in_, .W) // no longer up
    testing.expect(t, !engine.ui_menu_nav_actions(&in_, &game).up)
    press(&in_, .S) // menu_down not in the map: default keys
    testing.expect(t, engine.ui_menu_nav_actions(&in_, &game).down)
    // held keys do not repeat
    in_.keys_prev[int(SDL.Scancode.S)] = true
    testing.expect(t, !engine.ui_menu_nav_actions(&in_, &game).down)
    // custom names
    names := engine.Ui_Menu_Actions{confirm = "attack"}
    press(&in_, .SPACE)
    testing.expect(t, engine.ui_menu_nav_actions(&in_, &game, names).confirm)
}

// A page longer than the view: rows shrink to UI_MENU_MIN_SHRINK at most, then
// the page scrolls. Only a window of rows is drawn; it follows the cursor,
// pointer hits map through it, and a click on a "more" line moves into the
// hidden rows. A short page is drawn whole, as before.
@(test)
test_ui_menu_scroll :: proc(t: ^testing.T) {
    labels: [50]string
    items: [50]engine.Ui_Menu_Item
    for i in 0 ..< len(items) {
        labels[i] = fmt.tprintf("Row %d", i)
        items[i] = engine.ui_menu_action(labels[i])
    }
    items[49] = engine.ui_menu_back()
    m: engine.Ui_Menu
    engine.ui_menu_open(&m, 0)
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    draw :: proc(ui: ^engine.Ui, m: ^engine.Ui_Menu, items: []engine.Ui_Menu_Item) {
        engine.ui_hud_begin(ui)
        engine.ui_menu_draw(ui, m, "Long", items, {640, 360})
        engine.ui_end(ui)
    }
    draw(&ui, &m, items[:])
    shown := m.nrows
    testing.expect(t, shown > 5 && shown < len(items))
    testing.expect_value(t, m.scale, engine.UI_MENU_STYLE_DEFAULT.scale * engine.UI_MENU_MIN_SHRINK)
    testing.expect_value(t, m.first, 0)
    testing.expect(t, m.more[0].w == 0 && m.more[1].w > 0)
    for k in 1 ..< shown { testing.expect(t, m.rows[k].y > m.rows[k - 1].y) }
    // the panel stays on screen
    testing.expect(t, m.rows[shown - 1].y + m.rows[shown - 1].h <= 360)
    // down past the window: it follows, keeping one row of context below
    for _ in 0 ..< shown { engine.ui_menu_step(&m, items[:], {down = true}) }
    draw(&ui, &m, items[:])
    cur := m.cursor[0]
    testing.expect_value(t, cur, shown)
    testing.expect_value(t, m.first + m.nrows - 2, cur)
    testing.expect(t, m.more[0].w > 0)
    // hovering a drawn row picks the item it shows
    r := m.rows[1]
    engine.ui_menu_step(&m, items[:], {pointer = {r.x + 4, r.y + r.h / 2}, pointer_moved = true})
    testing.expect_value(t, m.cursor[0], m.first + 1)
    // a click on the lower "more" line moves to the first hidden row below
    draw(&ui, &m, items[:])
    below := m.first + m.nrows
    mr := m.more[1]
    ev := engine.ui_menu_step(&m, items[:], {pointer = {mr.x + mr.w / 2, mr.y + mr.h / 2}, click = true})
    testing.expect_value(t, m.cursor[0], below)
    testing.expect(t, ev.kind != .Activate)
    draw(&ui, &m, items[:])
    testing.expect(t, below >= m.first && below < m.first + m.nrows)
    // up from the first row wraps to Back, the last
    m.cursor[0] = 0
    engine.ui_menu_step(&m, items[:], {up = true})
    draw(&ui, &m, items[:])
    testing.expect_value(t, m.cursor[0], 49)
    testing.expect_value(t, m.first + m.nrows, 50)
    testing.expect(t, m.more[1].w == 0)
    // a short page is drawn whole
    engine.ui_menu_open(&m, 1)
    draw(&ui, &m, items[:5])
    testing.expect_value(t, m.nrows, 5)
    testing.expect(t, m.more[0].w == 0 && m.more[1].w == 0)
}
