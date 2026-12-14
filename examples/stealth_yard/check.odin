package stealth_yard

// The checks behind `--seed N`:
//   PATROL   the yard without a player twice from the seed: hash-identical,
//            every guard walks its route, nobody inside a box.
//   INTRO    the intro played to the end (every line, voice, clip, move and
//            cue fired exactly once, the hand-off once, the camera blended
//            back to the game) and skipped half way (the hand-off once, no
//            line after the skip).
//   COVER    cover from the collision alone: take a low wall, slide, hidden
//            from a guard behind it, seen when peeking over it, vault it.
//   the scripted input check: a headless player goes through the real
//   menus, bindings and rules. Each frame's InputState is built with the
//   engine's input_script_* helpers from action names in CONTROLS:
//   Title (menu_confirm) -> the intro (skip) -> countdown -> the careful
//   pilot sneaks out (a WIN) -> Play again -> the careless pilot runs in the
//   open and is caught (a LOSS) -> result (menu_down, menu_confirm: Title).
// The pilots also stage the --shot frames.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

// The careful pilot has two ways across, chosen by the seed so the check
// exercises both partition gaps and different patrol phases.
ROUTE_SOUTH := [?][2]f32{{7.5, 15}, {12.3, 10.6}, {15.6, 10.4}, {20.5, 12.2}, {25.5, 10.8}, {28.2, 8}, {31, 8}, {33.6, 11.2}, {35.5, 10.8}, {35.5, 17.2}, {39, 15}, {42.8, 15}}
ROUTE_NORTH := [?][2]f32{{7.5, 15}, {12.3, 10.6}, {15.6, 10.4}, {20.5, 12.2}, {22, 13}, {22, 20}, {23.5, 23.5}, {27, 23.5}, {28.2, 22.5}, {31, 22.5}, {33.6, 22.5}, {35.5, 17.2}, {39, 15}, {42.8, 15}}

route_for :: proc(p: ^Play) -> [][2]f32 { return p.seed & 1 == 1 ? ROUTE_SOUTH[:] : ROUTE_NORTH[:] }

Pilot :: struct {
    leg:   int,
    safe:  [3]f32, // the last spot no guard could see
    wait:  int,    // steps spent waiting
    hunt:  int,    // the guard being stalked (-1 none)
    crouched: bool,
}

// Could guard g see a crouched head at p (a margin over its real senses)?
seen_at :: proc(y: ^Yard, g: ^Guard, p: [3]f32, margin: f32) -> bool {
    pc := perceiver_of(g)
    pc.sight_range += margin
    pc.fov_deg += margin * 12
    return ve.perceive_sight(&pc, &y.world, p + {0, CROUCH_EYE, 0}) > 0
}

danger :: proc(y: ^Yard, p: [3]f32, margin: f32) -> bool {
    for &g in y.guards { if !g.down && seen_at(y, &g, p, margin) { return true } }
    return false
}

// Steer the player toward dir (world, ground plane) with the stick, and the
// camera after it with the mouse.
pilot_move :: proc(p: ^Play, input: ^ve.InputState, dir: [3]f32, turn_camera := true) {
    me := &p.yard.player
    fwd, right := ve.r3d_shoulder_rig_ground(&me.rig)
    l := linalg.length(dir)
    if l < 1e-4 { return }
    d := dir / l
    ve.input_script_axis(&p.controls, input, "move_x", linalg.dot(d, right))
    ve.input_script_axis(&p.controls, input, "move_y", linalg.dot(d, fwd))
    if turn_camera {
        want := math.atan2(d.x, -d.z) // the rig's yaw for that direction
        dy := wrap_angle(want - me.rig.yaw)
        ve.input_script_mouse(input, i32(clamp(math.round(dy / 0.0025 * 0.08), -24, 24)), 0)
    }
}

