package voidengine

// Menus for any game: title, pause, settings, controls. Immediate mode like the
// rest of the UI: each frame the game builds the item list of the page it is
// on, steps the menu with this frame's navigation, reacts to the event, then
// draws. Pages are the game's own ints (an enum works); Ui_Menu keeps the page
// stack and the cursor of each page. Keyboard, gamepad and mouse all drive it;
// values (toggles, sliders, choices) change in place through pointers.
//
//   items := [?]ve.Ui_Menu_Item{ve.ui_menu_action("Resume"), ve.ui_menu_action("Settings"), ve.ui_menu_action("Quit")}
//   ev := ve.ui_menu_step(&menu, items[:], ve.ui_menu_nav_keys(&e.input))
//   if ev.kind == .Activate && ev.item == 1 { ve.ui_menu_push(&menu, int(Page.Settings)) }
//   ve.ui_menu_draw(&ui, &menu, "Paused", items[:], {VIEW_W, VIEW_H})
//
// Keys: ui_menu_nav_keys reads fixed keys (arrows / WASD, Enter / Space,
// Esc / Backspace, pad). ui_menu_nav_actions reads them from the game's
// action map instead (UI_MENU_CONTROLS_DEFAULT holds the same keys as
// controls text), so menu keys can be rebound and confirm can differ from a
// gameplay key such as attack.

import "core:fmt"
import "core:math"
import SDL "vendor:sdl2"

Ui_Menu_Kind :: enum u8 {
    Action, // Enter / click: an Activate event (detail = right column text, e.g. a key)
    Toggle, // flips *toggle
    Slider, // left / right step *value inside lo..hi
    Choice, // left / right cycle *choice through choices
    Back,   // a Back event, like Escape
}

Ui_Menu_Item :: struct {
    kind:     Ui_Menu_Kind,
    label:    string,
    detail:   string, // Action: shown in the right column
    disabled: bool,   // shown dimmed, skipped by the cursor
    toggle:   ^bool,
    on_off:   [2]string, // Toggle: the value texts (default "On" / "Off"), e.g. localised
    value:    ^f32,
    lo, hi:   f32,
    step:     f32,
    choice:   ^int,
    choices:  []string,
}

ui_menu_action :: proc "contextless" (label: string, detail := "", disabled := false) -> Ui_Menu_Item {
    return {kind = .Action, label = label, detail = detail, disabled = disabled}
}
ui_menu_toggle :: proc "contextless" (label: string, value: ^bool) -> Ui_Menu_Item {
    return {kind = .Toggle, label = label, toggle = value}
}
ui_menu_slider :: proc "contextless" (label: string, value: ^f32, lo: f32 = 0, hi: f32 = 1, step: f32 = 0.1) -> Ui_Menu_Item {
    return {kind = .Slider, label = label, value = value, lo = lo, hi = hi, step = step}
}
ui_menu_choice :: proc "contextless" (label: string, value: ^int, choices: []string) -> Ui_Menu_Item {
    return {kind = .Choice, label = label, choice = value, choices = choices}
}
ui_menu_back :: proc "contextless" (label := "Back") -> Ui_Menu_Item { return {kind = .Back, label = label} }

// One frame of navigation: presses, not holds. pointer is in the same units
// the menu is drawn in (the game's view); pointer_moved lets the mouse pick
// the row under it without fighting the keyboard.
Ui_Menu_Nav :: struct {
    up, down, left, right: bool,
    confirm, back:         bool,
    pointer:               [2]f32,
    pointer_moved, click:  bool,
}

Ui_Menu_Event_Kind :: enum u8 { None, Activate, Change, Back }

Ui_Menu_Event :: struct {
    kind: Ui_Menu_Event_Kind,
    item: int, // index into items (-1 for Back from Escape)
}

UI_MENU_DEPTH :: 8
UI_MENU_MAX_ROWS :: 32 // rows drawn at once; a longer page scrolls
UI_MENU_MIN_SHRINK :: f32(0.5) // a long page shrinks to this share of its scale, then scrolls

