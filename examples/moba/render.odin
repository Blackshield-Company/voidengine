package moba

// Window, drawing and HUD on the SDL 2D renderer: the map around your hero
// (lanes, the river, the bases, trees and rocks), towers and nexuses with
// health bars, minions, heroes with their names, bars, haste and casting
// rings, the effects (shots, flares, cinderfall, bursts), and the HUD (the
// clock, kills, the next wave, the scoreboard, your health / mana / level,
// the four abilities with their cooldowns, a minimap, the network panel on
// F3). Shots draw the same frame onto a software renderer over an SDL
// surface: no window.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

SW, SH :: 1280, 720
PX :: f32(22) // pixels per map unit

INK :: ve.Ui_Color{240, 236, 222, 255}
DIM :: ve.Ui_Color{170, 166, 156, 255}
GOLD :: ve.Ui_Color{255, 214, 96, 255}
RED :: ve.Ui_Color{255, 120, 100, 255}
SHADOW :: ve.Ui_Color{0, 0, 0, 200}
TEAM_COL := [2][3]u8{{86, 150, 255}, {240, 88, 76}}

Game :: struct {
    e:        ^ve.Engine,
    p:        Session,
    ui:       ve.Ui,
    time:     f32,
    notices:  ve.Ui_Notices,
    post:     ve.Post2D,
    last_log: int,
    cam:      [2]f32,
    ok:       bool,
}

run_window :: proc(seed: u64) {
    g := new(Game)
    config := ve.EngineConfig{title = TITLE, width = SW, height = SH, target_fps = 60, app_id = "moba"}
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
            if !game_setup(g, g.p.seed, true, &sfx.mixer, e.window) { e.running = false; return }
            ve.game_settings_apply_audio(g.p.menu.settings, &sfx.mixer)
        },
        update = proc(e: ^ve.Engine, dt: f64) {
            g := cast(^Game)e.user_data
            if !g.ok { e.running = false; return }
            fr := session_update(&g.p, &e.input, e.window)
            if g.p.quit { e.running = false }
            sound_step(view(&g.p), fr, f32(dt))
            tick(g, f32(dt))
            free_all(context.temp_allocator)
        },
        render = proc(e: ^ve.Engine, ren: ^SDL.Renderer) {
            g := cast(^Game)e.user_data
            if g.ok { draw(g, ren) }
        },
        shutdown = proc(e: ^ve.Engine) { game_teardown(cast(^Game)e.user_data) },
    }
    ve.engine_run(e)
}

game_setup :: proc(g: ^Game, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) -> bool {
    g.ok = session_init(&g.p, seed, load_settings, mixer, window)
    ve.ui_init(&g.ui)
    g.post.settings, _ = ve.post2d_from_look_name("neutral_day")
    g.post.settings.bloom_threshold = max(g.post.settings.bloom_threshold, 0.8)
    return g.ok
}

game_teardown :: proc(g: ^Game) {
    ve.post2d_destroy(&g.post)
    ve.ui_destroy(&g.ui)
    session_destroy(&g.p)
}

tick :: proc(g: ^Game, dt: f32) {
    g.time += dt
    v := view(&g.p)
    if len(v.log) < g.last_log { g.last_log = 0 }
    for g.last_log < len(v.log) {
        ve.ui_notice_push(&g.notices, v.log[g.last_log], 3)
        g.last_log += 1
    }
    ve.ui_notices_tick(&g.notices, dt)
}

// --- drawing helpers ----------------------------------------------------------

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
circle :: proc(ren: ^SDL.Renderer, c: [2]f32, r: f32, col: [4]u8, width: int = 1) {
    SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], col[3])
    N :: 48
    for k in 0 ..< width {
        rr := r - f32(k)
        for i in 0 ..< N {
            a0 := f32(i) / N * math.TAU
            a1 := f32(i + 1) / N * math.TAU
            SDL.RenderDrawLineF(ren, c.x + math.cos(a0) * rr, c.y + math.sin(a0) * rr, c.x + math.cos(a1) * rr, c.y + math.sin(a1) * rr)
        }
    }
}

