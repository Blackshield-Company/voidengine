package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
Panel :: struct { clicks: int, fog: bool, volume: f32, rects: []engine.Ui_Rect }

// The same immediate-mode panel every frame; records the widget rects.
@(private="file")
panel :: proc(ui: ^engine.Ui, s: ^Panel, input: engine.Ui_Input) -> []engine.Ui_Cmd {
    engine.ui_begin(ui, input, 10, 10, 300)
    engine.ui_label(ui, "Settings")
    if engine.ui_button(ui, "Apply") { s.clicks += 1 }
    engine.ui_checkbox(ui, "Fog", &s.fog)
    engine.ui_slider(ui, "Volume", &s.volume, 0, 1, 0.1)
    return engine.ui_end(ui)
}

@(test)
test_ui_mouse :: proc(t: ^testing.T) {
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    s := Panel{volume = 0.5}
    cmds := panel(&ui, &s, {})
    // layout: label 24 px high, then 28 px widgets with 4 px spacing, inside 6 px padding
    // Apply at y 10+6+24+4 = 44, Fog at 76, Volume at 108; the panel encloses all
    testing.expect(t, len(cmds) > 10)
    testing.expect_value(t, cmds[0].rect, engine.Ui_Rect{10, 10, 300, 6 + 24 + 4 + 28 + 4 + 28 + 4 + 28 + 6})
    apply := [2]f32{100, 44 + 14}
    // hover, press, release inside: one click, on release
    panel(&ui, &s, {mouse = apply})
    panel(&ui, &s, {mouse = apply, mouse_down = true})
    testing.expect_value(t, s.clicks, 0)
    panel(&ui, &s, {mouse = apply})
    testing.expect_value(t, s.clicks, 1)
    panel(&ui, &s, {mouse = apply})
    testing.expect_value(t, s.clicks, 1)
    // press inside, release outside: no click
    panel(&ui, &s, {mouse = apply, mouse_down = true})
    panel(&ui, &s, {mouse = {500, 500}})
    testing.expect_value(t, s.clicks, 1)
    // checkbox toggles
    fog := [2]f32{20, 76 + 14}
    panel(&ui, &s, {mouse = fog, mouse_down = true})
    panel(&ui, &s, {mouse = fog})
    testing.expect(t, s.fog)
    // slider drag to 80% (snapped to 0.1), and clamped when dragged past the end
    vol_y := f32(108 + 14)
    panel(&ui, &s, {mouse = {16 + 288 * 0.81, vol_y}, mouse_down = true})
    testing.expectf(t, abs(s.volume - 0.8) < 1e-5, "volume %v", s.volume)
    panel(&ui, &s, {mouse = {900, vol_y}, mouse_down = true})
    testing.expect_value(t, s.volume, f32(1))
    panel(&ui, &s, {mouse = {900, vol_y}})
    // text width follows the font and scale
    testing.expect(t, engine.ui_text_width(&ui, "Apply") > engine.ui_text_width(&ui, "Fog"))
    testing.expect(t, engine.ui_text_width(&ui, "a\x01b") == engine.ui_text_width(&ui, "a?b"))
}

@(test)
test_ui_navigation :: proc(t: ^testing.T) {
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    s := Panel{volume = 0.5}
    panel(&ui, &s, {})
    // down: focus the first focusable (Apply); accept clicks it
    panel(&ui, &s, {nav_down = true})
    testing.expect(t, ui.focus == engine.ui_id(&ui, "Apply"))
    panel(&ui, &s, {nav_accept = true})
    testing.expect_value(t, s.clicks, 1)
    // down to Fog, accept toggles; down to Volume, right nudges by a step
    panel(&ui, &s, {nav_down = true})
    panel(&ui, &s, {nav_accept = true})
    testing.expect(t, s.fog)
    panel(&ui, &s, {nav_down = true})
    panel(&ui, &s, {nav_right = true})
    testing.expectf(t, abs(s.volume - 0.6) < 1e-5, "volume %v", s.volume)
    // down wraps to the top; up wraps to the bottom
    panel(&ui, &s, {nav_down = true})
    testing.expect(t, ui.focus == engine.ui_id(&ui, "Apply"))
    panel(&ui, &s, {nav_up = true})
    testing.expect(t, ui.focus == engine.ui_id(&ui, "Volume"))
    // the focused widget draws a focus ring (an extra rect before its frame)
    cmds := panel(&ui, &s, {})
    ring := false
    for c in cmds { if c.color == ui.theme.focus { ring = true } }
    testing.expect(t, ring)
}
