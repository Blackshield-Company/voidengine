package voidengine

// ============================================================================
// ui_inventory: the inventory grid widget over Inv_Grid (inventory_grid.odin),
// on the immediate-mode draw list (the SDL 2D path, gl3d_ui and vk3d_ui all
// draw it). Slots show the item icon (a built-in Ui_Icon tinted by the item
// colour, or the item's image) and the stack count; equip slots sit in a
// column to the right with their labels; a tooltip shows the name,
// description and stats of the slot under the pointer or the cursor.
//
// Input (Inv_Nav, filled from the menu actions with ui_inventory_nav):
//   keyboard / pad   arrows move the cursor (into the equip column and
//                    back), confirm picks up the whole stack or places what
//                    is held (move, merge or swap), the alt action picks up
//                    half (a split) or, while holding, places one, back puts
//                    the held stack back
//   mouse            press on a stack and drag it (right button: half),
//                    release over a slot to place it, anywhere else to put it
//                    back; hovering shows the tooltip
// Items never leave the grid while held: the stack stays in its slot until
// it is placed, so cancelling or closing the panel loses nothing.
//
//   ev := ve.ui_inventory_step(&inv_ui, &grid, &items, ve.ui_inventory_nav(&input, &controls), layout)
//   ve.ui_inventory_draw(&ui, &inv_ui, &grid, &items, layout, "Inventory")
// ============================================================================

import "core:fmt"
import "core:math"

Inv_Nav :: struct {
    up, down, left, right: bool, // pressed this frame
    pick:          bool, // confirm: pick up / place
    half:          bool, // pick up half / place one
    back:          bool, // put the held stack back
    pointer:       [2]f32,
    pointer_moved: bool,
    press:         bool, // primary button pressed this frame
    release:       bool, // the button that picked up was released this frame
    press_alt:     bool, // secondary button pressed this frame
}

Inv_Layout :: struct {
    x, y:      f32, // top-left of the first slot
    cell:      f32, // slot size
    gap:       f32, // between slots
    equip_gap: f32, // between the bag and the equip column
    scale:     f32, // text scale (12 px lines at 1)
}

inv_layout_default :: proc "contextless" (x, y: f32, cell: f32 = 32) -> Inv_Layout {
    return {x = x, y = y, cell = cell, gap = math.round(cell * 0.12), equip_gap = math.round(cell * 0.6), scale = cell / 32}
}

Inv_Ui_Event_Kind :: enum u8 { None, Picked, Placed, Cancelled, Refused }

Inv_Ui_Event :: struct {
    kind:   Inv_Ui_Event_Kind,
    move:   Inv_Move, // Placed: what the grid did
    from:   int,
    to:     int,
    count:  int,
}

Inv_Ui :: struct {
    cursor:     int,
    held_from:  int, // -1: nothing held
    held_count: int,
    held_mouse: bool, // picked by the mouse (released to place)
    hover:      int,  // slot under the pointer, -1 none
    use_pointer: bool, // the last input was the mouse (the tooltip follows it)
    pointer:    [2]f32,
}

ui_inventory_init :: proc "contextless" (st: ^Inv_Ui) { st^ = {held_from = -1, hover = -1} }

// Fills an Inv_Nav from the menu actions (ui_menu_nav_actions: confirm,
// back, arrows, pointer) plus an alt action for halves and the mouse buttons.
ui_inventory_nav :: proc(input: ^InputState, controls: ^Input_Action_Map, alt_action := "", view_scale: f32 = 1) -> (nav: Inv_Nav) {
    m := ui_menu_nav_actions(input, controls, UI_MENU_ACTIONS_DEFAULT, view_scale)
    nav.up, nav.down, nav.left, nav.right = m.up, m.down, m.left, m.right
    nav.pick, nav.back = m.confirm && !m.click, m.back
    nav.pointer, nav.pointer_moved = m.pointer, m.pointer_moved
    LEFT, RIGHT :: 1, 3 // SDL mouse button numbers
    nav.press = input.mouse_buttons[LEFT] && !input.mouse_buttons_prev[LEFT]
    released :: proc(input: ^InputState, b: int) -> bool { return !input.mouse_buttons[b] && input.mouse_buttons_prev[b] }
    nav.release = released(input, LEFT) || released(input, RIGHT) // a right-button drag (half) drops on its own release
    nav.press_alt = input.mouse_buttons[RIGHT] && !input.mouse_buttons_prev[RIGHT]
    if len(alt_action) > 0 && controls != nil { nav.half = input_action_pressed(controls, input, alt_action) }
    return
}

