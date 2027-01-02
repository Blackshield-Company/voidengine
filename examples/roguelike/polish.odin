package roguelike

// Drawing: the floor as tiles (lit, remembered, unseen), actors and items as
// Unicode glyphs (engine text.odin through ui_text_scaled), a top bar, a side
// panel with the hero, the floor and the run, and the message log. 2D polish
// (engine post2d, light2d, particles): the hero's torch lights the map
// (warm, flickering, walls cast shadows), hits throw sparks and kills a
// burst, and the frame gets the look's bloom and colour grade. Shots and the
// window draw the same frame.

import "core:fmt"
import "core:math"
import SDL "vendor:sdl2"
import ve "voidengine:core"

SW, SH :: 1280, 720
CELL :: 16
MAP_X, MAP_Y :: 0, 40
PANEL_X :: W * CELL + 8

POLISH_LOOK :: "neutral_day"

INK :: ve.Ui_Color{236, 230, 216, 255}
DIM :: ve.Ui_Color{150, 144, 136, 255}
GOLD :: ve.Ui_Color{255, 210, 90, 255}
SHADOW :: ve.Ui_Color{0, 0, 0, 200}

View :: struct {
    ready:    bool,
    post:     ve.Post2D,
    lights:   ve.Light2D_Map,
    sparks:   ve.ParticleEmitter,
    blood:    ve.ParticleEmitter,
    ui:       ve.Ui,
    notices:  ve.Ui_Notices,
    prev_hp:  [dynamic]int,
    prev_alive: [dynamic]bool,
    prev_depth: int,
    time:     f32,
    light_on: bool,
}

view_init :: proc(v: ^View, seed: u64) {
    v.post.settings, _ = ve.post2d_from_look_name(POLISH_LOOK)
    v.post.settings.bloom_threshold = max(v.post.settings.bloom_threshold, 0.72) // keep the panel text crisp
    v.sparks = ve.particle_preset_sparks(256, 0.8)
    v.blood = ve.particle_preset_sparks(256, 0.7)
    v.blood.color_start = {190, 30, 28, 255}
    v.blood.color_end = {90, 10, 10, 0}
    v.blood.lifetime_max = 0.45
    ve.particle_emitter_seed(&v.sparks, seed)
    ve.particle_emitter_seed(&v.blood, seed + 3)
    ve.ui_init(&v.ui)
    v.light_on = true
    v.ready = true
}

view_destroy :: proc(v: ^View) {
    ve.post2d_destroy(&v.post)
    ve.light2d_destroy(&v.lights)
    ve.particle_emitter_destroy(&v.sparks)
    ve.particle_emitter_destroy(&v.blood)
    ve.ui_destroy(&v.ui)
    delete(v.prev_hp)
    delete(v.prev_alive)
}

cell_center :: proc(p: [2]int) -> [2]f32 { return {f32(MAP_X) + (f32(p.x) + 0.5) * CELL, f32(MAP_Y) + (f32(p.y) + 0.5) * CELL} }

// Hits, kills and new floors since the last frame.
view_react :: proc(v: ^View, g: ^Game) {
    if g.depth != v.prev_depth {
        v.prev_depth = g.depth
        ve.ui_notice_push(&v.notices, fmt.tprintf("Floor %d · %s", g.depth, FLOOR_NAMES[g.depth - 1]), 2.5)
        clear(&v.prev_hp)
        clear(&v.prev_alive)
    }
    if len(v.prev_hp) != len(g.actors) {
        resize(&v.prev_hp, len(g.actors))
        resize(&v.prev_alive, len(g.actors))
        for a, i in g.actors { v.prev_hp[i], v.prev_alive[i] = a.hp, a.alive }
        return
    }
    for a, i in g.actors {
        c := cell_center(a.pos)
        vis := seen(g, a.pos)
        if a.hp < v.prev_hp[i] && vis { ve.particle_burst(&v.sparks, c, 10) }
        if v.prev_alive[i] && !a.alive && vis { ve.particle_burst(&v.blood, c, 26) }
        v.prev_hp[i], v.prev_alive[i] = a.hp, a.alive
    }
}

view_tick :: proc(v: ^View, g: ^Game, dt: f32) {
    v.time += dt
    view_react(v, g)
    ve.particle_emitter_step(&v.sparks, dt)
    ve.particle_emitter_step(&v.blood, dt)
    ve.ui_notices_tick(&v.notices, dt)
}

