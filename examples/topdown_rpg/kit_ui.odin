package topdown_rpg

// The kit on screen: the ability bar (cooldown sweeps, charges, cast bar),
// mana and stamina bars, buff icons, the bag (Tab) and the quest journal
// (L) as panels that pause the game, the quest tracker, damage numbers and
// the tweens: sprite squash / stretch and hit flashes, the hero's walk bob,
// the pause menu and panels sliding and fading in, a pulse on the menu's
// cursor row and on an ability slot when it is used or ready again.

import "core:fmt"
import "core:math"
import "core:os"
import SDL "vendor:sdl2"
import ve "voidengine:core"

Panel :: enum u8 { None, Inventory, Journal, Text } // Text: the --panel text shot (Unicode samples)

Floater :: struct {
    active:   bool,
    pos:      [2]f32, // world
    off:      [2]f32, // tweened: drifts up
    alpha:    f32,    // tweened: fades out
    amount:   f32,
    kind:     Hit_Kind,
    ids:      [2]ve.Tween_Id,
}

Actor_Fx :: struct {
    scale: [2]f32, // squash / stretch, 1 at rest (tweened)
    tint:  [4]f32, // hit flash, white at rest (tweened)
    ids:   [2]ve.Tween_Id,
}

Kit_Ui :: struct {
    panel:        Panel,
    inv:          ve.Inv_Ui,
    journal:      ve.Quest_Journal_Ui,
    tw:           ve.Tweens, // world: damage numbers, squash, bob (stepped with the game)
    tw_ui:        ve.Tweens, // menus and panels (stepped every frame, also while paused)
    floaters:     [24]Floater,
    next_floater: int,
    hero_fx:      Actor_Fx,
    slime_fx:     [16]Actor_Fx,
    bob:          f32,
    bob_id:       ve.Tween_Id,
    bobbing:      bool,
    menu_seen:    bool,
    menu_y, menu_a: f32,
    panel_y, panel_a: f32,
    pulse:        f32,
    slot_pop:     [3]f32,
    was_ready:    [3]bool,
    reload_t:     f32,
    reload_text:  string,
}

FX_REST :: Actor_Fx{scale = {1, 1}, tint = {255, 255, 255, 255}}

kit_ui_init :: proc(k: ^Kit_Ui) {
    ve.tweens_init(&k.tw, 96)
    ve.tweens_init(&k.tw_ui, 32)
    ve.ui_inventory_init(&k.inv)
    k.hero_fx = FX_REST
    for &f in k.slime_fx { f = FX_REST }
    k.menu_a, k.panel_a = 1, 1
    k.slot_pop = {1, 1, 1}
    k.was_ready = {true, true, true}
    id := ve.tween_f32(&k.tw_ui, &k.pulse, 0, 1, 0.7, .Sine_In_Out)
    ve.tween_repeat(&k.tw_ui, id, -1, yoyo = true)
}

kit_ui_destroy :: proc(k: ^Kit_Ui) {
    ve.tweens_destroy(&k.tw)
    ve.tweens_destroy(&k.tw_ui)
    delete(k.reload_text)
}

// ---------------------------------------------------------------------------
// Reacting to the sim
// ---------------------------------------------------------------------------

fx_hit :: proc(ts: ^ve.Tweens, f: ^Actor_Fx, squash: [2]f32, flash: [4]f32) {
    for id in f.ids { ve.tween_cancel(ts, id) }
    f.ids[0] = ve.tween_vec2(ts, &f.scale, squash, {1, 1}, 0.4, .Elastic_Out)
    f.ids[1] = ve.tween_vec4(ts, &f.tint, flash, {255, 255, 255, 255}, 0.3, .Quad_Out)
}

floater_push :: proc(k: ^Kit_Ui, h: Hit) {
    f := &k.floaters[k.next_floater]
    k.next_floater = (k.next_floater + 1) % len(k.floaters)
    for id in f.ids { ve.tween_cancel(&k.tw, id) }
    f^ = {active = true, pos = h.pos, amount = h.amount, kind = h.kind, alpha = 1}
    f.ids[0] = ve.tween_vec2(&k.tw, &f.off, {0, 0}, {0, -18}, 0.8, .Quad_Out)
    f.ids[1] = ve.tween_f32(&k.tw, &f.alpha, 1, 0, 0.35, .Quad_In, 0.45)
    ve.tween_on_done(&k.tw, f.ids[1], proc(user: rawptr, _: ve.Tween_Id) { (^Floater)(user).active = false }, f)
}

