package shmup

// Controls, the shared Title / Pause / Settings / Controls menus (engine
// game_menu.odin), and the round: Game_Flow and the Game_Result screen
// (engine game_flow.odin). Session is everything but drawing, so the window
// and the scripted input check (check.odin) run the very same update.
// Settings and bindings live in the game's own per-user data folder;
// shots and headless runs use the defaults and never create it.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
left: A LEFT PAD_DPAD_LEFT
right: D RIGHT PAD_DPAD_RIGHT
up: W UP PAD_DPAD_UP
down: S DOWN PAD_DPAD_DOWN
fire: SPACE J PAD_A PAD_TRIGGERRIGHT
focus: LSHIFT RSHIFT PAD_X PAD_TRIGGERLEFT
bomb: B K PAD_Y
pause: ESCAPE PAD_START
axis move_x: PAD_LEFTX -left +right
axis move_y: PAD_LEFTY -up +down
` + MENU_CONTROLS

// The menu keys without Space on confirm: Space fires, and the shot that ends
// a round must not also choose on the result screen.
MENU_CONTROLS :: `
menu_up: UP W PAD_DPAD_UP
menu_down: DOWN S PAD_DPAD_DOWN
menu_left: LEFT A PAD_DPAD_LEFT
menu_right: RIGHT D PAD_DPAD_RIGHT
menu_confirm: RETURN KP_ENTER PAD_A PAD_START
menu_back: ESCAPE BACKSPACE PAD_B
`

REBINDABLE := [?]string{"left", "right", "up", "down", "fire", "focus", "bomb", "move_x", "move_y"}

Session :: struct {
    sim:      Sim,
    seed:     u64,
    controls: ve.Input_Action_Map,
    menu:     ve.Game_Menu,
    flow:     ve.Game_Flow,
    result:   ve.Game_Result,
    hi_score: int, // this session
    quit:     bool,
    restarts: int, // Play again chosen
    titles:   int, // back to Title from the result screen
    mixer:    ^ve.Audio_Mixer,
}

session_init :: proc(p: ^Session, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    p.seed = seed
    p.mixer = mixer
    ve.input_action_map_load_text(&p.controls, CONTROLS)
    data_dir := load_settings ? ve.game_data_dir("voidengine", "shmup") : "" // shots never create the player's folder
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&p.menu, mixer, window) }
    p.flow = ve.game_flow_make()
    sim_start(&p.sim, seed)
    ve.game_menu_open(&p.menu, .Title)
}

session_destroy :: proc(p: ^Session) {
    sim_destroy(&p.sim)
    ve.input_action_map_destroy(&p.controls)
}

// A fresh round: the sim from the seed plus the round number (Play again
// meets a new sky), straight into play.
session_new_round :: proc(p: ^Session) {
    sim_destroy(&p.sim)
    sim_start(&p.sim, p.seed + u64(p.flow.rounds))
    ve.game_flow_start(&p.flow)
}

// The mode the session plays: the waves, or the bullet-hell boss (--hell).
hell_mode := false

sim_start :: proc(s: ^Sim, seed: u64) {
    if hell_mode { sim_init_hell(s, seed) } else { sim_init(s, seed) }
}

// Gameplay input from the action map (keys, pad, rebinding): the one place
// the window and the scripted check read the player.
player_input :: proc(controls: ^ve.Input_Action_Map, input: ^ve.InputState) -> Sim_Input {
    return {
        move  = ve.input_axis_vector(controls, input, "move_x", "move_y"),
        fire  = ve.input_action_held(controls, input, "fire"),
        focus = ve.input_action_held(controls, input, "focus"),
        bomb  = ve.input_action_pressed(controls, input, "bomb"),
    }
}

Frame_Result :: struct {
    stepped: bool, // the simulation advanced this frame
    click:   bool, // a menu moved or chose: UI click
    ended:   bool, // the round ended this frame
}

// One fixed step of the game with this frame's input: menus first, then the
// result screen, then play. window is the SDL window for fullscreen changes
// (nil headless).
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
    if res.closed && title { session_new_round(p) } // Title's Play
    if res.handled { return }
    if p.flow.state == .Title && !p.menu.open { ve.game_menu_open(&p.menu, .Title) }
    ve.game_flow_tick(&p.flow, STEP)
    if !ve.game_flow_playing(&p.flow) { return }
    sim_step(&p.sim, player_input(&p.controls, input))
    fr.stepped = true
    p.hi_score = max(p.hi_score, p.sim.score)
    if p.sim.won || p.sim.lost {
        session_finish(p)
        fr.ended = true
    }
    return
}

// Close the round with the sim's outcome and open the result screen.
session_finish :: proc(p: ^Session) {
    s := &p.sim
    outcome := s.won ? ve.Game_Outcome.Win : ve.Game_Outcome.Lose
    ve.game_flow_finish(&p.flow, outcome)
    p.hi_score = max(p.hi_score, s.score)
    ve.game_result_open(&p.result, outcome, s.won ? (s.hell_on ? "Pattern broken" : "Sky clear") : "Game over")
    ve.game_result_line(&p.result, fmt.tprintf("Score %d   (best %d)", s.score, p.hi_score))
    if s.hell_on {
        ve.game_result_line(&p.result, fmt.tprintf("Phases %d of %d   Grazes %d", s.won ? len(PHASES) : s.hell.phase, len(PHASES), s.hell.graze))
        ve.game_result_line(&p.result, fmt.tprintf("Lives left %d   Bombs used %d", max(s.lives, 0), s.bombs_used))
        ve.game_result_line(&p.result, fmt.tprintf("Bullets fired %d   Most at once %d", s.hell.fired, s.hell.peak))
        return
    }
    ve.game_result_line(&p.result, s.won ? "The dreadnought is down" : fmt.tprintf("Reached %s", wave_name(s.wave)))
    ve.game_result_line(&p.result, fmt.tprintf("Enemies down %d   Lives left %d", s.kills, max(s.lives, 0)))
    ve.game_result_line(&p.result, fmt.tprintf("Bombs used %d   Time %d:%02d", s.bombs_used, s.steps / 3600, s.steps / 60 % 60))
}

wave_name :: proc(w: int) -> string {
    if w >= len(WAVES) { return "the dreadnought" }
    return fmt.tprintf("wave %d of %d", w + 1, len(WAVES))
}
