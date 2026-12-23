package __NAME__

// Window, input, drawing and HUD on the SDL 2D renderer. The frame is drawn
// at VIEW_W x VIEW_H and scaled to the window (SDL logical size).

import "core:fmt"
import "core:math"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

Game :: struct {
    e:        ^ve.Engine,
    sim:      Sim,
    cam:      ve.Camera2D,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    acc:      f64,
    data_dir: string, // per-user saves (ve.game_data_dir)
    notice:   string,
    notice_t: f32,
    mixer:    ve.Audio_Mixer, // buses: Music, Sfx, Ui (sounds are generated at start)
    art:      Art,            // sprite textures (art.odin)
    walk:     f32,            // where the hero is in the walk cycle
    spark:    [2]f32,         // where the last coin was, and how long its sparkle still shows
    spark_t:  f32,
    menu:     ve.Game_Menu,   // title / pause / settings / controls (menus.odin)
}

run_window :: proc() {
    g := new(Game)
    config := ve.EngineConfig{title = TITLE, width = VIEW_W * 2, height = VIEW_H * 2, target_fps = 60, app_id = "__NAME__"}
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
    camera_setup(g)
}

camera_setup :: proc(g: ^Game) {
    g.cam = ve.camera2d_make(VIEW_W / ZOOM, VIEW_H / ZOOM)
    ve.camera2d_set_bounds(&g.cam, ve.Rect2{0, 0, f32(g.sim.grid.width) * TILE, f32(g.sim.grid.height) * TILE})
    ve.camera2d_snap_to(&g.cam, {g.sim.body.x, g.sim.body.y})
}

// Play again: a fresh simulation in the same window.
game_restart :: proc(g: ^Game) {
    sim_destroy(&g.sim)
    g.sim = {}
    sim_init(&g.sim)
    camera_setup(g)
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    SDL.RenderSetLogicalSize(e.renderer, VIEW_W, VIEW_H)
    game_setup(g)
    // sound: all generated, nothing to license (swap in your own files with ve.audio_load_sound)
    g.mixer = ve.audio_mixer_make()
    g.mixer.bus[.Music] = 0.6
    ve.audio_synth_register(&e.audio, "land", .Land, 2)
    ve.audio_sfx_register(&e.audio, "click", .Click, 1)
    ve.audio_sfx_register(&e.audio, "pickup", .Pickup, 2) // plays as "pickup_0", "pickup_1"
    ve.audio_sfx_register(&e.audio, "win", .Power_Up, 1)
    ve.audio_sfx_register(&e.audio, "hurt", .Hurt, 2) // lesson 3
    if ve.audio_music_register(&e.audio, "theme", seed = 5, bpm = 96) { ve.audio_mixer_music(&e.audio, &g.mixer, "theme", 1, fade_ms = 2000) }
    settings_load(g) // volumes, window mode and rebound controls (settings.cfg, controls.cfg)
    menu_open(g, .Title)
}

game_update :: proc(e: ^ve.Engine, dt: f64) {
    g := cast(^Game)e.user_data
    held :: proc(g: ^Game, a: string) -> bool { return ve.input_action_held(&g.controls, &g.e.input, a) }
    // menus first: while one is open the simulation waits (the view is logical size, so mouse units match)
    if menu_update(g, 1) {
        ve.audio_mixer_step(&g.mixer, STEP)
        ve.audio_mixer_apply(&e.audio, &g.mixer)
        return
    }
    if g.sim.won && ve.input_action_pressed(&g.controls, &e.input, "menu_confirm") { game_restart(g) }
    in_: Sim_Input
    in_.move_x = ve.input_axis_value(&g.controls, &e.input, "move") // keys and stick (CONTROLS)
    in_.jump = ve.input_action_pressed(&g.controls, &e.input, "jump")
    in_.jump_held = held(g, "jump")
    in_.drop = held(g, "down") && in_.jump
    quick_save_load(g)
    g.notice_t = max(g.notice_t - STEP, 0)
    jumps := g.sim.jumps
    sim_step(&g.sim, in_)
    if g.sim.jumps != jumps { ve.audio_mixer_play(&e.audio, &g.mixer, "land_1", .Sfx, 0.6) }
    // the simulation says what happened, here it gets its sound
    ev := g.sim.events
    if .Pickup in ev { ve.audio_mixer_play(&e.audio, &g.mixer, g.sim.steps % 2 == 0 ? "pickup_0" : "pickup_1", .Sfx) }
    if .Door_Open in ev || .Win in ev { ve.audio_mixer_play(&e.audio, &g.mixer, "win_0", .Sfx) }
    if .Hurt in ev { ve.audio_mixer_play(&e.audio, &g.mixer, "hurt_0", .Sfx) }
    if .Respawn in ev { g.notice, g.notice_t = "Try again", 2 }
    animate(g)
    ve.audio_mixer_step(&g.mixer, STEP)
    ve.audio_mixer_apply(&e.audio, &g.mixer)
    ve.camera2d_update(&g.cam, {g.sim.body.x + g.sim.body.w / 2, g.sim.body.y}, g.sim.state.facing, STEP)
}

