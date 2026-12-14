package colony

// Window, drawing and HUD on the SDL 2D renderer. The valley tile by tile in
// its biome's colours (snow lies on it in winter), trees, rock, berry bushes,
// plots, beds, heaters and the camp fire; the orders as marks; settlers with
// what they carry; then the environment kit lights it: the ambient tint
// follows the time of day and the weather (env_ambient_2d into light2d), the
// fire and lit heaters glow at night, rain and snow fall over the view
// (Env_Precip_2D). A side panel lists the settlers and their needs. Shots
// draw the same frame onto a software renderer over an SDL surface.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

SW, SH :: 1280, 720
TS :: 24 // tile size
MAP_Y :: 44
PANEL_X :: MAP_W * TS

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
    lights:   ve.Light2D_Map,
    precip:   ve.Env_Precip_2D,
    last_log: int,
}

run_window :: proc(seed: u64) {
    g := new(Game)
    config := ve.EngineConfig{title = TITLE, width = SW, height = SH, target_fps = 60, app_id = "colony"}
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
            sound_step(&g.p.w, fr, f32(dt), ve.game_flow_playing(&g.p.flow))
            tick(g, f32(dt))
            free_all(context.temp_allocator)
        },
        render = proc(e: ^ve.Engine, ren: ^SDL.Renderer) { draw(cast(^Game)e.user_data, ren) },
        shutdown = proc(e: ^ve.Engine) { sound_shutdown(); game_teardown(cast(^Game)e.user_data) },
    }
    ve.engine_run(e)
}

game_setup :: proc(g: ^Game, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    session_init(&g.p, seed, load_settings, mixer, window)
    ve.ui_init(&g.ui)
    g.post.settings, _ = ve.post2d_from_look_name("neutral_day")
    g.post.settings.bloom_threshold = max(g.post.settings.bloom_threshold, 0.8)
    g.precip = ve.env_precip_2d_make(ve.rng_seed_derive(seed, 7), 700)
}