Ui_Menu :: struct {
    pages:  [UI_MENU_DEPTH]int,
    cursor: [UI_MENU_DEPTH]int,
    depth:  int, // pages[depth] is the open page
    rows:   [UI_MENU_MAX_ROWS]Ui_Rect, // row rects from the last draw (pointer hits): rows[k] is item first + k
    nrows:  int,
    scale:  f32, // text scale of the last draw (slider bar size)
    top:    [UI_MENU_DEPTH]int, // first row shown on each page while it scrolls
    first:  int,                // item index of rows[0] in the last draw
    more:   [2]Ui_Rect,         // the "more" lines above and below a scrolled page (w 0: none)
}

// Open `page` as the only page (title screen, pause), cursor on the first item.
ui_menu_open :: proc "contextless" (m: ^Ui_Menu, page: int) {
    m^ = {}
    m.pages[0] = page
}

ui_menu_page :: proc "contextless" (m: ^Ui_Menu) -> int { return m.pages[m.depth] }

// Open a sub-page; Back (ui_menu_pop) returns to this page with its cursor kept.
ui_menu_push :: proc "contextless" (m: ^Ui_Menu, page: int) -> bool {
    if m.depth + 1 >= UI_MENU_DEPTH { return false }
    m.depth += 1
    m.pages[m.depth] = page
    m.cursor[m.depth] = 0
    m.top[m.depth] = 0
    m.nrows, m.first, m.more = 0, 0, {}
    return true
}

// Back to the parent page; false (and no change) on the first page.
ui_menu_pop :: proc "contextless" (m: ^Ui_Menu) -> bool {
    if m.depth == 0 { return false }
    m.depth -= 1
    m.nrows, m.first, m.more = 0, 0, {}
    return true
}

@(private = "file")
ui_menu_selectable :: proc "contextless" (it: Ui_Menu_Item) -> bool { return !it.disabled }

// Move the cursor, change values, report what happened. The cursor wraps and
// skips disabled items.
ui_menu_step :: proc(m: ^Ui_Menu, items: []Ui_Menu_Item, nav: Ui_Menu_Nav) -> (ev: Ui_Menu_Event) {
    ev.item = -1
    n := len(items)
    cur := &m.cursor[m.depth]
    if n == 0 {
        if nav.back { ev.kind = .Back }
        return
    }
    cur^ = clamp_int(cur^, 0, n - 1)
    if !ui_menu_selectable(items[cur^]) { ui_menu_move(cur, items, 1) }
    // pointer: hover picks the row, click activates it; a click on a "more"
    // line of a scrolled page moves to the first hidden row that way
    hit := -1
    for k in 0 ..< m.nrows {
        i := m.first + k
        if i < n && ui_rect_contains(m.rows[k], nav.pointer) { hit = i; break }
    }
    if hit >= 0 && ui_menu_selectable(items[hit]) && (nav.pointer_moved || nav.click) { cur^ = hit }
    if nav.click && hit < 0 && m.more[0].w > 0 && ui_rect_contains(m.more[0], nav.pointer) {
        cur^ = clamp_int(m.first - 1, 0, n - 1)
        if !ui_menu_selectable(items[cur^]) { ui_menu_move(cur, items, -1) }
    }
    if nav.click && hit < 0 && m.more[1].w > 0 && ui_rect_contains(m.more[1], nav.pointer) {
        cur^ = clamp_int(m.first + m.nrows, 0, n - 1)
        if !ui_menu_selectable(items[cur^]) { ui_menu_move(cur, items, 1) }
    }
    if nav.up { ui_menu_move(cur, items, -1) }
    if nav.down { ui_menu_move(cur, items, 1) }
    if !ui_menu_selectable(items[cur^]) {
        if nav.back { ev.kind = .Back }
        return
    }
    it := &items[cur^]
    ev.item = cur^
    dir := 0
    if nav.left { dir -= 1 }
    if nav.right { dir += 1 }
    activate := nav.confirm || (nav.click && hit == cur^)
    switch it.kind {
    case .Action:
        if activate { ev.kind = .Activate }
    case .Back:
        if activate { ev.kind = .Back }
    case .Toggle:
        if it.toggle != nil && (activate || dir != 0) { it.toggle^ = !it.toggle^; ev.kind = .Change }
    case .Slider:
        if it.value != nil {
            step := it.step > 0 ? it.step : (it.hi - it.lo) / 10
            if activate && dir == 0 {
                // a click sets the value where the bar was clicked; Enter steps up and wraps
                if nav.click && hit == cur^ && cur^ - m.first >= 0 && cur^ - m.first < m.nrows {
                    bar := ui_menu_slider_bar(m.rows[cur^ - m.first], m.scale)
                    t := clamp((nav.pointer.x - bar.x) / max(bar.w, 1), 0, 1)
                    dir = 0
                    v := it.lo + t * (it.hi - it.lo)
                    it.value^ = it.lo + math.round((v - it.lo) / step) * step
                } else {
                    it.value^ = it.value^ + step > it.hi + step * 0.5 ? it.lo : it.value^ + step
                }
                ev.kind = .Change
            }
            if dir != 0 { it.value^ += f32(dir) * step; ev.kind = .Change }
            it.value^ = clamp(it.value^, min(it.lo, it.hi), max(it.lo, it.hi))
        }
    case .Choice:
        if it.choice != nil && len(it.choices) > 0 {
            if activate && dir == 0 { dir = 1 }
            if dir != 0 {
                k := len(it.choices)
                it.choice^ = ((it.choice^ + dir) % k + k) % k
                ev.kind = .Change
            }
        }
    }
    if ev.kind == .None && nav.back { ev.kind, ev.item = .Back, -1 }
    return
}

