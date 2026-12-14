package colony

// Controls, the shared Title / Pause / Settings / Controls menus (engine
// game_menu.odin) and the game: Game_Flow and the Game_Result screen (engine
// game_flow.odin). Session is everything but drawing, so the window and the
// scripted input check (check.odin) run the very same update. Each Play is a
// new valley (game N of the session seed uses rng_seed_derive(seed, N)).
// Held Designate paints the order onto every tile the cursor crosses.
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
designate: SPACE E PAD_A
tool_next: TAB Q PAD_Y
tool_prev: LSHIFT PAD_X
speed: F PAD_RIGHTSHOULDER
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

REBINDABLE := [?]string{"move_left", "move_right", "move_up", "move_down", "designate", "tool_next", "tool_prev", "speed"}

// One frame of player intent, from the bindings or a pilot.
Sim_Input :: struct {
    move:       [2]int, // a cursor step this frame
    designate:  bool,   // put the selected order on the cursor tile (held: on every tile crossed)
    tool_next:  bool,
    tool_prev:  bool,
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
    fast:       bool, // three steps a frame (the speed key)
    mixer:      ^ve.Audio_Mixer,
}

session_init :: proc(p: ^Session, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    p.seed = seed
    p.mixer = mixer
    ok, bad := ve.input_action_map_load_text(&p.controls, CONTROLS)
    fmt.assertf(ok, "CONTROLS line %d does not parse", bad)
    p.data_dir = load_settings ? ve.game_data_dir("voidengine", "colony") : ""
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
    in_.designate = ve.input_action_pressed(c, input, "designate") || (ve.input_action_held(c, input, "designate") && in_.move != {})
    in_.tool_next = ve.input_action_pressed(c, input, "tool_next")
    in_.tool_prev = ve.input_action_pressed(c, input, "tool_prev")
    if ve.input_action_pressed(c, input, "speed") { p.fast = !p.fast }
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
    if in_.tool_next { w.tool = Order((int(w.tool) + 1) % len(Order)); acted = true }
    if in_.tool_prev { w.tool = Order((int(w.tool) + len(Order) - 1) % len(Order)); acted = true }
    if in_.designate { if designate(w) { acted = true } }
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
    if p.fast { for _ in 0 ..< 2 { if !p.w.over { ev := p.w.events; sim_apply(&p.w, {}); p.w.events += ev } } }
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
    alive := alive_count(w)
    d := ve.env_date(w.env.clock)
    head := w.won ? fmt.tprintf("Spring again: %d of %d settlers made it", alive, SETTLERS) : fmt.tprintf("The colony failed: %s %d", ve.SEASON_NAMES[d.season], d.day_of_season + 1)
    ve.game_result_open(&p.result, outcome, head)
    ve.game_result_line(&p.result, fmt.tprintf("Wood %d · stone %d · food %d gathered · %d meals eaten", w.made[.Wood], w.made[.Stone], w.made[.Food], w.meals))
    ve.game_result_line(&p.result, fmt.tprintf("Beds %d · heaters %d · in store: wood %d, stone %d, food %d", w.built_beds, w.built_heaters, w.wood, w.stone, w.food))
    lost := 0
    for s in w.settlers {
        if s.alive { continue }
        lost += 1
        if lost <= 2 { ve.game_result_line(&p.result, fmt.tprintf("%s died of %s", s.name, s.cause)) }
    }
}