game_teardown :: proc(g: ^Game) {
    ve.env_precip_2d_destroy(&g.precip)
    ve.light2d_destroy(&g.lights)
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
    ve.env_precip_2d_step(&g.precip, w.env.weather.mix, PANEL_X, SH, dt)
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
mix3 :: proc(a, b: [3]u8, t: f32) -> [4]u8 {
    l := proc(x, y: u8, t: f32) -> u8 { return u8(f32(x) + (f32(y) - f32(x)) * clamp(t, 0, 1)) }
    return {l(a[0], b[0], t), l(a[1], b[1], t), l(a[2], b[2], t), 255}
}

tile_px :: proc(p: [2]int) -> [2]f32 { return {f32(p.x * TS), f32(MAP_Y + p.y * TS)} }

@(private = "file")
speck :: proc(p: [2]int, k: int) -> f32 {
    h := u32(p.x * 73856093) ~ u32(p.y * 19349663) ~ u32(k * 83492791)
    h = (h ~ (h >> 13)) * 0x5bd1e995
    return f32(h & 0xffff) / 65535
}

draw_valley :: proc(g: ^Game, ren: ^SDL.Renderer) {
    w := &g.p.w
    snow := w.env.weather.mix.snow_cover
    if season_of(w) == .Winter { snow = max(snow, 0.55) }
    SDL.SetRenderDrawColor(ren, 18, 22, 18, 255)
    SDL.RenderClear(ren)
    for y in 0 ..< MAP_H {
        for x in 0 ..< MAP_W {
            p := [2]int{x, y}
            i := idx(p)
            o := tile_px(p)
            t := w.tiles[i]
            b := w.biome[i]
            v := 0.9 + 0.18 * speck(p, 1)
            base := ve.BIOME_COLORS[b]
            if b == .Ocean || b == .Coast {
                c := mix3(base, {base[0] + 20, base[1] + 30, base[2] + 40}, speck(p, 2) * 0.6 + 0.2 * math.sin(g.time * 1.5 + f32(x + y)))
                rect(ren, o.x, o.y, TS, TS, c)
                continue
            }
            ground := base
            if b == .Forest || b == .Rainforest || b == .Taiga { ground = {min(ground[0], 200) + 30, min(ground[1], 200) + 30, min(ground[2], 200) + 16} }
            sc :: proc(c: u8, v: f32) -> u8 { return u8(min(f32(c) * v, 255)) }
            c := mix3({sc(ground[0], v), sc(ground[1], v), sc(ground[2], v)}, {236, 240, 246}, snow * (0.7 + 0.3 * speck(p, 3)))
            rect(ren, o.x, o.y, TS, TS, c)
            ctr := o + {TS / 2, TS / 2}
            #partial switch t {
            case .Tree:
                rect(ren, ctr.x - 2, ctr.y + 2, 4, 9, {84, 60, 40, 255})
                leaf := b == .Taiga ? [3]u8{40, 86, 70} : [3]u8{40, 110, 48}
                disc(ren, ctr + {0, -2}, 9, mix3(leaf, {220, 230, 236}, snow * 0.5))
                disc(ren, ctr + {-3, -5}, 4, mix3({70, 150, 70}, {240, 244, 248}, snow * 0.6))
            case .Rock:
                disc(ren, ctr + {1, 2}, 10, {60, 60, 58, 255})
                disc(ren, ctr, 10, {132, 128, 120, 255})
                disc(ren, ctr + {-3, -3}, 4, {170, 166, 156, 255})
            case .Bush:
                disc(ren, ctr, 9, {46, 104, 50, 255})
                if w.grow[i] == 0 && season_of(w) != .Winter {
                    for k in 0 ..< 4 { disc(ren, ctr + {-5 + 10 * speck(p, 10 + k), -5 + 10 * speck(p, 20 + k)}, 2, {200, 40, 70, 255}) }
                }
            case .Plot:
                rect(ren, o.x + 1, o.y + 1, TS - 2, TS - 2, {104, 72, 46, 255})
                for k in 0 ..< 3 { rect(ren, o.x + 3, o.y + 5 + f32(k) * 6, TS - 6, 2, {80, 54, 34, 255}) }
                if w.grow[i] >= 0 {
                    f := w.grow[i] / plot_hours()
                    col: [4]u8 = f >= 1 ? {236, 196, 70, 255} : {90, 170, 70, 255}
                    for k in 0 ..< 3 { disc(ren, {o.x + 6 + f32(k) * 6, o.y + 12}, 1 + 3 * f, col) }
                }
            case .Bed:
                rect(ren, o.x + 3, o.y + 4, TS - 6, TS - 8, {120, 86, 56, 255})
                rect(ren, o.x + 4, o.y + 5, TS - 8, TS - 10, {170, 60, 60, 255})
                rect(ren, o.x + 4, o.y + 5, TS - 8, 5, {230, 224, 210, 255})
            case .Heater:
                rect(ren, o.x + 3, o.y + 6, TS - 6, TS - 8, {96, 92, 88, 255})
                if w.fuel[i] > 0 {
                    fl := 0.7 + 0.3 * math.sin(g.time * 9 + f32(x))
                    disc(ren, ctr + {0, -1}, 6 * fl, {255, 150, 50, 255})
                    disc(ren, ctr + {0, 0}, 3 * fl, {255, 230, 140, 255})
                }
            case .Camp:
                fl := 0.75 + 0.25 * math.sin(g.time * 8)
                for k in 0 ..< 5 { a := f32(k) / 5 * math.TAU; disc(ren, ctr + {math.cos(a) * 8, math.sin(a) * 8}, 3, {110, 108, 100, 255}) }
                disc(ren, ctr, 6 * fl, {255, 140, 40, 255})
                disc(ren, ctr + {0, -1}, 3 * fl, {255, 230, 130, 255})
            }
            // orders
            switch w.orders[i] {
            case .None:
            case .Chop, .Mine:
                col: [4]u8 = w.orders[i] == .Chop ? {255, 220, 90, 255} : {150, 220, 255, 255}
                SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], 255)
                SDL.RenderDrawLineF(ren, o.x + 3, o.y + 3, o.x + 9, o.y + 3)
                SDL.RenderDrawLineF(ren, o.x + 3, o.y + 3, o.x + 3, o.y + 9)
                SDL.RenderDrawLineF(ren, o.x + TS - 3, o.y + TS - 3, o.x + TS - 9, o.y + TS - 3)
                SDL.RenderDrawLineF(ren, o.x + TS - 3, o.y + TS - 3, o.x + TS - 3, o.y + TS - 9)
            case .Plot, .Bed, .Heater:
                SDL.SetRenderDrawColor(ren, 150, 200, 255, 200)
                r := SDL.FRect{o.x + 2, o.y + 2, TS - 4, TS - 4}
                SDL.RenderDrawRectF(ren, &r)
                rect(ren, o.x + TS / 2 - 2, o.y + TS / 2 - 2, 4, 4, {150, 200, 255, 200})
            }
        }
    }
    // settlers
    for s in w.settlers {
        c := [2]f32{s.pos.x * TS, MAP_Y + s.pos.y * TS}
        if !s.alive {
            rect(ren, c.x - 7, c.y - 2, 14, 5, {90, 80, 76, 255})
            continue
        }
        bob := s.asleep ? 0 : math.abs(math.sin(g.time * 8 + s.pos.x)) * (len(s.path) > 0 ? 2 : 0)
        disc(ren, c + {1, 6}, 6, {0, 0, 0, 90})
        body: [3]u8 = {70, 110, 190}
        if s.warmth < 30 { body = {150, 190, 230} }
        if s.asleep {
            rect(ren, c.x - 8, c.y - 2, 16, 7, {body[0], body[1], body[2], 255})
            disc(ren, c + {-7, 1}, 4, {236, 200, 160, 255})
        } else {
            rect(ren, c.x - 4, c.y - 3 - bob, 8, 9, {body[0], body[1], body[2], 255})
            disc(ren, c + {0, -7 - bob}, 4, {236, 200, 160, 255})
            switch s.carry {
            case .Wood: rect(ren, c.x - 6, c.y - 5 - bob, 12, 3, {140, 96, 56, 255})
            case .Stone: disc(ren, c + {5, -3 - bob}, 3, {170, 166, 156, 255})
            case .Food: disc(ren, c + {5, -3 - bob}, 3, {210, 50, 80, 255})
            case .None:
            }
        }
    }
    // the cursor
    o := tile_px(w.cursor)
    SDL.SetRenderDrawColor(ren, 255, 240, 160, 255)
    for k in 0 ..< 2 {
        r := SDL.FRect{o.x + f32(k), o.y + f32(k), TS - 2 * f32(k), TS - 2 * f32(k)}
        SDL.RenderDrawRectF(ren, &r)
    }
}