// One frame of the careful pilot: crouched; takes a guard down when it can;
// stalks a guard whose back is turned close by; otherwise walks the route,
// waits where the next step would be seen, and backs off to the last safe
// spot when seen.
pilot_careful :: proc(p: ^Play, input: ^ve.InputState, pl: ^Pilot) {
    y := p.yard
    me := &y.player
    if me.busy > 0 { return }
    if !me.crouch { if y.steps % 2 == 0 { ve.input_script_hold(&p.controls, input, "crouch") }; return }
    if takedown_target(y) >= 0 { ve.input_script_hold(&p.controls, input, "takedown"); return }
    here := me.k.pos
    // stalk: a guard close by with its back turned and not onto us
    pl.hunt = -1
    for &g, i in y.guards {
        if g.down { continue }
        d := flat(here - g.k.pos)
        l := linalg.length(d)
        m, _ := awareness_of_player(&g)
        if l < 5.5 && linalg.dot(fwd_of(g.yaw), d / max(l, 1e-4)) < -0.35 && m.awareness < 0.3 && g.state == "patrol" { pl.hunt = i }
    }
    if pl.hunt >= 0 {
        g := &y.guards[pl.hunt]
        pilot_move(p, input, flat(g.k.pos - here))
        return
    }
    if !danger(y, here, 0.5) { pl.safe = here }
    route := route_for(p)
    if pl.leg >= len(route) { return }
    w := route[pl.leg]
    to := [3]f32{w.x - here.x, 0, w.y - here.z}
    if linalg.length(to) < 0.5 { pl.leg += 1; return }
    if danger(y, here, 0) {
        // seen (or about to be): back to the last safe spot
        pilot_move(p, input, flat(pl.safe - here))
        return
    }
    ahead := here + linalg.normalize(to) * 1.2
    if danger(y, ahead, 1.5) { pl.wait += 1; return } // hold still until the guard has gone by
    pilot_move(p, input, to)
}

// One frame of the careless pilot: running down the route in the open.
pilot_careless :: proc(p: ^Play, input: ^ve.InputState, pl: ^Pilot) {
    y := p.yard
    me := &y.player
    route := route_for(p)
    if pl.leg >= len(route) { return }
    w := route[pl.leg]
    to := [3]f32{w.x - me.k.pos.x, 0, w.y - me.k.pos.z}
    if linalg.length(to) < 0.6 { pl.leg += 1; return }
    ve.input_script_hold(&p.controls, input, "run")
    pilot_move(p, input, to)
}

Check :: struct {
    ok:        bool,
    why:       string,
    outcomes:  [dynamic]ve.Game_Outcome,
    restarts:  int,
    titles:    int,
    frames:    int,
    hash:      u64,
    intro_frames: int, // frames the intro ran before the skip
    intro_skips:  int,
    handoffs:  int,
    takedowns: int,
    win_time:  f32,
    misplaced: int,
}

