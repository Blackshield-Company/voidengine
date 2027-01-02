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

// Mouse buttons, the wheel and pad triggers / stick directions as action
// bindings: held, pressed edges, text round trip, conflicts, display text.
@(test)
test_input_actions_mouse_and_pad_axes :: proc(t: ^testing.T) {
    m: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&m)
    ok, bad := engine.input_action_map_load_text(&m, "attack: F MOUSE_LEFT PAD_TRIGGERRIGHT\nnext: MOUSE_WHEEL_DOWN PAD_RIGHTX+\naim: MOUSE_RIGHT PAD_TRIGGERLEFT\nblock: MOUSE_RIGHT\n")
    testing.expectf(t, ok, "bad line %d", bad)
    in_: engine.InputState
    in_.mouse_buttons[1] = true // SDL left
    testing.expect(t, engine.input_action_held(&m, &in_, "attack"))
    testing.expect(t, engine.input_action_pressed(&m, &in_, "attack"))
    engine.input_update_prev_state(&in_)
    testing.expect(t, engine.input_action_held(&m, &in_, "attack"))
    testing.expect(t, !engine.input_action_pressed(&m, &in_, "attack"))
    in_.mouse_buttons[1] = false
    // trigger past half travel
    in_.pad_axes[int(SDL.GameControllerAxis.TRIGGERRIGHT)] = 0.4
    testing.expect(t, !engine.input_action_held(&m, &in_, "attack"))
    engine.input_update_prev_state(&in_)
    in_.pad_axes[int(SDL.GameControllerAxis.TRIGGERRIGHT)] = 0.9
    testing.expect(t, engine.input_action_pressed(&m, &in_, "attack"))
    // stick right as a button, wheel notch as a one-frame press
    in_.pad_axes[int(SDL.GameControllerAxis.RIGHTX)] = 0.8
    testing.expect(t, engine.input_action_pressed(&m, &in_, "next"))
    engine.input_update_prev_state(&in_)
    in_.pad_axes[int(SDL.GameControllerAxis.RIGHTX)] = 0
    engine.input_update_prev_state(&in_) // the stick was still held last frame: release first
    in_.wheel = -1
    testing.expect(t, engine.input_action_pressed(&m, &in_, "next"))
    engine.input_update_prev_state(&in_)
    testing.expect(t, !engine.input_action_held(&m, &in_, "next"))
    // text round trip, conflicts, display
    text := engine.input_action_map_to_text(&m, context.temp_allocator)
    testing.expect(t, strings.contains(text, "attack: F PAD_TRIGGERRIGHT MOUSE_LEFT"))
    testing.expect(t, strings.contains(text, "next: PAD_RIGHTX+ MOUSE_WHEEL_DOWN"))
    n: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&n)
    ok2, _ := engine.input_action_map_load_text(&n, text)
    testing.expect(t, ok2)
    testing.expect_value(t, engine.input_action_map_to_text(&n, context.temp_allocator), text)
    conflicts := engine.input_action_conflicts(&m)
    testing.expect_value(t, len(conflicts), 1)
    if len(conflicts) == 1 { testing.expect_value(t, conflicts[0], "aim / block: MOUSE_RIGHT") }
    testing.expect_value(t, engine.input_action_binding_text(&m, "attack"), "F  ·  Mouse Left  ·  Pad RT")
    testing.expect_value(t, engine.input_action_binding_text(&m, "next"), "Wheel Down  ·  Right Stick Right")
    bad_ok, line := engine.input_action_map_load_text(&n, "x: MOUSE_SIDE\n")
    testing.expect(t, !bad_ok && line == 1)
    bad_ok, line = engine.input_action_map_load_text(&n, "x: PAD_LEFTX\n") // a stick needs a direction
    testing.expect(t, !bad_ok && line == 1)
}

