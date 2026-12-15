package castaway

// The checks. Headless: the good pilot makes an axe, a shelter and a fire
// and lasts three nights (must win, across rebases), the bad pilot stands on
// the beach (must lose); invariants every step, every run twice for identical
// hashes. The island check: halfway through, the island is saved and loaded
// into a fresh one: the shelter, the fire and the felled trees are where they
// were (also after walking away until their cells unload and coming back).
// The scripted input check drives whole rounds through the game's own
// bindings: Title -> Play -> rescued -> Play again -> lost -> Title -> the
// continue action -> Play (the saved island, shelter standing) -> Title.

import "core:fmt"
import "core:math/linalg"
import "core:time"
import ve "voidengine:core"

Run :: struct {
    outcome: ve.Game_Outcome,
    why:     string,
    time:    f32,
    nights:  int,
    built:   int,
    gathered: int,
    rebases: int,
    primes:  int,
    hp, hunger: f32,
    hash:    u64,
    step_us: f64,
}

play_run :: proc(seed: u64, good: bool) -> (r: Run) {
    s := new(Sim)
    defer free(s)
    sim_init(s, seed)
    defer sim_destroy(s)
    pl := Pilot{good = good}
    t: time.Duration
    for i := 0; i < 60 * 60 * 20 && s.outcome == .None; i += 1 {
        in_ := pilot_input(&pl, s)
        t0 := time.tick_now()
        sim_step(s, in_)
        t += time.tick_since(t0)
        if ok, why := sim_check(s); !ok { r.why = why; return }
    }
    r.outcome, r.time, r.nights, r.rebases, r.hash = s.outcome, s.time, s.nights, s.ws.stats.rebases, sim_hash(s)
    r.built = card(s.built)
    r.gathered = s.gathered[0] + s.gathered[1] + s.gathered[2] + s.gathered[3]
    r.primes, r.hp, r.hunger = s.primes, s.hp.hp, s.hunger
    if r.why == "" { r.why = s.why }
    r.step_us = s.steps > 0 ? time.duration_microseconds(t) / f64(s.steps) : 0
    return
}

// Save once the shelter and the fire stand, load into a fresh island, compare;
// then walk the loaded one away until the camp's cells unload and back.
Island_Check :: struct {
    ok:        bool,
    why:       string,
    save_bytes: int,
    save_us, load_ms: f64,
}

island_check :: proc(seed: u64) -> (c: Island_Check) {
    a := new(Sim)
    defer free(a)
    sim_init(a, seed)
    defer sim_destroy(a)
    pl := Pilot{good = true}
    for i := 0; i < 60 * 60 * 10 && card(a.built) < 2 && a.outcome == .None; i += 1 { sim_step(a, pilot_input(&pl, a)) }
    if card(a.built) < 2 { c.why = "the camp was never built"; return }
    t0 := time.tick_now()
    blob := island_save(a)
    c.save_us = time.duration_microseconds(time.tick_since(t0))
    defer delete(blob)
    c.save_bytes = len(blob)
    b := new(Sim)
    defer free(b)
    sim_init(b, seed)
    defer sim_destroy(b)
    t1 := time.tick_now()
    if !island_load(b, blob) { c.why = "the save did not load"; return }
    c.load_ms = time.duration_milliseconds(time.tick_since(t1))
    // the same camp, the same bag, the same felled trees
    same :: proc(a, b: ^Sim) -> string {
        if a.built != b.built || linalg.length(a.shelter - b.shelter) > 1e-6 || linalg.length(a.fire - b.fire) > 1e-6 { return "the camp moved" }
        for st in a.inv.stacks { if ve.inventory_count(&b.inv, st.id) != st.count { return "the bag changed" } }
        for k in a.ws.edits {
            if ve.world_stream_cell(&a.ws, k) == nil || ve.world_stream_cell(&b.ws, k) == nil { continue }
            if ve.world_stream_cell_hash(&a.ws, k) != ve.world_stream_cell_hash(&b.ws, k) { return "an edited cell differs" }
        }
        // the shelter is a prop in the loaded world
        hits := make([dynamic]ve.World_Prop_Hit, context.temp_allocator)
        ve.world_stream_props_near(&b.ws, shelter_local(b), 0.5, &hits)
        found := false
        for h in hits { if b.ws.cells[h.key].props[h.index].kind == KIND_SHELTER { found = true } }
        if !found { return "the loaded world has no shelter" }
        return ""
    }
    if why := same(a, b); why != "" { c.why = why; return }
    wa := ve.world_stream_world_pos(&a.ws, a.kcc.pos)
    wb := ve.world_stream_world_pos(&b.ws, b.kcc.pos)
    if linalg.length((wa - wb).xz) > 0.05 { c.why = "the player did not come back where they stood"; return }
    // away (over the sea, past the unload radius) and back
    camp := shelter_local(b)
    away := ve.world_stream_local_pos(&b.ws, b.shelter + {900, 0, 0})
    rebases := b.ws.stats.rebases
    ve.world_stream_prime(&b.ws, away)
    if b.ws.stats.rebases == rebases { c.why = "the trip away did not move the floating origin"; return }
    if ve.world_stream_cell(&b.ws, ve.world_stream_key_at_local(&b.ws, shelter_local(b))) != nil { c.why = "the camp's cell stayed loaded"; return }
    ve.world_stream_prime(&b.ws, shelter_local(b))
    _ = camp
    if why := same(a, b); why != "" { c.why = fmt.tprintf("after unload / reload: %s", why); return }
    c.ok = true
    return
}