input_check :: proc(seed: u64) -> (c: Check) {
    p: Play
    play_init(&p, seed, false)
    defer play_destroy(&p)
    ve.game_menu_open(&p.menu, .Title)
    input: ve.InputState
    pl := Pilot{hunt = -1}
    result_frames, title_frames := 0, 0
    MAX_FRAMES :: 60 * 60 * 15
    for f in 0 ..< MAX_FRAMES {
        c.frames = f
        ve.input_script_frame(&input)
        switch {
        case p.intro.on && !p.intro.done:
            c.intro_frames += 1
            if c.intro_frames == 90 { ve.input_script_hold(&p.controls, &input, "skip") } // 1.5 s in: skip
        case p.menu.open:
            if p.flow.rounds == 2 { break }
            title_frames += 1
            if title_frames % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
        case p.result.open:
            result_frames += 1
            if p.flow.rounds == 1 {
                if result_frames == 2 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
            } else {
                if result_frames == 2 { ve.input_script_hold(&p.controls, &input, "menu_down") }
                if result_frames == 4 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
            }
        case p.flow.state == .Play:
            if result_frames > 0 { pl = Pilot{hunt = -1} }
            result_frames = 0
            if p.flow.wins == 0 { pilot_careful(&p, &input, &pl) } else { pilot_careless(&p, &input, &pl) }
        }
        fr := play_frame(&p, &input, DT)
        if p.intro.skipped && c.intro_skips == 0 { c.intro_skips = 1 }
        if !p.result.open && result_frames > 0 && p.flow.state == .Title { c.titles += 1; result_frames = 0 }
        if fr.step {
            step(p.yard, player_input(&p.controls, &input, DT))
            play_rumble(&p, &input, p.yard.events)
            c.misplaced += misplaced(p.yard)
            o := play_after_step(&p)
            if o != .None {
                append(&c.outcomes, o)
                if o == .Win { c.takedowns = p.yard.player.takedowns; c.win_time = p.yard.t }
                c.hash = c.hash * 31 + yard_hash(p.yard)
            }
        }
        if p.flow.state == .Title && p.flow.rounds == 2 { break }
        free_all(context.temp_allocator)
    }
    c.restarts = p.restarts
    c.handoffs = p.intro.handoffs
    switch {
    case len(c.outcomes) != 2: c.why = fmt.tprintf("%d rounds ended in %d frames", len(c.outcomes), c.frames)
    case c.outcomes[0] != .Win: c.why = "the careful pilot was caught"
    case c.outcomes[1] != .Lose: c.why = "the careless pilot was not caught"
    case p.flow.wins != 1 || p.flow.losses != 1: c.why = "flow counters"
    case c.takedowns == 0: c.why = "the careful pilot made no takedown"
    case c.restarts != 1: c.why = "no Play again"
    case p.flow.state != .Title || c.titles != 1: c.why = "result screen did not go back to Title"
    case c.intro_skips != 1 || c.handoffs != 1: c.why = fmt.tprintf("intro skipped %d, handed off %d", c.intro_skips, c.handoffs)
    case c.misplaced > 0: c.why = "someone inside a box or outside"
    case: c.ok = true
    }
    return
}

// The guards alone, twice from the seed.
patrol_check :: proc(seed: u64, seconds: f32) -> (ok: bool, line: string) {
    hashes: [2]u64
    walked: [GUARDS]f32
    inside := 0
    for pass in 0 ..< 2 {
        y := new(Yard)
        yard_make(y, seed, intruder = false)
        for y.t < seconds { step(y); inside += misplaced(y, pass == 0 ? proc(who: string, p: [3]f32, why: string) { fmt.eprintfln("%s %s at %v", who, why, p) } : nil); free_all(context.temp_allocator) }
        hashes[pass] = yard_hash(y)
        for &g, i in y.guards { walked[i] = g.walked }
        yard_destroy(y)
        free(y)
    }
    why := ""
    if hashes[0] != hashes[1] { why = "rerun differs" }
    for w in walked { if w < seconds * GUARD_WALK * 0.35 && why == "" { why = "a guard stood still" } }
    if inside > 0 && why == "" { why = "a guard inside a box" }
    line = fmt.tprintf("PATROL seed=%d time=%.0fs walked=%.0f/%.0f/%.0f/%.0f m inside=%d hash=%x rerun_match=%v %s%s",
        seed, seconds, walked[0], walked[1], walked[2], walked[3], inside, hashes[0], hashes[0] == hashes[1], why == "" ? "OK" : "FAIL ", why)
    return why == "", line
}

