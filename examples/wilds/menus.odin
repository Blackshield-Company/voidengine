package wilds

// Controls, the shared menus (Game_Menu: Title / Pause / Settings / Controls)
// and the round (Game_Flow + Game_Result: explore -> win or lose -> Play
// again / Title / Quit). play_frame is one frame of the game without the
// renderer: the window calls it with the real input, the headless input
// check (check.odin) with scripted input, so both go through the same bindings.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
move_forward: W UP
move_back: S DOWN
move_left: A
move_right: D
look_left: Q LEFT PAD_LEFTSHOULDER
look_right: E RIGHT PAD_RIGHTSHOULDER
sprint: LSHIFT PAD_LEFTSTICK
attack: SPACE MOUSE_LEFT PAD_X
interact: F PAD_A
mount: R PAD_Y
pause: ESCAPE PAD_START
axis move_x: -move_left +move_right PAD_LEFTX
axis move_y: -move_back +move_forward -PAD_LEFTY
axis look: -look_left +look_right PAD_RIGHTX
` + ve.UI_MENU_CONTROLS_DEFAULT

// The pause action stays on Esc / pad Start so the menu is always reachable.
REBINDABLE := [?]string{"move_forward", "move_back", "move_left", "move_right", "look_left", "look_right", "sprint", "attack", "interact", "mount", "move_x", "move_y", "look"}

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
    rounds:   int,                // rounds started (the view drops its GPU cells on a new one)
    events:   bit_set[Sim_Event], // this frame's sim events (sound, camera)
    click:    bool,               // a menu press this frame (UI sound)
    shift:    [3]f32,             // floating-origin shifts this frame (the camera follows)
}

play_init :: proc(p: ^Play, seed: u64, data_dir: string) {
    p.seed = seed
    if ok, line := ve.input_action_map_load_text(&p.controls, CONTROLS); !ok { fmt.eprintln("wilds: bad CONTROLS line", line) }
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
    in_.look = ve.input_axis_value(controls, input, "look")
    in_.sprint = ve.input_action_held(controls, input, "sprint")
    in_.attack = ve.input_action_pressed(controls, input, "attack")
    in_.interact = ve.input_action_held(controls, input, "interact")
    in_.mount = ve.input_action_pressed(controls, input, "mount")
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
        in_.attack, in_.mount = false, false // a press counts once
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
    if s.outcome == .Win {
        ve.game_result_open(&p.result, .Win, "The island is lit")
    } else {
        ve.game_result_open(&p.result, .Lose, s.why == "out of time" ? "Night fell first" : "Fallen")
    }
    ve.game_result_line(&p.result, fmt.tprintf("Beacons lit %d / %d", beacons_lit(s), BEACONS))
    ve.game_result_line(&p.result, fmt.tprintf("Raiders defeated %d / %d", s.kills, len(s.foes)))
    ve.game_result_line(&p.result, fmt.tprintf("Time %.0f s of %.0f  ·  %.0f m on horseback", s.time, TIME_LIMIT, s.ridden))
}
