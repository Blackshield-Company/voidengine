package towerdef

// The pilots and the checks. The good pilot plays through the same frames of
// input a player gives (a cursor step, Build, Sell, Next tower, Call wave):
// it ranks the grass by how much road each tower would cover, then follows a
// build order (bolts first, frost and cannons at the bends, spires behind)
// and upgrades its towers once the valley is covered. The bad pilot builds
// one bolt and waits. The scripted input check drives the session through
// the bindings (ve.input_script_*): Title -> Play -> the good pilot plays
// valleys (Play again after a loss) until one is held -> Play again -> the
// bad pilot loses -> Title.

import "core:fmt"
import ve "voidengine:core"

Plan_Step :: struct {
    upgrade: bool,
    kind:    Tower_Kind,
}

// The build order: new towers, then upgrades of the oldest towers below the
// top level, interleaved with more towers.
PLAN := [?]Plan_Step{
    {false, .Bolt}, {false, .Bolt}, {false, .Frost}, {false, .Cannon}, {false, .Bolt},
    {false, .Cannon}, {true, .Bolt}, {false, .Spire}, {true, .Bolt}, {false, .Frost},
    {false, .Cannon}, {true, .Bolt}, {false, .Spire}, {true, .Bolt}, {false, .Bolt},
    {false, .Cannon}, {true, .Bolt}, {false, .Spire}, {true, .Bolt}, {false, .Spire},
}

Pilot :: struct {
    queue: [dynamic]Sim_Input,
    head:  int,
    step:  int, // next PLAN step (then upgrades forever)
    last:  string,
}

pilot_destroy :: proc(ps: ^Pilot) { delete(ps.queue) }

// Road points within range of a tile, the later ones (nearer the keep) worth
// a little more.
coverage :: proc(w: ^World, p: [2]int, range: f32) -> f32 {
    c := [2]f32{f32(p.x) + 0.5, f32(p.y) + 0.5}
    s: f32
    for q, i in w.road {
        d := q - c
        if d.x * d.x + d.y * d.y <= range * range { s += 1 + f32(i) / f32(len(w.road)) * 0.5 }
    }
    return s
}

best_spot :: proc(w: ^World, kind: Tower_Kind) -> (at: [2]int, ok: bool) {
    best: f32 = 0
    r := TOWERS[kind].range
    for y in 0 ..< MAP_H {
        for x in 0 ..< MAP_W {
            p := [2]int{x, y}
            if !buildable(w, p) { continue }
            s := coverage(w, p, r)
            if s > best { best, at, ok = s, p, true }
        }
    }
    return
}

// The tower to upgrade next: the lowest level, oldest first.
upgrade_target :: proc(w: ^World) -> int {
    best := -1
    for t, i in w.towers {
        if t.level >= MAX_LEVEL { continue }
        if best < 0 || t.level < w.towers[best].level { best = i }
    }
    return best
}

@(private = "file")
push :: proc(ps: ^Pilot, in_: Sim_Input) {
    append(&ps.queue, in_)
    append(&ps.queue, Sim_Input{}) // a blank frame between presses
}

// The next frame of the good pilot's input.
good_pilot :: proc(w: ^World, ps: ^Pilot) -> Sim_Input {
    if ps.head < len(ps.queue) {
        in_ := ps.queue[ps.head]
        ps.head += 1
        return in_
    }
    clear(&ps.queue)
    ps.head = 0
    // what next, and does it pay now
    target: [2]int
    kind := Tower_Kind.Bolt
    cost := 0
    if ps.step < len(PLAN) && !PLAN[ps.step].upgrade {
        kind = PLAN[ps.step].kind
        if w.gold < TOWERS[kind].cost { ps.last = "wait"; return {} }
        at, ok := best_spot(w, kind)
        if !ok { ps.step += 1; return {} }
        target, cost = at, TOWERS[kind].cost
        ps.last = "build"
    } else {
        ti := upgrade_target(w)
        if ti < 0 {
            if ps.step < len(PLAN) { ps.step += 1 }
            return {}
        }
        target, cost = w.towers[ti].pos, upgrade_cost(w.towers[ti])
        kind = w.towers[ti].kind
        ps.last = "upgrade"
    }
    if w.gold < cost { ps.last = "wait"; return {} }
    // walk the cursor there, one step at a time
    if w.cursor != target {
        d := target - w.cursor
        mv := d.x != 0 ? [2]int{d.x > 0 ? 1 : -1, 0} : [2]int{0, d.y > 0 ? 1 : -1}
        push(ps, {move = mv})
        return good_pilot(w, ps)
    }
    if tower_at(w, target) < 0 && w.selected != kind {
        push(ps, {tower_next = true})
        return good_pilot(w, ps)
    }
    push(ps, {build = true})
    ps.step += 1
    return good_pilot(w, ps)
}

// One bolt by the gate, then nothing.
bad_pilot :: proc(w: ^World, frame: int) -> Sim_Input {
    if len(w.towers) == 0 && w.gold >= TOWERS[.Bolt].cost {
        g := w.road[1]
        p := [2]int{int(g.x), int(g.y) - 1}
        if p.y < 0 || !buildable(w, p) { p.y += 2 }
        if w.cursor != p {
            if frame % 2 == 1 { return {} }
            d := p - w.cursor
            return {move = d.x != 0 ? {d.x > 0 ? 1 : -1, 0} : {0, d.y > 0 ? 1 : -1}}
        }
        if frame % 2 == 0 { return {build = true} }
    }
    return {}
}

