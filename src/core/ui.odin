package voidengine

// ============================================================================
// ui — immediate-mode UI core (G3, first slice). Widgets are calls made each
// frame (ui_button returns true on the frame it is clicked); the state that
// must persist (hot / active / focused ids, slider drags) lives in Ui. Output
// is a renderer-agnostic draw list of coloured rectangles (text included: the
// built-in stroke font from vendor:stb/easy_font, so no font asset is
// needed), HUD font glyphs and images (ui_image.odin), which ui_draw_sdl
// renders on the 2D path, gl3d_ui on GL 3D and vk3d_ui on Vulkan. Layout: a vertical stack with optional rows. Navigation
// without a mouse: up/down move focus over focusable widgets, accept
// activates, left/right nudge a focused slider (keyboard and gamepad).
// Widget text is ASCII 32..126 (each other codepoint draws as one ?); HUD text (ui_hud.odin)
// uses the engine's own font from ui_font.odin.
// ============================================================================

import "core:hash"
import "core:math"
import easy "vendor:stb/easy_font"
import SDL "vendor:sdl2"

Ui_Color :: [4]u8

Ui_Theme :: struct {
    text, panel, widget, hot, active, focus, accent: Ui_Color,
    pad, spacing, text_scale, widget_h:              f32,
}

UI_THEME_DEFAULT :: Ui_Theme{
    text = {230, 230, 235, 255}, panel = {24, 26, 32, 230}, widget = {52, 56, 68, 255},
    hot = {70, 76, 92, 255}, active = {96, 104, 128, 255}, focus = {240, 180, 60, 255}, accent = {90, 160, 240, 255},
    pad = 6, spacing = 4, text_scale = 2, widget_h = 28,
}

Ui_Rect :: struct { x, y, w, h: f32 }

// A coloured rect; a glyph of the HUD font when `glyph` > 0 (font glyph
// index + 1, drawn at `glyph_px`; rect = pen x, line top, advance, line height);
// or an image when `image` != 0 (ui_image.odin: `src` is the pixel region of
// the image stretched over rect, tinted by color).
Ui_Cmd :: struct {
    rect:     Ui_Rect,
    color:    Ui_Color,
    glyph:    u16,
    glyph_px: f32,
    image:    Ui_Image,
    src:      Ui_Rect,
    font:     u8, // glyph commands: 0 the HUD sans, else a TrueType slot (text.odin)
}

Ui_Input :: struct {
    mouse:        [2]f32,
    mouse_down:   bool,
    nav_up, nav_down, nav_left, nav_right, nav_accept: bool, // pressed this frame
    text:         string, // characters typed this frame (for the focused text field)
    backspace:    bool,
    enter:        bool,
    wheel:        f32,    // scroll lines this frame (positive = down)
    tab:          bool,   // move focus to the next widget, even out of a text area
    shift:        bool,   // held: caret moves extend the selection (text area)
    copy, cut:    bool,   // pressed this frame: the selection goes to Ui.clipboard
    paste:        string, // text to insert at the caret this frame (the platform clipboard's content)
}

Ui :: struct {
    theme:   Ui_Theme,
    cmds:    [dynamic]Ui_Cmd,
    input:   Ui_Input,
    prev_mouse_down: bool,
    hot, active, focus: u64,
    // layout
    cursor:  [2]f32,
    origin:  [2]f32,
    width:   f32,
    row_x:   f32, row_h: f32, in_row: bool, row_w: f32,
    // focus order of this frame (for navigation next frame)
    focusables:      [dynamic]u64,
    prev_focusables: [dynamic]u64,
    id_stack:        [dynamic]u64,
    // scroll region in progress (one level)
    clip:            Ui_Rect,
    clipping:        bool,
    scroll_ptr:      ^f32,
    scroll_top:      f32,
    text_capture:    u64, // a focused text area owns the arrow keys (Tab leaves it)
    clipboard:       [dynamic]u8, // last copy / cut (the app hands it to the platform clipboard)
    hud_font:        Ui_Font, // font of ui_text_scaled and the ui_hud helpers (default: the HUD sans)
}

