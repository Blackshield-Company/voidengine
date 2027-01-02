package voidengine_test

import "core:os"
import "core:testing"
import SDL "vendor:sdl2"
import engine "../src/core"

@(test)
test_split_view_rects :: proc(t: ^testing.T) {
    r, n := engine.split_view_rects(1, .Auto, {1280, 720})
    testing.expect_value(t, n, 1)
    testing.expect_value(t, r[0], engine.Ui_Rect{0, 0, 1280, 720})
    // two players on a wide screen: top / bottom, with the gap between
    r, n = engine.split_view_rects(2, .Auto, {1280, 720}, 4)
    testing.expect_value(t, n, 2)
    testing.expect_value(t, r[0], engine.Ui_Rect{0, 0, 1280, 358})
    testing.expect_value(t, r[1], engine.Ui_Rect{0, 362, 1280, 358})
    // side by side when asked (or on a tall screen)
    r, n = engine.split_view_rects(2, .Vertical, {1280, 720}, 0)
    testing.expect_value(t, r[0], engine.Ui_Rect{0, 0, 640, 720})
    testing.expect_value(t, r[1], engine.Ui_Rect{640, 0, 640, 720})
    testing.expect_value(t, engine.split_layout_resolve(2, .Auto, {720, 1280}), engine.Split_Layout.Vertical)
    // three and four: quarters; three leaves the fourth free
    r, n = engine.split_view_rects(4, .Horizontal, {1280, 720}, 2)
    testing.expect_value(t, n, 4)
    testing.expect_value(t, r[3], engine.Ui_Rect{641, 361, 639, 359})
    spare, ok := engine.split_view_spare(3, {1280, 720}, 2)
    testing.expect(t, ok)
    testing.expect_value(t, spare, r[3])
    _, ok = engine.split_view_spare(2, {1280, 720})
    testing.expect(t, !ok)
    _, n = engine.split_view_rects(9, .Auto, {100, 100})
    testing.expect_value(t, n, 4)
    // views never overlap and stay on the screen
    for k in 1 ..= 4 {
        rr, c := engine.split_view_rects(k, .Auto, {1280, 720}, 4)
        for i in 0 ..< c {
            a := rr[i]
            testing.expect(t, a.x >= 0 && a.y >= 0 && a.x + a.w <= 1280 && a.y + a.h <= 720)
            for j in i + 1 ..< c {
                b := rr[j]
                overlap := a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h
                testing.expect(t, !overlap)
            }
        }
    }
    testing.expect(t, engine.split_view_cost(2) > 1 && engine.split_view_cost(4) > engine.split_view_cost(2))
}

@(test)
test_camera2d_frame_points :: proc(t: ^testing.T) {
    pts := [][2]f32{{100, 100}, {500, 300}}
    c, z, fits := engine.camera2d_frame_points(pts, {800, 600}, margin = 50, min_zoom = 0.25, max_zoom = 2)
    testing.expect_value(t, c, [2]f32{300, 200})
    // 400 x 200 apart in a 700 x 500 frame: limited by x (700 / 400)
    testing.expect(t, abs(z - 1.75) < 1e-5)
    testing.expect(t, fits)
    // too far apart for the minimum zoom: clamped and reported
    far := [][2]f32{{0, 0}, {100000, 0}}
    _, z, fits = engine.camera2d_frame_points(far, {800, 600}, 50, 0.25, 2)
    testing.expect_value(t, z, f32(0.25))
    testing.expect(t, !fits)
    // one player: the maximum zoom
    _, z, _ = engine.camera2d_frame_points(pts[:1], {800, 600}, 50, 0.25, 2)
    testing.expect_value(t, z, f32(2))
    cam: engine.Camera2D
    engine.camera2d_frame_follow(&cam, {300, 200}, 2, {800, 600}, 0)
    testing.expect_value(t, cam.center, [2]f32{300, 200})
    testing.expect_value(t, cam.view, [2]f32{400, 300})
}

PAD_TEXT :: "throttle: PAD_A\nfire: PAD_X\naxis steer: PAD_LEFTX\n"
KBL_TEXT :: "throttle: W\nfire: LSHIFT\nsteer_left: A\nsteer_right: D\naxis steer: -steer_left +steer_right\n"
KBR_TEXT :: "throttle: UP\nfire: RCTRL\nsteer_left: LEFT\nsteer_right: RIGHT\naxis steer: -steer_left +steer_right\n"

script_frame :: proc(input: ^engine.InputState) { engine.input_script_frame(input) }

