package physpuzzle

// Controls, the shared Title / Pause / Settings / Controls menus (engine
// game_menu.odin) and the round: Game_Flow and the Game_Result screen
// (engine game_flow.odin). Session is everything but drawing, so the window
// and the scripted input check (check.odin) run the very same update.
// Settings and bindings live in the game's per-user data folder; shots and
// headless runs use the defaults and never create it.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
left: A LEFT PAD_DPAD_LEFT
right: D RIGHT PAD_DPAD_RIGHT
up: W UP PAD_DPAD_UP
down: S DOWN PAD_DPAD_DOWN
place: SPACE MOUSE_LEFT PAD_A
remove: X MOUSE_RIGHT PAD_X
next_piece: TAB PAD_Y
rotate_left: Q PAD_LEFTSHOULDER
rotate_right: E PAD_RIGHTSHOULDER
go: G PAD_B
restart: R PAD_BACK
pause: ESCAPE PAD_START
axis move_x: PAD_LEFTX -left +right
axis move_y: PAD_LEFTY -up +down
` + MENU_CONTROLS

// The menu keys without Space on confirm (Space places a piece) and without
// PAD_B on back (B is Go).
MENU_CONTROLS :: `
menu_up: UP W PAD_DPAD_UP
menu_down: DOWN S PAD_DPAD_DOWN
menu_left: LEFT A PAD_DPAD_LEFT
menu_right: RIGHT D PAD_DPAD_RIGHT
menu_confirm: RETURN KP_ENTER PAD_A PAD_START
menu_back: ESCAPE BACKSPACE
`

REBINDABLE := [?]string{"left", "right", "up", "down", "place", "remove", "next_piece", "rotate_left", "rotate_right", "go", "restart", "move_x", "move_y"}

Session :: struct {
    sim:      Sim,
    seed:     u64,
    controls: ve.Input_Action_Map,
    menu:     ve.Game_Menu,
    flow:     ve.Game_Flow,
    result:   ve.Game_Result,
    quit:     bool,
    restarts: int, // Play again chosen
    titles:   int, // back to Title from the result screen
    mixer:    ^ve.Audio_Mixer,
}

session_init :: proc(p: ^Session, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    p.seed = seed
    p.mixer = mixer
    ve.input_action_map_load_text(&p.controls, CONTROLS)
    data_dir := load_settings ? ve.game_data_dir("voidengine", "physpuzzle") : "" // shots never create the player's folder
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&p.menu, mixer, window) }
    p.flow = ve.game_flow_make()
    sim_init(&p.sim, seed)
    ve.game_menu_open(&p.menu, .Title)
}

session_destroy :: proc(p: ^Session) {
    sim_destroy(&p.sim)
    ve.input_action_map_destroy(&p.controls)
}

session_new_round :: proc(p: ^Session) {
    sim_destroy(&p.sim)
    sim_init(&p.sim, p.seed)
    ve.game_flow_start(&p.flow)
}

// Gameplay input from the action map (keys, pad, mouse, rebinding): the one
// place the window and the scripted check read the player.
player_input :: proc(p: ^Session, input: ^ve.InputState) -> Sim_Input {
    c := &p.controls
    in_ := Sim_Input{
        move = ve.input_axis_vector(c, input, "move_x", "move_y"),
        place = ve.input_action_pressed(c, input, "place"),
        remove = ve.input_action_pressed(c, input, "remove"),
        next = ve.input_action_pressed(c, input, "next_piece"),
        rotate_l = ve.input_action_pressed(c, input, "rotate_left"),
        rotate_r = ve.input_action_pressed(c, input, "rotate_right"),
        go = ve.input_action_pressed(c, input, "go"),
        restart = ve.input_action_pressed(c, input, "restart"),
    }
    // the mouse moves the cursor when it moves (the renderer's logical size
    // already maps it to view pixels)
    if input.mouse_dx != 0 || input.mouse_dy != 0 {
        in_.point = {f32(input.mouse_x), f32(input.mouse_y)}
        in_.has_point = true
    }
    return in_
}

Frame_Result :: struct {
    stepped: bool,
    click:   bool,
    ended:   bool,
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
    ve.game_flow_tick(&p.flow, STEP)
    if !ve.game_flow_playing(&p.flow) { return }
    sim_step(&p.sim, player_input(p, input))
    fr.stepped = true
    if sim_done(&p.sim) {
        session_finish(p)
        fr.ended = true
    }
    return
}

session_finish :: proc(p: ^Session) {
    s := &p.sim
    outcome := s.won ? ve.Game_Outcome.Win : ve.Game_Outcome.Lose
    ve.game_flow_finish(&p.flow, outcome)
    ve.game_result_open(&p.result, outcome, s.won ? "Workshop cleared" : "Out of tries")
    cleared := s.won ? len(LEVELS) : s.level
    ve.game_result_line(&p.result, fmt.tprintf("Levels cleared %d of %d", cleared, len(LEVELS)))
    if !s.won { ve.game_result_line(&p.result, fmt.tprintf("Stuck on \"%s\"", LEVELS[s.level].name)) }
    ve.game_result_line(&p.result, fmt.tprintf("Runs %d   Pieces placed %d", s.tries_used, s.pieces_used))
    ve.game_result_line(&p.result, fmt.tprintf("Time %d:%02d", s.steps / 3600, s.steps / 60 % 60))
}
