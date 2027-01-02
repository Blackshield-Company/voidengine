package voidengine

// A round of play for games and starters: Title -> Countdown -> Play -> Result
// -> Play again (or back to Title), the result screen that ends it (win, lose
// or draw, a few stat lines, Play again / Title / Quit), and scripted input
// for headless tests that drive the player through the game's own action map.
//
// Game_Flow is the state and the counters only; the game keeps its own
// simulation and calls game_flow_finish when its rule decides the round. The
// Title page itself is Game_Menu's (game_menu.odin): Play there calls
// game_flow_start. Game_Result draws with the same menu widgets and reads
// the same rebindable menu_* actions as Game_Menu, so one controls page
// covers both.
//
//   flow := ve.game_flow_make(3)            // a three second countdown
//   ve.game_flow_start(&flow)               // Title's Play / Play again
//   if ve.game_flow_tick(&flow, dt) { ... } // true on the frame play begins
//   if flow.state == .Play { sim_step(...) }
//   if won { ve.game_flow_finish(&flow, .Win); ve.game_result_open(&res, .Win, "Victory") }
//
// Scripted input (input_script_*): a headless check builds each frame's
// InputState from action names (the first key, mouse or pad binding of the
// action in the game's map), so the scripted player goes through the same
// bindings, axes and menus as a person at the keyboard or pad.

import "core:fmt"
import "core:math"

Game_Outcome :: enum u8 {
    None,
    Win,
    Lose,
    Draw,
}

Game_Flow_State :: enum u8 {
    Title,
    Countdown, // play is about to start (game_flow_countdown_number)
    Play,
    Result,    // the round ended: outcome holds how
}

Game_Flow :: struct {
    state:     Game_Flow_State,
    outcome:   Game_Outcome, // of the last finished round (None before the first)
    countdown: f32,          // seconds left of the countdown
    count_len: f32,          // countdown length; 0 starts play at once
    play_time: f32,          // seconds of play in this round (game_flow_tick)
    rounds, wins, losses, draws: int,
}

game_flow_make :: proc "contextless" (countdown_s: f32 = 0) -> Game_Flow {
    return {state = .Title, count_len = max(countdown_s, 0)}
}

// Begin a round (from Title or the result screen): the countdown, or Play when
// the flow has none. The game resets its own simulation alongside.
game_flow_start :: proc "contextless" (f: ^Game_Flow) {
    f.outcome = .None
    f.play_time = 0
    f.countdown = f.count_len
    f.state = f.count_len > 0 ? .Countdown : .Play
}

// Advance by dt. Returns true on the call that turns Countdown into Play.
// Counts play_time while playing.
game_flow_tick :: proc "contextless" (f: ^Game_Flow, dt: f32) -> (began: bool) {
    #partial switch f.state {
    case .Countdown:
        f.countdown -= dt
        if f.countdown <= 0 {
            f.countdown = 0
            f.state = .Play
            return true
        }
    case .Play:
        f.play_time += dt
    }
    return false
}

// The number to show during the countdown (3, 2, 1), 0 once play has begun.
game_flow_countdown_number :: proc "contextless" (f: ^Game_Flow) -> int {
    if f.state != .Countdown { return 0 }
    return max(int(math.ceil(f.countdown)), 1)
}

// End the round. Ignored unless playing (a round is decided once).
game_flow_finish :: proc "contextless" (f: ^Game_Flow, outcome: Game_Outcome) -> bool {
    if f.state != .Play || outcome == .None { return false }
    f.state = .Result
    f.outcome = outcome
    f.rounds += 1
    switch outcome {
    case .Win: f.wins += 1
    case .Lose: f.losses += 1
    case .Draw: f.draws += 1
    case .None:
    }
    return true
}

game_flow_to_title :: proc "contextless" (f: ^Game_Flow) {
    f.state = .Title
    f.countdown = 0
}

// True while the simulation should advance (play, not countdown, title or result).
game_flow_playing :: proc "contextless" (f: ^Game_Flow) -> bool { return f.state == .Play }

// Parse --result win|lose|draw (starters' result shots).
game_outcome_from_string :: proc(name: string) -> (o: Game_Outcome, ok: bool) {
    switch name {
    case "win": return .Win, true
    case "lose": return .Lose, true
    case "draw": return .Draw, true
    }
    return .None, false
}

game_outcome_name :: proc "contextless" (o: Game_Outcome) -> string {
    switch o {
    case .Win: return "win"
    case .Lose: return "lose"
    case .Draw: return "draw"
    case .None: return "none"
    }
    return "none"
}

// ---------------------------------------------------------------------------
// Result screen
// ---------------------------------------------------------------------------

GAME_RESULT_MAX_LINES :: 8
GAME_RESULT_TEXT :: 96 // bytes per line (longer text is cut)

Game_Result_Choice :: enum u8 {
    None,
    Play_Again,
    Title,
    Quit,
}

