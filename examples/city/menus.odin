package city

// Controls, the shared menus (Game_Menu: Title / Pause / Settings / Controls,
// with the Quality row: the auto quality governor) and the round (Game_Flow +
// Game_Result: build -> win or lose -> Play again / Title / Quit).
// play_frame is one frame of the game without the renderer: the window calls
// it with the real input, the headless input check (check.odin) with
// scripted input, so both go through the same bindings.

import "core:fmt"
import SDL "vendor:sdl2"
import ve "voidengine:core"

CONTROLS :: `
up: W UP PAD_DPAD_UP
down: S DOWN PAD_DPAD_DOWN
left: A LEFT PAD_DPAD_LEFT
right: D RIGHT PAD_DPAD_RIGHT
place: SPACE E PAD_A
tool_next: TAB PAD_RIGHTSHOULDER
tool_1: NUM1
tool_2: NUM2
tool_3: NUM3
tool_4: NUM4
tool_5: NUM5
tool_6: NUM6
fast: F PAD_Y
zoom_in: Z PAD_LEFTSHOULDER
zoom_out: X PAD_BACK
pause: ESCAPE PAD_START
` + ve.UI_MENU_CONTROLS_DEFAULT

// The pause action stays on Esc / pad Start so the menu is always reachable.
REBINDABLE := [?]string{"up", "down", "left", "right", "place", "tool_next", "tool_1", "tool_2", "tool_3", "tool_4", "tool_5", "tool_6", "fast", "zoom_in", "zoom_out"}

REPEAT_DELAY :: f32(0.22)
REPEAT_EVERY :: f32(0.06)

Play :: struct {
    controls: ve.Input_Action_Map,
    menu:     ve.Game_Menu,
    result:   ve.Game_Result,
    flow:     ve.Game_Flow,
    sim:      Sim,
    seed:     u64,
    acc:      f32,
    fast:     bool,
    zoom:     f32, // 0 near .. 1 the whole valley
    held:     [4]f32, // up, down, left, right: held time (key repeat)
    quit:     bool,
    restarts: int,
    events:   bit_set[Sim_Event], // this frame's sim events (sound)
    click:    bool,               // a menu press this frame (UI sound)
    quality_changed: bool,        // the Settings page changed the Quality row
}

TITLE_PREROLL_MONTHS :: 26 // the title shows a town under way

play_init :: proc(p: ^Play, seed: u64, data_dir: string) {
    p.seed = seed
    p.zoom = 0.45
    if ok, line := ve.input_action_map_load_text(&p.controls, CONTROLS); !ok { fmt.eprintln("city: bad CONTROLS line", line) }
    ve.game_menu_init(&p.menu, TITLE, data_dir, &p.controls, CONTROLS, REBINDABLE[:])
    ve.game_menu_enable_quality(&p.menu)
    p.flow = ve.game_flow_make()
    sim_init(&p.sim, seed)
}

play_destroy :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    ve.input_action_map_destroy(&p.controls)
}

// The good pilot to month n (the title's backdrop, shots).
play_to_month :: proc(s: ^Sim, n: int, good := true) {
    pl := Pilot{good = good}
    for s.month < n && s.outcome == .None { sim_step(s, pilot_input(&pl, s)) }
}

play_new_round :: proc(p: ^Play) {
    sim_destroy(&p.sim)
    sim_init(&p.sim, p.seed)
    p.acc = 0
    p.fast = false
    ve.game_flow_start(&p.flow)
}