@(private = "file")
ui_menu_move :: proc "contextless" (cur: ^int, items: []Ui_Menu_Item, dir: int) {
    n := len(items)
    for _ in 0 ..< n {
        cur^ = ((cur^ + dir) % n + n) % n
        if ui_menu_selectable(items[cur^]) { return }
    }
}

@(private = "file")
clamp_int :: proc "contextless" (v, lo, hi: int) -> int { return v < lo ? lo : (v > hi ? hi : v) }

// Keyboard (arrows, WASD, Enter / Space, Escape / Backspace), the first
// gamepad (d-pad and left stick, A confirm, B back, Start confirm) and the
// mouse. view_scale converts window pixels to menu units (window / view);
// pass 1 when the menu is drawn in window pixels.
ui_menu_nav_keys :: proc(input: ^InputState, view_scale: f32 = 1) -> (nav: Ui_Menu_Nav) {
    k :: proc(input: ^InputState, a, b: SDL.Scancode) -> bool { return input_is_key_pressed(input, a) || input_is_key_pressed(input, b) }
    nav.up = k(input, .UP, .W) || input_pad_pressed(input, .DPAD_UP)
    nav.down = k(input, .DOWN, .S) || input_pad_pressed(input, .DPAD_DOWN)
    nav.left = k(input, .LEFT, .A) || input_pad_pressed(input, .DPAD_LEFT)
    nav.right = k(input, .RIGHT, .D) || input_pad_pressed(input, .DPAD_RIGHT)
    nav.confirm = k(input, .RETURN, .SPACE) || input_is_key_pressed(input, .KP_ENTER) || input_pad_pressed(input, .A) || input_pad_pressed(input, .START)
    nav.back = k(input, .ESCAPE, .BACKSPACE) || input_pad_pressed(input, .B)
    s := view_scale > 0 ? view_scale : 1
    nav.pointer = {f32(input.mouse_x) / s, f32(input.mouse_y) / s}
    nav.pointer_moved = input.mouse_dx != 0 || input.mouse_dy != 0
    nav.click = input_is_mouse_pressed(input, 1)
    return
}

// Where the panel sits on `screen`. The zero value (Center) is the centred
// panel; the others keep UI_MENU_MARGIN from the named edges.
Ui_Menu_Anchor :: enum u8 { Center, Top, Bottom, Left, Right, Top_Left, Top_Right, Bottom_Left, Bottom_Right }

UI_MENU_MARGIN :: 8 // menu units kept between the panel and the screen edge

// Menu navigation through the game's action map (ui_menu_nav_actions): the
// action names a menu reads. Every name the map does not have falls back to
// the matching default keys of ui_menu_nav_keys, so a map without menu
// actions navigates exactly as before.
Ui_Menu_Actions :: struct {
    up, down, left, right, confirm, back: string,
}