// The rect of a slot (bag slots in rows, equip slots in a column to the right).
inv_layout_slot_rect :: proc "contextless" (l: Inv_Layout, g: ^Inv_Grid, slot: int) -> Ui_Rect {
    bag := g.cols * g.rows
    if slot < bag {
        cx, cy := slot % g.cols, slot / g.cols
        return {l.x + f32(cx) * (l.cell + l.gap), l.y + f32(cy) * (l.cell + l.gap), l.cell, l.cell}
    }
    e := slot - bag
    ex := l.x + f32(g.cols) * (l.cell + l.gap) - l.gap + l.equip_gap
    return {ex, l.y + f32(e) * (l.cell + l.gap), l.cell, l.cell}
}

// The slot under a point, -1 none.
inv_layout_slot_at :: proc "contextless" (l: Inv_Layout, g: ^Inv_Grid, p: [2]f32) -> int {
    for i in 0 ..< len(g.slots) { if ui_rect_contains(inv_layout_slot_rect(l, g, i), p) { return i } }
    return -1
}

@(private = "file")
inv_cursor_move :: proc(st: ^Inv_Ui, g: ^Inv_Grid, dx, dy: int) {
    bag := g.cols * g.rows
    ne := len(g.slots) - bag
    c := st.cursor
    if c >= bag { // in the equip column
        e := c - bag
        if dy != 0 { e = (e + dy + ne) % ne; st.cursor = bag + e; return }
        if dx < 0 { r := min(e, g.rows - 1); st.cursor = r * g.cols + g.cols - 1 }
        return
    }
    cx, cy := c % g.cols, c / g.cols
    if dx > 0 && cx == g.cols - 1 && ne > 0 { st.cursor = bag + min(cy, ne - 1); return }
    cx = (cx + dx + g.cols) % g.cols
    cy = (cy + dy + g.rows) % g.rows
    st.cursor = cy * g.cols + cx
}

// One frame of input. Returns what happened (the game plays a sound, saves,
// syncs its Inventory).
ui_inventory_step :: proc(st: ^Inv_Ui, g: ^Inv_Grid, db: ^Item_Db, nav: Inv_Nav, l: Inv_Layout) -> (ev: Inv_Ui_Event) {
    ev.from, ev.to = -1, -1
    if len(g.slots) == 0 { return }
    st.cursor = clamp_int_inv(st.cursor, 0, len(g.slots) - 1)
    st.pointer = nav.pointer
    if nav.pointer_moved || nav.press || nav.press_alt || nav.release {
        st.hover = inv_layout_slot_at(l, g, nav.pointer)
        st.use_pointer = true
        if st.hover >= 0 && st.held_from < 0 { st.cursor = st.hover }
    }
    if nav.up || nav.down || nav.left || nav.right || nav.pick || nav.half {
        st.use_pointer = false
        if nav.left { inv_cursor_move(st, g, -1, 0) }
        if nav.right { inv_cursor_move(st, g, 1, 0) }
        if nav.up { inv_cursor_move(st, g, 0, -1) }
        if nav.down { inv_cursor_move(st, g, 0, 1) }
    }
    place :: proc(st: ^Inv_Ui, g: ^Inv_Grid, db: ^Item_Db, to, count: int) -> Inv_Ui_Event {
        from := st.held_from
        res, moved := inv_grid_move(g, db, from, to, count)
        st.held_from, st.held_count, st.held_mouse = -1, 0, false
        if res == .None { return {kind = from == to ? .Cancelled : .Refused, from = from, to = to} }
        return {kind = .Placed, move = res, from = from, to = to, count = moved}
    }
    pick :: proc(st: ^Inv_Ui, g: ^Inv_Grid, slot: int, half, mouse: bool) -> Inv_Ui_Event {
        if slot < 0 || g.slots[slot].item < 0 { return {from = -1, to = -1} }
        n := int(g.slots[slot].count)
        if half { n = max(n / 2, 1) }
        st.held_from, st.held_count, st.held_mouse = slot, n, mouse
        return {kind = .Picked, from = slot, to = -1, count = n}
    }
    if nav.back && st.held_from >= 0 {
        ev = {kind = .Cancelled, from = st.held_from, to = -1}
        st.held_from, st.held_count, st.held_mouse = -1, 0, false
        return
    }
    // mouse
    if st.held_from < 0 {
        if nav.press && st.hover >= 0 { return pick(st, g, st.hover, false, true) }
        if nav.press_alt && st.hover >= 0 { return pick(st, g, st.hover, true, true) }
    } else if st.held_mouse && nav.release {
        if st.hover < 0 {
            ev = {kind = .Cancelled, from = st.held_from, to = -1}
            st.held_from, st.held_count, st.held_mouse = -1, 0, false
            return
        }
        return place(st, g, db, st.hover, st.held_count)
    }
    // keys / pad
    if nav.pick {
        if st.held_from < 0 { return pick(st, g, st.cursor, false, false) }
        return place(st, g, db, st.cursor, st.held_count)
    }
    if nav.half {
        if st.held_from < 0 { return pick(st, g, st.cursor, true, false) }
        return place(st, g, db, st.cursor, 1)
    }
    return
}

