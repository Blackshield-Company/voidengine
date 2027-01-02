package rts_skirmish

// The scripted input check (`--input-check`, part of `--seed N`): a player
// made of key, mouse and pad presses (ve.input_script_*) through this game's
// CONTROLS and the same Session as the window: Title -> Play -> a round won
// (select all, right-click the red HQ again and again) -> the result screen
// -> Play again -> a round lost (the army parked in a far corner, the HQ left
// alone) -> the result screen -> Title. Runs at 60 frames a second of game
// time; the camera is the real rig at 1280x720, so every click is picked
// through it.

import "core:fmt"
import "core:math/linalg"
import ve "voidengine:core"

CHECK_SIZE :: [2]f32{1280, 720}
CHECK_FRAMES :: 60 * 60 * 25 // both rounds and the menus, at most

Pilot :: enum u8 { Good, Bad }

// Pan the camera until map point p is on screen (a margin in); true when it is.
pilot_look_at :: proc(s: ^Session, input: ^ve.InputState, p: [2]f32) -> bool {
    v := &s.view
    sc, ok := screen_of(v, p, 0.5)
    m := f32(90)
    if ok && sc.x > m && sc.x < v.size.x - m && sc.y > m && sc.y < v.size.y - m { return true }
    d := p - [2]f32{v.rig.focus.x, v.rig.focus.z}
    ve.input_script_axis(&s.controls, input, "camera_x", abs(d.x) > 3 ? (d.x > 0 ? 1 : -1) : 0)
    ve.input_script_axis(&s.controls, input, "camera_y", abs(d.y) > 3 ? (d.y < 0 ? 1 : -1) : 0) // screen up is -z
    return false
}

// Point the mouse at map point p and press `action` this frame.
pilot_click :: proc(s: ^Session, input: ^ve.InputState, p: [2]f32, action: string) {
    sc, _ := screen_of(&s.view, p, 0.5)
    ve.input_script_mouse(input, 0, 0, i32(sc.x), i32(sc.y))
    ve.input_script_hold(&s.controls, input, action)
}

Pilot_State :: struct {
    frame:   int,
    ordered: bool, // this cycle's order is given
}

// One frame of a scripted player in a round.
pilot_frame :: proc(s: ^Session, input: ^ve.InputState, pilot: Pilot, ps: ^Pilot_State) {
    CYCLE :: 150
    c := ps.frame % CYCLE
    ps.frame += 1
    if c == 0 { ps.ordered = false; ve.input_script_hold(&s.controls, input, "select_all"); return }
    if c < 3 || ps.ordered { return }
    w := &s.world
    switch pilot {
    case .Good:
        // mass first: until fourteen are up, hold in front of the HQ;
        // then everyone at the red HQ (attack-move: fights on the way)
        // ... unless red is at the gates: everyone on the raider nearest home
        target := center(w.teams[1].base)
        if team_units(w, 0) < 14 && w.t < 240 { target = {13, H / 2} } // hold near home until the army is up
        home := center(w.teams[0].base)
        best := f32(14)
        for u, i in w.units {
            p := w.crowd.agents[i].pos
            if u.team == 1 && team_sees(w, 0, p) && linalg.length(p - home) < best { best, target = linalg.length(p - home), p }
        }
        if pilot_look_at(s, input, target) {
            pilot_click(s, input, target, "order")
            ps.ordered = true
        }
    case .Bad:
        corner := [2]f32{2.5, 2.5} // far from the HQ, nobody defends it
        if pilot_look_at(s, input, corner) {
            pilot_click(s, input, corner, "order")
            ps.ordered = true
        }
    }
}

Check :: struct {
    ok:        bool,
    why:       string,
    outcomes:  [2]ve.Game_Outcome,
    times:     [2]f32,
    orders:    int,
    restarts:  int,
    stuck:     int,
    hash:      u64,
    frames:    int,
}

input_check :: proc(seed: u64) -> (c: Check) {
    s := new(Session)
    defer free(s)
    session_init(s, seed, CHECK_SIZE, "", false)
    defer session_destroy(s)
    input: ve.InputState
    dt := f32(1) / 60
    stage, t := 0, 0 // 0 title, 1 good round, 2 result 1, 3 bad round, 4 result 2, 5 done
    ps: Pilot_State
    h: [dynamic]u8
    defer delete(h)
    for c.frames = 0; c.frames < CHECK_FRAMES && stage < 5; c.frames += 1 {
        ve.input_script_frame(&input)
        t += 1
        switch stage {
        case 0, 2: // Title: Play; first result: Play again (confirm on the first row)
            if t == 20 { ve.input_script_hold(&s.controls, &input, "menu_confirm") }
        case 4: // second result: down to Title, confirm
            if t == 20 { ve.input_script_hold(&s.controls, &input, "menu_down") }
            if t == 30 { ve.input_script_hold(&s.controls, &input, "menu_confirm") }
        case 1: pilot_frame(s, &input, .Good, &ps)
        case 3: pilot_frame(s, &input, .Bad, &ps)
        }
        before := s.flow.rounds
        session_frame(s, &input, dt)
        c.stuck += units_stuck(&s.world)
        if s.flow.rounds > before { // a round ended: keep how
            r := s.flow.rounds - 1
            if r < 2 { c.outcomes[r] = s.flow.outcome; c.times[r] = s.world.t }
            c.orders += s.world.orders
            hw := world_hash(&s.world)
            for b in transmute([8]u8)hw { append(&h, b) }
        }
        next := stage
        switch stage {
        case 0: if ve.game_flow_playing(&s.flow) { next = 1 }
        case 1: if s.result.open { next = 2 }
        case 2: if ve.game_flow_playing(&s.flow) { next = 3 }
        case 3: if s.result.open { next = 4 }
        case 4: if !s.result.open && s.flow.state == .Title && s.menu.open && ve.game_menu_page(&s.menu) == .Title { next = 5 }
        }
        if next != stage { stage, t, ps = next, 0, {} }
    }
    c.restarts = s.restarts
    c.hash = ve.ser_hash(h[:])
    c.ok = true
    fail :: proc(c: ^Check, why: string) { if c.ok { c.ok, c.why = false, why } }
    if stage < 5 { fail(&c, fmt.tprintf("stopped at stage %d", stage)) }
    if c.outcomes[0] != .Win { fail(&c, "the scripted good round did not win") }
    if c.outcomes[1] != .Lose { fail(&c, "the scripted bad round did not lose") }
    if s.flow.wins != 1 || s.flow.losses != 1 || s.flow.rounds != 2 { fail(&c, "round counters") }
    if c.restarts != 1 { fail(&c, "no restart from the result screen") }
    if c.stuck > 0 { fail(&c, "a unit stood in rock or water") }
    if c.orders == 0 { fail(&c, "no orders reached the units") }
    return
}

check_outcomes_text :: proc(c: ^Check) -> string {
    return fmt.tprintf("%s,%s", ve.game_outcome_name(c.outcomes[0]), ve.game_outcome_name(c.outcomes[1]))
}
