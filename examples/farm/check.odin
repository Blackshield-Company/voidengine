package farm

// The pilots and the checks. The good pilot plays through the same frames of
// input a player gives (a held direction, Use, the seed key): it harvests
// what is ripe, waters what is dry (filling the can at the well), ships,
// buys the most profitable seed that still ripens this season, tills and
// plants, and goes to bed by 21:30. The bad pilot sleeps every day away.
// The scripted input check drives the session through the bindings
// (ve.input_script_*): Title -> Play -> the good pilot plays farms (Play
// again after a loss) until one is won -> Play again -> the bad pilot loses
// -> Title.

import "core:fmt"
import ve "voidengine:core"

N :: MAP_W * MAP_H
DIRS := [4][2]int{{0, -1}, {1, 0}, {0, 1}, {-1, 0}}

// Steps from the start set over walkable tiles (-1: unreachable).
bfs :: proc(w: ^World, starts: [][2]int) -> (dist: [N]i16) {
    for &d in dist { d = -1 }
    queue: [N]i32
    head, tail := 0, 0
    for s in starts {
        if in_map(s) && walkable(tile(w, s)) && dist[idx(s)] < 0 { dist[idx(s)] = 0; queue[tail] = i32(idx(s)); tail += 1 }
    }
    for head < tail {
        i := int(queue[head]); head += 1
        p := [2]int{i % MAP_W, i / MAP_W}
        for d in DIRS {
            q := p + d
            if !in_map(q) || !walkable(tile(w, q)) || dist[idx(q)] >= 0 { continue }
            dist[idx(q)] = dist[i] + 1
            queue[tail] = i32(idx(q)); tail += 1
        }
    }
    return
}

Task_Kind :: enum u8 { None, Ground, Face }

Task :: struct {
    kind:   Task_Kind,
    target: [2]int,
    crop:   Crop, // select this seed first (.None: any)
    what:   string,
}

Pilot :: struct {
    queue: [dynamic]Sim_Input,
    head:  int,
    last:  string, // the last task, for debugging
}

pilot_destroy :: proc(ps: ^Pilot) { delete(ps.queue) }

// The most profitable seed per day that is sold now and ripens in time.
best_crop :: proc(w: ^World) -> Crop {
    s := season_of(w)
    best, score := Crop.None, f32(0)
    for c in Crop {
        if !in_season(c, s) { continue }
        ci := CROPS[c]
        if w.day + ci.days > min(season_last_day(w.day), FARM_DAYS - 1) { continue }
        v := f32(ci.sell - ci.price) / f32(ci.days)
        if v > score { best, score = c, v }
    }
    return best
}

