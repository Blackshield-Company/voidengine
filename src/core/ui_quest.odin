package voidengine

// ============================================================================
// ui_quest: the journal panel (quest list on the left, the selected quest's
// details on the right, both scrolling) and a small HUD tracker for the
// tracked quest, over Quest_Log (quest.odin), on the immediate-mode draw
// list. Text goes through the font chain (text.odin): any language works.
//
//   ve.ui_quest_journal_step(&journal, &log, ve.ui_menu_nav_actions(&input, &controls), input.wheel)
//   ve.ui_quest_journal_draw(&ui, &journal, &log, {40, 30, 400, 210}, 1)
//   ve.ui_quest_tracker(&ui, &log, {VIEW_W - 8, 22}, 1, .Top_Right)
// Keys: up / down pick a quest, confirm tracks it, left / right (or the
// wheel) scroll its details; a click on a row picks it.
// ============================================================================

import "core:fmt"
import "core:math"

Quest_Journal_Ui :: struct {
    selected:  int, // position in quest_journal_order
    list_top:  int, // first list row shown
    scroll:    f32, // detail scroll, px
    rows:      [16]Ui_Rect, // list rows of the last draw (pointer)
    nrows:     int,
    first_row: int,
    max_scroll: f32,
}

// The panel's words (English by default; a game passes its own language).
Quest_Journal_Text :: struct {
    title, active, complete, failed, optional, tracked, empty, track_hint: string,
}

QUEST_JOURNAL_TEXT_DEFAULT :: Quest_Journal_Text{
    title = "Journal", active = "Active", complete = "Complete", failed = "Failed", optional = "optional",
    tracked = "Tracked", empty = "No quests yet", track_hint = "confirm: track",
}

Quest_Style :: struct {
    panel, list, sel, ink, dim, accent, done, fail, bar: Ui_Color,
}

QUEST_STYLE_DEFAULT :: Quest_Style{
    panel = {14, 16, 22, 230}, list = {24, 27, 36, 235}, sel = {240, 200, 120, 50}, ink = UI_HUD_INK, dim = {150, 154, 164, 220},
    accent = {240, 200, 120, 255}, done = {130, 220, 140, 255}, fail = {240, 110, 100, 255}, bar = {90, 96, 112, 255},
}

// One frame of input. Returns true when the tracked quest changed.
ui_quest_journal_step :: proc(st: ^Quest_Journal_Ui, log: ^Quest_Log, nav: Ui_Menu_Nav, wheel: f32 = 0, line_px: f32 = 14) -> (tracked: bool) {
    order := quest_journal_order(log)
    n := len(order)
    if n == 0 { st.selected = 0; return }
    old := st.selected
    if nav.up { st.selected = (st.selected + n - 1) % n }
    if nav.down { st.selected = (st.selected + 1) % n }
    if nav.click || nav.pointer_moved {
        for k in 0 ..< st.nrows {
            if ui_rect_contains(st.rows[k], nav.pointer) && nav.click { st.selected = st.first_row + k }
        }
    }
    st.selected = quest_ui_clamp(st.selected, 0, n - 1)
    if st.selected != old { st.scroll = 0 }
    if nav.right { st.scroll += line_px * 2 }
    if nav.left { st.scroll -= line_px * 2 }
    st.scroll -= wheel * line_px * 2 // wheel up (positive) scrolls up
    st.scroll = clamp(st.scroll, 0, max(st.max_scroll, 0))
    if nav.confirm {
        q := order[st.selected]
        if log.quests[q].state == .Active && log.tracked != q { tracked = quest_track(log, log.quests[q].id) }
    }
    return
}

@(private = "file")
quest_state_color :: proc "contextless" (s: Quest_State, style: Quest_Style) -> Ui_Color {
    switch s {
    case .Active: return style.accent
    case .Complete: return style.done
    case .Failed: return style.fail
    case .Hidden: return style.dim
    }
    return style.dim
}

@(private = "file")
quest_box :: proc(ui: ^Ui, r: Ui_Rect, done: bool, ink: Ui_Color, s: f32) {
    b := max(1, math.round(s))
    ui_rect(ui, r, ink)
    ui_rect(ui, {r.x + b, r.y + b, r.w - 2 * b, r.h - 2 * b}, {10, 12, 16, 255})
    if done { ui_rect(ui, {r.x + 2 * b + 1, r.y + 2 * b + 1, r.w - 4 * b - 2, r.h - 4 * b - 2}, ink) }
}