ui_init :: proc(ui: ^Ui, theme := UI_THEME_DEFAULT) {
    ui.theme = theme
}

ui_destroy :: proc(ui: ^Ui) {
    delete(ui.clipboard)
    delete(ui.cmds); delete(ui.focusables); delete(ui.prev_focusables); delete(ui.id_stack)
    ui^ = {}
}

ui_id :: proc(ui: ^Ui, label: string) -> u64 {
    seed := len(ui.id_stack) > 0 ? ui.id_stack[len(ui.id_stack) - 1] : 0xcbf29ce484222325
    return hash.fnv64a(transmute([]u8)label, seed)
}

ui_push_id :: proc(ui: ^Ui, label: string) { append(&ui.id_stack, ui_id(ui, label)) }
ui_pop_id  :: proc(ui: ^Ui) { pop(&ui.id_stack) }

// Starts a frame with a panel at (x, y) of the given width.
ui_begin :: proc(ui: ^Ui, input: Ui_Input, x, y, width: f32) {
    clear(&ui.cmds)
    ui.input = input
    ui.origin = {x, y}
    ui.width = width
    ui.cursor = {x + ui.theme.pad, y + ui.theme.pad}
    ui.in_row = false
    ui.hot = 0
    // navigation over last frame's focus order
    clear(&ui.prev_focusables)
    for f in ui.focusables { append(&ui.prev_focusables, f) }
    clear(&ui.focusables)
    captured := ui.text_capture != 0 && ui.text_capture == ui.focus
    if n := len(ui.prev_focusables); n > 0 && ((!captured && (input.nav_up || input.nav_down)) || input.tab) {
        down := input.nav_down || input.tab
        cur := -1
        for f, i in ui.prev_focusables { if f == ui.focus { cur = i } }
        if cur < 0 { cur = down ? n - 1 : 0 }
        cur = (cur + (down ? 1 : n - 1)) % n
        ui.focus = ui.prev_focusables[cur]
        ui.text_capture = 0
    }
    append(&ui.cmds, Ui_Cmd{}) // panel placeholder, sized in ui_end
}

// Ends the frame: sizes the panel behind the widgets. Returns the draw list.
ui_end :: proc(ui: ^Ui) -> []Ui_Cmd {
    if ui.clipping { ui_scroll_end(ui) }
    if ui.in_row { ui_row_end(ui) }
    h := ui.cursor.y - ui.origin.y + ui.theme.pad - ui.theme.spacing
    ui.cmds[0] = {rect = {ui.origin.x, ui.origin.y, ui.width, max(h, 0)}, color = ui.theme.panel}
    if !ui.input.mouse_down { ui.active = 0 }
    ui.prev_mouse_down = ui.input.mouse_down
    return ui.cmds[:]
}

// Lays the next widgets out left to right until ui_row_end.
ui_row_begin :: proc(ui: ^Ui) {
    ui.in_row = true
    ui.row_x = ui.cursor.x
    ui.row_h = 0
}

ui_row_end :: proc(ui: ^Ui) {
    ui.in_row = false
    ui.cursor.x = ui.origin.x + ui.theme.pad
    ui.cursor.y += ui.row_h + ui.theme.spacing
}

@(private="file")
ui_place :: proc(ui: ^Ui, w, h: f32) -> Ui_Rect {
    inner := ui.width - 2 * ui.theme.pad
    if ui.in_row {
        r := Ui_Rect{ui.row_x, ui.cursor.y, w > 0 ? w : (inner - ui.theme.spacing) * 0.5, h} // two per row by default
        ui.row_x += r.w + ui.theme.spacing
        ui.row_h = max(ui.row_h, h)
        return r
    }
    r := Ui_Rect{ui.cursor.x, ui.cursor.y, w > 0 ? w : inner, h}
    ui.cursor.y += h + ui.theme.spacing
    return r
}

