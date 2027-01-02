package physpuzzle

// The pilots and the checks. The good pilot builds each level's reference
// solution the way a player would (select the piece, turn it, move the
// cursor with the stick, or the mouse on the last level, place, Go); the bad
// pilot presses Go on an empty build until the tries run out. The headless
// check also plays each level alone: the solution must clear it, an empty
// build must fail it, and the second level must fail with only the plank.
// The scripted input check drives a whole session through the bindings
// (ve.input_script_*): Title -> Play -> the good pilot clears every level
// (win) -> Play again -> the bad pilot (lose) -> Title.

import "core:fmt"
import ve "voidengine:core"

// The next input of the good pilot. Presses are made on even steps only, so
// a held key is released in between and every press counts once.
good_pilot :: proc(s: ^Sim) -> (in_: Sim_Input) {
    if s.phase != .Build { return }
    press := s.steps % 2 == 0
    sol := LEVELS[s.level].solution
    if len(s.placed) >= len(sol) {
        in_.go = press
        return
    }
    want := sol[len(s.placed)]
    switch {
    case s.piece != want.kind: in_.next = press
    case s.turns != want.turns: in_.rotate_r = press
    case:
        if s.level == len(LEVELS) - 1 { // the mouse: straight to the spot
            in_.point, in_.has_point = want.pos, true
            in_.place = press && s.cursor == want.pos
            return
        }
        d := want.pos - s.cursor
        if snap(s.cursor) == want.pos && abs(d.x) < 1 && abs(d.y) < 1 {
            in_.place = press
        } else {
            v := d / (CURSOR_SPEED * STEP)
            in_.move = {max(min(v.x, 1), -1), max(min(v.y, 1), -1)}
        }
    }
    return
}

bad_pilot :: proc(s: ^Sim) -> (in_: Sim_Input) {
    in_.go = s.phase == .Build && s.steps % 2 == 0
    return
}

// One level alone with these pieces placed: does the first run clear it?
level_trial :: proc(level: int, pieces: []Placed) -> (cleared: bool, run_t: f32) {
    s: Sim
    sim_init(&s, 1)
    defer sim_destroy(&s)
    level_start(&s, level)
    for p in pieces {
        if !can_place(&s, p.kind, p.pos, p.turns) { return false, 0 }
        append(&s.placed, Placed{kind = p.kind, pos = p.pos, turns = p.turns, body = piece_body(&s.world, p.kind, p.pos, p.turns, 0)})
    }
    run_begin(&s)
    for s.phase == .Run { sim_step(&s, {}) }
    return s.phase == .Cleared, s.run_t
}

Level_Report :: struct {
    solved, empty_fails, partial_fails: bool,
    run_t: f32,
}

level_reports :: proc() -> (r: [len(LEVELS)]Level_Report, why: string) {
    for i in 0 ..< len(LEVELS) {
        r[i].solved, r[i].run_t = level_trial(i, LEVELS[i].solution)
        empty, _ := level_trial(i, nil)
        r[i].empty_fails = !empty
        r[i].partial_fails = true
        if len(LEVELS[i].solution) > 1 {
            part, _ := level_trial(i, LEVELS[i].solution[:1])
            r[i].partial_fails = !part
        }
        if why != "" { continue }
        switch {
        case !r[i].solved: why = fmt.tprintf("level %d: the solution does not clear it", i + 1)
        case !r[i].empty_fails: why = fmt.tprintf("level %d: clears with no pieces", i + 1)
        case !r[i].partial_fails: why = fmt.tprintf("level %d: clears with one piece", i + 1)
        }
    }
    return
}

Check_Result :: struct {
    ok:       bool,
    why:      string,
    frames:   int,
    hash:     u64,
    wins, losses, restarts, titles: int,
    win_runs, lose_runs: int,
}

