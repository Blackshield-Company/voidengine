package voidengine_test

// Exercise the two starters that share Game_Menu through their own wrappers.
// File state stays in the portable test directory; headless hashes pin the
// original smoke / seeded autopilot results.

import "core:os"
import "core:strings"
import "core:testing"
import SDL "vendor:sdl2"
import engine "../../src/core"
import game2d "../../templates/game2d"
import topdown "../../examples/topdown_rpg"
import testutil "../testutil"

@(private = "file")
starter_menu_key :: proc(input: ^engine.InputState, key: SDL.Scancode) {
    input^ = {}
    input.keys[int(key)] = true
}

@(private = "file")
starter_menu_mouse :: proc(input: ^engine.InputState, button: engine.Input_Mouse) {
    input^ = {}
    input.mouse_buttons[int(button)] = true
}

@(private = "file")
starter_menu_pad :: proc(input: ^engine.InputState, button: SDL.GameControllerButton) {
    input^ = {}
    input.pad_buttons[int(button)] = true
}

@(private = "file")
game2d_test_setup :: proc(t: ^testing.T, g: ^game2d.Game, e: ^engine.Engine, dir: string) {
    g.e = e
    g.data_dir = dir
    g.mixer = engine.audio_mixer_make()
    ok, line := engine.input_action_map_load_text(&g.controls, game2d.CONTROLS)
    testing.expect(t, ok)
    testing.expect_value(t, line, 0)
    game2d.settings_load(g)
}

@(private = "file")
game2d_test_key :: proc(g: ^game2d.Game, key: SDL.Scancode) -> bool {
    starter_menu_key(&g.e.input, key)
    return game2d.menu_update(g, 1)
}

@(private = "file")
game2d_test_release :: proc(g: ^game2d.Game) {
    g.e.input = {}
    _ = game2d.menu_update(g, 1)
}

@(private = "file")
game2d_test_capture :: proc(g: ^game2d.Game, row: int) {
    g.menu.ui.cursor[g.menu.ui.depth] = row
    game2d_test_key(g, .RETURN)
    game2d_test_release(g)
}

@(private = "file")
topdown_test_setup :: proc(t: ^testing.T, g: ^topdown.Game, e: ^engine.Engine, dir: string) {
    g.e = e
    g.data_dir = dir
    g.mixer = engine.audio_mixer_make()
    ok, line := engine.input_action_map_load_text(&g.controls, topdown.CONTROLS)
    testing.expect(t, ok)
    testing.expect_value(t, line, 0)
    topdown.settings_load(g)
}

@(private = "file")
topdown_test_key :: proc(g: ^topdown.Game, key: SDL.Scancode) -> bool {
    starter_menu_key(&g.e.input, key)
    return topdown.menu_update(g, 1)
}

@(private = "file")
topdown_test_release :: proc(g: ^topdown.Game) {
    g.e.input = {}
    _ = topdown.menu_update(g, 1)
}

@(private = "file")
topdown_test_capture :: proc(g: ^topdown.Game, row: int) {
    g.menu.ui.cursor[g.menu.ui.depth] = row
    topdown_test_key(g, .RETURN)
    topdown_test_release(g)
}