// The intro to the end, then skipped half way.
intro_check :: proc() -> (ok: bool, line: string) {
    it: Intro
    defer intro_destroy(&it)
    if err := intro_load(&it); err != "" { return false, fmt.tprintf("INTRO FAIL %s", err) }
    intro_start(&it)
    frames, letterboxed, blended := 0, 0, false
    last_w := f32(0)
    jumps := 0
    for it.on && frames < 60 * 60 {
        intro_update(&it, DT)
        s := ve.r3d_seq_sample(&it.player)
        if s.letterbox > 0.05 { letterboxed += 1 }
        w := ve.r3d_seq_camera_weight(&it.player)
        if abs(w - last_w) > 0.2 && frames > 0 { jumps += 1 }
        if w > 0.05 && w < 0.95 && it.done { blended = true }
        last_w = w
        frames += 1
    }
    full := it.fired
    voices := len(it.voices)
    order_ok := voices == 5 && it.voices[0] == "handler" && it.voices[1] == "agent" && it.voices[4] == "agent"
    lines := len(it.seq.lines)
    handoffs := it.handoffs
    // skipped half way: the hand-off once, nothing after the skip fires
    intro_start(&it)
    for _ in 0 ..< 9 * 60 { intro_update(&it, DT) }
    before := it.fired
    intro_skip(&it)
    skip_ok := it.done && it.handoffs == handoffs + 1 && it.fired[.Line] == before[.Line] && it.fired[.Anim] == before[.Anim] && !it.on
    why := ""
    switch {
    case full[.Line] != lines || lines != 5: why = fmt.tprintf("lines fired %d of %d", full[.Line], lines)
    case !order_ok: why = "voices out of order"
    case full[.Anim] != len(it.seq.anims) || full[.Move] != len(it.seq.moves) || full[.Cue] != len(it.seq.cues): why = "clips, moves or cues"
    case handoffs != 1: why = fmt.tprintf("hand-off fired %d times", handoffs)
    case !blended || jumps > 0: why = "the camera did not blend back"
    case !skip_ok: why = "the skip"
    }
    line = fmt.tprintf("INTRO duration=%.1fs frames=%d lines=%d voices=%d clips=%d moves=%d cues=%d events=%d letterboxed=%d blend_out=%v skip_at=9.0s handoff=%d %s%s",
        it.seq.duration, frames, full[.Line], voices, full[.Anim], full[.Move], full[.Cue], full[.Event], letterboxed, blended, it.handoffs, why == "" ? "OK" : "FAIL ", why)
    return why == "", line
}

// Cover from the collision alone: the west court's low wall (6-9, z 9-9.6)
// between the player and a guard posted south of it.
cover_check :: proc(seed: u64) -> (ok: bool, line: string) {
    y := new(Yard)
    defer { yard_destroy(y); free(y) }
    yard_make(y, seed)
    for &g in y.guards { g.k.pos = {-20, 0, -20}; g.down = true } // no guards about
    me := &y.player
    ve.r3d_kcc_place(&me.k, &y.world, {7.5, 0.2, 10.6})
    me.rig.yaw = 0 // looking -z, at the wall
    watcher := Guard{yaw = math.PI / 2} // posted south, looking north (+z) at the wall
    watcher.k.pos = {7.5, 0, 3}
    pc := perceiver_of(&watcher)
    open_sight := ve.perceive_sight(&pc, &y.world, player_head(me))
    entered, hidden, peek_seen, vaulted, slid := false, false, false, false, f32(0)
    run :: proc(y: ^Yard, in_: Player_Input, n: int) { for _ in 0 ..< n { step(y, in_) } }
    run(y, {move = {0, 0.5}}, 20)
    step(y, {cover = true})
    entered = me.cover.phase == .In && me.cover.spot.low && me.cover.spot.vault
    x0 := me.k.pos.x
    run(y, {move = {1, 0}}, 40) // the camera looks at the wall: its right is the wall's right
    slid = me.k.pos.x - x0
    hidden = ve.perceive_sight(&pc, &y.world, player_head(me)) == 0
    run(y, {aim = true}, 30)
    peek_seen = me.cover.phase == .Peek && ve.perceive_sight(&pc, &y.world, player_head(me)) > 0
    run(y, {}, 20)
    step(y, {vault = true})
    run(y, {}, 40)
    vaulted = me.k.pos.z < 9 && me.cover.phase == .None && me.vaults == 1
    why := ""
    switch {
    case open_sight <= 0: why = "the watcher cannot see the open yard"
    case !entered: why = "no low cover found"
    case abs(slid) < 0.5: why = "no slide along the wall"
    case !hidden: why = "seen behind low cover"
    case !peek_seen: why = "not seen peeking over"
    case !vaulted: why = "no vault"
    }
    line = fmt.tprintf("COVER low=%v height=%.2f thickness=%.2f edges=%.1f/%.1f slid=%.2fm hidden=%v peek_seen=%v vaulted=%v landed_z=%.2f %s%s",
        me.cover.spot.low, me.cover.spot.height, me.cover.spot.thickness, me.cover.spot.left, me.cover.spot.right, slid, hidden, peek_seen, vaulted, me.k.pos.z, why == "" ? "OK" : "FAIL ", why)
    return why == "", line
}

