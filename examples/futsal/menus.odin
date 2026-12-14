package futsal

// Controls, the shared Title / Pause / Settings / Controls menus
// (ve.Game_Menu), the round flow (ve.Game_Flow: title -> kick-off -> full
// time -> result) and the result screen (ve.Game_Result). Session is the whole
// playable game without a window: the window (render.odin) and the scripted
// input check (check.odin) both drive it one 60 Hz frame at a time with an
// InputState, so the check presses the same bindings a player does.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
left: A LEFT PAD_DPAD_LEFT
right: D RIGHT PAD_DPAD_RIGHT
up: W UP PAD_DPAD_UP
down: S DOWN PAD_DPAD_DOWN
pass: SPACE PAD_A
shoot: J MOUSE_LEFT PAD_X
tackle: K MOUSE_RIGHT PAD_B
switch: Q PAD_LEFTSHOULDER
sprint: LSHIFT PAD_RIGHTSHOULDER
pause: ESCAPE PAD_START
axis move_x: -left +right PAD_LEFTX
axis move_y: -down +up -PAD_LEFTY
` + ve.UI_MENU_CONTROLS_DEFAULT

REBINDABLE := [?]string{"left", "right", "up", "down", "pass", "shoot", "tackle", "switch", "sprint", "move_x", "move_y"}

MATCH_LENGTH :: f32(240) // one period of 4:00 game time
STEPS_PER_FRAME :: HZ / 60

Session :: struct {
    m:        Match,
    seed:     u64,
    round:    int,
    length:   f32,    // match length for new rounds
    skill:    [2]f32, // team pace / tackling for new rounds (1, 1 in the game)
    controls: ve.Input_Action_Map,
    menu:     ve.Game_Menu,
    result:   ve.Game_Result,
    flow:     ve.Game_Flow,
    events:   bit_set[Event], // this frame's sim events (sound, banners)
    banner:   f32,            // seconds left of the GOAL banner
    banner_team: int,
    quit:     bool,
    restarts: int,            // Play again chosen
    titles:   int,            // back to Title from the result screen
    matches:  int,            // rounds started
}

session_init :: proc(s: ^Session, seed: u64, data_dir: string) {
    s.seed = seed
    s.length = MATCH_LENGTH
    s.skill = {1, 1}
    if ok, line := ve.input_action_map_load_text(&s.controls, CONTROLS); !ok { fmt.eprintln("futsal: bad CONTROLS line", line) }
    ve.game_menu_init(&s.menu, TITLE, data_dir, &s.controls, CONTROLS, REBINDABLE[:])
    s.flow = ve.game_flow_make(0) // the kick-off pause is the countdown
    session_new_match(s)
}

session_destroy :: proc(s: ^Session) {
    match_destroy(&s.m)
    ve.input_action_map_destroy(&s.controls)
}

// A fresh match under player control (each round from the next seed).
session_new_match :: proc(s: ^Session) {
    if s.round > 0 { match_destroy(&s.m) }
    s.m = {}
    match_make(&s.m, s.seed + u64(s.round))
    s.round += 1
    s.m.human = STRIKER
    s.m.length = s.length
    s.m.skill = s.skill
    kickoff(&s.m, 0)
    s.m.wait = KICKOFF_WAIT
    s.banner = 0
}

session_start :: proc(s: ^Session) {
    session_new_match(s)
    ve.game_flow_start(&s.flow)
    s.matches += 1
}

// The one place gameplay input is read: the window and the check both come here.
player_input :: proc(controls: ^ve.Input_Action_Map, input: ^ve.InputState) -> Player_Input {
    return {
        move = ve.input_axis_vector(controls, input, "move_x", "move_y"),
        pass = ve.input_action_pressed(controls, input, "pass"),
        shoot = ve.input_action_held(controls, input, "shoot"),
        tackle = ve.input_action_pressed(controls, input, "tackle"),
        switch_ = ve.input_action_pressed(controls, input, "switch"),
        sprint = ve.input_action_held(controls, input, "sprint"),
    }
}

// One 60 Hz frame: menus first (they own the frame while open), then the
// result screen, then two simulation steps. mixer / window are nil headless.
session_frame :: proc(s: ^Session, input: ^ve.InputState, view_scale: f32 = 1, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) -> (click: bool) {
    s.events = {}
    s.banner = max(s.banner - 1.0 / 60, 0)
    if s.result.open {
        choice, _, c := ve.game_result_update(&s.result, input, &s.controls, view_scale)
        click = c
        switch choice {
        case .Play_Again:
            s.restarts += 1
            session_start(s)
        case .Title:
            s.titles += 1
            ve.game_flow_to_title(&s.flow)
            ve.game_menu_open(&s.menu, .Title)
            s.menu.wait_release = true // the confirm that chose Title must not also press Play
        case .Quit:
            s.quit = true
        case .None:
        }
        return
    }
    was_title := s.flow.state == .Title
    res := ve.game_menu_update(&s.menu, input, view_scale, mixer, window)
    click = res.click
    if res.quit { s.quit = true }
    if res.to_title { ve.game_flow_to_title(&s.flow); session_new_match(s) }
    if res.closed && was_title { session_start(s) }
    if res.handled || s.menu.open { return }
    if s.flow.state == .Title { ve.game_menu_open(&s.menu, .Title); return }
    ve.game_flow_tick(&s.flow, 1.0 / 60)
    if !ve.game_flow_playing(&s.flow) { return }
    s.m.pin = player_input(&s.controls, input)
    for k in 0 ..< STEPS_PER_FRAME {
        if k > 0 { s.m.pin.pass, s.m.pin.tackle, s.m.pin.switch_ = false, false, false } // presses count once
        step(&s.m)
        s.events += s.m.events
        if .Goal in s.m.events { s.banner = 2.2; s.banner_team = s.m.goal_team }
        if s.m.over { break }
    }
    if s.m.over { session_full_time(s) }
    return
}

session_full_time :: proc(s: ^Session) {
    m := &s.m
    outcome := ve.Game_Outcome.Draw
    if m.score[0] > m.score[1] { outcome = .Win } else if m.score[0] < m.score[1] { outcome = .Lose }
    if !ve.game_flow_finish(&s.flow, outcome) { return }
    head := outcome == .Win ? "You win" : outcome == .Lose ? "You lose" : "Draw"
    ve.game_result_open(&s.result, outcome, head)
    tot := max(m.poss[0] + m.poss[1], 1e-3)
    ve.game_result_line(&s.result, fmt.tprintf("Full time   %s %d - %d %s", TEAM_NAMES[0], m.score[0], m.score[1], TEAM_NAMES[1]))
    ve.game_result_line(&s.result, fmt.tprintf("Shots %d - %d   Passes %d - %d", m.shots[0], m.shots[1], m.passes[0], m.passes[1]))
    ve.game_result_line(&s.result, fmt.tprintf("Possession %d%% - %d%%   Tackles won %d - %d", int(100 * m.poss[0] / tot), int(100 * m.poss[1] / tot), m.tackles[0], m.tackles[1]))
    ve.game_result_line(&s.result, fmt.tprintf("Season: %d won, %d lost, %d drawn", s.flow.wins, s.flow.losses, s.flow.draws))
}

TEAM_NAMES := [2]string{"Red", "Gold"}