// The 2D template applies every volume row to its mixer, captures all three
// button kinds, navigates through a rebound menu action and reloads the files.
@(test)
test_game2d_menu_port_restart_and_rebinding :: proc(t: ^testing.T) {
    dir := testutil.test_tmpdir(t, "game2d_menu_port")
    g: game2d.Game
    e: engine.Engine
    game2d_test_setup(t, &g, &e, dir)
    defer engine.input_action_map_destroy(&g.controls)

    game2d.menu_open(&g, .Settings)
    for row in 0 ..< 3 {
        g.menu.ui.cursor[g.menu.ui.depth] = row
        testing.expect(t, game2d_test_key(&g, .LEFT))
        game2d_test_release(&g)
    }
    testing.expect_value(t, g.menu.settings.master, f32(0.9))
    testing.expect_value(t, g.menu.settings.music, f32(0.5))
    testing.expect_value(t, g.menu.settings.sfx, f32(0.9))
    testing.expect_value(t, g.mixer.master, f32(0.9))
    testing.expect_value(t, g.mixer.bus[.Music], f32(0.5))
    testing.expect_value(t, g.mixer.bus[.Sfx], f32(0.9))

    game2d.menu_open(&g, .Controls)
    jump_row := 4
    game2d_test_capture(&g, jump_row)
    starter_menu_key(&e.input, .K)
    testing.expect(t, game2d.menu_update(&g, 1))
    game2d_test_release(&g)
    game2d_test_capture(&g, jump_row)
    starter_menu_mouse(&e.input, .RIGHT)
    game2d.menu_update(&g, 1)
    game2d_test_release(&g)
    game2d_test_capture(&g, jump_row)
    starter_menu_pad(&e.input, .X)
    game2d.menu_update(&g, 1)
    game2d_test_release(&g)

    jump := engine.input_action_find(&g.controls, "jump")
    testing.expect(t, jump != nil)
    if jump != nil {
        testing.expect(t, jump.nkeys == 1 && jump.keys[0] == .K)
        testing.expect(t, jump.nmice == 1 && jump.mice[0] == .RIGHT)
        testing.expect(t, jump.npads == 1 && jump.pads[0] == .X)
    }
    hint := game2d.control_hint(&g.controls)
    testing.expect(t, strings.contains(hint, "K jump"))
    testing.expect(t, !strings.contains(hint, "Space jump"))

    menu_up_row := len(game2d.REBINDABLE)
    game2d_test_capture(&g, menu_up_row)
    starter_menu_key(&e.input, .I)
    game2d.menu_update(&g, 1)
    game2d_test_release(&g)
    testing.expect_value(t, engine.input_action_key_text(&g.controls, "menu_up"), "I")
    g.menu.ui.cursor[g.menu.ui.depth] = 3
    game2d_test_key(&g, .I)
    testing.expect_value(t, g.menu.ui.cursor[g.menu.ui.depth], 2)
    game2d_test_release(&g)
    game2d_test_key(&g, .W) // old menu_up key; gameplay bindings are a separate context
    testing.expect_value(t, g.menu.ui.cursor[g.menu.ui.depth], 2)
    game2d_test_release(&g)

    testing.expect(t, game2d_test_key(&g, .ESCAPE))
    game2d_test_release(&g)
    testing.expect(t, os.exists(testutil.test_tmpfile(dir, "settings.cfg")))
    testing.expect(t, os.exists(testutil.test_tmpfile(dir, "controls.cfg")))

    loaded: game2d.Game
    loaded_engine: engine.Engine
    game2d_test_setup(t, &loaded, &loaded_engine, dir)
    defer engine.input_action_map_destroy(&loaded.controls)
    testing.expect_value(t, loaded.menu.settings.master, f32(0.9))
    testing.expect_value(t, loaded.menu.settings.music, f32(0.5))
    testing.expect_value(t, loaded.menu.settings.sfx, f32(0.9))
    testing.expect_value(t, loaded.mixer.master, f32(0.9))
    testing.expect_value(t, loaded.mixer.bus[.Music], f32(0.5))
    testing.expect_value(t, loaded.mixer.bus[.Sfx], f32(0.9))
    loaded_jump := engine.input_action_find(&loaded.controls, "jump")
    testing.expect(t, loaded_jump != nil)
    if loaded_jump != nil {
        testing.expect(t, loaded_jump.nkeys == 1 && loaded_jump.keys[0] == .K)
        testing.expect(t, loaded_jump.nmice == 1 && loaded_jump.mice[0] == .RIGHT)
        testing.expect(t, loaded_jump.npads == 1 && loaded_jump.pads[0] == .X)
    }
    testing.expect_value(t, engine.input_action_key_text(&loaded.controls, "menu_up"), "I")
    testing.expect(t, strings.contains(game2d.control_hint(&loaded.controls), "K jump"))
}

