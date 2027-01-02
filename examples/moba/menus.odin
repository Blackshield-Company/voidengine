package moba

// Controls, the shared Title / Pause / Settings / Controls menus (engine
// game_menu.odin) and the match: Game_Flow and the Game_Result screen
// (engine game_flow.odin). Session is everything but drawing, so the window
// and the scripted input check (check.odin) run the very same update. The
// Online session (listen server and two clients) is made once; each Play is
// a new match on it (match N of the session seed uses rng_seed_derive(seed, N)).

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
move_left: LEFT A PAD_DPAD_LEFT PAD_LEFTX-
move_right: RIGHT D PAD_DPAD_RIGHT PAD_LEFTX+
move_up: UP W PAD_DPAD_UP PAD_LEFTY-
move_down: DOWN S PAD_DPAD_DOWN PAD_LEFTY+
attack: SPACE J PAD_A
flare: Q NUM1 PAD_X
ward: E NUM2 PAD_Y
rush: R NUM3 PAD_LEFTSHOULDER
cinderfall: F NUM4 PAD_RIGHTSHOULDER
net_stats: F3
pause: ESCAPE PAD_START
` + MENU_CONTROLS

MENU_CONTROLS :: `
menu_up: UP W PAD_DPAD_UP
menu_down: DOWN S PAD_DPAD_DOWN
menu_left: LEFT A PAD_DPAD_LEFT
menu_right: RIGHT D PAD_DPAD_RIGHT
menu_confirm: RETURN KP_ENTER PAD_START
menu_back: ESCAPE BACKSPACE PAD_B
`

REBINDABLE := [?]string{"move_left", "move_right", "move_up", "move_down", "attack", "flare", "ward", "rush", "cinderfall"}
ABILITY_ACTIONS := [4]string{"flare", "ward", "rush", "cinderfall"}

Session :: struct {
    o:          ^Online,
    seed:       u64,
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

session_init :: proc(p: ^Session, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil, teammate := Skill.Bot) -> bool {
    p.seed = seed
    p.mixer = mixer
    ok, bad := ve.input_action_map_load_text(&p.controls, CONTROLS)
    fmt.assertf(ok, "CONTROLS line %d does not parse", bad)
    p.data_dir = load_settings ? ve.game_data_dir("voidengine", "moba") : ""
    ve.game_menu_init(&p.menu, TITLE, p.data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&p.menu, mixer, window) }
    p.flow = ve.game_flow_make()
    p.o = new(Online)
    if !online_make(p.o, session_game_seed(p), true, net_cond, {.Good, teammate}) {
        fmt.eprintln("moba: no loopback sockets for the match")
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

player_input :: proc(p: ^Session, input: ^ve.InputState) -> (in_: Hero_Input) {
    c := &p.controls
    if ve.input_action_held(c, input, "move_left") { in_.move.x -= 1 }
    if ve.input_action_held(c, input, "move_right") { in_.move.x += 1 }
    if ve.input_action_held(c, input, "move_up") { in_.move.y -= 1 }
    if ve.input_action_held(c, input, "move_down") { in_.move.y += 1 }
    in_.attack = ve.input_action_held(c, input, "attack")
    for a, k in ABILITY_ACTIONS { in_.ability[k] = ve.input_action_pressed(c, input, a) }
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
    in_ := player_input(p, input)
    fr.acted = in_.attack || in_.move != {} || in_.ability != {}
    online_step(p.o, in_)
    if view(p).over {
        session_finish(p)
        fr.ended = true
    }
    return
}

session_finish :: proc(p: ^Session) {
    v := view(p)
    me := v.me >= 0 ? v.me : 0
    won := v.winner == int(v.heroes[me].team)
    outcome := won ? ve.Game_Outcome.Win : ve.Game_Outcome.Lose
    ve.game_flow_finish(&p.flow, outcome)
    mins := int(v.t) / 60
    secs := int(v.t) % 60
    head := won ? fmt.tprintf("The red nexus burns: victory in %d:%02d", mins, secs) : fmt.tprintf("Your nexus fell at %d:%02d", mins, secs)
    if v.t >= TIME_CAP - 1 { head = won ? "Time: your nexus stands taller" : "Time: theirs stands taller" }
    ve.game_result_open(&p.result, outcome, head)
    h := &v.heroes[me]
    ve.game_result_line(&p.result, fmt.tprintf("%s: level %d · %d kills · %d deaths · %d minions", HERO_NAME[me], h.level, h.kills, h.deaths, h.minions))
    ve.game_result_line(&p.result, fmt.tprintf("Kills blue %d · red %d · towers left blue %d · red %d", v.kills[0], v.kills[1], towers_standing(v, 0), towers_standing(v, 1)))
}