@(private = "file")
clamp_int_inv :: proc "contextless" (v, lo, hi: int) -> int { return v < lo ? lo : (v > hi ? hi : v) }

Inv_Style :: struct {
    panel, slot, slot_border, equip_slot, cursor, held_dim, ink, dim, accent, tip_panel: Ui_Color,
}

INV_STYLE_DEFAULT :: Inv_Style{
    panel = {14, 16, 22, 225}, slot = {38, 42, 52, 235}, slot_border = {78, 84, 100, 255}, equip_slot = {46, 40, 30, 235},
    cursor = {240, 190, 80, 255}, held_dim = {255, 255, 255, 90}, ink = UI_HUD_INK, dim = {160, 164, 172, 220},
    accent = {240, 200, 120, 255}, tip_panel = {8, 10, 14, 240},
}

@(private = "file")
inv_draw_item :: proc(ui: ^Ui, db: ^Item_Db, r: Ui_Rect, s: Inv_Slot, count: int, scale: f32, alpha: u8 = 255) {
    if s.item < 0 || int(s.item) >= len(db.items) { return }
    d := db.items[s.item]
    inset := math.round(r.w * 0.14)
    ir := Ui_Rect{r.x + inset, r.y + inset, r.w - 2 * inset, r.h - 2 * inset}
    tint := d.color
    tint[3] = u8(int(tint[3]) * int(alpha) / 255)
    img := d.image != 0 ? d.image : ui_icon(d.icon)
    ui_image(ui, ir, img, tint)
    if count > 1 {
        txt := fmt.tprint(count)
        ts := ui_text_size(ui, txt, scale * 0.9)
        ui_text_scaled(ui, r.x + r.w - ts.x - 2 * scale, r.y + r.h - ts.y, txt, {255, 255, 255, alpha}, scale * 0.9, {0, 0, 0, u8(200 * int(alpha) / 255)})
    }
}

