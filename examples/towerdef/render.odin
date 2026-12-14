package towerdef

// Window, drawing and HUD on the SDL 2D renderer: the valley tile by tile,
// the road, rocks and the keep, towers turning to their targets, raiders with
// health bars (frosted ones tinted blue), shots and blasts, the cursor with
// the range of what it would build or what stands there, and the HUD (wave,
// lives, gold, the next wave's countdown, the selected tower). Shots draw
// the same frame onto a software renderer over an SDL surface: no window.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

SW, SH :: 1280, 720
TS :: 40 // tile size
MAP_Y :: 44

INK :: ve.Ui_Color{240, 236, 222, 255}
DIM :: ve.Ui_Color{160, 156, 146, 255}
GOLD :: ve.Ui_Color{255, 214, 96, 255}
RED :: ve.Ui_Color{255, 120, 100, 255}
SHADOW :: ve.Ui_Color{0, 0, 0, 200}

Game :: struct {
    e:        ^ve.Engine,
    p:        Session,
    ui:       ve.Ui,
    time:     f32,
    notices:  ve.Ui_Notices,
    post:     ve.Post2D,
    last_log: int,
}

run_window :: proc(seed: u64) {
    g := new(Game)
    config := ve.EngineConfig{title = TITLE, width = SW, height = SH, target_fps = 60, app_id = "towerdef"}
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
}

game_teardown :: proc(g: ^Game) {
    ve.post2d_destroy(&g.post)
    ve.ui_destroy(&g.ui)
    session_destroy(&g.p)
}

tick :: proc(g: ^Game, dt: f32) {
    g.time += dt
    w := &g.p.w
    if len(w.log) < g.last_log { g.last_log = 0 }
    for g.last_log < len(w.log) {
        ve.ui_notice_push(&g.notices, w.log[g.last_log], 3)
        g.last_log += 1
    }
    ve.ui_notices_tick(&g.notices, dt)
}

@(private = "file")
rect :: proc(ren: ^SDL.Renderer, x, y, w, h: f32, c: [4]u8) {
    SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], c[3])
    r := SDL.FRect{x, y, w, h}
    SDL.RenderFillRectF(ren, &r)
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

@(private = "file")
circle :: proc(ren: ^SDL.Renderer, c: [2]f32, r: f32, col: [4]u8) {
    SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], col[3])
    N :: 48
    for i in 0 ..< N {
        a0 := f32(i) / N * math.TAU
        a1 := f32(i + 1) / N * math.TAU
        SDL.RenderDrawLineF(ren, c.x + math.cos(a0) * r, c.y + math.sin(a0) * r, c.x + math.cos(a1) * r, c.y + math.sin(a1) * r)
    }
}

@(private = "file")
thick :: proc(ren: ^SDL.Renderer, a, b: [2]f32, w: f32, col: [4]u8) {
    SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], col[3])
    d := b - a
    l := math.sqrt(d.x * d.x + d.y * d.y)
    if l < 1e-3 { return }
    n := [2]f32{-d.y / l, d.x / l}
    for k := -w * 0.5; k <= w * 0.5; k += 1 {
        SDL.RenderDrawLineF(ren, a.x + n.x * k, a.y + n.y * k, b.x + n.x * k, b.y + n.y * k)
    }
}

// Tiles (float) to screen pixels.
px :: proc(p: [2]f32) -> [2]f32 { return {p.x * TS, MAP_Y + p.y * TS} }
tile_px :: proc(p: [2]int) -> [2]f32 { return {f32(p.x * TS), f32(MAP_Y + p.y * TS)} }

@(private = "file")
speck :: proc(p: [2]int, k: int) -> f32 {
    h := u32(p.x * 73856093) ~ u32(p.y * 19349663) ~ u32(k * 83492791)
    h = (h ~ (h >> 13)) * 0x5bd1e995
    return f32(h & 0xffff) / 65535
}