UI_MENU_ACTIONS_DEFAULT :: Ui_Menu_Actions{
    up = "menu_up", down = "menu_down", left = "menu_left", right = "menu_right",
    confirm = "menu_confirm", back = "menu_back",
}

// The default menu keys as action-map text (input_action_map_load_text), the
// same keys ui_menu_nav_keys reads. Games add these lines to their controls
// and change the ones they need (e.g. drop SPACE from menu_confirm when Space
// attacks); listed actions can be rebound like any other.
UI_MENU_CONTROLS_DEFAULT :: `
menu_up: UP W PAD_DPAD_UP
menu_down: DOWN S PAD_DPAD_DOWN
menu_left: LEFT A PAD_DPAD_LEFT
menu_right: RIGHT D PAD_DPAD_RIGHT
menu_confirm: RETURN SPACE KP_ENTER PAD_A PAD_START
menu_back: ESCAPE BACKSPACE PAD_B
`

// Like ui_menu_nav_keys, but each direction / confirm / back is the press of
// an action in `actions` (names in `names`); a name the map does not hold
// uses its default keys. The mouse is read as in ui_menu_nav_keys.
ui_menu_nav_actions :: proc(input: ^InputState, actions: ^Input_Action_Map, names := UI_MENU_ACTIONS_DEFAULT, view_scale: f32 = 1) -> (nav: Ui_Menu_Nav) {
    nav = ui_menu_nav_keys(input, view_scale)
    if actions == nil { return }
    pick :: proc(input: ^InputState, m: ^Input_Action_Map, name: string, fallback: bool) -> bool {
        if len(name) == 0 || input_action_find(m, name) == nil { return fallback }
        return input_action_pressed(m, input, name)
    }
    nav.up = pick(input, actions, names.up, nav.up)
    nav.down = pick(input, actions, names.down, nav.down)
    nav.left = pick(input, actions, names.left, nav.left)
    nav.right = pick(input, actions, names.right, nav.right)
    nav.confirm = pick(input, actions, names.confirm, nav.confirm)
    nav.back = pick(input, actions, names.back, nav.back)
    return
}

Ui_Menu_Style :: struct {
    scale:  f32, // text scale (1 = 12 px lines)
    width:  f32, // panel width in menu units
    ink:    Ui_Color,
    dim:    Ui_Color, // disabled items, hints
    accent: Ui_Color, // the cursor row
    panel:  Ui_Color,
    shade:  Ui_Color, // drawn over the whole screen behind the panel (alpha 0: none)
    shadow: Ui_Color,
    border: Ui_Color, // panel outline (alpha 0: none)
    anchor: Ui_Menu_Anchor, // panel placement (Center: the middle of the screen)
    offset: [2]f32,         // added to the anchored position, menu units (+y down)
}

// Neutral: light ink on a dark translucent panel, a cool highlight. Games
// recolour it to their palette.
UI_MENU_STYLE_DEFAULT :: Ui_Menu_Style {
    scale  = 1.5,
    width  = 300,
    ink    = UI_HUD_INK,
    dim    = {150, 154, 162, 200},
    accent = {120, 190, 255, 255},
    panel  = {12, 14, 20, 210},
    shade  = {0, 0, 0, 110},
    shadow = UI_HUD_SHADOW,
    border = {255, 255, 255, 36},
}

UI_MENU_SLIDER_W :: 80 // slider bar width at text scale 1

// Top-left corner of a panel of `size` on `screen` (menu units, rounded):
// anchored per `anchor`, then moved by `offset`. Center (the zero value) is
// the middle of the screen, never above UI_MENU_MARGIN from the top.
ui_menu_panel_pos :: proc "contextless" (screen, size: [2]f32, anchor: Ui_Menu_Anchor, offset: [2]f32 = {}) -> [2]f32 {
    M :: f32(UI_MENU_MARGIN)
    x := (screen.x - size.x) / 2
    y := max((screen.y - size.y) / 2, M)
    #partial switch anchor {
    case .Left, .Top_Left, .Bottom_Left:    x = M
    case .Right, .Top_Right, .Bottom_Right: x = screen.x - size.x - M
    }
    #partial switch anchor {
    case .Top, .Top_Left, .Top_Right:          y = M
    case .Bottom, .Bottom_Left, .Bottom_Right: y = screen.y - size.y - M
    }
    return {math.round(x + offset.x), math.round(y + offset.y)}
}

