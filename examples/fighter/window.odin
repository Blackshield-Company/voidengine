package fighter

// Local play: the match stepped at 60 Hz from the keyboard, no network. One
// player against the CPU brain, or two players on one keyboard.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

Local :: struct {
    m:        Match,
    players:  int,
    brain:    Brain,
    seed:     u64,
    acc:      f64,
    controls: ve.Input_Action_Map,
    ui:       ve.Ui,
    menu:     ve.Game_Menu,
}

run_window :: proc(players: int, seed: u64) {
    l := new(Local)
    l.players, l.seed = players, seed
    round_reset(&l.m)
    l.brain.rng = ve.rng_stream(seed, 2)
    config := ve.EngineConfig{title = TITLE, width = SW, height = SH, target_fps = 60, app_id = "fighter"}
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    sound_init(e) // audio.odin
    e.user_data = l
    e.game_api = ve.GameAPI{
        init = proc(e: ^ve.Engine) {
            l := cast(^Local)e.user_data
            SDL.RenderSetLogicalSize(e.renderer, SW, SH)
            local_menu_setup(l, e.window, true, .Title)
        },
        update = proc(e: ^ve.Engine, dt: f64) {
            l := cast(^Local)e.user_data
            if local_menu_update(l, e) { return }
            action_held :: proc(l: ^Local, e: ^ve.Engine, name: string) -> bool {
                return ve.input_action_held(&l.controls, &e.input, name)
            }
            if ve.input_action_pressed(&l.controls, &e.input, "reset") { l.m = {}; round_reset(&l.m) }
            actions :: proc(l: ^Local, e: ^ve.Engine, left, right, up, down, punch, kick: string) -> (f: ve.Input_Frame) {
                x := f32(int(action_held(l, e, right)) - int(action_held(l, e, left)))
                y := f32(int(action_held(l, e, up)) - int(action_held(l, e, down)))
                btn := u32(0)
                if action_held(l, e, punch) { btn |= BTN_P }
                if action_held(l, e, kick) { btn |= BTN_K }
                input_frame_set(&f, x, y, btn)
                return
            }
            l.acc += min(dt, 0.1)
            for l.acc >= 1.0 / 60 {
                l.acc -= 1.0 / 60
                ins: [2]ve.Input_Frame
                ins[0] = actions(l, e, "p1_left", "p1_right", "p1_up", "p1_down", "p1_punch", "p1_kick")
                ins[1] = l.players == 2 ? actions(l, e, "p2_left", "p2_right", "p2_up", "p2_down", "p2_punch", "p2_kick") : brain_think(&l.brain, &l.m, 1)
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
            k :: proc(l: ^Local, a: string) -> string { return ve.input_action_key_text(&l.controls, a) } // follows rebinding
            polish_draw(ren, &l.m, fmt.tprintf("%s   juggles %d - %d   P1: %s %s %s %s, %s punch, %s kick, %s+%s = launcher%s", who, l.m.juggles[0], l.m.juggles[1],
                k(l, "p1_left"), k(l, "p1_right"), k(l, "p1_up"), k(l, "p1_down"), k(l, "p1_punch"), k(l, "p1_kick"), k(l, "p1_down"), k(l, "p1_punch"),
                l.players == 2 ? fmt.tprintf("   P2: %s %s %s %s, %s %s", k(l, "p2_left"), k(l, "p2_right"), k(l, "p2_up"), k(l, "p2_down"), k(l, "p2_punch"), k(l, "p2_kick")) : ""))
            local_menu_draw(l, ren)
        },
        shutdown = proc(e: ^ve.Engine) {
            l := cast(^Local)e.user_data
            local_menu_shutdown(l)
            free(l)
        },
    }
    ve.engine_run(e)
}