@(private = "file")
shade :: proc(c: [3]u8, f: f32) -> [4]u8 {
    return {u8(min(f32(c[0]) * f, 255)), u8(min(f32(c[1]) * f, 255)), u8(min(f32(c[2]) * f, 255)), 255}
}

draw_valley :: proc(g: ^Game, ren: ^SDL.Renderer) {
    w := &g.p.w
    SDL.SetRenderDrawColor(ren, 20, 26, 18, 255)
    SDL.RenderClear(ren)
    for y in 0 ..< MAP_H {
        for x in 0 ..< MAP_W {
            p := [2]int{x, y}
            o := tile_px(p)
            v := 0.88 + 0.2 * speck(p, 1)
            switch tile(w, p) {
            case .Grass, .Rock, .Keep:
                rect(ren, o.x, o.y, TS, TS, shade({84, 140, 70}, v))
                if speck(p, 2) > 0.7 { rect(ren, o.x + 8 + 20 * speck(p, 3), o.y + 10 + 16 * speck(p, 4), 3, 6, shade({60, 112, 52}, 1)) }
            case .Road:
                rect(ren, o.x, o.y, TS, TS, shade({176, 148, 104}, v))
                rect(ren, o.x + 6 + 24 * speck(p, 5), o.y + 8 + 20 * speck(p, 6), 4, 3, shade({140, 116, 80}, 1))
            }
            if tile(w, p) == .Rock {
                disc(ren, o + {TS / 2, TS / 2 + 3}, 15, {50, 56, 50, 255})
                disc(ren, o + {TS / 2 - 2, TS / 2}, 14, shade({128, 128, 122}, v))
                disc(ren, o + {TS / 2 - 6, TS / 2 - 5}, 5, shade({170, 170, 162}, v))
            }
        }
    }
    // the keep
    k := w.road[len(w.road) - 1]
    kp := px(k)
    rect(ren, kp.x - 22, kp.y - 34, 44, 60, {96, 92, 104, 255})
    rect(ren, kp.x - 26, kp.y - 40, 12, 12, {112, 108, 120, 255})
    rect(ren, kp.x + 14, kp.y - 40, 12, 12, {112, 108, 120, 255})
    rect(ren, kp.x - 7, kp.y + 6, 14, 20, {50, 36, 30, 255})
    rect(ren, kp.x - 1, kp.y - 62, 2, 24, {60, 50, 40, 255})
    rect(ren, kp.x + 1, kp.y - 62, 16, 10, {200, 60, 50, 255})
    // the entrance
    e := px(w.road[1])
    rect(ren, 0, e.y - 22, 6, 44, {70, 54, 40, 255})
}

