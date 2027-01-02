package horde

// Controls, the shared menus (Game_Menu: Title / Pause / Settings / Controls,
// with the Quality row: the auto quality governor) and the round (Game_Flow +
// Game_Result: hold until dawn -> win or lose -> Play again / Title / Quit).
// play_frame is one frame of the game without the renderer: the window calls
// it with the real input, the headless input check (check.odin) with
// scripted input, so both go through the same bindings.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
up: W UP
down: S DOWN
left: A LEFT
right: D RIGHT
dash: SPACE LSHIFT PAD_A
nova: E Q PAD_X
pick_1: NUM1 PAD_DPAD_LEFT
pick_2: NUM2 PAD_DPAD_UP
pick_3: NUM3 PAD_DPAD_RIGHT
pause: ESCAPE PAD_START
axis move_x: -left +right PAD_LEFTX
axis move_y: -up +down PAD_LEFTY
` + ve.UI_MENU_CONTROLS_DEFAULT

// The pause action stays on Esc / pad Start so the menu is always reachable.
REBINDABLE := [?]string{"up", "down", "left", "right", "dash", "nova", "pick_1", "pick_2", "pick_3", "move_x", "move_y"}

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
    events:   bit_set[Sim_Event], // this frame's sim events (sound)
    click:    bool,               // a menu press this frame (UI sound)
    quality_changed: bool,        // the Settings page changed the Quality row
}

TITLE_PREROLL :: f32(24) // the title shows a round under way

play_init :: proc(p: ^Play, seed: u64, data_dir: string) {
    p.seed = seed
    if ok, line := ve.input_action_map_load_text(&p.controls, CONTROLS); !ok { fmt.eprintln("horde: bad CONTROLS line", line) }
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    ve.game_menu_enable_quality(&p.menu)
    p.flow = ve.game_flow_make()
    sim_init(&p.sim, seed)
}

play_destroy :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    ve.input_action_map_destroy(&p.controls)
}

// The title's backdrop: the good pilot some seconds into a round.
title_preroll :: proc(p: ^Play) {
    pl := Pilot{good = true}
    for p.sim.time < TITLE_PREROLL && p.sim.outcome == .None { sim_step(&p.sim, pilot_input(&pl, &p.sim)) }
}

play_new_round :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    sim_init(&p.sim, p.seed)
    p.acc = 0
    ve.game_flow_start(&p.flow)
}

// Everything the player does, from the action map (keys, pad).
player_input :: proc(controls: ^ve.Input_Action_Map, input: ^ve.InputState) -> (in_: Sim_Input) {
    in_.move = {ve.input_axis_value(controls, input, "move_x"), ve.input_axis_value(controls, input, "move_y")}
    in_.dash = ve.input_action_pressed(controls, input, "dash")
    in_.nova = ve.input_action_pressed(controls, input, "nova")
    for a, k in ([3]string{"pick_1", "pick_2", "pick_3"}) { if ve.input_action_pressed(controls, input, a) { in_.pick = k + 1 } }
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
    if res.quality { p.quality_changed = true }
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
        if !p.sim.choosing { ve.game_flow_tick(&p.flow, STEP) }
        sim_step(&p.sim, in_)
        in_.dash, in_.nova, in_.pick = false, false, 0 // a press counts once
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
    if s.outcome == .Win {
        ve.game_result_open(&p.result, .Win, "Dawn: the lantern held")
    } else {
        ve.game_result_open(&p.result, .Lose, "The tide took the lantern")
    }
    ve.game_result_line(&p.result, fmt.tprintf("Held %.0f s of %.0f", s.time, DAWN))
    ve.game_result_line(&p.result, fmt.tprintf("Foes felled %d  ·  most at once %d", s.kills, s.peak))
    ve.game_result_line(&p.result, fmt.tprintf("Level %d  ·  the Warden %s", s.player.level, s.warden_down ? "felled" : (s.warden ? "still walks" : "never came")))
}
