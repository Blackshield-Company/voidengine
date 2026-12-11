package voidengine_test

import "core:strings"
import "core:testing"
import engine "../src/core"
import SDL "vendor:sdl2"

@(test)
test_input_actions_held_pressed :: proc(t: ^testing.T) {
    m: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&m)
    engine.input_action_bind_key(&m, "jump", .SPACE)
    engine.input_action_bind_pad(&m, "jump", .A)
    in_: engine.InputState
    testing.expect(t, !engine.input_action_held(&m, &in_, "jump"))
    in_.keys[int(SDL.Scancode.SPACE)] = true
    testing.expect(t, engine.input_action_held(&m, &in_, "jump"))
    testing.expect(t, engine.input_action_pressed(&m, &in_, "jump"))
    engine.input_update_prev_state(&in_)
    // pad A while Space is still held is not a second press
    in_.pad_buttons[int(SDL.GameControllerButton.A)] = true
    testing.expect(t, !engine.input_action_pressed(&m, &in_, "jump"))
    testing.expect(t, !engine.input_action_held(&m, &in_, "missing"))
}

@(test)
test_input_actions_text_roundtrip_and_conflicts :: proc(t: ^testing.T) {
    m: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&m)
    ok, bad := engine.input_action_map_load_text(&m, "# templar on foot\nrun: LSHIFT PAD_X\ninteract: E PAD_Y PAD_X\njump: SPACE PAD_A\n")
    testing.expectf(t, ok, "bad line %d", bad)
    conflicts := engine.input_action_conflicts(&m)
    testing.expect_value(t, len(conflicts), 1)
    if len(conflicts) == 1 { testing.expect(t, strings.contains(conflicts[0], "run / interact: PAD_X")) }
    text := engine.input_action_map_to_text(&m, context.temp_allocator)
    n: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&n)
    ok2, _ := engine.input_action_map_load_text(&n, text)
    testing.expect(t, ok2)
    testing.expect_value(t, engine.input_action_map_to_text(&n, context.temp_allocator), text)
    bad_ok, line := engine.input_action_map_load_text(&n, "jump: SPACE\nfly: NOT_A_KEY\n")
    testing.expect(t, !bad_ok)
    testing.expect_value(t, line, 2)
}