@(private = "file")
ui_menu_slider_bar :: proc "contextless" (row: Ui_Rect, scale: f32) -> Ui_Rect {
    s := scale > 0 ? scale : 1
    w := math.round(UI_MENU_SLIDER_W * s)
    return {row.x + row.w - w - math.round(12 * s), row.y + math.round(row.h * 0.38), w, max(2, math.round(row.h * 0.24))}
}

UI_MENU_MORE_UNITS :: 16 // height of a "more" line of a scrolled page, at text scale 1 (rows are 22)

// Draw the open page on `screen` (the menu's units, e.g. the view size),
// centred unless style.anchor / style.offset place it elsewhere. Call between
// ui_hud_begin and ui_end; rows are kept for the pointer. A page too long for
// the view shrinks, down to UI_MENU_MIN_SHRINK of the style's scale; past
// that, or past UI_MENU_MAX_ROWS rows, it scrolls: the rows around the cursor
// are drawn with a "more" line above and below (a click on one moves into the
// hidden rows), and the window follows the cursor so the selection is always
// in view.
ui_menu_draw :: proc(ui: ^Ui, m: ^Ui_Menu, title: string, items: []Ui_Menu_Item, screen: [2]f32, style := UI_MENU_STYLE_DEFAULT) {
    s := style.scale > 0 ? style.scale : 1
    n := len(items)
    title_units := len(title) > 0 ? f32(34) : 0
    units := title_units + f32(n) * 22 + 24
    avail := screen.y - 16
    shown := n
    if units * s > avail && screen.y > 16 {
        fit := avail / units
        if fit >= s * UI_MENU_MIN_SHRINK {
            s = fit
        } else {
            s *= UI_MENU_MIN_SHRINK
            shown = int((avail / s - title_units - 24 - 2 * UI_MENU_MORE_UNITS) / 22)
        }
    }
    shown = n == 0 ? 0 : clamp_int(shown, 1, min(n, UI_MENU_MAX_ROWS))
    // the window of rows: the cursor and, when there is room, one row either side of it
    cur := m.cursor[m.depth]
    top := 0
    if shown < n {
        margin := shown >= 3 ? 1 : 0
        top = m.top[m.depth]
        if cur - margin < top { top = cur - margin }
        if cur + margin >= top + shown { top = cur + margin - shown + 1 }
        top = clamp_int(top, 0, n - shown)
    }
    m.top[m.depth], m.first = top, top
    row_h := math.round(22 * s)
    title_h := len(title) > 0 ? math.round(34 * s) : 0
    pad := math.round(12 * s)
    more_h := shown < n ? math.round(UI_MENU_MORE_UNITS * s) : 0
    // wide enough for the longest label plus its value column
    need: f32
    for it in items {
        right: f32
        switch it.kind {
        case .Action: right = len(it.detail) > 0 ? ui_text_size(ui, it.detail, s).x : 0
        case .Back:
        case .Toggle: right = max(ui_text_size(ui, len(it.on_off[1]) > 0 ? it.on_off[1] : "Off", s).x, ui_text_size(ui, len(it.on_off[0]) > 0 ? it.on_off[0] : "On", s).x)
        case .Slider: right = UI_MENU_SLIDER_W * s + ui_text_size(ui, "100%", s * 0.8).x + 8 * s
        case .Choice:
            for c in it.choices { right = max(right, ui_text_size(ui, c, s).x + ui_text_size(ui, "←  →", s).x) }
        }
        need = max(need, ui_text_size(ui, it.label, s).x + right + 24 * s + 2 * pad)
    }
    w := min(max(style.width * s / 1.5, need), screen.x - 16)
    h := title_h + f32(shown) * row_h + 2 * more_h + 2 * pad
    pos := ui_menu_panel_pos(screen, {w, h}, style.anchor, style.offset)
    x, y := pos.x, pos.y
    if style.shade[3] > 0 { ui_rect(ui, {0, 0, screen.x, screen.y}, style.shade) }
    ui_rect(ui, {x, y, w, h}, style.panel)
    if style.border[3] > 0 {
        b := max(1, math.round(s * 0.7))
        ui_rect(ui, {x, y, w, b}, style.border)
        ui_rect(ui, {x, y + h - b, w, b}, style.border)
        ui_rect(ui, {x, y + b, b, h - 2 * b}, style.border)
        ui_rect(ui, {x + w - b, y + b, b, h - 2 * b}, style.border)
    }
    if len(title) > 0 {
        ts := ui_text_size(ui, title, s * 1.4)
        ui_text_scaled(ui, math.round(x + (w - ts.x) / 2), y + pad, title, style.ink, s * 1.4, style.shadow)
    }
    m.nrows = shown
    m.scale = s
    m.more = {}
    if shown < n {
        above, below := top, n - top - shown
        line := proc(ui: ^Ui, r: Ui_Rect, text: string, s: f32, style: Ui_Menu_Style) {
            ts := ui_text_size(ui, text, s)
            ui_text_scaled(ui, math.round(r.x + (r.w - ts.x) / 2), math.round(r.y + (r.h - 12 * s) / 2), text, style.dim, s, style.shadow)
        }
        if above > 0 {
            m.more[0] = {x + pad * 0.5, y + pad + title_h, w - pad, more_h}
            line(ui, m.more[0], fmt.tprintf("↑  %d more", above), s, style)
        }
        if below > 0 {
            m.more[1] = {x + pad * 0.5, y + pad + title_h + more_h + f32(shown) * row_h, w - pad, more_h}
            line(ui, m.more[1], fmt.tprintf("↓  %d more", below), s, style)
        }
    }
    for &it, k in items[top:top + shown] {
        r := Ui_Rect{x + pad * 0.5, y + pad + title_h + more_h + f32(k) * row_h, w - pad, row_h}
        m.rows[k] = r
        i := top + k
        sel := i == cur && !it.disabled
        ink := it.disabled ? style.dim : (sel ? style.accent : style.ink)
        if sel {
            hl := style.accent
            hl[3] = 40
            ui_rect(ui, r, hl)
            ui_rect(ui, {r.x, r.y, max(2, math.round(2 * s)), r.h}, style.accent)
        }
        ty := math.round(r.y + (row_h - 12 * s) / 2)
        ui_text_scaled(ui, math.round(r.x + pad), ty, it.label, ink, s, style.shadow)
        right := ""
        switch it.kind {
        case .Action: right = it.detail
        case .Back:
        case .Toggle:
            if it.toggle != nil {
                right = it.toggle^ ? "On" : "Off"
                if t := it.on_off[it.toggle^ ? 0 : 1]; len(t) > 0 { right = t }
            }
        case .Choice:
            if it.choice != nil && it.choice^ >= 0 && it.choice^ < len(it.choices) {
                right = sel ? fmt.tprintf("← %s →", it.choices[it.choice^]) : it.choices[it.choice^]
            }
        case .Slider:
            if it.value != nil {
                bar := ui_menu_slider_bar(r, s)
                span := it.hi - it.lo
                t := span != 0 ? clamp((it.value^ - it.lo) / span, 0, 1) : 0
                back := style.dim
                back[3] = 90
                ui_rect(ui, bar, back)
                ui_rect(ui, {bar.x, bar.y, math.round(bar.w * t), bar.h}, ink)
                pct := fmt.tprintf("%d%%", int(math.round(t * 100)))
                ps := ui_text_size(ui, pct, s * 0.8)
                ui_text_scaled(ui, math.round(bar.x - ps.x - 8 * s), math.round(r.y + (row_h - 12 * s * 0.8) / 2), pct, ink, s * 0.8, style.shadow)
            }
        }
        if len(right) > 0 {
            rs := ui_text_size(ui, right, s)
            ui_text_scaled(ui, math.round(r.x + r.w - rs.x - pad), ty, right, ink, s, style.shadow)
        }
    }
}