@(private = "file")
thick :: proc(ren: ^SDL.Renderer, a, b: [2]f32, w: f32, col: [4]u8) {
    SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], col[3])
    d := b - a
    l := math.sqrt(d.x * d.x + d.y * d.y)
    if l < 1e-3 { return }
    n := [2]f32{-d.y / l, d.x / l}
    for k := -w * 0.5; k <= w * 0.5; k += 0.7 {
        SDL.RenderDrawLineF(ren, a.x + n.x * k, a.y + n.y * k, b.x + n.x * k, b.y + n.y * k)
    }
}

@(private = "file")
speck :: proc(p: [2]int, k: int) -> f32 {
    h := u32(p.x * 73856093) ~ u32(p.y * 19349663) ~ u32(k * 83492791)
    h = (h ~ (h >> 13)) * 0x5bd1e995
    return f32(h & 0xffff) / 65535
}

@(private = "file")
shade :: proc(c: [3]u8, f: f32, a: u8 = 255) -> [4]u8 {
    return {u8(min(f32(c[0]) * f, 255)), u8(min(f32(c[1]) * f, 255)), u8(min(f32(c[2]) * f, 255)), a}
}

// Map units to screen pixels around the camera.
to_px :: proc(g: ^Game, p: [2]f32) -> [2]f32 { return (p - g.cam) * PX + {SW / 2, SH / 2} }

camera_follow :: proc(g: ^Game) {
    v := view(&g.p)
    at := v.me >= 0 ? v.heroes[v.me].pos : BASE[0]
    if v.me >= 0 && !hero_alive(&v.heroes[v.me]) { at = FOUNTAIN[v.heroes[v.me].team] }
    hw, hh := f32(SW) / 2 / PX, f32(SH) / 2 / PX
    g.cam = {clamp(at.x, hw - 2, MAP - hw + 2), clamp(at.y, hh - 2, MAP - hh + 2)}
}

bar :: proc(ren: ^SDL.Renderer, c: [2]f32, w: f32, f: f32, col: [4]u8) {
    rect(ren, c.x - w / 2 - 1, c.y - 1, w + 2, 6, {16, 12, 14, 230})
    rect(ren, c.x - w / 2, c.y, w * clamp(f, 0, 1), 4, col)
}

