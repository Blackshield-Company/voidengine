package fourx

// Window, drawing and HUD on the SDL 2D renderer. The map is drawn hex by hex
// (engine grid_hex.odin corners, sdl_fill_convex from tilemap_iso.odin) in the
// player's fog of war: unexplored hexes are dark, explored ones out of sight
// are dimmed and show only cities, visible ones show everything. Shots draw
// the same frame onto a software renderer over an SDL surface: no window.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

SW, SH :: 1280, 720
HEX_SIZE :: 17
PANEL_X :: 1000

INK :: ve.Ui_Color{236, 232, 220, 255}
DIM :: ve.Ui_Color{150, 146, 138, 255}
GOLD :: ve.Ui_Color{255, 210, 90, 255}
SHADOW :: ve.Ui_Color{0, 0, 0, 200}

map_layout :: proc() -> ve.Hex_Layout {
    return ve.Hex_Layout{grid = HEX_KIND, size = {HEX_SIZE, HEX_SIZE}, origin = {22 + HEX_SIZE * math.SQRT_THREE / 2, 64 + HEX_SIZE}}
}

Game :: struct {
    e:       ^ve.Engine,
    p:       Session,
    ui:      ve.Ui,
    time:    f32,
    notices: ve.Ui_Notices,
    post:    ve.Post2D,
    last_turn: int,
}

run_window :: proc(seed: u64) {
    g := new(Game)
    config := ve.EngineConfig{title = TITLE, width = SW, height = SH, target_fps = 60, app_id = "fourx"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    g.p.seed = seed
    e.user_data = g
    e.game_api = ve.GameAPI{
        init = proc(e: ^ve.Engine) {
            g := cast(^Game)e.user_data
            SDL.RenderSetLogicalSize(e.renderer, SW, SH)
            sound_init(e)
            game_setup(g, g.p.seed, true, &sfx.mixer, e.window)
            ve.game_settings_apply_audio(g.p.menu.settings, &sfx.mixer)
        },
        update = proc(e: ^ve.Engine, dt: f64) {
            g := cast(^Game)e.user_data
            fr := session_update(&g.p, &e.input, e.window)
            if g.p.quit { e.running = false }
            sound_step(&g.p.w, fr, f32(dt))
            tick(g, f32(dt))
            free_all(context.temp_allocator)
        },
        render = proc(e: ^ve.Engine, ren: ^SDL.Renderer) { draw(cast(^Game)e.user_data, ren) },
        shutdown = proc(e: ^ve.Engine) { game_teardown(cast(^Game)e.user_data) },
    }
    ve.engine_run(e)
}

game_setup :: proc(g: ^Game, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    session_init(&g.p, seed, load_settings, mixer, window)
    ve.ui_init(&g.ui)
    g.post.settings, _ = ve.post2d_from_look_name("neutral_day")
    g.post.settings.bloom_threshold = max(g.post.settings.bloom_threshold, 0.8)
    g.last_turn = g.p.w.turn
}

game_teardown :: proc(g: ^Game) {
    ve.post2d_destroy(&g.post)
    ve.ui_destroy(&g.ui)
    session_destroy(&g.p)
}

tick :: proc(g: ^Game, dt: f32) {
    g.time += dt
    w := &g.p.w
    if w.turn != g.last_turn {
        g.last_turn = w.turn
        ve.ui_notice_push(&g.notices, fmt.tprintf("Turn %d", w.turn), 1.2)
    }
    ve.ui_notices_tick(&g.notices, dt)
}

@(private = "file")
mul :: proc(c: [3]u8, k: f32) -> [4]u8 { return {u8(min(f32(c[0]) * k, 255)), u8(min(f32(c[1]) * k, 255)), u8(min(f32(c[2]) * k, 255)), 255} }

@(private = "file")
outline :: proc(ren: ^SDL.Renderer, pts: [6][2]f32, col: [4]u8) {
    SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], col[3])
    for i in 0 ..< 6 {
        a, b := pts[i], pts[(i + 1) % 6]
        SDL.RenderDrawLineF(ren, a.x, a.y, b.x, b.y)
    }
}

