package modkit

// The checks. Headless: the good pilot must hold the keep and the bad pilot
// (walks to the rim, never strikes) must be overrun, both with the example
// mod and without mods, every run twice for identical hashes, invariants
// every step. The mod check: the example mod is found and active, its data
// patch changed the game (the wisps' speed, the waves, the strike reach), its
// script ran (a heal on the fifth kill, a brute on the second wave) and
// nothing was reported. The scripted input check drives whole rounds through
// the game's own bindings: Title -> Play -> held -> Play again -> overrun ->
// Title -> Play -> pause -> Title.

import "core:fmt"
import "core:time"
import ve "voidengine:core"

Run :: struct {
    outcome:  ve.Game_Outcome,
    why:      string,
    time:     f32,
    hp:       f32,
    kills:    int,
    wave:     int,
    waves:    int,
    heal:     f32,
    spawns:   int,
    errors:   int,
    peak:     int, // the most script instructions in one tick
    hash:     u64,
    step_us:  f64,
}

play_run :: proc(seed: u64, good: bool, mods_dir: string) -> (r: Run) {
    s := new(Sim)
    defer free(s)
    sim_init(s, seed, mods_dir)
    defer sim_destroy(s)
    pl := Pilot{good = good}
    t: time.Duration
    for i := 0; i < 60 * int(TIME_LIMIT + 5) && s.outcome == .None; i += 1 {
        in_ := pilot_input(&pl, s)
        t0 := time.tick_now()
        sim_step(s, in_)
        t += time.tick_since(t0)
        if ok, why := sim_check(s); !ok { r.why = why; return }
    }
    r.outcome, r.why, r.time, r.hp, r.kills, r.wave, r.waves = s.outcome, s.why, s.time, s.hp, s.kills, s.wave, len(s.data.waves)
    r.heal, r.spawns = s.mod_heal, s.mod_spawns
    if s.mods_on { r.errors, r.peak = len(s.rt.errors), s.script_peak }
    r.hash = sim_hash(s)
    r.step_us = s.steps > 0 ? time.duration_microseconds(t) / f64(s.steps) : 0
    return
}

Mod_Check :: struct {
    ok:      bool,
    why:     string,
    found:   int,
    active:  int,
    scripts: int,
    load_us: f64,
}

// The example mod against the game as shipped.
mod_check :: proc(seed: u64, mods_dir: string) -> (c: Mod_Check) {
    a, b := new(Sim), new(Sim)
    defer { sim_destroy(a); sim_destroy(b); free(a); free(b) }
    sim_init(a, seed, "")
    sim_init(b, seed, mods_dir)
    c.found, c.active, c.scripts, c.load_us = b.mods.found, b.mods.active, b.mods.scripts, b.mods.load_us
    wa, wb := a.kinds[kind_index(a, "wisp")].def, b.kinds[kind_index(b, "wisp")].def
    switch {
    case b.mods.found == 0: c.why = fmt.tprintf("no mods in %s", mods_dir)
    case ve.mod_find(&b.set, "ember_rules") < 0: c.why = "the example mod ember_rules was not found"
    case b.mods.active != b.mods.found || len(b.set.report) > 0: c.why = fmt.tprintf("a mod was reported: %v", b.set.report[:])
    case !b.mods.patched: c.why = "no mod patched game.json"
    case wb.speed <= wa.speed || len(b.data.waves) <= len(a.data.waves) || b.data.player.strike_radius <= a.data.player.strike_radius:
        c.why = "the data patch did not change the wisps, the waves and the reach"
    case wb.hp != wa.hp || b.kinds[kind_index(b, "brute")].def != a.kinds[kind_index(a, "brute")].def:
        c.why = "the merge patch changed what it does not name"
    case b.mods.scripts != 1: c.why = "the example script did not compile"
    case len(b.rt.messages) == 0: c.why = "the start handler did not say anything"
    case: c.ok = true
    }
    return
}

script_pilot :: proc(p: ^Play, input: ^ve.InputState, in_: Sim_Input) {
    c := &p.controls
    ve.input_script_axis(c, input, "move_x", in_.move.x)
    ve.input_script_axis(c, input, "move_y", in_.move.y)
    if in_.strike { ve.input_script_hold(c, input, "strike") }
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

input_check :: proc(seed: u64, mods_dir: string) -> (c: Input_Check) {
    p := new(Play)
    defer { play_destroy(p); free(p) }
    play_init(p, seed, "", mods_dir)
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
    good := Pilot{good = true}
    if why := play_until(p, &input, &good, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[0] = p.flow.outcome
    c.hash = sim_hash(&p.sim)
    // Play again: a fresh keep, the bad pilot
    script_frame(p, &input, "")
    script_frame(p, &input, "menu_confirm")
    script_frame(p, &input, "")
    if !ve.game_flow_playing(&p.flow) || p.result.open { return fail(&c, "Play again did not start a round") }
    if p.sim.time > 0.1 || p.sim.kills != 0 || p.sim.wave != 0 { return fail(&c, "Play again did not reset the keep") }
    bad := Pilot{good = false}
    if why := play_until(p, &input, &bad, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[1] = p.flow.outcome
    c.hash = c.hash * 1099511628211 ~ sim_hash(&p.sim)
    // Title, Play, then back to the title from the pause menu
    for a in ([?]string{"", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    if !p.menu.open || ve.game_menu_page(&p.menu) != .Title { return fail(&c, "the result screen did not go back to the title") }
    if !start(p, &input) { return fail(&c, "Play on the title did not start the next round") }
    from := p.sim.pos
    for i in 0 ..< 30 { script_frame(p, &input, "right") }
    if p.sim.pos.x - from.x < 1 { return fail(&c, "right did not move the warden") }
    for i in 0 ..< 30 { script_frame(p, &input, "up") }
    if p.sim.pos.y > from.y - 1 { return fail(&c, "up did not move the warden away from the camera") }
    script_frame(p, &input, "strike")
    if p.sim.swing > 0.05 { return fail(&c, "strike did not swing") }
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

input_check_line :: proc(seed: u64, mods_dir: string) -> (ok: bool, line: string) {
    a := input_check(seed, mods_dir)
    b := input_check(seed, mods_dir)
    ok = a.ok && b.ok && a.hash == b.hash
    why := a.why
    if a.ok && !b.ok { why = b.why }
    if a.ok && b.ok && a.hash != b.hash { why = "input check rerun differs" }
    line = fmt.tprintf("input_check=%s,%s restarts=%d frames=%d play_hash=%x rerun_match=%v%s%s",
        ve.game_outcome_name(a.outcomes[0]), ve.game_outcome_name(a.outcomes[1]), a.restarts, a.frames, a.hash, a.hash == b.hash,
        len(why) > 0 ? " why=" : "", why)
    return
}
