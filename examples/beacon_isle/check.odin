package beacon_isle

// The checks. Headless: the good pilot digs crystal and raises the beacon
// (must win), the bad pilot digs down into magma (must lose), invariants
// every step, every run twice for identical hashes. The world check: the
// island mid-run is saved (vox_world_save, to a temp folder), loaded into a
// fresh island and must match block for block; walking far away and back
// keeps the edits (they stream out and in). The scripted input check drives
// whole rounds through the game's own bindings: Title -> Play -> lit ->
// Play again -> lost -> Title -> Play -> pause -> Title.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:time"
import ve "voidengine:core"

Run :: struct {
    outcome: ve.Game_Outcome,
    why:     string,
    time:    f32,
    dug:     int,
    placed:  int,
    crystal: int,
    height:  i32,
    hp:      f32,
    primes:  int,
    hash:    u64,
    step_us: f64,
    edits:   int,
}

play_run :: proc(seed: u64, good: bool) -> (r: Run) {
    s := new(Sim)
    defer free(s)
    sim_init(s, seed)
    defer sim_destroy(s)
    pl := Pilot{good = good}
    t: time.Duration
    for i := 0; i < 60 * 60 * 8 && s.outcome == .None; i += 1 {
        in_ := pilot_input(&pl, s)
        t0 := time.tick_now()
        sim_step(s, in_)
        t += time.tick_since(t0)
        if ok, why := sim_check(s); !ok { r.why = why; return }
    }
    r.outcome, r.why, r.time, r.dug, r.placed, r.crystal, r.hp = s.outcome, s.why, s.time, s.dug, s.placed, s.bag[.Crystal], s.hp
    r.height = s.beacon.y
    r.primes, r.hash, r.edits = s.primes, sim_hash(s), s.vw.stats.edits
    r.step_us = s.steps > 0 ? time.duration_microseconds(t) / f64(s.steps) : 0
    return
}

World_Check :: struct {
    ok:     bool,
    why:    string,
    bytes:  int,
    chunks: int,
}

// tmp: a folder the check may write into (removed after).
world_check :: proc(seed: u64, tmp: string) -> (c: World_Check) {
    s := new(Sim)
    defer free(s)
    sim_init(s, seed)
    defer sim_destroy(s)
    pl := Pilot{good = true}
    for i := 0; i < 60 * 40 && s.outcome == .None; i += 1 { sim_step(s, pilot_input(&pl, s)) }
    if s.dug == 0 { c.why = "nothing dug in 40 s"; return }
    blob := ve.vox_world_save(&s.vw, context.temp_allocator)
    path, _ := filepath.join({tmp, "island.vox"}, context.temp_allocator)
    if os.write_entire_file(path, blob) != nil { c.why = "cannot write the save"; return }
    c.bytes = len(blob)
    data, err := os.read_entire_file_from_path(path, context.temp_allocator)
    if err != nil { c.why = "cannot read the save"; return }
    // a fresh island with the save: the same blocks where the hero is
    t := new(Sim)
    defer free(t)
    sim_init(t, seed)
    defer sim_destroy(t)
    if !ve.vox_world_load(&t.vw, data) { c.why = "the save did not load"; return }
    ve.vox_world_prime(&t.vw, s.kcc.pos)
    ve.vox_world_prime(&s.vw, s.kcc.pos)
    centre := ve.vox_voxel_at(&s.vw, s.kcc.pos)
    if area_hash(&t.vw, centre) != area_hash(&s.vw, centre) { c.why = "the loaded island differs"; return }
    for _, ch in t.vw.chunks { if ch.edited { c.chunks += 1 } }
    // walk away (the edited columns stream out) and back: the edits stay
    h := area_hash(&s.vw, centre)
    ve.vox_world_prime(&s.vw, s.kcc.pos + {150, 0, 0})
    if len(s.vw.saved) == 0 { c.why = "no edited chunk streamed out"; return }
    ve.vox_world_prime(&s.vw, s.kcc.pos)
    if area_hash(&s.vw, centre) != h { c.why = "the edits changed after streaming out and in"; return }
    c.ok = true
    return
}

