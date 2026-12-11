package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
Area :: struct { buf: [dynamic]u8, caret: int, ok_clicks: int }

@(private="file")
area_frame :: proc(ui: ^engine.Ui, a: ^Area, in_: engine.Ui_Input) {
    engine.ui_begin(ui, in_, 0, 0, 400)
    engine.ui_text_area(ui, "notes", &a.buf, &a.caret, 3, 40)
    if engine.ui_button(ui, "ok") { a.ok_clicks += 1 }
    engine.ui_end(ui)
}

// Typing, line breaks, backspace joining lines, caret moves that keep the
// column, arrows captured while focused (Tab leaves), the length limit.
@(test)
test_ui_text_area_editing :: proc(t: ^testing.T) {
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    a: Area
    defer delete(a.buf)
    area_frame(&ui, &a, {})
    // click into the area (inside its rect, below the panel padding)
    area_frame(&ui, &a, {mouse = {20, 20}, mouse_down = true})
    area_frame(&ui, &a, {mouse = {20, 20}})
    area_frame(&ui, &a, {text = "abc"})
    area_frame(&ui, &a, {enter = true})
    area_frame(&ui, &a, {text = "de"})
    testing.expect_value(t, string(a.buf[:]), "abc\nde")
    // up keeps column 2 -> after "ab"; insert there
    area_frame(&ui, &a, {nav_up = true})
    area_frame(&ui, &a, {text = "X"})
    testing.expect_value(t, string(a.buf[:]), "abXc\nde")
    // down: column 3 clamps to the end of "de"
    area_frame(&ui, &a, {nav_down = true})
    area_frame(&ui, &a, {text = "!"})
    testing.expect_value(t, string(a.buf[:]), "abXc\nde!")
    // to the start of line 2, backspace joins the lines
    for _ in 0 ..< 3 { area_frame(&ui, &a, {nav_left = true}) }
    area_frame(&ui, &a, {backspace = true})
    testing.expect_value(t, string(a.buf[:]), "abXcde!")
    testing.expect_value(t, a.caret, 4)
    l, c := engine.ui_text_line_col(string(a.buf[:]), a.caret)
    testing.expect(t, l == 0 && c == 4)
    // the arrows stayed in the area: focus never moved to the button
    focus_area := ui.focus
    area_frame(&ui, &a, {nav_down = true, nav_accept = true})
    testing.expect_value(t, ui.focus, focus_area)
    testing.expect_value(t, a.ok_clicks, 0)
    // Tab leaves for the button; Enter-accept now clicks it
    area_frame(&ui, &a, {tab = true})
    testing.expect(t, ui.focus != focus_area && ui.text_capture == 0)
    area_frame(&ui, &a, {nav_accept = true})
    testing.expect_value(t, a.ok_clicks, 1)
    // length limit (40)
    area_frame(&ui, &a, {mouse = {20, 20}, mouse_down = true})
    area_frame(&ui, &a, {mouse = {20, 20}})
    area_frame(&ui, &a, {text = "0123456789012345678901234567890123456789"})
    testing.expect_value(t, len(a.buf), 40)
    // offsets past the last line clamp to the end
    testing.expect_value(t, engine.ui_text_offset("ab\ncd", 5, 0), 5)
    testing.expect_value(t, engine.ui_text_offset("ab\ncd", 1, 9), 5)
}

@(private="file")
Sel :: struct { buf: [dynamic]u8, caret, anchor: int }

@(private="file")
sel_frame :: proc(ui: ^engine.Ui, a: ^Sel, in_: engine.Ui_Input) {
    engine.ui_begin(ui, in_, 0, 0, 400)
    engine.ui_text_area(ui, "notes", &a.buf, &a.caret, 3, 64, &a.anchor)
    engine.ui_end(ui)
}

// Shift + arrows select (across a line break), copy fills Ui.clipboard,
// typing replaces the selection, cut removes it, paste inserts at the caret,
// a plain arrow collapses the selection.
@(test)
test_ui_text_area_selection_clipboard :: proc(t: ^testing.T) {
    ui: engine.Ui
    engine.ui_init(&ui)
    defer engine.ui_destroy(&ui)
    a: Sel
    defer delete(a.buf)
    sel_frame(&ui, &a, {})
    sel_frame(&ui, &a, {mouse = {20, 20}, mouse_down = true})
    sel_frame(&ui, &a, {mouse = {20, 20}})
    sel_frame(&ui, &a, {text = "hello"})
    sel_frame(&ui, &a, {enter = true})
    sel_frame(&ui, &a, {text = "world"}) // "hello\nworld", caret 11
    // select "o\nworld" backwards: 7 x shift+left
    for _ in 0 ..< 7 { sel_frame(&ui, &a, {nav_left = true, shift = true}) }
    testing.expect(t, a.caret == 4 && a.anchor == 11)
    sel_frame(&ui, &a, {copy = true})
    testing.expect_value(t, string(ui.clipboard[:]), "o\nworld")
    testing.expect_value(t, string(a.buf[:]), "hello\nworld") // copy does not edit
    // typing replaces the selection
    sel_frame(&ui, &a, {text = "!"})
    testing.expect_value(t, string(a.buf[:]), "hell!")
    testing.expect(t, a.caret == 5 && a.anchor == 5)
    // select "ll!" and cut it, paste it back twice
    for _ in 0 ..< 3 { sel_frame(&ui, &a, {nav_left = true, shift = true}) }
    sel_frame(&ui, &a, {cut = true})
    testing.expect_value(t, string(a.buf[:]), "he")
    testing.expect_value(t, string(ui.clipboard[:]), "ll!")
    sel_frame(&ui, &a, {paste = string(ui.clipboard[:])})
    sel_frame(&ui, &a, {paste = "ll!"})
    testing.expect_value(t, string(a.buf[:]), "hell!ll!")
    // a plain arrow collapses a selection; backspace with a selection deletes only the selection
    sel_frame(&ui, &a, {nav_left = true, shift = true})
    sel_frame(&ui, &a, {nav_left = true})
    testing.expect_value(t, a.anchor, a.caret)
    sel_frame(&ui, &a, {nav_left = true, shift = true})
    sel_frame(&ui, &a, {nav_left = true, shift = true})
    sel_frame(&ui, &a, {backspace = true})
    testing.expect_value(t, string(a.buf[:]), "helll!") // caret 6 after the plain left: "!l" selected
}