draw_map :: proc(g: ^Game, ren: ^SDL.Renderer) {
    v := view(&g.p)
    SDL.SetRenderDrawColor(ren, 22, 34, 24, 255)
    SDL.RenderClear(ren)
    // the ground in 2-unit tiles
    lo := g.cam - {f32(SW) / 2 / PX + 2, f32(SH) / 2 / PX + 2}
    hi := g.cam + {f32(SW) / 2 / PX + 2, f32(SH) / 2 / PX + 2}
    for ty := int(max(lo.y, 0)) / 2; ty * 2 < int(min(hi.y, MAP)); ty += 1 {
        for tx := int(max(lo.x, 0)) / 2; tx * 2 < int(min(hi.x, MAP)); tx += 1 {
            o := to_px(g, {f32(tx * 2), f32(ty * 2)})
            f := 0.9 + 0.16 * speck({tx, ty}, 1)
            rect(ren, o.x, o.y, 2 * PX + 1, 2 * PX + 1, shade({62, 108, 58}, f))
            if speck({tx, ty}, 2) > 0.65 { rect(ren, o.x + 10 + 20 * speck({tx, ty}, 3), o.y + 8 + 22 * speck({tx, ty}, 4), 3, 7, shade({48, 90, 44}, 1)) }
        }
    }
    // the river across the middle
    thick(ren, to_px(g, {14, 14}), to_px(g, {66, 66}), 3.2 * PX, {54, 96, 150, 255})
    thick(ren, to_px(g, {14, 14}), to_px(g, {66, 66}), 2.2 * PX, {70, 120, 176, 255})
    // the lanes
    lane_col := [4]u8{150, 128, 92, 255}
    for l in Lane {
        path := LANE_PATHS[l]
        for i in 1 ..< path.n {
            a, b := to_px(g, path.pts[i - 1]), to_px(g, path.pts[i])
            thick(ren, a, b, 3.6 * PX, lane_col)
            disc(ren, b, 1.8 * PX, lane_col)
        }
        disc(ren, to_px(g, path.pts[0]), 1.8 * PX, lane_col)
    }
    // the bases
    for team in 0 ..< 2 {
        c := TEAM_COL[team]
        b := to_px(g, BASE[team])
        disc(ren, b, 9 * PX, shade(c, 0.35, 255))
        disc(ren, b, 8.4 * PX, {96, 92, 86, 255})
        f := to_px(g, FOUNTAIN[team])
        disc(ren, f, FOUNTAIN_R * 0.5 * PX, shade(c, 0.7))
        circle(ren, f, FOUNTAIN_R * PX, shade(c, 1, 200), 2)
    }
    // trees and rocks
    for d in v.deco {
        p := to_px(g, d.pos)
        if p.x < -60 || p.y < -60 || p.x > SW + 60 || p.y > SH + 60 { continue }
        if d.tree {
            disc(ren, p + {4, 6}, d.size * PX, {16, 26, 16, 200})
            disc(ren, p, d.size * PX, {34, 82, 40, 255})
            disc(ren, p - {d.size * 5, d.size * 6}, d.size * PX * 0.55, {52, 112, 56, 255})
        } else {
            disc(ren, p + {2, 4}, d.size * PX * 0.7, {30, 34, 30, 220})
            disc(ren, p, d.size * PX * 0.7, {120, 120, 114, 255})
            disc(ren, p - {4, 4}, d.size * PX * 0.25, {160, 160, 152, 255})
        }
    }
}