@(private = "file")
disc :: proc(ren: ^SDL.Renderer, c: [2]f32, r: f32, col: [4]u8) {
    SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], col[3])
    for dy := -r; dy <= r; dy += 1 {
        hw := math.sqrt(max(r * r - dy * dy, 0))
        rr := SDL.FRect{c.x - hw, c.y + dy, 2 * hw, 1}
        SDL.RenderFillRectF(ren, &rr)
    }
}

draw_map :: proc(g: ^Game, ren: ^SDL.Renderer) {
    w := &g.p.w
    l := map_layout()
    SDL.SetRenderDrawColor(ren, 10, 14, 22, 255)
    SDL.RenderClear(ren)
    explored, visible := w.explored[PLAYER], w.visible[PLAYER]
    // terrain
    for i in 0 ..< MAP_W * MAP_H {
        h := ve.hex_grid_hex(&w.grid, i)
        pts := ve.hex_corners(l, h)
        if !explored[i] {
            sl := pts
            ve.sdl_fill_convex(ren, sl[:], {16, 20, 30, 255})
            continue
        }
        t := w.tiles[i]
        base := ve.BIOME_COLORS[t.biome]
        k := f32(0.85) + w.height[i] * 0.35
        if !visible[i] { k *= 0.5 }
        sl := pts
        ve.sdl_fill_convex(ren, sl[:], mul(base, k))
        // ownership: a tint ring inside the hex
        if t.owner >= 0 && visible[i] {
            fc := FACTION_COLORS[t.owner]
            inner: [6][2]f32
            c := ve.hex_to_pixel(l, h)
            for p, j in pts { inner[j] = c + (p - c) * 0.86 }
            outline(ren, inner, {fc[0], fc[1], fc[2], 150})
        }
        // resources: a small mark
        if t.resource != .None {
            c := ve.hex_to_pixel(l, h)
            col: [4]u8 = t.resource == .Grain ? {250, 230, 120, 255} : (t.resource == .Ore ? {170, 170, 190, 255} : {120, 255, 220, 255})
            if !visible[i] { col = {col[0] / 2, col[1] / 2, col[2] / 2, 255} }
            d := [4][2]f32{c + {0, -4} + {7, 5}, c + {4, 0} + {7, 5}, c + {0, 4} + {7, 5}, c + {-4, 0} + {7, 5}}
            ve.sdl_fill_convex(ren, d[:], col)
        }
        // mountains: a peak
        if t.biome == .Mountain {
            c := ve.hex_to_pixel(l, h)
            tri := [3][2]f32{c + {0, -9}, c + {9, 6}, c + {-9, 6}}
            ve.sdl_fill_convex(ren, tri[:], mul({200, 196, 190}, visible[i] ? 1 : 0.5))
        }
    }
    // grid lines
    for i in 0 ..< MAP_W * MAP_H {
        if !explored[i] { continue }
        outline(ren, ve.hex_corners(l, ve.hex_grid_hex(&w.grid, i)), {0, 0, 0, 60})
    }
    // the selected unit's reach and its path to the cursor
    if w.selected >= 0 && w.selected < len(w.units) && w.units[w.selected].alive {
        u := w.units[w.selected]
        grid := unit_grid(w, w.selected, w.cursor)
        reach := ve.hex_reach(&grid, u.pos, u.moves, context.temp_allocator)
        for d, i in reach {
            if d <= 0 { continue }
            pts := ve.hex_corners(l, ve.hex_grid_hex(&w.grid, i))
            c := ve.hex_to_pixel(l, ve.hex_grid_hex(&w.grid, i))
            for &p in pts { p = c + (p - c) * 0.7 }
            outline(ren, pts, {255, 255, 255, 170})
        }
        if path, _, ok := ve.hex_path(&grid, u.pos, w.cursor, 4000, context.temp_allocator); ok {
            for k in 1 ..< len(path) {
                a, b := ve.hex_to_pixel(l, path[k - 1]), ve.hex_to_pixel(l, path[k])
                SDL.SetRenderDrawColor(ren, 255, 240, 160, 230)
                SDL.RenderDrawLineF(ren, a.x, a.y, b.x, b.y)
                SDL.RenderDrawLineF(ren, a.x, a.y + 1, b.x, b.y + 1)
            }
        }
    }
    // cities
    for c, ci in w.cities {
        i := hex_index(w, c.pos)
        if !explored[i] { continue }
        p := ve.hex_to_pixel(l, c.pos)
        fc := FACTION_COLORS[c.faction]
        k: f32 = visible[i] ? 1 : 0.55
        sq := [4][2]f32{p + {-10, -9}, p + {10, -9}, p + {10, 9}, p + {-10, 9}}
        ve.sdl_fill_convex(ren, sq[:], {20, 20, 26, 255})
        sq2 := [4][2]f32{p + {-8, -7}, p + {8, -7}, p + {8, 7}, p + {-8, 7}}
        ve.sdl_fill_convex(ren, sq2[:], mul(fc, k))
        if c.capital_of >= 0 {
            crown := [3][2]f32{p + {-5, -9}, p + {5, -9}, p + {0, -15}}
            ve.sdl_fill_convex(ren, crown[:], {255, 230, 120, 255})
        }
        // hp bar when hurt
        if c.hp < CITY_HP && visible[i] {
            bg := [4][2]f32{p + {-10, 11}, p + {10, 11}, p + {10, 13}, p + {-10, 13}}
            ve.sdl_fill_convex(ren, bg[:], {40, 0, 0, 255})
            fw := 20 * f32(max(c.hp, 0)) / CITY_HP
            fg := [4][2]f32{p + {-10, 11}, p + {-10 + fw, 11}, p + {-10 + fw, 13}, p + {-10, 13}}
            ve.sdl_fill_convex(ren, fg[:], {230, 60, 60, 255})
        }
        _ = ci
    }
    // units (only those in sight)
    for u, ui in w.units {
        if !u.alive || !visible[hex_index(w, u.pos)] { continue }
        p := ve.hex_to_pixel(l, u.pos)
        if city_at(w, u.pos) >= 0 { p += {9, 7} }
        fc := FACTION_COLORS[u.faction]
        disc(ren, p, 8, {10, 10, 14, 255})
        disc(ren, p, 6.5, mul(fc, u.moves > 0 || u.faction != PLAYER ? 1 : 0.6))
        if ui == w.selected { disc(ren, p + {0, -11}, 2, {255, 255, 255, 255}) }
        s := UNIT_STATS[u.kind]
        if u.hp < s.hp {
            fw := 14 * f32(u.hp) / f32(s.hp)
            fg := [4][2]f32{p + {-7, 9}, p + {-7 + fw, 9}, p + {-7 + fw, 11}, p + {-7, 11}}
            ve.sdl_fill_convex(ren, fg[:], {120, 255, 120, 255})
        }
    }
    // cursor
    outline(ren, ve.hex_corners(l, w.cursor), {255, 255, 255, 255})
}

