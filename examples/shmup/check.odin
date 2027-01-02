package shmup

// The scripted input check: a whole session driven through the game's own
// bindings (ve.input_script_*), with no window. Title -> Play (menu_confirm)
// -> the good pilot plays until the dreadnought falls (win) -> result screen
// -> Play again (menu_confirm) -> the bad pilot (never fires, flies at the
// enemy) until the last life is gone (lose) -> result -> menu_down +
// menu_confirm -> Title. The pilots' decisions become key holds and stick
// values, which player_input reads back exactly as in play.

import "core:fmt"
import ve "voidengine:core"

Check_Result :: struct {
    ok:       bool,
    why:      string,
    frames:   int,
    hash:     u64,
    wins, losses, restarts, titles: int,
    win_score, lose_score: int,
}

// Hold the pilot's input through the action map.
script_pilot :: proc(p: ^Session, input: ^ve.InputState, in_: Sim_Input) {
    ve.input_script_axis(&p.controls, input, "move_x", in_.move.x)
    ve.input_script_axis(&p.controls, input, "move_y", in_.move.y)
    if in_.fire { ve.input_script_hold(&p.controls, input, "fire") }
    if in_.focus { ve.input_script_hold(&p.controls, input, "focus") }
    if in_.bomb { ve.input_script_hold(&p.controls, input, "bomb") }
}

input_check :: proc(seed: u64) -> (c: Check_Result) {
    p: Session
    session_init(&p, seed, false)
    defer session_destroy(&p)
    input: ve.InputState
    MAX :: 60 * 60 * 12
    stage := 0     // 0 title, 1 good round, 2 first result, 3 bad round, 4 second result, 5 done
    menu_t := 0    // frames on the current menu (presses every other frame)
    for c.frames = 0; c.frames < MAX && stage < 5; c.frames += 1 {
        ve.input_script_frame(&input)
        menu_t += 1
        switch stage {
        case 0:
            if menu_t > 3 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
        case 1: script_pilot(&p, &input, autopilot(&p.sim))
        case 2:
            if menu_t > 30 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") } // Play again
        case 3: script_pilot(&p, &input, bad_pilot(&p.sim))
        case 4: // down to Title, then choose it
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
            c.win_score = p.sim.score
            if p.flow.outcome != .Win { c.why = "the good pilot did not win"; stage = 5; break }
            stage, menu_t = 2, 0
        case stage == 2 && before == .Result && p.flow.state == .Play: stage, menu_t = 3, 0
        case stage == 3 && fr.ended:
            c.lose_score = p.sim.score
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
    for v in ([]int{c.frames, c.wins, c.losses, c.restarts, c.win_score, c.lose_score}) { ve.ser_write_i32(&w, i32(v)) }
    c.hash = ve.ser_hash(w.buf[:])
    if c.why == "" {
        switch {
        case stage < 5: c.why = fmt.tprintf("stopped at stage %d", stage)
        case c.wins != 1 || c.losses != 1: c.why = "expected one win and one loss"
        case c.restarts != 1: c.why = "Play again not taken"
        case c.titles != 1 || !p.menu.open || ve.game_menu_page(&p.menu) != .Title: c.why = "did not return to Title"
        }
    }
    c.ok = c.why == ""
    return
}