draw_units :: proc(g: ^Game, ren: ^SDL.Renderer) {
    v := view(&g.p)
    // towers and nexuses
    for i in 0 ..< TOWERS {
        u := &v.units[i]
        p := to_px(g, u.pos)
        c := TEAM_COL[u.team]
        if u.hp <= 0 {
            disc(ren, p, 1.1 * PX, {70, 66, 60, 255})
            for k in 0 ..< 5 { rect(ren, p.x - 14 + f32(k) * 7, p.y - 6 + f32(k % 2) * 8, 6, 5, {110, 104, 96, 255}) }
            continue
        }
        if u.kind == .Nexus {
            disc(ren, p + {4, 6}, 2.4 * PX, {20, 20, 24, 200})
            disc(ren, p, 2.4 * PX, {84, 80, 90, 255})
            disc(ren, p, 1.6 * PX, shade(c, 0.9))
            disc(ren, p - {6, 8}, 0.7 * PX, shade(c, 1.4))
            circle(ren, p, u.range * PX, shade(c, 1, 70))
            bar(ren, p - {0, 2.9 * PX}, 90, u.hp / tower_max(u), shade(c, 1.1))
        } else {
            disc(ren, p + {3, 5}, 1.2 * PX, {20, 20, 24, 200})
            disc(ren, p, 1.2 * PX, {110, 106, 100, 255})
            disc(ren, p, 0.8 * PX, shade(c, 0.85))
            rect(ren, p.x - 4, p.y - 1.9 * PX, 8, 1.2 * PX, {120, 116, 108, 255})
            disc(ren, p - {0, 1.9 * PX}, 0.45 * PX, shade(c, 1.3))
            circle(ren, p, u.range * PX, shade(c, 1, attackable(v, i) ? 70 : 34))
            bar(ren, p - {0, 2.6 * PX}, 56, u.hp / tower_max(u), shade(c, 1.1))
        }
    }
    // minions
    for i in TOWERS ..< len(v.units) {
        u := &v.units[i]
        p := to_px(g, u.pos)
        if p.x < -30 || p.y < -30 || p.x > SW + 30 || p.y > SH + 30 { continue }
        c := TEAM_COL[u.team]
        r := (u.kind == .Ranged ? f32(0.4) : f32(0.48)) * PX
        disc(ren, p + {2, 3}, r, {16, 20, 16, 180})
        disc(ren, p, r, shade(c, 0.9))
        dir := [2]f32{math.cos(u.face), math.sin(u.face)}
        if u.kind == .Ranged {
            disc(ren, p + dir * r * 0.6, r * 0.4, {250, 230, 160, 255})
        } else {
            thick(ren, p, p + dir * r * 1.4, 3, {220, 220, 210, 255})
        }
        if u.hp < u.maxhp * 0.98 { bar(ren, p - {0, r + 8}, 22, u.hp / u.maxhp, shade(c, 1.15)) }
    }
    // heroes
    for &h, i in v.heroes {
        if !hero_alive(&h) { continue }
        p := to_px(g, h.pos)
        c := TEAM_COL[h.team]
        r := 0.85 * PX
        if h.haste { circle(ren, p, r + 7, {150, 220, 255, 255}, 2) }
        if h.casting { circle(ren, p, r + 11, {255, 170, 70, 255}, 3) }
        disc(ren, p + {3, 5}, r, {14, 18, 14, 200})
        disc(ren, p, r + 2, i == v.me ? [4]u8{255, 236, 160, 255} : [4]u8{30, 30, 36, 255})
        disc(ren, p, r, shade(c, 1))
        dir := [2]f32{math.cos(h.face), math.sin(h.face)}
        disc(ren, p + dir * r * 0.55, r * 0.35, {250, 244, 230, 255})
        thick(ren, p + dir * r * 0.6, p + dir * r * 1.7, 4, {240, 210, 140, 255})
        bar(ren, p - {0, r + 14}, 52, h.hp / max(h.hpmax, 1), i == v.me ? [4]u8{120, 230, 90, 255} : shade(c, 1.2))
        if i == v.me { bar(ren, p - {0, r + 8}, 52, h.mana / max(h.manamax, 1), {90, 150, 255, 255}) }
    }
    // effects
    for f in v.fx {
        a, b := to_px(g, f.from), to_px(g, f.to)
        k := f.t / FX_LIFE[f.kind]
        c := TEAM_COL[f.team]
        switch f.kind {
        case .Shot: thick(ren, a, b, 2, shade(c, 1.5))
        case .Tower_Shot:
            thick(ren, a, b, 5, shade(c, 1.3))
            disc(ren, b, 8 * (1 - k) + 3, {255, 240, 200, 255})
        case .Flare:
            thick(ren, a, b, 5, {255, 170, 70, 255})
            disc(ren, b, 14 * (1 - k) + 4, {255, 220, 120, 255})
        case .Cinder:
            disc(ren, b, 3.5 * PX * (0.6 + 0.4 * k), {255, u8(150 - 90 * k), 60, 160})
            circle(ren, b, 3.5 * PX, {255, 200, 120, 255}, 3)
        case .Burst: circle(ren, b, (1 + 4 * k) * PX, {255, 230, 170, 255}, 4)
        case .Ward: circle(ren, b, (0.9 + 1.2 * k) * PX, {140, 240, 150, 255}, 3)
        }
    }
}

key :: proc(p: ^Session, a: string) -> string { return ve.input_action_key_text(&p.controls, a) }

