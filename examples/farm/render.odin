package farm

// Window, drawing and HUD on the SDL 2D renderer. The farm is drawn tile by
// tile; then the environment kit lights it: the ambient tint follows the time
// of day and the weather (env_ambient_2d into light2d), the house windows,
// the lanterns and the farmer's lamp light up at dusk, rain and snow fall
// over the view (Env_Precip_2D) with lightning flashes in a storm. Shots draw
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
    config := ve.EngineConfig{title = TITLE, width = SW, height = SH, target_fps = 60, app_id = "farm"}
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
    ve.env_precip_2d_step(&g.precip, w.env.weather.mix, SW, SH, dt)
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

// A little per-tile variation that never changes.
@(private = "file")
speck :: proc(p: [2]int, k: int) -> f32 {
    h := u32(p.x * 73856093) ~ u32(p.y * 19349663) ~ u32(k * 83492791)
    h = (h ~ (h >> 13)) * 0x5bd1e995
    return f32(h & 0xffff) / 65535
}

GRASS := [ve.Season][3]u8{.Spring = {98, 160, 72}, .Summer = {74, 140, 58}, .Autumn = {150, 138, 66}, .Winter = {170, 176, 170}}

draw_farm :: proc(g: ^Game, ren: ^SDL.Renderer) {
    w := &g.p.w
    season := season_of(w)
    wet := w.env.weather.mix.wetness
    snow := w.env.weather.mix.snow_cover
    SDL.SetRenderDrawColor(ren, 20, 30, 20, 255)
    SDL.RenderClear(ren)
    grass := GRASS[season]
    for y in 0 ..< MAP_H {
        for x in 0 ..< MAP_W {
            p := [2]int{x, y}
            o := tile_px(p)
            k := tile(w, p)
            v := 0.9 + 0.2 * speck(p, 1)
            gc := mix3(grass, {grass[0] / 2, grass[1] / 2, grass[2] / 2}, (1 - v) * 2 + 0.25 * wet)
            rect(ren, o.x, o.y, TS, TS, gc)
            switch k {
            case .Grass, .Tree, .Rock, .Fence, .Bin, .Well, .Shop:
                for t in 0 ..< 3 { // tufts
                    tx, ty := o.x + 4 + 30 * speck(p, 10 + t), o.y + 4 + 30 * speck(p, 20 + t)
                    rect(ren, tx, ty, 2, 4, mix3(grass, {30, 60, 20}, 0.45))
                }
            case .Path:
                rect(ren, o.x, o.y + 4, TS, TS - 8, mix3({196, 172, 120}, {120, 100, 70}, 0.4 * wet))
            case .Water:
                rect(ren, o.x, o.y, TS, TS, mix3({58, 118, 168}, {40, 80, 120}, 0.5 + 0.5 * speck(p, 3)))
                ph := g.time * 1.5 + speck(p, 4) * 6
                rect(ren, o.x + 6 + 10 * math.sin(ph), o.y + 12 + 14 * speck(p, 5), 12, 2, {150, 200, 235, 200})
            case .Field, .House:
            }
            if k == .Field {
                pl := w.plots[idx(p)]
                if pl.tilled {
                    soil := mix3({128, 92, 58}, {72, 48, 30}, (pl.watered ? 0.75 : 0.1) + 0.3 * wet)
                    rect(ren, o.x + 2, o.y + 2, TS - 4, TS - 4, soil)
                    for r in 0 ..< 3 { rect(ren, o.x + 4, o.y + 9 + f32(r) * 11, TS - 8, 2, {soil[0] - 20, soil[1] - 16, soil[2] - 10, 255}) }
                } else {
                    rect(ren, o.x + 1, o.y + 1, TS - 2, TS - 2, mix3(grass, {120, 100, 60}, 0.3))
                }
                if pl.crop != .None { draw_crop(ren, o, pl, g.time) }
            }
            if snow > 0.02 && k != .Water { rect(ren, o.x, o.y, TS, TS, {245, 248, 255, u8(clamp(snow, 0, 1) * 200)}) }
        }
    }
    // structures over the ground
    for y in 0 ..< MAP_H {
        for x in 0 ..< MAP_W {
            p := [2]int{x, y}
            o := tile_px(p)
            c := o + {TS / 2, TS / 2}
            #partial switch tile(w, p) {
            case .Tree:
                disc(ren, c + {2, 4}, 17, {20, 40, 20, 160})
                disc(ren, c, 17, mix3({40, 96, 44}, {150, 90, 30}, season == .Autumn ? 0.7 : 0))
                disc(ren, c + {-5, -5}, 8, mix3({70, 130, 60}, {200, 130, 50}, season == .Autumn ? 0.7 : 0))
            case .Rock:
                disc(ren, c + {0, 3}, 13, {60, 60, 64, 255})
                disc(ren, c, 12, {132, 130, 128, 255})
                disc(ren, c + {-4, -4}, 4, {170, 168, 164, 255})
            case .Fence:
                rect(ren, o.x + 4, o.y + 8, 6, TS - 10, {120, 84, 50, 255})
                rect(ren, o.x + TS - 10, o.y + 8, 6, TS - 10, {120, 84, 50, 255})
                rect(ren, o.x, o.y + 14, TS, 5, {150, 108, 64, 255})
            case .Bin:
                rect(ren, o.x + 3, o.y + 8, TS - 6, TS - 10, {110, 74, 40, 255})
                rect(ren, o.x + 1, o.y + 4, TS - 2, 8, {150, 104, 60, 255})
                n := 0
                for cr in Crop { n += w.bin[cr] }
                if n > 0 { disc(ren, c + {0, -2}, 6, {250, 200, 90, 255}) }
            case .Well:
                disc(ren, c, 17, {120, 118, 120, 255})
                disc(ren, c, 11, {40, 80, 130, 255})
                rect(ren, o.x + 2, o.y - 6, 4, 24, {100, 70, 40, 255})
                rect(ren, o.x + TS - 6, o.y - 6, 4, 24, {100, 70, 40, 255})
                rect(ren, o.x, o.y - 8, TS, 5, {140, 60, 50, 255})
            case .Shop:
                rect(ren, o.x + 2, o.y + 14, TS - 4, TS - 16, {150, 110, 70, 255})
                for s in 0 ..< 4 { rect(ren, o.x + f32(s) * 10, o.y + 2, 10, 12, s % 2 == 0 ? {220, 70, 70, 255} : {240, 236, 220, 255}) }
            }
        }
    }
    // the house: one building over its tiles
    ho := tile_px({HOUSE_X0, HOUSE_Y0})
    hw, hh := f32((HOUSE_X1 - HOUSE_X0 + 1) * TS), f32((HOUSE_Y1 - HOUSE_Y0 + 1) * TS)
    rect(ren, ho.x + 6, ho.y + 30, hw - 12, hh - 30, {176, 128, 90, 255})
    roof := [3][2]f32{{ho.x - 4, ho.y + 40}, {ho.x + hw + 4, ho.y + 40}, {ho.x + hw / 2, ho.y - 14}}
    ve.sdl_fill_convex(ren, roof[:], {150, 60, 54, 255})
    night := 1 - w.env.sky.daylight
    win := mix3({60, 70, 90}, {255, 214, 120}, night * 1.4)
    for wx in ([2]f32{0.2, 0.66}) { rect(ren, ho.x + hw * wx, ho.y + 70, 26, 22, win) }
    door := tile_px(DOOR + {0, -1})
    rect(ren, door.x + 10, door.y + 10, 20, 30, {92, 60, 36, 255})
    // the farmer
    fp := tile_px(w.pos) + {TS / 2, TS / 2}
    disc(ren, fp + {0, 12}, 10, {0, 0, 0, 90})
    disc(ren, fp, 12, {40, 40, 50, 255})
    disc(ren, fp, 10, {70, 120, 200, 255})
    disc(ren, fp + {0, -4}, 6, {240, 204, 164, 255})
    disc(ren, fp + {f32(w.face.x), f32(w.face.y)} * 14, 3, {255, 255, 255, 230})
    // the tile Use acts on
    tgt := use_target(w)
    to := tile_px(tgt)
    SDL.SetRenderDrawColor(ren, 255, 255, 255, 140)
    r := SDL.FRect{to.x + 1, to.y + 1, TS - 2, TS - 2}
    SDL.RenderDrawRectF(ren, &r)
}

