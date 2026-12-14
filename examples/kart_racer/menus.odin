package kart_racer

// The round of play around the race: Title, a 3-2-1 countdown, the race, the
// result (top three wins), Play again. Title, Pause, Settings and Controls
// are the engine's shared Game_Menu; the result screen is ve.Game_Result and
// the round is ve.Game_Flow. play_frame is the whole frame's logic, used by
// the window (render.odin) and by the scripted headless check (check.odin):
// both feed it an InputState, so the check drives the car through the same
// bindings a player uses.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
throttle: W UP
brake: S DOWN
steer_left: A LEFT PAD_DPAD_LEFT
steer_right: D RIGHT PAD_DPAD_RIGHT
handbrake: SPACE PAD_X
reset: R PAD_Y
camera: C PAD_RIGHTSHOULDER
pause: ESCAPE PAD_START
axis steer: -steer_left +steer_right PAD_LEFTX
axis accel: +throttle PAD_TRIGGERRIGHT
axis decel: +brake PAD_TRIGGERLEFT
` + ve.UI_MENU_CONTROLS_DEFAULT

// The pause action stays on Esc / pad Start so the menu is always reachable.
REBINDABLE := [?]string{"throttle", "brake", "steer_left", "steer_right", "handbrake", "reset", "camera", "steer", "accel", "decel"}

LAPS :: 3
COUNTDOWN_S :: 3
PODIUM :: 3 // finish in the top three to win

Play :: struct {
    race:       Race,
    seed:       u64,
    laps:       int,
    flow:       ve.Game_Flow,
    menu:       ve.Game_Menu,
    result:     ve.Game_Result,
    controls:   ve.Input_Action_Map,
    acc:        f32, // fixed-step accumulator
    cam_mode:   int, // 0 chase, 1 bumper
    finish_pos: int, // the player's finishing position (0: not finished)
    dnf:        bool,
    restarts:   int, // rounds started from the result screen
    choice:     ve.Game_Result_Choice, // the last result screen choice
    quit:       bool,
    menu_changed: bool, // a setting changed this frame (apply volumes)
    events:     bit_set[Race_Event], // this frame's, for sound
    countdown:  int, // the number shown last frame (sound: a beep on each)
}

// data_dir "" keeps the defaults and never creates the player's folder (shots, checks).
play_init :: proc(p: ^Play, seed: u64, laps: int, data_dir: string, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    p.seed, p.laps = seed, laps
    p.flow = ve.game_flow_make(COUNTDOWN_S)
    if ok, line := ve.input_action_map_load_text(&p.controls, CONTROLS); !ok { fmt.eprintln("kart_racer: bad CONTROLS line", line) }
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    if len(data_dir) > 0 { ve.game_menu_load(&p.menu, mixer, window) }
    race_make(&p.race, seed, laps, -1) // the title shows an AI race (attract)
    ve.game_menu_open(&p.menu, .Title)
}

play_destroy :: proc(p: ^Play) {
    race_destroy(&p.race)
    ve.input_action_map_destroy(&p.controls)
}

// A fresh race with the player in car 0 (pole position), then the countdown.
play_start :: proc(p: ^Play) {
    race_destroy(&p.race)
    race_make(&p.race, p.seed, p.laps, 0)
    p.acc = 0
    p.finish_pos, p.dnf = 0, false
    ve.game_menu_close(&p.menu)
    ve.game_result_close(&p.result)
    ve.game_flow_start(&p.flow)
    p.countdown = ve.game_flow_countdown_number(&p.flow)
}

play_to_title :: proc(p: ^Play) {
    race_destroy(&p.race)
    race_make(&p.race, p.seed, p.laps, -1)
    p.acc = 0
    ve.game_flow_to_title(&p.flow)
    ve.game_menu_open(&p.menu, .Title)
}

// The one place gameplay input is read (window and scripted check alike).
player_input :: proc(controls: ^ve.Input_Action_Map, input: ^ve.InputState) -> Player_Input {
    return {
        accel = clamp(ve.input_axis_value(controls, input, "accel"), 0, 1),
        decel = clamp(ve.input_axis_value(controls, input, "decel"), 0, 1),
        steer = clamp(ve.input_axis_value(controls, input, "steer"), -1, 1),
        handbrake = ve.input_action_held(controls, input, "handbrake"),
        reset = ve.input_action_pressed(controls, input, "reset"),
        camera = ve.input_action_pressed(controls, input, "camera"),
    }
}

// One frame: menus, result screen, countdown, then the fixed-step race.
// mixer / window are optional (volumes and fullscreen apply at once in play).
play_frame :: proc(p: ^Play, input: ^ve.InputState, dt: f32, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) -> (menu_click: bool) {
    p.events = {}
    p.menu_changed = false
    if p.result.open {
        choice, _, click := ve.game_result_update(&p.result, input, &p.controls)
        switch choice {
        case .Play_Again: p.choice = choice; p.restarts += 1; play_start(p)
        case .Title: p.choice = choice; play_to_title(p)
        case .Quit: p.choice = choice; p.quit = true
        case .None:
        }
        return click
    }
    was_title := p.menu.open && ve.game_menu_page(&p.menu) == .Title
    res := ve.game_menu_update(&p.menu, input, 1, mixer, window)
    if res.quit { p.quit = true }
    p.menu_changed = res.changed
    if res.to_title { play_to_title(p) }
    if res.closed && was_title { play_start(p) }
    if res.handled {
        if p.flow.state == .Title { attract(p, dt) }
        return res.click
    }
    pin := player_input(&p.controls, input)
    if pin.camera { p.cam_mode = (p.cam_mode + 1) % 2 }
    if p.flow.state == .Countdown {
        ve.game_flow_tick(&p.flow, dt)
        p.countdown = ve.game_flow_countdown_number(&p.flow)
        return false
    }
    if p.flow.state != .Play { return false }
    ve.game_flow_tick(&p.flow, dt)
    r := &p.race
    reset := pin.reset
    p.acc += dt
    for p.acc >= DT {
        r.pin = pin
        r.pin.reset = reset
        reset = false
        r.events = {}
        step(r)
        p.events += r.events
        p.acc -= DT
        if play_decided(p) { break }
    }
    return false
}

// The title's background: the AI race keeps going.
attract :: proc(p: ^Play, dt: f32) {
    p.acc += dt
    for p.acc >= DT {
        step(&p.race)
        p.acc -= DT
    }
    if p.race.leader_t > 0 && p.race.t > p.race.leader_t + 8 { // round again
        race_destroy(&p.race)
        race_make(&p.race, p.seed, p.laps, -1)
    }
}

// The rule: when the player finishes, positions 1-3 win, 4-6 lose; DNF_S
// after the leader finishes without finishing is a loss too.
play_decided :: proc(p: ^Play) -> bool {
    r := &p.race
    me := &r.cars[r.player]
    switch {
    case me.finished > 0:
        p.finish_pos = position_of(r, r.player)
        outcome := p.finish_pos <= PODIUM ? ve.Game_Outcome.Win : .Lose
        ve.game_flow_finish(&p.flow, outcome)
        ve.game_result_open(&p.result, outcome, outcome == .Win ? (p.finish_pos == 1 ? "Victory!" : "On the podium") : "Off the podium")
        ve.game_result_line(&p.result, fmt.tprintf("Finished %s of %d", ordinal(p.finish_pos), CARS))
        ve.game_result_line(&p.result, fmt.tprintf("Race time %s", lap_text(me.finished)))
        ve.game_result_line(&p.result, fmt.tprintf("Best lap %s", lap_text(me.best_lap)))
        if me.resets > 0 { ve.game_result_line(&p.result, fmt.tprintf("Put back on the track %d time%s", me.resets, me.resets == 1 ? "" : "s")) }
        return true
    case r.leader_t > 0 && r.t - r.leader_t > DNF_S:
        p.dnf = true
        ve.game_flow_finish(&p.flow, .Lose)
        ve.game_result_open(&p.result, .Lose, "Did not finish")
        ve.game_result_line(&p.result, fmt.tprintf("Lap %d of %d when the time ran out", clamp(me.laps + 1, 1, r.laps), r.laps))
        ve.game_result_line(&p.result, fmt.tprintf("The winner finished %.0f s before", r.t - r.leader_t))
        if me.best_lap > 0 { ve.game_result_line(&p.result, fmt.tprintf("Best lap %s", lap_text(me.best_lap))) }
        return true
    }
    return false
}

ordinal :: proc(n: int) -> string {
    switch n {
    case 1: return "1st"
    case 2: return "2nd"
    case 3: return "3rd"
    }
    return fmt.tprintf("%dth", n)
}

// m:ss.t
lap_text :: proc(s: f32) -> string {
    if s <= 0 { return "-:--.-" }
    m := int(s) / 60
    return fmt.tprintf("%d:%04.1f", m, s - f32(m * 60))
}
