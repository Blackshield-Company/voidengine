package voidengine_test

// Touch (input_touch.odin): gestures from finger events, the SDL event path,
// the mouse as a finger, on-screen controls feeding the action map; and
// haptics (input_haptics.odin) scaled by the settings with no pad attached.

import "core:testing"
import SDL "vendor:sdl2"
import engine "../src/core"

@(private = "file")
Fingers :: struct {
    input: ^engine.InputState,
    ms:    u32,
    seen:  [engine.Touch_Gesture_Kind]int,
    last:  [engine.Touch_Gesture_Kind]engine.Touch_Gesture,
}

// One frame: start it, push the finger events through the engine's event
// path, tick long presses, keep the gestures.
@(private = "file")
frame :: proc(f: ^Fingers, evs: ..struct { id: i64, ph: engine.Touch_Phase, pos: [2]f32 }) {
    engine.input_update_prev_state(f.input)
    for e in evs {
        ev := engine.input_touch_sdl_event(&f.input.touch, e.id, e.ph, e.pos, f.ms)
        engine.input_process_event(f.input, &ev)
    }
    engine.input_touch_tick(&f.input.touch, f.ms)
    for g in engine.input_touch_gestures(&f.input.touch) { f.seen[g.kind] += 1; f.last[g.kind] = g }
    f.ms += 16
}

@(private = "file")
fingers_make :: proc() -> Fingers {
    f := Fingers{input = new(engine.InputState), ms = 100}
    engine.input_touch_set_screen(&f.input.touch, {1000, 600}) // slop 12 px, swipe 30 px
    return f
}

@(test)
test_touch_tap_swipe_drag :: proc(t: ^testing.T) {
    f := fingers_make()
    defer free(f.input)
    // a tap: down and up in place, quickly
    frame(&f, {1, .Down, {100, 100}})
    testing.expect(t, f.input.touch.any_touch)
    testing.expect_value(t, engine.input_touch_down_count(&f.input.touch), 1)
    frame(&f, {1, .Up, {102, 101}})
    testing.expect_value(t, f.seen[.Tap], 1)
    testing.expect_value(t, f.last[.Tap].pos, [2]f32{102, 101})
    // a swipe left: 80 px in 3 frames
    frame(&f, {2, .Down, {500, 300}})
    frame(&f, {2, .Move, {460, 305}})
    frame(&f, {2, .Up, {420, 310}})
    testing.expect_value(t, f.seen[.Swipe], 1)
    testing.expect_value(t, f.last[.Swipe].dir, [2]i8{-1, 0})
    testing.expect_value(t, f.last[.Swipe].delta, [2]f32{-80, 10})
    testing.expect_value(t, f.seen[.Tap], 1)
    // a slow drag down: drag begin / drag / end, and no swipe after 600 ms
    frame(&f, {3, .Down, {200, 100}})
    for k in 1 ..= 10 {
        f.ms += 60
        frame(&f, {3, .Move, {200, 100 + f32(k) * 10}})
    }
    frame(&f, {3, .Up, {200, 200}})
    testing.expect_value(t, f.seen[.Drag_Begin], 2) // the swipe dragged too
    testing.expect(t, f.seen[.Drag] >= 10)
    testing.expect_value(t, f.seen[.Drag_End], 2)
    testing.expect_value(t, f.last[.Drag_End].delta, [2]f32{0, 100})
    testing.expect_value(t, f.seen[.Swipe], 1)
    testing.expect_value(t, f.seen[.Tap], 1)
    // fingers that lifted are gone the frame after
    frame(&f)
    testing.expect(t, engine.input_touch_find(&f.input.touch, 3) == nil)
}