draw_crop :: proc(ren: ^SDL.Renderer, o: [2]f32, pl: Plot, t: f32) {
    info := CROPS[pl.crop]
    c := o + {TS / 2, TS / 2}
    if pl.dead {
        rect(ren, c.x - 8, c.y - 2, 16, 4, {110, 96, 70, 255})
        rect(ren, c.x - 2, c.y - 8, 4, 12, {96, 84, 60, 255})
        return
    }
    f := f32(pl.age) / f32(info.days)
    stem := 6 + 16 * f
    rect(ren, c.x - 1.5, c.y + 10 - stem, 3, stem, {60, 150, 60, 255})
    leaf := 3 + 7 * f
    disc(ren, c + {-leaf * 0.6, 8 - stem * 0.6}, leaf * 0.5, {80, 175, 70, 255})
    disc(ren, c + {leaf * 0.6, 6 - stem * 0.7}, leaf * 0.5, {90, 185, 80, 255})
    if crop_ripe(pl) {
        disc(ren, c + {0, 10 - stem}, 8, {20, 20, 20, 120})
        disc(ren, c + {0, 9 - stem}, 7, {info.color[0], info.color[1], info.color[2], 255})
    }
}

// The tile Use acts on: the structure faced, else the tile stood on.
use_target :: proc(w: ^World) -> [2]int {
    f := w.pos + w.face
    #partial switch tile(w, f) {
    case .House, .Bin, .Well, .Water, .Shop: return f
    }
    return w.pos
}

