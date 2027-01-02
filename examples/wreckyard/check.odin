package wreckyard

// The checks. Headless: the good pilot rams the weakest car nose first and
// must be the last car standing, the bad pilot drives into the barrier until
// its car is a wreck, invariants every step (the debris budget among them),
// every run twice for identical hashes. The break check: a wall's base
// knocked out the same way twice for a seed breaks the same pieces, the
// support graph lets go of everything above, and the hashes match. The scripted input check drives whole rounds
// through the game's own bindings: Title -> Play -> won -> Play again ->
// wrecked -> Title -> Play -> pause -> Title.

import "core:fmt"
import "core:time"
import ve "voidengine:core"

Run :: struct {
    outcome:  ve.Game_Outcome,
    why:      string,
    time:     f32,
    hp:       f32,
    dealt:    f32,
    smashed:  int,
    breaks:   int,
    falls:    int,
    peak:     int,
    evicted:  int,
    hits:     int,
    hash:     u64,
    step_us:  f64,
}

play_run :: proc(seed: u64, good: bool) -> (r: Run) {
    s := new(Sim)
    defer free(s)
    sim_init(s, seed)
    defer sim_destroy(s)
    pl := Pilot{good = good, target = -1}
    t: time.Duration
    for i := 0; i < 60 * int(TIME_LIMIT + 5) && s.outcome == .None; i += 1 {
        in_ := pilot_input(&pl, s)
        t0 := time.tick_now()
        sim_step(s, in_)
        t += time.tick_since(t0)
        if ok, why := sim_check(s); !ok { r.why = why; return }
    }
    me := &s.cars[0]
    r.outcome, r.why, r.time, r.hp, r.dealt, r.smashed = s.outcome, s.why, s.time, me.hp, me.dealt, me.smashed
    st := &s.fw.stats
    r.breaks, r.falls, r.peak, r.evicted, r.hits = st.breaks, st.falls, st.peak_live, st.evicted, s.hits
    r.hash = sim_hash(s)
    r.step_us = s.steps > 0 ? time.duration_microseconds(t) / f64(s.steps) : 0
    return
}

Break_Check :: struct {
    ok:     bool,
    why:    string,
    broke:  int,
    fell:   int,
}

// One wall, hit the same way twice: its base pieces are knocked out and the
// support graph lets go of the rest (nothing under it holds to the ground);
// the same pieces break and move the same way both times.
break_check :: proc(seed: u64) -> (c: Break_Check) {
    hit :: proc(seed: u64) -> (hash: u64, broke: int, fell: int, ok: bool) {
        s := new(Sim)
        defer free(s)
        sim_init(s, seed)
        defer sim_destroy(s)
        st := s.fw.structures[0]
        // knock out every base piece of the first wall, pushed out sideways
        side := ve.r3d_quat_rotate(st.rot, [3]f32{0, 0, 1})
        for i in st.first ..< st.first + st.count {
            p := &s.fw.pieces[i]
            if !p.anchored || p.state != .Static { continue }
            ctr := ve.frac_piece_centre(&s.fw, &s.bw, i)
            broke += ve.frac_damage(&s.fw, &s.bw, ctr - side * 0.01, 0.05, 1e6, push = 3)
        }
        for _ in 0 ..< 120 {
            sim_step(s, {})
            if ok2, _ := sim_check(s); !ok2 { return }
        }
        for i in st.first ..< st.first + st.count {
            p := &s.fw.pieces[i]
            if p.anchored || p.state == .Static { continue }
            // let go by the support graph: nothing under it holds to the ground any more
            fell += 1
        }
        return ve.frac_hash(&s.fw, &s.bw), broke, fell, true
    }
    h1, b1, f1, ok1 := hit(seed)
    h2, b2, _, ok2 := hit(seed)
    c.broke, c.fell = b1, f1
    switch {
    case !ok1 || !ok2: c.why = "an invariant broke after the hit"
    case b1 == 0: c.why = "the hit broke nothing"
    case f1 == 0: c.why = "nothing fell"
    case h1 != h2 || b1 != b2: c.why = "the same hit broke the wall another way"
    case: c.ok = true
    }
    return
}

script_pilot :: proc(p: ^Play, input: ^ve.InputState, in_: Sim_Input) {
    c := &p.controls
    ve.input_script_axis(c, input, "throttle", in_.throttle)
    ve.input_script_axis(c, input, "steer", in_.steer)
    if in_.brake { ve.input_script_hold(c, input, "handbrake") }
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
        for i := 0; i < 60 * int(TIME_LIMIT + 5) && !p.result.open; i += 1 {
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
    good := Pilot{good = true, target = -1}
    if why := play_until(p, &input, &good, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[0] = p.flow.outcome
    c.hash = sim_hash(&p.sim)
    // Play again: a fresh yard, the bad pilot
    script_frame(p, &input, "")
    script_frame(p, &input, "menu_confirm")
    script_frame(p, &input, "")
    if !ve.game_flow_playing(&p.flow) || p.result.open { return fail(&c, "Play again did not start a round") }
    if p.sim.time > 0.1 || p.sim.fw.stats.breaks != 0 { return fail(&c, "Play again did not reset the yard") }
    bad := Pilot{good = false, target = -1}
    if why := play_until(p, &input, &bad, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[1] = p.flow.outcome
    c.hash = c.hash * 1099511628211 ~ sim_hash(&p.sim)
    // Title, Play, then back to the title from the pause menu
    for a in ([?]string{"", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    if !p.menu.open || ve.game_menu_page(&p.menu) != .Title { return fail(&c, "the result screen did not go back to the title") }
    if !start(p, &input) { return fail(&c, "Play on the title did not start the next round") }
    from := p.sim.cars[0].v.pos
    for i in 0 ..< 60 { script_frame(p, &input, "accelerate") }
    if d := p.sim.cars[0].v.pos - from; d.x * d.x + d.z * d.z < 1 { return fail(&c, "accelerate did not move the car") }
    for a in ([?]string{"pause", "", "menu_down", "", "menu_down", "", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    if !p.menu.open || ve.game_menu_page(&p.menu) != .Title { return fail(&c, "the pause menu did not go back to the title") }
    c.restarts = p.restarts
    switch {
    case c.outcomes[0] != .Win: return fail(&c, "the good pilot did not win")
    case c.outcomes[1] != .Lose: return fail(&c, "the bad pilot did not lose")
    case c.restarts < 1: return fail(&c, "no restart")
    }
    c.ok = true
    return
}

input_check_line :: proc(seed: u64) -> (ok: bool, line: string) {
    a := input_check(seed)
    b := input_check(seed)
    ok = a.ok && b.ok && a.hash == b.hash
    why := a.why
    if a.ok && !b.ok { why = b.why }
    if a.ok && b.ok && a.hash != b.hash { why = "input check rerun differs" }
    line = fmt.tprintf("input_check=%s,%s restarts=%d frames=%d play_hash=%x rerun_match=%v%s%s",
        ve.game_outcome_name(a.outcomes[0]), ve.game_outcome_name(a.outcomes[1]), a.restarts, a.frames, a.hash, a.hash == b.hash,
        len(why) > 0 ? " why=" : "", why)
    return
}
