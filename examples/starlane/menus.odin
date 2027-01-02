package starlane

// Controls, the shared menus (Game_Menu: Title / Pause / Settings / Controls)
// and the round (Game_Flow + Game_Result: trade -> paid off or lost -> Play
// again / Title / Quit). play_frame is one frame of the game without the
// renderer: the window calls it with the real input, the headless input
// check (check.odin) with scripted input, so both go through the same bindings.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
thrust_forward: W PAD_TRIGGERRIGHT
thrust_back: S PAD_TRIGGERLEFT
strafe_left: A
strafe_right: D
lift_up: R
lift_down: F
pitch_up: DOWN
pitch_down: UP
yaw_left: LEFT
yaw_right: RIGHT
roll_left: Q PAD_LEFTSHOULDER
roll_right: E PAD_RIGHTSHOULDER
cruise: J PAD_Y
autodock: G PAD_X
nav: T PAD_BACK
good_1: NUM1 PAD_DPAD_LEFT
good_2: NUM2 PAD_DPAD_UP
good_3: NUM3 PAD_DPAD_RIGHT
buy: B PAD_A
sell: N PAD_B
refuel: V PAD_DPAD_DOWN
undock: SPACE PAD_LEFTSTICK
pause: ESCAPE PAD_START
axis thrust: -thrust_back +thrust_forward
axis strafe: -strafe_left +strafe_right PAD_RIGHTX
axis lift: -lift_down +lift_up -PAD_RIGHTY
axis pitch: -pitch_down +pitch_up PAD_LEFTY
axis yaw: -yaw_left +yaw_right PAD_LEFTX
axis roll: -roll_left +roll_right
` + ve.UI_MENU_CONTROLS_DEFAULT

// The pause action stays on Esc / pad Start so the menu is always reachable.
REBINDABLE := [?]string{"thrust_forward", "thrust_back", "strafe_left", "strafe_right", "lift_up", "lift_down", "pitch_up", "pitch_down", "yaw_left", "yaw_right", "roll_left", "roll_right", "cruise", "autodock", "nav", "good_1", "good_2", "good_3", "buy", "sell", "refuel", "undock", "thrust", "strafe", "lift", "pitch", "yaw", "roll"}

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
    events:   bit_set[Sim_Event], // this frame's sim events (sound)
    click:    bool,               // a menu press this frame (UI sound)
    shift:    [3]f32,             // floating-origin shifts this frame (the camera follows)
}

play_init :: proc(p: ^Play, seed: u64, data_dir: string) {
    p.seed = seed
    if ok, line := ve.input_action_map_load_text(&p.controls, CONTROLS); !ok { fmt.eprintln("starlane: bad CONTROLS line", line) }
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    p.flow = ve.game_flow_make()
    sim_init(&p.sim, seed)
}

play_destroy :: proc(p: ^Play) {
    sim_destroy(&p.sim)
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
    ax :: proc(c: ^ve.Input_Action_Map, i: ^ve.InputState, n: string) -> f32 { return ve.input_axis_value(c, i, n) }
    pr :: proc(c: ^ve.Input_Action_Map, i: ^ve.InputState, n: string) -> bool { return ve.input_action_pressed(c, i, n) }
    in_.move = {ax(controls, input, "strafe"), ax(controls, input, "lift"), ax(controls, input, "thrust")}
    in_.turn = {ax(controls, input, "pitch"), ax(controls, input, "yaw"), ax(controls, input, "roll")}
    in_.cruise = pr(controls, input, "cruise")
    in_.nav = pr(controls, input, "nav")
    in_.autodock = pr(controls, input, "autodock")
    for a, i in ([?]string{"good_1", "good_2", "good_3"}) { if pr(controls, input, a) { in_.good = i + 1 } }
    in_.buy = pr(controls, input, "buy")
    in_.sell = pr(controls, input, "sell")
    in_.refuel = pr(controls, input, "refuel")
    in_.undock = pr(controls, input, "undock")
    return
}

// One frame: menus first (they swallow the frame), then the result screen,
// then fixed simulation steps for dt. mixer and window may be nil.
play_frame :: proc(p: ^Play, input: ^ve.InputState, dt: f32, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil, view_scale: f32 = 1) {
    p.events = {}
    p.click = false
    p.shift = {}
    on_title := p.menu.open && ve.game_menu_page(&p.menu) == .Title
    res := ve.game_menu_update(&p.menu, input, view_scale, mixer, window)
    p.click |= res.click
    if res.quit { p.quit = true }
    if res.to_title { ve.game_flow_to_title(&p.flow); ve.game_result_close(&p.result) }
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
        // a press counts once
        in_.cruise, in_.nav, in_.autodock, in_.good, in_.buy, in_.sell, in_.refuel, in_.undock = false, false, false, 0, false, false, false, false
        p.events += p.sim.events
        p.shift += p.sim.shift
        if p.sim.outcome != .None { break }
    }
    if p.sim.outcome != .None {
        ve.game_flow_finish(&p.flow, p.sim.outcome)
        result_open(p)
    }
}

result_open :: proc(p: ^Play) {
    s := &p.sim
    switch {
    case s.outcome == .Win: ve.game_result_open(&p.result, .Win, "Paid off")
    case s.why == "hull breached": ve.game_result_open(&p.result, .Lose, "Hull breached")
    case s.why == "out of fuel": ve.game_result_open(&p.result, .Lose, "Adrift")
    case: ve.game_result_open(&p.result, .Lose, "Repossessed")
    }
    ve.game_result_line(&p.result, fmt.tprintf("Credits %d of %d", s.credits, GOAL))
    ve.game_result_line(&p.result, fmt.tprintf("Trades %d  ·  dockings %d  ·  %.0f km flown", s.trades, s.docks, s.travelled / 1000))
    ve.game_result_line(&p.result, fmt.tprintf("Time %.0f s of %.0f  ·  hull %.0f%%", s.time, TIME_LIMIT, s.hull))
}
