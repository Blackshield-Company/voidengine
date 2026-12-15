package ashfall

// The checks. Headless: the good pilot loots the island and extracts (must
// win with loot, across rebases), the bad pilot walks into the husks (must
// lose), invariants every step, every run twice for identical hashes. The
// stash check: a raid extracted banks its bag, the stash saves and loads
// (save_write / save_read in a temp folder), the next raid takes its medkits,
// and a lost raid loses its bag and those medkits while the rest of the stash
// stays. The scripted input check drives whole raids through the game's own
// bindings: Title -> Play -> extracted -> Play again -> fallen -> Title ->
// Play -> pause -> Title (abandoned: the bag is lost).

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:time"
import ve "voidengine:core"

Run :: struct {
    outcome: ve.Game_Outcome,
    why:     string,
    time:    f32,
    crates:  int,
    items:   int,
    value:   int,
    kills:   int,
    healed:  int,
    rebases: int,
    primes:  int,
    hp:      f32,
    hash:    u64,
    step_us: f64,
}

play_run :: proc(seed: u64, good: bool, medkits := 0) -> (r: Run) {
    s := new(Sim)
    defer free(s)
    sim_init(s, seed, medkits)
    defer sim_destroy(s)
    pl := Pilot{good = good}
    t: time.Duration
    for i := 0; i < 60 * 60 * 10 && s.outcome == .None; i += 1 {
        in_ := pilot_input(&pl, s)
        t0 := time.tick_now()
        sim_step(s, in_)
        t += time.tick_since(t0)
        if ok, why := sim_check(s); !ok { r.why = why; return }
    }
    r.outcome, r.why, r.time, r.crates, r.kills, r.healed = s.outcome, s.why, s.time, s.crates, s.kills, s.healed
    r.items, r.value = bag_count(&s.bag), loot_value(&s.bag)
    r.rebases, r.primes, r.hp, r.hash = s.ws.stats.rebases, s.primes, s.hp.hp, sim_hash(s)
    r.step_us = s.steps > 0 ? time.duration_microseconds(t) / f64(s.steps) : 0
    return
}

Stash_Check :: struct {
    ok:     bool,
    why:    string,
    value:  int, // the stash after the first raid
    bytes:  int,
}

// tmp: a folder the check may write the stash into (it is removed after).
stash_check :: proc(seed: u64, tmp: string) -> (c: Stash_Check) {
    p := new(Play)
    defer { play_destroy(p); free(p) }
    play_init(p, seed, tmp)
    run :: proc(p: ^Play, good: bool) {
        play_new_round(p)
        pl := Pilot{good = good}
        for i := 0; i < 60 * 60 * 10 && p.sim.outcome == .None; i += 1 { sim_step(&p.sim, pilot_input(&pl, &p.sim)) }
        play_bank(p)
    }
    run(p, true)
    if p.sim.outcome != .Win { c.why = "the first raid did not extract"; return }
    c.value = loot_value(&p.stash)
    if c.value == 0 || c.value != p.banked { c.why = "the extraction did not bank the bag"; return }
    // the stash on disk, read back by a fresh game
    q := new(Play)
    defer { play_destroy(q); free(q) }
    play_init(q, seed, tmp)
    if q.raids != 1 || loot_value(&q.stash) != c.value { c.why = "the saved stash did not load"; return }
    c.bytes = len(stash_save(q, context.temp_allocator))
    // a raid takes the medkits; lose it: they and the bag are gone, the rest stays
    ve.inventory_add(&q.stash, "medkit", 3)
    before := loot_value(&q.stash)
    run(q, false)
    if q.sim.outcome != .Lose { c.why = "the second raid did not lose"; return }
    if ve.inventory_count(&q.stash, "medkit") != 3 + ve.inventory_count(&p.stash, "medkit") - KIT_MEDKITS { c.why = "the lost raid did not take its medkits"; return }
    if loot_value(&q.stash) != before - KIT_MEDKITS * LOOT_VALUE[2] { c.why = "the lost raid changed the rest of the stash"; return }
    c.ok = true
    return
}