@(test)
test_input_players_join_leave :: proc(t: ^testing.T) {
    ps: engine.Input_Players
    defer engine.input_players_destroy(&ps)
    engine.input_players_init(&ps, 4, {pad = PAD_TEXT, keyboard_left = KBL_TEXT, keyboard_right = KBR_TEXT}, min_players = 2)
    input := new(engine.InputState)
    defer free(input)
    testing.expect_value(t, engine.input_pad_attach_virtual(input, 0), 0)
    testing.expect_value(t, engine.input_pad_attach_virtual(input, 1), 1)
    // Enter: the right half joins as player 1
    script_frame(input)
    input.keys[int(SDL.Scancode.RETURN)] = true
    j := engine.input_players_join_update(&ps, input)
    testing.expect_value(t, j.joined, 0)
    testing.expect(t, !j.start)
    testing.expect_value(t, ps.players[0].device.kind, engine.Input_Device_Kind.Keyboard_Right)
    // Enter again with one player: no start (min 2)
    script_frame(input)
    script_frame(input)
    input.keys[int(SDL.Scancode.RETURN)] = true
    j = engine.input_players_join_update(&ps, input)
    testing.expect(t, !j.start && j.joined < 0)
    // pad 1 presses A: player 2
    script_frame(input)
    engine.input_script_pad_button(input, 1, .A)
    j = engine.input_players_join_update(&ps, input)
    testing.expect_value(t, j.joined, 1)
    testing.expect_value(t, ps.players[1].device, engine.Input_Device{kind = .Pad, pad = 1})
    testing.expect_value(t, engine.input_players_count(&ps), 2)
    // the whole keyboard cannot join next to a half
    testing.expect_value(t, engine.input_players_join(&ps, {kind = .Keyboard}), -1)
    // pad 1 again: start
    script_frame(input)
    script_frame(input)
    engine.input_script_pad_button(input, 1, .START)
    j = engine.input_players_join_update(&ps, input)
    testing.expect(t, j.start)
    // player 1 leaves with Backspace: the pad player becomes player 1
    script_frame(input)
    input.keys[int(SDL.Scancode.BACKSPACE)] = true
    j = engine.input_players_join_update(&ps, input)
    testing.expect_value(t, j.left, 0)
    testing.expect_value(t, ps.players[0].device, engine.Input_Device{kind = .Pad, pad = 1})
    testing.expect_value(t, engine.input_players_count(&ps), 1)
}

@(test)
test_input_players_views_and_hotplug :: proc(t: ^testing.T) {
    ps: engine.Input_Players
    defer engine.input_players_destroy(&ps)
    engine.input_players_init(&ps, 4, {pad = PAD_TEXT, keyboard_left = KBL_TEXT, keyboard_right = KBR_TEXT})
    input := new(engine.InputState)
    defer free(input)
    engine.input_pad_attach_virtual(input, 0)
    engine.input_pad_attach_virtual(input, 2)
    testing.expect_value(t, engine.input_players_join(&ps, {kind = .Keyboard_Left}), 0)
    testing.expect_value(t, engine.input_players_join(&ps, {kind = .Keyboard_Right}), 1)
    testing.expect_value(t, engine.input_players_join(&ps, {kind = .Pad, pad = 2}), 2)
    testing.expect_value(t, engine.input_players_join(&ps, {kind = .Pad, pad = 2}), -1) // taken
    // each player only sees its own device
    script_frame(input)
    testing.expect(t, engine.input_script_player_hold(&ps, input, 0, "throttle"))  // W
    testing.expect(t, engine.input_script_player_axis(&ps, input, 2, "steer", -0.5)) // pad 2 stick
    testing.expect(t, engine.input_script_player_axis(&ps, input, 1, "steer", 1))    // RIGHT
    v0 := engine.input_players_view(&ps, input, 0)
    v1 := engine.input_players_view(&ps, input, 1)
    v2 := engine.input_players_view(&ps, input, 2)
    testing.expect(t, engine.input_action_held(&ps.players[0].controls, &v0, "throttle"))
    testing.expect(t, !engine.input_action_held(&ps.players[1].controls, &v1, "throttle"))
    testing.expect(t, !engine.input_action_held(&ps.players[2].controls, &v2, "throttle"))
    testing.expect_value(t, engine.input_axis_value(&ps.players[1].controls, &v1, "steer"), f32(1))
    testing.expect_value(t, engine.input_axis_value(&ps.players[0].controls, &v0, "steer"), f32(0))
    testing.expect(t, abs(engine.input_axis_value(&ps.players[2].controls, &v2, "steer") + 0.5) < 1e-4)
    // a pad press reaches only its player, with edges
    script_frame(input)
    engine.input_script_pad_button(input, 2, .X)
    v2 = engine.input_players_view(&ps, input, 2)
    testing.expect(t, engine.input_action_pressed(&ps.players[2].controls, &v2, "fire"))
    script_frame(input)
    engine.input_script_pad_button(input, 2, .X)
    v2 = engine.input_players_view(&ps, input, 2)
    testing.expect(t, !engine.input_action_pressed(&ps.players[2].controls, &v2, "fire"))
    // unplug pad 2: the player is lost and sees nothing ...
    engine.input_pad_detach(input, 2)
    h := engine.input_players_hotplug(&ps, input)
    testing.expect_value(t, h.lost, 2)
    testing.expect(t, ps.players[2].lost)
    script_frame(input)
    engine.input_script_pad_button(input, 2, .X)
    v2 = engine.input_players_view(&ps, input, 2)
    testing.expect(t, !engine.input_action_held(&ps.players[2].controls, &v2, "fire"))
    // ... an idle pad that was already there (pad 0) is not taken ...
    h = engine.input_players_hotplug(&ps, input)
    testing.expect_value(t, h.found, -1)
    // ... a pad plugged in after the loss is, in any slot
    script_frame(input)
    engine.input_pad_attach_virtual(input, 3)
    testing.expect(t, input.pads_changed)
    h = engine.input_players_hotplug(&ps, input)
    testing.expect_value(t, h.found, 2)
    testing.expect_value(t, ps.players[2].device.pad, 3)
    testing.expect(t, !ps.players[2].lost)
}