slot_pop :: proc(k: ^Kit_Ui, i: int, from: f32) {
    ve.tween_f32(&k.tw_ui, &k.slot_pop[i], from, 1, 0.35, .Back_Out)
}

kit_react :: proc(g: ^Game) {
    k := &g.kit
    s := &g.sim
    for h in s.hits[:s.nhits] {
        floater_push(k, h)
        fx := h.target < 0 ? &k.hero_fx : (h.target < len(k.slime_fx) ? &k.slime_fx[h.target] : nil)
        if fx == nil { continue }
        switch h.kind {
        case .Melee: fx_hit(&k.tw, fx, h.target < 0 ? [2]f32{0.8, 1.2} : [2]f32{1.4, 0.65}, {255, 110, 110, 255})
        case .Burn:  fx_hit(&k.tw, fx, {1.15, 0.85}, {255, 170, 70, 255})
        case .Heal:  fx_hit(&k.tw, fx, {0.92, 1.1}, {140, 255, 150, 255})
        }
    }
    ev := s.events
    if .Mend in ev { slot_pop(k, 0, 1.3); sound(g, "pickup_0", .Sfx, 0.5) }
    if .Battle_Cry in ev { slot_pop(k, 1, 1.3); sound(g, "drop_0", .Sfx, 0.6); ve.camera2d_add_trauma(&g.cam, 0.15) }
    if .Ember in ev { slot_pop(k, 2, 1.3); sound(g, "dash_0", .Sfx, 0.6) }
    if .Ability_Refused in ev { ve.ui_notice_push(&g.notices, ve.ability_fail_text(&abl, s.refused), 1.5); sound(g, "click_0", .Ui, 0.4) }
    if .Drink in ev { ve.ui_notice_push(&g.notices, "Healing draught", 1.5); sound(g, "pickup_0", .Sfx, 0.5) }
    if .Drink_Refused in ev {
        ve.ui_notice_push(&g.notices, ve.inv_grid_count(&s.bag, i32(Item.Draught)) == 0 ? "No draughts left" : "Not hurt", 1.5)
    }
    if .Gift in ev { ve.ui_notice_push(&g.notices, fmt.tprintf("Iron blade (%s: bag)", ve.input_action_key_text(&g.controls, "inventory")), 3) }
    for e in ve.quest_events(&s.quests) {
        q := &s.quests.quests[e.quest]
        #partial switch e.kind {
        case .Objective_Done:
            if q.state == .Active { ve.ui_notice_push(&g.notices, fmt.tprintf("Done: %s", q.objectives[e.objective].text), 2) }
        case .Completed:
            ve.ui_notice_push(&g.notices, fmt.tprintf("Quest complete: %s", q.title), 3)
        case .Started:
            if e.quest != 0 { ve.ui_notice_push(&g.notices, fmt.tprintf("New quest: %s", q.title), 3) }
        }
    }
    // an ability slot that is ready again pops
    for i in 0 ..< 3 {
        sl := s.hero_c.abilities[i]
        ready := sl.def >= 0 && sl.charges > 0
        if ready && !k.was_ready[i] { slot_pop(k, i, 1.2) }
        k.was_ready[i] = ready
    }
    // walk bob while moving
    moving := abs(s.hero.mover.vel.x) + abs(s.hero.mover.vel.y) > 20
    if moving && !k.bobbing {
        k.bob_id = ve.tween_f32(&k.tw, &k.bob, 0, -1.5, 0.16, .Sine_In_Out)
        ve.tween_repeat(&k.tw, k.bob_id, -1, yoyo = true)
        k.bobbing = true
    } else if !moving && k.bobbing {
        ve.tween_cancel(&k.tw, k.bob_id)
        k.bob, k.bobbing = 0, false
    }
}

