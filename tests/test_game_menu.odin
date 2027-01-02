package voidengine_test

import "core:fmt"
import "core:strings"
import "core:testing"
import SDL "vendor:sdl2"
import engine "../src/core"

GAME_MENU_TEST_CONTROLS :: `
jump: SPACE PAD_A
move_left: A LEFT
pause: ESCAPE PAD_START
` + engine.UI_MENU_CONTROLS_DEFAULT

GAME_MENU_TEST_REBINDABLE := [?]string{"jump", "move_left"}

@(private = "file")
game_menu_test_press :: proc(input: ^engine.InputState, key: SDL.Scancode) {
    input^ = {}
    input.keys[int(key)] = true
}

@(private = "file")
game_menu_test_release :: proc(m: ^engine.Game_Menu, input: ^engine.InputState) {
    input^ = {}
    _ = engine.game_menu_update(m, input) // the physical release is consumed too
}

@(private = "file")
game_menu_test_menu :: proc(m: ^engine.Game_Menu, controls: ^engine.Input_Action_Map, dir: string) {
    engine.game_menu_init(m, "Test Game", dir, controls, GAME_MENU_TEST_CONTROLS, GAME_MENU_TEST_REBINDABLE[:])
}

// The shared flow has the starter pages, including direct Controls and Title
// entries, and adds rebindable menu actions after the game's gameplay actions.
@(test)
test_game_menu_pages_and_items :: proc(t: ^testing.T) {
    controls: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&controls)
    ok, line := engine.input_action_map_load_text(&controls, GAME_MENU_TEST_CONTROLS)
    testing.expect(t, ok)
    testing.expect_value(t, line, 0)
    m: engine.Game_Menu
    game_menu_test_menu(&m, &controls, test_tmpdir(t, "game_menu_pages"))

    engine.game_menu_open(&m, .Title)
    items := engine.game_menu_items(&m)
    testing.expect_value(t, len(items), 4)
    testing.expect_value(t, items[0].label, "Play")
    testing.expect_value(t, items[2].label, "Controls")
    testing.expect_value(t, items[3].label, "Quit")

    engine.game_menu_open(&m, .Pause)
    items = engine.game_menu_items(&m)
    testing.expect_value(t, len(items), 5)
    testing.expect_value(t, items[0].label, "Resume")
    testing.expect_value(t, items[3].label, "Title")
    testing.expect_value(t, items[4].label, "Quit")

    engine.game_menu_open(&m, .Settings)
    testing.expect_value(t, len(engine.game_menu_items(&m)), 6)
    engine.game_menu_open(&m, .Controls)
    items = engine.game_menu_items(&m)
    testing.expect_value(t, engine.game_menu_control_count(&m), 8)
    testing.expect_value(t, len(items), 10) // eight bindings + reset + Back
    testing.expect_value(t, items[0].label, "Jump")
    testing.expect_value(t, items[1].label, "Move left")
    testing.expect_value(t, engine.game_menu_control_name(&m, 2), "menu_up")
    testing.expect_value(t, engine.game_menu_control_name(&m, 7), "menu_back")
    testing.expect_value(t, items[8].label, "Reset to defaults")

    names := [?]string{"title", "pause", "settings", "controls"}
    pages := [?]engine.Game_Menu_Page{.Title, .Pause, .Settings, .Controls}
    for name, i in names {
        got, found := engine.game_menu_page_from_string(name)
        testing.expect(t, found)
        testing.expect_value(t, got, pages[i])
    }
    _, found := engine.game_menu_page_from_string("gameplay")
    testing.expect(t, !found)
}