// What Use would do now, for the hint bar.
use_hint :: proc(w: ^World) -> string {
    f := w.pos + w.face
    #partial switch tile(w, f) {
    case .House: return "sleep until morning"
    case .Bin: return "ship what you carry (sold overnight)"
    case .Well, .Water: return "fill the watering can"
    case .Shop:
        c := w.selected
        if !in_season(c, season_of(w)) { return fmt.tprintf("%s seeds are not sold in %s", CROPS[c].name, ve.SEASON_NAMES[season_of(w)]) }
        return fmt.tprintf("buy %s seeds for %d gold", CROPS[c].name, CROPS[c].price)
    }
    if tile(w, w.pos) != .Field { return "walk to the field, the well, the stall, the bin or the house" }
    p := w.plots[idx(w.pos)]
    switch {
    case p.dead: return "clear the dead crop"
    case crop_ripe(p): return fmt.tprintf("harvest the %s", CROPS[p.crop].name)
    case p.crop != .None && !p.watered: return "water the crop"
    case p.crop != .None: return fmt.tprintf("%s: day %d of %d, watered", CROPS[p.crop].name, p.age, CROPS[p.crop].days)
    case p.tilled: return fmt.tprintf("plant %s", CROPS[w.selected].name)
    }
    return "till the soil"
}