ui_rect_contains :: proc "contextless" (r: Ui_Rect, p: [2]f32) -> bool {
    return p.x >= r.x && p.y >= r.y && p.x < r.x + r.w && p.y < r.y + r.h
}

ui_rect :: proc(ui: ^Ui, r: Ui_Rect, c: Ui_Color) {
    r := r
    if ui.clipping {
        // every command is an axis-aligned rect, so clipping on the CPU is exact
        x0, y0 := max(r.x, ui.clip.x), max(r.y, ui.clip.y)
        x1, y1 := min(r.x + r.w, ui.clip.x + ui.clip.w), min(r.y + r.h, ui.clip.y + ui.clip.h)
        if x1 <= x0 || y1 <= y0 { return }
        r = {x0, y0, x1 - x0, y1 - y0}
    }
    append(&ui.cmds, Ui_Cmd{rect = r, color = c})
}

// Fades and moves what was drawn since command `first` (len(ui.cmds) before
// drawing it): alpha scales every colour's alpha, offset moves the rects.
// For a panel that slides and fades in (tween.odin drives the two values).
// Clipping was applied when the commands were made, so move clipped
// content only by small amounts.
ui_cmds_fade :: proc(ui: ^Ui, first: int, alpha: f32, offset := [2]f32{}) {
    a := clamp(alpha, 0, 1)
    for i in max(first, 0) ..< len(ui.cmds) {
        c := &ui.cmds[i]
        c.color[3] = u8(f32(c.color[3]) * a + 0.5)
        c.rect.x += offset.x
        c.rect.y += offset.y
    }
}

ui_text_width :: proc(ui: ^Ui, text: string) -> f32 {
    return f32(easy.width(ui_safe_text(text))) * ui.theme.text_scale
}

// The stroke font is ASCII: each codepoint outside 32..126 (UTF-8 decoded,
// an invalid byte counts as one) becomes one '?'.
@(private="file")
ui_safe_text :: proc(text: string) -> string {
    ok := true
    for i in 0 ..< len(text) { if text[i] != '\n' && (text[i] < 32 || text[i] > 126) { ok = false; break } }
    if ok { return text }
    b := make([dynamic]u8, 0, len(text), context.temp_allocator)
    for i := 0; i < len(text); {
        r, w := text_decode(text, i)
        i += w
        append(&b, (r == '\n' || (r >= 32 && r <= 126)) ? u8(r) : '?')
    }
    return string(b[:])
}

// Text as rectangles (the stroke font's segments).
ui_text :: proc(ui: ^Ui, x, y: f32, text: string, color: Ui_Color) {
    t := ui_safe_text(text)
    quads := make([]easy.Quad, len(t) * 16 + 16, context.temp_allocator)
    n := easy.print(x, y, t, easy.Color(color), quads, ui.theme.text_scale)
    for q in quads[:n] {
        ui_rect(ui, {q.tl.v.x, q.tl.v.y, q.br.v.x - q.tl.v.x, q.br.v.y - q.tl.v.y}, color)
    }
}

ui_label :: proc(ui: ^Ui, text: string) {
    h := 12 * ui.theme.text_scale
    r := ui_place(ui, ui_text_width(ui, text), h)
    ui_text(ui, r.x, r.y + ui.theme.text_scale, text, ui.theme.text)
}

// hot / active / clicked for a focusable widget rect.
@(private="file")
ui_behave :: proc(ui: ^Ui, id: u64, r: Ui_Rect) -> (hot, held, clicked: bool) {
    append(&ui.focusables, id)
    over := ui_rect_contains(r, ui.input.mouse) && (!ui.clipping || ui_rect_contains(ui.clip, ui.input.mouse))
    if over { ui.hot = id; hot = true }
    pressed := ui.input.mouse_down && !ui.prev_mouse_down
    if over && pressed { ui.active = id; ui.focus = id }
    held = ui.active == id && ui.input.mouse_down
    released := !ui.input.mouse_down && ui.prev_mouse_down
    if ui.active == id && released && over { clicked = true }
    if ui.focus == id && ui.input.nav_accept { clicked = true }
    return
}

