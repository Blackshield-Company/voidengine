package farm

// Controls, the shared Title / Pause / Settings / Controls menus (engine
// game_menu.odin) and the game: Game_Flow and the Game_Result screen (engine
// game_flow.odin). Session is everything but drawing, so the window and the
// scripted input check (check.odin) run the very same update. Each Play is a
// new farm (game N of the session seed uses rng_seed_derive(seed, N)), except
// that the window continues a saved farm (saved each night) on the first Play.
// Settings, bindings and the save live in the game's per-user data folder;
// shots and headless runs use the defaults and never create it.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
move_left: LEFT A PAD_DPAD_LEFT
move_right: RIGHT D PAD_DPAD_RIGHT
move_up: UP W PAD_DPAD_UP
move_down: DOWN S PAD_DPAD_DOWN
use: SPACE E PAD_A
seed_next: TAB Q PAD_Y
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

REBINDABLE := [?]string{"move_left", "move_right", "move_up", "move_down", "use", "seed_next"}

// One frame of player intent, from the bindings or a pilot.
Sim_Input :: struct {
    move:      [2]int, // held direction
    use:       bool,
    seed_next: bool,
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
    continued:  bool,
    mixer:      ^ve.Audio_Mixer,
}

session_init :: proc(p: ^Session, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    p.seed = seed
    p.mixer = mixer
    ok, bad := ve.input_action_map_load_text(&p.controls, CONTROLS)
    fmt.assertf(ok, "CONTROLS line %d does not parse", bad)
    p.data_dir = load_settings ? ve.game_data_dir("voidengine", "farm") : ""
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
    if !p.continued {
        p.continued = true // only the first Play of a window session continues a save
        if load_game(p.data_dir, &p.w) { ve.game_flow_start(&p.flow); return }
    }
    ve.game_flow_start(&p.flow)
}

player_input :: proc(p: ^Session, input: ^ve.InputState) -> (in_: Sim_Input) {
    c := &p.controls
    held :: proc(c: ^ve.Input_Action_Map, input: ^ve.InputState, a: string) -> bool { return ve.input_action_held(c, input, a) }
    switch {
    case held(c, input, "move_left"): in_.move = {-1, 0}
    case held(c, input, "move_right"): in_.move = {1, 0}
    case held(c, input, "move_up"): in_.move = {0, -1}
    case held(c, input, "move_down"): in_.move = {0, 1}
    }
    in_.use = ve.input_action_pressed(c, input, "use")
    in_.seed_next = ve.input_action_pressed(c, input, "seed_next")
    return
}

// The next seed in the cycle (all crops; the stall sells only those in season).
next_crop :: proc(c: Crop) -> Crop {
    n := int(c) + 1
    if n >= len(Crop) { n = 1 }
    return Crop(n)
}

// One frame: time passes, then the player's intent. Returns whether the
// player did something (for the checks).
sim_apply :: proc(w: ^World, in_: Sim_Input) -> bool {
    if w.over { return false }
    w.events = {}
    acted := false
    if in_.seed_next { w.selected = next_crop(w.selected); acted = true }
    if try_move(w, in_.move) { acted = true }
    if in_.use { if use(w) { acted = true } }
    if !w.over { world_tick(w) }
    return acted
}

Frame_Result :: struct {
    acted, click, ended, slept: bool,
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
    fr.slept = .Morning in p.w.events
    if fr.slept { save_game(p.data_dir, &p.w) }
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
    d := ve.env_date(w.env.clock)
    head := w.won ? fmt.tprintf("The farm thrives: %d gold", w.gold) : fmt.tprintf("Winter came: %d of %d gold", w.gold, GOAL)
    ve.game_result_open(&p.result, outcome, head)
    ve.game_result_line(&p.result, fmt.tprintf("%s %d · %d of %d days farmed", ve.SEASON_NAMES[d.season], d.day_of_season + 1, w.day, FARM_DAYS))
    ve.game_result_line(&p.result, fmt.tprintf("Crops harvested %d · shipped %d", w.harvested, w.shipped))
    best, bn := Crop.None, 0
    for c in Crop { if w.best[c] > bn { best, bn = c, w.best[c] } }
    if best != .None { ve.game_result_line(&p.result, fmt.tprintf("Best crop: %s (%d)", CROPS[best].name, bn)) }
    ve.game_result_line(&p.result, fmt.tprintf("Rainy days %d · nights passed out %d", w.rainy_days, w.passed_out))
}
