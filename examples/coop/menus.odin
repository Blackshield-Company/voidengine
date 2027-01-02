package coop

// Controls, the shared Title / Pause / Settings / Controls menus (engine
// game_menu.odin) and the match: Game_Flow and the Game_Result screen
// (engine game_flow.odin). Session is everything but drawing, so the window
// and the scripted input check (check.odin) run the very same update. The
// Online session (listen server and three clients) is made once; each Play
// is a new match on it (match N of the session seed uses
// rng_seed_derive(seed, N)). With couch on, the second client takes the
// p2_ bindings (local co-op on one machine, still through the server).

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
move_left: A LEFT PAD_DPAD_LEFT PAD_LEFTX-
move_right: D RIGHT PAD_DPAD_RIGHT PAD_LEFTX+
move_up: W UP PAD_DPAD_UP PAD_LEFTY-
move_down: S DOWN PAD_DPAD_DOWN PAD_LEFTY+
shoot: SPACE J PAD_A
dash: LSHIFT K PAD_B
p2_left: KP_4
p2_right: KP_6
p2_up: KP_8
p2_down: KP_5
p2_shoot: KP_0
p2_dash: KP_PERIOD
net_stats: F3
pause: ESCAPE PAD_START
` + MENU_CONTROLS

MENU_CONTROLS :: `
menu_up: UP W PAD_DPAD_UP
menu_down: DOWN S PAD_DPAD_DOWN
menu_left: LEFT A PAD_DPAD_LEFT
menu_right: RIGHT D PAD_DPAD_RIGHT
menu_confirm: RETURN KP_ENTER PAD_START
menu_back: ESCAPE BACKSPACE
`

REBINDABLE := [?]string{"move_left", "move_right", "move_up", "move_down", "shoot", "dash", "p2_left", "p2_right", "p2_up", "p2_down", "p2_shoot", "p2_dash"}

Session :: struct {
    o:          ^Online,
    seed:       u64,
    couch:      bool,
    game_index: int,
    data_dir:   string,
    controls:   ve.Input_Action_Map,
    menu:       ve.Game_Menu,
    flow:       ve.Game_Flow,
    result:     ve.Game_Result,
    quit:       bool,
    restarts:   int,
    titles:     int,
    mixer:      ^ve.Audio_Mixer,
}

// The world the player sees (client 0's view).
view :: proc(p: ^Session) -> ^World { return p.o.clients[0].view }

session_init :: proc(p: ^Session, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil, couch := false) -> bool {
    p.seed, p.couch = seed, couch
    p.mixer = mixer
    ok, bad := ve.input_action_map_load_text(&p.controls, CONTROLS)
    fmt.assertf(ok, "CONTROLS line %d does not parse", bad)
    p.data_dir = load_settings ? ve.game_data_dir("voidengine", "coop") : ""
    ve.game_menu_init(&p.menu, TITLE, p.data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&p.menu, mixer, window) }
    p.flow = ve.game_flow_make()
    p.o = new(Online)
    if !online_make(p.o, session_game_seed(p), {false, !couch, true}, net_cond, {.Good, .Good, .Good}) {
        fmt.eprintln("coop: no loopback sockets for the match")
        return false
    }
    ve.game_menu_open(&p.menu, .Title)
    return true
}

session_destroy :: proc(p: ^Session) {
    if p.o != nil { online_destroy(p.o); free(p.o) }
    ve.input_action_map_destroy(&p.controls)
    delete(p.data_dir)
}

session_game_seed :: proc(p: ^Session) -> u64 { return ve.rng_seed_derive(p.seed, u64(p.game_index)) }

session_new_round :: proc(p: ^Session) {
    online_restart(p.o, session_game_seed(p))
    p.game_index += 1
    ve.game_flow_start(&p.flow)
}

ACTIONS := [2][6]string{
    {"move_left", "move_right", "move_up", "move_down", "shoot", "dash"},
    {"p2_left", "p2_right", "p2_up", "p2_down", "p2_shoot", "p2_dash"},
}

player_input :: proc(p: ^Session, input: ^ve.InputState, who: int) -> (in_: Player_Input) {
    c := &p.controls
    a := ACTIONS[who]
    if ve.input_action_held(c, input, a[0]) { in_.move.x -= 1 }
    if ve.input_action_held(c, input, a[1]) { in_.move.x += 1 }
    if ve.input_action_held(c, input, a[2]) { in_.move.y -= 1 }
    if ve.input_action_held(c, input, a[3]) { in_.move.y += 1 }
    in_.shoot = ve.input_action_held(c, input, a[4])
    in_.dash = ve.input_action_pressed(c, input, a[5])
    return
}

Frame_Result :: struct {
    acted, click, ended: bool,
}

session_update :: proc(p: ^Session, input: ^ve.InputState, window: ^SDL.Window = nil) -> (fr: Frame_Result) {
    if ve.input_action_pressed(&p.controls, input, "net_stats") { net_stats_on = !net_stats_on }
    if p.result.open {
        choice, _, click := ve.game_result_update(&p.result, input, &p.controls)
        fr.click = click
        switch choice {
        case .Play_Again:
            p.restarts += 1
            session_new_round(p)
        case .Title:
            p.titles += 1
            ve.game_flow_to_title(&p.flow)
            ve.game_menu_open(&p.menu, .Title)
        case .Quit: p.quit = true
        case .None:
        }
        return
    }
    title := p.menu.open && ve.game_menu_page(&p.menu) == .Title
    res := ve.game_menu_update(&p.menu, input, 1, p.mixer, window)
    fr.click = res.click
    if res.quit { p.quit = true }
    if res.to_title { ve.game_flow_to_title(&p.flow) }
    if res.closed && title { session_new_round(p) }
    if res.handled { return }
    if p.flow.state == .Title && !p.menu.open { ve.game_menu_open(&p.menu, .Title) }
    ve.game_flow_tick(&p.flow, DT)
    if !ve.game_flow_playing(&p.flow) { return }
    ins: [SEATS]Player_Input
    ins[0] = player_input(p, input, 0)
    if p.couch { ins[1] = player_input(p, input, 1) }
    fr.acted = ins[0].shoot || ins[0].move != {} || ins[0].dash
    online_step(p.o, ins)
    if view(p).over {
        session_finish(p)
        fr.ended = true
    }
    return
}

session_finish :: proc(p: ^Session) {
    v := view(p)
    won := v.won
    outcome := won ? ve.Game_Outcome.Win : ve.Game_Outcome.Lose
    ve.game_flow_finish(&p.flow, outcome)
    mins := int(v.t) / 60
    secs := int(v.t) % 60
    head := won ? fmt.tprintf("The lantern holds: all %d waves in %d:%02d", WAVES, mins, secs) : (v.lantern <= 0 ? fmt.tprintf("The lantern broke in wave %d", v.wave) : fmt.tprintf("The whole team fell in wave %d", v.wave))
    ve.game_result_open(&p.result, outcome, head)
    me := v.me >= 0 ? v.me : 0
    pl := &v.players[me]
    ve.game_result_line(&p.result, fmt.tprintf("%s (you): %d kills · %d revives · down %d times", PLAYER_NAME[me], pl.kills, pl.revives, pl.downs))
    kills, revives := 0, 0
    for &q in v.players[:SEATS] { kills += q.kills; revives += q.revives }
    ve.game_result_line(&p.result, fmt.tprintf("Team: %d kills · %d revives · lantern %.0f / %.0f", kills, revives, v.lantern, LANTERN_HP))
}