// The menu and panels slide and fade in when they open.
kit_ui_open_anim :: proc(k: ^Kit_Ui, menu: bool) {
    if menu {
        ve.tween_f32(&k.tw_ui, &k.menu_y, -18, 0, 0.4, .Back_Out)
        ve.tween_f32(&k.tw_ui, &k.menu_a, 0, 1, 0.25, .Quad_Out)
    } else {
        ve.tween_f32(&k.tw_ui, &k.panel_y, 14, 0, 0.35, .Back_Out)
        ve.tween_f32(&k.tw_ui, &k.panel_a, 0, 1, 0.2, .Quad_Out)
    }
}

// ---------------------------------------------------------------------------
// Panels: the bag and the journal (the game waits while one is open)
// ---------------------------------------------------------------------------

INV_LAYOUT :: ve.Inv_Layout{x = 166, y = 84, cell = 26, gap = 3, equip_gap = 16, scale = 0.85}
JOURNAL_RECT :: ve.Ui_Rect{56, 34, 368, 200}

panel_open :: proc(g: ^Game, p: Panel) {
    k := &g.kit
    if k.panel == .Inventory && k.inv.held_from >= 0 { k.inv.held_from, k.inv.held_count, k.inv.held_mouse = -1, 0, false }
    k.panel = p
    if p != .None { kit_ui_open_anim(k, false); sound(g, "click_0", .Ui, 0.4) }
}

// One frame with a panel open, or the keys that open one. True: the game
// does not step this frame.
panel_update :: proc(g: ^Game) -> bool {
    k := &g.kit
    input := &g.e.input
    pressed :: proc(g: ^Game, a: string) -> bool { return ve.input_action_pressed(&g.controls, &g.e.input, a) }
    switch k.panel {
    case .None:
        if pressed(g, "inventory") { panel_open(g, .Inventory); return true }
        if pressed(g, "journal") { panel_open(g, .Journal); return true }
        return false
    case .Inventory:
        if pressed(g, "inventory") || pressed(g, "journal") && k.inv.held_from < 0 {
            panel_open(g, pressed(g, "journal") ? .Journal : .None)
            return true
        }
        nav := ve.ui_inventory_nav(input, &g.controls, "inv_half")
        if nav.back && k.inv.held_from < 0 { panel_open(g, .None); return true }
        ev := ve.ui_inventory_step(&k.inv, &g.sim.bag, &items, nav, INV_LAYOUT)
        #partial switch ev.kind {
        case .Picked, .Placed: sound(g, "click_0", .Ui, 0.5)
        case .Refused: ve.ui_notice_push(&g.notices, "That does not go there", 1.2)
        }
    case .Text:
        if ve.ui_menu_nav_actions(input, &g.controls, ve.UI_MENU_ACTIONS_DEFAULT, 1).back { panel_open(g, .None) }
    case .Journal:
        if pressed(g, "journal") || pressed(g, "inventory") {
            panel_open(g, pressed(g, "inventory") ? .Inventory : .None)
            return true
        }
        nav := ve.ui_menu_nav_actions(input, &g.controls, ve.UI_MENU_ACTIONS_DEFAULT, 1)
        if nav.back { panel_open(g, .None); return true }
        if ve.ui_quest_journal_step(&k.journal, &g.sim.quests, nav, input.wheel) { sound(g, "click_0", .Ui, 0.4) }
    }
    return true
}