// The journal in rect r: the list (state colour, the tracked quest marked)
// and the selected quest's title, state, wrapped description and
// objectives with counters. Call between ui_hud_begin and ui_end.
ui_quest_journal_draw :: proc(ui: ^Ui, st: ^Quest_Journal_Ui, log: ^Quest_Log, r: Ui_Rect, scale: f32 = 1, text := QUEST_JOURNAL_TEXT_DEFAULT, style := QUEST_STYLE_DEFAULT) {
    s := scale
    mode: Ui_Font = ui.hud_font == .Text ? .Text : .Sans
    pad := math.round(8 * s)
    ui_rect(ui, r, style.panel)
    ui_rect(ui, {r.x, r.y, r.w, max(1, math.round(s))}, style.bar)
    ui_text_scaled(ui, r.x + pad, r.y + pad * 0.6, text.title, style.accent, s * 1.3, UI_HUD_SHADOW)
    top := r.y + pad + 18 * s
    order := quest_journal_order(log)
    if len(order) == 0 {
        ui_text_scaled(ui, r.x + pad, top + pad, text.empty, style.dim, s, UI_HUD_SHADOW)
        st.nrows = 0
        return
    }
    st.selected = quest_ui_clamp(st.selected, 0, len(order) - 1)
    // list
    list := Ui_Rect{r.x + pad, top, math.round(r.w * 0.38), r.y + r.h - pad - top}
    ui_rect(ui, list, style.list)
    row_h := math.round(18 * s)
    shown := quest_ui_clamp(int(list.h / row_h), 1, len(st.rows))
    if st.selected < st.list_top { st.list_top = st.selected }
    if st.selected >= st.list_top + shown { st.list_top = st.selected - shown + 1 }
    st.list_top = quest_ui_clamp(st.list_top, 0, max(len(order) - shown, 0))
    st.first_row = st.list_top
    st.nrows = 0
    for k in 0 ..< min(shown, len(order) - st.list_top) {
        i := st.list_top + k
        q := &log.quests[order[i]]
        rr := Ui_Rect{list.x, list.y + f32(k) * row_h, list.w, row_h}
        st.rows[k] = rr
        st.nrows += 1
        if i == st.selected { ui_rect(ui, rr, style.sel) }
        dot := math.round(6 * s)
        ui_rect(ui, {rr.x + pad * 0.6, rr.y + (row_h - dot) / 2, dot, dot}, quest_state_color(q.state, style))
        if order[i] == log.tracked { ui_rect(ui, {rr.x, rr.y, max(2, math.round(2 * s)), rr.h}, style.accent) }
        title := q.title
        maxw := rr.w - pad * 0.6 - dot - pad
        if text_width(title, 12 * s, mode) > maxw { // cut long titles with an ellipsis
            for len(title) > 0 && text_width(fmt.tprintf("%s…", title), 12 * s, mode) > maxw {
                _, w := text_last_rune(title)
                title = title[:len(title) - w]
            }
            title = fmt.tprintf("%s…", title)
        }
        ink := q.state == .Active ? style.ink : style.dim
        ui_text_scaled(ui, rr.x + pad * 0.6 + dot + pad * 0.6, rr.y + (row_h - 12 * s) / 2, title, ink, s, UI_HUD_SHADOW)
    }
    // details, scrolled and clipped
    q := &log.quests[order[st.selected]]
    d := Ui_Rect{list.x + list.w + pad, top, r.x + r.w - pad - (list.x + list.w + pad), list.h}
    old_clip, old_clipping := ui.clip, ui.clipping
    ui.clip, ui.clipping = d, true
    y := d.y - st.scroll
    lines := text_wrap(q.title, 12 * s * 1.25, d.w - 6 * s, mode)
    for ln in lines { ui_text_scaled(ui, d.x, y, ln, style.accent, s * 1.25, UI_HUD_SHADOW); y += 15 * s * 1.25 }
    state := q.state == .Active ? text.active : q.state == .Complete ? text.complete : text.failed
    if order[st.selected] == log.tracked { state = fmt.tprintf("%s · %s", state, text.tracked) }
    ui_text_scaled(ui, d.x, y, state, quest_state_color(q.state, style), s * 0.9, UI_HUD_SHADOW)
    y += 16 * s
    for ln in text_wrap(q.description, 12 * s, d.w - 6 * s, mode) { ui_text_scaled(ui, d.x, y, ln, style.ink, s, UI_HUD_SHADOW); y += 14 * s }
    y += 6 * s
    for o in q.objectives[:q.nobj] {
        done := quest_objective_done(o)
        ink := done ? style.done : (o.optional ? style.dim : style.ink)
        box := math.round(9 * s)
        quest_box(ui, {d.x, y + math.round(2 * s), box, box}, done, ink, s)
        counter := o.need > 1 ? fmt.tprintf("%d/%d", o.count, o.need) : ""
        cw := len(counter) > 0 ? ui_text_size(ui, counter, s).x + 6 * s : 0
        label := o.optional ? fmt.tprintf("%s (%s)", o.text, text.optional) : o.text
        olines := text_wrap(label, 12 * s, d.w - box - 6 * s - cw - 6 * s, mode)
        for ln, k in olines {
            ui_text_scaled(ui, d.x + box + 6 * s, y, ln, ink, s, UI_HUD_SHADOW)
            if k == 0 && len(counter) > 0 { ui_text_scaled(ui, d.x + d.w - cw - 4 * s, y, counter, ink, s, UI_HUD_SHADOW) }
            y += 14 * s
        }
        y += 2 * s
    }
    content := y + st.scroll - d.y
    st.max_scroll = max(content - d.h, 0)
    ui.clip, ui.clipping = old_clip, old_clipping
    if st.max_scroll > 0 { // scrollbar
        bar_h := max(d.h * d.h / content, 10 * s)
        t := st.scroll / st.max_scroll
        ui_rect(ui, {d.x + d.w - 3 * s, d.y + (d.h - bar_h) * t, 3 * s, bar_h}, style.bar)
    }
}

