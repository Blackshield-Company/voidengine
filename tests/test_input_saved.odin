package voidengine_test

// Saved controls and settings: whatever a player can press can be bound,
// written and read back, and a damaged or interrupted file costs as little as
// possible.

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import engine "../src/core"
import SDL "vendor:sdl2"

// Every key code the keyboard can send, also those SDL has no name for (media
// and vendor keys): one of them must not make the whole file unreadable.
@(test)
test_input_saved_every_key_round_trips :: proc(t: ^testing.T) {
    for code in 0 ..< 512 {
        m, n: engine.Input_Action_Map
        defer { engine.input_action_map_destroy(&m); engine.input_action_map_destroy(&n) }
        in_: engine.InputState
        in_.keys[code] = true
        engine.input_action_bind_key(&m, "run", .LSHIFT)
        res, _ := engine.input_action_capture(&m, &in_, "jump")
        if SDL.Scancode(code) == .ESCAPE { continue }
        testing.expect_value(t, res, engine.Input_Capture_Result.Bound)
        text := engine.input_action_map_to_text(&m, context.temp_allocator)
        ok, line := engine.input_action_map_load_text(&n, text)
        testing.expectf(t, ok, "key %d: line %d of %q", code, line, text)
        if !ok { return }
        testing.expect_value(t, int(engine.input_action_find(&n, "jump").keys[0]), code)
        free_all(context.temp_allocator)
    }
}

@(test)
test_input_saved_every_pad_button_round_trips :: proc(t: ^testing.T) {
    probe: engine.InputState
    for b in 0 ..< len(probe.pad_buttons) {
        m, n: engine.Input_Action_Map
        defer { engine.input_action_map_destroy(&m); engine.input_action_map_destroy(&n) }
        in_: engine.InputState
        in_.pad_buttons[b] = true
        res, _ := engine.input_action_capture(&m, &in_, "jump")
        testing.expect_value(t, res, engine.Input_Capture_Result.Bound)
        text := engine.input_action_map_to_text(&m, context.temp_allocator)
        ok, _ := engine.input_action_map_load_text(&n, text)
        testing.expectf(t, ok, "button %d: %q", b, text)
        if ok { testing.expect_value(t, int(engine.input_action_find(&n, "jump").pads[0]), b) }
    }
}

@(test)
test_input_saved_bad_key_numbers :: proc(t: ^testing.T) {
    for tok in ([]string{"KEY_", "KEY_-1", "KEY_512", "KEY_99999999999", "KEY_x", "BAD"}) {
        m: engine.Input_Action_Map
        defer engine.input_action_map_destroy(&m)
        ok, line := engine.input_action_map_load_text(&m, fmt.tprintf("jump: %s\n", tok))
        testing.expectf(t, !ok && line == 1, "%s", tok)
    }
}

@(test)
test_input_saved_axis_scale_is_a_number :: proc(t: ^testing.T) {
    for bad in ([]string{"axis look: MOUSE_X*-1\n", "axis look: MOUSE_X*nan\n", "axis look: MOUSE_X*inf\n"}) {
        m: engine.Input_Action_Map
        defer engine.input_action_map_destroy(&m)
        ok, _ := engine.input_action_map_load_text(&m, bad)
        testing.expectf(t, !ok, "%q", bad)
    }
}

// "nan" parses as a number; it must not reach the mixer.
@(test)
test_settings_not_a_number :: proc(t: ^testing.T) {
    d := engine.GAME_SETTINGS_DEFAULT
    s, ok := engine.game_settings_from_text("master nan\nmusic NaN\nsfx inf\naudio_offset_ms nan\nvideo_offset_ms -nan\nhaptics_strength nan\n")
    testing.expect(t, !ok)
    for v in ([]f32{s.master, s.music, s.sfx, s.audio_offset_ms, s.video_offset_ms, s.haptics_strength}) {
        testing.expect(t, !math.is_nan(v) && !math.is_inf(v))
    }
    testing.expect_value(t, s.master, d.master)
    testing.expect_value(t, s.music, d.music)
}

// The per-player files are written beside the old ones and renamed, so a write
// that fails leaves the old bindings in place.
@(test)
test_input_saved_players_write_is_atomic :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "players_atomic")
    ps: engine.Input_Players
    defer engine.input_players_destroy(&ps)
    engine.input_players_init(&ps, data_dir = dir)
    testing.expect_value(t, engine.input_players_join(&ps, {kind = .Keyboard}), 0)
    engine.input_action_bind_key(&ps.players[0].controls, "jump", .SPACE)
    testing.expect(t, engine.input_players_save(&ps))
    path := strings.concatenate({dir, "/", engine.input_players_controls_file(0, .Keyboard)}, context.temp_allocator)
    before, err := os.read_entire_file(path, context.temp_allocator)
    testing.expect(t, err == nil && len(before) > 0)
    // the temporary name is taken by a folder: nothing can be written there
    tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
    testing.expect(t, os.make_directory(tmp) == nil)
    engine.input_action_bind_key(&ps.players[0].controls, "jump", .J)
    testing.expect(t, !engine.input_players_save(&ps))
    after, err2 := os.read_entire_file(path, context.temp_allocator)
    testing.expect(t, err2 == nil)
    testing.expect_value(t, string(after), string(before))
    testing.expect(t, os.remove_all(tmp) == nil || !os.exists(tmp))
    testing.expect(t, engine.input_players_save(&ps))
    testing.expect(t, !os.exists(tmp))
}