// A whole valley by a pilot, no menus. why = "" when every invariant held.
autoplay :: proc(w: ^World, good: bool, max_frames := 200_000) -> (frames: int, why: string) {
    ps: Pilot
    defer pilot_destroy(&ps)
    for frames = 0; frames < max_frames && !w.over; frames += 1 {
        in_ := good ? good_pilot(w, &ps) : bad_pilot(w, frames)
        sim_apply(w, in_)
        if s := world_check(w); s != "" { return frames, s }
        free_all(context.temp_allocator)
    }
    if !w.over { why = "the valley did not end" }
    return
}

// The good pilot plays until wave n is half out (a busy road); false when the
// valley ended first.
play_to_wave :: proc(w: ^World, ps: ^Pilot, n: int) -> bool {
    for k := 0; k < 200_000 && !w.over; k += 1 {
        if w.wave >= n && (len(w.raiders) >= 12 || len(w.queue) == 0) { return true }
        sim_apply(w, good_pilot(w, ps))
        free_all(context.temp_allocator)
    }
    return !w.over
}

Check_Result :: struct {
    ok:       bool,
    why:      string,
    frames:   int,
    hash:     u64,
    wins, losses, restarts, titles, games: int,
}

script_input :: proc(p: ^Session, input: ^ve.InputState, in_: Sim_Input) {
    switch in_.move {
    case {-1, 0}: ve.input_script_hold(&p.controls, input, "move_left")
    case {1, 0}: ve.input_script_hold(&p.controls, input, "move_right")
    case {0, -1}: ve.input_script_hold(&p.controls, input, "move_up")
    case {0, 1}: ve.input_script_hold(&p.controls, input, "move_down")
    }
    if in_.build { ve.input_script_hold(&p.controls, input, "build") }
    if in_.sell { ve.input_script_hold(&p.controls, input, "sell") }
    if in_.tower_next { ve.input_script_hold(&p.controls, input, "tower_next") }
    if in_.call_wave { ve.input_script_hold(&p.controls, input, "call_wave") }
}

input_check :: proc(seed: u64) -> (c: Check_Result) {
    p := new(Session)
    defer free(p)
    session_init(p, seed, false)
    defer session_destroy(p)
    input: ve.InputState
    ps: Pilot
    defer pilot_destroy(&ps)
    MAX :: 2_000_000
    MAX_GAMES :: 6
    stage := 0 // 0 title, 1 good game, 2 result (lost: again), 3 win result, 4 bad game, 5 result, 6 done
    menu_t := 0
    for c.frames = 0; c.frames < MAX && stage < 6; c.frames += 1 {
        ve.input_script_frame(&input)
        ve.input_script_mouse(&input, 0, 0)
        menu_t += 1
        switch stage {
        case 0: if menu_t > 3 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
        case 1: script_input(p, &input, good_pilot(&p.w, &ps))
        case 4: script_input(p, &input, bad_pilot(&p.w, menu_t))
        case 2, 3: if menu_t > 30 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") } // Play again
        case 5:
            if menu_t == 32 { ve.input_script_hold(&p.controls, &input, "menu_down") }
            if menu_t > 34 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") } // Title
        }
        before := p.flow.state
        fr := session_update(p, &input)
        if fr.acted || p.w.frame % 60 == 0 {
            if s := world_check(&p.w); s != "" { c.why = s; break }
        }
        switch {
        case stage == 0 && p.flow.state == .Play: stage, menu_t = 1, 0
        case stage == 1 && fr.ended:
            c.games += 1
            if p.flow.outcome == .Win { stage = 3 } else if c.games >= MAX_GAMES { c.why = "the good pilot never won"; stage = 6 } else { stage = 2 }
            menu_t = 0
            pilot_destroy(&ps)
            ps = {}
        case (stage == 2 || stage == 3) && before == .Result && p.flow.state == .Play:
            stage = stage == 2 ? 1 : 4
            menu_t = 0
        case stage == 4 && fr.ended:
            if p.flow.outcome != .Lose { c.why = "the bad pilot did not lose"; stage = 6; break }
            stage, menu_t = 5, 0
        case stage == 5 && p.flow.state == .Title && !p.result.open: stage = 6
        }
        if p.quit { c.why = "quit chosen"; break }
        free_all(context.temp_allocator)
    }
    c.wins, c.losses, c.restarts, c.titles = p.flow.wins, p.flow.losses, p.restarts, p.titles
    s: ve.Ser_Writer
    defer ve.ser_writer_destroy(&s)
    ve.ser_write_u64(&s, world_hash(&p.w))
    for v in ([]int{c.frames, c.wins, c.losses, c.restarts, c.games}) { ve.ser_write_i32(&s, i32(v)) }
    c.hash = ve.ser_hash(s.buf[:])
    if c.why == "" {
        switch {
        case stage < 6: c.why = fmt.tprintf("stopped at stage %d", stage)
        case c.wins != 1: c.why = "expected one win"
        case c.losses != c.games: c.why = "expected a loss for every lost good game and the bad game"
        case c.restarts != c.games: c.why = "Play again not taken after each game"
        case c.titles != 1 || !p.menu.open || ve.game_menu_page(&p.menu) != .Title: c.why = "did not return to Title"
        }
    }
    c.ok = c.why == ""
    return
}

// The first game of a session seed the good pilot wins (for the win shot).
first_win :: proc(seed: u64, max_games := 6) -> (game: int, ok: bool) {
    for g in 0 ..< max_games {
        w: World
        world_init(&w, ve.rng_seed_derive(seed, u64(g)))
        autoplay(&w, true)
        won := w.won
        world_destroy(&w)
        if won { return g, true }
    }
    return
}
