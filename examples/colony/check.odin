package colony

// The pilots and the checks. The good pilot plays through the same frames of
// input a player gives (a cursor step, Designate, Next / Previous order): it
// lays out the camp (two heaters either side of the fire, five beds between
// them, farm plots around), orders rock mined for the heaters and keeps
// enough trees marked to cover the beds and a winter of fuel. The settlers
// do the rest. The bad pilot orders nothing: no heaters, and the winter
// takes them. The scripted input check drives the session through the
// bindings (ve.input_script_*): Title -> Play -> the good pilot plays
// colonies (Play again after a loss) until one sees spring -> Play again ->
// the bad pilot loses -> Title.

import "core:fmt"
import ve "voidengine:core"

HEATER_SPOTS := [2][2]int{{-2, 0}, {2, 0}}
BED_SPOTS := [SETTLERS][2]int{{-1, -1}, {0, -1}, {1, -1}, {-1, 1}, {1, 1}}
PLOTS_WANTED :: 8
WINTER_WOOD :: 2 * 24 * DAYS_PER_SEASON / 2 // two heaters, a wood per two hours, a whole winter
STONE_WANTED :: 2 * HEATER_STONE

Pilot :: struct {
    queue: [dynamic]Sim_Input,
    head:  int,
    wait:  int, // frames until the next look at the colony
    last:  string,
}

pilot_destroy :: proc(ps: ^Pilot) { delete(ps.queue) }

@(private = "file")
push :: proc(ps: ^Pilot, in_: Sim_Input) {
    append(&ps.queue, in_)
    append(&ps.queue, Sim_Input{}) // a blank frame between presses
}

count_tiles :: proc(w: ^World, t: Tile, o: Order) -> (n: int) {
    for i in 0 ..< N { if w.tiles[i] == t || w.orders[i] == o { n += 1 } }
    return
}

// The next order the colony needs, and where.
pilot_want :: proc(w: ^World) -> (at: [2]int, order: Order, ok: bool) {
    s := season_of(w)
    building := w.day < 3 * DAYS_PER_SEASON
    // stone for the heaters
    stone_coming := w.stone + 3 * count_orders(w, .Mine) + HEATER_STONE * count_tiles_built(w, .Heater)
    for st in w.settlers { if st.carry == .Stone { stone_coming += st.amount } }
    if building && stone_coming < STONE_WANTED {
        if p, found := nearest_tile(w, .Rock, .Mine); found { return p, .Mine, true }
    }
    // wood: beds, then a winter of fuel
    if building {
        beds_left := SETTLERS - count_tiles_built(w, .Bed)
        want := beds_left * BED_WOOD + (s == .Spring && w.day < 2 ? 24 : WINTER_WOOD + 10)
        coming := w.wood + 5 * count_orders(w, .Chop)
        for st in w.settlers { if st.carry == .Wood { coming += st.amount } }
        if coming < want {
            if p, found := nearest_tile(w, .Tree, .Chop); found { return p, .Chop, true }
        }
    }
    for d in BED_SPOTS {
        p := w.camp + d
        if w.tiles[idx(p)] == .Ground && w.orders[idx(p)] != .Bed { return p, .Bed, true }
    }
    for d in HEATER_SPOTS {
        p := w.camp + d
        if w.tiles[idx(p)] == .Ground && w.orders[idx(p)] != .Heater { return p, .Heater, true }
    }
    if s == .Spring || s == .Summer {
        if count_tiles(w, .Plot, .Plot) < PLOTS_WANTED {
            // the ring of ground just outside the camp's 5 x 5, nearest first
            best, bd := [2]int{}, 1 << 30
            for y in -5 ..= 5 {
                for x in -5 ..= 5 {
                    if max(abs(x), abs(y)) != 3 && max(abs(x), abs(y)) != 4 { continue }
                    p := w.camp + {x, y}
                    if !in_map(p) || w.tiles[idx(p)] != .Ground || w.orders[idx(p)] != .None { continue }
                    if d := x * x + y * y; d < bd { best, bd = p, d }
                }
            }
            if bd < 1 << 30 { return best, .Plot, true }
        }
    }
    return
}

count_orders :: proc(w: ^World, o: Order) -> (n: int) {
    for i in 0 ..< N { if w.orders[i] == o { n += 1 } }
    return
}

count_tiles_built :: proc(w: ^World, t: Tile) -> (n: int) {
    for i in 0 ..< N { if w.tiles[i] == t { n += 1 } }
    return
}

// The nearest tile of a kind (from the camp, by walking) not yet ordered.
nearest_tile :: proc(w: ^World, t: Tile, o: Order) -> (at: [2]int, ok: bool) {
    from := bfs(w, {w.camp})
    best := i16(32000)
    for i in 0 ..< N {
        if w.tiles[i] != t || w.orders[i] == o { continue }
        p := [2]int{i % MAP_W, i / MAP_W}
        for d in DIRS {
            q := p + d
            if in_map(q) && from[idx(q)] >= 0 && from[idx(q)] < best { best, at, ok = from[idx(q)], p, true }
        }
    }
    return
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
    if ps.wait > 0 { ps.wait -= 1; return {} }
    at, order, ok := pilot_want(w)
    if !ok { ps.wait = 60; ps.last = "watch"; return {} }
    ps.last = ORDER_NAMES[order]
    if w.cursor != at {
        d := at - w.cursor
        mv := d.x != 0 ? [2]int{d.x > 0 ? 1 : -1, 0} : [2]int{0, d.y > 0 ? 1 : -1}
        push(ps, {move = mv})
        return good_pilot(w, ps)
    }
    if w.tool != order {
        push(ps, {tool_next = true})
        return good_pilot(w, ps)
    }
    push(ps, {designate = true})
    return good_pilot(w, ps)
}

// Orders nothing.
bad_pilot :: proc(w: ^World, frame: int) -> Sim_Input { return {} }

// A whole colony by a pilot, no menus. why = "" when every invariant held.
autoplay :: proc(w: ^World, good: bool, max_frames := 400_000) -> (frames: int, why: string) {
    ps: Pilot
    defer pilot_destroy(&ps)
    for frames = 0; frames < max_frames && !w.over; frames += 1 {
        in_ := good ? good_pilot(w, &ps) : bad_pilot(w, frames)
        sim_apply(w, in_)
        if s := world_check(w); s != "" { return frames, s }
        free_all(context.temp_allocator)
    }
    if !w.over { why = "the colony did not end" }
    return
}

// Play to a day and hour (the good pilot); false when the colony ended first.
play_to :: proc(w: ^World, ps: ^Pilot, day: int, hour: f32) -> bool {
    for k := 0; k < 400_000 && !w.over; k += 1 {
        if w.day > day || (w.day == day && w.env.clock.hour >= hour) { return true }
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
    if in_.designate { ve.input_script_hold(&p.controls, input, "designate") }
    if in_.tool_next { ve.input_script_hold(&p.controls, input, "tool_next") }
    if in_.tool_prev { ve.input_script_hold(&p.controls, input, "tool_prev") }
}

input_check :: proc(seed: u64) -> (c: Check_Result) {
    p := new(Session)
    defer free(p)
    session_init(p, seed, false)
    defer session_destroy(p)
    input: ve.InputState
    ps: Pilot
    defer pilot_destroy(&ps)
    MAX :: 3_000_000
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
