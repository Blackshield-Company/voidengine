package topdown_rpg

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
attack: J F PAD_X
dash: SPACE PAD_A
talk: E PAD_Y
save: F5
load: F9
post: F7
lights: F8
quit: ESCAPE PAD_BACK
axis move_x: -left +right PAD_LEFTX
axis move_y: -up +down PAD_LEFTY
`

Game :: struct {
    e:        ^ve.Engine,
    sim:      Sim,
    seed:     u64,
    cam:      ve.Camera2D,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    time:     f32,
    talk_t:   f32, // > 0: the warden's line is on screen
    notices:  ve.Ui_Notices,
    post:     ve.Post2D,
    lights:   ve.Light2D_Map,
    sparks, dust: ve.ParticleEmitter,
    tex:      Sprites,
    data_dir: string,
}

Sprites :: struct { hero, slime, warden, key: ^SDL.Texture }

PAL := [?]ve.Pixel_Color{
    {'k', {20, 18, 24, 255}}, {'s', {196, 200, 212, 255}}, {'S', {136, 142, 160, 255}}, {'r', {170, 28, 36, 255}},
    {'f', {230, 196, 160, 255}}, {'g', {96, 190, 88, 255}}, {'G', {52, 120, 60, 255}}, {'w', {236, 250, 230, 255}},
    {'b', {84, 60, 40, 255}}, {'y', {236, 196, 72, 255}}, {'Y', {170, 120, 30, 255}}, {'c', {58, 72, 120, 255}},
}

HERO_ROWS := [?]string{
    "....kkkk....",
    "...kssssk...",
    "..kssSSssk..",
    "..ksSkkSsk..",
    "..kssssssk..",
    "...kssssk...",
    "..krrsSrrk..",
    ".ksrrrrrrsk.",
    ".ksrrssrrsk.",
    "..krrrrrrk..",
    "..kSSkkSSk..",
    "..kkk..kkk..",
}
SLIME_ROWS := [?]string{
    "....kkkk....",
    "..kkggggkk..",
    ".kggwgggggk.",
    ".kgwwggggGk.",
    "kggggkggkgGk",
    "kggggkggkgGk",
    "kgggggggggGk",
    "kGgggggggGGk",
    ".kGGGGGGGGk.",
    "..kkkkkkkk..",
}
WARDEN_ROWS := [?]string{
    "....kkkk....",
    "...kffffk...",
    "...kfkkfk...",
    "...kffffk...",
    "..kbbbbbbk..",
    ".kbccccccbk.",
    ".kbccyyccbk.",
    ".kbccccccbk.",
    "..kccccccbk.",
    "..kbbbbbbk..",
    "..kcck.kcck.",
    "..kkk...kkk.",
    "............",
    "............",
}
KEY_ROWS := [?]string{
    ".kkk.......",
    "kyYyk......",
    "kY.Ykkkkkkk",
    "kyYyyyyyyyk",
    ".kkk.kYk.Yk",
    ".....k.k.k.",
}

run_window :: proc(seed: u64) {
    g := new(Game)
    g.seed = seed
    config := ve.EngineConfig{title = TITLE, width = VIEW_W * 3, height = VIEW_H * 3, target_fps = 60, app_id = "topdown_rpg"}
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
    g.cam = ve.camera2d_make(VIEW_W, VIEW_H)
    ve.camera2d_set_bounds(&g.cam, ve.Rect2{0, 0, f32(g.sim.grid.width) * TILE, f32(g.sim.grid.height) * TILE})
    ve.camera2d_snap_to(&g.cam, ve.topdown_centre(g.sim.hero.body))
    ve.ui_init(&g.ui)
    if post_look != "off" { g.post.settings, _ = ve.post2d_from_look_name(post_look) }
    ve.light2d_occluders_from_grid(&g.lights, &g.sim.grid)
    g.sparks = ve.particle_preset_sparks()
    g.dust = ve.particle_preset_dust({120, 116, 110})
    ve.particle_emitter_seed(&g.sparks, g.seed)
    ve.particle_emitter_seed(&g.dust, g.seed + 1)
    g.tex = {
        hero = ve.pixel_sprite_texture(ren, HERO_ROWS[:], PAL[:]),
        slime = ve.pixel_sprite_texture(ren, SLIME_ROWS[:], PAL[:]),
        warden = ve.pixel_sprite_texture(ren, WARDEN_ROWS[:], PAL[:]),
        key = ve.pixel_sprite_texture(ren, KEY_ROWS[:], PAL[:]),
    }
}

game_teardown :: proc(g: ^Game) {
    for t in ([]^SDL.Texture{g.tex.hero, g.tex.slime, g.tex.warden, g.tex.key}) { if t != nil { SDL.DestroyTexture(t) } }
    ve.post2d_destroy(&g.post)
    ve.light2d_destroy(&g.lights)
    ve.particle_emitter_destroy(&g.sparks)
    ve.particle_emitter_destroy(&g.dust)
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
    sim_destroy(&g.sim)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    SDL.RenderSetLogicalSize(e.renderer, VIEW_W, VIEW_H)
    game_setup(g, e.renderer)
}

game_update :: proc(e: ^ve.Engine, dt: f64) {
    g := cast(^Game)e.user_data
    pressed :: proc(g: ^Game, a: string) -> bool { return ve.input_action_pressed(&g.controls, &g.e.input, a) }
    if ve.input_action_held(&g.controls, &e.input, "quit") { e.running = false }
    if pressed(g, "post") { g.post.settings.enabled = !g.post.settings.enabled && post_look != "off" }
    if pressed(g, "lights") { lights_on = !lights_on }
    quick_save_load(g)
    in_ := Sim_Input{
        move = ve.input_axis_vector(&g.controls, &e.input, "move_x", "move_y"),
        attack = pressed(g, "attack"),
        dash = pressed(g, "dash"),
        talk = pressed(g, "talk"),
    }
    sim_step(&g.sim, in_)
    react(g)
    tick(g, STEP)
}

tick :: proc(g: ^Game, dt: f32) {
    g.time += dt
    g.talk_t = max(g.talk_t - dt, 0)
    ve.ui_notices_tick(&g.notices, dt)
    ve.particle_emitter_step(&g.sparks, dt)
    ve.particle_emitter_step(&g.dust, dt)
    ve.camera2d_update(&g.cam, ve.topdown_centre(g.sim.hero.body), 0, dt)
}

react :: proc(g: ^Game) {
    s := &g.sim
    ev := s.events
    hc := ve.topdown_centre(s.hero.body)
    if .Talk in ev { g.talk_t = 3 }
    if .Hit_Slime in ev {
        f := s.hero.mover.facing
        at := hc + f * 14
        ve.particle_burst_dir(&g.sparks, at, 12, math.atan2(f.y, f.x), 1.8)
        ve.camera2d_add_trauma(&g.cam, 0.2)
    }
    if .Hero_Hurt in ev { ve.camera2d_add_trauma(&g.cam, 0.35) }
    if .Dash in ev { ve.particle_burst_dir(&g.dust, {hc.x, s.hero.body.y + s.hero.body.h}, 8, -math.PI / 2, 2.6) }
    if .Slime_Died in ev { ve.particle_burst_dir(&g.dust, hc + s.hero.mover.facing * 16, 10, -math.PI / 2, 3) }
    if .Key_Drop in ev { ve.ui_notice_push(&g.notices, "The last slime dropped a key", 3) }
    if .Key_Taken in ev { ve.ui_notice_push(&g.notices, "Cellar key", 2) }
    if .Door_Open in ev { ve.ui_notice_push(&g.notices, "The iron door opens", 2.5) }
    if .Exit in ev { ve.ui_notice_push(&g.notices, "Out of the cellar", 4) }
}

hash01 :: proc(x, y: int) -> f32 { h := u32(x * 73856093 ~ y * 19349663); h ~= h >> 13; h *= 0x5bd1e995; h ~= h >> 15; return f32(h & 0xffff) / 65535 }

fill :: proc(ren: ^SDL.Renderer, x, y, w, h: f32, c: [3]u8, a: u8 = 255) {
    SDL.SetRenderDrawColor(ren, c.r, c.g, c.b, a)
    r := SDL.FRect{x, y, w, h}
    SDL.RenderFillRectF(ren, &r)
}

tile_at :: proc(x, y: int) -> u8 {
    if y < 0 || y >= len(LEVEL) || x < 0 || x >= len(LEVEL[y]) { return '#' }
    return LEVEL[y][x]
}

draw_world :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.sim
    o := ve.camera2d_view_origin(&g.cam)
    o = {math.floor(o.x), math.floor(o.y)}
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    fill(ren, 0, 0, VIEW_W, VIEW_H, {12, 11, 14})
    x0, y0 := int(o.x / TILE), int(o.y / TILE)
    for ty in y0 ..= y0 + VIEW_H / int(TILE) + 1 {
        for tx in x0 ..= x0 + VIEW_W / int(TILE) + 1 {
            c := tile_at(tx, ty)
            px, py := f32(tx) * TILE - o.x, f32(ty) * TILE - o.y
            v := hash01(tx, ty)
            switch c {
            case '#':
                // wall top, with a brick face where the floor is below
                k := u8(8 * v)
                fill(ren, px, py, TILE, TILE, {32 + k, 30 + k, 38 + k})
                if tile_at(tx, ty + 1) != '#' {
                    fill(ren, px, py + 8, TILE, 8, {88 + k, 78 + k, 74 + k})
                    fill(ren, px, py + 11, TILE, 1, {60, 52, 50})
                    fill(ren, px + (ty % 2 == 0 ? 4 : 11), py + 8, 1, 3, {60, 52, 50})
                    fill(ren, px + (ty % 2 == 0 ? 11 : 4), py + 12, 1, 4, {60, 52, 50})
                }
            case 'D':
                if s.key_state == 3 { fill(ren, px, py, TILE, TILE, {70, 64, 60}); break }
                fill(ren, px, py, TILE, TILE, {60, 44, 34})
                for i in 0 ..< 4 { fill(ren, px + 1 + f32(i) * 4, py, 2, TILE, {140, 140, 150}) }
            case 'w':
                fill(ren, px, py, TILE, TILE, {40, 70, 96})
                if math.sin(g.time * 2 + f32(tx) * 1.7 + f32(ty)) > 0.6 { fill(ren, px + 3, py + 6, 6, 1, {120, 170, 200}) }
            case:
                k := u8(10 * v)
                fill(ren, px, py, TILE, TILE, {78 + k, 72 + k, 68 + k})
                fill(ren, px, py, TILE, 1, {64, 58, 56}); fill(ren, px, py, 1, TILE, {64, 58, 56})
                if c == 'X' { for i in 0 ..< 4 { fill(ren, px + 1, py + 2 + f32(i) * 4, 14, 2, {40 - u8(i) * 8, 36 - u8(i) * 8, 34 - u8(i) * 8}) } }
            }
            if c == 'T' { // torch on the wall above
                fill(ren, px + 7, py - 6, 2, 5, {90, 60, 30})
                fl := 1 + 0.4 * math.sin(g.time * 13 + f32(tx))
                fill(ren, px + 6, py - 9 - fl, 4, 3 + fl, {255, 190, 80})
            }
        }
    }
    // key on the floor (bobbing)
    if s.key_state == 1 {
        b := math.sin(g.time * 4) * 1.5
        ve.pixel_sprite_draw(ren, g.tex.key, i32(s.key_pos.x - 5 - o.x), i32(s.key_pos.y - 3 - o.y + b), 1)
    }
    ve.particle_emitter_draw(&g.dust, ren, o)
    // actors, sorted by y (warden, slimes, hero)
    ve.pixel_sprite_draw(ren, g.tex.warden, i32(s.warden.x - o.x), i32(s.warden.y - o.y), 1)
    for &a in s.slimes {
        if a.hp.dead { continue }
        squash := math.sin(g.time * 6 + a.home.x) * 0.5
        tint := a.hurt_s < 0.12 ? [4]u8{255, 120, 120, 255} : [4]u8{255, 255, 255, 255}
        fill(ren, a.body.x - o.x + 1, a.body.y - o.y + a.body.h - 2, a.body.w - 2, 3, {0, 0, 0}, 90)
        ve.pixel_sprite_draw(ren, g.tex.slime, i32(a.body.x - o.x), i32(a.body.y - o.y - 1 + squash), 1, false, tint)
    }
    h := &s.hero
    flash := h.hurt_s < 0.5 && int(h.hurt_s * 20) % 2 == 0
    if !flash {
        fill(ren, h.body.x - o.x + 1, h.body.y - o.y + h.body.h - 2, h.body.w - 2, 3, {0, 0, 0}, 90)
        ve.pixel_sprite_draw(ren, g.tex.hero, i32(h.body.x - o.x), i32(h.body.y - o.y - 1), 1, h.mover.facing.x < 0)
    }
    if h.atk.phase == .Active || h.atk.phase == .Recovery { // the blade's arc
        hb := ve.topdown_melee_rect(h.body, h.mover.facing, HERO_SWING.reach, 16)
        fill(ren, hb.x - o.x, hb.y - o.y, hb.w, hb.h, {230, 236, 255}, h.atk.phase == .Active ? 110 : 40)
    }
    // lights: torches (walls cast shadows), the key's glint, the hero's lantern
    if lights_on {
        ve.light2d_begin(&g.lights, {112, 110, 126})
        for row, y in LEVEL {
            for c, x in row {
                if c != 'T' { continue }
                f := 0.88 + 0.08 * math.sin(g.time * 9 + f32(x)) + 0.04 * math.sin(g.time * 23 + f32(y))
                ve.light2d_add(&g.lights, {pos = {f32(x) * TILE + 8, f32(y) * TILE + 2}, radius = 160, color = {255, 178, 104}, intensity = f, glow = 0.35 * f, glow_radius = 22})
            }
        }
        ve.light2d_add(&g.lights, {pos = ve.topdown_centre(h.body), radius = 96, color = {210, 196, 170}, intensity = 0.7})
        if s.key_state == 1 { ve.light2d_add(&g.lights, {pos = s.key_pos, radius = 30, color = {255, 220, 120}, intensity = 0.8, glow = 0.4}) }
        ve.light2d_apply(&g.lights, ren, VIEW_W, VIEW_H, o)
    }
    ve.particle_emitter_draw(&g.sparks, ren, o)
}

draw_hud :: proc(g: ^Game, ren: ^SDL.Renderer) {
    s := &g.sim
    ui := &g.ui
    INK :: ve.Ui_Color{236, 232, 222, 255}
    SH :: ve.Ui_Color{0, 0, 0, 170}
    ve.ui_hud_begin(ui)
    for i in 0 ..< int(s.hero.hp.max_hp) {
        tint := f32(i) < s.hero.hp.hp ? ve.Ui_Color{226, 60, 64, 255} : ve.Ui_Color{70, 60, 66, 200}
        ve.ui_image(ui, {8 + f32(i) * 13, 6, 12, 12}, ve.ui_icon(.Heart), tint)
    }
    if s.key_state == 2 { ve.ui_icon_label(ui, 8, 22, ve.ui_icon(.Key), "Cellar key", 1, {240, 210, 110, 255}, SH) }
    goal := !s.talked ? "Talk to the warden (E)" : alive_slimes(s) > 0 ? fmt.tprintf("Slimes left: %d", alive_slimes(s)) : s.key_state == 1 ? "Take the key" : s.key_state == 2 ? "Open the iron door" : "Take the stairs out"
    gw := ve.ui_text_size(ui, goal, 1)
    ve.ui_text_scaled(ui, VIEW_W - gw.x - 8, 6, goal, INK, 1, SH)
    if g.talk_t > 0 {
        r := ve.Ui_Rect{40, VIEW_H - 62, VIEW_W - 80, 50}
        ve.ui_rect(ui, r, {14, 14, 22, 220})
        ve.ui_rect(ui, {r.x, r.y, r.w, 1}, {200, 170, 110, 255})
        ve.ui_text_scaled(ui, r.x + 8, r.y + 6, "Warden", {240, 200, 120, 255}, 1, SH)
        ve.ui_text_scaled(ui, r.x + 8, r.y + 22, "Slimes got into the cellar. Clear them out;", INK, 1, SH)
        ve.ui_text_scaled(ui, r.x + 8, r.y + 34, "one of them swallowed the key to the iron door.", INK, 1, SH)
    }
    ve.ui_notices_draw(ui, &g.notices, .Top, {VIEW_W, VIEW_H}, 24, 1)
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

// The autopilot plays up to a moment, then one frame to a BMP through SDL's
// software renderer (no window, no GPU), at window size (3x) like the game.
render_shot :: proc(path, at: string, seed: u64) -> bool {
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
    stop := proc(s: ^Sim, at: string) -> bool {
        switch at {
        case "start": return s.talked
        case "door": return s.key_state == 3
        }
        return s.kills >= 2 && s.hero.atk.phase == .Active // fight: mid-swing after the second kill
    }
    for i := 0; i < 60 * 120 && !g.sim.done; i += 1 {
        sim_step(&g.sim, autopilot(&g.sim))
        react(g)
        tick(g, STEP)
        if stop(&g.sim, at) { break }
    }
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

// F5 / F9: quick save and load in the per-user data directory.
quick_save_load :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "topdown_rpg") }
    if ve.input_action_pressed(&g.controls, &g.e.input, "save") {
        w: ve.Ser_Writer
        defer ve.ser_writer_destroy(&w)
        sim_save(&g.sim, &w)
        err := ve.save_write(g.data_dir, "quick", SAVE_MAGIC, SAVE_VERSION, fmt.tprintf("%d slimes left", alive_slimes(&g.sim)), w.buf[:])
        ve.ui_notice_push(&g.notices, err == .None ? "Saved" : "Save failed", 2)
    }
    if ve.input_action_pressed(&g.controls, &g.e.input, "load") {
        slot, err := ve.save_read(g.data_dir, "quick", SAVE_MAGIC)
        if err != .None { ve.ui_notice_push(&g.notices, err == .Not_Found ? "No save yet (F5)" : "Save damaged", 2); return }
        defer ve.save_slot_destroy(&slot)
        // rebuild the level, then load the moving parts into it
        sim_destroy(&g.sim)
        sim_init(&g.sim, g.seed)
        ok := slot.version == SAVE_VERSION && sim_load(&g.sim, slot.payload)
        ve.light2d_occluders_from_grid(&g.lights, &g.sim.grid)
        ve.ui_notice_push(&g.notices, ok ? "Loaded" : "That save is from another version", 2)
    }
}