@(private="file")
ui_frame :: proc(ui: ^Ui, id: u64, r: Ui_Rect, hot, held: bool) {
    c := held ? ui.theme.active : (hot ? ui.theme.hot : ui.theme.widget)
    if ui.focus == id { ui_rect(ui, {r.x - 2, r.y - 2, r.w + 4, r.h + 4}, ui.theme.focus) }
    ui_rect(ui, r, c)
}

ui_button :: proc(ui: ^Ui, label: string) -> bool {
    id := ui_id(ui, label)
    r := ui_place(ui, 0, ui.theme.widget_h)
    hot, held, clicked := ui_behave(ui, id, r)
    ui_frame(ui, id, r, hot, held)
    tw := ui_text_width(ui, label)
    ui_text(ui, r.x + (r.w - tw) * 0.5, r.y + (r.h - 10 * ui.theme.text_scale) * 0.5, label, ui.theme.text)
    return clicked
}

ui_checkbox :: proc(ui: ^Ui, label: string, value: ^bool) -> (changed: bool) {
    id := ui_id(ui, label)
    r := ui_place(ui, 0, ui.theme.widget_h)
    hot, held, clicked := ui_behave(ui, id, r)
    if clicked { value^ = !value^; changed = true }
    box := Ui_Rect{r.x, r.y, r.h, r.h}
    ui_frame(ui, id, box, hot, held)
    if value^ { ui_rect(ui, {box.x + 6, box.y + 6, box.w - 12, box.h - 12}, ui.theme.accent) }
    ui_text(ui, r.x + r.h + ui.theme.pad, r.y + (r.h - 10 * ui.theme.text_scale) * 0.5, label, ui.theme.text)
    return
}

// Horizontal slider; drag with the mouse, or nudge with left/right when focused.
ui_slider :: proc(ui: ^Ui, label: string, value: ^f32, lo, hi: f32, step: f32 = 0) -> (changed: bool) {
    id := ui_id(ui, label)
    r := ui_place(ui, 0, ui.theme.widget_h)
    hot, held, _ := ui_behave(ui, id, r)
    old := value^
    if held && r.w > 0 {
        t := clamp((ui.input.mouse.x - r.x) / r.w, 0, 1)
        value^ = lo + t * (hi - lo)
    }
    if ui.focus == id {
        nudge := step > 0 ? step : (hi - lo) / 20
        if ui.input.nav_left { value^ -= nudge }
        if ui.input.nav_right { value^ += nudge }
    }
    if step > 0 { value^ = lo + math.round((value^ - lo) / step) * step }
    value^ = clamp(value^, min(lo, hi), max(lo, hi))
    changed = value^ != old
    ui_frame(ui, id, r, hot, held)
    t := hi != lo ? (value^ - lo) / (hi - lo) : 0
    ui_rect(ui, {r.x, r.y, r.w * t, r.h}, ui.theme.accent)
    ui_text(ui, r.x + ui.theme.pad, r.y + (r.h - 10 * ui.theme.text_scale) * 0.5, label, ui.theme.text)
    return
}

// Scrolling region `height` px tall; widgets between begin and end scroll by
// *scroll (px), clipped to the region. The wheel scrolls it while hovered.
ui_scroll_begin :: proc(ui: ^Ui, label: string, height: f32, scroll: ^f32) {
    if ui.in_row { ui_row_end(ui) }
    r := ui_place(ui, 0, height)
    ui_rect(ui, r, {0, 0, 0, 60})
    if ui_rect_contains(r, ui.input.mouse) { scroll^ += ui.input.wheel * 12 * ui.theme.text_scale }
    if scroll^ < 0 { scroll^ = 0 }
    ui.clip = r
    ui.clipping = true
    ui.scroll_ptr = scroll
    ui.scroll_top = r.y
    ui.cursor.y = r.y + ui.theme.spacing - scroll^
    _ = label
}

