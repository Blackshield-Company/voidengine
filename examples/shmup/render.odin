package shmup

// Window, input, drawing and HUD on the SDL 2D renderer. Shots draw the same
// frame onto a software renderer over an SDL surface: no window at all.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

SCALE :: 2 // window pixels per view pixel

CYAN :: [3]u8{60, 230, 255}
MAGENTA :: [3]u8{255, 60, 200}
AMBER :: [3]u8{255, 176, 50}
LIME :: [3]u8{120, 255, 140}
RED :: [3]u8{255, 70, 70}

Game :: struct {
    e:       ^ve.Engine,
    p:       Session,
    ui:      ve.Ui,
    time:    f32,
    trauma:  f32,
    flash:   f32, // bomb flash
    post:    ve.Post2D,
    sparks:  ve.ParticleEmitter,
    burst:   ve.ParticleEmitter,
    notices: ve.Ui_Notices,
    boss_bar: ve.Ui_Bar_Ghost,
}

run_window :: proc(seed: u64) {
    g := new(Game)
    config := ve.EngineConfig{title = TITLE, width = VIEW_W * SCALE, height = VIEW_H * SCALE, target_fps = 60, app_id = "shmup"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    g.p.seed = seed
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = game_update, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

game_setup :: proc(g: ^Game, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    session_init(&g.p, seed, load_settings, mixer, window)
    ve.ui_init(&g.ui)
    g.post.settings, _ = ve.post2d_from_look_name("neon_night")
    g.sparks = ve.particle_preset_sparks(512, 0.7)
    g.burst = ve.particle_preset_sparks(768, 1.1)
    g.burst.color_start = {255, 220, 150, 255}
    g.burst.color_end = {255, 60, 30, 0}
    g.burst.lifetime_max = 0.6
    ve.particle_emitter_seed(&g.sparks, seed)
    ve.particle_emitter_seed(&g.burst, seed + 7)
    g.boss_bar = ve.ui_bar_ghost_make(1)
}

game_teardown :: proc(g: ^Game) {
    ve.post2d_destroy(&g.post)
    ve.particle_emitter_destroy(&g.sparks)
    ve.particle_emitter_destroy(&g.burst)
    ve.ui_destroy(&g.ui)
    session_destroy(&g.p)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    SDL.RenderSetLogicalSize(e.renderer, VIEW_W, VIEW_H)
    sound_init(e) // audio.odin
    game_setup(g, g.p.seed, true, &sfx.mixer, e.window)
}

game_update :: proc(e: ^ve.Engine, dt: f64) {
    g := cast(^Game)e.user_data
    fr := session_update(&g.p, &e.input, e.window)
    if fr.click || fr.stepped { ve.audio_mixer_apply(sfx.audio, &sfx.mixer) } // volumes follow the Settings page
    if g.p.quit { e.running = false }
    if fr.stepped { react(g) }
    sound_step(&g.p.sim, fr, STEP) // audio.odin
    tick(g, STEP)
}

tick :: proc(g: ^Game, dt: f32) {
    g.time += dt
    ve.ui_notices_tick(&g.notices, dt)
    ve.particle_emitter_step(&g.sparks, dt)
    ve.particle_emitter_step(&g.burst, dt)
    g.trauma = max(g.trauma - dt * 1.6, 0)
    g.flash = max(g.flash - dt * 2.5, 0)
    ve.ui_bar_ghost_update(&g.boss_bar, boss_fraction(&g.p.sim), dt)
}

// Effects for what happened this step.
react :: proc(g: ^Game) {
    s := &g.p.sim
    for p in s.sparks { ve.particle_burst_dir(&g.sparks, p, 4, math.PI / 2, 2.4) }
    for p in s.blasts { ve.particle_burst(&g.burst, p, 26) }
    if .Enemy_Down in s.events { g.trauma = min(g.trauma + 0.12, 1) }
    if .Player_Hit in s.events { g.trauma = min(g.trauma + 0.6, 1) }
    if .Bomb in s.events { g.flash = 1; g.trauma = min(g.trauma + 0.5, 1) }
    if .Wave in s.events && s.wave < len(WAVES) { ve.ui_notice_push(&g.notices, fmt.tprintf("Wave %d", s.wave + 1), 2) }
    if .Wave in s.events && s.hell_on { ve.ui_notice_push(&g.notices, PHASES[s.hell.phase].name, 2) }
    if .Boss in s.events { ve.ui_notice_push(&g.notices, "Warning: dreadnought", 2.5) }
    if .Boss_Down in s.events {
        b := s.enemies[s.boss].pos
        for k in 0 ..< 6 { ve.particle_burst(&g.burst, b + {f32(k * 9 - 22), f32((k * 7) % 5 * 6 - 12)}, 40) }
        g.trauma = 1
    }
    if s.steps == 1 { ve.ui_notice_push(&g.notices, s.hell_on ? PHASES[0].name : "Wave 1", 2) }
}

fill :: proc(ren: ^SDL.Renderer, x, y, w, h: f32, c: [3]u8, a: u8 = 255) {
    SDL.SetRenderDrawColor(ren, c.r, c.g, c.b, a)
    r := SDL.FRect{x, y, w, h}
    SDL.RenderFillRectF(ren, &r)
}

disc :: proc(ren: ^SDL.Renderer, cx, cy, r: f32, c: [3]u8, a: u8 = 255) {
    SDL.SetRenderDrawColor(ren, c.r, c.g, c.b, a)
    for dy := -r; dy <= r; dy += 1 {
        hw := math.sqrt(max(r * r - dy * dy, 0))
        rr := SDL.FRect{cx - hw, cy + dy, 2 * hw, 1}
        SDL.RenderFillRectF(ren, &rr)
    }
}

// A filled triangle, one span per row.
tri :: proc(ren: ^SDL.Renderer, a, b, c: [2]f32, col: [3]u8, alpha: u8 = 255) {
    SDL.SetRenderDrawColor(ren, col.r, col.g, col.b, alpha)
    y0 := math.floor(min(a.y, b.y, c.y))
    y1 := math.ceil(max(a.y, b.y, c.y))
    edges := [3][2][2]f32{{a, b}, {b, c}, {c, a}}
    for y := y0; y <= y1; y += 1 {
        yc := y + 0.5
        lo, hi := f32(1e9), f32(-1e9)
        for e in edges {
            p, q := e[0], e[1]
            if (p.y <= yc) == (q.y <= yc) { continue }
            x := p.x + (yc - p.y) / (q.y - p.y) * (q.x - p.x)
            lo, hi = min(lo, x), max(hi, x)
        }
        if hi > lo {
            r := SDL.FRect{lo, y, hi - lo, 1}
            SDL.RenderFillRectF(ren, &r)
        }
    }
}

draw_ship :: proc(ren: ^SDL.Renderer, p: [2]f32, t: f32, weapon: int) {
    flame := 5 + math.sin(t * 40) * 2
    tri(ren, p + {-4, 8}, p + {4, 8}, p + {0, 8 + flame}, AMBER)
    tri(ren, p + {0, -12}, p + {-11, 9}, p + {11, 9}, CYAN)
    tri(ren, p + {0, -6}, p + {-6, 7}, p + {6, 7}, {12, 40, 60})
    if weapon >= 2 { fill(ren, p.x - 11, p.y + 1, 2, 7, LIME); fill(ren, p.x + 9, p.y + 1, 2, 7, LIME) }
    disc(ren, p.x, p.y - 1, 2, {230, 255, 255})
}

draw_enemy :: proc(ren: ^SDL.Renderer, e: ^Enemy, t: f32) {
    p := e.pos
    col: [3]u8
    switch e.kind {
    case .Straight: col = RED
    case .Sine: col = AMBER
    case .Dive: col = MAGENTA
    case .Zigzag: col = LIME
    case .Turret: col = {170, 120, 255}
    case .Boss: col = {255, 90, 120}
    }
    if e.flash > 0 { // a hit: halfway to white (the boss is hit all the time)
        col = {u8((int(col.r) + 255) / 2), u8((int(col.g) + 255) / 2), u8((int(col.b) + 255) / 2)}
    }
    switch e.kind {
    case .Straight:
        tri(ren, p + {-10, -8}, p + {10, -8}, p + {0, 10}, col)
        tri(ren, p + {-5, -6}, p + {5, -6}, p + {0, 4}, {40, 10, 14})
    case .Sine:
        tri(ren, p + {0, -10}, p + {-10, 0}, p + {10, 0}, col)
        tri(ren, p + {0, 10}, p + {-10, 0}, p + {10, 0}, col)
        disc(ren, p.x, p.y, 3, {50, 25, 0})
    case .Dive:
        tri(ren, p + {-9, -9}, p + {9, -9}, p + {0, 11}, col)
        fill(ren, p.x - 12, p.y - 9, 24, 3, col)
    case .Zigzag:
        tri(ren, p + {-9, -8}, p + {0, 2}, p + {-9, 8}, col)
        tri(ren, p + {9, -8}, p + {0, 2}, p + {9, 8}, col)
    case .Turret:
        disc(ren, p.x, p.y, 12, col)
        disc(ren, p.x, p.y, 8, {30, 20, 50})
        disc(ren, p.x, p.y + 4, 3, {255, 220, 255})
    case .Boss:
        tri(ren, p + {-46, -14}, p + {46, -14}, p + {0, 30}, col)
        fill(ren, p.x - 30, p.y - 22, 60, 14, col)
        tri(ren, p + {-46, -14}, p + {-30, -14}, p + {-34, 18}, {200, 60, 90})
        tri(ren, p + {46, -14}, p + {30, -14}, p + {34, 18}, {200, 60, 90})
        pulse := u8(160 + 90 * math.sin(t * 6) * 0.5)
        disc(ren, p.x, p.y - 4, 8, {255, pulse, 120})
        disc(ren, p.x - 26, p.y + 8, 3, {255, 230, 200})
        disc(ren, p.x + 26, p.y + 8, 3, {255, 230, 200})
    }
}

// A deterministic star field scrolled by time (three depths).
draw_stars :: proc(ren: ^SDL.Renderer, t: f32) {
    for i in 0 ..< 90 {
        h := u32(i) * 2654435761
        x := f32(h % VIEW_W)
        depth := f32(i % 3 + 1)
        y := math.mod(f32((h >> 12) % VIEW_H) + t * 18 * depth * depth, VIEW_H)
        b := u8(45 + 35 * depth) // below the bloom threshold: stars stay points
        fill(ren, x, y, depth > 2 ? 2 : 1, depth > 2 ? 2 : 1, {b, b, u8(min(int(b) + 40, 255))})
    }
}

draw_world :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.p.sim
    k := g.trauma * g.trauma * 5
    o := [2]f32{math.round(math.sin(g.time * 53) * k), math.round(math.cos(g.time * 41) * k)}
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    fill(ren, 0, 0, VIEW_W, VIEW_H, {5, 6, 16})
    draw_stars(ren, g.time)
    // pickups
    for &p in s.pickups {
        if !p.alive { continue }
        c := p.kind == .Power ? LIME : AMBER
        disc(ren, p.pos.x - o.x, p.pos.y - o.y, 7, c)
        disc(ren, p.pos.x - o.x, p.pos.y - o.y, 5, {10, 20, 14})
        fill(ren, p.pos.x - 2 - o.x, p.pos.y - 2 - o.y, 4, 4, c)
    }
    for &e in s.enemies {
        if !e.alive { continue }
        q := e
        q.pos -= o
        draw_enemy(ren, &q, g.time)
    }
    blink := s.invuln > 0 && int(g.time * 16) % 2 == 0
    if !s.lost && !blink { draw_ship(ren, s.pos - o, g.time, s.weapon) }
    for &b in s.bullets {
        if !b.alive { continue }
        if b.team == 0 {
            fill(ren, b.pos.x - 1 - o.x, b.pos.y - 5 - o.y, 2, 8, {200, 255, 255})
        } else {
            disc(ren, b.pos.x - o.x, b.pos.y - o.y, 3, {255, 120, 200})
            disc(ren, b.pos.x - o.x, b.pos.y - o.y, 1.5, {255, 240, 250})
        }
    }
    if s.hell_on {
        HELL_COLORS := [4][3]u8{{255, 110, 200}, {120, 200, 255}, {255, 200, 90}, {170, 255, 150}}
        for &b in s.hell.bullets {
            if !b.alive { continue }
            c := HELL_COLORS[b.color & 3]
            disc(ren, b.pos.x - o.x, b.pos.y - o.y, b.r + 0.8, c)
            disc(ren, b.pos.x - o.x, b.pos.y - o.y, b.r * 0.5, {255, 250, 255})
        }
        if !s.lost && !blink { // the hurtbox, as bullet-hell players expect to see it
            disc(ren, s.pos.x - o.x, s.pos.y - o.y, SHIP_HIT_R + 1, {255, 255, 255})
            disc(ren, s.pos.x - o.x, s.pos.y - o.y, SHIP_HIT_R, {255, 60, 120})
        }
    }
    ve.particle_emitter_draw(&g.burst, ren, o)
    ve.particle_emitter_draw(&g.sparks, ren, o)
    if g.flash > 0 { fill(ren, 0, 0, VIEW_W, VIEW_H, {255, 240, 220}, u8(g.flash * 150)) }
}

draw_hud :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.p.sim
    ui := &g.ui
    INK :: ve.Ui_Color{226, 244, 255, 255}
    DIM :: ve.Ui_Color{150, 180, 200, 230}
    SH :: ve.Ui_Color{0, 0, 0, 190}
    ve.ui_hud_begin(ui)
    playing := g.p.flow.state == .Play || g.p.flow.state == .Result
    if playing {
        ve.ui_text_scaled(ui, 6, 5, fmt.tprintf("%07d", s.score), INK, 1.2, SH)
        hi := fmt.tprintf("HI %07d", max(g.p.hi_score, s.score))
        hs := ve.ui_text_size(ui, hi, 0.8)
        ve.ui_text_scaled(ui, (VIEW_W - hs.x) / 2, 7, hi, DIM, 0.8, SH)
        wt := s.wave >= len(WAVES) ? "BOSS" : fmt.tprintf("WAVE %d/%d", s.wave + 1, len(WAVES))
        if s.hell_on { wt = fmt.tprintf("%d/%d %s", s.hell.phase + 1, len(PHASES), PHASES[s.hell.phase].name) }
        ws := ve.ui_text_size(ui, wt, 1)
        ve.ui_text_scaled(ui, VIEW_W - ws.x - 6, 6, wt, INK, 1, SH)
        if s.boss >= 0 && s.enemies[s.boss].alive {
            ve.ui_bar(ui, {40, 24, VIEW_W - 80, 7}, boss_fraction(s), g.boss_bar.value)
        }
        // lives, bombs, weapon along the bottom
        for i in 0 ..< max(s.lives, 0) { ve.ui_rect(ui, {6 + f32(i) * 12, VIEW_H - 14, 8, 8}, {60, 230, 255, 255}) }
        bt := fmt.tprintf("BOMB %d", s.bombs)
        ve.ui_text_scaled(ui, max(52, 10 + f32(max(s.lives, 0)) * 12), VIEW_H - 16, bt, {255, 190, 90, 255}, 0.9, SH)
        pw := s.hell_on ? fmt.tprintf("GRAZE %d", s.hell.graze) : fmt.tprintf("POWER %d", s.weapon)
        ps := ve.ui_text_size(ui, pw, 0.9)
        ve.ui_text_scaled(ui, VIEW_W - ps.x - 6, VIEW_H - 16, pw, {140, 255, 160, 255}, 0.9, SH)
        ve.ui_notices_draw(ui, &g.notices, .Top, {VIEW_W, VIEW_H}, 60, 1.5)
    }
    if g.p.flow.state == .Title && !g.p.result.open {
        // the attract line under the menu: the keys, from the action map
        key :: proc(g: ^Game, a: string) -> string { return ve.input_action_key_text(&g.p.controls, a) }
        hint := fmt.tprintf("%s fire  ·  %s focus  ·  %s bomb", key(g, "fire"), key(g, "focus"), key(g, "bomb"))
        hs := ve.ui_text_size(ui, hint, 0.6)
        ve.ui_text_scaled(ui, (VIEW_W - hs.x) / 2, VIEW_H - hs.y - 24, hint, DIM, 0.6, SH)
    }
    ve.game_result_draw(&g.p.result, ui, {VIEW_W, VIEW_H}, 1)
    ve.game_menu_draw(&g.p.menu, ui, {VIEW_W, VIEW_H}, 1)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    ve.post2d_begin(&g.post, ren, VIEW_W, VIEW_H)
    draw_world(g, ren)
    ve.post2d_end(&g.post, ren)
    draw_hud(g, ren)
}

