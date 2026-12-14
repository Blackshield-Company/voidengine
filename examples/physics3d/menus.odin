package physics3d

// Controls, the shared menus (Game_Menu: Title / Pause / Settings / Controls)
// and the round (Game_Flow + Game_Result: play -> win or lose -> Play again /
// Title / Quit). play_frame is one frame of the game without the renderer:
// the window calls it with the real input, the headless input check
// (check.odin) with scripted input, so both go through the same bindings.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
aim_left: A LEFT PAD_DPAD_LEFT
aim_right: D RIGHT PAD_DPAD_RIGHT
aim_up: W UP PAD_DPAD_UP
aim_down: S DOWN PAD_DPAD_DOWN
fire: SPACE MOUSE_LEFT PAD_TRIGGERRIGHT PAD_A
mouse_aim: MOUSE_RIGHT
restart: R PAD_Y
orbit_left: Q PAD_LEFTSHOULDER
orbit_right: E PAD_RIGHTSHOULDER
pause: ESCAPE PAD_START
axis aim_x: -aim_left +aim_right PAD_RIGHTX PAD_LEFTX
axis aim_y: -aim_down +aim_up -PAD_RIGHTY -PAD_LEFTY
axis look_x: MOUSE_X*0.004
axis look_y: -MOUSE_Y*0.004
axis orbit: -orbit_left +orbit_right
` + ve.UI_MENU_CONTROLS_DEFAULT

// The pause action stays on Esc / pad Start so the menu is always reachable.
REBINDABLE := [?]string{
    "aim_left", "aim_right", "aim_up", "aim_down", "fire", "mouse_aim", "restart", "orbit_left", "orbit_right",
    "aim_x", "aim_y", "look_x", "look_y",
}

Play :: struct {
    controls: ve.Input_Action_Map,
    menu:     ve.Game_Menu,
    result:   ve.Game_Result,
    flow:     ve.Game_Flow,
    sim:      Sim,
    seed:     u64,
    round:    u64, // rounds started (each Play again plays the next seed's jitter)
    acc:      f32,
    quit:     bool,
    restarts: int, // Play again choices
    events:   bit_set[Sim_Event], // this frame's sim events (sound, camera)
    click:    bool,               // a menu press this frame (UI sound)
}

play_init :: proc(p: ^Play, seed: u64, data_dir: string) {
    p.seed = seed
    if ok, line := ve.input_action_map_load_text(&p.controls, CONTROLS); !ok { fmt.eprintln("physics3d: bad CONTROLS line", line) }
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    p.flow = ve.game_flow_make()
    sim_init(&p.sim, seed)
}

play_destroy :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    ve.input_action_map_destroy(&p.controls)
}

// A fresh run from the first level.
play_new_round :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    sim_init(&p.sim, p.seed + p.round)
    p.round += 1
    p.acc = 0
    ve.game_flow_start(&p.flow)
}

// Everything the player does, from the action map (keys, mouse, pad).
player_input :: proc(controls: ^ve.Input_Action_Map, input: ^ve.InputState) -> (in_: Player_Input) {
    in_.aim = {ve.input_axis_value(controls, input, "aim_x"), ve.input_axis_value(controls, input, "aim_y")}
    if ve.input_action_held(controls, input, "mouse_aim") { // hold the right button and move the mouse
        in_.aim += {ve.input_axis_value(controls, input, "look_x"), ve.input_axis_value(controls, input, "look_y")} / (YAW_RATE * STEP)
    }
    in_.fire = ve.input_action_held(controls, input, "fire")
    in_.restart = ve.input_action_pressed(controls, input, "restart")
    return
}

// One frame: menus first (they swallow the frame), then the result screen,
// then fixed simulation steps for dt. mixer and window may be nil.
play_frame :: proc(p: ^Play, input: ^ve.InputState, dt: f32, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil, view_scale: f32 = 1) {
    p.events = {}
    p.click = false
    on_title := p.menu.open && ve.game_menu_page(&p.menu) == .Title
    res := ve.game_menu_update(&p.menu, input, view_scale, mixer, window)
    p.click = res.click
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
        in_.restart = false // a press restarts once
        p.events += p.sim.events
        if p.sim.outcome != .None { break }
    }
    if p.sim.outcome != .None {
        ve.game_flow_finish(&p.flow, p.sim.outcome)
        result_open(p)
    }
}

result_open :: proc(p: ^Play) {
    s := &p.sim
    won := s.outcome == .Win
    switch s.outcome {
    case .Win: ve.game_result_open(&p.result, .Win, "Every target down")
    case .Lose: ve.game_result_open(&p.result, .Lose, "Out of shots")
    case .Draw, .None: ve.game_result_open(&p.result, .Draw, "Draw")
    }
    ve.game_result_line(&p.result, fmt.tprintf("Levels cleared %d / %d", won ? len(LEVELS) : s.level, len(LEVELS)))
    if !won { ve.game_result_line(&p.result, fmt.tprintf("%s: %d of %d targets still standing", LEVELS[s.level].name, targets_left(s), len(s.targets))) }
    ve.game_result_line(&p.result, fmt.tprintf("Targets knocked down %d", s.targets_down))
    ve.game_result_line(&p.result, fmt.tprintf("Shots fired %d", s.shots_fired))
    ve.game_result_line(&p.result, fmt.tprintf("Time %.1f s", p.flow.play_time))
}