// Opening and closing both consume the frame. Confirm follows menu_confirm,
// not a gameplay key that happens to be Space. Escape on Title does not quit.
@(test)
test_game_menu_frame_gate_and_navigation :: proc(t: ^testing.T) {
    controls: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&controls)
    engine.input_action_map_load_text(&controls, GAME_MENU_TEST_CONTROLS)
    m: engine.Game_Menu
    game_menu_test_menu(&m, &controls, test_tmpdir(t, "game_menu_frames"))
    input: engine.InputState

    res := engine.game_menu_update(&m, &input)
    testing.expect(t, !res.handled && !m.open)
    game_menu_test_press(&input, .ESCAPE)
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, res.handled && res.opened && m.open)
    testing.expect(t, res.click) // opening Pause is a click
    testing.expect_value(t, engine.game_menu_page(&m), engine.Game_Menu_Page.Pause)
    res = engine.game_menu_update(&m, &input) // a second fixed update sees the same Escape edge
    testing.expect(t, res.handled && m.open && !res.closed)
    testing.expect(t, !res.click) // ... and makes no second click
    testing.expect_value(t, engine.game_menu_page(&m), engine.Game_Menu_Page.Pause)

    game_menu_test_press(&input, .SPACE) // gameplay jump, deliberately not menu_confirm below
    engine.input_action_clear(&controls, "menu_confirm")
    engine.input_action_bind_key(&controls, "menu_confirm", .RETURN)
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, res.handled && m.open && !res.closed)
    testing.expect(t, !res.click) // a key that does nothing in the menu is silent

    game_menu_test_release(&m, &input)
    game_menu_test_press(&input, .RETURN)
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, res.handled && res.closed && !m.open)
    testing.expect(t, res.click)
    res = engine.game_menu_update(&m, &input) // the same confirm cannot start another action
    testing.expect(t, res.handled && !m.open)
    input = {}
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, res.handled) // releasing confirm is consumed too
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, !res.handled) // simulation resumes on the following frame

    engine.game_menu_open(&m, .Title)
    game_menu_test_press(&input, .ESCAPE)
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, res.handled && m.open && !res.quit)
    game_menu_test_release(&m, &input)
    game_menu_test_press(&input, .RETURN)
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, res.handled && res.closed && !m.open)

    engine.game_menu_open(&m, .Pause)
    m.ui.cursor[m.ui.depth] = 3
    game_menu_test_press(&input, .RETURN)
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, res.handled && res.to_title && m.open)
    testing.expect_value(t, engine.game_menu_page(&m), engine.Game_Menu_Page.Title)

    engine.game_menu_open(&m, .Pause)
    m.ui.cursor[m.ui.depth] = 4
    game_menu_test_press(&input, .RETURN)
    input.keys_prev[int(SDL.Scancode.RETURN)] = true // held, not a new press
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, !res.quit)
    game_menu_test_press(&input, .RETURN)
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, res.quit && m.open)
}

// Gameplay and menu bindings capture through the same action map, reset from
// its default text, and persist with settings in the game's own data folder.
@(test)
test_game_menu_rebind_reset_and_files :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "game_menu_files")
    controls: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&controls)
    engine.input_action_map_load_text(&controls, GAME_MENU_TEST_CONTROLS)
    m: engine.Game_Menu
    game_menu_test_menu(&m, &controls, dir)
    m.settings.music = 0.3
    engine.game_menu_open(&m, .Controls)
    input: engine.InputState

    game_menu_test_press(&input, .RETURN)
    res := engine.game_menu_update(&m, &input)
    testing.expect(t, res.handled)
    testing.expect_value(t, m.capturing, 0)
    game_menu_test_release(&m, &input)
    game_menu_test_press(&input, .J)
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, res.changed)
    testing.expect_value(t, m.capturing, -1)
    testing.expect_value(t, engine.input_action_binding_text(&controls, "jump"), "J  ·  Pad A")

    game_menu_test_release(&m, &input)
    m.ui.cursor[m.ui.depth] = 2 // menu_up, after jump and move_left
    game_menu_test_press(&input, .RETURN)
    engine.game_menu_update(&m, &input)
    testing.expect_value(t, m.capturing, 2)
    game_menu_test_release(&m, &input)
    game_menu_test_press(&input, .I)
    engine.game_menu_update(&m, &input)
    testing.expect_value(t, engine.input_action_binding_text(&controls, "menu_up"), "I  ·  Pad Up")
    game_menu_test_press(&input, .I)
    testing.expect(t, engine.ui_menu_nav_actions(&input, &controls).up)
    game_menu_test_press(&input, .W)
    testing.expect(t, !engine.ui_menu_nav_actions(&input, &controls).up)

    game_menu_test_release(&m, &input)
    game_menu_test_press(&input, .ESCAPE)
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, res.saved)

    loaded_controls: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&loaded_controls)
    engine.input_action_map_load_text(&loaded_controls, GAME_MENU_TEST_CONTROLS)
    loaded: engine.Game_Menu
    game_menu_test_menu(&loaded, &loaded_controls, dir)
    testing.expect(t, engine.game_menu_load(&loaded))
    testing.expect_value(t, loaded.settings.music, f32(0.3))
    testing.expect_value(t, engine.input_action_binding_text(&loaded_controls, "jump"), "J  ·  Pad A")
    testing.expect_value(t, engine.input_action_binding_text(&loaded_controls, "menu_up"), "I  ·  Pad Up")
    testing.expect_value(t, engine.input_action_binding_text(&loaded_controls, "pause"), "Escape  ·  Pad Start")

    engine.game_menu_open(&m, .Controls)
    m.ui.cursor[m.ui.depth] = engine.game_menu_control_count(&m)
    game_menu_test_press(&input, .RETURN)
    res = engine.game_menu_update(&m, &input)
    testing.expect(t, res.changed)
    testing.expect_value(t, engine.input_action_binding_text(&controls, "jump"), "Space  ·  Pad A")
    testing.expect_value(t, engine.input_action_binding_text(&controls, "menu_up"), "Up, W  ·  Pad Up")
}

