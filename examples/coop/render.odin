package coop

// Window, drawing and HUD on the SDL 2D renderer: the whole yard on screen
// (flagstones, the wall and its four gates, the lantern and its glow), the
// creatures with health bars, the acid in the air with the circle where it
// lands, the players with their names, health, dash and down / revive
// rings, the effects (tracers, splashes, bursts), and the HUD (the wave,
// the clock, the lantern's health, creatures left, the team board, your
// health and dash, the network panel on F3). Shots draw the same frame onto
// a software renderer over an SDL surface: no window.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

SW, SH :: 1280, 720
PX :: f32(20) // pixels per yard unit
TOP :: f32(40) // the HUD bar

INK :: ve.Ui_Color{240, 236, 222, 255}
DIM :: ve.Ui_Color{170, 166, 156, 255}
GOLD :: ve.Ui_Color{255, 214, 96, 255}
RED :: ve.Ui_Color{255, 120, 100, 255}
SHADOW :: ve.Ui_Color{0, 0, 0, 200}
PLAYER_COL := [MAX_PLAYERS][3]u8{{96, 200, 255}, {130, 230, 120}, {240, 150, 255}, {255, 190, 90}}
ENEMY_COL := [Enemy_Kind][3]u8{.Crawler = {200, 70, 60}, .Brute = {150, 60, 120}, .Spitter = {110, 170, 50}}

Game :: struct {
    e:        ^ve.Engine,
    p:        Session,
    ui:       ve.Ui,
    time:     f32,
    notices:  ve.Ui_Notices,
    post:     ve.Post2D,
    last_log: int,
    couch:    bool,
    ok:       bool,
}