draw_lights :: proc(g: ^Game, ren: ^SDL.Renderer) {
    w := &g.p.w
    mix := w.env.weather.mix
    ve.light2d_begin(&g.lights, ve.env_ambient_2d(w.env.sky, mix))
    night := 1 - w.env.sky.daylight
    if night > 0.05 {
        c := tile_px(w.camp) + {TS / 2, TS / 2}
        ve.light2d_add(&g.lights, {pos = c, radius = 150, color = {255, 190, 110}, intensity = 1.4 * night, glow = 0.3 * night})
        for i in 0 ..< N {
            if w.tiles[i] != .Heater || w.fuel[i] <= 0 { continue }
            p := tile_px({i % MAP_W, i / MAP_W}) + {TS / 2, TS / 2}
            ve.light2d_add(&g.lights, {pos = p, radius = HEATER_RANGE * TS * 1.4, color = {255, 170, 90}, intensity = 1.2 * night, glow = 0.3 * night})
        }
    }
    ve.light2d_apply(&g.lights, ren, PANEL_X, SH, {0, 0})
}

draw_hud :: proc(g: ^Game, ren: ^SDL.Renderer) {
    w := &g.p.w
    ui := &g.ui
    p := &g.p
    ve.ui_hud_begin(ui)
    ve.ui_rect(ui, {0, 0, SW, MAP_Y}, {22, 26, 24, 240})
    now := ve.env_weather_now(&w.env.weather)
    ve.ui_text_scaled(ui, 14, 10, fmt.tprintf("%s · %s · %s", TITLE, ve.env_date_string(w.env.clock), ve.WEATHER_NAMES[now]), INK, 1.5, SHADOW)
    ve.ui_text_scaled(ui, 640, 13, fmt.tprintf("Wood %d   Stone %d   Food %d", w.wood, w.stone, w.food), GOLD, 1.3, SHADOW)
    left := max(WIN_DAY - w.day, 0)
    ve.ui_text_scaled(ui, 950, 13, fmt.tprintf("Spring in %d days", left), season_of(w) == .Winter ? RED : INK, 1.3, SHADOW)
    // the side panel
    ve.ui_rect(ui, {PANEL_X, MAP_Y, SW - PANEL_X, SH - MAP_Y - 36}, {16, 18, 16, 235})
    x := f32(PANEL_X + 10)
    y := f32(MAP_Y + 10)
    ve.ui_text_scaled(ui, x, y, fmt.tprintf("Settlers %d / %d", alive_count(w), SETTLERS), INK, 1.2, SHADOW)
    y += 26
    bar :: proc(ui: ^ve.Ui, x, y: f32, v: f32, col: ve.Ui_Color) {
        ve.ui_rect(ui, {x, y, 46, 5}, {0, 0, 0, 180})
        ve.ui_rect(ui, {x, y, 46 * v / 100, 5}, col)
    }
    for s in w.settlers {
        ve.ui_text_scaled(ui, x, y, s.name, s.alive ? INK : DIM, 1.0)
        ve.ui_text_scaled(ui, x + 62, y + 1, s.alive ? JOB_NAMES[s.job] : fmt.tprintf("died: %s", s.cause), s.alive ? DIM : RED, 0.85)
        if s.alive {
            bar(ui, x, y + 18, s.food, {230, 170, 80, 255})
            bar(ui, x + 50, y + 18, s.rest, {150, 140, 240, 255})
            bar(ui, x + 100, y + 18, s.warmth, {250, 120, 80, 255})
            bar(ui, x + 150, y + 18, s.health, {120, 220, 110, 255})
        }
        y += 34
    }
    ve.ui_text_scaled(ui, x, y, "food · rest · warmth · health", DIM, 0.8)
    y += 26
    ve.ui_text_scaled(ui, x, y, fmt.tprintf("Order: %s", ORDER_NAMES[w.tool]), GOLD, 1.15, SHADOW)
    y += 22
    cost := ""
    #partial switch w.tool {
    case .Bed: cost = fmt.tprintf("%d wood, sleeps one warm", BED_WOOD)
    case .Heater: cost = fmt.tprintf("%d stone, burns wood when cold", HEATER_STONE)
    case .Plot: cost = "sow in spring and summer"
    case .Chop: cost = "trees: 5 wood each"
    case .Mine: cost = "rock: 3 stone each"
    case .None: cost = "takes an order off"
    }
    ve.ui_text_scaled(ui, x, y, cost, DIM, 0.85)
    y += 22
    ve.ui_text_scaled(ui, x, y, fmt.tprintf("Beds %d · heaters %d", count_built(w, .Bed), count_built(w, .Heater)), INK, 0.95)
    if p.fast { ve.ui_text_scaled(ui, x, y + 20, "Speed x3", GOLD, 0.95) }
    key :: proc(p: ^Session, a: string) -> string { return ve.input_action_key_text(&p.controls, a) }
    ve.ui_rect(ui, {0, SH - 36, SW, 36}, {22, 26, 24, 240})
    ve.ui_text_scaled(ui, 14, SH - 27, fmt.tprintf("%s: %s (hold to paint) · %s / %s: order · %s: speed", key(p, "designate"), ORDER_NAMES[w.tool], key(p, "tool_next"), key(p, "tool_prev"), key(p, "speed")), GOLD, 1.05)
    help := fmt.tprintf("%s %s %s %s cursor · %s pause", key(p, "move_up"), key(p, "move_left"), key(p, "move_down"), key(p, "move_right"), key(p, "pause"))
    hs := ve.ui_text_size(ui, help, 1.0)
    ve.ui_text_scaled(ui, SW - hs.x - 14, SH - 25, help, DIM, 1.0)
    ve.ui_notices_draw(ui, &g.notices, .Top, {SW, SH}, 60, 2)
    ve.game_result_draw(&p.result, ui, {SW, SH}, 2)
    ve.game_menu_draw(&p.menu, ui, {SW, SH}, 2)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

