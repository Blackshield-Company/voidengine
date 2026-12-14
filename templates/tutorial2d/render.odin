package __NAME__

// Window, input, drawing and HUD on the SDL 2D renderer. The frame is drawn
// at VIEW_W x VIEW_H and scaled to the window (SDL logical size).

import "core:fmt"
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
    menu:     ve.Game_Menu,   // shared menus.odin comes from the 2D template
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
    g.cam = ve.camera2d_make(VIEW_W, VIEW_H)
    ve.camera2d_set_bounds(&g.cam, ve.Rect2{0, 0, f32(g.sim.grid.width) * TILE, f32(g.sim.grid.height) * TILE})
    ve.camera2d_snap_to(&g.cam, {g.sim.body.x, g.sim.body.y})
    ve.ui_init(&g.ui)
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
    ve.audio_sfx_register(&e.audio, "pickup", .Pickup, 2) // lesson 3: plays as "pickup_0", "pickup_1"
    ve.audio_sfx_register(&e.audio, "hurt", .Hurt, 2)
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
    // lesson 3: sound and notices from the step's events
    ev := g.sim.events
    if .Pickup in ev { ve.audio_mixer_play(&e.audio, &g.mixer, g.sim.steps % 2 == 0 ? "pickup_0" : "pickup_1", .Sfx) }
    if .Hurt in ev { ve.audio_mixer_play(&e.audio, &g.mixer, "hurt_0", .Sfx) }
    if .Respawn in ev { g.notice, g.notice_t = "Try again", 2 }
    ve.audio_mixer_step(&g.mixer, STEP)
    ve.audio_mixer_apply(&e.audio, &g.mixer)
    ve.camera2d_update(&g.cam, {g.sim.body.x + g.sim.body.w / 2, g.sim.body.y}, g.sim.state.facing, STEP)
}

// The HUD reads the live action map, so its hints change with the bindings.
control_hint :: proc(controls: ^ve.Input_Action_Map) -> string {
    return fmt.tprintf("%s/%s move  ·  %s jump  ·  %s save  ·  %s load  ·  %s menu",
        ve.input_action_key_text(controls, "left"), ve.input_action_key_text(controls, "right"),
        ve.input_action_key_text(controls, "jump"), ve.input_action_key_text(controls, "save"),
        ve.input_action_key_text(controls, "load"), ve.input_action_key_text(controls, "pause"))
}

draw :: proc(g: ^Game, ren: ^SDL.Renderer) {
    SDL.SetRenderDrawColor(ren, 22, 20, 34, 255)
    SDL.RenderClear(ren)
    o := ve.camera2d_view_origin(&g.cam)
    for row, y in LEVEL {
        for c, x in row {
            col: SDL.Color
            switch c {
            case '#': col = {70, 64, 92, 255}
            case '=': col = {150, 120, 70, 255}
            case '/', '\\': col = {90, 84, 112, 255}
            case: continue
            }
            h := c == '=' ? i32(4) : i32(TILE)
            ve.draw_rect(ren, i32(f32(x) * TILE - o.x), i32(f32(y) * TILE - o.y), i32(TILE), h, col)
        }
    }
    // lesson 1 and 2: pickups not yet taken, and the hazard
    for t in g.sim.pickups {
        if t.enabled { ve.draw_rect(ren, i32(t.rect.x + 2 - o.x), i32(t.rect.y + 2 - o.y), 8, 8, {240, 200, 60, 255}) }
    }
    hz := g.sim.hazard
    ve.draw_rect(ren, i32(hz.x - o.x), i32(hz.y - o.y), i32(hz.w), i32(hz.h), {60, 200, 230, 255})
    b := g.sim.body
    blink := g.sim.hp.invuln_s > 0 && (g.sim.steps / 4) % 2 == 0 // flicker while invulnerable
    if !blink { ve.draw_rect(ren, i32(b.x - o.x), i32(b.y - o.y), i32(b.w), i32(b.h), {193, 18, 31, 255}) }
    // HUD in the engine's HUD font (light ink, drop shadow); scale 1 = 12 px lines in VIEW pixels
    ui := &g.ui
    ve.ui_hud_begin(ui)
    if !g.menu.open { // a menu page covers the HUD
        ve.ui_text_scaled(ui, 10, 8, TITLE, ve.UI_HUD_INK, 1.5, ve.UI_HUD_SHADOW)
        // lesson 3: a health bar and a pickup counter
        ve.ui_bar(ui, {10, 30, 120, 10}, ve.health_fraction(g.sim.hp))
        coins := fmt.tprintf("Coins %d / %d", ve.inventory_count(&g.sim.inv, "coin"), len(g.sim.pickups))
        ve.ui_text_scaled(ui, 10, 46, coins, ve.UI_HUD_INK, 1, ve.UI_HUD_SHADOW)
        hint := control_hint(&g.controls)
        hs := ve.ui_text_size(ui, hint, 1)
        ve.ui_text_scaled(ui, (VIEW_W - hs.x) / 2, VIEW_H - hs.y - 8, hint, {200, 204, 212, 230}, 1, ve.UI_HUD_SHADOW)
        if g.notice_t > 0 {
            ns := ve.ui_text_size(ui, g.notice, 1.5)
            ve.ui_text_scaled(ui, (VIEW_W - ns.x) / 2, 40, g.notice, ve.UI_HUD_INK, 1.5, ve.UI_HUD_SHADOW)
        }
    }
    menu_draw(g, ui, {VIEW_W, VIEW_H}, 1.25)
    ve.ui_draw_sdl(ve.ui_end(ui), ren)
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
// menu: a Page (menus.odin) to show over the frame, or -1.
render_shot :: proc(path: string, menu := -1) -> bool {
    g := new(Game)
    defer free(g)
    game_setup(g)
    if menu >= 0 {
        menu_init(g)
        menu_open(g, Page(menu))
    }
    defer { ve.ui_destroy(&g.ui); ve.input_action_map_destroy(&g.controls); sim_destroy(&g.sim) }
    for i in 0 ..< 30 { sim_step(&g.sim, smoke_input(i)); ve.camera2d_update(&g.cam, {g.sim.body.x, g.sim.body.y}, 1, STEP) }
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