ui_scroll_end :: proc(ui: ^Ui) {
    if !ui.clipping { return }
    if ui.in_row { ui_row_end(ui) }
    r := ui.clip
    content := ui.cursor.y + ui.scroll_ptr^ - ui.scroll_top
    max_scroll := max(content - r.h, 0)
    ui.scroll_ptr^ = min(ui.scroll_ptr^, max_scroll)
    ui.clipping = false
    // scrollbar
    if max_scroll > 0 {
        bar_h := max(r.h * r.h / content, 12)
        t := ui.scroll_ptr^ / max_scroll
        ui_rect(ui, {r.x + r.w - 5, r.y + (r.h - bar_h) * t, 4, bar_h}, ui.theme.hot)
    }
    ui.cursor = {ui.origin.x + ui.theme.pad, r.y + r.h + ui.theme.spacing}
    ui.scroll_ptr = nil
}

// One-line text field editing `buf` (ASCII). Click or navigate to focus,
// type, Backspace deletes, Enter returns submitted = true.
ui_text_input :: proc(ui: ^Ui, label: string, buf: ^[dynamic]u8, max_len := 64) -> (changed, submitted: bool) {
    id := ui_id(ui, label)
    r := ui_place(ui, 0, ui.theme.widget_h)
    hot, held, _ := ui_behave(ui, id, r)
    if ui.focus == id {
        for i in 0 ..< len(ui.input.text) {
            c := ui.input.text[i]
            if c >= 32 && c <= 126 && len(buf) < max_len { append(buf, c); changed = true }
        }
        if ui.input.backspace && len(buf) > 0 { pop(buf); changed = true }
        if ui.input.enter { submitted = true }
    }
    ui_frame(ui, id, r, hot, held)
    text := string(buf[:])
    shown := len(text) > 0 ? text : label
    col := len(text) > 0 ? ui.theme.text : Ui_Color{ui.theme.text[0], ui.theme.text[1], ui.theme.text[2], 120}
    ty := r.y + (r.h - 10 * ui.theme.text_scale) * 0.5
    ui_text(ui, r.x + ui.theme.pad, ty, shown, col)
    if ui.focus == id {
        cx := r.x + ui.theme.pad + (len(text) > 0 ? ui_text_width(ui, text) : 0) + 1
        ui_rect(ui, {cx, ty - 1, 2, 10 * ui.theme.text_scale + 2}, ui.theme.focus) // caret
    }
    return
}

// Line and column of a byte offset in multi-line text.
ui_text_line_col :: proc "contextless" (text: string, at: int) -> (line, col: int) {
    for i in 0 ..< min(at, len(text)) {
        if text[i] == '\n' { line += 1; col = 0 } else { col += 1 }
    }
    return
}

// Byte offset of (line, col), col clamped to the line's length.
ui_text_offset :: proc "contextless" (text: string, line, col: int) -> int {
    l, start := 0, 0
    for i in 0 ..< len(text) {
        if l == line { break }
        if text[i] == '\n' { l += 1; start = i + 1 }
    }
    if l < line { return len(text) }
    end := start
    for end < len(text) && text[end] != '\n' { end += 1 }
    return start + min(max(col, 0), end - start)
}

