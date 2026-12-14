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
}

run_window :: proc(seed: u64) {
    w := new(Window_Game)
    w.seed = seed
    config := ve.EngineConfig{title = "Void Engine roguelike", width = SW, height = SH, target_fps = 60, app_id = "roguelike"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    e.user_data = w
    e.game_api = ve.GameAPI{
        init = proc(e: ^ve.Engine) {
            w := cast(^Window_Game)e.user_data
            SDL.RenderSetLogicalSize(e.renderer, SW, SH)
            w.g = new(Game)
            game_init(w.g, w.seed)
            say(w.g, "arrows / numpad / hjklyubn move, . wait, q drink, F5 / F9 save / load")
            sound_init(e) // audio.odin
        },
        update = proc(e: ^ve.Engine, dt: f64) {
            w := cast(^Window_Game)e.user_data
            g := w.g
            sound_step(e, g, f32(dt)) // audio.odin
            k :: proc(e: ^ve.Engine, s: SDL.Scancode) -> bool { return ve.input_is_key_pressed(&e.input, s) }
            if k(e, .ESCAPE) { e.running = false; return }
            if k(e, .F5) { window_save(w) }
            if k(e, .F9) { window_load(w) }
            if !g.actors[0].alive {
                if k(e, .RETURN) { game_destroy(g); g^ = {}; w.seed += 1; game_init(g, w.seed) }
                return
            }
            cmd: Cmd
            got := true
            switch {
            case k(e, .LEFT) || k(e, .H) || k(e, .KP_4): cmd.dir = {-1, 0}
            case k(e, .RIGHT) || k(e, .L) || k(e, .KP_6): cmd.dir = {1, 0}
            case k(e, .UP) || k(e, .K) || k(e, .KP_8): cmd.dir = {0, -1}
            case k(e, .DOWN) || k(e, .J) || k(e, .KP_2): cmd.dir = {0, 1}
            case k(e, .Y) || k(e, .KP_7): cmd.dir = {-1, -1}
            case k(e, .U) || k(e, .KP_9): cmd.dir = {1, -1}
            case k(e, .B) || k(e, .KP_1): cmd.dir = {-1, 1}
            case k(e, .N) || k(e, .KP_3): cmd.dir = {1, 1}
            case k(e, .PERIOD) || k(e, .KP_5): cmd.wait = true
            case k(e, .Q): cmd.quaff = true
            case: got = false
            }
            if got && !advance(g, &cmd) && cmd.quaff { say(g, "no potions") }
            if !g.actors[0].alive { say(g, "Enter: a new dungeon") }
            free_all(context.temp_allocator)
        },
        render = proc(e: ^ve.Engine, ren: ^SDL.Renderer) {
            w := cast(^Window_Game)e.user_data
            polish_draw(w.g, ren) // polish.odin
        },
        shutdown = proc(e: ^ve.Engine) {
            w := cast(^Window_Game)e.user_data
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
    if err != .None { say(w.g, "no save yet (F5)"); return }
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
