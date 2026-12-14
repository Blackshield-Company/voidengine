package roguelike

// Keyboard play: one command per key press, monsters act on the scheduler
// until it is your turn again; F5 / F9 save and load the run.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

Window_Game :: struct {
    g:        ^Game,
    seed:     u64,
    data_dir: string,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    menu:     ve.Game_Menu,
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
            w.g = new(Game)
            game_init(w.g, w.seed)
            window_menu_setup(w, e.window, true, .Title)
            k :: proc(w: ^Window_Game, a: string) -> string { return ve.input_action_key_text(&w.controls, a) } // follows rebinding
            say(w.g, fmt.tprintf("%s %s %s %s (and diagonals) move, %s wait, %s drink, %s / %s save / load", k(w, "left"), k(w, "right"), k(w, "up"), k(w, "down"), k(w, "wait"), k(w, "quaff"), k(w, "save"), k(w, "load")))
            sound_init(e) // audio.odin
        },
        update = proc(e: ^ve.Engine, dt: f64) {
            w := cast(^Window_Game)e.user_data
            g := w.g
            sound_step(e, g, f32(dt)) // audio.odin
            if window_menu_update(w, e) { free_all(context.temp_allocator); return }
            pressed :: proc(w: ^Window_Game, e: ^ve.Engine, name: string) -> bool {
                return ve.input_action_pressed(&w.controls, &e.input, name)
            }
            if pressed(w, e, "save") { window_save(w) }
            if pressed(w, e, "load") { window_load(w) }
            if !g.actors[0].alive {
                if pressed(w, e, "new_dungeon") { game_destroy(g); g^ = {}; w.seed += 1; game_init(g, w.seed) }
                free_all(context.temp_allocator)
                return
            }
            cmd: Cmd
            got := true
            switch {
            case pressed(w, e, "left"): cmd.dir = {-1, 0}
            case pressed(w, e, "right"): cmd.dir = {1, 0}
            case pressed(w, e, "up"): cmd.dir = {0, -1}
            case pressed(w, e, "down"): cmd.dir = {0, 1}
            case pressed(w, e, "up_left"): cmd.dir = {-1, -1}
            case pressed(w, e, "up_right"): cmd.dir = {1, -1}
            case pressed(w, e, "down_left"): cmd.dir = {-1, 1}
            case pressed(w, e, "down_right"): cmd.dir = {1, 1}
            case pressed(w, e, "wait"): cmd.wait = true
            case pressed(w, e, "quaff"): cmd.quaff = true
            case: got = false
            }
            if got && !advance(g, &cmd) && cmd.quaff { say(g, "no potions") }
            if !g.actors[0].alive { say(g, fmt.tprintf("%s: a new dungeon", ve.input_action_key_text(&w.controls, "new_dungeon"))) }
            free_all(context.temp_allocator)
        },
        render = proc(e: ^ve.Engine, ren: ^SDL.Renderer) {
            w := cast(^Window_Game)e.user_data
            polish_draw(w.g, ren) // polish.odin
            window_menu_draw(w, ren)
        },
        shutdown = proc(e: ^ve.Engine) {
            w := cast(^Window_Game)e.user_data
            window_menu_shutdown(w)
            game_destroy(w.g)
            free(w.g)
        },
    }
    ve.engine_run(e)
}

SAVE_MAGIC :: u32(0x45554f52) // "ROUE"
SAVE_VERSION :: u32(1)

window_save :: proc(w: ^Window_Game) {
    if len(w.data_dir) == 0 { w.data_dir = ve.game_data_dir("voidengine", "roguelike") }
    sw: ve.Ser_Writer
    defer ve.ser_writer_destroy(&sw)
    game_save(w.g, &sw)
    err := ve.save_write(w.data_dir, "quick", SAVE_MAGIC, SAVE_VERSION, fmt.tprintf("seed %d turn %d", w.g.seed, w.g.turns), sw.buf[:])
    say(w.g, err == .None ? "saved" : "save failed")
}

window_load :: proc(w: ^Window_Game) {
    if len(w.data_dir) == 0 { w.data_dir = ve.game_data_dir("voidengine", "roguelike") }
    slot, err := ve.save_read(w.data_dir, "quick", SAVE_MAGIC)
    if err != .None { say(w.g, fmt.tprintf("no save yet (%s)", ve.input_action_key_text(&w.controls, "save"))); return }
    defer ve.save_slot_destroy(&slot)
    // the save names its seed: rebuild that dungeon, then load
    r := ve.ser_reader(slot.payload)
    seed := ve.ser_read_u64(&r)
    game_destroy(w.g)
    w.g^ = {}
    game_init(w.g, seed)
    w.seed = seed
    if slot.version != SAVE_VERSION || !game_load(w.g, slot.payload) { say(w.g, "that save is from another version") }
}