panel_draw :: proc(g: ^Game, ui: ^ve.Ui) {
    k := &g.kit
    if k.panel == .None { return }
    first := len(ui.cmds)
    ve.ui_rect(ui, {0, 0, VIEW_W, VIEW_H}, {0, 0, 0, 110})
    key :: proc(g: ^Game, a: string) -> string { return ve.input_action_key_text(&g.controls, a) }
    hint: string
    hint_y: f32
    switch k.panel {
    case .None:
    case .Inventory:
        ve.ui_inventory_draw(ui, &k.inv, &g.sim.bag, &items, INV_LAYOUT, "Bag")
        hint_y = INV_LAYOUT.y + 3 * (INV_LAYOUT.cell + INV_LAYOUT.gap) + 14
        hint = fmt.tprintf("%s pick / place  ·  %s half  ·  mouse: drag (right: half)  ·  %s close", key(g, "menu_confirm"), key(g, "inv_half"), key(g, "menu_back"))
    case .Journal:
        ve.ui_quest_journal_draw(ui, &k.journal, &g.sim.quests, JOURNAL_RECT, 0.85)
        hint_y = JOURNAL_RECT.y + JOURNAL_RECT.h + 4
        hint = fmt.tprintf("%s %s quests  ·  %s track  ·  wheel scroll  ·  %s close", key(g, "menu_up"), key(g, "menu_down"), key(g, "menu_confirm"), key(g, "menu_back"))
    case .Text:
        text_samples_draw(ui, {40, 18, VIEW_W - 80, 208})
        hint_y = 230
        hint = fmt.tprintf("%s close", key(g, "menu_back"))
    }
    w := ve.ui_text_size(ui, hint, 0.75).x
    ve.ui_text_scaled(ui, (VIEW_W - w) / 2, hint_y, hint, {210, 206, 196, 230}, 0.75, ve.UI_HUD_SHADOW)
    ve.ui_cmds_fade(ui, first + 1, k.panel_a, {0, math.round(k.panel_y)}) // the shade stays put
    if first < len(ui.cmds) { ui.cmds[first].color[3] = u8(110 * clamp(k.panel_a, 0, 1)) }
}

// ---------------------------------------------------------------------------
// HUD: abilities, resources, buffs, the tracker, damage numbers
// ---------------------------------------------------------------------------

effect_icon :: proc(name: string) -> ve.Ui_Image {
    icon, ok := ve.ui_icon_from_name(name)
    return ve.ui_icon(ok ? icon : .Star)
}

UI_MANA :: ve.Ui_Bar_Style{fill = {70, 130, 235, 255}, ghost = {170, 200, 255, 200}, back = {14, 16, 26, 210}, border = {200, 205, 220, 160}, border_px = 1}
UI_STAMINA :: ve.Ui_Bar_Style{fill = {226, 184, 70, 255}, ghost = {250, 230, 160, 200}, back = {24, 20, 12, 210}, border = {200, 205, 220, 160}, border_px = 1}

