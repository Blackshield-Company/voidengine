package autobattler

// The checks. A match is always the listen server and two clients over
// loopback UDP. match_run plays one headless: client 0 by a pilot of the
// given skill (Good wins, Idle buys nothing and loses), client 1 the bot
// client, seats 2 and 3 the server's bots. Every battle a client is shown
// it replays and checks against the server's hash. The scripted input check
// drives a Session through the bindings (ve.input_script_*): Title -> Play
// -> the good pilot plays matches (Play again after a loss) until one is
// won -> Play again -> the bad pilot loses -> Title.

import "core:fmt"
import ve "voidengine:core"

Match_Report :: struct {
    ok:         bool,
    why:        string,
    ticks:      int,
    rounds:     int,
    winner:     int,
    place:      int, // of client 0 (the pilot under test)
    seat:       int, // the seat client 0 got
    won:        bool, // client 0 won
    hp:         [PLAYERS]int,
    replays:    int,
    mismatches: int,
    cmds:       int,
    cmd_rtt_ms: f32, // command -> state, mean
    msgs:       int,
    up_bps, down_bps: f32,
    rejected:   int,
    step_us:    f64,
    hash:       u64,
}

CHECK_COND :: Net_Conditions{latency_ms = 40, jitter_ms = 6, loss = 0.05}

match_run :: proc(seed: u64, skill0: Skill, cond: Net_Conditions, max_seconds: f32 = 3600) -> (rep: Match_Report) {
    o := new(Online)
    defer free(o)
    defer online_destroy(o)
    if !online_make(o, seed, false, cond, {skill0, .Bot}) { rep.why = "sockets"; return }
    m := o.server.m
    for o.tick < int(max_seconds * HZ) && m.phase != .Over {
        online_step(o)
        if s := match_check(m); s != "" { rep.why = s; break }
        free_all(context.temp_allocator)
    }
    // the clients hear the end
    for _ in 0 ..< HZ { online_step(o) }
    rep.ticks, rep.rounds, rep.winner = o.tick, m.round, m.winner
    rep.seat = max(o.clients[0].me, 0)
    rep.place = m.players[rep.seat].place
    rep.won = m.winner == rep.seat
    for &p, i in m.players { rep.hp[i] = p.hp }
    n := f32(len(o.clients))
    rtt, rtt_n := 0, 0
    joined := 0
    for c in o.clients {
        if c.me >= 0 { joined += 1 }
        rep.replays += c.replays
        rep.mismatches += c.mismatches
        rep.cmds += c.cmds
        rtt += c.rtt_sum
        rtt_n += c.rtt_n
        st := ve.net_udp_stats(&c.cs.host, c.cs.conn)
        secs := f32(max(c.ticks - c.first_tick, 1)) / HZ
        rep.up_bps += f32(st.bytes_sent) / secs / n
        rep.down_bps += f32(st.bytes_recv) / secs / n
        r := c.cs.host.rejects
        rep.rejected += r.bad_tag + r.replay + r.bad_token
    }
    if rtt_n > 0 { rep.cmd_rtt_ms = f32(rtt) / f32(rtt_n) * 1000 / HZ }
    rep.msgs = o.server.msgs
    rep.step_us = f64(o.server.step_ns) / f64(max(o.server.ticks, 1)) / 1000
    rep.hash = match_hash(m)
    if rep.why == "" {
        switch {
        case joined != len(o.clients): rep.why = "a client did not join"
        case m.phase != .Over: rep.why = "the match did not end"
        case rep.mismatches > 0: rep.why = "a replayed battle differs from the server's"
        case rep.replays == 0: rep.why = "no battle replayed"
        case rep.rejected > 0: rep.why = "packets refused"
        case: rep.ok = true
        }
    }
    return
}

