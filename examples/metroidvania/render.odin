package metroidvania

// Window, input, rooms drawn from their tile strings, shrines, the bell, the
// player with a dash trail, lights, dust, the map, HUD, fades, save / load
// and offscreen shots.

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
left: A LEFT PAD_DPAD_LEFT PAD_LEFTX-
right: D RIGHT PAD_DPAD_RIGHT PAD_LEFTX+
jump: Z SPACE UP W PAD_A
dash: X LSHIFT RSHIFT PAD_X PAD_LEFTSHOULDER
map: M TAB PAD_BACK
save: F5
load: F9
pause: ESCAPE PAD_START
` + ve.UI_MENU_CONTROLS_DEFAULT

Palette :: struct { rock, rock_hi, back, back_hi: [3]u8, ambient: [3]u8 }

PALETTES := [Room_Id]Palette{
    .Hall    = {rock = {120, 112, 132}, rock_hi = {176, 168, 186}, back = {22, 20, 30}, back_hi = {40, 38, 52}, ambient = {150, 146, 178}},
    .Gallery = {rock = {136, 118, 96}, rock_hi = {196, 172, 136}, back = {26, 22, 20}, back_hi = {48, 40, 36}, ambient = {170, 152, 140}},
    .Cistern = {rock = {84, 124, 136}, rock_hi = {140, 186, 196}, back = {12, 24, 30}, back_hi = {26, 44, 54}, ambient = {120, 156, 176}},
    .Shaft   = {rock = {110, 104, 124}, rock_hi = {166, 158, 182}, back = {18, 16, 24}, back_hi = {34, 30, 44}, ambient = {140, 140, 170}},
    .Belfry  = {rock = {150, 126, 98}, rock_hi = {210, 180, 136}, back = {30, 24, 22}, back_hi = {54, 44, 40}, ambient = {190, 168, 146}},
}

Game :: struct {
    e:        ^ve.Engine,
    sim:      Sim,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    post:     ve.Post2D,
    lights:   ve.Light2D_Map,
    dust:     ve.ParticleEmitter,
    notices:  ve.Ui_Notices,
    trail:    [6][2]f32,
    trail_n:  int,
    time:     f32,
    big_map:  bool,
    acc:      f32,
    data_dir: string,
    menu:     ve.Game_Menu,
}

run_window :: proc(seed: u64) {
    g := new(Game)
    config := ve.EngineConfig{title = TITLE, width = VIEW_W * 3, height = VIEW_H * 3, target_fps = 60, app_id = "metroidvania"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{init = game_init, update = game_update, render = game_render, shutdown = game_shutdown}
    ve.engine_run(e)
}

game_setup :: proc(g: ^Game) {
    sim_init(&g.sim)
    ve.input_action_map_load_text(&g.controls, CONTROLS)
    ve.ui_init(&g.ui)
    g.dust = ve.particle_preset_dust({170, 160, 150})
    ve.particle_emitter_seed(&g.dust, 5)
    if post_look != "off" { g.post.settings, _ = ve.post2d_from_look_name(post_look) }
}

game_teardown :: proc(g: ^Game) {
    sim_destroy(&g.sim)
    ve.particle_emitter_destroy(&g.dust)
    ve.post2d_destroy(&g.post)
    ve.light2d_destroy(&g.lights)
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    SDL.RenderSetLogicalSize(e.renderer, VIEW_W, VIEW_H)
    game_setup(g)
    sound_init(e) // audio.odin
    menu_setup(g, true, .Title)
}

pressed :: proc(g: ^Game, action: string) -> bool { return ve.input_action_pressed(&g.controls, &g.e.input, action) }
held :: proc(g: ^Game, action: string) -> bool { return ve.input_action_held(&g.controls, &g.e.input, action) }

game_update :: proc(e: ^ve.Engine, dt: f64) {
    g := cast(^Game)e.user_data
    if menu_update(g) { return }
    if pressed(g, "map") { g.big_map = !g.big_map }
    if pressed(g, "save") { quick_save(g) }
    if pressed(g, "load") { quick_load(g) }
    inp := Sim_Input{
        move_x = (held(g, "right") ? 1 : 0) - (held(g, "left") ? 1 : 0),
        jump = pressed(g, "jump"),
        jump_held = held(g, "jump"),
        dash = pressed(g, "dash"),
    }
    g.acc += min(f32(dt), 0.1)
    first := true
    for g.acc >= STEP {
        g.acc -= STEP
        step(g, inp)
        sound_step(g, STEP) // audio.odin
        if first { inp.jump, inp.dash = false, false; first = false } // presses count once
    }
}

step :: proc(g: ^Game, inp: Sim_Input) {
    s := &g.sim
    sim_step(s, inp)
    g.time += STEP
    ve.particle_emitter_step(&g.dust, STEP)
    ve.ui_notices_tick(&g.notices, STEP)
    f := feet(s)
    if .Land in s.events { ve.particle_burst_dir(&g.dust, f, 5, -math.PI / 2, 2.4) }
    if .Air_Jump in s.events { ve.particle_burst_dir(&g.dust, f, 6, math.PI / 2, 1.6) }
    if .Wall_Break in s.events {
        p, _ := marker(.Hall, 'P')
        for y in 12 ..< 16 { ve.particle_burst_dir(&g.dust, {2.5 * TILE, f32(y) * TILE + 8}, 10, math.PI, 1.6) }
        _ = p
        ve.ui_notice_push(&g.notices, "The cracked wall gives way", 2)
    }
    if .Pickup in s.events {
        ve.ui_notice_push(&g.notices, s.got[1] ? "Double jump: jump again in the air" : fmt.tprintf("Dash: %s (breaks cracked walls)", ve.input_action_key_text(&g.controls, "dash")), 3)
    }
    if .Bell in s.events { ve.ui_notice_push(&g.notices, "The bell rings over the water", 4) }
    if ve.platformer_dashing(&s.ms) {
        g.trail[g.trail_n % len(g.trail)] = {s.body.x, s.body.y}
        g.trail_n += 1
    } else if g.trail_n > 0 && g.time > 0 { g.trail_n = max(g.trail_n - 1, 0) }
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

fill :: proc(ren: ^SDL.Renderer, x, y, w, h: f32, c: [3]u8, a: u8 = 255) {
    SDL.SetRenderDrawColor(ren, c.r, c.g, c.b, a)
    r := SDL.FRect{x, y, w, h}
    SDL.RenderFillRectF(ren, &r)
}

hash01 :: proc(x, y: int) -> f32 { h := u32(x * 73856093 ~ y * 19349663); h ~= h >> 13; h *= 0x5bd1e995; h ~= h >> 15; return f32(h & 0xffff) / 65535 }

shade :: proc(c: [3]u8, k: f32) -> [3]u8 { return {u8(min(f32(c.r) * k, 255)), u8(min(f32(c.g) * k, 255)), u8(min(f32(c.b) * k, 255))} }

draw_room :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.sim
    pal := PALETTES[s.room]
    rows := ROOMS[s.room]
    // back wall: big bricks, arches
    for y in 0 ..< ROOM_H {
        for x in 0 ..< ROOM_W {
            off := (y % 2) * 8
            k := 0.85 + 0.3 * hash01(x + int(s.room) * 31, y)
            fill(ren, f32(x) * TILE, f32(y) * TILE, TILE, TILE, shade(pal.back, k))
            fill(ren, f32(x) * TILE + f32(off), f32(y) * TILE, 1, TILE, shade(pal.back, 0.7))
            fill(ren, f32(x) * TILE, f32(y) * TILE, TILE, 1, shade(pal.back, 0.75))
        }
    }
    for i in 0 ..< 3 {
        ax := 60 + f32(i) * 150
        for dy in 0 ..< 70 {
            hw := 24 * math.sqrt(max(1 - math.pow(f32(70 - dy) / 70, 2) * 0.6, 0))
            fill(ren, ax - hw, 60 + f32(dy), 2 * hw, 1, shade(pal.back, 0.55))
        }
        fill(ren, ax - 24, 130, 48, 60, shade(pal.back, 0.55))
    }
    if s.room == .Cistern { // still water at the bottom of the back wall
        for y in 0 ..< 3 { fill(ren, 0, 13 * TILE + f32(y) * 16, ROOM_W * TILE, 16, {30, 70, 90}, 90) }
    }
    // tiles
    for row, y in rows {
        for x in 0 ..< len(row) {
            px, py := f32(x) * TILE, f32(y) * TILE
            switch row[x] {
            case '#':
                k := 0.9 + 0.2 * hash01(x, y + 7)
                fill(ren, px, py, TILE, TILE, shade(pal.rock, k))
                above := y > 0 && rows[y - 1][x] != '#'
                if above { fill(ren, px, py, TILE, 3, pal.rock_hi); fill(ren, px, py + 3, TILE, 1, shade(pal.rock, 0.75)) }
                if x > 0 && rows[y][x - 1] != '#' { fill(ren, px, py, 1, TILE, shade(pal.rock, 0.6)) }
                if x < ROOM_W - 1 && rows[y][x + 1] != '#' { fill(ren, px + TILE - 1, py, 1, TILE, shade(pal.rock, 0.6)) }
                if y < ROOM_H - 1 && rows[y + 1][x] != '#' { fill(ren, px, py + TILE - 2, TILE, 2, shade(pal.rock, 0.5)) }
                fill(ren, px + 3 + hash01(x, y) * 8, py + 6 + hash01(y, x) * 6, 3, 2, shade(pal.rock, 0.7))
            case '=':
                fill(ren, px, py, TILE, 4, {120, 86, 54}); fill(ren, px, py, TILE, 1, {160, 120, 80})
                if x % 3 == 0 { fill(ren, px + 6, py + 4, 2, 6, {80, 58, 40}) }
            case 'C':
                if !s.broken[s.room] {
                    fill(ren, px, py, TILE, TILE, shade(pal.rock, 1.1))
                    fill(ren, px + 3, py + 2, 1, 7, {30, 26, 34}); fill(ren, px + 4, py + 8, 1, 6, {30, 26, 34}); fill(ren, px + 9, py + 5, 1, 8, {30, 26, 34})
                    fill(ren, px + 4, py + 8, 5, 1, {30, 26, 34})
                } else {
                    fill(ren, px + 2, py + 12, 5, 4, shade(pal.rock, 0.9)); fill(ren, px + 9, py + 13, 4, 3, shade(pal.rock, 0.8))
                }
            }
        }
    }
    // shrines and the bell
    for c in ([2]u8{'D', 'J'}) {
        p, ok := marker(s.room, c)
        if !ok { continue }
        taken := s.got[c == 'D' ? 0 : 1]
        fill(ren, p.x - 7, p.y - 6, 14, 6, {150, 140, 130})
        fill(ren, p.x - 5, p.y - 8, 10, 2, {180, 170, 160})
        if !taken {
            col := c == 'D' ? [3]u8{120, 220, 255} : [3]u8{150, 255, 150}
            bob := 2 * math.sin(g.time * 3)
            fill(ren, p.x - 4, p.y - 20 + bob, 8, 8, col)
            fill(ren, p.x - 2, p.y - 18 + bob, 4, 4, {255, 255, 255})
        }
    }
    if p, ok := marker(s.room, 'B'); ok {
        swing := s.rang ? 3 * math.sin(g.time * 6) : 0
        fill(ren, p.x - 1, 0, 2, p.y - 30, {60, 50, 40})
        for i in 0 ..< 18 {
            w := 6 + f32(i) * 0.9
            fill(ren, p.x - w / 2 + swing * f32(i) / 18, p.y - 30 + f32(i), w, 1, i < 2 ? [3]u8{250, 220, 120} : [3]u8{210, 160, 60})
        }
    }
}

draw_player :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.sim
    n := min(g.trail_n, len(g.trail))
    for i in 0 ..< n {
        t := g.trail[i]
        fill(ren, t.x, t.y + 4, BODY_W, BODY_H - 4, {120, 220, 255}, u8(40 + 20 * i))
    }
    b := s.body
    f := s.state.facing
    fill(ren, b.x, b.y + 8, b.w, b.h - 8, {56, 66, 96})                        // cloak
    fill(ren, b.x + 1, b.y + 1, b.w - 2, 9, {70, 80, 112})                      // hood
    fill(ren, b.x + (f > 0 ? 5 : 2), b.y + 4, 3, 3, {230, 200, 170})             // face
    fill(ren, b.x + (f > 0 ? 7 : 2), b.y + 5, 1, 1, {30, 30, 40})
    fill(ren, b.x + (f > 0 ? b.w : -3), b.y + 11, 3, 4, {255, 210, 120})         // lantern
    walk := s.state.grounded && abs(s.state.vel.x) > 10 ? f32(int(g.time * 10) % 2) * 2 : 0
    fill(ren, b.x + 1, b.y + b.h - 3, 3, 3 - walk / 2, {30, 30, 40}); fill(ren, b.x + b.w - 4, b.y + b.h - 3 + walk / 2, 3, 3, {30, 30, 40})
}

INK :: ve.Ui_Color{240, 236, 226, 255}
SH :: ve.Ui_Color{0, 0, 0, 200}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.sim
    ve.post2d_begin(&g.post, ren, VIEW_W, VIEW_H)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    draw_room(g, ren)
    ve.particle_emitter_draw(&g.dust, ren)
    draw_player(g, ren)
    pal := PALETTES[s.room]
    ve.light2d_begin(&g.lights, pal.ambient)
    f := feet(s)
    ve.light2d_add(&g.lights, {pos = {f.x + s.state.facing * 6, f.y - 10}, radius = 110, color = {255, 200, 130}, intensity = 0.85, glow = 0.35, glow_radius = 10})
    for c in ([2]u8{'D', 'J'}) {
        if p, ok := marker(s.room, c); ok && !s.got[c == 'D' ? 0 : 1] {
            ve.light2d_add(&g.lights, {pos = {p.x, p.y - 16}, radius = 120, color = c == 'D' ? [3]u8{120, 210, 255} : [3]u8{150, 255, 150}, intensity = 1, glow = 0.8, glow_radius = 12})
        }
    }
    if p, ok := marker(s.room, 'B'); ok { ve.light2d_add(&g.lights, {pos = {p.x, p.y - 20}, radius = 140, color = {255, 200, 110}, intensity = s.rang ? 1.2 : 0.6, glow = 0.4, glow_radius = 20}) }
    ve.light2d_apply(&g.lights, ren, VIEW_W, VIEW_H, {})
    if a := ve.room_transition_alpha(&s.rt); a > 0 { fill(ren, 0, 0, VIEW_W, VIEW_H, {0, 0, 0}, u8(a * 255)) }
    ve.post2d_end(&g.post, ren)

    ui := &g.ui
    ve.ui_hud_begin(ui)
    ve.ui_text_scaled(ui, 8, 6, ROOM_NAMES[s.room], INK, 1, SH)
    x := f32(8)
    if s.got[0] { ve.ui_rect(ui, {x, 22, 40, 12}, {40, 90, 120, 220}); ve.ui_text_scaled(ui, x + 5, 23, "DASH", INK, 0.75); x += 44 }
    if s.got[1] { ve.ui_rect(ui, {x, 22, 56, 12}, {50, 110, 60, 220}); ve.ui_text_scaled(ui, x + 5, 23, "DOUBLE", INK, 0.75) }
    cell := g.big_map ? f32(40) : f32(10)
    mw, mh := 8 * cell, 2 * cell
    origin := g.big_map ? [2]f32{(VIEW_W - mw) / 2, (VIEW_H - mh) / 2} : [2]f32{VIEW_W - mw - 8, 8}
    ve.ui_rect(ui, {origin.x - 4, origin.y - 4, mw + 8, mh + 8}, {10, 10, 16, g.big_map ? 230 : 160})
    ve.room_map_draw(ui, &s.map_, origin, cell, int(s.room), {f.x / (ROOM_W * TILE), (s.body.y + s.body.h / 2) / (ROOM_H * TILE)})
    if g.big_map {
        for r in Room_Id {
            if !ve.room_map_visited(&s.map_, int(r)) { continue }
            l := MAP_LAYOUT[int(r)]
            ve.ui_text_scaled(ui, origin.x + f32(l.cell.x) * cell + 4, origin.y + f32(l.cell.y) * cell + 3, ROOM_NAMES[r], INK, 0.75, SH)
        }
    }
    ve.ui_notices_draw(ui, &g.notices, .Bottom, {VIEW_W, VIEW_H}, 12, 1)
    ve.game_menu_draw(&g.menu, ui, {VIEW_W, VIEW_H}, 1)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

game_render :: proc(e: ^ve.Engine, ren: ^SDL.Renderer) { draw(cast(^Game)e.user_data, ren) }
game_shutdown :: proc(e: ^ve.Engine) { game_teardown(cast(^Game)e.user_data) }

SAVE_MAGIC :: u32(0x4c4c4542) // "BELL"
SAVE_VERSION :: u32(1)

quick_save :: proc(g: ^Game) {
    if ve.room_transition_busy(&g.sim.rt) { return }
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "metroidvania") }
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_save(&g.sim, &w)
    err := ve.save_write(g.data_dir, "quick", SAVE_MAGIC, SAVE_VERSION, ROOM_NAMES[g.sim.room], w.buf[:])
    ve.ui_notice_push(&g.notices, err == .None ? "Saved" : "Save failed", 1.5)
}

quick_load :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "metroidvania") }
    slot, err := ve.save_read(g.data_dir, "quick", SAVE_MAGIC)
    if err != .None { ve.ui_notice_push(&g.notices, err == .Not_Found ? fmt.tprintf("No save yet (%s)", ve.input_action_key_text(&g.controls, "save")) : "Save damaged", 1.5); return }
    defer ve.save_slot_destroy(&slot)
    ok := slot.version == SAVE_VERSION && sim_load(&g.sim, slot.payload)
    ve.ui_notice_push(&g.notices, ok ? "Loaded" : "Save from another version", 1.5)
}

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
    game_setup(g)
    defer game_teardown(g)
    if shot_menu >= 0 { menu_setup(g, false, ve.Game_Menu_Page(shot_menu)) }
    for g.sim.time < at && !g.sim.rang {
        inp, _ := auto_input(&g.sim)
        step(g, inp)
        auto_advance(&g.sim)
    }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