draw_hud :: proc(g: ^Game, ren: ^SDL.Renderer) {
    w := &g.p.w
    l := map_layout()
    ui := &g.ui
    ve.ui_hud_begin(ui)
    // unit glyphs and city names over the map
    for u in w.units {
        if !u.alive || !w.visible[PLAYER][hex_index(w, u.pos)] { continue }
        p := ve.hex_to_pixel(l, u.pos)
        if city_at(w, u.pos) >= 0 { p += {9, 7} }
        gl := UNIT_STATS[u.kind].glyph
        sz := ve.ui_text_size(ui, gl, 0.8)
        ve.ui_text_scaled(ui, p.x - sz.x / 2, p.y - sz.y / 2 + 0.5, gl, {10, 10, 16, 255}, 0.8)
    }
    for c in w.cities {
        if !w.explored[PLAYER][hex_index(w, c.pos)] { continue }
        p := ve.hex_to_pixel(l, c.pos)
        label := fmt.tprintf("%s %d", c.name, c.pop)
        sz := ve.ui_text_size(ui, label, 0.85)
        ve.ui_rect(ui, {p.x - sz.x / 2 - 3, p.y - 30, sz.x + 6, sz.y + 2}, {0, 0, 0, 150})
        fc := FACTION_COLORS[c.faction]
        ve.ui_text_scaled(ui, p.x - sz.x / 2, p.y - 29, label, {fc[0], fc[1], fc[2], 255}, 0.85)
    }
    // top bar
    ve.ui_rect(ui, {0, 0, SW, 44}, {14, 16, 24, 255})
    ve.ui_text_scaled(ui, 14, 10, fmt.tprintf("%s · Turn %d / %d", TITLE, min(w.turn, TURN_LIMIT), TURN_LIMIT), INK, 1.7, SHADOW)
    food, prod, gold := 0, 0, 0
    pop := 0
    for c, ci in w.cities {
        if c.faction != PLAYER { continue }
        f, p, gd := city_yield(w, ci)
        food += f - c.pop * 2
        prod += p
        gold += gd
        pop += c.pop
    }
    res := fmt.tprintf("Food %+d   Production %d   Gold %d (%+d)   Pop %d", food, prod, w.gold[PLAYER], gold, pop)
    rs := ve.ui_text_size(ui, res, 1.3)
    ve.ui_text_scaled(ui, f32(PANEL_X) - rs.x - 16, 14, res, GOLD, 1.3)
    // side panel
    x := f32(PANEL_X + 12)
    ve.ui_rect(ui, {f32(PANEL_X), 44, SW - f32(PANEL_X), SH - 44}, {16, 18, 26, 255})
    y := f32(56)
    line :: proc(ui: ^ve.Ui, x: f32, y: ^f32, s: string, c: ve.Ui_Color, scale: f32 = 1.2) {
        ve.ui_text_scaled(ui, x, y^, s, c, scale)
        y^ += 12 * scale + 5
    }
    line(ui, x, &y, "Factions", GOLD, 1.4)
    for f in 0 ..< FACTIONS {
        fc := FACTION_COLORS[f]
        status := w.alive[f] ? fmt.tprintf("score %d · %d %s", score(w, f), count_cities(w, f), count_cities(w, f) == 1 ? "city" : "cities") : "fallen"
        line(ui, x, &y, FACTION_NAMES[f], {fc[0], fc[1], fc[2], 255}, 1.15)
        line(ui, x + 10, &y, status, w.alive[f] ? INK : DIM, 1.0)
    }
    y += 6
    if w.selected >= 0 && w.selected < len(w.units) && w.units[w.selected].alive {
        u := w.units[w.selected]
        s := UNIT_STATS[u.kind]
        line(ui, x, &y, s.name, GOLD, 1.4)
        line(ui, x, &y, fmt.tprintf("HP %d/%d   Moves %d/%d", u.hp, s.hp, u.moves, s.move), INK)
        line(ui, x, &y, fmt.tprintf("Attack %d   Defence %d   Range %d", s.atk, s.def, s.range), INK, 1.0)
        if u.kind == .Settler { line(ui, x, &y, can_found(w, u.pos) ? "F: found a city here" : "Too close to a city", DIM, 1.0) }
    } else if w.sel_city >= 0 || city_at(w, w.cursor) >= 0 {
        ci := w.sel_city >= 0 ? w.sel_city : city_at(w, w.cursor)
        c := w.cities[ci]
        f, p, gd := city_yield(w, ci)
        line(ui, x, &y, c.name, GOLD, 1.4)
        line(ui, x, &y, fmt.tprintf("Pop %d   HP %d/%d", c.pop, c.hp, CITY_HP), INK)
        line(ui, x, &y, fmt.tprintf("Food %+d (%d/%d)", f - c.pop * 2, c.food, growth_need(c.pop)), INK, 1.0)
        line(ui, x, &y, fmt.tprintf("Production %d · Gold %d", p, gd), INK, 1.0)
        if c.faction == PLAYER { line(ui, x, &y, fmt.tprintf("Building %s (%d/%d)", UNIT_STATS[c.build].name, c.prod, UNIT_STATS[c.build].cost), INK, 1.0) }
    } else {
        t := tile_at(w, w.cursor)^
        line(ui, x, &y, w.explored[PLAYER][hex_index(w, w.cursor)] ? ve.BIOME_NAMES[t.biome] : "unexplored", GOLD, 1.4)
        if w.explored[PLAYER][hex_index(w, w.cursor)] {
            f, p, gd := tile_yield(t)
            line(ui, x, &y, fmt.tprintf("Food %d  Prod %d  Gold %d", f, p, gd), INK, 1.0)
            line(ui, x, &y, t.cost == 0 ? "impassable" : fmt.tprintf("move cost %d", t.cost), DIM, 1.0)
        }
    }
    y += 6
    line(ui, x, &y, "Chronicle", GOLD, 1.4)
    n := len(w.log)
    for s, k in w.log[max(n - 10, 0):] { line(ui, x, &y, s, max(n - 10, 0) + k == n - 1 ? INK : DIM, 0.9) }
    // hint
    key :: proc(p: ^Session, a: string) -> string { return ve.input_action_key_text(&p.controls, a) }
    p := &g.p
    hint := fmt.tprintf("%s select / order · %s next unit · %s found · %s %s %s %s build · %s end turn · %s pause",
        key(p, "select"), key(p, "next_unit"), key(p, "found"), key(p, "build_warrior"), key(p, "build_archer"), key(p, "build_knight"), key(p, "build_settler"), key(p, "end_turn"), key(p, "pause"))
    ve.ui_rect(ui, {0, SH - 32, f32(PANEL_X), 32}, {14, 16, 24, 255})
    ve.ui_text_scaled(ui, 14, SH - 24, hint, DIM, 1.0)
    ve.ui_notices_draw(ui, &g.notices, .Top, {f32(PANEL_X), SH}, 60, 2)
    ve.game_result_draw(&p.result, ui, {SW, SH}, 2)
    ve.game_menu_draw(&p.menu, ui, {SW, SH}, 2)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    ve.post2d_begin(&g.post, ren, SW, SH)
    draw_map(g, ren)
    ve.post2d_end(&g.post, ren)
    draw_hud(g, ren)
}

