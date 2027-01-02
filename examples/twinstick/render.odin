package twinstick

// Window, input, drawing, lights, particles and HUD on the SDL 2D renderer.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
left: A LEFT PAD_DPAD_LEFT
right: D RIGHT PAD_DPAD_RIGHT
up: W UP PAD_DPAD_UP
down: S DOWN PAD_DPAD_DOWN
fire: MOUSE_LEFT PAD_TRIGGERRIGHT J
dash: SPACE PAD_LEFTSHOULDER PAD_A
post: F7
lights: F8
pause: ESCAPE PAD_START
axis move_x: -left +right PAD_LEFTX
axis move_y: -up +down PAD_LEFTY
axis aim_x: PAD_RIGHTX
axis aim_y: PAD_RIGHTY
` + ve.UI_MENU_CONTROLS_DEFAULT

CYAN :: [3]u8{0, 229, 255}
MAGENTA :: [3]u8{255, 43, 214}
AMBER :: [3]u8{255, 170, 40}

Game :: struct {
    e:        ^ve.Engine,
    sim:      Sim,
    seed:     u64,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    time:     f32,
    trauma:   f32, // screen shake (0..1, decays)
    post:     ve.Post2D,
    lights:   ve.Light2D_Map,
    sparks:   ve.ParticleEmitter,
    burst:    ve.ParticleEmitter, // enemy deaths: bigger, magenta
    notices:  ve.Ui_Notices,
    mouse:    [2]i32,
    menu:     ve.Game_Menu,
}

run_window :: proc(seed: u64) {
    g := new(Game)
    g.seed = seed
    config := ve.EngineConfig{title = TITLE, width = VIEW_W * 3, height = VIEW_H * 3, target_fps = 60, app_id = "twinstick"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = game_update, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

game_setup :: proc(g: ^Game) {
    sim_init(&g.sim, g.seed)
    ve.input_action_map_load_text(&g.controls, CONTROLS)
    ve.ui_init(&g.ui)
    if post_look != "off" { g.post.settings, _ = ve.post2d_from_look_name(post_look) }
    g.sparks = ve.particle_preset_sparks(512)
    g.burst = ve.particle_preset_sparks(512, 0.8)
    g.burst.color_start = {255, 160, 240, 255}
    g.burst.color_end = {255, 43, 214, 0}
    g.burst.lifetime_max = 0.5
    ve.particle_emitter_seed(&g.sparks, g.seed)
    ve.particle_emitter_seed(&g.burst, g.seed + 7)
}

game_teardown :: proc(g: ^Game) {
    ve.post2d_destroy(&g.post)
    ve.light2d_destroy(&g.lights)
    ve.particle_emitter_destroy(&g.sparks)
    ve.particle_emitter_destroy(&g.burst)
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
    sim_destroy(&g.sim)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    SDL.RenderSetLogicalSize(e.renderer, VIEW_W, VIEW_H)
    game_setup(g)
    sound_init(e) // audio.odin
    menu_setup(g, true, .Title)
}

game_update :: proc(e: ^ve.Engine, dt: f64) {
    g := cast(^Game)e.user_data
    if menu_update(g) { return }
    pressed :: proc(g: ^Game, a: string) -> bool { return ve.input_action_pressed(&g.controls, &g.e.input, a) }
    if pressed(g, "post") { g.post.settings.enabled = !g.post.settings.enabled && post_look != "off" }
    if pressed(g, "lights") { lights_on = !lights_on }
    pc := ve.topdown_centre(g.sim.body)
    m := [2]i32{e.input.mouse_x, e.input.mouse_y}
    stick := ve.input_axis_vector(&g.controls, &e.input, "aim_x", "aim_y")
    aim := ve.aim2d(stick, {f32(m.x), f32(m.y)}, m != g.mouse, pc, g.sim.aim)
    g.mouse = m
    in_ := Sim_Input{
        move = ve.input_axis_vector(&g.controls, &e.input, "move_x", "move_y"),
        aim = aim,
        fire = ve.input_action_held(&g.controls, &e.input, "fire") || math.sqrt(stick.x * stick.x + stick.y * stick.y) > 0.6,
        dash = pressed(g, "dash"),
    }
    sim_step(&g.sim, in_)
    react(g)
    sound_step(&g.sim, STEP) // audio.odin
    tick(g, STEP)
}

tick :: proc(g: ^Game, dt: f32) {
    g.time += dt
    ve.ui_notices_tick(&g.notices, dt)
    ve.particle_emitter_step(&g.sparks, dt)
    ve.particle_emitter_step(&g.burst, dt)
    g.trauma = max(g.trauma - dt * 1.5, 0)
}

react :: proc(g: ^Game) {
    s := &g.sim
    for h in s.hits {
        ve.particle_burst_dir(&g.sparks, h.pos, 6, math.atan2(-h.vel.y, -h.vel.x), 2.2)
    }
    for i in s.impacts { ve.particle_burst_dir(&g.sparks, i.pos, 4, math.atan2(-i.vel.y, -i.vel.x), 2.6) }
    if .Enemy_Down in s.events {
        for h in s.hits {
            if h.target < len(s.enemies) && !s.enemies[h.target].alive { ve.particle_burst(&g.burst, h.pos, 24) }
        }
        g.trauma = min(g.trauma + 0.15, 1)
    }
    if .Player_Hit in s.events { g.trauma = min(g.trauma + 0.4, 1) }
    if .Wave in s.events { ve.ui_notice_push(&g.notices, fmt.tprintf("Wave %d", s.waves.wave + 1), 2) }
    if s.done && .Enemy_Down in s.events { ve.ui_notice_push(&g.notices, "Arena clear", 4) }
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

draw_world :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.sim
    // the arena fits the view: the origin is only the shake
    k := g.trauma * g.trauma * 4
    o := [2]f32{math.round(math.sin(g.time * 53) * k), math.round(math.cos(g.time * 41) * k)}
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    fill(ren, 0, 0, VIEW_W, VIEW_H, {6, 7, 12})
    // floor grid
    for x := f32(0); x <= 30 * TILE; x += TILE { fill(ren, x - o.x, -o.y, 1, 17 * TILE, {18, 30, 44}) }
    for y := f32(0); y <= 17 * TILE; y += TILE { fill(ren, -o.x, y - o.y, 30 * TILE, 1, {18, 30, 44}) }
    // walls and pillars with neon trim on the edges that face the floor
    for row, ty in ARENA {
        for c, tx in row {
            if c != '#' { continue }
            px, py := f32(tx) * TILE - o.x, f32(ty) * TILE - o.y
            fill(ren, px, py, TILE, TILE, {22, 20, 34})
            open :: proc(x, y: int) -> bool { return y < 0 || y >= len(ARENA) || x < 0 || x >= len(ARENA[0]) ? false : ARENA[y][x] != '#' }
            trim := (tx + ty) % 2 == 0 ? MAGENTA : CYAN
            if open(tx, ty - 1) { fill(ren, px, py, TILE, 1, trim) }
            if open(tx, ty + 1) { fill(ren, px, py + TILE - 1, TILE, 1, trim) }
            if open(tx - 1, ty) { fill(ren, px, py, 1, TILE, trim) }
            if open(tx + 1, ty) { fill(ren, px + TILE - 1, py, 1, TILE, trim) }
        }
    }
    // enemies
    for &e in s.enemies {
        if !e.alive { continue }
        c := ve.topdown_centre(e.body)
        col := e.kind == 1 ? AMBER : MAGENTA
        if e.flash > 0 { col = {255, 255, 255} }
        r := e.body.w / 2
        disc(ren, c.x - o.x, c.y - o.y, r, col)
        disc(ren, c.x - o.x, c.y - o.y, r - 2, {20, 8, 24})
        eye := ve.topdown_centre(s.body) - c
        eye /= max(math.sqrt(eye.x * eye.x + eye.y * eye.y), 1)
        disc(ren, c.x + eye.x * 2 - o.x, c.y + eye.y * 2 - o.y, 1.5, col)
    }
    // player: a ring with an aim notch
    pc := ve.topdown_centre(s.body)
    blink := s.hp.invuln_s > 0 && int(g.time * 20) % 2 == 0
    if !blink {
        disc(ren, pc.x - o.x, pc.y - o.y, 6, CYAN)
        disc(ren, pc.x - o.x, pc.y - o.y, 4, {10, 30, 40})
        disc(ren, pc.x + s.aim.x * 8 - o.x, pc.y + s.aim.y * 8 - o.y, 2, {220, 255, 255})
    }
    // bullets: bright cores (bloom does the glow)
    for b in s.shots.items {
        if b.team == 0 {
            t := b.vel / BULLET_SPEED * 5
            SDL.SetRenderDrawColor(ren, 200, 255, 255, 255)
            SDL.RenderDrawLineF(ren, b.pos.x - t.x - o.x, b.pos.y - t.y - o.y, b.pos.x - o.x, b.pos.y - o.y)
        } else {
            disc(ren, b.pos.x - o.x, b.pos.y - o.y, 2.5, {255, 200, 120})
        }
    }
    if lights_on {
        ve.light2d_begin(&g.lights, {150, 150, 176})
        ve.light2d_add(&g.lights, {pos = pc, radius = 110, color = CYAN, intensity = 0.8})
        for &e in s.enemies {
            if e.alive { ve.light2d_add(&g.lights, {pos = ve.topdown_centre(e.body), radius = 40, color = e.kind == 1 ? AMBER : MAGENTA, intensity = 0.6}) }
        }
        for b in s.shots.items { if b.team == 1 { ve.light2d_add(&g.lights, {pos = b.pos, radius = 24, color = AMBER, intensity = 0.7}) } }
        ve.light2d_apply(&g.lights, ren, VIEW_W, VIEW_H, o)
    }
    ve.particle_emitter_draw(&g.burst, ren, o)
    ve.particle_emitter_draw(&g.sparks, ren, o)
}

draw_hud :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.sim
    ui := &g.ui
    INK :: ve.Ui_Color{226, 244, 255, 255}
    SH :: ve.Ui_Color{0, 0, 0, 170}
    ve.ui_hud_begin(ui)
    ve.ui_text_scaled(ui, 8, 4, fmt.tprintf("%06d", s.score), INK, 1.25, SH)
    wave := min(s.waves.wave + 1, len(WAVES))
    wt := fmt.tprintf("Wave %d / %d", wave, len(WAVES))
    ww := ve.ui_text_size(ui, wt, 1)
    ve.ui_text_scaled(ui, VIEW_W - ww.x - 8, 6, wt, INK, 1, SH)
    ve.ui_bar(ui, {8, VIEW_H - 12, 90, 5}, ve.health_fraction(s.hp))
    ve.ui_notices_draw(ui, &g.notices, .Top, {VIEW_W, VIEW_H}, 30, 1.5)
    ve.game_menu_draw(&g.menu, ui, {VIEW_W, VIEW_H}, 1)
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

render_shot :: proc(path, at: string, seed: u64, shot_menu: int) -> bool {
    surf := SDL.CreateRGBSurfaceWithFormat(0, VIEW_W * 3, VIEW_H * 3, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    defer ve.ui_draw_sdl_release()
    SDL.RenderSetLogicalSize(ren, VIEW_W, VIEW_H)
    g := new(Game)
    defer free(g)
    g.seed = seed
    game_setup(g)
    defer game_teardown(g)
    if shot_menu >= 0 { menu_setup(g, false, ve.Game_Menu_Page(shot_menu)) }
    want := at == "wave1" ? 0 : 2
    busy := 0
    for i := 0; i < 60 * 180 && !g.sim.done; i += 1 {
        sim_step(&g.sim, autopilot(&g.sim))
        react(g)
        tick(g, STEP)
        if g.sim.waves.wave >= want && alive(&g.sim) >= (want == 0 ? 4 : 6) { busy += 1 }
        if busy > 30 { break }
    }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
