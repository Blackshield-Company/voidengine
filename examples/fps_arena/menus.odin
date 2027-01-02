package fps_arena

// Controls, menus and the round: the engine's shared Game_Menu (Title, Pause,
// Settings, Controls), Game_Flow (countdown, play, result) and Game_Result
// (win / lose screen). Play holds all of it plus the arena, so the window and
// the headless input check (check.odin) run the same code: one frame of
// input goes through play_frame, then the arena steps with player_input.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

// look_x / look_y: the mouse (radians per pixel); turn_x / turn_y: the right
// stick (scaled by TURN_RATE per second). Both turn the view.
CONTROLS :: `
forward: W UP PAD_DPAD_UP
back: S DOWN PAD_DPAD_DOWN
left: A LEFT PAD_DPAD_LEFT
right: D RIGHT PAD_DPAD_RIGHT
jump: SPACE PAD_A
fire: MOUSE_LEFT PAD_TRIGGERRIGHT F
aim: MOUSE_RIGHT PAD_TRIGGERLEFT E
reload: R PAD_X
weapon_next: Q MOUSE_WHEEL_DOWN PAD_Y
weapon_1: NUM1
weapon_2: NUM2
weapon_3: NUM3
weapon_4: NUM4
pause: ESCAPE PAD_START
axis move_x: -left +right PAD_LEFTX
axis move_y: -back +forward -PAD_LEFTY
axis look_x: MOUSE_X*0.0025
axis look_y: MOUSE_Y*0.0025
axis turn_x: PAD_RIGHTX
axis turn_y: PAD_RIGHTY
` + ve.UI_MENU_CONTROLS_DEFAULT

REBINDABLE := [?]string{"forward", "back", "left", "right", "jump", "fire", "aim", "reload", "weapon_next", "move_x", "move_y", "look_x", "look_y", "turn_x", "turn_y"}

COUNTDOWN_S :: 3

Play :: struct {
    controls:    ve.Input_Action_Map,
    menu:        ve.Game_Menu,
    flow:        ve.Game_Flow,
    result:      ve.Game_Result,
    arena:       ^Arena,
    seed:        u64,
    frag_target: int,
    time_limit:  f32,
    restarts:    int, // Play again chosen
    quit:        bool,
    haptics:     ve.Haptics, // pad rumble on hits (play_rumble), from Settings > Rumble
    online:      ^Online,    // online play (online.odin): arena is then client 0's view
}

Frame_Result :: struct {
    step:    bool, // the arena may step this frame
    changed: bool, // a setting changed (apply volumes)
    began:   bool, // the countdown ended this frame
    click:   bool,
}

play_init :: proc(p: ^Play, seed: u64, load_settings: bool, frag_target := FRAG_TARGET, time_limit := ROUND_S, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    p.seed, p.frag_target, p.time_limit = seed, frag_target, time_limit
    ve.input_action_map_load_text(&p.controls, CONTROLS)
    data_dir := load_settings ? ve.game_data_dir("voidengine", "fps_arena") : "" // shots and checks never create the player's folder
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    ve.game_menu_enable_haptics(&p.menu) // Settings: Rumble on / off and its strength
    if load_settings { ve.game_menu_load(&p.menu, mixer, window) }
    p.haptics = ve.haptics_from_settings(p.menu.settings)
    p.flow = ve.game_flow_make(COUNTDOWN_S)
    p.arena = new(Arena)
    arena_make(p.arena, p.seed, true, p.frag_target, p.time_limit)
    if want_online { online_attach(p) }
}

// One arena step with the player's input: the arena itself, or online a tick
// of the listen server and its clients (the arena is then the local view).
play_step :: proc(p: ^Play, in_: Player_Input) {
    if p.online != nil { online_step(p.online, in_); return }
    step(p.arena, in_)
}