// A binding is taken only from actions of its own context: gameplay keys never
// take menu keys away (or the reverse), gameplay keys still move between
// gameplay actions, and the menu rows follow a long, cut gameplay list.
@(test)
test_game_menu_rebind_contexts :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "game_menu_contexts")
    controls: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&controls)
    engine.input_action_map_load_text(&controls, GAME_MENU_TEST_CONTROLS)
    m: engine.Game_Menu
    game_menu_test_menu(&m, &controls, dir)
    engine.game_menu_open(&m, .Controls)
    input: engine.InputState

    // move_left -> Up: menu_up keeps Up
    m.ui.cursor[m.ui.depth] = 1
    game_menu_test_press(&input, .RETURN)
    engine.game_menu_update(&m, &input)
    testing.expect_value(t, m.capturing, 1)
    game_menu_test_release(&m, &input)
    game_menu_test_press(&input, .UP)
    engine.game_menu_update(&m, &input)
    testing.expect_value(t, engine.input_action_binding_text(&controls, "move_left"), "Up")
    testing.expect_value(t, engine.input_action_binding_text(&controls, "menu_up"), "Up, W  ·  Pad Up")

    // jump -> Up: taken from move_left (same context), menu_up still keeps it
    game_menu_test_release(&m, &input)
    m.ui.cursor[m.ui.depth] = 0
    game_menu_test_press(&input, .RETURN)
    engine.game_menu_update(&m, &input)
    game_menu_test_release(&m, &input)
    game_menu_test_press(&input, .UP)
    engine.game_menu_update(&m, &input)
    testing.expect_value(t, engine.input_action_binding_text(&controls, "jump"), "Up  ·  Pad A")
    testing.expect_value(t, engine.input_action_binding_text(&controls, "move_left"), "-")
    testing.expect_value(t, engine.input_action_binding_text(&controls, "menu_up"), "Up, W  ·  Pad Up")

    // menu_back -> Up: taken from menu_up (same context), jump keeps it
    game_menu_test_release(&m, &input)
    m.ui.cursor[m.ui.depth] = 2 + 5 // menu_back
    game_menu_test_press(&input, .RETURN)
    engine.game_menu_update(&m, &input)
    game_menu_test_release(&m, &input)
    game_menu_test_press(&input, .UP)
    engine.game_menu_update(&m, &input)
    testing.expect_value(t, engine.input_action_binding_text(&controls, "menu_back"), "Up  ·  Pad B")
    testing.expect_value(t, engine.input_action_binding_text(&controls, "menu_up"), "W  ·  Pad Up") // same context: taken
    testing.expect_value(t, engine.input_action_binding_text(&controls, "jump"), "Up  ·  Pad A")    // other context: kept

    // more gameplay names than a page holds: the list is cut and the six menu rows follow
    long: [engine.GAME_MENU_MAX_GAME_ACTIONS + 10]string
    for i in 0 ..< len(long) { long[i] = "act" }
    cut: engine.Game_Menu
    engine.game_menu_init(&cut, "Cut", dir, &controls, GAME_MENU_TEST_CONTROLS, long[:])
    n := engine.GAME_MENU_MAX_GAME_ACTIONS
    testing.expect_value(t, engine.game_menu_control_count(&cut), n + engine.GAME_MENU_ACTION_COUNT)
    testing.expect_value(t, engine.game_menu_control_name(&cut, n - 1), "act")
    testing.expect_value(t, engine.game_menu_control_name(&cut, n), "menu_up")
    testing.expect_value(t, engine.game_menu_control_name(&cut, n + 5), "menu_back")
}

// On-screen hints read an action's first binding, so they follow rebinding.
@(test)
test_input_action_key_text :: proc(t: ^testing.T) {
    controls: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&controls)
    engine.input_action_map_load_text(&controls, "jump: SPACE PAD_A\nfire: MOUSE_LEFT\nstart: PAD_START\n")
    testing.expect_value(t, engine.input_action_key_text(&controls, "jump"), "Space")
    testing.expect_value(t, engine.input_action_key_text(&controls, "fire"), "Mouse Left")
    testing.expect_value(t, engine.input_action_key_text(&controls, "start"), "Pad Start")
    testing.expect_value(t, engine.input_action_key_text(&controls, "missing"), "-")
    a := engine.input_action_find(&controls, "jump")
    a.nkeys = 0
    engine.input_action_bind_key(&controls, "jump", .K)
    testing.expect_value(t, engine.input_action_key_text(&controls, "jump"), "K")
    engine.input_action_bind_key(&controls, "start", .RETURN)
    testing.expect_value(t, engine.input_action_key_text(&controls, "start"), "Enter")
}