draw_units :: proc(g: ^Game, ren: ^SDL.Renderer) {
    w := &g.p.w
    for t in w.towers {
        o := tile_px(t.pos) + {TS / 2, TS / 2}
        info := TOWERS[t.kind]
        disc(ren, o + {2, 4}, 16, {30, 36, 28, 255})
        disc(ren, o, 16, {92, 88, 84, 255})
        disc(ren, o, 12, shade(info.color, 0.75 + 0.12 * f32(t.level)))
        dir := [2]f32{math.cos(t.aim), math.sin(t.aim)}
        thick(ren, o, o + dir * (14 + 2 * f32(t.level)), t.kind == .Cannon ? 6 : 3, shade(info.color, 0.5))
        for l in 0 ..< t.level { rect(ren, o.x - 9 + f32(l) * 7, o.y + 13, 5, 4, {250, 230, 140, 255}) }
    }
    for r in w.raiders {
        info := RAIDERS[r.kind]
        p := px(road_point(w, r.d))
        bob := math.sin(r.d * 9) * 1.5
        rad := info.radius * TS
        col := shade(info.color, 1)
        if r.chill > 0 { col = {u8((u32(col[0]) + 120) / 2), u8((u32(col[1]) + 200) / 2), 250, 255} }
        disc(ren, p + {2, 3}, rad, {20, 26, 18, 200})
        disc(ren, p + {0, bob}, rad, col)
        disc(ren, p + {rad * 0.3, bob - rad * 0.3}, rad * 0.3, {240, 220, 200, 255})
        if r.hp < r.maxhp {
            bw := max(rad * 2, 16)
            rect(ren, p.x - bw / 2, p.y - rad - 8, bw, 4, {20, 10, 10, 220})
            rect(ren, p.x - bw / 2, p.y - rad - 8, bw * r.hp / r.maxhp, 4, {120, 230, 90, 255})
        }
    }
    for f in w.fx {
        a, b := px(f.from), px(f.to)
        switch f.kind {
        case .Bolt: thick(ren, a, b, 2, {255, 236, 150, 255})
        case .Spire: thick(ren, a, b, 4, {220, 160, 255, 255}); disc(ren, b, 6, {250, 220, 255, 255})
        case .Frost: thick(ren, a, b, 3, {160, 220, 255, 255}); circle(ren, b, 10, {200, 240, 255, 255})
        case .Shell:
            k := 1 - f.t / 0.25
            disc(ren, b, 8 + 26 * k, {255, u8(180 - 100 * k), 80, 255})
            circle(ren, b, TOWERS[.Cannon].splash * TS, {255, 200, 120, 255})
        case .Leak: circle(ren, b, 16 + 30 * (1 - f.t / 0.5), {255, 80, 60, 255})
        case .Pop: disc(ren, b, 4 + 10 * (1 - f.t / 0.3), {250, 240, 210, 255})
        }
    }
    // the cursor and the range of what it would build, or of what stands there
    c := tile_px(w.cursor)
    centre := c + {TS / 2, TS / 2}
    range := TOWERS[w.selected].range
    if ti := tower_at(w, w.cursor); ti >= 0 { range = tower_range(w.towers[ti]) }
    ok := buildable(w, w.cursor) || tower_at(w, w.cursor) >= 0
    col: [4]u8 = ok ? {255, 240, 160, 255} : {255, 110, 90, 255}
    circle(ren, centre, range * TS, col)
    SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], 255)
    for k in 0 ..< 3 {
        r := SDL.FRect{c.x + f32(k), c.y + f32(k), TS - 2 * f32(k), TS - 2 * f32(k)}
        SDL.RenderDrawRectF(ren, &r)
    }
}