kit_hud :: proc(g: ^Game, ui: ^ve.Ui) {
    k := &g.kit
    s := &g.sim
    c := &s.hero_c
    INK :: ve.Ui_Color{236, 232, 222, 255}
    SH :: ve.UI_HUD_SHADOW
    // buffs and debuffs on the hero, under the hearts
    bx := f32(8)
    for e in c.effects[:c.neffects] {
        d := &abl.effects[e.def]
        if d.duration == 0 { continue }
        ve.ui_rect(ui, {bx, 21, 14, 16}, {10, 10, 16, 190})
        ve.ui_image(ui, {bx + 1, 22, 12, 12}, effect_icon(d.icon), d.color)
        if e.duration > 0 { ve.ui_rect(ui, {bx + 1, 35, 12 * clamp(e.remaining / e.duration, 0, 1), 1}, d.color) }
        if e.stacks > 1 { ve.ui_text_scaled(ui, bx + 9, 28, fmt.tprint(e.stacks), INK, 0.6, SH) }
        bx += 16
    }
    // the ability bar
    SZ :: f32(24)
    GAP :: f32(4)
    x0 := math.round((VIEW_W - 3 * SZ - 2 * GAP) / 2)
    y0 := f32(VIEW_H - 32)
    for i in 0 ..< 3 {
        sl := c.abilities[i]
        if sl.def < 0 { continue }
        d := &abl.abilities[sl.def]
        afford := true
        for j in 0 ..< d.ncosts { if c.current[d.costs[j].stat] < d.costs[j].amount { afford = false } }
        p := k.slot_pop[i]
        cx := x0 + f32(i) * (SZ + GAP) + SZ / 2
        cy := y0 + SZ / 2
        r := ve.Ui_Rect{cx - SZ * p / 2, cy - SZ * p / 2, SZ * p, SZ * p}
        casting := c.casting.active && c.casting.slot == i
        ve.ui_rect(ui, {r.x - 1, r.y - 1, r.w + 2, r.h + 2}, casting ? ve.Ui_Color{255, 200, 90, 255} : ve.Ui_Color{150, 150, 170, 160})
        ve.ui_rect(ui, r, {16, 16, 24, 230})
        icon, _ := ve.ui_icon_from_name(d.icon)
        tint := afford ? ve.Ui_Color{255, 255, 255, 255} : ve.Ui_Color{110, 130, 190, 255}
        ve.ui_image(ui, {r.x + 3 * p, r.y + 3 * p, r.w - 6 * p, r.h - 6 * p}, ve.ui_icon(icon), tint)
        mx := max(d.charges, 1)
        if sl.charges == 0 && d.cooldown > 0 { // the sweep: dark from the top, shrinking as it recharges
            f := clamp(sl.cooldown / d.cooldown, 0, 1)
            ve.ui_rect(ui, {r.x, r.y, r.w, r.h * f}, {0, 0, 0, 170})
            t := secs(sl.cooldown)
            tw := ve.ui_text_size(ui, t, 0.8).x
            ve.ui_text_scaled(ui, cx - tw / 2, cy - 5, t, INK, 0.8, SH)
        } else if c.gcd > 0 && d.gcd && abl.global_cooldown > 0 {
            ve.ui_rect(ui, {r.x, r.y, r.w, r.h * clamp(c.gcd / abl.global_cooldown, 0, 1)}, {0, 0, 0, 110})
        }
        if mx > 1 {
            if sl.charges < mx && sl.charges > 0 && d.cooldown > 0 { // the next charge recharging
                ve.ui_rect(ui, {r.x, r.y + r.h - 2, r.w * (1 - clamp(sl.cooldown / d.cooldown, 0, 1)), 2}, {255, 200, 90, 220})
            }
            ve.ui_text_scaled(ui, r.x + r.w - 6, r.y + r.h - 10, fmt.tprint(sl.charges), {255, 220, 140, 255}, 0.7, SH)
        }
        ve.ui_text_scaled(ui, r.x + 2, r.y + 1, ve.input_action_key_text(&g.controls, fmt.tprintf("ability_%d", i + 1)), {220, 220, 230, 220}, 0.6, SH)
    }
    // the cast bar
    if c.casting.active && c.casting.total > 0 {
        w := 3 * SZ + 2 * GAP
        ve.ui_bar(ui, {x0, y0 - 9, w, 5}, 1 - c.casting.left / c.casting.total, 0, UI_STAMINA)
    }
    // mana and stamina to the left of the bar
    bw := f32(74)
    mana, stam := STAT.mana, STAT.stamina
    ve.ui_bar(ui, {x0 - bw - 8, y0 + 3, bw, 7}, ve.resource_fraction(&abl, c, mana), 0, UI_MANA)
    ve.ui_bar(ui, {x0 - bw - 8, y0 + 14, bw, 7}, ve.resource_fraction(&abl, c, stam), 0, UI_STAMINA)
    ve.ui_text_scaled(ui, x0 - bw - 8 - 18, y0 + 2, fmt.tprintf("%.0f", c.current[mana]), {170, 200, 255, 255}, 0.7, SH)
    ve.ui_text_scaled(ui, x0 - bw - 8 - 18, y0 + 13, fmt.tprintf("%.0f", c.current[stam]), {250, 220, 140, 255}, 0.7, SH)
    // draughts to the right
    nd := ve.inv_grid_count(&s.bag, i32(Item.Draught))
    rx := x0 + 3 * SZ + 2 * GAP + 10
    ve.ui_image(ui, {rx, y0 + 4, 14, 14}, ve.ui_icon(.Potion), nd > 0 ? ve.Ui_Color{235, 80, 90, 255} : ve.Ui_Color{90, 80, 90, 200})
    ve.ui_text_scaled(ui, rx + 16, y0 + 7, fmt.tprintf("%d  %s", nd, ve.input_action_key_text(&g.controls, "drink")), INK, 0.7, SH)
    // burning slimes: their debuff over their heads
    o := ve.camera2d_view_origin(&g.cam)
    o = {math.floor(o.x), math.floor(o.y)}
    for &a, i in s.slimes {
        if a.hp.dead { continue }
        sc := &s.slime_c[i]
        for e in sc.effects[:sc.neffects] {
            d := &abl.effects[e.def]
            if d.duration == 0 { continue }
            p := ve.topdown_centre(a.body) - o
            ve.ui_image(ui, {p.x - 4, a.body.y - o.y - 11, 8, 8}, effect_icon(d.icon), d.color)
            if e.stacks > 1 { ve.ui_text_scaled(ui, p.x + 4, a.body.y - o.y - 12, fmt.tprint(e.stacks), d.color, 0.55, SH) }
            break
        }
    }
    // damage and healing numbers
    for &f in k.floaters {
        if !f.active { continue }
        col: ve.Ui_Color
        switch f.kind {
        case .Melee: col = {255, 244, 226, 255}
        case .Burn:  col = {255, 150, 60, 255}
        case .Heal:  col = {130, 240, 140, 255}
        }
        a := clamp(f.alpha, 0, 1)
        col[3] = u8(255 * a)
        t := f.amount == math.floor(f.amount) ? fmt.tprintf("%+.0f", f.amount) : fmt.tprintf("%+.1f", f.amount)
        p := f.pos + f.off - o
        w := ve.ui_text_size(ui, t, 0.75).x
        ve.ui_text_scaled(ui, math.round(p.x - w / 2), math.round(p.y), t, col, 0.75, {0, 0, 0, u8(170 * a)})
    }
    if len(k.reload_text) > 0 && k.reload_t > 0 { ve.ui_text_scaled(ui, 8, VIEW_H - 12, k.reload_text, {200, 220, 255, 220}, 0.6, SH) }
}

