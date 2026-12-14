package flight

// Controls, the shared menus (Game_Menu: Title / Pause / Settings / Controls)
// and the round (Game_Flow + Game_Result: fly -> win or lose -> Play again /
// Title / Quit). play_frame is one frame of the game without the renderer:
// the window calls it with the real input, the headless input check
// (check.odin) with scripted input, so both go through the same bindings.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
pitch_up: S DOWN
pitch_down: W UP
roll_left: A LEFT
roll_right: D RIGHT
yaw_left: Q PAD_LEFTSHOULDER
yaw_right: E PAD_RIGHTSHOULDER
throttle_up: LSHIFT PAD_A
throttle_down: LCTRL PAD_X
brake: B PAD_B
flaps: F PAD_DPAD_DOWN
assist: T PAD_Y
camera: C PAD_RIGHTSTICK
strafe_left: J PAD_DPAD_LEFT
strafe_right: L PAD_DPAD_RIGHT
lift_up: I PAD_DPAD_UP
lift_down: K
course: V PAD_BACK
pause: ESCAPE PAD_START
axis pitch: -pitch_down +pitch_up PAD_LEFTY
axis roll: -roll_left +roll_right PAD_LEFTX
axis yaw: -yaw_left +yaw_right PAD_RIGHTX
axis throttle: -throttle_down +throttle_up
axis strafe: -strafe_left +strafe_right
axis lift: -lift_down +lift_up -PAD_RIGHTY
` + ve.UI_MENU_CONTROLS_DEFAULT

// The pause action stays on Esc / pad Start so the menu is always reachable.
REBINDABLE := [?]string{
    "pitch_up", "pitch_down", "roll_left", "roll_right", "yaw_left", "yaw_right", "throttle_up", "throttle_down",
    "brake", "flaps", "assist", "camera", "strafe_left", "strafe_right", "lift_up", "lift_down", "course",
    "pitch", "roll", "yaw", "lift",
}

Cam_Mode :: enum u8 { Chase, Cockpit }

Play :: struct {
    controls: ve.Input_Action_Map,
    menu:     ve.Game_Menu,
    result:   ve.Game_Result,
    flow:     ve.Game_Flow,
    sim:      Sim,
    seed:     u64,
    course:   Course,   // picked on the title (the course action) or --course
    cam:      Cam_Mode,
    acc:      f32,
    quit:     bool,
    restarts: int,
    events:   bit_set[Sim_Event], // this frame's sim events (sound, camera)
    click:    bool,               // a menu press this frame (UI sound)
    shift:    [3]f32,             // floating-origin shifts this frame (the camera follows)
}

play_init :: proc(p: ^Play, seed: u64, data_dir: string, course := Course.Valley) {
    p.seed = seed
    p.course = course
    if ok, line := ve.input_action_map_load_text(&p.controls, CONTROLS); !ok { fmt.eprintln("flight: bad CONTROLS line", line) }
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    p.flow = ve.game_flow_make()
    sim_init(&p.sim, seed, course)
}

play_destroy :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    ve.input_action_map_destroy(&p.controls)
}

play_new_round :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    sim_init(&p.sim, p.seed, p.course)
    p.acc = 0
    ve.game_flow_start(&p.flow)
}

// Everything the player does, from the action map (keys, pad).
player_input :: proc(controls: ^ve.Input_Action_Map, input: ^ve.InputState) -> (in_: Sim_Input) {
    in_.pitch = ve.input_axis_value(controls, input, "pitch")
    in_.roll = ve.input_axis_value(controls, input, "roll")
    in_.yaw = ve.input_axis_value(controls, input, "yaw")
    in_.throttle = ve.input_axis_value(controls, input, "throttle")
    in_.strafe = ve.input_axis_value(controls, input, "strafe")
    in_.lift = ve.input_axis_value(controls, input, "lift")
    in_.brake = ve.input_action_held(controls, input, "brake")
    in_.flaps = ve.input_action_pressed(controls, input, "flaps")
    in_.assist = ve.input_action_pressed(controls, input, "assist")
    return
}

// One frame: menus first (they swallow the frame), then the result screen,
// then fixed simulation steps for dt. mixer and window may be nil.
play_frame :: proc(p: ^Play, input: ^ve.InputState, dt: f32, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil, view_scale: f32 = 1) {
    p.events = {}
    p.click = false
    p.shift = {}
    on_title := p.menu.open && ve.game_menu_page(&p.menu) == .Title
    if on_title && ve.input_action_pressed(&p.controls, input, "course") {
        p.course = p.course == .Valley ? .Orbit : .Valley
        p.click = true
    }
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
    if ve.input_action_pressed(&p.controls, input, "camera") { p.cam = p.cam == .Chase ? .Cockpit : .Chase }
    in_ := player_input(&p.controls, input)
    p.acc += dt
    for p.acc >= STEP - 1e-6 {
        p.acc -= STEP
        ve.game_flow_tick(&p.flow, STEP)
        sim_step(&p.sim, in_)
        in_.flaps, in_.assist = false, false // a press counts once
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
        ve.game_result_open(&p.result, .Win, "Course complete")
    } else {
        ve.game_result_open(&p.result, .Lose, s.why == "out of time" ? "Out of time" : "Crashed")
    }
    ve.game_result_line(&p.result, fmt.tprintf("%s: %s %d / %d", COURSE_NAMES[s.course], s.course == .Valley ? "rings" : "gates", s.next, RINGS))
    if s.craft.crashed { ve.game_result_line(&p.result, fmt.tprintf("The craft %s", s.why)) }
    ve.game_result_line(&p.result, fmt.tprintf("Time %.1f s of %.0f", s.time, TIME_LIMIT[s.course]))
    ve.game_result_line(&p.result, fmt.tprintf("Top speed %.0f km/h", s.top_speed * 3.6))
}
