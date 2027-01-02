package voidengine

// ============================================================================
// ui_hud — HUD pieces on top of ui.odin's draw list (both the SDL 2D path and
// gl3d_ui draw them): screen anchors, scaled and shadowed text, bars (health,
// stamina, progress) with a trailing "recent damage" ghost, and timed notices
// that fade out ("Checkpoint reached", "Game saved").
//
//   ve.ui_hud_begin(&ui)                       // no layout panel behind the HUD
//   r := ve.ui_anchor_rect(.Bottom_Left, 320, 22, {w, h}, 24)
//   ve.ui_bar(&ui, r, ve.health_fraction(hero.hp), hp_ghost.value, ve.UI_BAR_HEALTH)
//   ve.ui_notices_draw(&ui, &notices, .Top, {w, h}, 80)
//   cmds := ve.ui_end(&ui)
// ============================================================================

import "core:math"
import "core:strings"

// Begin a frame for free-placed HUD drawing: the layout panel ui_begin keeps
// at cmds[0] gets zero width, so nothing draws behind the HUD. Widgets placed
// by the layout (ui_label, ...) still work, from the top-left corner.
ui_hud_begin :: proc(ui: ^Ui, input := Ui_Input{}) { ui_begin(ui, input, 0, 0, 0) }

Ui_Anchor :: enum u8 { Top_Left, Top, Top_Right, Left, Center, Right, Bottom_Left, Bottom, Bottom_Right }

// A w x h rect placed at an anchor of a screen, `margin` px in from the edges.
ui_anchor_rect :: proc "contextless" (anchor: Ui_Anchor, w, h: f32, screen: [2]f32, margin: f32 = 0) -> Ui_Rect {
    x, y: f32
    switch anchor {
    case .Top_Left, .Left, .Bottom_Left:    x = margin
    case .Top, .Center, .Bottom:            x = (screen.x - w) * 0.5
    case .Top_Right, .Right, .Bottom_Right: x = screen.x - w - margin
    }
    switch anchor {
    case .Top_Left, .Top, .Top_Right:          y = margin
    case .Left, .Center, .Right:               y = (screen.y - h) * 0.5
    case .Bottom_Left, .Bottom, .Bottom_Right: y = screen.y - h - margin
    }
    return {x, y, w, h}
}

// Size of a text block at a scale: a line is 12 px high at scale 1, in either
// font (ui.hud_font).
ui_text_size :: proc(ui: ^Ui, text: string, scale: f32) -> [2]f32 {
    lines := f32(strings.count(text, "\n") + 1)
    if ui.hud_font != .Stroke { return {ui_font_text_width(text, 12 * scale, ui.hud_font), 12 * scale * lines} }
    old := ui.theme.text_scale
    ui.theme.text_scale = scale
    w := ui_text_width(ui, text)
    ui.theme.text_scale = old
    return {w, 12 * scale * lines}
}

// Text at a scale (line height 12 * scale), optionally with a drop shadow
// (readable over a 3D scene). Uses ui.hud_font: the HUD sans by default.
ui_text_scaled :: proc(ui: ^Ui, x, y: f32, text: string, color: Ui_Color, scale: f32, shadow := Ui_Color{}) {
    if ui.hud_font != .Stroke {
        if shadow[3] > 0 {
            o := max(1, math.round(scale * 0.5))
            ui_font_text(ui, x + o, y + o, text, shadow, 12 * scale, ui.hud_font)
        }
        ui_font_text(ui, x, y, text, color, 12 * scale, ui.hud_font)
        return
    }
    old := ui.theme.text_scale
    ui.theme.text_scale = scale
    if shadow[3] > 0 {
        o := max(1, math.round(scale * 0.5))
        ui_text(ui, x + o, y + o, text, shadow)
    }
    ui_text(ui, x, y, text, color)
    ui.theme.text_scale = old
}

Ui_Bar_Style :: struct {
    fill, ghost, back, border: Ui_Color,
    border_px: f32,
}

UI_BAR_HEALTH :: Ui_Bar_Style{fill = {193, 18, 31, 255}, ghost = {240, 200, 120, 220}, back = {20, 16, 18, 200}, border = {230, 225, 215, 200}, border_px = 2}
UI_BAR_STAMINA :: Ui_Bar_Style{fill = {90, 170, 90, 255}, ghost = {200, 230, 160, 200}, back = {16, 20, 16, 200}, border = {230, 225, 215, 200}, border_px = 2}

