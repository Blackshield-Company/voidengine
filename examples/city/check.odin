package city

// The checks. Headless: the good pilot must reach a thousand people, the bad
// pilot must go bankrupt, invariants every step, every run twice for
// identical hashes. The scripted input check drives whole rounds through the
// game's own bindings (ve.input_script_*): Title -> Play -> the good pilot
// builds by moving the cursor, picking tools with the number keys and
// pressing place -> a win -> Play again -> the bad pilot -> a loss -> Title.

import "core:fmt"
import "core:time"
import ve "voidengine:core"

Run :: struct {
    outcome: ve.Game_Outcome,
    why:     string,
    month:   int,
    pop:     int,
    money:   int,
    lots:    int,
    walkers: int,
    hash:    u64,
    step_us: f64,
}

play_run :: proc(seed: u64, good: bool) -> (r: Run) {
    s: Sim
    sim_init(&s, seed)
    defer sim_destroy(&s)
    pl := Pilot{good = good}
    t: time.Duration
    for i := 0; i < LAST_MONTH * MONTH_STEPS + 10 && s.outcome == .None; i += 1 {
        in_ := pilot_input(&pl, &s)
        t0 := time.tick_now()
        sim_step(&s, in_)
        t += time.tick_since(t0)
        if ok, why := sim_check(&s); !ok { r.why = why; return }
    }
    r.outcome, r.month, r.pop, r.money, r.walkers, r.hash = s.outcome, s.month, s.pop, s.money, s.peak_walkers, sim_hash(&s)
    for &c in s.cells { if is_zone(c.tile) && c.level > 0 { r.lots += 1 } }
    if r.why == "" { r.why = s.why }
    r.step_us = s.steps > 0 ? time.duration_microseconds(t) / f64(s.steps) : 0
    return
}

Input_Check :: struct {
    ok:       bool,
    why:      string,
    outcomes: [2]ve.Game_Outcome,
    pops:     [2]int,
    builds:   int,
    restarts: int,
    frames:   int,
    hash:     u64,
}

FRAME :: f32(1.0 / 30)

// One scripted frame: hold `actions` (none: nothing).
script_frame :: proc(p: ^Play, input: ^ve.InputState, actions: ..string) {
    ve.input_script_frame(input)
    for a in actions { if len(a) > 0 { ve.input_script_hold(&p.controls, input, a) } }
    play_frame(p, input, FRAME)
}

// The pilot's next move through the bindings: walk the cursor there one
// press at a time, pick the tool with its number key, press place.
script_move :: proc(p: ^Play, input: ^ve.InputState, pl: ^Pilot, c: ^Input_Check) -> string {
    s := &p.sim
    x, y, t, ok := pilot_plan(pl, s)
    if !ok {
        for _ in 0 ..< 3 { script_frame(p, input); c.frames += 1 }
        return ""
    }
    for k := 0; k < 200 && (s.cursor != {x, y}) && !p.result.open; k += 1 {
        h := s.cursor.x < x ? "right" : (s.cursor.x > x ? "left" : "")
        v := s.cursor.y < y ? "down" : (s.cursor.y > y ? "up" : "")
        script_frame(p, input, h, v)
        script_frame(p, input) // release: the next frame is a new press
        c.frames += 2
    }
    if p.result.open { return "" }
    if s.cursor != {x, y} { return "the cursor did not reach the pilot's tile" }
    script_frame(p, input, fmt.tprintf("tool_%d", int(t) + 1))
    if s.tool != t { return "the number key did not pick the tool" }
    money := s.money
    script_frame(p, input, "place")
    script_frame(p, input)
    c.frames += 3
    if s.money < money { c.builds += 1 }
    return ""
}

input_check :: proc(seed: u64) -> (c: Input_Check) {
    p := new(Play)
    defer { play_destroy(p); free(p) }
    play_init(p, seed, "")
    ve.game_menu_open(&p.menu, .Title)
    input: ve.InputState
    fail :: proc(c: ^Input_Check, why: string) -> Input_Check { c.ok = false; c.why = why; return c^ }
    play_until :: proc(p: ^Play, input: ^ve.InputState, pl: ^Pilot, c: ^Input_Check, fast := false) -> string {
        for i := 0; i < 40000 && !p.result.open; i += 1 {
            if why := script_move(p, input, pl, c); len(why) > 0 { return why }
            if ok, why := sim_check(&p.sim); !ok { return why }
            if fast && i == 30 && !p.fast { // fast forward once the first streets are down
                script_frame(p, input, "fast"); c.frames += 1
                if !p.fast { return "the fast action did not speed up the clock" }
            }
        }
        if !p.result.open { return "the round never ended" }
        return ""
    }
    start :: proc(p: ^Play, input: ^ve.InputState) -> bool {
        script_frame(p, input)
        script_frame(p, input, "menu_confirm")
        for i := 0; i < 5 && !ve.game_flow_playing(&p.flow); i += 1 { script_frame(p, input) }
        return ve.game_flow_playing(&p.flow)
    }
    if !start(p, &input) { return fail(&c, "Play on the title did not start a round") }
    good := Pilot{good = true}
    if why := play_until(p, &input, &good, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[0], c.pops[0] = p.flow.outcome, p.sim.pop
    c.hash = sim_hash(&p.sim)
    // Play again: the bad pilot
    script_frame(p, &input)
    script_frame(p, &input, "menu_confirm")
    script_frame(p, &input)
    if !ve.game_flow_playing(&p.flow) || p.result.open { return fail(&c, "Play again did not start a round") }
    if p.sim.month != 0 || p.sim.money != START_MONEY || p.sim.built != 0 { return fail(&c, "Play again did not reset the town") }
    bad := Pilot{good = false}
    if why := play_until(p, &input, &bad, &c, true); len(why) > 0 { return fail(&c, why) }
    c.outcomes[1], c.pops[1] = p.flow.outcome, p.sim.pop
    c.hash = c.hash * 1099511628211 ~ sim_hash(&p.sim)
    for a in ([?]string{"", "menu_down", "", "menu_confirm", ""}) { script_frame(&p^, &input, a) }
    c.restarts = p.restarts
    switch {
    case c.outcomes[0] != .Win: return fail(&c, fmt.tprintf("the good pilot did not win (%s, month %d, pop %d)", p.sim.why, p.sim.month, p.sim.pop))
    case c.outcomes[1] != .Lose: return fail(&c, "the bad pilot did not lose")
    case c.builds < 50: return fail(&c, "fewer than fifty builds went through the bindings")
    case p.flow.wins != 1 || p.flow.losses != 1: return fail(&c, "round counters")
    case c.restarts != 1: return fail(&c, "no restart")
    case !p.menu.open || ve.game_menu_page(&p.menu) != .Title || p.flow.state != .Title: return fail(&c, "did not end on the title")
    }
    c.ok = true
    return
}