// Draws the panel: title, slots, equip labels, the held stack and the
// tooltip. Call between ui_hud_begin and ui_end.
ui_inventory_draw :: proc(ui: ^Ui, st: ^Inv_Ui, g: ^Inv_Grid, db: ^Item_Db, l: Inv_Layout, title := "Inventory", style := INV_STYLE_DEFAULT) {
    s := l.scale > 0 ? l.scale : 1
    bag := g.cols * g.rows
    ne := len(g.slots) - bag
    // panel around the grid, the equip column and its labels
    label_w: f32
    for n in g.equip_name { label_w = max(label_w, ui_text_size(ui, n, s).x) }
    right := inv_layout_slot_rect(l, g, bag - 1)
    if ne > 0 { er := inv_layout_slot_rect(l, g, bag); right = {er.x + er.w + 6 * s + label_w, right.y, 0, right.h} } else { right.x += right.w }
    bottom := l.y + f32(max(g.rows, ne)) * (l.cell + l.gap) - l.gap
    pad := math.round(10 * s)
    th := len(title) > 0 ? math.round(22 * s) : 0
    panel := Ui_Rect{l.x - pad, l.y - pad - th, right.x - l.x + 2 * pad, bottom - l.y + 2 * pad + th}
    ui_rect(ui, panel, style.panel)
    ui_rect(ui, {panel.x, panel.y, panel.w, max(1, math.round(s))}, style.slot_border)
    if len(title) > 0 { ui_text_scaled(ui, l.x, l.y - th - pad * 0.3, title, style.accent, s * 1.2, UI_HUD_SHADOW) }
    for i in 0 ..< len(g.slots) {
        r := inv_layout_slot_rect(l, g, i)
        b := max(1, math.round(s))
        ui_rect(ui, r, style.slot_border)
        ui_rect(ui, {r.x + b, r.y + b, r.w - 2 * b, r.h - 2 * b}, i >= bag ? style.equip_slot : style.slot)
        if i >= bag {
            e := i - bag
            ui_text_scaled(ui, r.x + r.w + 6 * s, r.y + (r.h - 12 * s) / 2, g.equip_name[e], style.dim, s, UI_HUD_SHADOW)
            if g.slots[i].item < 0 { ui_rect(ui, {r.x + r.w * 0.3, r.y + r.h * 0.48, r.w * 0.4, b}, style.slot_border) }
        }
        sl := g.slots[i]
        if i == st.held_from {
            rest := int(sl.count) - st.held_count
            if rest > 0 { inv_draw_item(ui, db, r, sl, rest, s) } else { inv_draw_item(ui, db, r, sl, int(sl.count), s, 80) }
        } else {
            inv_draw_item(ui, db, r, sl, int(sl.count), s)
        }
    }
    // the cursor (keys / pad) or the hovered slot (mouse)
    focus := st.use_pointer ? st.hover : st.cursor
    if focus >= 0 && focus < len(g.slots) {
        r := inv_layout_slot_rect(l, g, focus)
        t := max(2, math.round(2 * s))
        ui_rect(ui, {r.x - t, r.y - t, r.w + 2 * t, t}, style.cursor)
        ui_rect(ui, {r.x - t, r.y + r.h, r.w + 2 * t, t}, style.cursor)
        ui_rect(ui, {r.x - t, r.y, t, r.h}, style.cursor)
        ui_rect(ui, {r.x + r.w, r.y, t, r.h}, style.cursor)
    }
    // the held stack: at the pointer while dragging, else over the cursor
    if st.held_from >= 0 && st.held_from < len(g.slots) {
        at := Ui_Rect{}
        if st.held_mouse {
            at = {st.pointer.x - l.cell * 0.5, st.pointer.y - l.cell * 0.5, l.cell, l.cell}
        } else {
            r := inv_layout_slot_rect(l, g, st.cursor)
            at = {r.x + l.cell * 0.35, r.y - l.cell * 0.35, l.cell, l.cell}
        }
        ui_rect(ui, {at.x + 3 * s, at.y + 3 * s, at.w, at.h}, {0, 0, 0, 90}) // shadow
        inv_draw_item(ui, db, at, g.slots[st.held_from], st.held_count, s)
        return // no tooltip while holding
    }
    if focus >= 0 && focus < len(g.slots) && g.slots[focus].item >= 0 {
        ui_inventory_tooltip(ui, db, g.slots[focus], inv_layout_slot_rect(l, g, focus), s, style)
    }
}

// A tooltip box next to a slot rect: the name in the accent colour, the
// description wrapped, the stats line and the stack size.
ui_inventory_tooltip :: proc(ui: ^Ui, db: ^Item_Db, sl: Inv_Slot, near: Ui_Rect, scale: f32, style := INV_STYLE_DEFAULT) {
    if sl.item < 0 || int(sl.item) >= len(db.items) { return }
    d := db.items[sl.item]
    s := scale
    max_w := math.round(200 * s)
    px := 12 * s
    lines := text_wrap(d.description, px, max_w, ui.hud_font == .Text ? .Text : .Sans)
    w := ui_text_size(ui, d.name, s * 1.1).x
    for ln in lines { w = max(w, ui_text_size(ui, ln, s).x) }
    if len(d.stats) > 0 { w = max(w, ui_text_size(ui, d.stats, s).x) }
    stack := d.max_stack > 1 ? fmt.tprintf("%d / %d", sl.count, d.max_stack) : ""
    if len(stack) > 0 { w = max(w, ui_text_size(ui, stack, s * 0.9).x) }
    pad := math.round(6 * s)
    h := 14 * s * 1.1 + f32(len(lines)) * 13 * s + (len(d.stats) > 0 ? 14 * s : 0) + (len(stack) > 0 ? 13 * s : 0)
    box := Ui_Rect{near.x + near.w + math.round(6 * s), near.y, w + 2 * pad, h + 2 * pad}
    ui_rect(ui, box, style.tip_panel)
    ui_rect(ui, {box.x, box.y, max(2, math.round(2 * s)), box.h}, d.color)
    y := box.y + pad
    ui_text_scaled(ui, box.x + pad, y, d.name, style.accent, s * 1.1, UI_HUD_SHADOW)
    y += 14 * s * 1.1
    for ln in lines { ui_text_scaled(ui, box.x + pad, y, ln, style.ink, s, UI_HUD_SHADOW); y += 13 * s }
    if len(d.stats) > 0 { ui_text_scaled(ui, box.x + pad, y, d.stats, {150, 220, 150, 255}, s, UI_HUD_SHADOW); y += 14 * s }
    if len(stack) > 0 { ui_text_scaled(ui, box.x + pad, y, stack, style.dim, s * 0.9, UI_HUD_SHADOW) }
}