// Stage a moment for a shot: the careful (or careless) pilot plays a round
// from the start for `seconds`, or to its end when to_end is set.
stage :: proc(p: ^Play, careful: bool, seconds: f32, to_end := false) {
    p.intro_seen = true
    round_start(p)
    p.flow.state, p.flow.countdown = .Play, 0
    input: ve.InputState
    pl := Pilot{hunt = -1}
    for i := 0; i < int(60 * 60 * 15); i += 1 {
        if !to_end && f32(i) * DT >= seconds { break }
        ve.input_script_frame(&input)
        if careful { pilot_careful(p, &input, &pl) } else { pilot_careless(p, &input, &pl) }
        step(p.yard, player_input(&p.controls, &input, DT))
        if to_end && play_after_step(p) != .None { break }
        free_all(context.temp_allocator)
    }
}

// Takedowns into ragdolls (engine ragdoll3d.odin): two guards taken down from
// behind, one in the open and one against partition B, twice from the seed.
// Each settles and sleeps, stays on the ground, its joints hold, the rerun
// is identical.
Ragdoll_Result :: struct { settle_s: [2]f32, socket, angle: f32, lowest: f32, hash: u64, asleep: bool }

ragdoll_run :: proc(seed: u64) -> (r: Ragdoll_Result) {
    y := new(Yard)
    defer { yard_destroy(y); free(y) }
    yard_make(y, seed)
    for &g in y.guards { g.k.pos = {-20, 0, -20}; g.down = true } // everyone else out of the way
    spots := [2][3]f32{{20, 12.4, 0}, {28.1, 13, 0}} // x, z, guard yaw: the second falls into partition B
    r.settle_s = {-1, -1}
    r.lowest = 1e9
    for sp, n in spots {
        g := &y.guards[n]
        g.down = false
        ve.r3d_kcc_place(&g.k, &y.world, {sp[0], 0.2, sp[1]})
        g.yaw = sp[2]
        me := &y.player
        ve.r3d_kcc_place(&me.k, &y.world, {sp[0] - 0.9, 0.2, sp[1]}) // behind it
        me.busy = 0
        step(y, {takedown = true})
        if !g.down { return }
        for f in 0 ..< 60 * 8 {
            step(y)
            rd := &y.ragdolls[n]
            s, a := ve.r3d_ragdoll_joint_error(rd)
            r.socket, r.angle = max(r.socket, s), max(r.angle, a)
            for rb in rd.bones { if rb.body >= 0 { b := &y.rag_world.bodies[rb.body]; r.lowest = min(r.lowest, b.pos.y - b.radius) } }
            if r.settle_s[n] < 0 && ve.r3d_ragdoll_settled(rd) { r.settle_s[n] = f32(f + 1) * DT }
            free_all(context.temp_allocator)
        }
    }
    r.asleep = ve.r3d_ragdoll_settled(&y.ragdolls[0]) && ve.r3d_ragdoll_settled(&y.ragdolls[1])
    r.hash = yard_hash(y)
    return
}

ragdoll_check :: proc(seed: u64) -> (ok: bool, line: string) {
    a := ragdoll_run(seed)
    b := ragdoll_run(seed)
    why := ""
    switch {
    case a.settle_s[0] < 0 || a.settle_s[1] < 0 || !a.asleep: why = "a body did not settle"
    case a.socket > 0.08 || a.angle > 0.1: why = "a joint pulled apart"
    case a.lowest < -0.08: why = "a limb sank through the floor"
    case a.hash != b.hash: why = "rerun differs"
    }
    line = fmt.tprintf("RAGDOLL takedowns=2 settle=%.2f/%.2fs max_socket=%.3fm max_limit=%.3frad lowest=%.3fm asleep=%v hash=%x rerun_match=%v %s%s",
        a.settle_s[0], a.settle_s[1], a.socket, a.angle, a.lowest, a.asleep, a.hash, a.hash == b.hash, why == "" ? "OK" : "FAIL ", why)
    return why == "", line
}