// What moves on screen but does not matter to the game: the walk cycle and the coin's sparkle.
animate :: proc(g: ^Game) {
    g.walk += abs(g.sim.state.vel.x) * STEP / 9 // a new frame every 9 world pixels
    g.spark_t = max(g.spark_t - STEP, 0)
    if .Pickup in g.sim.events { g.spark, g.spark_t = {g.sim.body.x + 5, g.sim.body.y + 4}, 0.35 }
}

// The HUD reads the live action map, so its hints change with the bindings.
control_hint :: proc(controls: ^ve.Input_Action_Map) -> string {
    return fmt.tprintf("%s/%s move  ·  %s jump  ·  %s save  ·  %s load  ·  %s menu",
        ve.input_action_key_text(controls, "left"), ve.input_action_key_text(controls, "right"),
        ve.input_action_key_text(controls, "jump"), ve.input_action_key_text(controls, "save"),
        ve.input_action_key_text(controls, "load"), ve.input_action_key_text(controls, "pause"))
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    art_load(&g.art, ren)
    s := &g.sim
    o := ve.camera2d_view_origin(&g.cam)
    o = {math.floor(o.x * ZOOM) / ZOOM, math.floor(o.y * ZOOM) / ZOOM} // whole screen pixels: no seams between tiles
    draw_room(ren, o)
    draw_door(ren, o, s.door, door_open(s), s.time)
    for t, i in s.coins {
        if !t.enabled { continue } // taken
        turn := COIN_TURN[(int(s.time * 8) + i) % len(COIN_TURN)]
        world_sprite(ren, o, g.art.coin[turn], t.rect.x + 2, t.rect.y + 2 + math.round(math.sin(s.time * 3 + f32(i)) * 2))
    }
    if g.spark_t > 0 { // eight sparks fly out of a taken coin
        r := (0.35 - g.spark_t) * 60
        for i in 0 ..< 8 {
            a := f32(i) * math.TAU / 8
            world_rect(ren, o, g.spark.x + math.cos(a) * r, g.spark.y + math.sin(a) * r, 2, 2, {255, 230, 130, 255})
        }
    }
    draw_hazard(ren, o, s.hazard, s.time)
    frame := Hero_Frame.Stand
    if !s.state.grounded { frame = .Jump } else if abs(s.state.vel.x) > 10 { frame = WALK[int(g.walk) % len(WALK)] }
    b := s.body // 10 x 14; the sprite is 12 x 16 with its feet on the body's
    blink := s.hp.invuln_s > 0 && (s.steps / 4) % 2 == 0 // flicker while invulnerable
    if !blink { world_sprite(ren, o, g.art.hero[frame], b.x - 1, b.y + b.h - (HERO_TOP_H + HERO_LEGS_H), s.state.facing < 0) }
    // HUD in the engine's HUD font (light ink, drop shadow); scale 1 = 12 px lines in VIEW pixels
    ui := &g.ui
    ve.ui_hud_begin(ui)
    if !g.menu.open {
        ve.ui_text_scaled(ui, 10, 8, TITLE, ve.UI_HUD_INK, 1.5, ve.UI_HUD_SHADOW)
        coins := fmt.tprintf("Coins %d / %d", ve.inventory_count(&s.bag, "coin"), len(s.coins))
        ve.ui_text_scaled(ui, 10, 32, coins, {255, 214, 92, 255}, 1.25, ve.UI_HUD_SHADOW)
        goal := door_open(s) ? "The door is open!" : "Collect every coin to open the door"
        ve.ui_text_scaled(ui, 10, 50, goal, ve.UI_HUD_INK, 1, ve.UI_HUD_SHADOW)
        ve.ui_bar(ui, {10, 70, 120, 10}, ve.health_fraction(s.hp)) // lesson 3
        hint := control_hint(&g.controls)
        hs := ve.ui_text_size(ui, hint, 1)
        ve.ui_text_scaled(ui, (VIEW_W - hs.x) / 2, VIEW_H - hs.y - 8, hint, {200, 204, 212, 230}, 1, ve.UI_HUD_SHADOW)
        if g.notice_t > 0 {
            ns := ve.ui_text_size(ui, g.notice, 1.5)
            ve.ui_text_scaled(ui, (VIEW_W - ns.x) / 2, 40, g.notice, ve.UI_HUD_INK, 1.5, ve.UI_HUD_SHADOW)
        }
        if s.won { draw_win(g, ui) }
    }
    menu_draw(g, ui, {VIEW_W, VIEW_H}, 1.25)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
}

