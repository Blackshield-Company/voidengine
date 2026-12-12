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
}

game_update :: proc(e: ^ve.Engine, dt: f64) {
    g := cast(^Game)e.user_data
    held :: proc(g: ^Game, a: string) -> bool { return ve.input_action_held(&g.controls, &g.e.input, a) }
    if held(g, "quit") { e.running = false }
    in_: Sim_Input
    if held(g, "left") { in_.move_x -= 1 }
    if held(g, "right") { in_.move_x += 1 }
    sx, _ := ve.input_pad_move(&e.input)
    if abs(sx) > 0.25 { in_.move_x = sx }
    in_.jump = ve.input_action_pressed(&g.controls, &e.input, "jump")
    in_.jump_held = held(g, "jump")
    in_.drop = held(g, "down") && in_.jump
    sim_step(&g.sim, in_)
    ve.camera2d_update(&g.cam, {g.sim.body.x + g.sim.body.w / 2, g.sim.body.y}, g.sim.state.facing, STEP)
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
    b := g.sim.body
    ve.draw_rect(ren, i32(b.x - o.x), i32(b.y - o.y), i32(b.w), i32(b.h), {193, 18, 31, 255})
    ve.ui_begin(&g.ui, {}, 8, 8, 260)
    ve.ui_label(&g.ui, TITLE)
    ve.ui_label(&g.ui, fmt.tprintf("A/D move  Space jump  %s", g.sim.state.grounded ? "grounded" : "airborne"))
    ve.ui_draw_sdl(ve.ui_end(&g.ui), ren)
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
render_shot :: proc(path: string) -> bool {
    g := new(Game)
    defer free(g)
    game_setup(g)
    defer { ve.ui_destroy(&g.ui); ve.input_action_map_destroy(&g.controls); sim_destroy(&g.sim) }
    for i in 0 ..< 30 { sim_step(&g.sim, smoke_input(i)); ve.camera2d_update(&g.cam, {g.sim.body.x, g.sim.body.y}, 1, STEP) }
    surf := SDL.CreateRGBSurfaceWithFormat(0, VIEW_W, VIEW_H, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    draw(g, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
