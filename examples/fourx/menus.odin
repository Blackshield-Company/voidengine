package fourx

// Controls, the shared Title / Pause / Settings / Controls menus (engine
// game_menu.odin) and the game: Game_Flow and the Game_Result screen (engine
// game_flow.odin). Session is everything but drawing, so the window and the
// scripted input check (check.odin) run the very same update. Each Play is a
// new map: game N of the session seed uses rng_seed_derive(seed, N).
// Settings and bindings live in the game's per-user data folder; shots and
// headless runs use the defaults and never create it.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
cursor_left: LEFT A PAD_DPAD_LEFT
cursor_right: RIGHT D PAD_DPAD_RIGHT
cursor_up: UP W PAD_DPAD_UP
cursor_down: DOWN S PAD_DPAD_DOWN
select: SPACE MOUSE_LEFT PAD_A
cancel: X MOUSE_RIGHT
next_unit: TAB PAD_Y
found: F PAD_X
build_warrior: NUM1 KP_1
build_archer: NUM2 KP_2
build_knight: NUM3 KP_3
build_settler: NUM4 KP_4
end_turn: E RETURN PAD_RIGHTSHOULDER
pause: ESCAPE PAD_START
` + MENU_CONTROLS

// The menu keys without Space (it selects) and PAD_A on confirm.
MENU_CONTROLS :: `
menu_up: UP W PAD_DPAD_UP
menu_down: DOWN S PAD_DPAD_DOWN
menu_left: LEFT A PAD_DPAD_LEFT
menu_right: RIGHT D PAD_DPAD_RIGHT
menu_confirm: RETURN KP_ENTER PAD_START
menu_back: ESCAPE BACKSPACE PAD_B
`

REBINDABLE := [?]string{"cursor_left", "cursor_right", "cursor_up", "cursor_down", "select", "cancel", "next_unit", "found",
    "build_warrior", "build_archer", "build_knight", "build_settler", "end_turn"}

BUILD_ACTIONS := [Unit_Kind]string{.Settler = "build_settler", .Warrior = "build_warrior", .Archer = "build_archer", .Knight = "build_knight"}

// One frame of player intent, from the bindings or a pilot.
Sim_Input :: struct {
    point:     [2]f32, // the mouse: the cursor goes to the hex under it
    has_point: bool,
    step:      [2]int, // cursor step in offset coordinates
    select, cancel, next_unit, found, end_turn: bool,
    build:     int, // 0 = none, else Unit_Kind + 1 (the city under the cursor)
}

Session :: struct {
    w:        World,
    seed:     u64,
    game_index: int,
    controls: ve.Input_Action_Map,
    menu:     ve.Game_Menu,
    flow:     ve.Game_Flow,
    result:   ve.Game_Result,
    quit:     bool,
    restarts: int,
    titles:   int,
    mixer:    ^ve.Audio_Mixer,
}

session_init :: proc(p: ^Session, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) {
    p.seed = seed
    p.mixer = mixer
    ok, bad := ve.input_action_map_load_text(&p.controls, CONTROLS)
    fmt.assertf(ok, "CONTROLS line %d does not parse", bad)
    data_dir := load_settings ? ve.game_data_dir("voidengine", "fourx") : ""
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&p.menu, mixer, window) }
    p.flow = ve.game_flow_make()
    world_init(&p.w, session_game_seed(p))
    ve.game_menu_open(&p.menu, .Title)
}

session_destroy :: proc(p: ^Session) {
    world_destroy(&p.w)
    ve.input_action_map_destroy(&p.controls)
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
    pr :: proc(c: ^ve.Input_Action_Map, input: ^ve.InputState, a: string) -> bool { return ve.input_action_pressed(c, input, a) }
    if pr(c, input, "cursor_left") { in_.step.x -= 1 }
    if pr(c, input, "cursor_right") { in_.step.x += 1 }
    if pr(c, input, "cursor_up") { in_.step.y -= 1 }
    if pr(c, input, "cursor_down") { in_.step.y += 1 }
    in_.select = pr(c, input, "select")
    in_.cancel = pr(c, input, "cancel")
    in_.next_unit = pr(c, input, "next_unit")
    in_.found = pr(c, input, "found")
    in_.end_turn = pr(c, input, "end_turn")
    for a, k in BUILD_ACTIONS { if pr(c, input, a) { in_.build = int(k) + 1 } }
    if input.mouse_dx != 0 || input.mouse_dy != 0 || in_.select {
        in_.point = {f32(input.mouse_x), f32(input.mouse_y)}
        in_.has_point = input.mouse_dx != 0 || input.mouse_dy != 0
    }
    return
}

// Apply one frame of player intent to the world. Returns whether anything
// changed (for sound and the checks).
sim_apply :: proc(w: ^World, in_: Sim_Input) -> bool {
    if w.over { return false }
    w.events = {}
    if in_.has_point {
        h := ve.hex_from_pixel(map_layout(), in_.point)
        if hex_in(w, h) { w.cursor = h }
    }
    if in_.step != {} {
        o := ve.hex_to_offset(w.cursor, HEX_KIND) + in_.step
        o.x = clamp(o.x, 0, MAP_W - 1)
        o.y = clamp(o.y, 0, MAP_H - 1)
        w.cursor = ve.hex_from_offset(o, HEX_KIND)
    }
    if in_.cancel { w.selected = -1; w.sel_city = -1 }
    if in_.next_unit {
        start := w.selected
        for k in 1 ..= len(w.units) {
            i := (max(start, -1) + k) % max(len(w.units), 1)
            if i < len(w.units) && w.units[i].alive && w.units[i].faction == PLAYER && w.units[i].moves > 0 {
                w.selected, w.cursor, w.sel_city = i, w.units[i].pos, -1
                break
            }
        }
    }
    acted := false
    if in_.build > 0 {
        ci := city_at(w, w.cursor)
        if ci < 0 && w.sel_city >= 0 { ci = w.sel_city }
        if ci >= 0 && w.cities[ci].faction == PLAYER {
            w.cities[ci].build = Unit_Kind(in_.build - 1)
            w.sel_city = ci
            acted = true
        } else { w.events += {.Deny} }
    }
    if in_.found {
        if w.selected >= 0 && found_with(w, w.selected) { w.selected = -1; acted = true } else { w.events += {.Deny} }
    }
    if in_.select {
        own := unit_at(w, w.cursor)
        if own >= 0 && w.units[own].faction == PLAYER {
            w.selected, w.sel_city = own, -1
            if ci := city_at(w, w.cursor); ci >= 0 { w.sel_city = ci }
        } else if w.selected >= 0 && w.units[w.selected].alive && w.units[w.selected].faction == PLAYER {
            if unit_go(w, w.selected, w.cursor) { acted = true } else { w.events += {.Deny} }
            if !w.units[w.selected].alive { w.selected = -1 }
        } else if ci := city_at(w, w.cursor); ci >= 0 && w.cities[ci].faction == PLAYER {
            w.sel_city, w.selected = ci, -1
        } else {
            w.selected, w.sel_city = -1, -1
        }
    }
    if in_.end_turn {
        // units with a go-to keep walking first, then the rivals, then the round
        for i in 0 ..< len(w.units) {
            u := w.units[i]
            if u.alive && u.faction == PLAYER && u.has_goal && u.moves > 0 { unit_go(w, i, u.goal) }
        }
        if !w.over { end_turn(w) }
        acted = true
    }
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
    ve.game_flow_tick(&p.flow, 1.0 / 60)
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
    won := w.winner == PLAYER
    outcome := won ? ve.Game_Outcome.Win : ve.Game_Outcome.Lose
    ve.game_flow_finish(&p.flow, outcome)
    head := won ? (w.win_kind == "domination" ? "Domination victory" : "Victory on score") : (w.win_kind == "capital fallen" ? "Your capital has fallen" : "Out-scored")
    ve.game_result_open(&p.result, outcome, head)
    ve.game_result_line(&p.result, fmt.tprintf("Turn %d of %d", min(w.turn, TURN_LIMIT), TURN_LIMIT))
    for f in 0 ..< FACTIONS {
        ve.game_result_line(&p.result, fmt.tprintf("%s · score %d · cities %d%s", FACTION_NAMES[f], score(w, f), count_cities(w, f), w.alive[f] ? "" : " · fallen"))
    }
    pop := 0
    for c in w.cities { if c.faction == PLAYER { pop += c.pop } }
    ve.game_result_line(&p.result, fmt.tprintf("Population %d   Gold %d   Victories in battle %d", pop, w.gold[PLAYER], w.kills[PLAYER]))
}
