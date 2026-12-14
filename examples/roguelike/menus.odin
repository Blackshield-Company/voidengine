package roguelike

// Controls, the shared Title / Pause / Settings / Controls menus (engine
// game_menu.odin) and the run: Game_Flow and the Game_Result screen with the
// run summary (engine game_flow.odin). Session is everything but drawing, so
// the window and the scripted input check (check.odin) run the same update.
// Each Play starts a new run: run N of the session seed has its own run seed
// (rng_seed_derive(seed, N)), so "Play again" is a new dungeon and a seed
// replays the same sequence of runs. Settings, bindings, the quick save and
// the meta progression live in the game's per-user data folder; shots and
// headless runs keep everything in memory and never create it.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
left: LEFT H KP_4 PAD_DPAD_LEFT
right: RIGHT L KP_6 PAD_DPAD_RIGHT
up: UP K KP_8 PAD_DPAD_UP
down: DOWN J KP_2 PAD_DPAD_DOWN
up_left: Y KP_7
up_right: U KP_9
down_left: B KP_1
down_right: N KP_3
wait: PERIOD KP_5 PAD_X
quaff: Q PAD_Y
descend: G KP_PLUS PAD_A
save: F5
load: F9
pause: ESCAPE PAD_START
` + MENU_CONTROLS

// The menu keys without the arrow keys' W / A / S / D twins (free for the
// game) and without PAD_A on confirm (PAD_A takes the stairs).
MENU_CONTROLS :: `
menu_up: UP PAD_DPAD_UP
menu_down: DOWN PAD_DPAD_DOWN
menu_left: LEFT PAD_DPAD_LEFT
menu_right: RIGHT PAD_DPAD_RIGHT
menu_confirm: RETURN SPACE KP_ENTER PAD_START
menu_back: ESCAPE BACKSPACE PAD_B
`

REBINDABLE := [?]string{
    "left", "right", "up", "down", "up_left", "up_right", "down_left", "down_right",
    "wait", "quaff", "descend", "save", "load",
}

DIR_ACTIONS := [8]string{"left", "right", "up", "down", "up_left", "up_right", "down_left", "down_right"}
DIR_VECS := [8][2]int{{-1, 0}, {1, 0}, {0, -1}, {0, 1}, {-1, -1}, {1, -1}, {-1, 1}, {1, 1}}

Session :: struct {
    g:         ^Game,
    seed:      u64,
    run_index: int, // runs started this session (run N uses rng_seed_derive(seed, N))
    meta:      Meta,
    earned:    Meta_Unlocks, // unlocks earned by the last finished run
    data_dir:  string, // "" = keep the meta in memory
    controls:  ve.Input_Action_Map,
    menu:      ve.Game_Menu,
    flow:      ve.Game_Flow,
    result:    ve.Game_Result,
    quit:      bool,
    restarts:  int,
    titles:    int,
    mixer:     ^ve.Audio_Mixer,
}

session_init :: proc(p: ^Session, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    p.seed = seed
    p.mixer = mixer
    ve.input_action_map_load_text(&p.controls, CONTROLS)
    p.data_dir = load_settings ? ve.game_data_dir("voidengine", "roguelike") : ""
    ve.game_menu_init(&p.menu, TITLE, p.data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    if load_settings {
        ve.game_menu_load(&p.menu, mixer, window)
        p.meta = meta_load(p.data_dir)
    }
    p.flow = ve.game_flow_make()
    p.g = new(Game)
    game_init(p.g, session_run_seed(p), p.meta.unlocks) // the floor behind the title
    ve.game_menu_open(&p.menu, .Title)
}

session_destroy :: proc(p: ^Session) {
    game_destroy(p.g)
    free(p.g)
    ve.input_action_map_destroy(&p.controls)
}

session_run_seed :: proc(p: ^Session) -> u64 { return ve.rng_seed_derive(p.seed, u64(p.run_index)) }

session_new_round :: proc(p: ^Session) {
    game_destroy(p.g)
    p.g^ = {}
    game_init(p.g, session_run_seed(p), p.meta.unlocks)
    p.run_index += 1
    ve.game_flow_start(&p.flow)
}

// The player's command this frame from the action map (keys, pad, rebinding).
player_cmd :: proc(p: ^Session, input: ^ve.InputState) -> (c: Cmd, got: bool) {
    pressed :: proc(p: ^Session, input: ^ve.InputState, name: string) -> bool { return ve.input_action_pressed(&p.controls, input, name) }
    for a, i in DIR_ACTIONS {
        if pressed(p, input, a) { return Cmd{dir = DIR_VECS[i]}, true }
    }
    switch {
    case pressed(p, input, "wait"): return Cmd{wait = true}, true
    case pressed(p, input, "quaff"): return Cmd{quaff = true}, true
    case pressed(p, input, "descend"): return Cmd{descend = true}, true
    }
    return {}, false
}

Frame_Result :: struct {
    acted: bool, // a hero turn passed
    tried: bool, // a command was given (refused when !acted)
    click: bool,
    ended: bool,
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
    ve.game_flow_tick(&p.flow, 1.0 / 60)
    if !ve.game_flow_playing(&p.flow) { return }
    p.g.events = {}
    c, got := player_cmd(p, input)
    if !got { return }
    fr.tried = true
    if c.quaff && p.g.potions == 0 { say(p.g, "no potions") }
    fr.acted = advance(p.g, c)
    if game_over(p.g) {
        session_finish(p)
        fr.ended = true
    }
    return
}

session_finish :: proc(p: ^Session) {
    g := p.g
    p.earned = meta_after_run(&p.meta, g)
    if len(p.data_dir) > 0 { meta_save(p.data_dir, p.meta) }
    outcome := g.won ? ve.Game_Outcome.Win : ve.Game_Outcome.Lose
    ve.game_flow_finish(&p.flow, outcome)
    ve.game_result_open(&p.result, outcome, g.won ? "The Amulet is yours" : "You died")
    if g.won {
        ve.game_result_line(&p.result, fmt.tprintf("Escaped from floor %d of %d", g.depth, FLOORS))
    } else {
        ve.game_result_line(&p.result, fmt.tprintf("Killed by a %s on floor %d · %s", STATS[g.killer].name, g.depth, FLOOR_NAMES[g.depth - 1]))
    }
    ve.game_result_line(&p.result, fmt.tprintf("Turns %d   Kills %d   Gold %d   Potions drunk %d", g.turns, g.kills, g.gold, g.quaffs))
    h := g.actors[0]
    ve.game_result_line(&p.result, fmt.tprintf("Attack %d   Max hp %d", h.atk, h.max_hp))
    ve.game_result_line(&p.result, fmt.tprintf("Runs %d · wins %d · best floor %d", p.meta.runs, p.meta.wins, p.meta.best_depth))
    for u in Meta_Unlock { if u in p.earned { ve.game_result_line(&p.result, fmt.tprintf("Unlocked · %s", UNLOCK_NAMES[u])) } }
}