draw_lights :: proc(g: ^Game, ren: ^SDL.Renderer) {
    w := &g.p.w
    mix := w.env.weather.mix
    ve.light2d_begin(&g.lights, ve.env_ambient_2d(w.env.sky, mix))
    night := clamp((1 - w.env.sky.daylight) * 1.3, 0, 1)
    if night > 0.05 {
        ho := tile_px({HOUSE_X0, HOUSE_Y0})
        hw := f32((HOUSE_X1 - HOUSE_X0 + 1) * TS)
        for wx in ([2]f32{0.2, 0.66}) {
            ve.light2d_add(&g.lights, {pos = ho + {hw * wx + 13, 81}, radius = 120, color = {255, 190, 110}, intensity = 1.2 * night, glow = 0.35 * night})
        }
        for p in ([3][2]int{BIN_POS, SHOP_POS, WELL_POS}) {
            ve.light2d_add(&g.lights, {pos = tile_px(p) + {TS / 2, 0}, radius = 110, color = {255, 200, 130}, intensity = night, glow = 0.25 * night})
        }
        ve.light2d_add(&g.lights, {pos = tile_px(w.pos) + {TS / 2, TS / 2}, radius = 170, color = {255, 226, 170}, intensity = 1.3 * night, glow = 0.2 * night})
    }
    ve.light2d_apply(&g.lights, ren, SW, SH, {0, 0})
}