// The blocks of a 40 x 48 x 40 box round centre (all height), whatever chunks
// happen to be loaded further out.
area_hash :: proc(vw: ^ve.Vox_World, centre: [3]i32) -> u64 {
    buf := make([dynamic]u8, 0, 40 * 48 * 40, context.temp_allocator)
    for y in i32(0) ..< vw.desc.height_chunks * ve.VOX_N { for z in centre.z - 20 ..< centre.z + 20 { for x in centre.x - 20 ..< centre.x + 20 {
        b, ok := ve.vox_get(vw, {x, y, z})
        append(&buf, ok ? b : 255)
    } } }
    return ve.ser_hash(buf[:])
}

script_pilot :: proc(p: ^Play, input: ^ve.InputState, in_: Sim_Input) {
    c := &p.controls
    ve.input_script_axis(c, input, "move_x", in_.move.x)
    ve.input_script_axis(c, input, "move_y", in_.move.y)
    ve.input_script_axis(c, input, "look_x", in_.look.x)
    ve.input_script_axis(c, input, "look_y", in_.look.y)
    if in_.sprint { ve.input_script_hold(c, input, "sprint") }
    if in_.jump { ve.input_script_hold(c, input, "jump") }
    if in_.dig { ve.input_script_hold(c, input, "dig") }
    if in_.place { ve.input_script_hold(c, input, "place") }
    if in_.cycle != 0 { ve.input_script_hold(c, input, "slot_next") }
    if in_.select > 0 { ve.input_script_hold(c, input, fmt.tprintf("slot_%d", in_.select)) }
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
        for i := 0; i < 60 * 60 * 8 && !p.result.open; i += 1 {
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
    // Play again: a new island, the bad pilot
    script_frame(p, &input, "")
    script_frame(p, &input, "menu_confirm")
    script_frame(p, &input, "")
    if !ve.game_flow_playing(&p.flow) || p.result.open { return fail(&c, "Play again did not start a round") }
    if p.sim.dug != 0 || p.sim.time > 0.1 { return fail(&c, "Play again did not reset the island") }
    bad := Pilot{good = false}
    if why := play_until(p, &input, &bad, &c); len(why) > 0 { return fail(&c, why) }
    c.outcomes[1] = p.flow.outcome
    c.hash = c.hash * 1099511628211 ~ sim_hash(&p.sim)
    // Title, Play, then back to the title from the pause menu
    for a in ([?]string{"", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    if !p.menu.open || ve.game_menu_page(&p.menu) != .Title { return fail(&c, "the result screen did not go back to the title") }
    if !start(p, &input) { return fail(&c, "Play on the title did not start the next round") }
    for i in 0 ..< 60 { script_frame(p, &input, "move_forward") }
    for a in ([?]string{"pause", "", "menu_down", "", "menu_down", "", "menu_down", "", "menu_confirm", ""}) { script_frame(p, &input, a) }
    if !p.menu.open || ve.game_menu_page(&p.menu) != .Title { return fail(&c, "the pause menu did not go back to the title") }
    c.restarts = p.restarts
    switch {
    case c.outcomes[0] != .Win: return fail(&c, "the good pilot did not light the beacon")
    case c.outcomes[1] != .Lose: return fail(&c, "the bad pilot did not lose")
    case c.restarts < 1: return fail(&c, "no restart")
    }
    c.ok = true
    return
}

// A fresh folder under the OS temp folder for the world check (the caller
// removes it with os.remove_all).
check_tmpdir :: proc(seed: u64) -> string {
    base, _ := os.temp_directory(context.temp_allocator)
    if len(base) == 0 { base = "." }
    dir, _ := filepath.join({base, fmt.tprintf("beacon_isle_check_%d_%d", seed, os.get_pid())}, context.temp_allocator)
    os.remove_all(dir)
    os.make_directory_all(dir)
    return dir
}
