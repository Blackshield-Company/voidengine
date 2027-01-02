package starlane

// The checks. Headless: the good pilot trades round the three stations until
// the ship is paid off (must win, dock at least four times and rebase the
// floating origin), the bad pilot rams the station it left (must lose),
// invariants every step, every run twice for identical hashes. The scripted
// input check drives whole rounds through the game's own bindings: Title ->
// Play -> paid off -> Play again -> hull breached -> Title -> Play -> pause ->
// Title.

import "core:fmt"
import "core:time"
import ve "voidengine:core"

Run :: struct {
    outcome:  ve.Game_Outcome,
    why:      string,
    time:     f32,
    credits:  int,
    docks:    int,
    trades:   int,
    rebases:  int,
    km:       f64,
    top:      f32,
    hull:     f32,
    hash:     u64,
    step_us:  f64,
}

play_run :: proc(seed: u64, good: bool) -> (r: Run) {
    s := new(Sim)
    defer free(s)
    sim_init(s, seed)
    defer sim_destroy(s)
    pl := Pilot{good = good}
    t: time.Duration
    for i := 0; i < 60 * 60 * 30 && s.outcome == .None; i += 1 {
        in_ := pilot_input(&pl, s)
        t0 := time.tick_now()
        sim_step(s, in_)
        t += time.tick_since(t0)
        if ok, why := sim_check(s); !ok { r.why = why; return }
    }
    r.outcome, r.why, r.time, r.credits, r.docks, r.trades = s.outcome, s.why, s.time, s.credits, s.docks, s.trades
    r.rebases, r.km, r.top, r.hull, r.hash = s.origin.rebases, s.travelled / 1000, s.top_speed, s.hull, sim_hash(s)
    r.step_us = s.steps > 0 ? time.duration_microseconds(t) / f64(s.steps) : 0
    return
}

script_pilot :: proc(p: ^Play, input: ^ve.InputState, in_: Sim_Input) {
    c := &p.controls
    ve.input_script_axis(c, input, "strafe", in_.move.x)
    ve.input_script_axis(c, input, "lift", in_.move.y)
    ve.input_script_axis(c, input, "thrust", in_.move.z)
    ve.input_script_axis(c, input, "pitch", in_.turn.x)
    ve.input_script_axis(c, input, "yaw", in_.turn.y)
    ve.input_script_axis(c, input, "roll", in_.turn.z)
    if in_.cruise { ve.input_script_hold(c, input, "cruise") }
    if in_.nav { ve.input_script_hold(c, input, "nav") }
    if in_.autodock { ve.input_script_hold(c, input, "autodock") }
    goods := [?]string{"good_1", "good_2", "good_3"}
    if in_.good > 0 { ve.input_script_hold(c, input, goods[in_.good - 1]) }
    if in_.buy { ve.input_script_hold(c, input, "buy") }
    if in_.sell { ve.input_script_hold(c, input, "sell") }
    if in_.refuel { ve.input_script_hold(c, input, "refuel") }
    if in_.undock { ve.input_script_hold(c, input, "undock") }
}

script_frame :: proc(p: ^Play, input: ^ve.InputState, action: string, pilot: ^Pilot = nil) {
    ve.input_script_frame(input)
    if len(action) > 0 { ve.input_script_hold(&p.controls, input, action) }
    if pilot != nil && ve.game_flow_playing(&p.flow) && !p.menu.open && !p.result.open { script_pilot(p, input, pilot_input(pilot, &p.sim)) }
    play_frame(p, input, STEP)
}

Input_Check :: struct {
    ok:       bool,
    why:      string,
    outcomes: [2]ve.Game_Outcome,
    credits:  [2]int,
    restarts: int,
    frames:   int,
    hash:     u64,
}

input_check :: proc(seed: u64) -> (c: Input_Check) {
    p := new(Play)
    defer { play_destroy(p); free(p) }
    play_init(p, seed, "")
    ve.game_menu_open(&p.menu, .Title)
    input: ve.InputState
    fail :: proc(c: ^Input_Check, why: string) -> Input_Check { c.ok = false; c.why = why; return c^ }
    play_until :: proc(p: ^Play, input: ^ve.InputState, pl: ^Pilot, c: ^Input_Check) -> string {
        for i := 0; i < 60 * 60 * 30 && !p.result.open; i += 1 {
            script_frame(p, input, "", pl)
            c.frames += 1
            if ok, why := sim_check(&p.sim); !ok { return why }
        }
        if !p.result.open { return "the round never ended" }
        return ""
    }
    start :: proc(p: ^Play, input: ^ve.InputState) -> bool {
        script_frame(p, input, "")
        script_frame(p, input, "menu_confirm")
        for i := 0; i < 5 && !ve.game_flow_playing(&p.flow); i += 1 { script_frame(p, input, "") }
        script_frame(p, input, "") // the menu takes the frame it closes on
        return ve.game_flow_playing(&p.flow)
    }
    if !start(p, &input) { return fail(&c, "Play on the title did not start a round") }
    good := Pilot{good = true}
    if why := play_until(p, &input, &good, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[0], c.credits[0] = p.flow.outcome, p.sim.credits
    c.hash = sim_hash(&p.sim)
    // Play again: a new round, the bad pilot
    script_frame(p, &input, "")
    script_frame(p, &input, "menu_confirm")
    script_frame(p, &input, "")
    if !ve.game_flow_playing(&p.flow) || p.result.open { return fail(&c, "Play again did not start a round") }
    if p.sim.docked != 0 || p.sim.credits != START_CREDITS { return fail(&c, "Play again did not start docked at Halden Yard") }
    bad := Pilot{good = false}
    if why := play_until(p, &input, &bad, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[1], c.credits[1] = p.flow.outcome, p.sim.credits
    c.hash = c.hash * 1099511628211 ~ sim_hash(&p.sim)
    // Title, Play again from there, then back to the title from the pause menu
    for a in ([?]string{"", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    if !p.menu.open || ve.game_menu_page(&p.menu) != .Title { return fail(&c, "the result screen did not go back to the title") }
    if !start(p, &input) { return fail(&c, "Play on the title did not start the next round") }
    // undock and fly out a little under the player's own keys
    script_frame(p, &input, "undock")
    for i in 0 ..< 120 { script_frame(p, &input, "thrust_forward") }
    if p.sim.docked >= 0 { return fail(&c, "the undock key did not undock") }
    for a in ([?]string{"pause", "", "menu_down", "", "menu_down", "", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    if !p.menu.open || ve.game_menu_page(&p.menu) != .Title { return fail(&c, "the pause menu did not go back to the title") }
    c.restarts = p.restarts
    switch {
    case c.outcomes[0] != .Win: return fail(&c, fmt.tprintf("the good pilot did not pay off the ship (credits %d)", c.credits[0]))
    case c.outcomes[1] != .Lose: return fail(&c, "the bad pilot did not lose")
    case c.restarts < 1: return fail(&c, "no restart")
    }
    c.ok = true
    return
}