@(private = "file")
fill :: proc(ren: ^SDL.Renderer, x, y, w, h: i32, c: [3]u8, a: u8 = 255) {
    SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], a)
    r := SDL.Rect{x, y, w, h}
    SDL.RenderFillRect(ren, &r)
}

draw_map :: proc(g: ^Game, ren: ^SDL.Renderer) {
    SDL.SetRenderDrawColor(ren, 8, 8, 11, 255)
    SDL.RenderClear(ren)
    tint := FLOOR_TINT[g.depth - 1]
    for y in 0 ..< H {
        for x in 0 ..< W {
            st := ve.fog_at(&g.fog, x, y)
            if st == .Unexplored { continue }
            wall := ve.dungeon_is_wall(&g.d, x, y)
            c := wall ? tint[0] : tint[1]
            if st == .Explored { c = {c[0] / 3 + 6, c[1] / 3 + 6, c[2] / 3 + 8} }
            px, py := i32(MAP_X + x * CELL), i32(MAP_Y + y * CELL)
            if wall {
                fill(ren, px, py, CELL, CELL, c)
                // a lighter top edge where the wall faces floor below
                if !ve.dungeon_is_wall(&g.d, x, y + 1) { fill(ren, px, py + CELL - 3, CELL, 3, {min(c[0] + 30, 255), min(c[1] + 30, 255), min(c[2] + 30, 255)}) }
            } else {
                fill(ren, px + 1, py + 1, CELL - 2, CELL - 2, c)
            }
        }
    }
}

draw_glyphs :: proc(g: ^Game, ui: ^ve.Ui) {
    glyph :: proc(ui: ^ve.Ui, p: [2]int, s: string, c: [3]u8, alpha: u8 = 255) {
        sz := ve.ui_text_size(ui, s, 1.2)
        ve.ui_text_scaled(ui, f32(MAP_X + p.x * CELL) + (CELL - sz.x) / 2, f32(MAP_Y + p.y * CELL) + 0.5, s, {c[0], c[1], c[2], alpha}, 1.2, SHADOW)
    }
    if g.depth < FLOORS && ve.fog_at(&g.fog, g.stairs.x, g.stairs.y) != .Unexplored {
        glyph(ui, g.stairs, ">", {255, 240, 160}, seen(g, g.stairs) ? 255 : 150)
    }
    for it in g.items {
        if it.taken || ve.fog_at(&g.fog, it.pos.x, it.pos.y) == .Unexplored { continue }
        glyph(ui, it.pos, ITEM_GLYPH[it.kind], ITEM_COLORS[it.kind], seen(g, it.pos) ? 255 : 140)
    }
    for a in g.actors {
        if !a.alive || !seen(g, a.pos) { continue }
        glyph(ui, a.pos, STATS[a.kind].glyph, STATS[a.kind].color)
        if a.kind != .Hero && a.hp < a.max_hp { // a small health tick under hurt monsters
            w := f32(CELL - 4) * f32(max(a.hp, 0)) / f32(a.max_hp)
            ve.ui_rect(ui, {f32(MAP_X + a.pos.x * CELL + 2), f32(MAP_Y + a.pos.y * CELL + CELL - 2), w, 2}, {230, 60, 60, 255})
        }
    }
}