// Multi-line text editor over `buf` (ASCII) with a caret the caller keeps.
// Typing inserts at the caret, Enter inserts a line break, Backspace deletes
// before the caret (joining lines), arrows move the caret (up / down keep
// the column, clamped to the line). While focused it owns the arrow keys;
// Tab or a click elsewhere leaves it. Shows `lines` lines and follows the
// caret; long lines are cut at the right edge.
// With `anchor` (optional, kept by the caller) the area also selects: Shift +
// arrows extend the selection from the anchor, typing / Enter / Backspace /
// paste replace it, copy and cut put it in Ui.clipboard.
ui_text_area :: proc(ui: ^Ui, label: string, buf: ^[dynamic]u8, caret: ^int, lines := 6, max_len := 4096, anchor: ^int = nil) -> (changed: bool) {
    own_anchor := caret^
    anchor := anchor != nil ? anchor : &own_anchor
    id := ui_id(ui, label)
    line_h := 12 * ui.theme.text_scale
    r := ui_place(ui, 0, f32(lines) * line_h + 2 * ui.theme.pad)
    hot, held, _ := ui_behave(ui, id, r)
    caret^ = min(max(caret^, 0), len(buf))
    anchor^ = min(max(anchor^, 0), len(buf))
    if ui.focus == id {
        ui.text_capture = id
        in_ := ui.input
        sel_lo, sel_hi := min(caret^, anchor^), max(caret^, anchor^)
        if (in_.copy || in_.cut) && sel_hi > sel_lo {
            clear(&ui.clipboard)
            append(&ui.clipboard, ..buf[sel_lo:sel_hi])
        }
        // anything that inserts or deletes first removes the selection
        edits := len(in_.text) > 0 || len(in_.paste) > 0 || in_.enter || in_.backspace || in_.cut
        if edits && sel_hi > sel_lo {
            remove_range(buf, sel_lo, sel_hi)
            caret^ = sel_lo
            changed = true
        } else if in_.backspace && caret^ > 0 {
            ordered_remove(buf, caret^ - 1); caret^ -= 1; changed = true
        }
        insert := proc(buf: ^[dynamic]u8, caret: ^int, c: u8, max_len: int) -> bool {
            if !(c >= 32 && c <= 126 || c == '\n') || len(buf) >= max_len { return false }
            inject_at(buf, caret^, c); caret^ += 1
            return true
        }
        for i in 0 ..< len(in_.text) { if insert(buf, caret, in_.text[i], max_len) { changed = true } }
        for i in 0 ..< len(in_.paste) { if insert(buf, caret, in_.paste[i], max_len) { changed = true } }
        if in_.enter && insert(buf, caret, '\n', max_len) { changed = true }
        moved := false
        if in_.nav_left && caret^ > 0 { caret^ -= 1; moved = true }
        if in_.nav_right && caret^ < len(buf) { caret^ += 1; moved = true }
        if in_.nav_up || in_.nav_down {
            text := string(buf[:])
            l, c := ui_text_line_col(text, caret^)
            if in_.nav_up && l > 0 { caret^ = ui_text_offset(text, l - 1, c) }
            if in_.nav_down { caret^ = ui_text_offset(text, l + 1, c) }
            moved = true
        }
        if changed || (moved && !in_.shift) { anchor^ = caret^ }
    } else if ui.text_capture == id {
        ui.text_capture = 0
    }
    ui_frame(ui, id, r, hot, held)
    text := string(buf[:])
    cl, cc := ui_text_line_col(text, caret^)
    top := max(cl - lines + 1, 0) // follow the caret
    inner := r.w - 2 * ui.theme.pad
    if len(text) == 0 && ui.focus != id {
        ui_text(ui, r.x + ui.theme.pad, r.y + ui.theme.pad, label, {ui.theme.text[0], ui.theme.text[1], ui.theme.text[2], 120})
    }
    line, start := 0, 0
    for i := 0; i <= len(text); i += 1 {
        if i < len(text) && text[i] != '\n' { continue }
        if line >= top && line < top + lines {
            seg := text[start:i]
            for len(seg) > 0 && ui_text_width(ui, seg) > inner { seg = seg[:len(seg) - 1] }
            y := r.y + ui.theme.pad + f32(line - top) * line_h
            if lo, hi := min(caret^, anchor^), max(caret^, anchor^); hi > lo && ui.focus == id {
                a, b := max(lo, start), min(hi, i)
                if b > a || (lo <= i && hi > i) { // selected part of this line (or its line break)
                    x0 := ui_text_width(ui, text[start:a])
                    x1 := ui_text_width(ui, text[start:b]) + (hi > i ? 4 : 0)
                    ui_rect(ui, {r.x + ui.theme.pad + min(x0, inner), y, min(x1, inner) - min(x0, inner), line_h}, {ui.theme.focus[0], ui.theme.focus[1], ui.theme.focus[2], 90})
                }
            }
            ui_text(ui, r.x + ui.theme.pad, y + ui.theme.text_scale, seg, ui.theme.text)
            if ui.focus == id && line == cl {
                cx := r.x + ui.theme.pad + min(ui_text_width(ui, text[start:start + cc]), inner) + 1
                ui_rect(ui, {cx, y, 2, line_h}, ui.theme.focus) // caret
            }
        }
        line += 1
        start = i + 1
    }
    return
}