// Hold the pilot's input through the action map.
script_pilot :: proc(p: ^Session, input: ^ve.InputState, in_: Sim_Input) {
    ve.input_script_axis(&p.controls, input, "move_x", in_.move.x)
    ve.input_script_axis(&p.controls, input, "move_y", in_.move.y)
    if in_.has_point {
        ve.input_script_mouse(input, 1, 0, i32(in_.point.x), i32(in_.point.y))
    } else {
        ve.input_script_mouse(input, 0, 0)
    }
    if in_.place { ve.input_script_hold(&p.controls, input, "place") }
    if in_.remove { ve.input_script_hold(&p.controls, input, "remove") }
    if in_.next { ve.input_script_hold(&p.controls, input, "next_piece") }
    if in_.rotate_l { ve.input_script_hold(&p.controls, input, "rotate_left") }
    if in_.rotate_r { ve.input_script_hold(&p.controls, input, "rotate_right") }
    if in_.go { ve.input_script_hold(&p.controls, input, "go") }
    if in_.restart { ve.input_script_hold(&p.controls, input, "restart") }
}

input_check :: proc(seed: u64) -> (c: Check_Result) {
    p: Session
    session_init(&p, seed, false)
    defer session_destroy(&p)
    input: ve.InputState
    MAX :: 60 * 60 * 10
    stage := 0     // 0 title, 1 good round, 2 first result, 3 bad round, 4 second result, 5 done
    menu_t := 0
    for c.frames = 0; c.frames < MAX && stage < 5; c.frames += 1 {
        ve.input_script_frame(&input)
        ve.input_script_mouse(&input, 0, 0)
        menu_t += 1
        switch stage {
        case 0:
            if menu_t > 3 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
        case 1: script_pilot(&p, &input, good_pilot(&p.sim))
        case 2:
            if menu_t > 30 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") } // Play again
        case 3: script_pilot(&p, &input, bad_pilot(&p.sim))
        case 4:
            if menu_t == 32 { ve.input_script_hold(&p.controls, &input, "menu_down") }
            if menu_t > 34 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
        }
        before := p.flow.state
        fr := session_update(&p, &input)
        if fr.stepped {
            if ok, why := sim_check(&p.sim); !ok { c.why = why; break }
        }
        switch {
        case stage == 0 && p.flow.state == .Play: stage, menu_t = 1, 0
        case stage == 1 && fr.ended:
            c.win_runs = p.sim.tries_used
            if p.flow.outcome != .Win { c.why = fmt.tprintf("the good pilot did not win (level %d)", p.sim.level + 1); stage = 5; break }
            stage, menu_t = 2, 0
        case stage == 2 && before == .Result && p.flow.state == .Play: stage, menu_t = 3, 0
        case stage == 3 && fr.ended:
            c.lose_runs = p.sim.tries_used
            if p.flow.outcome != .Lose { c.why = "the bad pilot did not lose"; stage = 5; break }
            stage, menu_t = 4, 0
        case stage == 4 && p.flow.state == .Title && !p.result.open: stage = 5
        }
        if p.quit { c.why = "quit chosen"; break }
        free_all(context.temp_allocator)
    }
    c.wins, c.losses, c.restarts, c.titles = p.flow.wins, p.flow.losses, p.restarts, p.titles
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    ve.ser_write_u64(&w, sim_hash(&p.sim))
    for v in ([]int{c.frames, c.wins, c.losses, c.restarts, c.win_runs, c.lose_runs}) { ve.ser_write_i32(&w, i32(v)) }
    c.hash = ve.ser_hash(w.buf[:])
    if c.why == "" {
        switch {
        case stage < 5: c.why = fmt.tprintf("stopped at stage %d", stage)
        case c.wins != 1 || c.losses != 1: c.why = "expected one win and one loss"
        case c.restarts != 1: c.why = "Play again not taken"
        case c.win_runs != len(LEVELS): c.why = "the good pilot needed more than one run a level"
        case c.lose_runs != TRIES: c.why = "the bad pilot's loss did not take every try"
        case c.titles != 1 || !p.menu.open || ve.game_menu_page(&p.menu) != .Title: c.why = "did not return to Title"
        }
    }
    c.ok = c.why == ""
    return
}
