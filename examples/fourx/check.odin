package fourx

// The pilots and the checks. The good pilot is the rivals' brain (ai.odin)
// playing the player's side, but through the same frames of input a player
// gives (Sim_Input: point at a hex, select, found, build, end turn). The bad
// pilot ends every turn without doing anything. The scripted input check
// drives the session through the bindings and the mouse (ve.input_script_*):
// Title -> Play -> the good pilot plays games (Play again after a loss)
// until one is won -> Play again -> the bad pilot loses -> Title.

import "core:fmt"
import ve "voidengine:core"

Pilot :: struct {
    queue:   [dynamic]Sim_Input,
    head:    int,
    turn:    int,
    handled: map[u32]int, // unit id -> intents given this turn
}

pilot_destroy :: proc(ps: ^Pilot) { delete(ps.queue); delete(ps.handled) }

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
    if ps.turn != w.turn { clear(&ps.handled); ps.turn = w.turn }
    l := map_layout()
    // city builds: point at the city, press its build key
    for c, ci in w.cities {
        if c.faction != PLAYER { continue }
        want := ai_city_build(w, PLAYER, ci)
        if c.build != want {
            push(ps, Sim_Input{point = ve.hex_to_pixel(l, c.pos), has_point = true, build = int(want) + 1})
            return good_pilot(w, ps)
        }
    }
    for u, ui in w.units {
        if !u.alive || u.faction != PLAYER || u.moves <= 0 || ps.handled[u.id] >= 2 { continue }
        it := ai_unit_intent(w, PLAYER, ui)
        ps.handled[u.id] += 1
        switch it.kind {
        case .Move:
            push(ps, Sim_Input{point = ve.hex_to_pixel(l, u.pos), has_point = true, select = true})
            push(ps, Sim_Input{point = ve.hex_to_pixel(l, it.target), has_point = true, select = true})
            return good_pilot(w, ps)
        case .Found:
            push(ps, Sim_Input{point = ve.hex_to_pixel(l, u.pos), has_point = true, select = true})
            push(ps, Sim_Input{found = true})
            return good_pilot(w, ps)
        case .Skip, .None, .Build:
            ps.handled[u.id] = 2
        }
    }
    push(ps, Sim_Input{end_turn = true})
    return good_pilot(w, ps)
}

bad_pilot :: proc(w: ^World, frame: int) -> Sim_Input { return {end_turn = frame % 2 == 0} }

// A whole game by a pilot, no menus. why = "" when every invariant held.
autoplay :: proc(w: ^World, good: bool, max_frames := 400_000) -> (frames: int, why: string) {
    ps: Pilot
    defer pilot_destroy(&ps)
    for frames = 0; frames < max_frames && !w.over; frames += 1 {
        in_ := good ? good_pilot(w, &ps) : bad_pilot(w, frames)
        if sim_apply(w, in_) {
            if s := world_check(w); s != "" { return frames, s }
        }
        free_all(context.temp_allocator)
    }
    if !w.over { why = "the game did not end" }
    return
}

Check_Result :: struct {
    ok:       bool,
    why:      string,
    frames:   int,
    hash:     u64,
    wins, losses, restarts, titles, games: int,
    win_kind: string,
}

// Hold a frame of pilot input through the bindings and the mouse.
script_input :: proc(p: ^Session, input: ^ve.InputState, in_: Sim_Input) {
    if in_.has_point {
        ve.input_script_mouse(input, 1, 0, i32(in_.point.x), i32(in_.point.y))
    } else {
        ve.input_script_mouse(input, 0, 0)
    }
    if in_.select { ve.input_script_hold(&p.controls, input, "select") }
    if in_.found { ve.input_script_hold(&p.controls, input, "found") }
    if in_.end_turn { ve.input_script_hold(&p.controls, input, "end_turn") }
    if in_.next_unit { ve.input_script_hold(&p.controls, input, "next_unit") }
    if in_.cancel { ve.input_script_hold(&p.controls, input, "cancel") }
    if in_.build > 0 { ve.input_script_hold(&p.controls, input, BUILD_ACTIONS[Unit_Kind(in_.build - 1)]) }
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
        if fr.acted {
            if s := world_check(&p.w); s != "" { c.why = s; break }
        }
        switch {
        case stage == 0 && p.flow.state == .Play: stage, menu_t = 1, 0
        case stage == 1 && fr.ended:
            c.games += 1
            if p.flow.outcome == .Win { stage = 3; c.win_kind = p.w.win_kind } else if c.games >= MAX_GAMES { c.why = "the good pilot never won"; stage = 6 } else { stage = 2 }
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
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    ve.ser_write_u64(&w, world_hash(&p.w))
    for v in ([]int{c.frames, c.wins, c.losses, c.restarts, c.games}) { ve.ser_write_i32(&w, i32(v)) }
    c.hash = ve.ser_hash(w.buf[:])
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
        won := w.winner == PLAYER
        world_destroy(&w)
        if won { return g, true }
    }
    return
}