// Lesson 2: a spiky ball that hovers along its row.
draw_hazard :: proc(ren: ^SDL.Renderer, o: [2]f32, h: ve.AABB, time: f32) {
    x, y := h.x, h.y + math.round(math.sin(time * 6))
    world_rect(ren, o, x + 5, y - 2, 2, 16, {176, 42, 92, 255}) // spikes
    world_rect(ren, o, x - 2, y + 5, 16, 2, {176, 42, 92, 255})
    world_rect(ren, o, x + 1, y + 1, 10, 10, {226, 66, 116, 255})
    world_rect(ren, o, x + 2, y + 2, 8, 2, {255, 140, 168, 255})
    world_rect(ren, o, x + 3, y + 5, 2, 3, {40, 28, 44, 255}) // eyes
    world_rect(ren, o, x + 7, y + 5, 2, 3, {40, 28, 44, 255})
}

draw_win :: proc(g: ^Game, ui: ^ve.Ui) {
    ve.ui_rect(ui, {VIEW_W / 2 - 150, 226, 300, 96}, {16, 14, 26, 225})
    lines := [?]string{
        "You made it out!",
        fmt.tprintf("%d coins in %.1f seconds", len(g.sim.coins), g.sim.time),
        fmt.tprintf("%s: play again", ve.input_action_key_text(&g.controls, "menu_confirm")),
    }
    y := f32(238)
    for line, i in lines {
        scale := f32(i == 0 ? 2 : 1.25)
        size := ve.ui_text_size(ui, line, scale)
        ve.ui_text_scaled(ui, (VIEW_W - size.x) / 2, y, line, i == 0 ? {255, 214, 92, 255} : ve.UI_HUD_INK, scale, ve.UI_HUD_SHADOW)
        y += size.y + 6
    }
}

game_render :: proc(e: ^ve.Engine, ren: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    draw(g, ren)
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    ve.ui_destroy(&g.ui)
    ve.input_action_map_destroy(&g.controls)
    sim_destroy(&g.sim)
}

// One frame to a BMP through SDL's software renderer: no window, no GPU.
// steps: how far into the smoke route (main.odin) the frame is taken;
// menu: a Page (menus.odin) to show over the frame, or -1.
render_shot :: proc(path: string, steps: int, menu := -1) -> bool {
    g := new(Game)
    defer free(g)
    game_setup(g)
    if menu >= 0 {
        menu_init(g) // deterministic shots use defaults and never create the player's data folder
        menu_open(g, Page(menu))
    }
    defer { ve.ui_destroy(&g.ui); ve.input_action_map_destroy(&g.controls); sim_destroy(&g.sim) }
    for i in 0 ..< steps {
        sim_step(&g.sim, smoke_input(i))
        animate(g)
        ve.camera2d_update(&g.cam, {g.sim.body.x + g.sim.body.w / 2, g.sim.body.y}, g.sim.state.facing, STEP)
    }
    // window size (2x), scaled like the game window, so HUD text is baked at the size players see
    surf := SDL.CreateRGBSurfaceWithFormat(0, VIEW_W * 2, VIEW_H * 2, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    defer ve.ui_draw_sdl_release()
    SDL.RenderSetLogicalSize(ren, VIEW_W, VIEW_H)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

// F5 / F9: quick save and load in the per-user data directory.
quick_save_load :: proc(g: ^Game) {
    if len(g.data_dir) == 0 { g.data_dir = ve.game_data_dir("voidengine", "__NAME__") }
    if ve.input_action_pressed(&g.controls, &g.e.input, "save") {
        w: ve.Ser_Writer
        defer ve.ser_writer_destroy(&w)
        sim_save(&g.sim, &w)
        err := ve.save_write(g.data_dir, "quick", SAVE_MAGIC, SAVE_VERSION, fmt.tprintf("%.0f s", g.sim.time), w.buf[:])
        g.notice = err == .None ? "Saved" : "Save failed"
        g.notice_t = 2
        ve.audio_mixer_play(&g.e.audio, &g.mixer, "click_0", .Ui)
    }
    if ve.input_action_pressed(&g.controls, &g.e.input, "load") {
        slot, err := ve.save_read(g.data_dir, "quick", SAVE_MAGIC)
        if err == .None {
            g.notice = slot.version == SAVE_VERSION && sim_load(&g.sim, slot.payload) ? (slot.recovered ? "Loaded (from backup)" : "Loaded") : "That save is from another version"
            ve.save_slot_destroy(&slot)
        } else {
            g.notice = err == .Not_Found ? fmt.tprintf("No save yet (%s)", ve.input_action_key_text(&g.controls, "save")) : "Save damaged"
        }
        g.notice_t = 2
        ve.audio_mixer_play(&g.e.audio, &g.mixer, "click_0", .Ui)
    }
}