draw_panel :: proc(g: ^Game, ui: ^ve.Ui, p: ^Session) {
    // top bar
    ve.ui_rect(ui, {0, 0, SW, 36}, {14, 12, 18, 255})
    ve.ui_text_scaled(ui, 12, 8, fmt.tprintf("%s · Floor %d/%d · %s", TITLE, g.depth, FLOORS, FLOOR_NAMES[g.depth - 1]), INK, 1.6, SHADOW)
    tt := fmt.tprintf("Run %d · turn %d", max(p.run_index, 1), g.turns)
    ts := ve.ui_text_size(ui, tt, 1.3)
    ve.ui_text_scaled(ui, SW - ts.x - 12, 11, tt, DIM, 1.3)
    // side panel
    x := f32(PANEL_X)
    ve.ui_rect(ui, {x - 8, 36, SW - x + 8, SH - 36}, {16, 14, 20, 255})
    y := f32(48)
    line :: proc(ui: ^ve.Ui, x: f32, y: ^f32, s: string, c: ve.Ui_Color, scale: f32 = 1.3) {
        ve.ui_text_scaled(ui, x, y^, s, c, scale)
        y^ += 12 * scale + 6
    }
    h := g.actors[0]
    line(ui, x, &y, "Hero", GOLD, 1.5)
    line(ui, x, &y, fmt.tprintf("HP %d / %d", max(h.hp, 0), h.max_hp), INK)
    ve.ui_rect(ui, {x, y - 2, 236, 10}, {40, 20, 24, 255})
    ve.ui_rect(ui, {x, y - 2, 236 * f32(max(h.hp, 0)) / f32(h.max_hp), 10}, {200, 50, 50, 255})
    y += 16
    line(ui, x, &y, fmt.tprintf("Attack %d", h.atk), INK)
    line(ui, x, &y, fmt.tprintf("Potions %d   Gold %d", g.potions, g.gold), INK)
    line(ui, x, &y, fmt.tprintf("Kills %d", g.kills), INK)
    y += 6
    line(ui, x, &y, "Floor", GOLD, 1.5)
    line(ui, x, &y, fmt.tprintf("Explored %d%%", explored_pct(g)), INK)
    alive := 0
    for a, i in g.actors { if i > 0 && a.alive { alive += 1 } }
    line(ui, x, &y, fmt.tprintf("Foes left %d", alive), INK)
    line(ui, x, &y, g.depth < FLOORS ? "Find the stairs  >" : "Take the Amulet  \"", DIM, 1.15)
    y += 6
    line(ui, x, &y, "Unlocks", GOLD, 1.5)
    any := false
    for u in Meta_Unlock {
        if u not_in g.meta_bonus { continue }
        line(ui, x, &y, UNLOCK_NAMES[u], {150, 220, 150, 255}, 1.0)
        any = true
    }
    if !any { line(ui, x, &y, "none yet", DIM, 1.0) }
    y += 6
    line(ui, x, &y, "Log", GOLD, 1.5)
    n := len(g.log)
    for l, i in g.log[max(n - 9, 0):] {
        k := max(n - 9, 0) + i
        line(ui, x, &y, l, k == n - 1 ? INK : DIM, 1.0)
    }
    // bottom hint
    key :: proc(p: ^Session, a: string) -> string { return ve.input_action_key_text(&p.controls, a) }
    hint := fmt.tprintf("%s %s %s %s move / attack · %s wait · %s drink · %s stairs · %s pause",
        key(p, "left"), key(p, "right"), key(p, "up"), key(p, "down"), key(p, "wait"), key(p, "quaff"), key(p, "descend"), key(p, "pause"))
    ve.ui_rect(ui, {0, f32(MAP_Y + H * CELL), f32(W * CELL), SH - f32(MAP_Y + H * CELL)}, {14, 12, 18, 255})
    ve.ui_text_scaled(ui, 12, f32(MAP_Y + H * CELL) + 12, hint, DIM, 1.1)
}

// The whole frame (window and shots).
draw_frame :: proc(v: ^View, p: ^Session, ren: ^SDL.Renderer) {
    g := p.g
    if !v.ready { view_init(v, p.seed) }
    ve.post2d_begin(&v.post, ren, SW, SH)
    draw_map(g, ren)
    if v.light_on {
        h := g.actors[0]
        flicker := 1 + 0.05 * math.sin(v.time * 11) + 0.03 * math.sin(v.time * 23 + 1.3)
        ve.light2d_begin(&v.lights, {150, 144, 158}) // remembered tiles stay readable
        ve.light2d_add(&v.lights, {pos = {(f32(h.pos.x) + 0.5) * CELL, (f32(h.pos.y) + 0.5) * CELL}, radius = f32(SIGHT + 4) * CELL * flicker,
            color = {255, 200, 140}, intensity = 1.6, glow = 0.12, glow_radius = 2.5 * CELL})
        ve.light2d_set_occluders(&v.lights, g.d.wall, W, H, CELL)
        ve.light2d_apply(&v.lights, ren, SW, SH, {-MAP_X, -MAP_Y}) // the panel and bars are drawn over it
    }
    ve.particle_emitter_draw(&v.sparks, ren)
    ve.particle_emitter_draw(&v.blood, ren)
    ve.post2d_end(&v.post, ren)
    ui := &v.ui
    ve.ui_hud_begin(ui)
    draw_glyphs(g, ui)
    draw_panel(g, ui, p)
    ve.ui_notices_draw(ui, &v.notices, .Top, {f32(W * CELL), SH}, 60, 2.2)
    ve.game_result_draw(&p.result, ui, {SW, SH}, 2)
    ve.game_menu_draw(&p.menu, ui, {SW, SH}, 2)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}