count_built :: proc(w: ^World, t: Tile) -> (n: int) {
    for x in w.tiles { if x == t { n += 1 } }
    return
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    ve.post2d_begin(&g.post, ren, SW, SH)
    draw_valley(g, ren)
    draw_lights(g, ren)
    ve.env_precip_2d_draw(&g.precip, ren, g.p.w.env.weather.mix)
    ve.post2d_end(&g.post, ren)
    draw_hud(g, ren)
}

// One frame without a window. day / hour: the good pilot plays the first
// colony to then; weather forces a weather for the frame; shot_menu a menu
// page over the colony on day 1; outcome the result screen after the first
// colony the good pilot brings through (win) or the bad pilot's (lose).
render_shot :: proc(path: string, seed: u64, day: int, hour: f32, weather: int, shot_menu: int, outcome: ve.Game_Outcome) -> bool {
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
        play_to(&p.w, &ps, 1, 10)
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
        if !play_to(&p.w, &ps, day, hour) { return false }
        if shot_menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(shot_menu)) }
    }
    if weather >= 0 { ve.env_weather_force(&p.w.env.weather, ve.Weather(weather), 0, 6); ve.env_weather_mix_update(&p.w.env.weather) }
    g.last_log = len(p.w.log) // no stale notice over the frame
    for _ in 0 ..< 60 { tick(g, 1.0 / 60) }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