// One frame without a window. at_turn: the good pilot plays the first game
// to this turn (gameplay); shot_menu a menu page over the map at turn 6;
// outcome the result screen after the first game the good pilot wins (win)
// or the bad pilot's game (lose).
render_shot :: proc(path: string, seed: u64, at_turn: int, shot_menu: int, outcome: ve.Game_Outcome) -> bool {
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    defer ve.ui_draw_sdl_release()
    g := new(Game)
    defer free(g)
    game_setup(g, seed, false)
    defer game_teardown(g)
    p := &g.p
    ps: Pilot
    defer pilot_destroy(&ps)
    play_to :: proc(g: ^Game, ps: ^Pilot, turn: int) -> bool {
        w := &g.p.w
        for k := 0; k < 400_000 && w.turn < turn && !w.over; k += 1 {
            sim_apply(w, good_pilot(w, ps))
            free_all(context.temp_allocator)
        }
        return !w.over
    }
    if shot_menu == int(ve.Game_Menu_Page.Title) {
        play_to(g, &ps, 8)
        p.w.selected = -1
    } else if outcome != .None {
        ve.game_menu_close(&p.menu)
        if outcome == .Win {
            gi, ok := first_win(seed)
            if !ok { return false }
            p.game_index = gi
        }
        session_new_round(p)
        autoplay(&p.w, outcome == .Win)
        if !p.w.over { return false }
        session_finish(p)
    } else {
        ve.game_menu_close(&p.menu)
        session_new_round(p)
        if !play_to(g, &ps, at_turn) { return false }
        // mid-turn: the first unit with moves selected, the cursor on its next goal
        w := &p.w
        for u, ui in w.units {
            if u.alive && u.faction == PLAYER && u.kind != .Settler && u.moves > 0 {
                w.selected = ui
                it := ai_unit_intent(w, PLAYER, ui)
                w.cursor = it.kind == .Move ? it.target : u.pos
                break
            }
        }
        if shot_menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(shot_menu)) }
    }
    g.last_turn = p.w.turn
    for _ in 0 ..< 10 { tick(g, 1.0 / 60) }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