// Analog axes: pad axes with deadzone and inversion, action sides (keys
// through actions), mouse and wheel unclamped on top, vectors capped at 1,
// text round trip, merge, display text.
@(test)
test_input_axes :: proc(t: ^testing.T) {
    m: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&m)
    ok, bad := engine.input_action_map_load_text(&m, `
move_left: A
move_right: D
move_up: W
axis move_x: -move_left +move_right PAD_LEFTX
axis move_y: +move_up -PAD_LEFTY
axis look_x: MOUSE_X*0.01 PAD_RIGHTX*2
axis zoom: -MOUSE_WHEEL*0.5
`)
    testing.expectf(t, ok, "bad line %d", bad)
    in_: engine.InputState
    testing.expect_value(t, engine.input_axis_value(&m, &in_, "move_x"), 0)
    in_.keys[int(SDL.Scancode.D)] = true
    testing.expect_value(t, engine.input_axis_value(&m, &in_, "move_x"), 1)
    in_.keys[int(SDL.Scancode.A)] = true
    testing.expect_value(t, engine.input_axis_value(&m, &in_, "move_x"), 0)
    in_.keys = {}
    in_.pad_axes[int(SDL.GameControllerAxis.LEFTX)] = 0.15 // inside the deadzone
    testing.expect_value(t, engine.input_axis_value(&m, &in_, "move_x"), 0)
    in_.pad_axes[int(SDL.GameControllerAxis.LEFTX)] = 0.6
    testing.expect(t, abs(engine.input_axis_value(&m, &in_, "move_x") - 0.5) < 1e-5)
    in_.keys[int(SDL.Scancode.D)] = true // key + stick clamps at 1
    testing.expect_value(t, engine.input_axis_value(&m, &in_, "move_x"), 1)
    in_.keys = {}
    in_.pad_axes = {}
    in_.pad_axes[int(SDL.GameControllerAxis.LEFTY)] = -1 // stick up = forward
    testing.expect_value(t, engine.input_axis_value(&m, &in_, "move_y"), 1)
    in_.keys[int(SDL.Scancode.D)] = true
    v := engine.input_axis_vector(&m, &in_, "move_x", "move_y")
    testing.expect(t, abs(v.x * v.x + v.y * v.y - 1) < 1e-5)
    in_.mouse_dx = 300 // the mouse is not clamped
    testing.expect(t, abs(engine.input_axis_value(&m, &in_, "look_x") - 3) < 1e-5)
    in_.wheel = 2
    testing.expect_value(t, engine.input_axis_value(&m, &in_, "zoom"), -1)
    testing.expect_value(t, engine.input_axis_value(&m, &in_, "missing"), 0)
    // text
    text := engine.input_action_map_to_text(&m, context.temp_allocator)
    testing.expect(t, strings.contains(text, "axis move_y: +move_up -PAD_LEFTY\n"))
    testing.expect(t, strings.contains(text, "axis look_x: MOUSE_X*0.01 PAD_RIGHTX*2\n"))
    n: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&n)
    ok2, _ := engine.input_action_map_load_text(&n, text)
    testing.expect(t, ok2)
    testing.expect_value(t, engine.input_action_map_to_text(&n, context.temp_allocator), text)
    testing.expect_value(t, engine.input_action_binding_text(&m, "move_y"), "Left Stick Y (inverted)")
    testing.expect_value(t, engine.input_action_binding_text(&m, "look_x"), "Mouse X, Right Stick X")
    // saved controls replace only the axes they name
    ok3, _ := engine.input_action_map_merge_text(&m, "axis look_x: -PAD_RIGHTY\n")
    testing.expect(t, ok3)
    testing.expect_value(t, engine.input_action_binding_text(&m, "look_x"), "Right Stick Y (inverted)")
    testing.expect_value(t, engine.input_action_binding_text(&m, "move_y"), "Left Stick Y (inverted)")
    for bad_text in ([]string{"axis a: move_left\n", "axis b: PAD_NOPE\n", "axis c: MOUSE_X*0\n", "axis : PAD_LEFTX\n"}) {
        b_ok, _ := engine.input_action_map_load_text(&n, bad_text)
        testing.expectf(t, !b_ok, "accepted %q", bad_text)
    }
}

