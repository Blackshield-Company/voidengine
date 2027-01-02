package stealth_yard

// Controls, menus and the round: the engine's shared Game_Menu (Title, Pause,
// Settings, Controls), Game_Flow (countdown, play, result) and Game_Result
// (win / lose screen). Play holds all of it plus the yard and the intro, so
// the window and the headless input check (check.odin) run the same code:
// one frame of input goes through play_frame, then the yard steps with
// player_input.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

// look_x / look_y: the mouse (radians per pixel); turn_x / turn_y: the right
// stick (scaled by TURN_RATE per second). Both turn the camera.
CONTROLS :: `
forward: W UP PAD_DPAD_UP
back: S DOWN PAD_DPAD_DOWN
left: A LEFT PAD_DPAD_LEFT
right: D RIGHT PAD_DPAD_RIGHT
run: LSHIFT PAD_LEFTSTICK
crouch: C LCTRL PAD_B
cover: SPACE PAD_A
vault: E PAD_Y
aim: MOUSE_RIGHT PAD_TRIGGERLEFT
takedown: F MOUSE_LEFT PAD_X
shoulder: Q PAD_RIGHTSHOULDER
skip: RETURN PAD_A
pause: ESCAPE PAD_START
axis move_x: -left +right PAD_LEFTX
axis move_y: -back +forward -PAD_LEFTY
axis look_x: MOUSE_X*0.0025
axis look_y: MOUSE_Y*0.0025
axis turn_x: PAD_RIGHTX
axis turn_y: PAD_RIGHTY
` + ve.UI_MENU_CONTROLS_DEFAULT

REBINDABLE := [?]string{"forward", "back", "left", "right", "run", "crouch", "cover", "vault", "aim", "takedown", "shoulder", "move_x", "move_y", "look_x", "look_y", "turn_x", "turn_y"}

COUNTDOWN_S :: 2
TURN_RATE :: f32(2.8)

Play :: struct {
    controls:   ve.Input_Action_Map,
    menu:       ve.Game_Menu,
    flow:       ve.Game_Flow,
    result:     ve.Game_Result,
    yard:       ^Yard,
    intro:      Intro,
    seed:       u64,
    intro_seen: bool, // the intro opens the first round only
    clock:      f64,  // the audio clock the intro follows (< 0: by dt)
    restarts:   int,
    quit:       bool,
    haptics:    ve.Haptics,
}

Frame_Result :: struct {
    step:    bool, // the yard may step this frame
    changed: bool, // a setting changed (apply volumes)
    began:   bool, // the countdown ended this frame
    click:   bool,
    fired:   []ve.R3D_Seq_Fired, // the intro's this frame (cues for the sound)
    intro_started: bool,
}

play_init :: proc(p: ^Play, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    p.seed = seed
    p.clock = -1
    ve.input_action_map_load_text(&p.controls, CONTROLS)
    data_dir := load_settings ? ve.game_data_dir("voidengine", "stealth_yard") : "" // shots and checks never create the player's folder
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    ve.game_menu_enable_haptics(&p.menu)
    if load_settings { ve.game_menu_load(&p.menu, mixer, window) }
    p.haptics = ve.haptics_from_settings(p.menu.settings)
    p.flow = ve.game_flow_make(COUNTDOWN_S)
    if err := intro_load(&p.intro); err != "" { fmt.eprintln("stealth_yard:", err); panic("the intro does not load") }
    p.yard = new(Yard)
    yard_make(p.yard, p.seed)
}

play_destroy :: proc(p: ^Play) {
    ve.haptics_close(&p.haptics)
    yard_destroy(p.yard)
    free(p.yard)
    intro_destroy(&p.intro)
    ve.input_action_map_destroy(&p.controls)
}

// A fresh round in the same yard (the seed keeps the guards' rounds).
round_start :: proc(p: ^Play) {
    yard_destroy(p.yard)
    p.yard^ = {}
    yard_make(p.yard, p.seed)
    if !p.intro_seen {
        p.intro_seen = true
        intro_start(&p.intro)
        return // the countdown starts at the intro's hand-off
    }
    ve.game_flow_start(&p.flow)
}

to_title :: proc(p: ^Play) {
    ve.game_flow_to_title(&p.flow)
    ve.game_menu_open(&p.menu, .Title)
}

// Rumble pad 1: a jolt when a guard spots you, a thud when caught, a short
// buzz on a takedown.
play_rumble :: proc(p: ^Play, input: ^ve.InputState, ev: bit_set[Event]) {
    h := &p.haptics
    switch {
    case .Caught in ev:   ve.haptics_rumble(h, input, 0, 0.9, 0.6, 0.45)
    case .Spotted in ev:  ve.haptics_rumble(h, input, 0, 0.6, 0.3, 0.16)
    case .Takedown in ev: ve.haptics_rumble(h, input, 0, 0.35, 0.5, 0.12)
    }
}