draw_hud :: proc(g: ^Game, ren: ^SDL.Renderer) {
    w := &g.p.w
    ui := &g.ui
    p := &g.p
    ve.ui_hud_begin(ui)
    ve.ui_rect(ui, {0, 0, SW, MAP_Y}, {24, 22, 30, 240})
    ve.ui_text_scaled(ui, 14, 10, TITLE, INK, 1.6, SHADOW)
    ve.ui_text_scaled(ui, 260, 12, fmt.tprintf("Wave %d / %d", w.wave, WAVES), INK, 1.4, SHADOW)
    ve.ui_text_scaled(ui, 450, 12, fmt.tprintf("Lives %d", w.lives), w.lives <= 5 ? RED : INK, 1.4, SHADOW)
    ve.ui_text_scaled(ui, 600, 12, fmt.tprintf("Gold %d", w.gold), GOLD, 1.4, SHADOW)
    status := ""
    switch {
    case wave_running(w): status = fmt.tprintf("Raiders on the road %d · to come %d", len(w.raiders), len(w.queue))
    case w.wave < WAVES: status = fmt.tprintf("Next wave in %.0f s (call it now: +%d gold)", max(w.gap_t, 0), int(max(w.gap_t, 0)) * EARLY_BONUS)
    }
    ve.ui_text_scaled(ui, 760, 14, status, DIM, 1.1, SHADOW)
    // the selected tower, or the one under the cursor
    bx, by := f32(SW - 330), f32(MAP_Y + 8)
    ve.ui_rect(ui, {bx, by, 320, 70}, {16, 14, 20, 210})
    if ti := tower_at(w, w.cursor); ti >= 0 {
        t := w.towers[ti]
        info := TOWERS[t.kind]
        ve.ui_text_scaled(ui, bx + 10, by + 8, fmt.tprintf("%s level %d · %d raiders", info.name, t.level, t.kills), {info.color[0], info.color[1], info.color[2], 255}, 1.2, SHADOW)
        up := t.level < MAX_LEVEL ? fmt.tprintf("upgrade %d gold", upgrade_cost(t)) : "top level"
        ve.ui_text_scaled(ui, bx + 10, by + 32, fmt.tprintf("damage %.0f · range %.1f · %s · sells %d", tower_damage(t), tower_range(t), up, sell_value(t)), DIM, 0.9)
    } else {
        info := TOWERS[w.selected]
        ve.ui_text_scaled(ui, bx + 10, by + 8, fmt.tprintf("Build: %s · %d gold", info.name, info.cost), {info.color[0], info.color[1], info.color[2], 255}, 1.2, SHADOW)
        ve.ui_text_scaled(ui, bx + 10, by + 32, info.blurb, DIM, 0.9)
    }
    row := strings.builder_make(context.temp_allocator)
    for k in Tower_Kind { fmt.sbprintf(&row, "%s%s %d  ", k == w.selected ? "> " : "", TOWERS[k].name, TOWERS[k].cost) }
    ve.ui_text_scaled(ui, bx + 10, by + 50, strings.to_string(row), INK, 0.85)
    key :: proc(p: ^Session, a: string) -> string { return ve.input_action_key_text(&p.controls, a) }
    ve.ui_rect(ui, {0, SH - 36, SW, 36}, {24, 22, 30, 240})
    hint := tower_at(w, w.cursor) >= 0 ? "upgrade" : (buildable(w, w.cursor) ? "build" : "-")
    ve.ui_text_scaled(ui, 14, SH - 27, fmt.tprintf("%s: %s · %s: sell · %s: next tower · %s: call the wave", key(p, "build"), hint, key(p, "sell"), key(p, "tower_next"), key(p, "call_wave")), GOLD, 1.1)
    help := fmt.tprintf("%s %s %s %s cursor · %s pause", key(p, "move_up"), key(p, "move_left"), key(p, "move_down"), key(p, "move_right"), key(p, "pause"))
    hs := ve.ui_text_size(ui, help, 1.0)
    ve.ui_text_scaled(ui, SW - hs.x - 14, SH - 25, help, DIM, 1.0)
    ve.ui_notices_draw(ui, &g.notices, .Top, {SW, SH}, 60, 2)
    ve.game_result_draw(&p.result, ui, {SW, SH}, 2)
    ve.game_menu_draw(&p.menu, ui, {SW, SH}, 2)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    ve.post2d_begin(&g.post, ren, SW, SH)
    draw_valley(g, ren)
    draw_units(g, ren)
    ve.post2d_end(&g.post, ren)
    draw_hud(g, ren)
}

// One frame without a window. wave: the good pilot plays the first valley
// until that wave is on the road; shot_menu a menu page over wave 2;
// outcome the result screen after the first valley the good pilot holds
// (win) or the bad pilot's (lose).
render_shot :: proc(path: string, seed: u64, wave: int, shot_menu: int, outcome: ve.Game_Outcome) -> bool {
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
    if shot_menu == int(ve.Game_Menu_Page.Title) {
        play_to_wave(&p.w, &ps, 2)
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
        if !play_to_wave(&p.w, &ps, wave) { return false }
        // the cursor on the newest tower, its range shown
        if len(p.w.towers) > 0 { p.w.cursor = p.w.towers[len(p.w.towers) - 1].pos }
        if shot_menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(shot_menu)) }
    }
    g.last_log = len(p.w.log)
    for _ in 0 ..< 10 { tick(g, 1.0 / 60) }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