// Topdown gets the same coverage, with its Talk objective as the visible hint.
@(test)
test_topdown_menu_port_restart_and_rebinding :: proc(t: ^testing.T) {
    dir := testutil.test_tmpdir(t, "topdown_menu_port")
    g: topdown.Game
    e: engine.Engine
    topdown_test_setup(t, &g, &e, dir)
    defer engine.input_action_map_destroy(&g.controls)

    topdown.menu_open(&g, .Settings)
    for row in 0 ..< 3 {
        g.menu.ui.cursor[g.menu.ui.depth] = row
        testing.expect(t, topdown_test_key(&g, .LEFT))
        topdown_test_release(&g)
    }
    testing.expect_value(t, g.menu.settings.master, f32(0.9))
    testing.expect_value(t, g.menu.settings.music, f32(0.5))
    testing.expect_value(t, g.menu.settings.sfx, f32(0.9))
    testing.expect_value(t, g.mixer.master, f32(0.9))
    testing.expect_value(t, g.mixer.bus[.Music], f32(0.5))
    testing.expect_value(t, g.mixer.bus[.Sfx], f32(0.9))

    topdown.menu_open(&g, .Controls)
    talk_row := 6
    topdown_test_capture(&g, talk_row)
    starter_menu_key(&e.input, .K)
    testing.expect(t, topdown.menu_update(&g, 1))
    topdown_test_release(&g)
    topdown_test_capture(&g, talk_row)
    starter_menu_mouse(&e.input, .LEFT)
    topdown.menu_update(&g, 1)
    topdown_test_release(&g)
    topdown_test_capture(&g, talk_row)
    starter_menu_pad(&e.input, .RIGHTSHOULDER)
    topdown.menu_update(&g, 1)
    topdown_test_release(&g)

    talk := engine.input_action_find(&g.controls, "talk")
    testing.expect(t, talk != nil)
    if talk != nil {
        testing.expect(t, talk.nkeys == 1 && talk.keys[0] == .K)
        testing.expect(t, talk.nmice == 1 && talk.mice[0] == .LEFT)
        testing.expect(t, talk.npads == 1 && talk.pads[0] == .RIGHTSHOULDER)
    }
    testing.expect_value(t, topdown.warden_hint(&g.controls), "Talk to the warden (K)")

    menu_up_row := len(topdown.REBINDABLE)
    topdown_test_capture(&g, menu_up_row)
    starter_menu_key(&e.input, .I)
    topdown.menu_update(&g, 1)
    topdown_test_release(&g)
    testing.expect_value(t, engine.input_action_key_text(&g.controls, "menu_up"), "I")
    testing.expect(t, strings.contains(engine.input_action_binding_text(&g.controls, "up"), "W"))
    g.menu.ui.cursor[g.menu.ui.depth] = 3
    topdown_test_key(&g, .I)
    testing.expect_value(t, g.menu.ui.cursor[g.menu.ui.depth], 2)
    topdown_test_release(&g)
    topdown_test_key(&g, .W)
    testing.expect_value(t, g.menu.ui.cursor[g.menu.ui.depth], 2)
    topdown_test_release(&g)

    testing.expect(t, topdown_test_key(&g, .ESCAPE))
    topdown_test_release(&g)
    testing.expect(t, os.exists(testutil.test_tmpfile(dir, "settings.cfg")))
    testing.expect(t, os.exists(testutil.test_tmpfile(dir, "controls.cfg")))

    loaded: topdown.Game
    loaded_engine: engine.Engine
    topdown_test_setup(t, &loaded, &loaded_engine, dir)
    defer engine.input_action_map_destroy(&loaded.controls)
    testing.expect_value(t, loaded.menu.settings.master, f32(0.9))
    testing.expect_value(t, loaded.menu.settings.music, f32(0.5))
    testing.expect_value(t, loaded.menu.settings.sfx, f32(0.9))
    testing.expect_value(t, loaded.mixer.master, f32(0.9))
    testing.expect_value(t, loaded.mixer.bus[.Music], f32(0.5))
    testing.expect_value(t, loaded.mixer.bus[.Sfx], f32(0.9))
    loaded_talk := engine.input_action_find(&loaded.controls, "talk")
    testing.expect(t, loaded_talk != nil)
    if loaded_talk != nil {
        testing.expect(t, loaded_talk.nkeys == 1 && loaded_talk.keys[0] == .K)
        testing.expect(t, loaded_talk.nmice == 1 && loaded_talk.mice[0] == .LEFT)
        testing.expect(t, loaded_talk.npads == 1 && loaded_talk.pads[0] == .RIGHTSHOULDER)
    }
    testing.expect_value(t, engine.input_action_key_text(&loaded.controls, "menu_up"), "I")
    testing.expect_value(t, topdown.warden_hint(&loaded.controls), "Talk to the warden (K)")
}

// The 2D template's --smoke route finishes the room and keeps its exact serialized end state.
@(test)
test_game2d_menu_port_headless_unchanged :: proc(t: ^testing.T) {
    s: game2d.Sim
    game2d.sim_init(&s)
    defer game2d.sim_destroy(&s)
    for i in 0 ..< 600 {
        game2d.sim_step(&s, game2d.smoke_input(i))
        testing.expect(t, !game2d.smoke_in_wall(&s))
    }
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    game2d.sim_save(&s, &w)
    testing.expect_value(t, engine.ser_hash(w.buf[:]), u64(0xc4152194a544a367))
    testing.expect_value(t, s.steps, 600)
    testing.expect_value(t, engine.inventory_count(&s.bag, "coin"), len(s.coins))
    testing.expect(t, s.won) // SMOKE_ROUTE takes every coin and leaves by the door
}

// Both original topdown --seed routes finish at the same step: with the
// game kit unused (autopilot use_kit = false: no equipping, abilities or
// draughts) the hero walks and fights exactly as before the kit. The state
// hashes (which now include the bag, the quests and the casters) are pinned
// for that route and for the route that uses the kit.
@(test)
test_topdown_menu_port_headless_unchanged :: proc(t: ^testing.T) {
    seeds := [2]u64{1, 2}
    steps := [2]int{671, 675}
    hashes := [2]u64{0xdab91f643bb1d43d, 0xdd3c721f5b1180a}
    kit_steps := [2]int{476, 482}
    kit_hashes := [2]u64{0x856d96f996bca84d, 0xafa6659bc63aff50}
    for use_kit in ([]bool{false, true}) {
        for seed, i in seeds {
            s: topdown.Sim
            topdown.sim_init(&s, seed)
            for step in 0 ..< 60 * 120 {
                if s.done { break }
                topdown.sim_step(&s, topdown.autopilot(&s, use_kit))
                ok, why := topdown.sim_check(&s)
                testing.expectf(t, ok, "seed %d step %d: %s", seed, step, why)
                if !ok { break }
            }
            testing.expect(t, s.done)
            testing.expect_value(t, s.kills, len(s.slimes))
            testing.expect_value(t, s.steps, use_kit ? kit_steps[i] : steps[i])
            testing.expect_value(t, topdown.sim_hash(&s), use_kit ? kit_hashes[i] : hashes[i])
            topdown.sim_destroy(&s)
        }
    }
}