// What to do next.
pilot_plan :: proc(w: ^World) -> Task {
    house := Task{.Face, DOOR + {0, -1}, .None, "sleep"}
    h := w.env.clock.hour
    if w.env.clock.day > w.day || h >= 21.5 || w.energy < 1 { return house }
    from := bfs(w, {w.pos})
    nearest :: proc(w: ^World, from: ^[N]i16, want: proc(p: Plot) -> bool) -> (at: [2]int, ok: bool) {
        bd := i16(32000)
        for p, i in w.plots {
            if w.tiles[i] != .Field || !want(p) || from[i] < 0 || from[i] >= bd { continue }
            bd, at, ok = from[i], {i % MAP_W, i / MAP_W}, true
        }
        return
    }
    if at, ok := nearest(w, &from, proc(p: Plot) -> bool { return crop_ripe(p) }); ok { return {.Ground, at, .None, "harvest"} }
    if at, ok := nearest(w, &from, proc(p: Plot) -> bool { return p.dead }); ok { return {.Ground, at, .None, "clear"} }
    if at, ok := nearest(w, &from, proc(p: Plot) -> bool { return p.crop != .None && !p.dead && !p.watered && !crop_ripe(p) }); ok {
        if w.can <= 0 { return {.Face, WELL_POS, .None, "refill"} }
        return {.Ground, at, .None, "water"}
    }
    carried := 0
    for c in Crop { carried += w.carried[c] }
    if carried > 0 { return {.Face, BIN_POS, .None, "ship"} }
    c := best_crop(w)
    if c != .None && h < 19 {
        if w.seeds[c] > 0 {
            if w.can <= 0 && w.rain_h < 0.5 { return {.Face, WELL_POS, .None, "refill"} }
            if at, ok := nearest(w, &from, proc(p: Plot) -> bool { return p.tilled && p.crop == .None }); ok && w.energy >= 2 {
                return {.Ground, at, c, "plant"}
            }
            // till the free field cell nearest the house
            if w.energy >= 4 {
                if at, ok := nearest(w, &from, proc(p: Plot) -> bool { return !p.tilled }); ok { return {.Ground, at, .None, "till"} }
            }
        } else {
            growing := 0
            for p in w.plots { if p.crop != .None && !p.dead { growing += 1 } }
            if w.gold >= CROPS[c].price && w.energy >= 4 * (w.seeds[c] + 1) + growing / 4 && growing < 110 {
                return {.Face, SHOP_POS, c, "buy"}
            }
        }
    }
    return house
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
    t := pilot_plan(w)
    ps.last = t.what
    if t.kind == .None { return {} }
    // where to stand
    goals: [4][2]int
    ng := 0
    if t.kind == .Ground {
        goals[0] = t.target
        ng = 1
    } else {
        for d in DIRS {
            q := t.target + d
            if in_map(q) && walkable(tile(w, q)) { goals[ng] = q; ng += 1 }
        }
    }
    to := bfs(w, goals[:ng])
    here := to[idx(w.pos)]
    if here < 0 { return {} } // cannot happen on a connected farm (world_check)
    if here > 0 {
        for d in DIRS {
            q := w.pos + d
            if in_map(q) && walkable(tile(w, q)) && to[idx(q)] == here - 1 { return {move = d} }
        }
    }
    if t.crop != .None && w.selected != t.crop {
        push(ps, {seed_next = true})
        return good_pilot(w, ps)
    }
    if t.kind == .Face {
        d := t.target - w.pos
        if w.face != d { return {move = d} }
    }
    push(ps, {use = true})
    return good_pilot(w, ps)
}

// Sleeps every day away: face the house, Use.
bad_pilot :: proc(w: ^World, frame: int) -> Sim_Input {
    switch frame % 4 {
    case 0: return {move = {0, -1}}
    case 2: return {use = true}
    }
    return {}
}

// A whole farm by a pilot, no menus. why = "" when every invariant held.
autoplay :: proc(w: ^World, good: bool, max_frames := 600_000) -> (frames: int, why: string) {
    ps: Pilot
    defer pilot_destroy(&ps)
    for frames = 0; frames < max_frames && !w.over; frames += 1 {
        in_ := good ? good_pilot(w, &ps) : bad_pilot(w, frames)
        sim_apply(w, in_)
        if s := world_check(w); s != "" { return frames, s }
        free_all(context.temp_allocator)
    }
    if !w.over { why = "the farm did not end" }
    return
}

// Play to a day and hour (the good pilot); false when the farm ended first.
play_to :: proc(w: ^World, ps: ^Pilot, day: int, hour: f32) -> bool {
    for k := 0; k < 600_000 && !w.over; k += 1 {
        if w.day > day || (w.day == day && w.env.clock.hour >= hour) { return true }
        in_ := good_pilot(w, ps)
        if w.day == day && ps.last == "sleep" { in_ = {}; clear(&ps.queue); ps.head = 0 } // stay up: stand and wait for the hour
        sim_apply(w, in_)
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
    if in_.use { ve.input_script_hold(&p.controls, input, "use") }
    if in_.seed_next { ve.input_script_hold(&p.controls, input, "seed_next") }
}

input_check :: proc(seed: u64) -> (c: Check_Result) {
    p := new(Session)
    defer free(p)
    session_init(p, seed, false)
    defer session_destroy(p)
    input: ve.InputState
    ps: Pilot
    defer pilot_destroy(&ps)
    MAX :: 4_000_000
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
        if fr.acted || fr.slept {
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
