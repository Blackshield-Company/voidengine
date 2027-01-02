package flight

// The checks. Headless: each course flown by the good pilot (must win; the
// orbit course must rebase the floating origin), the valley by the bad
// pilot (must crash), invariants every step, every run twice for identical
// hashes. The scripted input check drives whole rounds through the game's
// own bindings (ve.input_script_*): Title -> Play (valley) -> the good pilot
// wins -> Play again -> the bad pilot crashes -> Title -> the course action
// picks the orbit -> Play -> the good pilot wins -> Title.

import "core:fmt"
import "core:time"
import ve "voidengine:core"

Run :: struct {
    outcome: ve.Game_Outcome,
    why:     string,
    time:    f32,
    rings:   int,
    rebases: int,
    hash:    u64,
    step_us: f64,
    top:     f32,
}

fly_run :: proc(seed: u64, course: Course, good: bool) -> (r: Run) {
    s: Sim
    sim_init(&s, seed, course)
    defer sim_destroy(&s)
    pl := Pilot{good = good}
    t: time.Duration
    for i := 0; i < 60 * 400 && s.outcome == .None; i += 1 {
        in_ := pilot_input(&pl, &s)
        t0 := time.tick_now()
        sim_step(&s, in_)
        t += time.tick_since(t0)
        if ok, why := sim_check(&s); !ok { r.why = why; return }
    }
    r.outcome, r.time, r.rings, r.rebases, r.hash, r.top = s.outcome, s.time, s.next, s.origin.rebases, sim_hash(&s), s.top_speed
    if r.why == "" { r.why = s.why }
    r.step_us = s.steps > 0 ? time.duration_microseconds(t) / f64(s.steps) : 0
    return
}

// Hold the pilot's input through the action map.
script_pilot :: proc(p: ^Play, input: ^ve.InputState, in_: Sim_Input) {
    c := &p.controls
    ve.input_script_axis(c, input, "pitch", in_.pitch)
    ve.input_script_axis(c, input, "roll", in_.roll)
    ve.input_script_axis(c, input, "yaw", in_.yaw)
    ve.input_script_axis(c, input, "throttle", in_.throttle)
    ve.input_script_axis(c, input, "strafe", in_.strafe)
    ve.input_script_axis(c, input, "lift", in_.lift)
    if in_.brake { ve.input_script_hold(c, input, "brake") }
    if in_.flaps { ve.input_script_hold(c, input, "flaps") }
    if in_.assist { ve.input_script_hold(c, input, "assist") }
}

// One scripted frame: hold `action` (empty: nothing), or let the pilot fly.
script_frame :: proc(p: ^Play, input: ^ve.InputState, action: string, pilot: ^Pilot = nil) {
    ve.input_script_frame(input)
    if len(action) > 0 { ve.input_script_hold(&p.controls, input, action) }
    if pilot != nil && ve.game_flow_playing(&p.flow) && !p.menu.open && !p.result.open { script_pilot(p, input, pilot_input(pilot, &p.sim)) }
    play_frame(p, input, STEP)
}

Input_Check :: struct {
    ok:       bool,
    why:      string,
    outcomes: [3]ve.Game_Outcome,
    rings:    [3]int,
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
    fly_until :: proc(p: ^Play, input: ^ve.InputState, pl: ^Pilot, c: ^Input_Check) -> string {
        for i := 0; i < 60 * 400 && !p.result.open; i += 1 {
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
        return ve.game_flow_playing(&p.flow)
    }
    // Title: Play (the valley)
    if !start(p, &input) { return fail(&c, "Play on the title did not start a round") }
    if p.sim.course != .Valley { return fail(&c, "the first round is not the valley") }
    good := Pilot{good = true}
    if why := fly_until(p, &input, &good, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[0], c.rings[0] = p.flow.outcome, p.sim.next
    c.hash = sim_hash(&p.sim)
    // Play again: the bad pilot
    script_frame(p, &input, "")
    script_frame(p, &input, "menu_confirm")
    script_frame(p, &input, "")
    if !ve.game_flow_playing(&p.flow) || p.result.open { return fail(&c, "Play again did not start a round") }
    if p.sim.next != 0 || p.sim.time > 0.1 { return fail(&c, "Play again did not reset the course") }
    bad := Pilot{good = false}
    if why := fly_until(p, &input, &bad, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[1], c.rings[1] = p.flow.outcome, p.sim.next
    c.hash = c.hash * 1099511628211 ~ sim_hash(&p.sim)
    // down to Title, the course action, Play: the orbit
    for a in ([?]string{"", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    if !p.menu.open || ve.game_menu_page(&p.menu) != .Title { return fail(&c, "the result screen did not go back to the title") }
    script_frame(p, &input, "course")
    if p.course != .Orbit { return fail(&c, "the course action did not pick the orbit") }
    if !start(p, &input) || p.sim.course != .Orbit { return fail(&c, "Play did not start the orbit course") }
    good2 := Pilot{good = true}
    if why := fly_until(p, &input, &good2, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[2], c.rings[2] = p.flow.outcome, p.sim.next
    c.hash = c.hash * 1099511628211 ~ sim_hash(&p.sim)
    rebases := p.sim.origin.rebases
    for a in ([?]string{"", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    c.restarts = p.restarts
    switch {
    case c.outcomes[0] != .Win: return fail(&c, fmt.tprintf("the good pilot did not win the valley (%s, rings %d)", p.sim.why, c.rings[0]))
    case c.outcomes[1] != .Lose: return fail(&c, "the bad pilot did not lose")
    case c.outcomes[2] != .Win: return fail(&c, fmt.tprintf("the good pilot did not win the orbit (rings %d)", c.rings[2]))
    case rebases == 0: return fail(&c, "the orbit never rebased the floating origin")
    case p.flow.wins != 2 || p.flow.losses != 1: return fail(&c, "round counters")
    case c.restarts != 1: return fail(&c, "no restart")
    case !p.menu.open || ve.game_menu_page(&p.menu) != .Title || p.flow.state != .Title: return fail(&c, "did not end on the title")
    }
    c.ok = true
    return
}
