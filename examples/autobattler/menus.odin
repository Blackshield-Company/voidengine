package autobattler

// Controls, the shared Title / Pause / Settings / Controls menus (engine
// game_menu.odin) and the match: Game_Flow and the Game_Result screen
// (engine game_flow.odin). Session is everything but drawing, so the window
// and the scripted input check (check.odin) run the very same update. The
// Online session is made once; each Play is a new match on it.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
buy_1: NUM1
buy_2: NUM2
buy_3: NUM3
buy_4: NUM4
buy_5: NUM5
shop_next: TAB Q PAD_LEFTSHOULDER
buy: E PAD_Y
cursor_left: LEFT A PAD_DPAD_LEFT
cursor_right: RIGHT D PAD_DPAD_RIGHT
toggle: SPACE PAD_A
sell: X DELETE PAD_BACK
reroll: R PAD_X
ready: F PAD_RIGHTSHOULDER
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

REBINDABLE := [?]string{"buy_1", "buy_2", "buy_3", "buy_4", "buy_5", "shop_next", "buy", "cursor_left", "cursor_right", "toggle", "sell", "reroll", "ready"}
BUY_ACTIONS := [SHOP_SLOTS]string{"buy_1", "buy_2", "buy_3", "buy_4", "buy_5"}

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
    cursor:     int, // roster index (the board, then the bench)
    shop_at:    int, // the pad's shop cursor
}

me :: proc(p: ^Session) -> ^Ab_Client { return p.o.clients[0] }

session_init :: proc(p: ^Session, seed: u64, load_settings: bool, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil) -> bool {
    p.seed = seed
    p.mixer = mixer
    ok, bad := ve.input_action_map_load_text(&p.controls, CONTROLS)
    fmt.assertf(ok, "CONTROLS line %d does not parse", bad)
    p.data_dir = load_settings ? ve.game_data_dir("voidengine", "autobattler") : ""
    ve.game_menu_init(&p.menu, TITLE, p.data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    if load_settings { ve.game_menu_load(&p.menu, mixer, window) }
    p.flow = ve.game_flow_make()
    p.o = new(Online)
    if !online_make(p.o, session_game_seed(p), true, net_cond, {.Good, .Bot}) {
        fmt.eprintln("autobattler: no loopback sockets for the match")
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
    p.cursor, p.shop_at = 0, 0
    ve.game_flow_start(&p.flow)
}

// The player's command this frame (at most one).
player_cmd :: proc(p: ^Session, input: ^ve.InputState) -> (c: Cmd) {
    ctl := &p.controls
    cl := me(p)
    if cl.me < 0 { return }
    pl := &cl.view.players[cl.me]
    n := roster_len(pl)
    if ve.input_action_pressed(ctl, input, "cursor_left") { p.cursor = (p.cursor + n - 1) % n }
    if ve.input_action_pressed(ctl, input, "cursor_right") { p.cursor = (p.cursor + 1) % n }
    if ve.input_action_pressed(ctl, input, "shop_next") { p.shop_at = (p.shop_at + 1) % SHOP_SLOTS }
    p.cursor = clamp(p.cursor, 0, n - 1)
    for a, k in BUY_ACTIONS { if ve.input_action_pressed(ctl, input, a) { return {kind = .Buy, slot = u8(k)} } }
    if ve.input_action_pressed(ctl, input, "buy") { return {kind = .Buy, slot = u8(p.shop_at)} }
    if ve.input_action_pressed(ctl, input, "toggle") { return {kind = .Toggle, slot = u8(p.cursor)} }
    if ve.input_action_pressed(ctl, input, "sell") { return {kind = .Sell, slot = u8(p.cursor)} }
    if ve.input_action_pressed(ctl, input, "reroll") { return {kind = .Reroll} }
    if ve.input_action_pressed(ctl, input, "ready") { return {kind = .Ready} }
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
    c := player_cmd(p, input)
    if c.kind != .None { ab_client_send(me(p), c); fr.acted = true }
    online_step(p.o)
    if client_done(me(p)) {
        session_finish(p)
        fr.ended = true
    }
    return
}

session_finish :: proc(p: ^Session) {
    cl := me(p)
    v := cl.view
    won := client_won(cl)
    outcome := won ? ve.Game_Outcome.Win : ve.Game_Outcome.Lose
    ve.game_flow_finish(&p.flow, outcome)
    pl := &v.players[max(cl.me, 0)]
    head := won ? fmt.tprintf("Last one standing after %d rounds", v.round) : fmt.tprintf("Out in round %d: place %d of %d", v.round, max(pl.place, 2), PLAYERS)
    ve.game_result_open(&p.result, outcome, head)
    ve.game_result_line(&p.result, fmt.tprintf("Battles won %d · lost %d · health left %d", pl.wins, pl.losses, max(pl.hp, 0)))
    ve.game_result_line(&p.result, fmt.tprintf("Battles replayed on this client %d · result mismatches %d", cl.replays, cl.mismatches))
}