// Renders a draw list with an SDL renderer (the 2D path). Glyphs of the HUD
// font are baked at the renderer's scale (RenderSetLogicalSize / SetScale),
// so text stays sharp in a scaled-up low-resolution game.
ui_draw_sdl :: proc(cmds: []Ui_Cmd, renderer: ^SDL.Renderer) {
    SDL.SetRenderDrawBlendMode(renderer, .BLEND)
    sx, sy: f32 = 1, 1
    SDL.RenderGetScale(renderer, &sx, &sy)
    if sx <= 0 || sy <= 0 { sx, sy = 1, 1 }
    tex := ui_sdl_font_prepare(cmds, renderer, sy)
    images := ui_sdl_images_prepare(cmds, renderer)
    for c in cmds {
        if c.image != 0 {
            if images == nil || c.color[3] == 0 { continue }
            tx, ty, tw, th, ok := ui_image_cmd_texels(c)
            if !ok || c.rect.w <= 0 || c.rect.h <= 0 { continue }
            src := SDL.Rect{i32(math.round(tx)), i32(math.round(ty)), max(1, i32(math.round(tw))), max(1, i32(math.round(th)))}
            dst := SDL.FRect{c.rect.x, c.rect.y, c.rect.w, c.rect.h}
            SDL.SetTextureColorMod(images, c.color[0], c.color[1], c.color[2])
            SDL.SetTextureAlphaMod(images, c.color[3])
            SDL.RenderCopyF(renderer, images, &src, &dst)
            continue
        }
        if c.glyph > 0 {
            if tex == nil || c.color[3] == 0 { continue }
            e, ok := ui_font_atlas_glyph(int(c.glyph) - 1, ui_font_px_at(c.glyph_px, sy), c.font)
            if !ok { continue }
            px := f32(ui_font_px_at(c.glyph_px, sy))
            ex := px / c.glyph_px // bitmap px per UI px (≈ sy)
            src := SDL.Rect{e.x, e.y, e.w, e.h}
            dst := SDL.FRect{math.round(c.rect.x * sx) / sx + f32(e.ox) / ex, math.round(c.rect.y * sy) / sy + f32(e.oy) / ex,
                             f32(e.w) / ex, f32(e.h) / ex}
            SDL.SetTextureColorMod(tex, c.color[0], c.color[1], c.color[2])
            SDL.SetTextureAlphaMod(tex, c.color[3])
            SDL.RenderCopyF(renderer, tex, &src, &dst)
            continue
        }
        if c.rect.w <= 0 || c.rect.h <= 0 { continue }
        SDL.SetRenderDrawColor(renderer, c.color[0], c.color[1], c.color[2], c.color[3])
        r := SDL.FRect{c.rect.x, c.rect.y, c.rect.w, c.rect.h}
        SDL.RenderFillRectF(renderer, &r)
    }
}