// One frame of the intro, menus, result screen and flow.
play_frame :: proc(p: ^Play, input: ^ve.InputState, dt: f32, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) -> (fr: Frame_Result) {
    it := &p.intro
    if it.on && !it.done {
        if ve.input_action_pressed(&p.controls, input, "skip") || ve.input_action_pressed(&p.controls, input, "pause") || ve.input_action_pressed(&p.controls, input, "menu_back") {
            fr.fired = intro_skip(it)
        } else {
            fr.fired = intro_update(it, dt, p.clock)
        }
        if it.done { ve.game_flow_start(&p.flow) } // the hand-off: the countdown (the camera still blends out)
        return
    }
    if it.on { fr.fired = intro_update(it, dt, p.clock) } // the blend out over the countdown
    res := ve.game_menu_update(&p.menu, input, 1, mixer, window)
    fr.changed, fr.click = res.changed, res.click
    if res.haptics { ve.haptics_apply_settings(&p.haptics, p.menu.settings) }
    if res.quit { p.quit = true }
    if res.to_title { ve.game_flow_to_title(&p.flow); it.on = false }
    if res.closed && p.flow.state == .Title && !it.on {
        round_start(p)
        fr.intro_started = it.on
    }
    if res.handled { return }
    choice, handled, click := ve.game_result_update(&p.result, input, &p.controls)
    fr.click |= click
    switch choice {
    case .Play_Again: p.restarts += 1; round_start(p)
    case .Title: to_title(p)
    case .Quit: p.quit = true
    case .None:
    }
    if handled || choice != .None { return }
    fr.began = ve.game_flow_tick(&p.flow, dt)
    fr.step = ve.game_flow_playing(&p.flow)
    return
}

// After a yard step: end the round when its rule says so.
play_after_step :: proc(p: ^Play) -> ve.Game_Outcome {
    y := p.yard
    o := outcome(y)
    if o == .None || !ve.game_flow_finish(&p.flow, o) { return .None }
    head := o == .Win ? "Out unseen" : y.caught_by >= 0 ? "Caught" : "Dawn"
    ve.game_result_open(&p.result, o, head)
    if o == .Win { ve.game_result_line(&p.result, "Through the east gate before anyone raised the alarm") }
    if o == .Lose && y.caught_by >= 0 { ve.game_result_line(&p.result, fmt.tprintf("%s saw you", GUARD_NAMES[y.caught_by])) }
    if o == .Lose && y.caught_by < 0 { ve.game_result_line(&p.result, "The shift changed and the yard filled up") }
    pl := &y.player
    ve.game_result_line(&p.result, fmt.tprintf("Takedowns %d  ·  times spotted %d  ·  bodies found %d", pl.takedowns, y.spotted, y.bodies_found))
    ve.game_result_line(&p.result, fmt.tprintf("Time %s  ·  cover taken %d  ·  vaults %d", clock(y.t), pl.covers, pl.vaults))
    return o
}

GUARD_NAMES := [GUARDS]string{"Hale", "Brandt", "Okoro", "Reyes"}

clock :: proc(t: f32) -> string {
    s := max(int(t), 0)
    return fmt.tprintf("%d:%02d", s / 60, s % 60)
}

// Gameplay input of one frame. dt scales the stick turn; the mouse turn is
// already an angle. Used by the window (per frame) and the check (per step).
player_input :: proc(controls: ^ve.Input_Action_Map, input: ^ve.InputState, dt: f32) -> (in_: Player_Input) {
    in_.move = ve.input_axis_vector(controls, input, "move_x", "move_y")
    in_.look = {ve.input_axis_value(controls, input, "look_x"), ve.input_axis_value(controls, input, "look_y")}
    in_.look += {ve.input_axis_value(controls, input, "turn_x"), ve.input_axis_value(controls, input, "turn_y")} * TURN_RATE * dt
    in_.run = ve.input_action_held(controls, input, "run")
    in_.crouch = ve.input_action_pressed(controls, input, "crouch")
    in_.cover = ve.input_action_pressed(controls, input, "cover")
    in_.vault = ve.input_action_pressed(controls, input, "vault")
    in_.aim = ve.input_action_held(controls, input, "aim")
    in_.takedown = ve.input_action_pressed(controls, input, "takedown")
    in_.swap = ve.input_action_pressed(controls, input, "shoulder")
    return
}
