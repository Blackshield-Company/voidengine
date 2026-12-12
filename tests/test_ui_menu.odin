package voidengine_test

import "core:os"
import "core:testing"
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
    dir := "/tmp/ve_game_settings_test"
    os.remove_all(dir)
    defer os.remove_all(dir)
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
