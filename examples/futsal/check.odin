package futsal

// Headless checks.
//
// ai_check: the sample's AI-vs-AI match, played twice from the seed; it must
// be hash-identical and the ball must never leave the arena or sink into the
// floor.
//
// input_check: the playable game through its own bindings. Each frame's
// InputState is built with ve.input_script_* from the CONTROLS action names:
// Title (menu_confirm = Play) -> a scripted good pilot plays the active
// player until full time and WINS -> result screen, menu_confirm = Play again
// -> a scripted passive pilot runs to its own corner and never kicks, and
// LOSES -> result screen, menu_down + menu_confirm = Title. The check matches
// are CHECK_LENGTH long and use Session.skill so the outcomes are certain:
// the opponents play at CHECK_WEAK pace in the won match, your own team in
// the lost one (the game itself always plays both teams at 1).

import "core:fmt"
import "core:math/linalg"
import ve "voidengine:core"

CHECK_LENGTH :: f32(90)
CHECK_WEAK :: f32(0.55)

Pilot :: enum u8 { Good, Passive }

// What a scripted pilot presses this frame: the team AI's own decisions for
// the active player turned into stick and button input (Good), or a run to
// your own corner without ever kicking (Passive).
pilot_input :: proc(s: ^Session, p: Pilot, input: ^ve.InputState) {
    m := &s.m
    h := m.human
    if h < 0 { return }
    at := m.crowd.agents[m.players[h].agent].pos
    want: [2]f32
    switch p {
    case .Good:
        if m.carrier == h {
            want = carrier_run(m, h)
            if linalg.length([2]f32{L, Wd / 2} - at) < 10 {
                if !m.charging || m.charge < 0.6 {
                    ve.input_script_hold(&s.controls, input, "shoot") // wind up...
                } else {
                    // ...and release, pushing toward the corner away from the keeper (the stick aims the shot)
                    keeper_z := m.crowd.agents[m.players[PER_TEAM].agent].pos.y
                    want = {0, keeper_z > Wd / 2 ? -1 : 1}
                }
            }
        } else {
            want = chase_point(m, h) - at
        }
    case .Passive:
        want = [2]f32{1.5, 1.5} - at
    }
    l := linalg.length(want)
    if l < 0.05 { return }
    want /= l
    ve.input_script_axis(&s.controls, input, "move_x", want.x)
    ve.input_script_axis(&s.controls, input, "move_y", -want.y) // screen up is -z
}

Input_Check :: struct {
    ok:        bool,
    why:       string,
    outcomes:  [4]ve.Game_Outcome,
    nout:      int,
    scores:    [4][2]int,
    frames:    int,
    hash:      u64,
    restarts, titles: int,
}

input_check :: proc(seed: u64) -> (c: Input_Check) {
    s := new(Session)
    defer free(s)
    session_init(s, seed, "") // no settings folder: defaults only
    defer session_destroy(s)
    s.length = CHECK_LENGTH
    s.skill = {1, CHECK_WEAK}
    ve.game_menu_open(&s.menu, .Title)
    input: ve.InputState
    res_frames := 0
    title_frames := 0
    max_out, min_y := f32(0), f32(1)
    h: u64 = 1469598103934665603
    MAX_FRAMES :: 4 * 60 * 100
    for frame in 0 ..< MAX_FRAMES {
        c.frames = frame
        ve.input_script_frame(&input)
        switch {
        case s.result.open:
            res_frames += 1
            if res_frames == 1 { // record what the screen shows
                if c.nout < len(c.outcomes) { c.outcomes[c.nout] = s.result.outcome; c.scores[c.nout] = s.m.score; c.nout += 1 }
                h = h * 1099511628211 ~ match_hash(&s.m)
            }
            if s.flow.wins == 1 && s.flow.losses == 0 {
                s.skill = {CHECK_WEAK, 1} // the next match is lost on purpose
                if res_frames == 3 { ve.input_script_hold(&s.controls, &input, "menu_confirm") } // Play again
            } else {
                if res_frames == 3 { ve.input_script_hold(&s.controls, &input, "menu_down") }
                if res_frames == 5 { ve.input_script_hold(&s.controls, &input, "menu_confirm") } // Title
            }
        case s.menu.open && s.flow.state == .Title:
            res_frames = 0
            title_frames += 1
            if s.titles == 0 && title_frames % 4 == 2 { ve.input_script_hold(&s.controls, &input, "menu_confirm") } // Play
        case:
            res_frames = 0
            pilot_input(s, s.flow.wins == 0 ? .Good : .Passive, &input)
        }
        session_frame(s, &input)
        if ve.game_flow_playing(&s.flow) {
            max_out = max(max_out, s.m.max_out)
            min_y = min(min_y, s.m.min_y)
        }
        if s.titles >= 1 && s.flow.state == .Title { break }
        free_all(context.temp_allocator)
    }
    c.restarts, c.titles = s.restarts, s.titles
    c.hash = h * 1099511628211 ~ u64(c.frames)
    switch {
    case s.titles != 1: c.why = "never got back to Title"
    case s.flow.wins != 1: c.why = fmt.tprintf("wins=%d (want 1)", s.flow.wins)
    case s.flow.losses != 1: c.why = fmt.tprintf("losses=%d (want 1)", s.flow.losses)
    case s.restarts != 1: c.why = "no Play again"
    case c.nout != 2 || c.outcomes[0] != .Win || c.outcomes[1] != .Lose: c.why = "result screens out of order"
    case max_out > 0: c.why = "ball left the arena in play"
    case min_y < 0.05: c.why = "ball sank in play"
    case: c.ok = true
    }
    return
}

AI_Check :: struct {
    ok:      bool,
    m:       ^Match,
    hash:    u64,
    rerun:   bool,
}

// The sample's own check: AI vs AI for `seconds`, twice. The caller destroys c.m.
ai_check :: proc(seed: u64, seconds: int) -> (c: AI_Check) {
    hashes: [2]u64
    m := new(Match)
    for pass in 0 ..< 2 {
        if pass == 1 { match_destroy(m); m^ = {} }
        match_make(m, seed)
        kickoff(m, 0)
        for m.t < f32(seconds) { step(m); free_all(context.temp_allocator) }
        hashes[pass] = match_hash(m)
    }
    c.m = m
    c.hash = hashes[0]
    c.rerun = hashes[0] == hashes[1]
    c.ok = c.rerun && m.max_out == 0 && m.min_y >= 0.05
    if !c.rerun { fmt.eprintln("rerun differs") }
    if m.max_out > 0 { fmt.eprintfln("ball left the arena by %.2f m", m.max_out) }
    if m.min_y < 0.05 { fmt.eprintfln("ball sank to y %.3f", m.min_y) }
    return
}

