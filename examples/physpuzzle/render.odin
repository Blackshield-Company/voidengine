package physpuzzle

// Window, input, drawing and HUD on the SDL 2D renderer. Shots draw the same
// frame onto a software renderer over an SDL surface: no window at all.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

SCALE :: 2 // window pixels per view pixel

CYAN :: [3]u8{60, 230, 255}
MAGENTA :: [3]u8{255, 70, 200}
AMBER :: [3]u8{255, 180, 60}
LIME :: [3]u8{120, 255, 140}
RED :: [3]u8{255, 80, 80}
VIOLET :: [3]u8{170, 120, 255}
SLATE :: [3]u8{28, 34, 58}

Game :: struct {
    e:       ^ve.Engine,
    p:       Session,
    ui:      ve.Ui,
    time:    f32,
    trauma:  f32,
    post:    ve.Post2D,
    sparks:  ve.ParticleEmitter,
    notices: ve.Ui_Notices,
}

run_window :: proc(seed: u64) {
    g := new(Game)
    config := ve.EngineConfig{title = TITLE, width = VIEW_W * SCALE, height = VIEW_H * SCALE, target_fps = 60, app_id = "physpuzzle"}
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
    g.sparks = ve.particle_preset_sparks(512, 0.6)
    ve.particle_emitter_seed(&g.sparks, seed)
}

game_teardown :: proc(g: ^Game) {
    ve.post2d_destroy(&g.post)
    ve.particle_emitter_destroy(&g.sparks)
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
    g.trauma = max(g.trauma - dt * 1.8, 0)
}

// Effects and notices for what happened this step.
react :: proc(g: ^Game) {
    s := &g.p.sim
    for h in s.hits { ve.particle_burst(&g.sparks, h, 6) }
    if .Hit in s.events { g.trauma = min(g.trauma + 0.08, 0.5) }
    if .Cleared in s.events {
        ve.ui_notice_push(&g.notices, "Cleared!", 1.6)
        b := s.world.bodies[s.ball].pos
        ve.particle_burst(&g.sparks, b, 40)
    }
    if .Failed in s.events {
        ve.ui_notice_push(&g.notices, s.tries > 0 ? fmt.tprintf("Missed · %d %s left", s.tries, s.tries == 1 ? "try" : "tries") : "Out of tries", 1.4)
    }
    if .Score in s.events { ve.ui_notice_push(&g.notices, fmt.tprintf("Down %d of %d", s.targets_down, len(s.targets)), 0.9) }
    if .Deny in s.events { ve.ui_notice_push(&g.notices, "Cannot place there", 0.8) }
    if (s.steps == 1 || .Cleared in s.events) && s.phase == .Build {
        ve.ui_notice_push(&g.notices, fmt.tprintf("Level %d · %s", s.level + 1, LEVELS[s.level].name), 2)
    }
}

// ---------------------------------------------------------------------------
// Shapes
// ---------------------------------------------------------------------------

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