draw_hud :: proc(g: ^Game, ren: ^SDL.Renderer) {
    w := &g.p.w
    ui := &g.ui
    p := &g.p
    ve.ui_hud_begin(ui)
    // top bar
    ve.ui_rect(ui, {0, 0, SW, MAP_Y}, {22, 26, 20, 240})
    now := ve.env_weather_now(&w.env.weather)
    ve.ui_text_scaled(ui, 14, 10, fmt.tprintf("%s · %s · %s", TITLE, ve.env_date_string(w.env.clock), ve.WEATHER_NAMES[now]), INK, 1.6, SHADOW)
    gold := fmt.tprintf("Gold %d / %d", w.gold, GOAL)
    days := fmt.tprintf("Days left %d", max(FARM_DAYS - w.day, 0))
    ve.ui_text_scaled(ui, 640, 12, gold, GOLD, 1.4, SHADOW)
    ve.ui_text_scaled(ui, 860, 12, days, w.day >= FARM_DAYS - 3 ? ve.Ui_Color{255, 140, 110, 255} : INK, 1.4, SHADOW)
    // energy and can bars
    bar :: proc(ui: ^ve.Ui, x, y: f32, label: string, v, mx: int, col: ve.Ui_Color) {
        ve.ui_text_scaled(ui, x, y, label, DIM, 1.0)
        ve.ui_rect(ui, {x + 56, y + 1, 100, 10}, {0, 0, 0, 160})
        ve.ui_rect(ui, {x + 56, y + 1, 100 * f32(v) / f32(mx), 10}, col)
    }
    bar(ui, 1060, 8, "Energy", w.energy, ENERGY_MAX, {120, 220, 110, 255})
    bar(ui, 1060, 24, "Can", w.can, CAN_MAX, {110, 170, 240, 255})
    // the bag: the selected seed, packets, carried produce
    bx, by := f32(SW - 300), f32(MAP_Y + 8)
    ve.ui_rect(ui, {bx, by, 290, 112}, {14, 16, 12, 200})
    sel := w.selected
    sc := CROPS[sel].color
    ve.ui_text_scaled(ui, bx + 10, by + 8, fmt.tprintf("Seed: %s ×%d", CROPS[sel].name, w.seeds[sel]), {sc[0], sc[1], sc[2], 255}, 1.2, SHADOW)
    ve.ui_text_scaled(ui, bx + 10, by + 30, fmt.tprintf("%d gold · %d days · sells %d · %s", CROPS[sel].price, CROPS[sel].days, CROPS[sel].sell, in_season(sel, season_of(w)) ? "in season" : "out of season"), DIM, 0.9)
    carried := strings.builder_make(context.temp_allocator)
    for c in Crop { if w.carried[c] > 0 { fmt.sbprintf(&carried, "%s %d  ", CROPS[c].name, w.carried[c]) } }
    ve.ui_text_scaled(ui, bx + 10, by + 52, fmt.tprintf("Carrying: %s", strings.builder_len(carried) > 0 ? strings.to_string(carried) : "nothing"), INK, 1.0)
    packets := strings.builder_make(context.temp_allocator)
    for c in Crop { if w.seeds[c] > 0 { fmt.sbprintf(&packets, "%s %d  ", CROPS[c].name, w.seeds[c]) } }
    ve.ui_text_scaled(ui, bx + 10, by + 72, fmt.tprintf("Seed packets: %s", strings.builder_len(packets) > 0 ? strings.to_string(packets) : "none"), INK, 1.0)
    ve.ui_text_scaled(ui, bx + 10, by + 92, fmt.tprintf("Shipped %d · harvested %d", w.shipped, w.harvested), DIM, 0.9)
    // labels
    lab :: proc(ui: ^ve.Ui, p: [2]int, s: string) {
        o := tile_px(p)
        sz := ve.ui_text_size(ui, s, 0.85)
        ve.ui_rect(ui, {o.x + TS / 2 - sz.x / 2 - 3, o.y + TS + 1, sz.x + 6, sz.y + 2}, {0, 0, 0, 140})
        ve.ui_text_scaled(ui, o.x + TS / 2 - sz.x / 2, o.y + TS + 2, s, INK, 0.85)
    }
    lab(ui, BIN_POS, "Bin")
    lab(ui, WELL_POS, "Well")
    lab(ui, SHOP_POS + {0, 0}, "Seeds")
    // hint bar
    key :: proc(p: ^Session, a: string) -> string { return ve.input_action_key_text(&p.controls, a) }
    ve.ui_rect(ui, {0, SH - 34, SW, 34}, {22, 26, 20, 240})
    ve.ui_text_scaled(ui, 14, SH - 26, fmt.tprintf("%s: %s", key(p, "use"), use_hint(w)), GOLD, 1.1)
    help := fmt.tprintf("%s %s %s %s move · %s seed · %s pause", key(p, "move_up"), key(p, "move_left"), key(p, "move_down"), key(p, "move_right"), key(p, "seed_next"), key(p, "pause"))
    hs := ve.ui_text_size(ui, help, 1.0)
    ve.ui_text_scaled(ui, SW - hs.x - 14, SH - 24, help, DIM, 1.0)
    ve.ui_notices_draw(ui, &g.notices, .Top, {SW, SH}, 60, 2)
    ve.game_result_draw(&p.result, ui, {SW, SH}, 2)
    ve.game_menu_draw(&p.menu, ui, {SW, SH}, 2)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    ve.post2d_begin(&g.post, ren, SW, SH)
    draw_farm(g, ren)
    draw_lights(g, ren)
    ve.env_precip_2d_draw(&g.precip, ren, g.p.w.env.weather.mix)
    ve.post2d_end(&g.post, ren)
    draw_hud(g, ren)
}

// One frame without a window. day / hour: the good pilot plays the first
// farm to then (gameplay; an evening hour gives the night shot); weather
// forces a weather for the frame; shot_menu a menu page over the farm on
// day 2; outcome the result screen after the first farm the good pilot wins
// (win) or the bad pilot's farm (lose).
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
        play_to(&p.w, &ps, 2, 9)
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
    if weather >= 0 {
        ve.env_weather_force(&p.w.env.weather, ve.Weather(weather), 0, 6)
        if ve.Weather(weather) == .Rain || ve.Weather(weather) == .Storm { p.w.env.weather.wetness = 0.8; p.w.env.weather.mix.wetness = 0.8 }
    }
    g.last_log = max(len(p.w.log) - 1, 0)
    if shot_menu >= 0 || outcome != .None { g.last_log = len(p.w.log) } // no notice behind a menu or result
    for _ in 0 ..< 60 { tick(g, 1.0 / 60) } // the rain fills the view, notices settle
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