@(private="file")
ui_sdl_font: struct {
    renderer: ^SDL.Renderer,
    tex:      ^SDL.Texture,
    version:  u32,
}

// Bakes every glyph the list needs, then uploads the atlas if it changed.
@(private="file")
ui_sdl_font_prepare :: proc(cmds: []Ui_Cmd, renderer: ^SDL.Renderer, scale: f32) -> ^SDL.Texture {
    any_glyph := false
    for attempt in 0 ..< 2 {
        resets := ui_font_atlas().resets
        for c in cmds {
            if c.glyph == 0 { continue }
            any_glyph = true
            ui_font_atlas_glyph(int(c.glyph) - 1, ui_font_px_at(c.glyph_px, scale), c.font)
        }
        if ui_font_atlas().resets == resets { break }
        _ = attempt
    }
    if !any_glyph { return ui_sdl_font.tex }
    f := &ui_sdl_font
    if f.renderer != renderer || f.tex == nil {
        f.renderer = renderer // a texture of an earlier renderer went with it
        f.tex = SDL.CreateTexture(renderer, .RGBA32, .STATIC, UI_FONT_ATLAS_SIZE, UI_FONT_ATLAS_SIZE)
        if f.tex == nil { return nil }
        SDL.SetTextureBlendMode(f.tex, .BLEND)
        SDL.SetTextureScaleMode(f.tex, .Nearest)
        f.version = ~ui_font_atlas().version
    }
    a := ui_font_atlas()
    if f.version != a.version {
        rgba := make([]u8, UI_FONT_ATLAS_SIZE * UI_FONT_ATLAS_SIZE * 4, context.temp_allocator)
        for v, i in a.pixels { rgba[i * 4] = 255; rgba[i * 4 + 1] = 255; rgba[i * 4 + 2] = 255; rgba[i * 4 + 3] = v }
        SDL.UpdateTexture(f.tex, nil, raw_data(rgba), UI_FONT_ATLAS_SIZE * 4)
        f.version = a.version
    }
    return f.tex
}

@(private="file")
ui_sdl_images: struct {
    renderer: ^SDL.Renderer,
    tex:      ^SDL.Texture,
    version:  u32,
}

// Uploads the image atlas (ui_image.odin) when the list has images and it changed.
@(private="file")
ui_sdl_images_prepare :: proc(cmds: []Ui_Cmd, renderer: ^SDL.Renderer) -> ^SDL.Texture {
    any_image := false
    for c in cmds { if c.image != 0 { any_image = true; break } }
    if !any_image { return ui_sdl_images.tex }
    a := ui_image_atlas()
    if a.pixels == nil { return nil }
    f := &ui_sdl_images
    if f.renderer != renderer || f.tex == nil {
        f.renderer = renderer
        f.tex = SDL.CreateTexture(renderer, .RGBA32, .STATIC, UI_IMAGE_ATLAS_SIZE, UI_IMAGE_ATLAS_SIZE)
        if f.tex == nil { return nil }
        SDL.SetTextureBlendMode(f.tex, .BLEND)
        SDL.SetTextureScaleMode(f.tex, .Linear)
        f.version = ~a.version
    }
    if f.version != a.version {
        SDL.UpdateTexture(f.tex, nil, raw_data(a.pixels), UI_IMAGE_ATLAS_SIZE * 4)
        f.version = a.version
    }
    return f.tex
}

// Frees the SDL textures of the HUD font and image atlases (before destroying the renderer).
ui_draw_sdl_release :: proc() {
    if ui_sdl_font.tex != nil { SDL.DestroyTexture(ui_sdl_font.tex) }
    ui_sdl_font = {}
    if ui_sdl_images.tex != nil { SDL.DestroyTexture(ui_sdl_images.tex) }
    ui_sdl_images = {}
}
