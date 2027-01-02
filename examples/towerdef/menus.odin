package towerdef

// Controls, the shared Title / Pause / Settings / Controls menus (engine
// game_menu.odin) and the game: Game_Flow and the Game_Result screen (engine
// game_flow.odin). Session is everything but drawing, so the window and the
// scripted input check (check.odin) run the very same update. Each Play is a
// new valley (game N of the session seed uses rng_seed_derive(seed, N)).
// Settings and bindings live in the game's per-user data folder; shots and
// headless runs use the defaults and never create it.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
move_left: LEFT A PAD_DPAD_LEFT
move_right: RIGHT D PAD_DPAD_RIGHT
move_up: UP W PAD_DPAD_UP
move_down: DOWN S PAD_DPAD_DOWN
build: SPACE E PAD_A
sell: X DELETE PAD_X
tower_next: TAB Q PAD_Y
call_wave: N RETURN PAD_RIGHTSHOULDER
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

REBINDABLE := [?]string{"move_left", "move_right", "move_up", "move_down", "build", "sell", "tower_next", "call_wave"}

// One frame of player intent, from the bindings or a pilot.
Sim_Input :: struct {
    move:       [2]int, // a cursor step this frame
    build:      bool,   // build the selected tower here, or upgrade the one here
    sell:       bool,
    tower_next: bool,
    call_wave:  bool,
}

Session :: struct {
    w:          World,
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
    held:       int, // frames a move has been held (key repeat)
    mixer:      ^ve.Audio_Mixer,
}

session_init :: proc(p: ^Session, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    p.seed = seed
    p.mixer = mixer
    ok, bad := ve.input_action_map_load_text(&p.controls, CONTROLS)
    fmt.assertf(ok, "CONTROLS line %d does not parse", bad)
    p.data_dir = load_settings ? ve.game_data_dir("voidengine", "towerdef") : ""
    ve.game_menu_init(&p.menu, TITLE, p.data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&p.menu, mixer, window) }
    p.flow = ve.game_flow_make()
    world_init(&p.w, session_game_seed(p))
    ve.game_menu_open(&p.menu, .Title)
}

session_destroy :: proc(p: ^Session) {
    world_destroy(&p.w)
    ve.input_action_map_destroy(&p.controls)
    delete(p.data_dir)
}

session_game_seed :: proc(p: ^Session) -> u64 { return ve.rng_seed_derive(p.seed, u64(p.game_index)) }

session_new_round :: proc(p: ^Session) {
    world_destroy(&p.w)
    world_init(&p.w, session_game_seed(p))
    p.game_index += 1
    ve.game_flow_start(&p.flow)
}

player_input :: proc(p: ^Session, input: ^ve.InputState) -> (in_: Sim_Input) {
    c := &p.controls
    dirs := [4]string{"move_left", "move_right", "move_up", "move_down"}
    steps := [4][2]int{{-1, 0}, {1, 0}, {0, -1}, {0, 1}}
    any_held := false
    for a, k in dirs {
        if ve.input_action_pressed(c, input, a) { in_.move = steps[k]; p.held = 0 }
        if ve.input_action_held(c, input, a) {
            any_held = true
            // key repeat: after 14 frames, a step every 4
            if p.held > 14 && (p.held - 14) % 4 == 0 { in_.move = steps[k] }
        }
    }
    p.held = any_held ? p.held + 1 : 0
    in_.build = ve.input_action_pressed(c, input, "build")
    in_.sell = ve.input_action_pressed(c, input, "sell")
    in_.tower_next = ve.input_action_pressed(c, input, "tower_next")
    in_.call_wave = ve.input_action_pressed(c, input, "call_wave")
    return
}

// One frame: the player's intent, then the valley steps. Returns whether the
// player did something (for the checks).
sim_apply :: proc(w: ^World, in_: Sim_Input) -> bool {
    if w.over { return false }
    w.events = {}
    acted := false
    if in_.move != {} {
        c := w.cursor + in_.move
        if in_map(c) { w.cursor = c; acted = true }
    }
    if in_.tower_next { w.selected = Tower_Kind((int(w.selected) + 1) % len(Tower_Kind)); acted = true }
    if in_.build { if build(w) { acted = true } }
    if in_.sell { if sell(w) { acted = true } }
    if in_.call_wave { if call_wave(w) { acted = true } }
    world_tick(w)
    return acted
}

Frame_Result :: struct {
    acted, click, ended: bool,
}

session_update :: proc(p: ^Session, input: ^ve.InputState, window: ^SDL.Window = nil) -> (fr: Frame_Result) {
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
    fr.acted = sim_apply(&p.w, player_input(p, input))
    if p.w.over {
        session_finish(p)
        fr.ended = true
    }
    return
}

session_finish :: proc(p: ^Session) {
    w := &p.w
    outcome := w.won ? ve.Game_Outcome.Win : ve.Game_Outcome.Lose
    ve.game_flow_finish(&p.flow, outcome)
    head := w.won ? fmt.tprintf("The keep stands: %d of %d lives left", w.lives, LIVES) : fmt.tprintf("The keep fell in wave %d of %d", w.wave, WAVES)
    ve.game_result_open(&p.result, outcome, head)
    ve.game_result_line(&p.result, fmt.tprintf("Raiders stopped %d · got through %d", w.killed, w.leaked))
    best, bk := -1, -1
    for t, i in w.towers { if t.kills > bk { best, bk = i, t.kills } }
    ve.game_result_line(&p.result, fmt.tprintf("Towers %d · gold earned %d · spent %d", len(w.towers), w.earned, w.spent_total))
    if best >= 0 {
        t := w.towers[best]
        ve.game_result_line(&p.result, fmt.tprintf("Best tower: %s level %d (%d raiders)", TOWERS[t.kind].name, t.level, t.kills))
    }
}