// The live quest text: the talk objective names the current Talk key.
quest_texts :: proc(g: ^Game) {
    if q := ve.quest_find(&g.sim.quests, "cellar"); q >= 0 {
        if o := ve.quest_objective_find(&g.sim.quests, q, "talk"); o >= 0 { g.sim.quests.quests[q].objectives[o].text = warden_hint(&g.controls) }
    }
}

// ---------------------------------------------------------------------------
// Sprites with squash / stretch and a flash (tweened Actor_Fx)
// ---------------------------------------------------------------------------

// Draws a sprite whose unscaled top-left is (x, y), scaled about its
// bottom centre (the feet stay put) and tinted.
sprite_fx :: proc(ren: ^SDL.Renderer, tex: ^SDL.Texture, x, y: f32, fx: Actor_Fx, flip := false, alpha: u8 = 255) {
    if tex == nil { return }
    w, h: i32
    SDL.QueryTexture(tex, nil, nil, &w, &h)
    sx, sy := fx.scale.x, fx.scale.y
    fw, fh := f32(w) * sx, f32(h) * sy
    dst := SDL.FRect{x + (f32(w) - fw) / 2, y + (f32(h) - fh), fw, fh}
    t := fx.tint
    SDL.SetTextureColorMod(tex, u8(clamp(t[0], 0, 255)), u8(clamp(t[1], 0, 255)), u8(clamp(t[2], 0, 255)))
    SDL.SetTextureAlphaMod(tex, alpha)
    SDL.RenderCopyExF(ren, tex, nil, &dst, 0, nil, flip ? .HORIZONTAL : .NONE)
}

// ---------------------------------------------------------------------------
// Hot reload of the ability numbers (window runs, from the sources folder)
// ---------------------------------------------------------------------------

abilities_watch :: proc(g: ^Game, dt: f32) {
    k := &g.kit
    k.reload_t = max(k.reload_t - dt, 0)
    @(static) since: f32
    @(static) last: u64
    since += dt
    if since < 1 { return }
    since = 0
    data, err := os.read_entire_file(ABILITIES_FILE, context.temp_allocator)
    if err != nil { return }
    h := ve.ser_hash(data)
    if last == 0 { last = ve.ser_hash(transmute([]u8)string(ABILITIES_JSON)) }
    if h == last { return }
    last = h
    res, errs := ve.ability_db_reload(&abl, string(data))
    delete(k.reload_text)
    switch res {
    case .Unchanged: k.reload_text = ""
    case .Reloaded: k.reload_text = fmt.aprint("abilities.json reloaded"); kit_stats()
    case .Restart: k.reload_text = fmt.aprint("abilities.json: names or order changed, restart to apply")
    case .Invalid: k.reload_text = fmt.aprintf("abilities.json: %s", len(errs) > 0 ? errs[0] : "invalid")
    }
    k.reload_t = 4
}

