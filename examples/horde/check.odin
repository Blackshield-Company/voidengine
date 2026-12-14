package horde

// The checks. Headless: the good pilot must hold until dawn, the bad pilot
// must fall, invariants every step, every run twice for identical hashes.
// The scripted input check drives whole rounds through the game's own
// bindings (ve.input_script_*): Title -> Play -> the good pilot holds until
// dawn (level-up picks through pick_1..3) -> Play again -> the bad pilot
// falls -> Title.

import "core:fmt"
import "core:time"
import ve "voidengine:core"

Run :: struct {
    outcome: ve.Game_Outcome,
    why:     string,
    time:    f32,
    kills:   int,
    peak:    int,
    level:   int,
    hash:    u64,
    step_us: f64,
    warden:  bool,
    low:     f32, // the least health left
}

play_run :: proc(seed: u64, good: bool) -> (r: Run) {
    s: Sim
    sim_init(&s, seed)
    defer sim_destroy(&s)
    pl := Pilot{good = good}
    t: time.Duration
    r.low = s.player.hp
    for i := 0; i < int(DAWN / STEP) * 2 && s.outcome == .None; i += 1 {
        in_ := pilot_input(&pl, &s)
        t0 := time.tick_now()
        sim_step(&s, in_)
        t += time.tick_since(t0)
        if ok, why := sim_check(&s); !ok { r.why = why; return }
        r.low = min(r.low, s.player.hp)
    }
    r.outcome, r.time, r.kills, r.peak, r.level, r.hash, r.warden = s.outcome, s.time, s.kills, s.peak, s.player.level, sim_hash(&s), s.warden_down
    if r.why == "" { r.why = s.why }
    r.step_us = s.steps > 0 ? time.duration_microseconds(t) / f64(s.steps) : 0
    return
}

// Hold the pilot's input through the action map.
script_pilot :: proc(p: ^Play, input: ^ve.InputState, in_: Sim_Input) {
    c := &p.controls
    ve.input_script_axis(c, input, "move_x", in_.move.x)
    ve.input_script_axis(c, input, "move_y", in_.move.y)
    if in_.dash { ve.input_script_hold(c, input, "dash") }
    if in_.nova { ve.input_script_hold(c, input, "nova") }
    if in_.pick > 0 { ve.input_script_hold(c, input, fmt.tprintf("pick_%d", in_.pick)) }
}

// One scripted frame: hold `action` (empty: nothing), or let the pilot play.
// The pilot's presses are released every other frame so each one is a new press.
script_frame :: proc(p: ^Play, input: ^ve.InputState, action: string, pilot: ^Pilot = nil, frame := 0) {
    ve.input_script_frame(input)
    if len(action) > 0 { ve.input_script_hold(&p.controls, input, action) }
    if pilot != nil && ve.game_flow_playing(&p.flow) && !p.menu.open && !p.result.open {
        in_ := pilot_input(pilot, &p.sim)
        if frame % 2 == 1 { in_.dash, in_.nova, in_.pick = false, false, 0 }
        script_pilot(p, input, in_)
    }
    play_frame(p, input, STEP)
}

Input_Check :: struct {
    ok:       bool,
    why:      string,
    outcomes: [2]ve.Game_Outcome,
    levels:   [2]int,
    picks:    int,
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
        for i := 0; i < int(DAWN / STEP) * 4 && !p.result.open; i += 1 {
            offers := p.sim.offers
            choosing := p.sim.choosing
            script_frame(p, input, "", pl, i)
            if choosing && !p.sim.choosing { c.picks += 1 }
            _ = offers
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
    if !start(p, &input) { return fail(&c, "Play on the title did not start a round") }
    good := Pilot{good = true}
    if why := play_until(p, &input, &good, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[0], c.levels[0] = p.flow.outcome, p.sim.player.level
    c.hash = sim_hash(&p.sim)
    // Play again: the bad pilot
    script_frame(p, &input, "")
    script_frame(p, &input, "menu_confirm")
    script_frame(p, &input, "")
    if !ve.game_flow_playing(&p.flow) || p.result.open { return fail(&c, "Play again did not start a round") }
    if p.sim.time > 0.2 || p.sim.kills != 0 { return fail(&c, "Play again did not reset the round") }
    bad := Pilot{good = false}
    if why := play_until(p, &input, &bad, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[1], c.levels[1] = p.flow.outcome, p.sim.player.level
    c.hash = c.hash * 1099511628211 ~ sim_hash(&p.sim)
    for a in ([?]string{"", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    c.restarts = p.restarts
    switch {
    case c.outcomes[0] != .Win: return fail(&c, fmt.tprintf("the good pilot did not hold until dawn (%s at %.0f s)", p.sim.why, p.sim.time))
    case c.outcomes[1] != .Lose: return fail(&c, "the bad pilot did not fall")
    case c.picks < 3: return fail(&c, "fewer than three level-up picks went through the bindings")
    case p.flow.wins != 1 || p.flow.losses != 1: return fail(&c, "round counters")
    case c.restarts != 1: return fail(&c, "no restart")
    case !p.menu.open || ve.game_menu_page(&p.menu) != .Title || p.flow.state != .Title: return fail(&c, "did not end on the title")
    }
    c.ok = true
    return
}