// Everything the player does this frame, from the action map (keys, pad);
// the cursor moves on a press and repeats while held.
player_input :: proc(p: ^Play, input: ^ve.InputState, dt: f32) -> (in_: Sim_Input) {
    c := &p.controls
    DIRS := [4]string{"up", "down", "left", "right"}
    STEPS := [4][2]int{{0, -1}, {0, 1}, {-1, 0}, {1, 0}}
    for a, k in DIRS {
        if ve.input_action_held(c, input, a) {
            before := p.held[k]
            p.held[k] += dt
            fire := before == 0
            if before >= REPEAT_DELAY {
                fire = int((p.held[k] - REPEAT_DELAY) / REPEAT_EVERY) != int((before - REPEAT_DELAY) / REPEAT_EVERY)
            } else if p.held[k] >= REPEAT_DELAY {
                fire = true
            }
            if fire { in_.move += STEPS[k] }
        } else {
            p.held[k] = 0
        }
    }
    in_.place = ve.input_action_pressed(c, input, "place") || (ve.input_action_held(c, input, "place") && in_.move != {}) // hold to paint
    in_.next = ve.input_action_pressed(c, input, "tool_next")
    for k in 1 ..= 6 { if ve.input_action_pressed(c, input, fmt.tprintf("tool_%d", k)) { in_.tool = k } }
    if ve.input_action_pressed(c, input, "fast") { p.fast = !p.fast }
    if ve.input_action_held(c, input, "zoom_in") { p.zoom = max(p.zoom - dt * 0.8, 0) }
    if ve.input_action_held(c, input, "zoom_out") { p.zoom = min(p.zoom + dt * 0.8, 1) }
    return
}

// One frame: menus first (they swallow the frame), then the result screen,
// then the hand and fixed simulation steps for dt. mixer and window may be nil.
play_frame :: proc(p: ^Play, input: ^ve.InputState, dt: f32, mixer: ^ve.Audio_Mixer = nil, window: ^SDL.Window = nil, view_scale: f32 = 1) {
    p.events = {}
    p.click = false
    on_title := p.menu.open && ve.game_menu_page(&p.menu) == .Title
    res := ve.game_menu_update(&p.menu, input, view_scale, mixer, window)
    p.click |= res.click
    if res.quality { p.quality_changed = true }
    if res.quit { p.quit = true }
    if res.to_title { ve.game_flow_to_title(&p.flow); ve.game_result_close(&p.result) }
    if res.closed && on_title { play_new_round(p) } // Title's Play
    if res.handled { return }
    if p.result.open {
        choice, _, click := ve.game_result_update(&p.result, input, &p.controls, view_scale)
        p.click |= click
        switch choice {
        case .Play_Again:
            p.restarts += 1
            play_new_round(p)
        case .Title:
            ve.game_flow_to_title(&p.flow)
            ve.game_menu_open(&p.menu, .Title)
        case .None:
        case .Quit:
            p.quit = true
        }
        return
    }
    if !ve.game_flow_playing(&p.flow) { return }
    in_ := player_input(p, input, dt)
    // the hand acts at once; the clock runs in fixed steps (three at a time when fast)
    hand := in_
    s := &p.sim
    s.cursor = {clamp(s.cursor.x + hand.move.x, 0, W - 1), clamp(s.cursor.y + hand.move.y, 0, H - 1)}
    if hand.tool >= 1 { s.tool = Tool(hand.tool - 1) }
    if hand.next { s.tool = Tool((int(s.tool) + 1) % len(Tool)) }
    if hand.place { apply_tool(s, s.cursor.x, s.cursor.y, s.tool); p.events += s.events }
    p.acc += dt * (p.fast ? 3 : 1)
    for p.acc >= STEP - 1e-6 {
        p.acc -= STEP
        ve.game_flow_tick(&p.flow, STEP)
        sim_step(s, {})
        p.events += s.events
        if s.outcome != .None { break }
    }
    if s.outcome != .None {
        ve.game_flow_finish(&p.flow, s.outcome)
        result_open(p)
    }
}

result_open :: proc(p: ^Play) {
    s := &p.sim
    if s.outcome == .Win {
        ve.game_result_open(&p.result, .Win, "Riverbend is a town")
    } else {
        ve.game_result_open(&p.result, .Lose, s.money < BANKRUPT ? "The treasury ran dry" : "Still a village")
    }
    ve.game_result_line(&p.result, fmt.tprintf("People %d of %d  ·  year %d, month %d", s.pop, GOAL_POP, s.month / 12 + 1, s.month % 12 + 1))
    ve.game_result_line(&p.result, fmt.tprintf("Treasury %d  ·  last month +%d / -%d", s.money, s.income, s.expense))
    lots := 0
    for &c in s.cells { if is_zone(c.tile) && c.level > 0 { lots += 1 } }
    ve.game_result_line(&p.result, fmt.tprintf("Buildings %d  ·  most out walking %d", lots, s.peak_walkers))
}