// Rebinding: a mouse button or trigger becomes an action's binding (moved
// from the action that had it); an axis takes the stick pushed or the mouse
// moved, keeps its key sides, and Escape cancels.
@(test)
test_input_capture_mouse_and_axes :: proc(t: ^testing.T) {
    m: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&m)
    engine.input_action_map_load_text(&m, "attack: F MOUSE_LEFT\njump: SPACE\nmove_up: W\naxis move_y: +move_up -PAD_LEFTY\naxis look_x: PAD_RIGHTX\n")
    in_: engine.InputState
    res, from := engine.input_action_capture(&m, &in_, "jump")
    testing.expect_value(t, res, engine.Input_Capture_Result.Waiting)
    in_.mouse_buttons[1] = true
    res, from = engine.input_action_capture(&m, &in_, "jump")
    testing.expect_value(t, res, engine.Input_Capture_Result.Bound)
    testing.expect_value(t, from, "attack")
    testing.expect_value(t, engine.input_action_binding_text(&m, "jump"), "Space  ·  Mouse Left")
    testing.expect_value(t, engine.input_action_binding_text(&m, "attack"), "F")
    engine.input_update_prev_state(&in_)
    in_.mouse_buttons[1] = false
    in_.pad_axes[int(SDL.GameControllerAxis.TRIGGERRIGHT)] = 1
    res, _ = engine.input_action_capture(&m, &in_, "attack")
    testing.expect_value(t, res, engine.Input_Capture_Result.Bound)
    testing.expect_value(t, engine.input_action_binding_text(&m, "attack"), "F  ·  Pad RT")
    // axes: the stick pushed up becomes "forward"; the W side stays
    engine.input_update_prev_state(&in_)
    in_.pad_axes = {}
    engine.input_update_prev_state(&in_)
    in_.pad_axes[int(SDL.GameControllerAxis.RIGHTY)] = -1
    res, _ = engine.input_action_capture(&m, &in_, "move_y")
    testing.expect_value(t, res, engine.Input_Capture_Result.Bound)
    testing.expect_value(t, engine.input_action_binding_text(&m, "move_y"), "Right Stick Y (inverted)")
    testing.expect_value(t, engine.input_axis_value(&m, &in_, "move_y"), 1)
    in_.pad_axes = {}
    in_.keys[int(SDL.Scancode.W)] = true
    testing.expect_value(t, engine.input_axis_value(&m, &in_, "move_y"), 1)
    in_.keys = {}
    engine.input_update_prev_state(&in_)
    in_.mouse_dx = -40
    res, _ = engine.input_action_capture(&m, &in_, "look_x")
    testing.expect_value(t, res, engine.Input_Capture_Result.Bound)
    testing.expect_value(t, engine.input_action_binding_text(&m, "look_x"), "Mouse X (inverted)")
    engine.input_update_prev_state(&in_)
    in_.keys[int(SDL.Scancode.ESCAPE)] = true
    res, _ = engine.input_action_capture(&m, &in_, "look_x")
    testing.expect_value(t, res, engine.Input_Capture_Result.Cancelled)
}

// Adding a binding (replace = false) to an action whose slots are all taken
// says so, and leaves the key with the action that has it.
@(test)
test_input_action_capture_full :: proc(t: ^testing.T) {
    m: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&m)
    for k in ([]SDL.Scancode{.A, .B, .C, .D}) { testing.expect(t, engine.input_action_bind_key(&m, "jump", k)) }
    for b in ([]SDL.GameControllerButton{.A, .B, .X, .Y}) { testing.expect(t, engine.input_action_bind_pad(&m, "jump", b)) }
    engine.input_action_bind_key(&m, "fire", .F)
    engine.input_action_bind_pad(&m, "fire", .START)
    jump := engine.input_action_find(&m, "jump")^
    fire := engine.input_action_find(&m, "fire")^

    key, pad, own: engine.InputState
    key.keys[int(SDL.Scancode.F)] = true
    pad.pad_buttons[int(SDL.GameControllerButton.START)] = true
    own.keys[int(SDL.Scancode.C)] = true
    for in_ in ([]^engine.InputState{&key, &pad}) {
        res, from := engine.input_action_capture(&m, in_, "jump", replace = false)
        testing.expect_value(t, res, engine.Input_Capture_Result.Full)
        testing.expect_value(t, from, "")
        testing.expect(t, engine.input_action_find(&m, "jump")^ == jump && engine.input_action_find(&m, "fire")^ == fire)
    }
    // a key the action already has is bound, and replacing always works
    res, _ := engine.input_action_capture(&m, &own, "jump", replace = false)
    testing.expect_value(t, res, engine.Input_Capture_Result.Bound)
    from: string
    res, from = engine.input_action_capture(&m, &key, "jump")
    testing.expect(t, res == .Bound && from == "fire")
    testing.expect_value(t, engine.input_action_find(&m, "jump").nkeys, 1)
}