draw_hud :: proc(g: ^Game, ren: ^SDL.Renderer) {
    p := &g.p
    v := view(p)
    ui := &g.ui
    ve.ui_hud_begin(ui)
    ve.ui_rect(ui, {0, 0, SW, 40}, {20, 20, 28, 235})
    ve.ui_text_scaled(ui, 14, 9, TITLE, INK, 1.6, SHADOW)
    ve.ui_text_scaled(ui, 280, 11, fmt.tprintf("%d:%02d", int(v.t) / 60, int(v.t) % 60), INK, 1.4, SHADOW)
    ve.ui_text_scaled(ui, 380, 11, fmt.tprintf("Blue %d", v.kills[0]), {120, 170, 255, 255}, 1.4, SHADOW)
    ve.ui_text_scaled(ui, 480, 11, fmt.tprintf("%d Red", v.kills[1]), {255, 130, 110, 255}, 1.4, SHADOW)
    ve.ui_text_scaled(ui, 600, 13, fmt.tprintf("Wave %d · next in %.0f s · towers blue %d red %d", v.wave, max(v.wave_t, 0), towers_standing(v, 0), towers_standing(v, 1)), DIM, 1.1, SHADOW)
    // the scoreboard
    sx, sy := f32(SW - 250), f32(48)
    ve.ui_rect(ui, {sx, sy, 240, 104}, {16, 14, 22, 200})
    for &h, i in v.heroes {
        c := TEAM_COL[h.team]
        col := ve.Ui_Color{c[0], c[1], c[2], 255}
        tag := i == v.me ? " (you)" : ""
        ve.ui_text_scaled(ui, sx + 10, sy + 8 + f32(i) * 23, fmt.tprintf("%s%s", HERO_NAME[i], tag), col, 1.05, SHADOW)
        ve.ui_text_scaled(ui, sx + 130, sy + 8 + f32(i) * 23, fmt.tprintf("L%d  %d/%d", h.level, h.kills, h.deaths), hero_alive(&h) ? INK : DIM, 1.05, SHADOW)
    }
    if v.me >= 0 {
        h := &v.heroes[v.me]
        // health, mana, level
        bx, by := f32(SW / 2 - 200), f32(SH - 132)
        ve.ui_rect(ui, {bx - 10, by - 10, 420, 140}, {16, 14, 22, 215})
        ve.ui_rect(ui, {bx, by, 400, 14}, {40, 20, 20, 255})
        ve.ui_rect(ui, {bx, by, 400 * clamp(h.hp / max(h.hpmax, 1), 0, 1), 14}, {110, 220, 90, 255})
        ve.ui_text_scaled(ui, bx + 150, by, fmt.tprintf("%.0f / %.0f", h.hp, h.hpmax), INK, 0.9, SHADOW)
        ve.ui_rect(ui, {bx, by + 18, 400, 10}, {20, 24, 48, 255})
        ve.ui_rect(ui, {bx, by + 18, 400 * clamp(h.mana / max(h.manamax, 1), 0, 1), 10}, {90, 140, 255, 255})
        ve.ui_rect(ui, {bx, by + 31, 400, 4}, {40, 36, 24, 255})
        if h.level < MAX_LEVEL { ve.ui_rect(ui, {bx, by + 31, 400 * f32(h.xp) / f32(xp_to_next(h.level)), 4}, {255, 214, 96, 255}) }
        names := [4]string{"Flare", "Ward", "Rush", "Cinderfall"}
        for k in 0 ..< 4 {
            x := bx + f32(k) * 102
            y := by + 42
            ready := hero_ready(h, k)
            ve.ui_rect(ui, {x, y, 94, 66}, ready ? ve.Ui_Color{60, 52, 40, 255} : ve.Ui_Color{34, 32, 36, 255})
            if h.cd[k] > 0 { ve.ui_rect(ui, {x, y, 94, 66 * h.cd[k]}, {10, 10, 14, 200}) }
            if h.mana < ABILITY_COST[k] { ve.ui_rect(ui, {x, y + 60, 94, 6}, {70, 90, 200, 255}) }
            ve.ui_text_scaled(ui, x + 6, y + 6, key(p, ABILITY_ACTIONS[k]), GOLD, 1.2, SHADOW)
            ve.ui_text_scaled(ui, x + 6, y + 32, names[k], ready ? INK : DIM, 0.95, SHADOW)
            ve.ui_text_scaled(ui, x + 60, y + 8, fmt.tprintf("%.0f", ABILITY_COST[k]), {140, 180, 255, 255}, 0.8)
        }
        ve.ui_text_scaled(ui, bx + 330, by - 30, fmt.tprintf("Level %d", h.level), GOLD, 1.2, SHADOW)
        if !hero_alive(h) {
            msg := fmt.tprintf("Respawning in %.0f s", max(h.dead_s, 0))
            ms := ve.ui_text_size(ui, msg, 2)
            ve.ui_text_scaled(ui, (SW - ms.x) / 2, SH * 0.3, msg, RED, 2, SHADOW)
        }
    }
    draw_minimap(g)
    help := fmt.tprintf("%s %s %s %s move · %s attack · %s pause · F3 network", key(p, "move_up"), key(p, "move_left"), key(p, "move_down"), key(p, "move_right"), key(p, "attack"), key(p, "pause"))
    ve.ui_text_scaled(ui, 14, SH - 24, help, DIM, 1.0, SHADOW)
    if p.flow.state == .Title && ve.game_menu_page(&p.menu) == .Title {
        line := "Online on 127.0.0.1: a listen server, you and a bot teammate as clients, two red bots"
        ls := ve.ui_text_size(ui, line, 1.3)
        ve.ui_text_scaled(ui, (SW - ls.x) / 2, SH * 0.2, line, {225, 230, 238, 255}, 1.3, SHADOW)
    }
    if net_stats_on { ve.net_overlay_draw(ui, online_overlay(p.o, 0), 14, 56, 1, "Network (your client)") }
    ve.ui_notices_draw(ui, &g.notices, .Top, {SW, SH}, 60, 2)
    ve.game_result_draw(&p.result, ui, {SW, SH}, 2)
    ve.game_menu_draw(&p.menu, ui, {SW, SH}, 2)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

draw_minimap :: proc(g: ^Game) {
    v := view(&g.p)
    ui := &g.ui
    S :: f32(190)
    x0, y0 := f32(SW - S - 12), f32(SH - S - 12)
    k := S / MAP
    ve.ui_rect(ui, {x0 - 4, y0 - 4, S + 8, S + 8}, {12, 12, 16, 230})
    ve.ui_rect(ui, {x0, y0, S, S}, {44, 76, 44, 255})
    for l in Lane {
        path := LANE_PATHS[l]
        for i in 1 ..< path.n {
            a, b := path.pts[i - 1], path.pts[i]
            for s in 0 ..= 24 {
                q := a + (b - a) * (f32(s) / 24)
                ve.ui_rect(ui, {x0 + q.x * k - 3, y0 + q.y * k - 3, 6, 6}, {130, 112, 80, 255})
            }
        }
    }
    for i in 0 ..< TOWERS {
        u := &v.units[i]
        c := TEAM_COL[u.team]
        sz := u.kind == .Nexus ? f32(10) : f32(7)
        col := u.hp > 0 ? ve.Ui_Color{c[0], c[1], c[2], 255} : ve.Ui_Color{80, 80, 80, 255}
        ve.ui_rect(ui, {x0 + u.pos.x * k - sz / 2, y0 + u.pos.y * k - sz / 2, sz, sz}, col)
    }
    for i in TOWERS ..< len(v.units) {
        u := &v.units[i]
        c := TEAM_COL[u.team]
        ve.ui_rect(ui, {x0 + u.pos.x * k - 1.5, y0 + u.pos.y * k - 1.5, 3, 3}, {c[0], c[1], c[2], 255})
    }
    for &h, i in v.heroes {
        if !hero_alive(&h) { continue }
        c := TEAM_COL[h.team]
        ve.ui_rect(ui, {x0 + h.pos.x * k - 4, y0 + h.pos.y * k - 4, 8, 8}, i == v.me ? ve.Ui_Color{255, 236, 160, 255} : ve.Ui_Color{c[0], c[1], c[2], 255})
    }
    hw, hh := f32(SW) / 2 / PX, f32(SH) / 2 / PX
    cx, cy := x0 + (g.cam.x - hw) * k, y0 + (g.cam.y - hh) * k
    for e in ([4][4]f32{{cx, cy, 2 * hw * k, 1}, {cx, cy + 2 * hh * k, 2 * hw * k, 1}, {cx, cy, 1, 2 * hh * k}, {cx + 2 * hw * k, cy, 1, 2 * hh * k}}) {
        ve.ui_rect(ui, {max(e[0], x0), max(e[1], y0), min(e[2], S), min(e[3], S)}, {255, 255, 255, 200})
    }
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    camera_follow(g)
    ve.post2d_begin(&g.post, ren, SW, SH)
    draw_map(g, ren)
    draw_units(g, ren)
    ve.post2d_end(&g.post, ren)
    draw_hud(g, ren)
}

// A bot drives client 0 for the shots.
shot_step :: proc(p: ^Session, br: ^Brain, skill: Skill) {
    v := view(p)
    in_: Hero_Input
    if v.me >= 0 { in_ = brain_input(v, v.me, br, skill) }
    online_step(p.o, in_)
    free_all(context.temp_allocator)
}

shot_busy :: proc(v: ^World) -> bool {
    h := &v.heroes[v.me]
    if !hero_alive(h) || h.hp < h.hpmax * 0.5 || len(v.fx) < 3 { return false }
    n := 0
    for i in TOWERS ..< len(v.units) { if dist(v.units[i].pos, h.pos) < 12 { n += 1 } }
    return n >= 6
}

// One frame without a window. at: seconds of a match the good pilot plays
// (then on until its hero stands); shot_menu a menu page over it (title:
// twenty seconds under the Title menu); outcome the result screen after the
// first match the good pilot wins (win) or the bad pilot's (lose).
render_shot :: proc(path: string, seed: u64, at: f32, shot_menu: int, outcome: ve.Game_Outcome) -> bool {
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    defer ve.ui_draw_sdl_release()
    g := new(Game)
    defer free(g)
    defer game_teardown(g)
    if !game_setup(g, seed, false) { return false }
    p := &g.p
    br: Brain
    if shot_menu == int(ve.Game_Menu_Page.Title) {
        for p.o.tick < 20 * HZ { shot_step(p, &br, .Good) }
    } else if outcome != .None {
        ve.game_menu_close(&p.menu)
        for game in 0 ..< 4 {
            session_new_round(p)
            br = {}
            for !view(p).over && p.o.tick < 1_000_000 { shot_step(p, &br, outcome == .Win ? .Good : .Idle) }
            v := view(p)
            if outcome == .Lose || (v.me >= 0 && v.winner == int(v.heroes[v.me].team)) { break }
            _ = game
        }
        if !view(p).over { return false }
        session_finish(p)
    } else {
        ve.game_menu_close(&p.menu)
        session_new_round(p)
        start := p.o.tick
        for p.o.tick - start < int(at * HZ) && !view(p).over { shot_step(p, &br, .Good) }
        // never a fallen hero: on until it stands, healthy, in a fight (minions
        // around, shots in the air)
        for k := 0; k < 150 * HZ && !view(p).over; k += 1 {
            v := view(p)
            if v.me >= 0 && shot_busy(v) { break }
            shot_step(p, &br, .Good)
        }
        if view(p).over { return false }
        if shot_menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(shot_menu)) }
    }
    g.last_log = len(view(p).log)
    for _ in 0 ..< 10 { tick(g, 1.0 / 60) }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