game_render :: proc(e: ^ve.Engine, ren: ^SDL.Renderer) { draw(cast(^Game)e.user_data, ren) }

game_shutdown :: proc(e: ^ve.Engine) { game_teardown(cast(^Game)e.user_data) }

// One frame onto a software renderer (no window): `at` picks the moment
// (wave1, wave3, boss), shot_menu a menu page over it, outcome the result
// screen at the end of a round played by the good (win) or bad (lose) pilot.
render_shot :: proc(path, at: string, seed: u64, shot_menu: int, outcome: ve.Game_Outcome) -> bool {
    surf := SDL.CreateRGBSurfaceWithFormat(0, VIEW_W * SCALE, VIEW_H * SCALE, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    defer ve.ui_draw_sdl_release()
    SDL.RenderSetLogicalSize(ren, VIEW_W, VIEW_H)
    g := new(Game)
    defer free(g)
    game_setup(g, seed, false)
    defer game_teardown(g)
    p := &g.p
    if shot_menu == int(ve.Game_Menu_Page.Title) {
        // the title over the first seconds of a round, as the game opens
        for _ in 0 ..< 60 * 7 { sim_step(&p.sim, autopilot(&p.sim)); react(g); tick(g, STEP) }
    } else {
        ve.game_menu_close(&p.menu)
        session_new_round(p)
        want := 2
        switch at {
        case "wave1": want = 0
        case "boss": want = len(WAVES)
        }
        phase := -1 // bullet-hell shots: --at phase1..phase4
        if len(at) == 6 && at[:5] == "phase" { phase = int(at[5] - '1') }
        busy := 0
        for i := 0; i < 60 * 300 && !sim_done(&p.sim); i += 1 {
            in_ := outcome == .Lose ? bad_pilot(&p.sim) : autopilot(&p.sim)
            sim_step(&p.sim, in_)
            react(g)
            tick(g, STEP)
            if outcome != .None { continue } // play to the end
            if p.sim.hell_on {
                if p.sim.hell.phase >= max(phase, 0) && p.sim.hell.phase_t > 6 && p.sim.hell.live > 150 { break }
                continue
            }
            if want == len(WAVES) {
                if p.sim.boss >= 0 && p.sim.enemies[p.sim.boss].pos.y >= 70 && len(p.sim.bullets) > 0 { busy += 1 }
            } else if p.sim.wave == want && alive_enemies(&p.sim) >= 3 { busy += 1 }
            if busy > 40 { break }
        }
        if outcome != .None {
            p.sim.won = outcome == .Win
            p.sim.lost = outcome != .Win
            session_finish(p)
            for _ in 0 ..< 30 { tick(g, STEP) } // let the last blast settle
        } else if shot_menu >= 0 {
            ve.game_menu_open(&p.menu, ve.Game_Menu_Page(shot_menu))
        }
    }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