run_window :: proc(seed: u64, couch: bool) {
    g := new(Game)
    config := ve.EngineConfig{title = TITLE, width = SW, height = SH, target_fps = 60, app_id = "coop"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    g.p.seed = seed
    g.couch = couch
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
    g.ok = session_init(&g.p, seed, load_settings, mixer, window, g.couch)
    ve.ui_init(&g.ui)
    g.post.settings, _ = ve.post2d_from_look_name("neutral_day")
    g.post.settings.bloom_threshold = max(g.post.settings.bloom_threshold, 0.75)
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
circle :: proc(ren: ^SDL.Renderer, c: [2]f32, r: f32, col: [4]u8, width: int = 1, frac: f32 = 1) {
    SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], col[3])
    N :: 48
    n := int(f32(N) * clamp(frac, 0, 1))
    for k in 0 ..< width {
        rr := r - f32(k)
        for i in 0 ..< n {
            a0 := f32(i) / N * math.TAU - math.PI / 2
            a1 := f32(i + 1) / N * math.TAU - math.PI / 2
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

to_px :: proc(p: [2]f32) -> [2]f32 { return {p.x * PX, TOP + p.y * PX} }

bar :: proc(ren: ^SDL.Renderer, c: [2]f32, w: f32, f: f32, col: [4]u8) {
    rect(ren, c.x - w / 2 - 1, c.y - 1, w + 2, 6, {16, 12, 14, 230})
    rect(ren, c.x - w / 2, c.y, w * clamp(f, 0, 1), 4, col)
}

draw_yard :: proc(g: ^Game, ren: ^SDL.Renderer) {
    v := view(&g.p)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    SDL.SetRenderDrawColor(ren, 20, 18, 26, 255)
    SDL.RenderClear(ren)
    // flagstones
    for ty in 0 ..< int(MAP_H / 2) {
        for tx in 0 ..< int(MAP_W / 2) {
            o := to_px({f32(tx * 2), f32(ty * 2)})
            f := 0.82 + 0.2 * speck({tx, ty}, 1)
            rect(ren, o.x, o.y, 2 * PX, 2 * PX, shade({74, 70, 84}, f))
            rect(ren, o.x, o.y, 2 * PX, 1, {40, 38, 48, 255})
            rect(ren, o.x, o.y, 1, 2 * PX, {40, 38, 48, 255})
            if speck({tx, ty}, 2) > 0.8 { disc(ren, o + {8 + 22 * speck({tx, ty}, 3), 8 + 22 * speck({tx, ty}, 4)}, 3, {60, 92, 56, 255}) }
        }
    }
    // the lantern's light on the stones
    lp := to_px(LANTERN)
    glow := clamp(v.lantern / LANTERN_HP, 0, 1)
    for k in 0 ..< 6 {
        r := (8 - f32(k) * 1.2) * PX
        disc(ren, lp, r, {255, 190, 100, u8(6 + 3 * f32(k) * glow)})
    }
    // the wall and its gates
    wall := [4]u8{58, 52, 62, 255}
    rect(ren, 0, TOP, SW, PX * 0.8, wall)
    rect(ren, 0, f32(SH) - PX * 0.8, SW, PX * 0.8, wall)
    rect(ren, 0, TOP, PX * 0.8, MAP_H * PX, wall)
    rect(ren, f32(SW) - PX * 0.8, TOP, PX * 0.8, MAP_H * PX, wall)
    for gp, i in GATES {
        p := to_px(gp)
        open := i < SEATS
        col := open ? [4]u8{30, 14, 18, 255} : [4]u8{70, 64, 74, 255}
        if i % 2 == 0 { rect(ren, p.x - PX * 0.8, p.y - 2 * PX, PX * 1.6, 4 * PX, col) } else { rect(ren, p.x - 2 * PX, p.y - PX * 0.8, 4 * PX, PX * 1.6, col) }
        if open {
            c := PLAYER_COL[i]
            disc(ren, to_px(guard_point(i)), 0.9 * PX, shade(c, 0.5, 90))
        }
    }
    // the lantern
    disc(ren, lp + {4, 6}, 1.6 * PX, {14, 12, 18, 200})
    disc(ren, lp, 1.6 * PX, {92, 80, 60, 255})
    disc(ren, lp, 1.1 * PX, {255, u8(150 + 80 * glow), u8(60 + 60 * glow), 255})
    disc(ren, lp - {5, 6}, 0.4 * PX, {255, 250, 220, 255})
    bar(ren, lp - {0, 2.3 * PX}, 80, v.lantern / LANTERN_HP, {255, 200, 90, 255})
}

draw_actors :: proc(g: ^Game, ren: ^SDL.Renderer) {
    v := view(&g.p)
    // acid in the air: where it lands
    for l in v.lobs {
        p := to_px(l.at)
        k := 1 - l.t / LOB_TIME
        disc(ren, p, LOB_R * PX * k, {140, 220, 60, 70})
        circle(ren, p, LOB_R * PX, {170, 240, 80, 255}, 2)
    }
    // creatures
    for &e in v.enemies {
        p := to_px(e.pos)
        c := ENEMY_COL[e.kind]
        r := ENEMIES[e.kind].radius * PX
        disc(ren, p + {2, 4}, r, {10, 8, 12, 180})
        disc(ren, p, r, shade(c, 1))
        dir := [2]f32{math.cos(e.face), math.sin(e.face)}
        switch e.kind {
        case .Crawler:
            for s in ([2]f32{-0.6, 0.6}) {
                side := [2]f32{-dir.y, dir.x} * s
                thick(ren, p + side * r, p + (side + dir) * r * 1.3, 2, shade(c, 0.6))
            }
        case .Brute: disc(ren, p + dir * r * 0.5, r * 0.45, shade(c, 0.6))
        case .Spitter: disc(ren, p + dir * r * 0.55, r * 0.35, {200, 255, 120, 255})
        }
        disc(ren, p + dir * r * 0.4 + {-dir.y, dir.x} * r * 0.3, 2, {255, 240, 180, 255})
        disc(ren, p + dir * r * 0.4 - {-dir.y, dir.x} * r * 0.3, 2, {255, 240, 180, 255})
        if e.hp < e.maxhp * 0.98 { bar(ren, p - {0, r + 8}, 26, e.hp / e.maxhp, shade(c, 1.4)) }
    }
    // players
    for &pl, i in v.players[:SEATS] {
        if pl.dead { continue }
        p := to_px(pl.pos)
        c := PLAYER_COL[i]
        r := 0.7 * PX
        if pl.down {
            disc(ren, p, r, shade(c, 0.45))
            thick(ren, p - {r, 0}, p + {r, 0}, 3, {30, 20, 24, 255})
            circle(ren, p, REVIVE_R * PX, {255, 255, 255, 90})
            circle(ren, p, r + 8, {255, 90, 80, 255}, 3, pl.bleed / BLEED_TIME)
            if pl.revive > 0 { circle(ren, p, r + 13, {120, 255, 140, 255}, 3, pl.revive / REVIVE_TIME) }
            continue
        }
        if pl.dash_t > 0 { thick(ren, p - [2]f32{math.cos(pl.face), math.sin(pl.face)} * 2.2 * PX, p, 2 * r, shade(c, 0.8, 90)) }
        disc(ren, p + {3, 5}, r, {10, 8, 12, 200})
        disc(ren, p, r + 2, i == v.me ? [4]u8{255, 240, 170, 255} : [4]u8{24, 22, 30, 255})
        disc(ren, p, r, shade(c, 1))
        dir := [2]f32{math.cos(pl.face), math.sin(pl.face)}
        thick(ren, p + dir * r * 0.4, p + dir * r * 1.7, 5, {220, 220, 230, 255})
        bar(ren, p - {0, r + 12}, 40, pl.hp / PLAYER_HP, i == v.me ? [4]u8{120, 230, 90, 255} : shade(c, 1.1))
    }
    // effects
    for f in v.fx {
        a, b := to_px(f.from), to_px(f.to)
        k := f.t / FX_LIFE[f.kind]
        switch f.kind {
        case .Tracer: thick(ren, a, b, 2, {255, 240, 170, 255})
        case .Splash: disc(ren, b, LOB_R * PX * (0.7 + 0.3 * k), {150, 230, 60, u8(170 * (1 - k))})
        case .Burst: circle(ren, b, (0.5 + 1.2 * k) * PX, {255, 200, 150, 255}, 3)
        case .Revive: circle(ren, b, (0.8 + 2 * k) * PX, {140, 255, 150, 255}, 4)
        }
    }
}

key :: proc(p: ^Session, a: string) -> string { return ve.input_action_key_text(&p.controls, a) }

draw_hud :: proc(g: ^Game, ren: ^SDL.Renderer) {
    p := &g.p
    v := view(p)
    ui := &g.ui
    ve.ui_hud_begin(ui)
    // the names over the players
    for &pl, i in v.players[:SEATS] {
        if pl.dead { continue }
        q := to_px(pl.pos)
        name := i == v.me ? "You" : PLAYER_NAME[i]
        ns := ve.ui_text_size(ui, name, 0.9)
        c := PLAYER_COL[i]
        ve.ui_text_scaled(ui, q.x - ns.x / 2, q.y + 0.7 * PX + 4, name, {c[0], c[1], c[2], 255}, 0.9, SHADOW)
    }
    ve.ui_rect(ui, {0, 0, SW, TOP}, {20, 18, 28, 240})
    ve.ui_text_scaled(ui, 14, 9, TITLE, INK, 1.6, SHADOW)
    wave := v.wave > 0 ? fmt.tprintf("Wave %d / %d", v.wave, WAVES) : "Get ready"
    ve.ui_text_scaled(ui, 260, 11, wave, GOLD, 1.4, SHADOW)
    ve.ui_text_scaled(ui, 420, 11, fmt.tprintf("%d:%02d", int(v.t) / 60, int(v.t) % 60), INK, 1.4, SHADOW)
    ve.ui_text_scaled(ui, 510, 13, "Lantern", DIM, 1.1, SHADOW)
    ve.ui_rect(ui, {590, 14, 220, 14}, {50, 36, 20, 255})
    ve.ui_rect(ui, {590, 14, 220 * clamp(v.lantern / LANTERN_HP, 0, 1), 14}, {255, 196, 80, 255})
    ve.ui_text_scaled(ui, 660, 13, fmt.tprintf("%.0f", v.lantern), INK, 0.9, SHADOW)
    nxt := v.break_t > 0 && v.wave < WAVES ? fmt.tprintf("next wave in %.0f s", v.break_t) : fmt.tprintf("%d creatures left", v.left)
    ve.ui_text_scaled(ui, 830, 13, nxt, DIM, 1.1, SHADOW)
    // the team board
    bx, by := f32(SW - 270), f32(TOP + 22)
    ve.ui_rect(ui, {bx, by, 252, 26 + 22 * SEATS}, {16, 14, 22, 205})
    ve.ui_text_scaled(ui, bx + 10, by + 4, "Team", DIM, 0.85, SHADOW)
    for h, k in ([3]string{"kills", "downs", "revives"}) { ve.ui_text_scaled(ui, bx + 140 + f32(k) * 38, by + 4, h, DIM, 0.75, SHADOW) }
    for &pl, i in v.players[:SEATS] {
        c := PLAYER_COL[i]
        y := by + 22 + f32(i) * 22
        tag := i == v.me ? " (you)" : ""
        state := pl.down ? " down" : (pl.dead ? " out" : "")
        ve.ui_text_scaled(ui, bx + 10, y, fmt.tprintf("%s%s%s", PLAYER_NAME[i], tag, state), {c[0], c[1], c[2], 255}, 0.95, SHADOW)
        for n, k in ([3]int{pl.kills, pl.downs, pl.revives}) { ve.ui_text_scaled(ui, bx + 144 + f32(k) * 38, y, fmt.tprintf("%d", n), player_up(&pl) ? INK : DIM, 0.95, SHADOW) }
    }
    if v.me >= 0 && !p.result.open {
        me := &v.players[v.me]
        hx, hy := f32(24), f32(SH - 58)
        ve.ui_rect(ui, {hx - 10, hy - 10, 330, 52}, {16, 14, 22, 215})
        ve.ui_rect(ui, {hx, hy, 310, 14}, {40, 20, 20, 255})
        ve.ui_rect(ui, {hx, hy, 310 * clamp(me.hp / PLAYER_HP, 0, 1), 14}, {110, 220, 90, 255})
        ve.ui_text_scaled(ui, hx + 120, hy, fmt.tprintf("%.0f / %.0f", me.hp, PLAYER_HP), INK, 0.9, SHADOW)
        ready := me.dash_cd <= 0
        ve.ui_rect(ui, {hx, hy + 20, 310, 8}, {30, 30, 44, 255})
        ve.ui_rect(ui, {hx, hy + 20, 310 * (1 - me.dash_cd / DASH_COOL), 8}, ready ? ve.Ui_Color{120, 200, 255, 255} : ve.Ui_Color{70, 100, 140, 255})
        if me.down {
            msg := fmt.tprintf("You are down: a teammate can revive you (%.0f s)", me.bleed)
            ms := ve.ui_text_size(ui, msg, 1.8)
            ve.ui_text_scaled(ui, (SW - ms.x) / 2, SH * 0.28, msg, RED, 1.8, SHADOW)
        } else if me.dead {
            msg := "You bled out: back at the next wave"
            ms := ve.ui_text_size(ui, msg, 1.8)
            ve.ui_text_scaled(ui, (SW - ms.x) / 2, SH * 0.28, msg, RED, 1.8, SHADOW)
        }
    }
    help := fmt.tprintf("%s %s %s %s move · %s shoot · %s dash · %s pause · F3 network", key(p, "move_up"), key(p, "move_left"), key(p, "move_down"), key(p, "move_right"), key(p, "shoot"), key(p, "dash"), key(p, "pause"))
    ve.ui_text_scaled(ui, 360, SH - 26, help, DIM, 1.0, SHADOW)
    if p.flow.state == .Title && ve.game_menu_page(&p.menu) == .Title {
        line := p.couch ? "Online on 127.0.0.1: a listen server, you, a second local player and a bot client, one team" : "Online on 127.0.0.1: a listen server, you and two bot clients, one team against ten waves"
        ls := ve.ui_text_size(ui, line, 1.3)
        ve.ui_text_scaled(ui, (SW - ls.x) / 2, SH * 0.2, line, {225, 230, 238, 255}, 1.3, SHADOW)
    }
    if net_stats_on { ve.net_overlay_draw(ui, online_overlay(p.o, 0), 14, 56, 1, "Network (your client)") }
    ve.ui_notices_draw(ui, &g.notices, .Top, {SW, SH}, 60, 2)
    ve.game_result_draw(&p.result, ui, {SW, SH}, 2)
    ve.game_menu_draw(&p.menu, ui, {SW, SH}, 2)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    ve.post2d_begin(&g.post, ren, SW, SH)
    draw_yard(g, ren)
    draw_actors(g, ren)
    ve.post2d_end(&g.post, ren)
    draw_hud(g, ren)
}

// A bot drives client 0 for the shots.
shot_step :: proc(p: ^Session, br: ^Brain, skill: Skill) {
    v := view(p)
    ins: [SEATS]Player_Input
    if v.me >= 0 { ins[0] = brain_input(v, v.me, br, skill) }
    online_step(p.o, ins)
    free_all(context.temp_allocator)
}

shot_busy :: proc(v: ^World) -> bool {
    me := &v.players[v.me]
    if !player_up(me) || me.hp < PLAYER_HP * 0.5 || v.break_t > 0 || len(v.fx) < 3 { return false }
    for &q in v.players[:SEATS] { if !player_up(&q) { return false } }
    return len(v.enemies) >= 8
}

// One frame without a window. at: seconds of a match the good pilot plays
// (then on until the whole team stands in a fight); shot_menu a menu page
// over it (title: twenty seconds under the Title menu); outcome the result
// screen after the first match the good pilot wins (win) or the bad
// pilot's (lose).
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
            if outcome == .Lose || view(p).won { break }
            _ = game
        }
        if !view(p).over { return false }
        session_finish(p)
    } else {
        ve.game_menu_close(&p.menu)
        session_new_round(p)
        start := p.o.tick
        for p.o.tick - start < int(at * HZ) && !view(p).over { shot_step(p, &br, .Good) }
        // never a fallen player: on until the whole team stands in a fight
        for k := 0; k < 300 * HZ && !view(p).over; k += 1 {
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