// A Controls page longer than the view scrolls: every one of 40 gameplay
// actions (and the six menu rows, reset and Back) can be reached with the
// menu keys, the selected row is always among the rows drawn, and the last
// gameplay action can be rebound.
@(test)
test_game_menu_controls_scroll :: proc(t: ^testing.T) {
    ACTIONS :: 40
    b := strings.builder_make(context.temp_allocator)
    names: [ACTIONS]string
    for i in 0 ..< ACTIONS {
        names[i] = fmt.tprintf("act_%02d", i)
        fmt.sbprintf(&b, "%s: F%d\n", names[i], 1 + i % 12)
    }
    strings.write_string(&b, "pause: ESCAPE\n")
    strings.write_string(&b, engine.UI_MENU_CONTROLS_DEFAULT)
    text := strings.to_string(b)
    controls: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&controls)
    engine.input_action_map_load_text(&controls, text)
    m: engine.Game_Menu
    engine.game_menu_init(&m, "Long", test_tmpdir(t, "game_menu_scroll"), &controls, text, names[:])
    count := engine.game_menu_control_count(&m)
    testing.expect_value(t, count, ACTIONS + engine.GAME_MENU_ACTION_COUNT) // nothing cut
    testing.expect_value(t, engine.game_menu_control_name(&m, ACTIONS - 1), "act_39")
    engine.game_menu_open(&m, .Controls)
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    draw :: proc(ui: ^engine.Ui, m: ^engine.Game_Menu, screen: [2]f32) {
        engine.ui_hud_begin(ui)
        engine.game_menu_draw(m, ui, screen)
        engine.ui_end(ui)
    }
    rows := count + 2 // reset and Back
    for screen in ([?][2]f32{{640, 360}, {1280, 720}}) {
        engine.game_menu_open(&m, .Controls)
        draw(&ui, &m, screen)
        testing.expect(t, m.ui.nrows < rows)    // it scrolls, it does not cut or shrink away
        testing.expect(t, m.ui.scale >= engine.UI_MENU_STYLE_DEFAULT.scale * 0.8 * engine.UI_MENU_MIN_SHRINK - 0.001) // and stays readable
        testing.expect_value(t, m.ui.first, 0)
        testing.expect(t, m.ui.more[0].w == 0 && m.ui.more[1].w > 0)
        input: engine.InputState
        for step in 1 ..< rows + 1 { // down through every row and wrap to the first
            input = {}
            input.keys[int(SDL.Scancode.DOWN)] = true
            engine.game_menu_update(&m, &input)
            input = {}
            engine.game_menu_update(&m, &input)
            draw(&ui, &m, screen)
            cur := m.ui.cursor[m.ui.depth]
            testing.expect_value(t, cur, step % rows)
            testing.expect(t, cur >= m.ui.first && cur < m.ui.first + m.ui.nrows) // the selection is drawn
            if cur == rows - 1 { testing.expect(t, m.ui.more[0].w > 0 && m.ui.more[1].w == 0) }
        }
        testing.expect_value(t, m.ui.first, 0)
    }
    // rebind the last gameplay action, reached with the keys
    engine.game_menu_open(&m, .Controls)
    input: engine.InputState
    for _ in 0 ..< ACTIONS - 1 {
        input = {}
        input.keys[int(SDL.Scancode.DOWN)] = true
        engine.game_menu_update(&m, &input)
        input = {}
        engine.game_menu_update(&m, &input)
    }
    draw(&ui, &m, {640, 360})
    testing.expect(t, ACTIONS - 1 >= m.ui.first && ACTIONS - 1 < m.ui.first + m.ui.nrows)
    input = {}
    input.keys[int(SDL.Scancode.RETURN)] = true
    engine.game_menu_update(&m, &input)
    testing.expect_value(t, m.capturing, ACTIONS - 1)
    input = {}
    engine.game_menu_update(&m, &input)
    input = {}
    input.keys[int(SDL.Scancode.K)] = true
    engine.game_menu_update(&m, &input)
    testing.expect_value(t, engine.input_action_binding_text(&controls, "act_39"), "K")
}

// The Title hint reads the action map; a menu made without one still draws its
// Title page (with the default hint) instead of crashing.
@(test)
test_game_menu_title_without_controls :: proc(t: ^testing.T) {
    m: engine.Game_Menu
    engine.game_menu_init(&m, "No Map", "", nil, "", nil)
    engine.game_menu_open(&m, .Title)
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    engine.ui_hud_begin(&ui)
    engine.game_menu_draw(&m, &ui, {640, 360})
    testing.expect(t, len(engine.ui_end(&ui)) > 0)
    input: engine.InputState
    res := engine.game_menu_update(&m, &input) // no map: nothing to read, nothing pressed
    testing.expect(t, res.handled && !res.click)
}