match_line :: proc(r: ^Match_Report) -> string {
    return fmt.tprintf("seat=%d winner=%d place=%d rounds=%d hp=%d/%d/%d/%d replays=%d mismatches=%d cmds=%d cmd_rtt=%.0fms msgs=%d up=%.2fkB/s down=%.2fkB/s server_tick=%.1fus",
        r.seat, r.winner, r.place, r.rounds, r.hp[0], r.hp[1], r.hp[2], r.hp[3], r.replays, r.mismatches, r.cmds, r.cmd_rtt_ms, r.msgs, r.up_bps / 1000, r.down_bps / 1000, r.step_us)
}

run_headless :: proc(seed: u64) -> bool {
    gs := ve.rng_seed_derive(seed, 0)
    a := match_run(gs, .Good, CHECK_COND)
    b := match_run(gs, .Good, CHECK_COND)
    bad := match_run(gs, .Idle, CHECK_COND)
    why := a.why
    if why == "" && !a.won { why = "the good pilot did not win" }
    if why == "" && a.hash != b.hash { why = "rerun differs" }
    if why == "" && bad.why != "" { why = fmt.tprintf("bad match: %s", bad.why) }
    if why == "" && bad.place == 1 { why = "the bad pilot won" }
    ic := input_check(seed)
    ic2 := input_check(seed)
    if why == "" && !ic.ok { why = fmt.tprintf("input check: %s", ic.why) }
    if why == "" && ic.hash != ic2.hash { why = "input check rerun differs" }
    ok := why == ""
    fmt.printfln("AUTOBATTLER seed=%d %s rtt=%.0fms loss=%.0f%% clients=2 hash=%16x rerun_match=%v bad_place=%d bad_rounds=%d input_check=win,lose games_to_win=%d wins=%d losses=%d %s%s",
        seed, match_line(&a), CHECK_COND.latency_ms * 2, CHECK_COND.loss * 100, a.hash, a.hash == b.hash, bad.place, bad.rounds, ic.games, ic.wins, ic.losses, ok ? "OK" : "FAIL ", why)
    return ok
}

run_sweep :: proc(a, b: u64) -> bool {
    wins, losses, n, broken := 0, 0, 0, 0
    first := ""
    for s in a ..= b {
        g := match_run(ve.rng_seed_derive(s, 0), .Good, CHECK_COND)
        d := match_run(ve.rng_seed_derive(s, 0), .Idle, CHECK_COND)
        if g.why != "" || d.why != "" { broken += 1; if first == "" { first = fmt.aprintf("seed %d: %s%s", s, g.why, d.why) } }
        if g.won { wins += 1 } else if first == "" { first = fmt.aprintf("seed %d: the good pilot placed %d", s, g.place) }
        if d.place != 1 { losses += 1 }
        fmt.printfln("  seed %d good %s | bad %s", s, match_line(&g), match_line(&d))
        n += 1
    }
    fmt.printfln("AUTOBATTLER sweep seeds=%d..%d good_wins=%d/%d bad_losses=%d/%d broken=%d %s", a, b, wins, n, losses, n, broken, first)
    return broken == 0 && wins == n && losses == n
}

run_bench :: proc(seed: u64) {
    for rtt in ([3]f64{50, 100, 200}) {
        for loss in ([3]f32{0, 0.05, 0.2}) {
            cond := Net_Conditions{latency_ms = rtt / 2, jitter_ms = rtt / 20, loss = loss}
            r := match_run(seed, .Good, cond)
            fmt.printfln("BENCH rtt=%.0fms loss=%.0f%% %s %s", rtt, loss * 100, match_line(&r), r.ok ? "OK" : r.why)
        }
    }
}

// --- the scripted input check ----------------------------------------------------

Check_Result :: struct {
    ok:       bool,
    why:      string,
    frames:   int,
    hash:     u64,
    wins, losses, restarts, titles, games: int,
}

Script :: struct {
    queue: [dynamic]string, // actions to press, one a frame with a blank frame between
    head:  int,
    wait:  int,
}

script_destroy :: proc(sc: ^Script) { delete(sc.queue) }

