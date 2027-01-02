package roguelike

// Keyboard play in a window: one command per key press, monsters act on the
// scheduler until it is your turn again; F5 / F9 save and load the run in
// progress (the meta progression saves itself at the end of every run).
// Shots draw the same frame onto a software renderer over an SDL surface:
// no window at all.

import "core:fmt"
import "core:strings"
import SDL "vendor:sdl2"
import ve "voidengine:core"

Window_Game :: struct {
    p:    Session,
    view: View,
    seed: u64,
}

run_window :: proc(seed: u64) {
    w := new(Window_Game)
    w.seed = seed
    config := ve.EngineConfig{title = TITLE, width = SW, height = SH, target_fps = 60, app_id = "roguelike"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    e.user_data = w
    e.game_api = ve.GameAPI{
        init = proc(e: ^ve.Engine) {
            w := cast(^Window_Game)e.user_data
            SDL.RenderSetLogicalSize(e.renderer, SW, SH)
            sound_init(e) // audio.odin
            session_init(&w.p, w.seed, true, &sfx.mixer, e.window)
            ve.game_settings_apply_audio(w.p.menu.settings, &sfx.mixer)
            view_init(&w.view, w.seed)
        },
        update = proc(e: ^ve.Engine, dt: f64) {
            w := cast(^Window_Game)e.user_data
            p := &w.p
            if p.flow.state == .Play && !p.menu.open && !p.result.open {
                if ve.input_action_pressed(&p.controls, &e.input, "save") { window_save(w) }
                if ve.input_action_pressed(&p.controls, &e.input, "load") { window_load(w) }
            }
            fr := session_update(p, &e.input, e.window)
            if p.quit { e.running = false }
            sound_step(p.g, fr, f32(dt)) // audio.odin
            // F7 toggles the grade, F8 the torch light
            if ve.input_is_key_pressed(&e.input, .F7) { w.view.post.settings.enabled = !w.view.post.settings.enabled }
            if ve.input_is_key_pressed(&e.input, .F8) { w.view.light_on = !w.view.light_on }
            view_tick(&w.view, p.g, f32(dt))
            free_all(context.temp_allocator)
        },
        render = proc(e: ^ve.Engine, ren: ^SDL.Renderer) {
            w := cast(^Window_Game)e.user_data
            draw_frame(&w.view, &w.p, ren)
        },
        shutdown = proc(e: ^ve.Engine) {
            w := cast(^Window_Game)e.user_data
            view_destroy(&w.view)
            session_destroy(&w.p)
        },
    }
    ve.engine_run(e)
}

SAVE_MAGIC :: u32(0x45554f52) // "ROUE"
SAVE_VERSION :: u32(2) // 2: the roguelite run (floors, gold, unlocks)

window_save :: proc(w: ^Window_Game) {
    p := &w.p
    if len(p.data_dir) == 0 { return }
    sw: ve.Ser_Writer
    defer ve.ser_writer_destroy(&sw)
    game_save(p.g, &sw)
    err := ve.save_write(p.data_dir, "quick", SAVE_MAGIC, SAVE_VERSION, fmt.tprintf("floor %d turn %d", p.g.depth, p.g.turns), sw.buf[:])
    say(p.g, err == .None ? "saved" : "save failed")
}

window_load :: proc(w: ^Window_Game) {
    p := &w.p
    if len(p.data_dir) == 0 { return }
    slot, err := ve.save_read(p.data_dir, "quick", SAVE_MAGIC)
    if err != .None { say(p.g, fmt.tprintf("no save yet (%s)", ve.input_action_key_text(&p.controls, "save"))); return }
    defer ve.save_slot_destroy(&slot)
    fresh := new(Game)
    if slot.version != SAVE_VERSION || !game_load(fresh, slot.payload) {
        game_destroy(fresh)
        free(fresh)
        say(p.g, "that save is from another version")
        return
    }
    game_destroy(p.g)
    free(p.g)
    p.g = fresh
}

// One frame without a window. at: play (floor 1 a while into the run, a foe
// in sight) or floor2 (just down the first stairs); shot_menu a menu page
// over the floor; outcome the result screen after the first run the good
// pilot wins (win) or the bad pilot's run (lose).
render_shot :: proc(path, at: string, seed: u64, shot_menu: int, outcome: ve.Game_Outcome) -> bool {
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    defer ve.ui_draw_sdl_release()
    p := new(Session)
    defer free(p)
    session_init(p, seed, false)
    defer session_destroy(p)
    v: View
    view_init(&v, seed)
    defer view_destroy(&v)
    step :: proc(p: ^Session, v: ^View, good: bool) {
        g := p.g
        g.events = {}
        c := good ? good_pilot(g) : bad_pilot(g)
        if !advance(g, c) && !game_over(g) { advance(g, Cmd{wait = true}) }
        view_tick(v, g, 1.0 / 60)
        free_all(context.temp_allocator)
    }
    if shot_menu == int(ve.Game_Menu_Page.Title) {
        for _ in 0 ..< 24 { step(p, &v, true) }
        for _ in 0 ..< 200 { view_tick(&v, p.g, 1.0 / 60) } // notices fade
    } else if outcome != .None {
        ve.game_menu_close(&p.menu)
        if outcome == .Win {
            run, ok := first_win(seed)
            if !ok { return false }
            // the meta the earlier runs earned, then the winning run
            for r in 0 ..< run {
                p.run_index = r
                session_new_round(p)
                autoplay(p.g, true)
                meta_after_run(&p.meta, p.g)
            }
            p.run_index = run
            session_new_round(p)
            autoplay(p.g, true)
        } else {
            session_new_round(p)
            autoplay(p.g, false)
        }
        if !game_over(p.g) { return false }
        session_finish(p)
        v.prev_depth = p.g.depth // no floor notice over the result
        for _ in 0 ..< 30 { view_tick(&v, p.g, 1.0 / 60) }
    } else {
        ve.game_menu_close(&p.menu)
        session_new_round(p)
        g := p.g
        if at == "floor2" {
            for g.depth < 2 && !game_over(g) && g.turns < RUN_TURN_LIMIT { step(p, &v, true) }
            if g.depth < 2 { return false }
            for k := 0; k < 400 && !game_over(g); k += 1 {
                step(p, &v, true)
                if k >= 30 && foes_in_sight(g) > 0 { break }
            }
        } else {
            for k := 0; k < 600 && !game_over(g); k += 1 {
                step(p, &v, true)
                if k >= 40 && foes_in_sight(g) > 0 { break }
            }
        }
        if game_over(g) { return false } // never a dead hero in a gameplay shot
        for _ in 0 ..< 6 { view_tick(&v, g, 1.0 / 60) }
        if shot_menu >= 0 { ve.game_menu_open(&p.menu, ve.Game_Menu_Page(shot_menu)) }
    }
    v.time = 1.3 // a fixed flicker phase: shots are identical for a seed
    draw_frame(&v, p, ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}