// A horizontal bar: `frac` filled (0..1), and `ghost` (>= frac) shown as a
// lighter trail behind the fill (damage just taken; Ui_Bar_Ghost tracks it).
ui_bar :: proc(ui: ^Ui, r: Ui_Rect, frac: f32, ghost: f32 = 0, style := UI_BAR_HEALTH) {
    f := clamp(frac, 0, 1)
    gh := clamp(max(ghost, f), 0, 1)
    b := style.border_px
    if b > 0 && style.border[3] > 0 { ui_rect(ui, r, style.border) }
    inner := Ui_Rect{r.x + b, r.y + b, r.w - 2 * b, r.h - 2 * b}
    ui_rect(ui, inner, style.back)
    if gh > f && style.ghost[3] > 0 { ui_rect(ui, {inner.x, inner.y, inner.w * gh, inner.h}, style.ghost) }
    if f > 0 { ui_rect(ui, {inner.x, inner.y, inner.w * f, inner.h}, style.fill) }
}

// The "recent damage" trail of a bar: holds where the bar was when it dropped,
// then eases down to the current value.
Ui_Bar_Ghost :: struct {
    value: f32, // draw as ui_bar's ghost
    hold:  f32, // seconds before easing starts
    last:  f32, // frac seen last update
}

ui_bar_ghost_make :: proc "contextless" (frac: f32 = 1) -> Ui_Bar_Ghost { return {value = frac, last = frac} }

ui_bar_ghost_update :: proc "contextless" (g: ^Ui_Bar_Ghost, frac, dt: f32, rate: f32 = 0.6, hold_s: f32 = 0.5) {
    if frac < g.last { g.hold = hold_s } // new damage: hold the trail
    g.last = frac
    if frac >= g.value { g.value = frac; return }
    if g.hold > 0 { g.hold -= dt; return }
    g.value = max(frac, g.value - rate * dt)
}

UI_MAX_NOTICES :: 4

Ui_Notice :: struct {
    text:  [64]u8,
    len:   int,
    left:  f32, // seconds left
    total: f32,
}

// Timed messages, newest last; at most UI_MAX_NOTICES (the oldest drops).
Ui_Notices :: struct {
    items: [UI_MAX_NOTICES]Ui_Notice,
    count: int,
}

ui_notice_push :: proc(n: ^Ui_Notices, text: string, seconds: f32 = 2.5) {
    if n.count == UI_MAX_NOTICES {
        for i in 1 ..< UI_MAX_NOTICES { n.items[i - 1] = n.items[i] }
        n.count -= 1
    }
    it := &n.items[n.count]
    it^ = {left = seconds, total = seconds}
    it.len = copy(it.text[:], text)
    n.count += 1
}

ui_notices_tick :: proc "contextless" (n: ^Ui_Notices, dt: f32) {
    w := 0
    for i in 0 ..< n.count {
        it := n.items[i]
        it.left -= dt
        if it.left > 0 { n.items[w] = it; w += 1 }
    }
    n.count = w
}

ui_notice_text :: proc(it: ^Ui_Notice) -> string { return string(it.text[:it.len]) }

// Draw the notices stacked at an anchor; each fades over its last 0.5 s.
ui_notices_draw :: proc(ui: ^Ui, n: ^Ui_Notices, anchor: Ui_Anchor, screen: [2]f32, margin: f32 = 24, scale: f32 = 3, color := UI_HUD_INK) {
    line := 12 * scale + 6
    for i in 0 ..< n.count {
        it := &n.items[i]
        text := ui_notice_text(it)
        sz := ui_text_size(ui, text, scale)
        r := ui_anchor_rect(anchor, sz.x, sz.y, screen, margin)
        // stack away from the anchored edge
        switch anchor {
        case .Bottom_Left, .Bottom, .Bottom_Right: r.y -= f32(n.count - 1 - i) * line
        case .Top_Left, .Top, .Top_Right, .Left, .Center, .Right: r.y += f32(i) * line
        }
        a := clamp(it.left / 0.5, 0, 1)
        c := color
        c[3] = u8(f32(c[3]) * a)
        ui_text_scaled(ui, r.x, r.y, text, c, scale, {0, 0, 0, u8(170 * a)})
    }
}