// A filled convex polygon, one span per row.
poly :: proc(ren: ^SDL.Renderer, v: [][2]f32, col: [3]u8, alpha: u8 = 255) {
    if len(v) < 3 { return }
    SDL.SetRenderDrawColor(ren, col.r, col.g, col.b, alpha)
    y0, y1 := f32(1e9), f32(-1e9)
    for p in v { y0, y1 = min(y0, p.y), max(y1, p.y) }
    for y := math.floor(y0); y <= math.ceil(y1); y += 1 {
        yc := y + 0.5
        lo, hi := f32(1e9), f32(-1e9)
        for i in 0 ..< len(v) {
            p, q := v[i], v[(i + 1) % len(v)]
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

outline :: proc(ren: ^SDL.Renderer, v: [][2]f32, col: [3]u8, alpha: u8 = 255) {
    SDL.SetRenderDrawColor(ren, col.r, col.g, col.b, alpha)
    for i in 0 ..< len(v) {
        p, q := v[i], v[(i + 1) % len(v)]
        SDL.RenderDrawLineF(ren, p.x, p.y, q.x, q.y)
    }
}

ring :: proc(ren: ^SDL.Renderer, c: [2]f32, r: f32, col: [3]u8, alpha: u8 = 255) {
    SDL.SetRenderDrawColor(ren, col.r, col.g, col.b, alpha)
    N :: 24
    for i in 0 ..< N {
        a0, a1 := f32(i) / N * math.TAU, f32(i + 1) / N * math.TAU
        SDL.RenderDrawLineF(ren, c.x + math.cos(a0) * r, c.y + math.sin(a0) * r, c.x + math.cos(a1) * r, c.y + math.sin(a1) * r)
    }
}

// One body: a fill and a bright edge.
draw_body :: proc(ren: ^SDL.Renderer, b: ^ve.P2D_Body, body, edge: [3]u8, o: [2]f32, alpha: u8 = 255) {
    if b.shape == .Circle {
        disc(ren, b.pos.x - o.x, b.pos.y - o.y, b.radius, body, alpha)
        ring(ren, b.pos - o, b.radius, edge, alpha)
        // a spoke shows the spin
        tip := b.pos - o + ve.p2d_rotate({b.radius * 0.8, 0}, b.angle)
        SDL.RenderDrawLineF(ren, b.pos.x - o.x, b.pos.y - o.y, tip.x, tip.y)
        return
    }
    v, n := ve.p2d_body_verts(b)
    for i in 0 ..< n { v[i] -= o }
    poly(ren, v[:n], body, alpha)
    outline(ren, v[:n], edge, alpha)
}

// ---------------------------------------------------------------------------
// The scene
// ---------------------------------------------------------------------------

Role :: enum u8 { Wall, Machine, Piece, Ball, Target, Cup, Trapdoor }

body_role :: proc(s: ^Sim, i: int) -> Role {
    switch {
    case i == s.ball: return .Ball
    case i == s.cup: return .Cup
    case i == s.trapdoor: return .Trapdoor
    }
    for t in s.targets { if t == i { return .Target } }
    for &p in s.placed { if p.body == i { return .Piece } }
    return s.world.bodies[i].kind == .Static ? .Wall : .Machine
}

draw_world :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.p.sim
    w := &s.world
    k := g.trauma * g.trauma * 4
    o := [2]f32{math.round(math.sin(g.time * 53) * k), math.round(math.cos(g.time * 41) * k)}
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    // the workshop wall: a gradient and a faint grid
    for y := 0; y < VIEW_H; y += 4 {
        t := f32(y) / VIEW_H
        fill(ren, 0, f32(y), VIEW_W, 4, {u8(8 + 10 * t), u8(10 + 8 * t), u8(26 + 14 * t)})
    }
    for x := 0; x < VIEW_W; x += 40 { fill(ren, f32(x) - o.x, 0, 1, VIEW_H, {30, 36, 66}) }
    for y := 0; y < VIEW_H; y += 40 { fill(ren, 0, f32(y) - o.y, VIEW_W, 1, {30, 36, 66}) }
    // the build area
    if s.phase == .Build {
        a := LEVELS[s.level].area
        pulse := u8(40 + 25 * math.sin(g.time * 3))
        fill(ren, a[0], a[1], a[2], a[3], {60, 230, 255}, pulse / 3)
        dash :: proc(ren: ^SDL.Renderer, x0, y0, x1, y1: f32) {
            n := int(max(abs(x1 - x0), abs(y1 - y0)) / 8)
            for i := 0; i < n; i += 2 {
                t0, t1 := f32(i) / f32(n), f32(i + 1) / f32(n)
                SDL.RenderDrawLineF(ren, x0 + (x1 - x0) * t0, y0 + (y1 - y0) * t0, x0 + (x1 - x0) * t1, y0 + (y1 - y0) * t1)
            }
        }
        SDL.SetRenderDrawColor(ren, CYAN.r, CYAN.g, CYAN.b, 150)
        dash(ren, a[0], a[1], a[0] + a[2], a[1])
        dash(ren, a[0], a[1] + a[3], a[0] + a[2], a[1] + a[3])
        dash(ren, a[0], a[1], a[0], a[1] + a[3])
        dash(ren, a[0] + a[2], a[1], a[0] + a[2], a[1] + a[3])
    }
    // the ball's trail
    for p, i in s.ball_trail {
        a := u8(20 + i * 4)
        disc(ren, p.x - o.x, p.y - o.y, 2 + f32(i) / 20, MAGENTA, a)
    }
    for &b, i in w.bodies {
        if b.disabled { continue }
        switch body_role(s, i) {
        case .Wall: draw_body(ren, &b, SLATE, {80, 110, 170}, o)
        case .Machine: draw_body(ren, &b, {60, 40, 110}, VIOLET, o)
        case .Piece:
            c := b.kind == .Dynamic || b.shape == .Polygon && b.poly.count == 4 && placed_kind(s, i) == .Weight ? [3]u8{120, 60, 20} : [3]u8{90, 60, 10}
            draw_body(ren, &b, c, AMBER, o)
        case .Ball: // drawn last
        case .Target:
            down := abs(b.angle) > 1.0
            draw_body(ren, &b, down ? [3]u8{70, 20, 20} : [3]u8{20, 70, 30}, down ? RED : LIME, o)
        case .Cup:
            lo, hi := ve.p2d_body_aabb(&b)
            glow := u8(50 + 30 * math.sin(g.time * 4))
            fill(ren, lo.x - o.x, lo.y - o.y, hi.x - lo.x, hi.y - lo.y, LIME, glow)
            fill(ren, lo.x - o.x, hi.y - 2 - o.y, hi.x - lo.x, 2, LIME)
        case .Trapdoor: draw_body(ren, &b, {60, 40, 110}, {220, 200, 255}, o)
        }
    }
    // joints: the seesaw's pivot pin
    for &j in w.joints {
        if j.kind != .Revolute { continue }
        pa := ve.p2d_world_point(&w.bodies[j.a], j.local_a)
        disc(ren, pa.x - o.x, pa.y - o.y, 4, AMBER)
        disc(ren, pa.x - o.x, pa.y - o.y, 2, {40, 20, 0})
    }
    // the ghost of the piece to place
    if s.phase == .Build && g.p.flow.state == .Play && pieces_left(s, s.piece) > 0 {
        pos := snap(s.cursor)
        ok := can_place(s, s.piece, pos, s.turns)
        col := ok ? LIME : RED
        if s.piece == .Bumper {
            disc(ren, pos.x, pos.y, BUMPER_R, col, 70)
            ring(ren, pos, BUMPER_R, col, 200)
        } else {
            pts, n := piece_points(s.piece)
            for q in 0 ..< n { pts[q] = pos + ve.p2d_rotate(pts[q], f32(s.turns) * TURN) }
            poly(ren, pts[:n], col, 70)
            outline(ren, pts[:n], col, 200)
        }
    }
    if s.phase == .Build && g.p.flow.state == .Play {
        c := s.cursor
        SDL.SetRenderDrawColor(ren, 230, 250, 255, 220)
        SDL.RenderDrawLineF(ren, c.x - 7, c.y, c.x - 3, c.y)
        SDL.RenderDrawLineF(ren, c.x + 3, c.y, c.x + 7, c.y)
        SDL.RenderDrawLineF(ren, c.x, c.y - 7, c.x, c.y - 3)
        SDL.RenderDrawLineF(ren, c.x, c.y + 3, c.x, c.y + 7)
    }
    ball := &w.bodies[s.ball]
    draw_body(ren, ball, {150, 30, 120}, {255, 200, 245}, o)
    disc(ren, ball.pos.x - o.x - ball.radius * 0.3, ball.pos.y - o.y - ball.radius * 0.3, ball.radius * 0.3, {255, 220, 250})
    ve.particle_emitter_draw(&g.sparks, ren, o)
}

placed_kind :: proc(s: ^Sim, body: int) -> Piece_Kind {
    for &p in s.placed { if p.body == body { return p.kind } }
    return .Plank
}

draw_hud :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.p.sim
    ui := &g.ui
    INK :: ve.Ui_Color{226, 244, 255, 255}
    DIM :: ve.Ui_Color{150, 180, 210, 230}
    SH :: ve.Ui_Color{0, 0, 0, 190}
    key :: proc(g: ^Game, a: string) -> string { return ve.input_action_key_text(&g.p.controls, a) }
    ve.ui_hud_begin(ui)
    playing := g.p.flow.state == .Play || g.p.flow.state == .Result
    if playing {
        lv := &LEVELS[s.level]
        ve.ui_text_scaled(ui, 8, 6, fmt.tprintf("Level %d/%d · %s", s.level + 1, len(LEVELS), lv.name), INK, 1.1, SH)
        ve.ui_text_scaled(ui, 8, 22, lv.hint, DIM, 0.75, SH)
        // tries as lamps, top right
        tt := "TRIES"
        ts := ve.ui_text_size(ui, tt, 0.8)
        x := f32(VIEW_W) - 8 - f32(TRIES) * 12
        ve.ui_text_scaled(ui, x - ts.x - 6, 7, tt, DIM, 0.8, SH)
        for i in 0 ..< TRIES {
            on := i < s.tries
            ve.ui_rect(ui, {x + f32(i) * 12, 8, 8, 8}, on ? ve.Ui_Color{255, 180, 60, 255} : ve.Ui_Color{60, 50, 40, 255})
        }
        // phase line, top right below the tries
        status: string
        switch s.phase {
        case .Build: status = "BUILD"
        case .Run: status = fmt.tprintf("RUN %.1f s", s.run_t)
        case .Cleared: status = "CLEARED"
        case .Failed: status = "MISSED"
        }
        ss := ve.ui_text_size(ui, status, 0.8)
        ve.ui_text_scaled(ui, f32(VIEW_W) - 8 - ss.x, 22, status, INK, 0.8, SH)
        // the tray: the level's pieces with what is left
        tx := f32(8)
        for k in Piece_Kind {
            total := lv.pieces[k]
            if total == 0 { continue }
            left := pieces_left(s, k)
            sel := k == s.piece && s.phase == .Build
            label := fmt.tprintf("%s %d/%d", PIECE_NAMES[k], left, total)
            ls := ve.ui_text_size(ui, label, 0.8)
            bg := sel ? ve.Ui_Color{255, 180, 60, 90} : ve.Ui_Color{20, 26, 50, 200}
            ve.ui_rect(ui, {tx, VIEW_H - 20, ls.x + 12, 15}, bg)
            col := left > 0 ? INK : DIM
            ve.ui_text_scaled(ui, tx + 6, VIEW_H - 18, label, col, 0.8, SH)
            tx += ls.x + 18
        }
        if s.phase == .Build {
            hint := fmt.tprintf("%s place · %s remove · %s next · %s/%s turn · %s go", key(g, "place"), key(g, "remove"), key(g, "next_piece"),
                key(g, "rotate_left"), key(g, "rotate_right"), key(g, "go"))
            hs := ve.ui_text_size(ui, hint, 0.6)
            ve.ui_text_scaled(ui, f32(VIEW_W) - hs.x - 8, VIEW_H - 16, hint, DIM, 0.6, SH)
        } else if s.phase == .Run {
            hint := fmt.tprintf("%s give up this try", key(g, "restart"))
            hs := ve.ui_text_size(ui, hint, 0.6)
            ve.ui_text_scaled(ui, f32(VIEW_W) - hs.x - 8, VIEW_H - 16, hint, DIM, 0.6, SH)
        }
        ve.ui_notices_draw(ui, &g.notices, .Top, {VIEW_W, VIEW_H}, 70, 1.4)
    }
    if g.p.flow.state == .Title && !g.p.result.open {
        hint := fmt.tprintf("Place the pieces · %s go · %s turn · %s remove", key(g, "go"), key(g, "rotate_right"), key(g, "remove"))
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

// One frame onto a software renderer (no window). at: build (the level with
// its first solution piece placed, the next one as a ghost) or run (the
// solution placed, a moment into the run); level 1..3; shot_menu a menu page
// over it; outcome the result screen after a session played by the good
// (win) or bad (lose) pilot.
render_shot :: proc(path, at: string, level: int, seed: u64, shot_menu: int, outcome: ve.Game_Outcome) -> bool {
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
    s := &p.sim
    if shot_menu == int(ve.Game_Menu_Page.Title) {
        // the title over the second level's machine, as built
        level_start(s, 1)
        for q in LEVELS[1].solution { append(&s.placed, Placed{kind = q.kind, pos = q.pos, turns = q.turns}) }
        build_phase(s)
        for _ in 0 ..< 30 { tick(g, STEP) }
    } else if outcome != .None {
        ve.game_menu_close(&p.menu)
        session_new_round(p)
        for i := 0; i < 60 * 600 && !sim_done(s); i += 1 {
            sim_step(s, outcome == .Win ? good_pilot(s) : bad_pilot(s))
            react(g)
            tick(g, STEP)
        }
        if !sim_done(s) { return false }
        session_finish(p)
        for _ in 0 ..< 30 { tick(g, STEP) }
    } else {
        ve.game_menu_close(&p.menu)
        session_new_round(p)
        lv := max(min(level, len(LEVELS)), 1) - 1
        level_start(s, lv)
        sol := LEVELS[lv].solution
        n := at == "build" ? max(len(sol) - 1, 0) : len(sol)
        for q in sol[:n] {
            append(&s.placed, Placed{kind = q.kind, pos = q.pos, turns = q.turns, body = piece_body(&s.world, q.kind, q.pos, q.turns, 0)})
            s.pieces_used += 1
        }
        if at == "build" {
            if n < len(sol) {
                s.piece, s.turns = sol[n].kind, sol[n].turns
                s.cursor = sol[n].pos + {-30, -20}
            }
            for _ in 0 ..< 40 { sim_step(s, {}); react(g); tick(g, STEP) }
        } else {
            run_begin(s)
            want := RUN_SHOT[lv]
            for s.phase == .Run && s.run_t < want { sim_step(s, {}); react(g); tick(g, STEP) }
        }
        if shot_menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(shot_menu)) }
    }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

// Seconds into each level's run that make a lively frame.
RUN_SHOT := [len(LEVELS)]f32{1.2, 1.6, 0.9}