Game_Result :: struct {
    ui:           Ui_Menu,
    open:         bool,
    outcome:      Game_Outcome,
    headline:     [GAME_RESULT_TEXT]u8,
    headline_len: int,
    lines:        [GAME_RESULT_MAX_LINES][GAME_RESULT_TEXT]u8,
    line_len:     [GAME_RESULT_MAX_LINES]int,
    nlines:       int,
    items:        [3]Ui_Menu_Item,
    nav_actions:  Ui_Menu_Actions,
    wait_release: bool, // one physical press per render frame, as Game_Menu
    win_ink, lose_ink, draw_ink: Ui_Color,
    lang:         Game_Lang, // language of the Play again / Title / Quit rows (game_text.odin)
}

@(private = "file")
game_result_copy :: proc "contextless" (dst: ^[GAME_RESULT_TEXT]u8, s: string) -> int {
    n := min(len(s), GAME_RESULT_TEXT)
    for i in 0 ..< n { dst[i] = s[i] }
    return n
}

// Open the result screen for outcome with a headline ("Victory", "Out of
// time"); stat lines are added with game_result_line. Strings are copied.
// The cursor starts on Play again.
game_result_open :: proc(r: ^Game_Result, outcome: Game_Outcome, headline: string) {
    r.outcome = outcome
    r.headline_len = game_result_copy(&r.headline, headline)
    r.nlines = 0
    r.open = true
    r.wait_release = true // the press that ended the round must not also choose
    if r.nav_actions == {} { r.nav_actions = UI_MENU_ACTIONS_DEFAULT }
    if r.win_ink == {} {
        r.win_ink = {130, 235, 150, 255}
        r.lose_ink = {255, 120, 110, 255}
        r.draw_ink = {240, 210, 120, 255}
    }
    ui_menu_open(&r.ui, 0)
}

// A stat line under the headline ("Frags 10 - 7", "Best lap 1:02.4"). At most
// GAME_RESULT_MAX_LINES; false when full.
game_result_line :: proc(r: ^Game_Result, text: string) -> bool {
    if r.nlines >= GAME_RESULT_MAX_LINES { return false }
    r.line_len[r.nlines] = game_result_copy(&r.lines[r.nlines], text)
    r.nlines += 1
    return true
}

game_result_close :: proc "contextless" (r: ^Game_Result) {
    r.open = false
    r.wait_release = false
}

game_result_headline :: proc(r: ^Game_Result) -> string { return string(r.headline[:r.headline_len]) }

game_result_line_text :: proc(r: ^Game_Result, i: int) -> string {
    if i < 0 || i >= r.nlines { return "" }
    return string(r.lines[i][:r.line_len[i]])
}

game_result_items :: proc(r: ^Game_Result) -> []Ui_Menu_Item {
    r.items = {ui_menu_action(game_text(r.lang, .Play_Again)), ui_menu_action(game_text(r.lang, .Title)), ui_menu_action(game_text(r.lang, .Quit))}
    return r.items[:]
}

// Advance one frame with the game's action map (menu_* actions; nil reads
// the default menu keys). handled is true while the screen is open: skip the
// simulation. Back (Esc / pad B) means Title; Quit only from its row.
game_result_update :: proc(r: ^Game_Result, input: ^InputState, controls: ^Input_Action_Map, view_scale: f32 = 1) -> (choice: Game_Result_Choice, handled: bool, click: bool) {
    if !r.open { return }
    handled = true
    nav := ui_menu_nav_actions(input, controls, r.nav_actions, view_scale)
    pressed := nav.up || nav.down || nav.left || nav.right || nav.confirm || nav.back || nav.click
    if r.wait_release {
        if !pressed { r.wait_release = false }
        return
    }
    ev := ui_menu_step(&r.ui, game_result_items(r), nav)
    #partial switch ev.kind {
    case .Activate:
        switch ev.item {
        case 0: choice = .Play_Again
        case 1: choice = .Title
        case 2: choice = .Quit
        }
    case .Back:
        choice = .Title
    }
    if choice == .Play_Again || choice == .Title { game_result_close(r) }
    if nav.up || nav.down || ev.kind != .None { click = true }
    if pressed { r.wait_release = true }
    return
}