script_pilot :: proc(p: ^Play, input: ^ve.InputState, in_: Sim_Input) {
    c := &p.controls
    ve.input_script_axis(c, input, "move_x", in_.move.x)
    ve.input_script_axis(c, input, "move_y", in_.move.y)
    ve.input_script_axis(c, input, "look", in_.look)
    if in_.sprint { ve.input_script_hold(c, input, "sprint") }
    if in_.interact { ve.input_script_hold(c, input, "gather") }
    crafts := [?]string{"craft_axe", "craft_shelter", "craft_fire", "craft_stew"}
    if in_.craft > 0 { ve.input_script_hold(c, input, crafts[in_.craft - 1]) }
    if in_.build { ve.input_script_hold(c, input, "build") }
    if in_.eat { ve.input_script_hold(c, input, "eat") }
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
    nights:   [2]int,
    restarts: int,
    saves:    int,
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
        for i := 0; i < 60 * 60 * 20 && !p.result.open; i += 1 {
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
    if !start(p, &input) { return fail(&c, "Play on the title did not start a round") }
    good := Pilot{good = true}
    if why := play_until(p, &input, &good, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[0], c.nights[0] = p.flow.outcome, p.sim.nights
    c.hash = sim_hash(&p.sim)
    saved_shelter := p.sim.shelter
    // Play again: a new island, the bad pilot
    script_frame(p, &input, "")
    script_frame(p, &input, "menu_confirm")
    script_frame(p, &input, "")
    if !ve.game_flow_playing(&p.flow) || p.result.open { return fail(&c, "Play again did not start a round") }
    if card(p.sim.built) != 0 || p.sim.time > 0.1 || p.loaded { return fail(&c, "Play again did not start a new island") }
    bad := Pilot{good = false}
    if why := play_until(p, &input, &bad, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[1], c.nights[1] = p.flow.outcome, p.sim.nights
    c.hash = c.hash * 1099511628211 ~ sim_hash(&p.sim)
    // Title, the continue action, Play: the saved island with its shelter
    for a in ([?]string{"", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    if !p.menu.open || ve.game_menu_page(&p.menu) != .Title { return fail(&c, "the result screen did not go back to the title") }
    if p.resume { script_frame(p, &input, "continue"); script_frame(p, &input, "") } // off, then on again
    script_frame(p, &input, "continue")
    if !p.resume { return fail(&c, "the continue action did not pick the saved island") }
    if !start(p, &input) || !p.loaded { return fail(&c, "Play did not continue the saved island") }
    if .Shelter not_in p.sim.built || linalg.length(p.sim.shelter - saved_shelter) > 1e-6 { return fail(&c, "the saved shelter is not there") }
    for i in 0 ..< 30 { script_frame(p, &input, "") }
    // back to the title from the pause menu
    for a in ([?]string{"pause", "", "menu_down", "", "menu_down", "", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    c.restarts, c.saves = p.restarts, p.saves
    switch {
    case c.outcomes[0] != .Win: return fail(&c, fmt.tprintf("the good pilot was not rescued (nights %d)", c.nights[0]))
    case c.outcomes[1] != .Lose: return fail(&c, "the bad pilot did not lose")
    case p.flow.wins != 1 || p.flow.losses != 1: return fail(&c, fmt.tprintf("round counters (wins %d, losses %d)", p.flow.wins, p.flow.losses))
    case c.restarts != 1: return fail(&c, "no restart")
    case c.saves < NIGHTS_TO_WIN - 1: return fail(&c, "the island was not saved at each dawn")
    case !p.menu.open || ve.game_menu_page(&p.menu) != .Title || p.flow.state != .Title: return fail(&c, "did not end on the title")
    }
    c.ok = true
    return
}