script_pilot :: proc(p: ^Play, input: ^ve.InputState, in_: Sim_Input) {
    c := &p.controls
    ve.input_script_axis(c, input, "move_x", in_.move.x)
    ve.input_script_axis(c, input, "move_y", in_.move.y)
    ve.input_script_axis(c, input, "look", in_.look)
    if in_.sprint { ve.input_script_hold(c, input, "sprint") }
    if in_.attack { ve.input_script_hold(c, input, "attack") }
    if in_.interact { ve.input_script_hold(c, input, "interact") }
    if in_.heal { ve.input_script_hold(c, input, "heal") }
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
    stash:    int,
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
        for i := 0; i < 60 * 60 * 10 && !p.result.open; i += 1 {
            script_frame(p, input, "", pl)
            c.frames += 1
            if ok, why := sim_check(&p.sim); !ok { return why }
        }
        if !p.result.open { return "the raid never ended" }
        return ""
    }
    start :: proc(p: ^Play, input: ^ve.InputState) -> bool {
        script_frame(p, input, "")
        script_frame(p, input, "menu_confirm")
        for i := 0; i < 5 && !ve.game_flow_playing(&p.flow); i += 1 { script_frame(p, input, "") }
        script_frame(p, input, "") // the menu takes the frame it closes on
        return ve.game_flow_playing(&p.flow)
    }
    if !start(p, &input) { return fail(&c, "Play on the title did not start a raid") }
    good := Pilot{good = true}
    if why := play_until(p, &input, &good, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[0] = p.flow.outcome
    c.hash = sim_hash(&p.sim)
    c.stash = loot_value(&p.stash)
    if c.stash == 0 { return fail(&c, "the extraction did not fill the stash") }
    // Play again: a new raid, the bad pilot; the stash keeps what was banked
    script_frame(p, &input, "")
    script_frame(p, &input, "menu_confirm")
    script_frame(p, &input, "")
    if !ve.game_flow_playing(&p.flow) || p.result.open { return fail(&c, "Play again did not start a raid") }
    if p.sim.crates != 0 || p.sim.time > 0.1 { return fail(&c, "Play again did not reset the island") }
    stash_now := loot_value(&p.stash) + loot_value(&p.sim.bag) // the kit went into the bag
    bad := Pilot{good = false}
    if why := play_until(p, &input, &bad, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[1] = p.flow.outcome
    c.hash = c.hash * 1099511628211 ~ sim_hash(&p.sim)
    if loot_value(&p.stash) != stash_now - loot_value(&p.sim.bag) { return fail(&c, "the lost raid changed the stash beyond its bag") }
    // Title, Play, then abandon the raid from the pause menu
    for a in ([?]string{"", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    if !p.menu.open || ve.game_menu_page(&p.menu) != .Title { return fail(&c, "the result screen did not go back to the title") }
    if !start(p, &input) { return fail(&c, "Play on the title did not start the next raid") }
    for i in 0 ..< 60 { script_frame(p, &input, "move_forward") }
    for a in ([?]string{"pause", "", "menu_down", "", "menu_down", "", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    if !p.menu.open || ve.game_menu_page(&p.menu) != .Title { return fail(&c, "the pause menu did not go back to the title") }
    c.restarts = p.restarts
    switch {
    case c.outcomes[0] != .Win: return fail(&c, "the good pilot did not extract")
    case c.outcomes[1] != .Lose: return fail(&c, "the bad pilot did not lose")
    case c.restarts < 1: return fail(&c, "no restart")
    }
    c.ok = true
    return
}

// A fresh folder under the OS temp folder for the stash check (the caller
// removes it with os.remove_all).
check_tmpdir :: proc(seed: u64) -> string {
    base, _ := os.temp_directory(context.temp_allocator)
    if len(base) == 0 { base = "." }
    dir, _ := filepath.join({base, fmt.tprintf("ashfall_check_%d_%d", seed, os.get_pid())}, context.temp_allocator)
    os.remove_all(dir)
    os.make_directory_all(dir)
    return dir
}
