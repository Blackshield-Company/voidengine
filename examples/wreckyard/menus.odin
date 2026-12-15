package wreckyard

// Controls, the shared menus (Game_Menu: Title / Pause / Settings / Controls)
// and the round (Game_Flow + Game_Result: the fight -> last car standing or
// wrecked -> Play again / Title / Quit). play_frame is one frame without the
// renderer: the window calls it with the real input, the headless input check
// (check.odin) with scripted input.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
accelerate: W UP PAD_TRIGGERRIGHT
reverse: S DOWN PAD_TRIGGERLEFT
steer_left: A LEFT
steer_right: D RIGHT
handbrake: SPACE PAD_A
pause: ESCAPE PAD_START
axis throttle: +accelerate -reverse -PAD_LEFTY
axis steer: +steer_left -steer_right -PAD_LEFTX
` + ve.UI_MENU_CONTROLS_DEFAULT

// The pause action stays on Esc / pad Start so the menu is always reachable.
REBINDABLE := [?]string{"accelerate", "reverse", "steer_left", "steer_right", "handbrake", "throttle", "steer"}

Play :: struct {
    controls: ve.Input_Action_Map,
    menu:     ve.Game_Menu,
    result:   ve.Game_Result,
    flow:     ve.Game_Flow,
    sim:      Sim,
    seed:     u64,
    acc:      f32,
    quit:     bool,
    restarts: int,
    rounds:   int,
    wins:     int, // this session
    events:   bit_set[Sim_Event],
    breaks:   [dynamic]ve.Frac_Event, // this frame's (the renderer's chips and scorch marks)
    click:    bool,
}

play_init :: proc(p: ^Play, seed: u64, data_dir: string) {
    p.seed = seed
    if ok, line := ve.input_action_map_load_text(&p.controls, CONTROLS); !ok { fmt.eprintln("wreckyard: bad CONTROLS line", line) }
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    p.flow = ve.game_flow_make()
    sim_init(&p.sim, seed)
}

play_destroy :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    delete(p.breaks)
    ve.input_action_map_destroy(&p.controls)
}

play_new_round :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    sim_init(&p.sim, p.seed)
    p.rounds += 1
    p.acc = 0
    ve.game_flow_start(&p.flow)
}

player_input :: proc(controls: ^ve.Input_Action_Map, input: ^ve.InputState) -> (in_: Sim_Input) {
    in_.throttle = ve.input_axis_value(controls, input, "throttle")
    in_.steer = ve.input_axis_value(controls, input, "steer")
    in_.brake = ve.input_action_held(controls, input, "handbrake")
    return
}

// One frame: menus first (they swallow the frame), then the result screen,
// then fixed simulation steps for dt. mixer and window may be nil.
play_frame :: proc(p: ^Play, input: ^ve.InputState, dt: f32, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil, view_scale: f32 = 1) {
    p.events = {}
    clear(&p.breaks)
    p.click = false
    on_title := p.menu.open && ve.game_menu_page(&p.menu) == .Title
    res := ve.game_menu_update(&p.menu, input, view_scale, mixer, window)
    p.click |= res.click
    if res.quit { p.quit = true }
    if res.to_title {
        ve.game_flow_to_title(&p.flow)
        ve.game_result_close(&p.result)
    }
    if res.closed && on_title { play_new_round(p) } // Title's Play
    if res.handled { return }
    if p.result.open {
        choice, _, click := ve.game_result_update(&p.result, input, &p.controls, view_scale)
        p.click |= click
        switch choice {
        case .Play_Again:
            p.restarts += 1
            play_new_round(p)
        case .Title:
            ve.game_flow_to_title(&p.flow)
            ve.game_menu_open(&p.menu, .Title)
        case .Quit:
            p.quit = true
        case .None:
        }
        return
    }
    if !ve.game_flow_playing(&p.flow) { return }
    in_ := player_input(&p.controls, input)
    p.acc += dt
    for p.acc >= STEP - 1e-6 {
        p.acc -= STEP
        ve.game_flow_tick(&p.flow, STEP)
        sim_step(&p.sim, in_)
        p.events += p.sim.events
        append(&p.breaks, ..p.sim.breaks[:])
        if p.sim.outcome != .None { break }
    }
    if p.sim.outcome != .None {
        if p.sim.outcome == .Win { p.wins += 1 }
        ve.game_flow_finish(&p.flow, p.sim.outcome)
        result_open(p)
    }
}

result_open :: proc(p: ^Play) {
    s := &p.sim
    switch {
    case s.outcome == .Win: ve.game_result_open(&p.result, .Win, s.why == "last car standing" ? "Last car standing" : "Most health at the bell")
    case s.why == "wrecked": ve.game_result_open(&p.result, .Lose, "Wrecked")
    case: ve.game_result_open(&p.result, .Lose, fmt.tprintf("%s outlasted you", CAR_NAMES[max(s.winner, 0)]))
    }
    me := &s.cars[0]
    intact, total := cover_left(s)
    ve.game_result_line(&p.result, fmt.tprintf("%.0f s  ·  damage dealt %.0f  ·  health %.0f", s.time, me.dealt, me.hp))
    ve.game_result_line(&p.result, fmt.tprintf("Cover smashed %d  ·  standing %d of %d pieces", me.smashed, intact, total))
    if p.wins > 0 { ve.game_result_line(&p.result, fmt.tprintf("Wins this session: %d", p.wins)) }
}