@(test)
test_touch_long_press_and_pinch :: proc(t: ^testing.T) {
    f := fingers_make()
    defer free(f.input)
    // a finger held still: a long press after TOUCH_LONG_MS, then no tap on lift
    frame(&f, {1, .Down, {300, 300}})
    for _ in 0 ..< 40 { frame(&f) }
    testing.expect_value(t, f.seen[.Long_Press], 1)
    frame(&f, {1, .Up, {300, 300}})
    testing.expect_value(t, f.seen[.Tap], 0)
    // two fingers moving apart: pinch scale 200 -> 300 px = 1.5, centred
    frame(&f, {4, .Down, {400, 300}}, {5, .Down, {600, 300}})
    frame(&f, {4, .Move, {350, 300}}, {5, .Move, {650, 300}})
    testing.expect(t, f.seen[.Pinch] >= 1)
    testing.expect(t, abs(f.last[.Pinch].scale - 1.5) < 0.001)
    testing.expect_value(t, f.last[.Pinch].centre, [2]f32{500, 300})
    testing.expect_value(t, f.seen[.Drag_Begin], 0) // pinching fingers do not drag
    // lifting (one frame apart, far and fast): no swipe, no tap from either finger
    frame(&f, {4, .Up, {300, 300}})
    frame(&f, {5, .Up, {700, 300}})
    testing.expect_value(t, f.seen[.Swipe], 0)
    testing.expect_value(t, f.seen[.Tap], 0)
}

@(test)
test_touch_mouse_as_finger :: proc(t: ^testing.T) {
    input := new(engine.InputState)
    defer free(input)
    engine.input_touch_set_screen(&input.touch, {1000, 600})
    mouse := proc(input: ^engine.InputState, ty: SDL.EventType, x, y: i32, ms: u32, which: u32 = 0) {
        ev: SDL.Event
        ev.type = ty
        if ty == .MOUSEMOTION {
            ev.motion = {type = ty, timestamp = ms, which = which, x = x, y = y}
        } else {
            ev.button = {type = ty, timestamp = ms, which = which, button = 1, x = x, y = y}
        }
        engine.input_process_event(input, &ev)
    }
    // off: the mouse is only a mouse
    engine.input_update_prev_state(input)
    mouse(input, .MOUSEBUTTONDOWN, 10, 10, 100)
    testing.expect_value(t, engine.input_touch_down_count(&input.touch), 0)
    testing.expect(t, !engine.input_mouse_is_touch(input))
    mouse(input, .MOUSEBUTTONUP, 10, 10, 120)
    // on: a quick drag right is a swipe from finger TOUCH_MOUSE_FINGER
    input.touch.from_mouse = true
    engine.input_update_prev_state(input)
    mouse(input, .MOUSEBUTTONDOWN, 100, 100, 200)
    testing.expect(t, engine.input_touch_find(&input.touch, engine.TOUCH_MOUSE_FINGER) != nil)
    mouse(input, .MOUSEMOTION, 150, 100, 230)
    engine.input_update_prev_state(input)
    mouse(input, .MOUSEBUTTONUP, 200, 102, 260)
    gs := engine.input_touch_gestures(&input.touch)
    swipe := false
    for g in gs { if g.kind == .Swipe && g.finger == engine.TOUCH_MOUSE_FINGER && g.dir == {1, 0} { swipe = true } }
    testing.expect(t, swipe)
    // clicks SDL makes from a touch are not a second finger, and are flagged
    input.touch.from_mouse = false
    engine.input_update_prev_state(input)
    mouse(input, .MOUSEBUTTONDOWN, 300, 300, 400, SDL.TOUCH_MOUSEID)
    testing.expect(t, engine.input_mouse_is_touch(input))
    testing.expect_value(t, engine.input_touch_down_count(&input.touch), 0)
    mouse(input, .MOUSEBUTTONDOWN, 300, 300, 420)
    testing.expect(t, !engine.input_mouse_is_touch(input))
}