// The key presses for a command from where the cursor is.
script_plan :: proc(p: ^Session, sc: ^Script, c: Cmd) {
    clear(&sc.queue)
    sc.head = 0
    cl := me(p)
    n := roster_len(&cl.view.players[cl.me])
    switch c.kind {
    case .None:
    case .Buy: append(&sc.queue, BUY_ACTIONS[c.slot])
    case .Reroll: append(&sc.queue, "reroll")
    case .Ready: append(&sc.queue, "ready")
    case .Toggle, .Sell:
        at := p.cursor
        for at != int(c.slot) { append(&sc.queue, "cursor_right"); at = (at + 1) % n }
        append(&sc.queue, c.kind == .Toggle ? "toggle" : "sell")
    }
}

// One frame of the pilot through the bindings.
script_frame :: proc(p: ^Session, sc: ^Script, input: ^ve.InputState, skill: Skill, frame: int) {
    if frame % 2 == 1 { return } // a blank frame between presses
    if sc.head < len(sc.queue) {
        ve.input_script_hold(&p.controls, input, sc.queue[sc.head])
        sc.head += 1
        return
    }
    cl := me(p)
    if cl.me < 0 || cl.waiting || cl.view.round == 0 { return }
    sc.wait -= 1
    if sc.wait > 0 { return }
    c := bot_cmd(cl.view, cl.me, skill)
    if c.kind == .None { return }
    script_plan(p, sc, c)
    sc.wait = BOT_EVERY / 2
}

input_check :: proc(seed: u64) -> (c: Check_Result) {
    p := new(Session)
    defer free(p)
    defer session_destroy(p)
    if !session_init(p, seed, false) { c.why = "sockets"; return }
    input: ve.InputState
    sc: Script
    defer script_destroy(&sc)
    MAX :: 4_000_000
    MAX_GAMES :: 4
    stage := 0 // 0 title, 1 good game, 2 result (lost: again), 3 win result, 4 bad game, 5 result, 6 done
    menu_t := 0
    for c.frames = 0; c.frames < MAX && stage < 6; c.frames += 1 {
        ve.input_script_frame(&input)
        ve.input_script_mouse(&input, 0, 0)
        menu_t += 1
        switch stage {
        case 0: if menu_t > 3 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
        case 1: script_frame(p, &sc, &input, .Good, menu_t)
        case 4: // the bad pilot: nothing (the shop timer runs out every round)
        case 2, 3: if menu_t > 30 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
        case 5:
            if menu_t == 32 { ve.input_script_hold(&p.controls, &input, "menu_down") }
            if menu_t > 34 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
        }
        before := p.flow.state
        fr := session_update(p, &input)
        if ve.game_flow_playing(&p.flow) && p.o.tick % 60 == 0 {
            if s := match_check(p.o.server.m); s != "" { c.why = s; break }
        }
        switch {
        case stage == 0 && p.flow.state == .Play: stage, menu_t = 1, 0
        case stage == 1 && fr.ended:
            c.games += 1
            if p.flow.outcome == .Win { stage = 3 } else if c.games >= MAX_GAMES { c.why = "the good pilot never won"; stage = 6 } else { stage = 2 }
            menu_t = 0
            clear(&sc.queue)
            sc.head, sc.wait = 0, 0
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
    ve.ser_write_u64(&s, match_hash(p.o.server.m))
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

report_input :: proc(seed: u64) -> bool {
    a := input_check(seed)
    b := input_check(seed)
    ok := a.ok && a.hash == b.hash
    fmt.printfln("AUTOBATTLER input-check seed=%d frames=%d input_check=win,lose games_to_win=%d wins=%d losses=%d restarts=%d titles=%d hash=%16x rerun_match=%v %s%s",
        seed, a.frames, a.games, a.wins, a.losses, a.restarts, a.titles, a.hash, a.hash == b.hash, ok ? "OK" : "FAIL ", a.why)
    return ok
}
