package topdown_racer

// Window, input, the track baked once into a texture (sand, run-off, tyre
// wall, tarmac, curbs, start line), skid marks painted into it, cars,
// dust, the follow camera, minimap, HUD and offscreen shots.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
throttle: W UP PAD_A PAD_TRIGGERRIGHT
brake: S DOWN PAD_B PAD_TRIGGERLEFT
left: A LEFT PAD_DPAD_LEFT PAD_LEFTX-
right: D RIGHT PAD_DPAD_RIGHT PAD_LEFTX+
handbrake: SPACE PAD_X
restart: R PAD_Y
pause: ESCAPE PAD_START
` + ve.UI_MENU_CONTROLS_DEFAULT

COLORS := [CARS][3]u8{{220, 60, 50}, {60, 120, 220}, {240, 190, 50}, {60, 170, 90}}
COUNTDOWN :: f32(2.4)

Game :: struct {
    e:        ^ve.Engine,
    seed:     u64,
    sim:      Sim,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    post:     ve.Post2D,
    track:    ^SDL.Texture,
    cars:     [CARS]^SDL.Texture,
    dust:     ve.ParticleEmitter,
    cam:      [2]f32,
    acc:      f32,
    wait:     f32, // countdown left (window only)
    paint_t:  int,
    lap_flash: f32,
    menu:     ve.Game_Menu,
}

run_window :: proc(seed: u64) {
    g := new(Game)
    g.seed = seed
    config := ve.EngineConfig{title = TITLE, width = VIEW_W * 3, height = VIEW_H * 3, target_fps = 60, app_id = "topdown_racer"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = game_update, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

game_setup :: proc(g: ^Game, ren: ^SDL.Renderer) {
    sim_init(&g.sim, g.seed)
    ve.input_action_map_load_text(&g.controls, CONTROLS)
    ve.ui_init(&g.ui)
    g.dust = ve.particle_preset_dust({214, 184, 130})
    ve.particle_emitter_seed(&g.dust, g.seed + 3)
    if post_look != "off" { g.post.settings, _ = ve.post2d_from_look_name(post_look) }
    bake_track(g, ren)
    for i in 0 ..< CARS { g.cars[i] = car_texture(ren, COLORS[i]) }
    g.cam = g.sim.cars[0].v.pos
}

game_teardown :: proc(g: ^Game) {
    sim_destroy(&g.sim)
    ve.particle_emitter_destroy(&g.dust)
    if g.track != nil { SDL.DestroyTexture(g.track) }
    for t in g.cars { if t != nil { SDL.DestroyTexture(t) } }
    ve.post2d_destroy(&g.post)
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    SDL.RenderSetLogicalSize(e.renderer, VIEW_W, VIEW_H)
    game_setup(g, e.renderer)
    g.wait = COUNTDOWN
    sound_init(e) // audio.odin
    menu_setup(g, true, .Title)
}

pressed :: proc(g: ^Game, action: string) -> bool { return ve.input_action_pressed(&g.controls, &g.e.input, action) }
held :: proc(g: ^Game, action: string) -> bool { return ve.input_action_held(&g.controls, &g.e.input, action) }

game_update :: proc(e: ^ve.Engine, dt: f64) {
    g := cast(^Game)e.user_data
    if menu_update(g) { return }
    if pressed(g, "restart") { restart_race(g, e.renderer); return }
    ctl := ve.Vehicle2D_Input{
        throttle = held(g, "throttle") ? 1 : 0,
        brake = held(g, "brake") ? 1 : 0,
        steer = (held(g, "right") ? 1 : 0) - (held(g, "left") ? 1 : 0),
        handbrake = held(g, "handbrake"),
    }
    fdt := min(f32(dt), 0.1)
    sound_step(g, fdt) // audio.odin
    if g.wait > 0 { g.wait -= fdt; return }
    g.acc += fdt
    for g.acc >= DT { g.acc -= DT; step(g, e.renderer, &ctl) }
    frame(g, fdt)
}

// Restart only race state. Renderer resources, settings and bindings survive.
restart_race :: proc(g: ^Game, ren: ^SDL.Renderer) {
    sim_destroy(&g.sim)
    g.seed += 1
    sim_init(&g.sim, g.seed)
    clear(&g.dust.particles)
    g.dust.emit_accum = 0
    ve.particle_emitter_seed(&g.dust, g.seed + 3)
    g.cam = g.sim.cars[0].v.pos
    g.acc = 0
    g.wait = COUNTDOWN
    g.paint_t = 0
    g.lap_flash = 0
    bake_track(g, ren)
}

// One sim step plus its paint: skid marks and dust.
step :: proc(g: ^Game, ren: ^SDL.Renderer, player: ^ve.Vehicle2D_Input) {
    s := &g.sim
    lap0 := s.cars[0].lap.lap
    sim_step(s, player)
    if s.cars[0].lap.lap > lap0 { g.lap_flash = 1.5 }
    g.paint_t += 1
    prev := SDL.GetRenderTarget(ren)
    SDL.SetRenderTarget(ren, g.track)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    for &c in s.cars {
        speed := abs(ve.vehicle2d_speed(&c.v))
        if speed < 30 || !(c.v.sliding || c.off) { continue }
        f := ve.vehicle2d_forward(&c.v)
        rgt := [2]f32{-f.y, f.x}
        col := c.off ? [3]u8{150, 120, 80} : [3]u8{30, 30, 34}
        a := u8(c.off ? 50 : min(40 + c.v.slip * 0.8, 110))
        for side in ([2]f32{-3.5, 3.5}) {
            p := c.v.pos - f * 5 + rgt * side
            SDL.SetRenderDrawColor(ren, col.r, col.g, col.b, a)
            r := SDL.FRect{p.x - 1, p.y - 1, 2, 2}
            SDL.RenderFillRectF(ren, &r)
        }
        if g.paint_t % 5 == 0 { ve.particle_burst_dir(&g.dust, c.v.pos - f * 6, c.off ? 3 : 1, math.atan2(-f.y, -f.x), 1.2) }
    }
    SDL.SetRenderTarget(ren, prev)
}

frame :: proc(g: ^Game, dt: f32) {
    ve.particle_emitter_step(&g.dust, dt)
    g.lap_flash = max(g.lap_flash - dt, 0)
    c := &g.sim.cars[0]
    want := c.v.pos + c.v.vel * 0.35
    g.cam += (want - g.cam) * min(dt * 5, 1)
}

// ---------------------------------------------------------------------------
// Baking
// ---------------------------------------------------------------------------

hash01 :: proc(x, y: int) -> f32 { h := u32(x * 73856093 ~ y * 19349663); h ~= h >> 13; h *= 0x5bd1e995; h ~= h >> 15; return f32(h & 0xffff) / 65535 }

fill :: proc(ren: ^SDL.Renderer, x, y, w, h: f32, c: [3]u8, a: u8 = 255) {
    SDL.SetRenderDrawColor(ren, c.r, c.g, c.b, a)
    r := SDL.FRect{x, y, w, h}
    SDL.RenderFillRectF(ren, &r)
}

disc :: proc(ren: ^SDL.Renderer, cx, cy, r: f32, c: [3]u8, a: u8 = 255) {
    for dy := -r; dy <= r; dy += 1 {
        hw := math.sqrt(max(r * r - dy * dy, 0))
        fill(ren, cx - hw, cy + dy, 2 * hw, 1, c, a)
    }
}

// Stamp discs along the centre line at `offset`.
stamp :: proc(ren: ^SDL.Renderer, t: ^ve.Track2D, offset, r, every: f32, c: [3]u8) {
    for s := f32(0); s < t.length; s += every {
        p, tan := ve.track2d_sample(t, s)
        q := p + [2]f32{-tan.y, tan.x} * offset
        disc(ren, q.x, q.y, r, c)
    }
}

bake_track :: proc(g: ^Game, ren: ^SDL.Renderer) {
    t := &g.sim.track
    if g.track == nil { g.track = SDL.CreateTexture(ren, .ARGB8888, .TARGET, WORLD_W, WORLD_H) }
    prev := SDL.GetRenderTarget(ren)
    SDL.SetRenderTarget(ren, g.track)
    SDL.SetRenderDrawBlendMode(ren, .NONE)
    // sand with ripples and scrub
    for y := 0; y < WORLD_H; y += 6 {
        for x := 0; x < WORLD_W; x += 6 {
            n := hash01(x / 6, y / 6) * 0.5 + 0.5 * (0.5 + 0.5 * math.sin(f32(x) * 0.02 + f32(y) * 0.045))
            fill(ren, f32(x), f32(y), 6, 6, {u8(196 + n * 22), u8(166 + n * 20), u8(112 + n * 16)})
        }
    }
    for i in 0 ..< 90 {
        x, y := hash01(i, 7) * WORLD_W, hash01(i, 13) * WORLD_H
        if abs(ve.track2d_project(t, {x, y}).offset) < HALF_W + BARRIER + 20 { continue }
        disc(ren, x + 3, y + 3, 6, {150, 120, 80})
        disc(ren, x, y, 6, {110, 130, 70}); disc(ren, x - 2, y - 2, 3, {140, 160, 90})
    }
    stamp(ren, t, 0, HALF_W + BARRIER + 2, 4, {176, 150, 104})              // packed run-off
    for s := f32(0); s < t.length; s += 9 {                                  // tyre walls both sides
        p, tan := ve.track2d_sample(t, s)
        n := [2]f32{-tan.y, tan.x}
        for side in ([2]f32{-1, 1}) {
            q := p + n * side * (HALF_W + BARRIER + 4)
            disc(ren, q.x, q.y, 4, int(s / 9) % 4 == 0 ? [3]u8{210, 50, 40} : [3]u8{40, 40, 44})
        }
    }
    stamp(ren, t, 0, HALF_W, 2.5, {84, 84, 90})                             // tarmac
    for s := f32(0); s < t.length; s += 5 {                                  // tarmac grain
        p, tan := ve.track2d_sample(t, s)
        for k in 0 ..< 3 {
            o := (hash01(int(s), k) - 0.5) * 2 * HALF_W * 0.9
            q := p + [2]f32{-tan.y, tan.x} * o
            fill(ren, q.x, q.y, 2, 2, hash01(int(s), k + 9) > 0.5 ? [3]u8{96, 96, 102} : [3]u8{74, 74, 80})
        }
    }
    for s := f32(0); s < t.length; s += 6 {                                  // curbs
        if ve.track2d_index(t, s) < 0 { continue }
        p, tan := ve.track2d_sample(t, s)
        n := [2]f32{-tan.y, tan.x}
        col := int(s / 6) % 2 == 0 ? [3]u8{220, 50, 40} : [3]u8{236, 236, 230}
        for side in ([2]f32{-1, 1}) { q := p + n * side * (HALF_W - 1); fill(ren, q.x - 2, q.y - 2, 4, 4, col) }
    }
    for k in 0 ..< 12 {                                                      // start line, checkered
        p, tan := ve.track2d_sample(t, 0)
        n := [2]f32{-tan.y, tan.x}
        for row in 0 ..< 2 {
            q := p + n * (-HALF_W + 2.5 + f32(k) * 5) + tan * f32(row) * 5
            fill(ren, q.x - 2.5, q.y - 2.5, 5, 5, (k + row) % 2 == 0 ? [3]u8{20, 20, 20} : [3]u8{240, 240, 240})
        }
    }
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    SDL.SetRenderTarget(ren, prev)
}

car_texture :: proc(ren: ^SDL.Renderer, c: [3]u8) -> ^SDL.Texture {
    tex := SDL.CreateTexture(ren, .ARGB8888, .TARGET, 18, 10)
    SDL.SetTextureBlendMode(tex, .BLEND)
    prev := SDL.GetRenderTarget(ren)
    SDL.SetRenderTarget(ren, tex)
    SDL.SetRenderDrawColor(ren, 0, 0, 0, 0)
    SDL.RenderClear(ren)
    SDL.SetRenderDrawBlendMode(ren, .NONE)
    for wx in ([2]f32{2, 12}) { fill(ren, wx, 0, 4, 2, {20, 20, 20}); fill(ren, wx, 8, 4, 2, {20, 20, 20}) } // wheels
    fill(ren, 1, 2, 16, 6, c)                                                       // body
    fill(ren, 1, 2, 16, 1, {min(c.r + 50, 255), min(c.g + 50, 255), min(c.b + 50, 255)})
    fill(ren, 10, 3, 3, 4, {40, 50, 70}); fill(ren, 5, 3, 2, 4, {40, 50, 70})       // glass
    fill(ren, 7, 3, 3, 4, {u8(f32(c.r) * 0.7), u8(f32(c.g) * 0.7), u8(f32(c.b) * 0.7)}) // roof
    fill(ren, 16, 2, 1, 2, {255, 240, 190}); fill(ren, 16, 6, 1, 2, {255, 240, 190})  // lamps
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    SDL.SetRenderTarget(ren, prev)
    return tex
}

// ---------------------------------------------------------------------------
// Frame
// ---------------------------------------------------------------------------

INK :: ve.Ui_Color{250, 246, 236, 255}
SH :: ve.Ui_Color{0, 0, 0, 200}

ordinal :: proc(n: int) -> string { return n == 1 ? "1st" : n == 2 ? "2nd" : n == 3 ? "3rd" : fmt.tprintf("%dth", n) }

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.sim
    o := [2]f32{math.clamp(g.cam.x - VIEW_W / 2, 0, WORLD_W - VIEW_W), math.clamp(g.cam.y - VIEW_H / 2, 0, WORLD_H - VIEW_H)}
    o = {math.floor(o.x), math.floor(o.y)}
    ve.post2d_begin(&g.post, ren, VIEW_W, VIEW_H)
    src := SDL.Rect{i32(o.x), i32(o.y), VIEW_W, VIEW_H}
    SDL.RenderCopy(ren, g.track, &src, nil)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    for &c, i in s.cars {
        p := c.v.pos - o
        deg := f64(c.v.heading * 180 / math.PI)
        sh := SDL.FRect{p.x - 9 + 2, p.y - 5 + 3, 18, 10}
        SDL.SetTextureColorMod(g.cars[i], 0, 0, 0); SDL.SetTextureAlphaMod(g.cars[i], 90)
        SDL.RenderCopyExF(ren, g.cars[i], nil, &sh, deg, nil, .NONE)
        SDL.SetTextureColorMod(g.cars[i], 255, 255, 255); SDL.SetTextureAlphaMod(g.cars[i], 255)
        dst := SDL.FRect{p.x - 9, p.y - 5, 18, 10}
        SDL.RenderCopyExF(ren, g.cars[i], nil, &dst, deg, nil, .NONE)
    }
    ve.particle_emitter_draw(&g.dust, ren, o)
    ve.post2d_end(&g.post, ren)

    ui := &g.ui
    ve.ui_hud_begin(ui)
    order: [CARS]int
    laps: [CARS]ve.Race2D_Lap
    for c, i in s.cars { laps[i] = c.lap }
    ve.race2d_order(laps[:], order[:])
    pos := 1
    for k, i in order { if k == 0 { pos = i + 1 } }
    me := &s.cars[0]
    ve.ui_rect(ui, {6, 6, 120, 44}, {16, 14, 12, 170})
    ve.ui_text_scaled(ui, 12, 9, fmt.tprintf("Lap %d/%d", min(me.lap.lap + 1, LAPS), LAPS), INK, 1, SH)
    ve.ui_text_scaled(ui, 76, 9, ordinal(pos), {255, 214, 120, 255}, 1, SH)
    ve.ui_text_scaled(ui, 12, 25, fmt.tprintf("%.1f s", me.lap.finished ? me.lap.finish_t : s.time), INK, 0.8, SH)
    ve.ui_text_scaled(ui, 12, 36, me.lap.best_lap > 0 ? fmt.tprintf("best %.2f", me.lap.best_lap) : "best --", INK, 0.7, SH)
    ve.ui_text_scaled(ui, 76, 25, fmt.tprintf("%3.0f", abs(ve.vehicle2d_speed(&me.v)) * 0.6), INK, 0.8, SH)
    ve.ui_text_scaled(ui, 98, 27, "km/h", INK, 0.6, SH)
    // minimap
    MW, MH :: 112, 77
    mx, my := f32(VIEW_W - MW - 6), f32(6)
    k := f32(MW) / WORLD_W
    ve.ui_rect(ui, {mx, my, MW, MH}, {16, 14, 12, 160})
    t := &s.track
    for i := 0; i < len(t.pts); i += 3 { p := t.pts[i]; ve.ui_rect(ui, {mx + p.x * k - 1, my + p.y * k - 1, 2, 2}, {200, 200, 205, 220}) }
    for i := CARS - 1; i >= 0; i -= 1 {
        c := &s.cars[i]
        col := COLORS[i]
        ve.ui_rect(ui, {mx + c.v.pos.x * k - 2, my + c.v.pos.y * k - 2, 4, 4}, {col.r, col.g, col.b, 255})
    }
    if g.wait > 0 {
        n := int(math.ceil(g.wait / (COUNTDOWN / 3)))
        msg := n > 0 ? fmt.tprintf("%d", n) : "GO"
        ve.ui_text_scaled(ui, (VIEW_W - ve.ui_text_size(ui, msg, 3).x) / 2, 90, msg, {255, 214, 120, 255}, 3, SH)
    } else if me.lap.finished {
        msg := fmt.tprintf("Finished %s  (R: new race)", ordinal(pos))
        ve.ui_text_scaled(ui, (VIEW_W - ve.ui_text_size(ui, msg, 1.4).x) / 2, 100, msg, INK, 1.4, SH)
    } else if g.lap_flash > 0 && me.lap.lap > 0 {
        msg := fmt.tprintf("Lap %.2f", me.lap.last_lap)
        ve.ui_text_scaled(ui, (VIEW_W - ve.ui_text_size(ui, msg, 1.4).x) / 2, 60, msg, INK, 1.4, SH)
    }
    ve.game_menu_draw(&g.menu, ui, {VIEW_W, VIEW_H}, 1)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

game_render :: proc(e: ^ve.Engine, ren: ^SDL.Renderer) { draw(cast(^Game)e.user_data, ren) }
game_shutdown :: proc(e: ^ve.Engine) { game_teardown(cast(^Game)e.user_data) }

render_shot :: proc(path: string, at: f32, seed: u64, shot_menu: int) -> bool {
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
    game_setup(g, ren)
    defer game_teardown(g)
    if shot_menu >= 0 { menu_setup(g, false, ve.Game_Menu_Page(shot_menu)) }
    for g.sim.time < at && !finished(&g.sim) {
        step(g, ren, nil)
        if g.sim.ticks % 2 == 0 { frame(g, 2 * DT) }
    }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
