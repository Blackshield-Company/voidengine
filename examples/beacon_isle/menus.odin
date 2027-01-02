package beacon_isle

// Controls, the shared menus (Game_Menu: Title / Pause / Settings / Controls)
// and the round (Game_Flow + Game_Result: play -> the beacon lit or lost ->
// Play again / Title / Quit). play_frame is one frame without the renderer:
// the window calls it with the real input, the headless input check
// (check.odin) with scripted input.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
move_forward: W
move_back: S
move_left: A
move_right: D
look_left: LEFT Q PAD_LEFTSHOULDER
look_right: RIGHT E PAD_RIGHTSHOULDER
look_up: UP
look_down: DOWN
sprint: LSHIFT PAD_LEFTSTICK
jump: SPACE PAD_A
dig: F MOUSE_LEFT PAD_TRIGGERRIGHT
place: R MOUSE_RIGHT PAD_X
slot_next: X PAD_Y
slot_1: NUM1
slot_2: NUM2
slot_3: NUM3
slot_4: NUM4
slot_5: NUM5
pause: ESCAPE PAD_START
axis move_x: -move_left +move_right PAD_LEFTX
axis move_y: -move_back +move_forward -PAD_LEFTY
axis look_x: -look_left +look_right PAD_RIGHTX
axis look_y: -look_down +look_up -PAD_RIGHTY
` + ve.UI_MENU_CONTROLS_DEFAULT

// The pause action stays on Esc / pad Start so the menu is always reachable.
REBINDABLE := [?]string{"move_forward", "move_back", "move_left", "move_right", "look_left", "look_right", "look_up", "look_down",
    "sprint", "jump", "dig", "place", "slot_next", "move_x", "move_y", "look_x", "look_y"}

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
    best:     f32, // fastest beacon this session (seconds)
    events:   bit_set[Sim_Event],
    click:    bool,
}

play_init :: proc(p: ^Play, seed: u64, data_dir: string) {
    p.seed = seed
    if ok, line := ve.input_action_map_load_text(&p.controls, CONTROLS); !ok { fmt.eprintln("beacon_isle: bad CONTROLS line", line) }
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
    in_.move = {ve.input_axis_value(controls, input, "move_x"), ve.input_axis_value(controls, input, "move_y")}
    in_.look = {ve.input_axis_value(controls, input, "look_x"), ve.input_axis_value(controls, input, "look_y")}
    in_.sprint = ve.input_action_held(controls, input, "sprint")
    in_.jump = ve.input_action_held(controls, input, "jump")
    in_.dig = ve.input_action_held(controls, input, "dig")
    in_.place = ve.input_action_pressed(controls, input, "place")
    if ve.input_action_pressed(controls, input, "slot_next") { in_.cycle = 1 }
    for k in 1 ..= 5 { if ve.input_action_pressed(controls, input, fmt.tprintf("slot_%d", k)) { in_.select = k } }
    return
}

// One frame: menus first (they swallow the frame), then the result screen,
// then fixed simulation steps for dt. mixer and window may be nil.
play_frame :: proc(p: ^Play, input: ^ve.InputState, dt: f32, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil, view_scale: f32 = 1) {
    p.events = {}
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
        in_.place, in_.select, in_.cycle = false, 0, 0 // a press counts once
        p.events += p.sim.events
        if p.sim.outcome != .None { break }
    }
    if p.sim.outcome != .None {
        if p.sim.outcome == .Win && (p.best == 0 || p.sim.time < p.best) { p.best = p.sim.time }
        ve.game_flow_finish(&p.flow, p.sim.outcome)
        result_open(p)
    }
}

result_open :: proc(p: ^Play) {
    s := &p.sim
    switch {
    case s.outcome == .Win: ve.game_result_open(&p.result, .Win, "The beacon is lit")
    case s.why == "burned in the magma": ve.game_result_open(&p.result, .Lose, "Burned")
    case: ve.game_result_open(&p.result, .Lose, "Taken by the cold")
    }
    ve.game_result_line(&p.result, fmt.tprintf("Day %d, %02d:%02d  ·  %.0f s", s.clock.day + 1, int(s.clock.hour), int((s.clock.hour - f32(int(s.clock.hour))) * 60), s.time))
    ve.game_result_line(&p.result, fmt.tprintf("Blocks dug %d  ·  placed %d  ·  crystal %d", s.dug, s.placed, s.bag[.Crystal]))
    if p.best > 0 { ve.game_result_line(&p.result, fmt.tprintf("Fastest beacon this session: %.0f s", p.best)) }
}