@(test)
test_touch_virtual_controls_feed_actions :: proc(t: ^testing.T) {
    f := fingers_make()
    defer free(f.input)
    m: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&m)
    ok, _ := engine.input_action_map_load_text(&m, "attack: J\ndash: K\naxis move_x: PAD_LEFTX\naxis move_y: PAD_LEFTY\n")
    testing.expect(t, ok)
    vc: engine.Touch_Controls
    engine.touch_controls_default(&vc, {1000, 600}, "move_x", "move_y", {"attack", "dash"}, {"A", "B"})
    testing.expect_value(t, vc.n_buttons, 2)
    stick_frame :: proc(f: ^Fingers, vc: ^engine.Touch_Controls, evs: ..struct { id: i64, ph: engine.Touch_Phase, pos: [2]f32 }) {
        frame(f, ..evs)
        engine.touch_controls_update(vc, f.input)
    }
    // a thumb lands in the stick's zone (the floating base jumps there) and pushes right and up
    land := [2]f32{150, 450}
    stick_frame(&f, &vc, {1, .Down, land})
    testing.expect(t, vc.stick.active)
    testing.expect_value(t, vc.stick.base, land)
    stick_frame(&f, &vc, {1, .Move, land + {vc.stick.radius * 2, -vc.stick.radius * 0.5}})
    x := engine.input_axis_value(&m, f.input, "move_x")
    y := engine.input_axis_value(&m, f.input, "move_y")
    testing.expect(t, x > 0.9 && y < -0.2 && x * x + y * y <= 1.0001)
    testing.expect_value(t, f.seen[.Drag_Begin], 0) // the stick's finger makes no gestures
    // a second finger on the first button: attack held and pressed, dash not
    b := vc.buttons[0].centre
    stick_frame(&f, &vc, {2, .Down, b})
    testing.expect(t, engine.input_action_held(&m, f.input, "attack"))
    testing.expect(t, engine.input_action_pressed(&m, f.input, "attack"))
    testing.expect(t, !engine.input_action_held(&m, f.input, "dash"))
    stick_frame(&f, &vc)
    testing.expect(t, engine.input_action_held(&m, f.input, "attack"))
    testing.expect(t, !engine.input_action_pressed(&m, f.input, "attack"))
    // Hiding while held cancels the button; re-showing with the finger still down makes no new press.
    vc.visible = false
    stick_frame(&f, &vc)
    testing.expect(t, !vc.buttons[0].held && !engine.input_action_held(&m, f.input, "attack"))
    vc.visible = true
    stick_frame(&f, &vc)
    testing.expect(t, !vc.buttons[0].held && !engine.input_action_held(&m, f.input, "attack"))
    testing.expect(t, !engine.input_action_pressed(&m, f.input, "attack"))
    // both lift: the axis returns to 0, the button lets go, no tap or swipe came out of them
    stick_frame(&f, &vc, {1, .Up, land}, {2, .Up, b})
    stick_frame(&f, &vc)
    testing.expect(t, !vc.stick.active)
    testing.expect_value(t, engine.input_axis_value(&m, f.input, "move_x"), f32(0))
    testing.expect(t, !engine.input_action_held(&m, f.input, "attack"))
    testing.expect_value(t, f.seen[.Tap] + f.seen[.Swipe], 0)
    // hidden controls take no fingers
    vc.visible = false
    stick_frame(&f, &vc, {3, .Down, b})
    testing.expect(t, !vc.buttons[0].held || !engine.input_action_held(&m, f.input, "attack"))
    stick_frame(&f, &vc, {3, .Up, b})
    testing.expect_value(t, f.seen[.Tap], 1)
}

@(test)
test_haptics_settings_and_scaling :: proc(t: ^testing.T) {
    input := new(engine.InputState)
    defer free(input)
    s := engine.GAME_SETTINGS_DEFAULT
    s.haptics_strength = 0.5
    h := engine.haptics_from_settings(s)
    // no pad: the request is counted and scaled, but nothing took it
    testing.expect(t, !engine.haptics_rumble(&h, input, 0, 0.8, 0.4, 0.2))
    testing.expect_value(t, h.count, 1)
    testing.expect_value(t, h.sent, 0)
    testing.expect_value(t, h.last_low, f32(0.4))
    testing.expect_value(t, h.last_high, f32(0.2))
    testing.expect_value(t, h.last_ms, u32(200))
    // strength clamps; out-of-range slots do nothing
    engine.haptics_rumble(&h, input, 1, 3, -1, 0.1)
    testing.expect_value(t, h.last_low, f32(1))
    testing.expect_value(t, h.last_high, f32(0))
    testing.expect(t, !engine.haptics_rumble(&h, input, engine.INPUT_MAX_PADS, 1, 1, 1))
    testing.expect_value(t, h.count, 2)
    // off in the settings: nothing is asked for
    s.haptics = false
    engine.haptics_apply_settings(&h, s)
    engine.haptics_rumble(&h, input, 0, 1, 1, 1)
    testing.expect_value(t, h.count, 2)
    s.haptics, s.haptics_strength = true, 0
    engine.haptics_apply_settings(&h, s)
    engine.haptics_rumble(&h, input, 0, 1, 1, 1)
    testing.expect_value(t, h.count, 2)
    engine.haptics_close(&h)
}