// Draw between ui_hud_begin and ui_end: the headline in the outcome's colour,
// the stat lines, then the Play again / Title / Quit panel. scale as in
// game_menu_draw.
game_result_draw :: proc(r: ^Game_Result, ui: ^Ui, screen: [2]f32, scale: f32 = 0, style := UI_MENU_STYLE_DEFAULT) {
    if !r.open { return }
    old_font := ui.hud_font // another language: the TrueType chain (as game_menu_draw)
    if r.lang != .English && ui.hud_font == .Sans { ui.hud_font = .Text }
    defer ui.hud_font = old_font
    st := style
    if scale > 0 { st.scale = scale }
    s := st.scale > 0 ? st.scale : 1
    ui_rect(ui, {0, 0, screen.x, screen.y}, {0, 0, 0, max(st.shade[3], 150)})
    ink := r.draw_ink
    switch r.outcome {
    case .Win: ink = r.win_ink
    case .Lose: ink = r.lose_ink
    case .Draw, .None:
    }
    head := game_result_headline(r)
    hs := ui_text_size(ui, head, s * 2)
    y := math.round(screen.y * 0.12)
    ui_text_scaled(ui, math.round((screen.x - hs.x) / 2), y, head, ink, s * 2, st.shadow)
    y += hs.y + math.round(14 * s)
    for i in 0 ..< r.nlines {
        line := game_result_line_text(r, i)
        ls := ui_text_size(ui, line, s * 0.9)
        ui_text_scaled(ui, math.round((screen.x - ls.x) / 2), y, line, st.ink, s * 0.9, st.shadow)
        y += ls.y + math.round(6 * s)
    }
    st.shade = {}
    st.anchor = .Bottom
    st.offset = {0, -math.round(screen.y * 0.08)}
    ui_menu_draw(ui, &r.ui, "", game_result_items(r), screen, st)
}

// ---------------------------------------------------------------------------
// Scripted input
// ---------------------------------------------------------------------------

// Start a scripted frame: the last frame becomes "previous" (edges work as in
// play) and nothing is held until the script says so.
input_script_frame :: proc(input: ^InputState) {
    input_update_prev_state(input)
    input.keys = {}
    input.mouse_buttons = {}
    input.pad_buttons = {}
    input.pad_axes = {}
    input.pad_lx, input.pad_ly = 0, 0
    for &p in input.pads { p.buttons = {}; p.axes = {} } // virtual pads stay connected
}

// Hold an action this frame through its first binding (a key, else a mouse
// button, else a pad button, else a pad direction). Holding it on two
// frames in a row is one press; release a frame between for two. False when
// the map has no such action or it has no binding.
input_script_hold :: proc(m: ^Input_Action_Map, input: ^InputState, name: string) -> bool {
    a := input_action_find(m, name)
    if a == nil { return false }
    switch {
    case a.nkeys > 0:
        k := int(a.keys[0])
        if k < 0 || k >= len(input.keys) { return false }
        input.keys[k] = true
    case a.nmice > 0:
        #partial switch a.mice[0] {
        case .WHEEL_UP: input.wheel = 1
        case .WHEEL_DOWN: input.wheel = -1
        case:
            b := int(a.mice[0])
            if b >= len(input.mouse_buttons) { return false }
            input.mouse_buttons[b] = true
        }
    case a.npads > 0:
        b := int(a.pads[0])
        if b < 0 || b >= len(input.pad_buttons) { return false }
        input.pad_buttons[b] = true
    case a.ndirs > 0:
        d := a.dirs[0]
        i := int(d.axis)
        if i < 0 || i >= len(input.pad_axes) { return false }
        input.pad_axes[i] = d.neg ? -1 : 1
    case:
        return false
    }
    return true
}

// Set an axis to value (-1..1) this frame through its first pad-axis source,
// or, without one, by holding the action on the matching side (+name for a
// positive value). Mouse sources are left to input_script_mouse. False when
// the axis has no pad or action source.
input_script_axis :: proc(m: ^Input_Action_Map, input: ^InputState, name: string, value: f32) -> bool {
    x := input_axis_find(m, name)
    if x == nil { return false }
    for i in 0 ..< x.n {
        s := x.srcs[i]
        if s.kind != .Pad { continue }
        ai := int(s.pad)
        if ai < 0 || ai >= len(input.pad_axes) || s.scale == 0 { continue }
        // invert the deadzone rescale so input_axis_value reads value back
        want := clamp(value / s.scale, -1, 1)
        raw := want == 0 ? 0 : math.sign(want) * (abs(want) * (1 - INPUT_AXIS_DEADZONE) + INPUT_AXIS_DEADZONE)
        input.pad_axes[ai] = raw
        if s.pad == .LEFTX { input.pad_lx = raw }
        if s.pad == .LEFTY { input.pad_ly = raw }
        return true
    }
    if abs(value) < 0.5 { return x.n > 0 }
    for i in 0 ..< x.n {
        s := x.srcs[i]
        if s.kind == .Action && (s.scale > 0) == (value > 0) { return input_script_hold(m, input, s.action) }
    }
    return false
}

// Mouse movement (pixels) and position this frame.
input_script_mouse :: proc(input: ^InputState, dx, dy: i32, x: i32 = -1, y: i32 = -1) {
    input.mouse_dx, input.mouse_dy = dx, dy
    if x >= 0 { input.mouse_x = x }
    if y >= 0 { input.mouse_y = y }
}

// A one-line summary for check output: "rounds=3 wins=1 losses=1 draws=1".
game_flow_summary :: proc(f: ^Game_Flow) -> string {
    return fmt.tprintf("rounds=%d wins=%d losses=%d draws=%d", f.rounds, f.wins, f.losses, f.draws)
}
