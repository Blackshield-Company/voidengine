package fighter

// Local play: the match stepped at 60 Hz from the keyboard, no network. One
// player against the CPU brain, or two players on one keyboard.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

Local :: struct {
    m:       Match,
    players: int,
    brain:   Brain,
    seed:    u64,
    acc:     f64,
}

run_window :: proc(players: int, seed: u64) {
    l := new(Local)
    l.players, l.seed = players, seed
    round_reset(&l.m)
    l.brain.rng = ve.rng_stream(seed, 2)
    config := ve.EngineConfig{title = "Void Engine fighter", width = SW, height = SH, target_fps = 60, app_id = "fighter"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    sound_init(e) // audio.odin
    e.user_data = l
    e.game_api = ve.GameAPI{
        init = proc(e: ^ve.Engine) { SDL.RenderSetLogicalSize(e.renderer, SW, SH) },
        update = proc(e: ^ve.Engine, dt: f64) {
            l := cast(^Local)e.user_data
            h :: proc(e: ^ve.Engine, k: SDL.Scancode) -> bool { return ve.input_is_key_held(&e.input, k) }
            if ve.input_is_key_pressed(&e.input, .ESCAPE) { e.running = false; return }
            if ve.input_is_key_pressed(&e.input, .R) { l.m = {}; round_reset(&l.m) }
            keys :: proc(e: ^ve.Engine, left, right, up, down, p, k: SDL.Scancode) -> (f: ve.Input_Frame) {
                x := f32(int(h(e, right)) - int(h(e, left)))
                y := f32(int(h(e, up)) - int(h(e, down)))
                btn := u32(0)
                if h(e, p) { btn |= BTN_P }
                if h(e, k) { btn |= BTN_K }
                input_frame_set(&f, x, y, btn)
                return
            }
            l.acc += min(dt, 0.1)
            for l.acc >= 1.0 / 60 {
                l.acc -= 1.0 / 60
                ins: [2]ve.Input_Frame
                ins[0] = keys(e, .A, .D, .W, .S, .F, .G)
                ins[1] = l.players == 2 ? keys(e, .LEFT, .RIGHT, .UP, .DOWN, .K, .L) : brain_think(&l.brain, &l.m, 1)
                // buttons are edges for the input buffer: hold-to-repeat would re-fire moves
                @(static) prev: [2]u32
                for p in 0 ..< 2 { held := ins[p].buttons; ins[p].buttons &~= prev[p]; prev[p] = held }
                match_step(&l.m, ins[:])
                sound_step(&l.m, 1.0 / 60) // audio.odin
            }
        },
        render = proc(e: ^ve.Engine, ren: ^SDL.Renderer) {
            l := cast(^Local)e.user_data
            who := l.players == 2 ? "P1 vs P2" : "P1 vs CPU"
            polish_draw(ren, &l.m, fmt.tprintf("%s   juggles %d - %d   P1: A D W S, F punch, G kick, 2P = launcher%s", who, l.m.juggles[0], l.m.juggles[1], l.players == 2 ? "   P2: arrows, K L" : ""))
        },
        shutdown = proc(e: ^ve.Engine) { free(cast(^Local)e.user_data) },
    }
    ve.engine_run(e)
}