// Rumble pad 1 for what the last step did to the player: a heavy thud when
// killed, a jolt when hit, a short buzz on a frag, a tick when a shot lands,
// a faint kick on firing (scaled by the Rumble strength; nothing when off).
play_rumble :: proc(p: ^Play, input: ^ve.InputState, ev: bit_set[Event]) {
    h := &p.haptics
    switch {
    case .Died in ev: ve.haptics_rumble(h, input, 0, 0.9, 0.6, 0.45)
    case .Hurt in ev: ve.haptics_rumble(h, input, 0, 0.7, 0.35, 0.18)
    case .Frag in ev: ve.haptics_rumble(h, input, 0, 0.35, 0.6, 0.12)
    case .Hit in ev:  ve.haptics_rumble(h, input, 0, 0, 0.35, 0.06)
    case .Fire in ev: ve.haptics_rumble(h, input, 0, 0.12, 0.08, 0.04)
    }
}

play_destroy :: proc(p: ^Play) {
    ve.haptics_close(&p.haptics)
    if p.online != nil {
        online_destroy(p.online) // the view in p.arena goes with it
        free(p.online)
    } else {
        arena_destroy(p.arena)
        free(p.arena)
    }
    ve.input_action_map_destroy(&p.controls)
}

// A fresh round on the same arena (same seed: the layout stays, the fight differs with you).
round_start :: proc(p: ^Play) {
    if p.online != nil {
        online_restart(p.online) // p.arena (the view) is remade in place
    } else {
        arena_destroy(p.arena)
        p.arena^ = {}
        arena_make(p.arena, p.seed, true, p.frag_target, p.time_limit)
    }
    ve.game_flow_start(&p.flow)
}

to_title :: proc(p: ^Play) {
    ve.game_flow_to_title(&p.flow)
    ve.game_menu_open(&p.menu, .Title)
}

// One frame of menus, result screen and flow.
play_frame :: proc(p: ^Play, input: ^ve.InputState, dt: f32, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) -> (fr: Frame_Result) {
    res := ve.game_menu_update(&p.menu, input, 1, mixer, window)
    fr.changed, fr.click = res.changed, res.click
    if res.haptics { ve.haptics_apply_settings(&p.haptics, p.menu.settings) }
    if res.quit { p.quit = true }
    if res.to_title { ve.game_flow_to_title(&p.flow) }
    if res.closed && p.flow.state == .Title { round_start(p) } // Title: Play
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

// After an arena step: end the round when its rule says so.
play_after_step :: proc(p: ^Play) -> ve.Game_Outcome {
    a := p.arena
    o := outcome(a)
    if o == .None || !ve.game_flow_finish(&p.flow, o) { return .None }
    me := &a.bots[0]
    best := best_bot(a)
    timed_out := me.frags < a.frag_target && a.bots[best].frags < a.frag_target
    head := o == .Win ? (timed_out ? "Time up: you lead" : "Victory") : (timed_out ? "Time up" : "Defeated")
    ve.game_result_open(&p.result, o, head)
    if o == .Win && !timed_out { ve.game_result_line(&p.result, fmt.tprintf("First to %d frags", a.frag_target)) }
    if o == .Lose && !timed_out { ve.game_result_line(&p.result, fmt.tprintf("%s reached %d frags first", NAMES[best], a.frag_target)) }
    ve.game_result_line(&p.result, fmt.tprintf("You: %d frags, %d death%s, %d%% accuracy", me.frags, me.deaths, me.deaths == 1 ? "" : "s", me.shots > 0 ? 100 * me.hits / me.shots : 0))
    ve.game_result_line(&p.result, fmt.tprintf("%s %d  ·  %s %d  ·  %s %d", NAMES[1], a.bots[1].frags, NAMES[2], a.bots[2].frags, NAMES[3], a.bots[3].frags))
    ve.game_result_line(&p.result, fmt.tprintf("Round time %s", clock(a.t)))
    return o
}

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
    in_.jump = ve.input_action_pressed(controls, input, "jump")
    in_.fire = ve.input_action_held(controls, input, "fire")
    in_.reload = ve.input_action_pressed(controls, input, "reload")
    in_.ads = ve.input_action_held(controls, input, "aim")
    in_.next = ve.input_action_pressed(controls, input, "weapon_next")
    for n, k in ([4]string{"weapon_1", "weapon_2", "weapon_3", "weapon_4"}) { if ve.input_action_pressed(controls, input, n) { in_.slot = k + 1 } }
    return
}