@(test)
test_input_players_saved_bindings :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "players")
    ps: engine.Input_Players
    engine.input_players_init(&ps, 2, {pad = PAD_TEXT, keyboard_right = KBR_TEXT}, data_dir = dir)
    input := new(engine.InputState)
    defer free(input)
    engine.input_pad_attach_virtual(input, 0)
    engine.input_players_join(&ps, {kind = .Keyboard_Right})
    engine.input_players_join(&ps, {kind = .Pad, pad = 0})
    // player 2 rebinds fire to pad B
    engine.input_action_clear(&ps.players[1].controls, "fire")
    engine.input_action_bind_pad(&ps.players[1].controls, "fire", .B)
    testing.expect(t, engine.input_players_save(&ps))
    _, err := os.stat(test_tmpfile(dir, "controls_p2_pad.cfg"), context.temp_allocator)
    testing.expect(t, err == nil)
    engine.input_players_destroy(&ps)
    // a new session: player 2 on a pad gets the saved layout back
    engine.input_players_init(&ps, 2, {pad = PAD_TEXT, keyboard_right = KBR_TEXT}, data_dir = dir)
    defer engine.input_players_destroy(&ps)
    engine.input_players_join(&ps, {kind = .Keyboard_Right})
    engine.input_players_join(&ps, {kind = .Pad, pad = 0})
    a := engine.input_action_find(&ps.players[1].controls, "fire")
    testing.expect(t, a != nil && a.npads == 1 && a.pads[0] == .B)
    engine.input_players_reset_controls(&ps, 1)
    a = engine.input_action_find(&ps.players[1].controls, "fire")
    testing.expect(t, a != nil && a.pads[0] == .X)
}

@(test)
test_settings_phase2_keys :: proc(t: ^testing.T) {
    s := engine.GAME_SETTINGS_DEFAULT
    testing.expect_value(t, s.players, 1)
    testing.expect(t, s.haptics)
    s.players, s.split = 3, .Vertical
    s.audio_offset_ms, s.video_offset_ms = 42.5, -12
    s.haptics, s.haptics_strength, s.touch_controls = false, 0.3, .On
    text := engine.game_settings_to_text(s, context.temp_allocator)
    got, ok := engine.game_settings_from_text(text)
    testing.expect(t, ok)
    testing.expect_value(t, got, s)
    // out of range values are refused (the default stays) or clamped
    bad, bok := engine.game_settings_from_text("players 9\nsplit diagonal\naudio_offset_ms 9000\n")
    testing.expect(t, !bok)
    testing.expect_value(t, bad.players, 1)
    testing.expect_value(t, bad.split, engine.Split_Layout.Auto)
    testing.expect_value(t, bad.audio_offset_ms, f32(500))
    testing.expect(t, engine.touch_controls_shown(.Auto, true) && !engine.touch_controls_shown(.Auto, false) && engine.touch_controls_shown(.On, false))
}

@(test)
test_quality_auto_views :: proc(t: ^testing.T) {
    q: engine.R3D_Quality_Auto
    engine.r3d_quality_auto_init(&q, .Very_High)
    engine.r3d_quality_auto_set_views(&q, 2)
    testing.expect_value(t, q.tier, engine.R3D_Quality_Tier.High)
    testing.expect(t, q.changed)
    q.changed = false
    engine.r3d_quality_auto_set_views(&q, 4)
    testing.expect_value(t, q.tier, engine.R3D_Quality_Tier.Medium)
    engine.r3d_quality_auto_set_views(&q, 1)
    testing.expect_value(t, q.tier, engine.R3D_Quality_Tier.Very_High)
    // the clamps hold
    q.min_tier = .High
    engine.r3d_quality_auto_set_views(&q, 4)
    testing.expect_value(t, q.tier, engine.R3D_Quality_Tier.High)
}