// The last rune of s and its byte width (cutting text from the end).
text_last_rune :: proc "contextless" (s: string) -> (r: rune, width: int) {
    if len(s) == 0 { return 0, 0 }
    i := len(s) - 1
    for i > 0 && s[i] & 0xC0 == 0x80 && len(s) - i < 4 { i -= 1 }
    r, width = text_decode(s, i)
    if i + width != len(s) { return TEXT_REPLACEMENT, 1 }
    return
}

// The tracked quest on the HUD: its title and its objectives (done ones
// ticked), on a translucent box placed at `at` by anchor (Top_Right: at is
// the top-right corner). Returns the box (w 0: nothing tracked).
ui_quest_tracker :: proc(ui: ^Ui, log: ^Quest_Log, at: [2]f32, scale: f32 = 1, anchor := Ui_Anchor.Top_Right, max_w: f32 = 220, style := QUEST_STYLE_DEFAULT) -> Ui_Rect {
    if log.tracked < 0 || log.tracked >= len(log.quests) { return {} }
    q := &log.quests[log.tracked]
    if q.state != .Active { return {} }
    s := scale
    mode: Ui_Font = ui.hud_font == .Text ? .Text : .Sans
    pad := math.round(5 * s)
    box := math.round(7 * s)
    w := ui_text_size(ui, q.title, s).x
    Line :: struct { text: string, counter: string, done, first: bool }
    lines := make([dynamic]Line, context.temp_allocator)
    for o in q.objectives[:q.nobj] {
        if o.optional && !quest_objective_done(o) { continue }
        counter := o.need > 1 ? fmt.tprintf(" %d/%d", o.count, o.need) : ""
        avail := max_w * s - box - 5 * s - ui_text_size(ui, counter, s * 0.9).x
        for ln, k in text_wrap(o.text, 12 * s * 0.9, avail, mode) {
            append(&lines, Line{ln, k == 0 ? counter : "", quest_objective_done(o), k == 0})
            w = max(w, box + 5 * s + ui_text_size(ui, ln, s * 0.9).x + ui_text_size(ui, counter, s * 0.9).x)
        }
    }
    h := 14 * s + f32(len(lines)) * 12 * s
    bw, bh := w + 2 * pad, h + 2 * pad
    x, y := at.x, at.y
    #partial switch anchor {
    case .Top_Right, .Right, .Bottom_Right: x -= bw
    case .Top, .Center, .Bottom: x -= bw / 2
    }
    #partial switch anchor {
    case .Bottom_Left, .Bottom, .Bottom_Right: y -= bh
    case .Left, .Center, .Right: y -= bh / 2
    }
    r := Ui_Rect{math.round(x), math.round(y), bw, bh}
    ui_rect(ui, r, {0, 0, 0, 120})
    ui_rect(ui, {r.x, r.y, max(2, math.round(2 * s)), r.h}, style.accent)
    ty := r.y + pad
    ui_text_scaled(ui, r.x + pad, ty, q.title, style.accent, s, UI_HUD_SHADOW)
    ty += 14 * s
    for ln in lines {
        ink := ln.done ? style.done : style.ink
        if ln.first { quest_box(ui, {r.x + pad, ty + math.round(2 * s), box, box}, ln.done, ink, s * 0.8) }
        tx := r.x + pad + box + 5 * s
        ui_text_scaled(ui, tx, ty, ln.text, ink, s * 0.9, UI_HUD_SHADOW)
        if len(ln.counter) > 0 { ui_text_scaled(ui, tx + ui_text_size(ui, ln.text, s * 0.9).x, ty, ln.counter, ink, s * 0.9, UI_HUD_SHADOW) }
        ty += 12 * s
    }
    return r
}

@(private = "file")
quest_ui_clamp :: proc "contextless" (v, lo, hi: int) -> int { return v < lo ? lo : (v > hi ? hi : v) }