// ---------------------------------------------------------------------------
// Unicode samples (text.odin: UTF-8, the bundled font, kerning, marks)
// ---------------------------------------------------------------------------

TEXT_SAMPLES := [?][2]string{
    {"English", "The quick brown fox jumps over the lazy dog"},
    {"Русский", "Съешь же ещё этих мягких французских булок"},
    {"Ελληνικά", "Ξεσκεπάζω την ψυχοφθόρα βδελυγμία"},
    {"Čeština", "Příliš žluťoučký kůň úpěl ďábelské ódy"},
    {"Polski", "Zażółć gęślą jaźń · Łódź"},
    {"Deutsch", "Größe, Übermaß, Straße"},
    {"Français", "Œuvre, garçon, à côté, naïve"},
    {"Kerning", "AVATAR · WAVE · To · Ty · LT"},
    {"Marks", "e + U+0301, a + U+0308, n + U+0303, c + U+030C: e\u0301 a\u0308 n\u0303 c\u030C"},
    {"Bad UTF-8", "the bytes FF and C3 alone: a\xff b\xc3 c"},
}

text_samples_draw :: proc(ui: ^ve.Ui, r: ve.Ui_Rect) {
    old := ui.hud_font
    ui.hud_font = .Text
    defer ui.hud_font = old
    ve.ui_rect(ui, r, {12, 14, 22, 236})
    ve.ui_rect(ui, {r.x, r.y, r.w, 1}, {200, 170, 110, 255})
    ve.ui_text_scaled(ui, r.x + 10, r.y + 6, "Text: UTF-8, the bundled Noto Sans subset, kerning, marks", {240, 200, 120, 255}, 0.9, ve.UI_HUD_SHADOW)
    y := r.y + 24
    for smp in TEXT_SAMPLES {
        ve.ui_text_scaled(ui, r.x + 10, y, smp[0], {170, 176, 190, 255}, 0.8, ve.UI_HUD_SHADOW)
        ve.ui_text_scaled(ui, r.x + 84, y, smp[1], {236, 232, 222, 255}, 0.85, ve.UI_HUD_SHADOW)
        y += 16
    }
}

// What a shot shows of the kit: the menu's opening animation at a moment,
// an open panel (the bag with a stack being dragged, the journal, the
// Unicode samples).
shot_kit :: proc(g: ^Game, menu: int, opts: Shot_Opts) {
    k := &g.kit
    if menu >= 0 { kit_ui_open_anim(k, true) }
    switch opts.panel {
    case "inventory":
        panel_open(g, .Inventory)
        bag := &g.sim.bag
        from := -1
        for sl, i in bag.slots[:WEAPON_SLOT] { if sl.item == i32(Item.Charm) { from = i } }
        if from >= 0 {
            centre :: proc(r: ve.Ui_Rect) -> [2]f32 { return {r.x + r.w / 2, r.y + r.h / 2} }
            a := centre(ve.inv_layout_slot_rect(INV_LAYOUT, bag, from))
            b := centre(ve.inv_layout_slot_rect(INV_LAYOUT, bag, CHARM_SLOT)) + {-9, 6}
            ve.ui_inventory_step(&k.inv, bag, &items, {pointer = a, pointer_moved = true, press = true}, INV_LAYOUT)
            ve.ui_inventory_step(&k.inv, bag, &items, {pointer = b, pointer_moved = true}, INV_LAYOUT)
        }
    case "journal":
        panel_open(g, .Journal)
    case "text":
        panel_open(g, .Text)
    }
    t := opts.tween_at < 0 ? f32(5) : opts.tween_at
    for t > 1e-4 { ve.tweens_step(&k.tw_ui, min(t, STEP)); t -= STEP }
}

// --at hit: a few frames after a slime that survives is hit (squash,
// flash and a number in the air: the tween shot).
hit_moment :: proc(g: ^Game) -> bool {
    @(static) wait := -1
    if wait > 0 { wait -= 1; return wait == 0 }
    for h in g.sim.hits[:g.sim.nhits] {
        if h.target >= 0 && !g.sim.slimes[h.target].hp.dead { wait = 4 }
    }
    return false
}
