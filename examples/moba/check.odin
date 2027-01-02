package moba

// The checks. A match is always the listen server and two clients over
// loopback UDP. match_run plays one headless: client 0 by a pilot of the
// given skill (Good wins, Idle stays home and loses), client 1 the bot
// teammate, the red heroes the server's bots; once, a minute in, the world
// freezes for 2.5 s while the clients stop: every client's predicted hero
// must then sit exactly where the server has it. The scripted input check
// drives a Session through the bindings (ve.input_script_*): Title -> Play
// -> the good pilot plays matches (Play again after a loss) until one is
// won -> Play again -> the bad pilot loses -> Title.

import "core:fmt"
import "core:time"
import ve "voidengine:core"

Match_Report :: struct {
    ok:           bool,
    why:          string,
    ticks:        int,
    t:            f32,
    winner:       int,
    kills:        [HEROES]int,
    deaths:       [HEROES]int,
    levels:       [HEROES]int,
    towers:       [2]int,
    joined:       int,
    corrections:  int,
    snaps:        int,
    max_err:      f32,
    mean_err:     f32,
    replays:      int,
    interp_delay: f64,
    extrap_pct:   f32,
    up_bps, down_bps: f32, // per client
    step_us:      f64,     // server tick cost
    view_us:      f64,     // client tick cost (both)
    exact:        bool,    // predicted == server after the quiet phase
    rejected:     int,
    unsent:       int,
    ents_mean:    f32,
    ents_max:     int,
    snap_max:     int,
    most_minions: int,
    hash:         u64,
}

QUIET_TICKS :: 150

// One match (or max_seconds of it). quiet_at: seconds into it for the
// exactness check (0: none).
match_run :: proc(seed: u64, skill0: Skill, cond: Net_Conditions, max_seconds: f32 = TIME_CAP + 5, quiet_at: f32 = 60) -> (rep: Match_Report) {
    o := new(Online)
    defer free(o)
    defer online_destroy(o)
    if !online_make(o, seed, false, cond, {skill0, .Bot}) { rep.why = "sockets"; return }
    w := o.server.w
    quiet := int(quiet_at * HZ)
    checked := quiet_at <= 0
    client_ns: i64
    for o.tick < int(max_seconds * HZ) && !w.over {
        if o.tick == quiet && quiet > 0 {
            w.frozen = true
            for c in o.clients { c.pilot = false }
        }
        t0 := time.tick_now()
        online_step(o, {})
        _ = t0
        if o.tick == quiet + QUIET_TICKS && quiet > 0 {
            rep.exact = true
            for c in o.clients {
                if c.cs.slot < 0 || !c.pred.have { rep.exact = false; continue }
                h := &w.heroes[c.cs.slot]
                if c.pred.pos != h.pos || c.pred.dead != !hero_alive(h) { rep.exact = false }
            }
            w.frozen = false
            for c in o.clients { c.pilot = true }
            checked = true
        }
        rep.most_minions = max(rep.most_minions, minion_count(w))
        if s := world_check(w); s != "" { rep.why = s; break }
        free_all(context.temp_allocator)
    }
    _ = client_ns
    rep.ticks, rep.t, rep.winner = o.tick, w.t, w.winner
    for &h, i in w.heroes { rep.kills[i], rep.deaths[i], rep.levels[i] = h.kills, h.deaths, h.level }
    rep.towers = {towers_standing(w, 0), towers_standing(w, 1)}
    errs, n_err: f64 = 0, 0
    n := f32(len(o.clients))
    for c in o.clients {
        if c.cs.slot >= 0 { rep.joined += 1 }
        sm := &c.cs.smooth
        rep.corrections += sm.corrections
        rep.snaps += sm.snaps
        rep.max_err = max(rep.max_err, sm.max_err)
        errs += sm.sum_err
        n_err += f64(sm.corrections)
        rep.replays += c.cs.predict.replays
        rep.interp_delay += c.cs.clock.delay / f64(n)
        if c.cs.stats.samples > 0 { rep.extrap_pct += 100 * f32(c.cs.stats.extrapolated) / f32(c.cs.stats.samples) / n }
        st := ve.net_udp_stats(&c.cs.host, c.cs.conn)
        secs := f32(max(c.ticks - c.first_tick, 1)) / HZ
        rep.up_bps += f32(st.bytes_sent) / secs / n
        rep.down_bps += f32(st.bytes_recv) / secs / n
        r := c.cs.host.rejects
        rep.rejected += r.bad_tag + r.replay + r.bad_token
    }
    if n_err > 0 { rep.mean_err = f32(errs / n_err) }
    s := &o.server
    rep.step_us = f64(s.step_ns) / f64(max(s.ticks, 1)) / 1000
    rep.unsent = s.unsent
    rep.ents_mean = f32(s.ent_sum) / f32(max(s.snaps, 1))
    rep.ents_max, rep.snap_max = s.ent_max, s.snap_max
    rep.hash = world_hash(w)
    if rep.why == "" {
        switch {
        case rep.joined != len(o.clients): rep.why = fmt.tprintf("%d of %d clients joined", rep.joined, len(o.clients))
        case !checked: rep.why = "the match ended before the quiet phase"
        case quiet > 0 && !rep.exact: rep.why = "a prediction differs from the server after the quiet phase"
        case rep.rejected > 0: rep.why = "packets refused"
        case rep.unsent > 0: rep.why = "a snapshot was over the size limit"
        case max_seconds > TIME_CAP && !w.over: rep.why = "the match did not end"
        case: rep.ok = true
        }
    }
    return
}

match_line :: proc(r: ^Match_Report) -> string {
    return fmt.tprintf("winner=%s time=%d:%02d kills=%d/%d/%d/%d levels=%d/%d/%d/%d towers=%d/%d most_minions=%d",
        r.winner == 0 ? "blue" : (r.winner == 1 ? "red" : "none"), int(r.t) / 60, int(r.t) % 60,
        r.kills[0], r.kills[1], r.kills[2], r.kills[3], r.levels[0], r.levels[1], r.levels[2], r.levels[3], r.towers[0], r.towers[1], r.most_minions)
}

net_line :: proc(r: ^Match_Report, cond: Net_Conditions) -> string {
    return fmt.tprintf("rtt=%.0fms loss=%.0f%% clients=2 corrections=%d snaps=%d err_mean=%.3f err_max=%.3f replays=%d interp=%.0fms extrap=%.1f%% up=%.1fkB/s down=%.1fkB/s ents=%.1f/%d snap_max=%dB server_tick=%.0fus exact=%v",
        cond.latency_ms * 2, cond.loss * 100, r.corrections, r.snaps, r.mean_err, r.max_err, r.replays, r.interp_delay * 1000, r.extrap_pct,
        r.up_bps / 1000, r.down_bps / 1000, r.ents_mean, r.ents_max, r.snap_max, r.step_us, r.exact)
}

CHECK_COND :: Net_Conditions{latency_ms = 40, jitter_ms = 6, loss = 0.05}

// --seed N: the good match (won, rerun identical), the bad one (lost), the
// scripted input check twice.
run_headless :: proc(seed: u64) -> bool {
    gs := ve.rng_seed_derive(seed, 0)
    a := match_run(gs, .Good, CHECK_COND)
    b := match_run(gs, .Good, CHECK_COND)
    bad := match_run(gs, .Idle, CHECK_COND, quiet_at = 0)
    why := a.why
    if why == "" && a.winner != 0 { why = "the good pilot lost" }
    if why == "" && a.hash != b.hash { why = "rerun differs" }
    if why == "" && bad.why != "" { why = fmt.tprintf("bad match: %s", bad.why) }
    if why == "" && bad.winner != 1 { why = "the bad pilot won" }
    ic := input_check(seed)
    ic2 := input_check(seed)
    if why == "" && !ic.ok { why = fmt.tprintf("input check: %s", ic.why) }
    if why == "" && ic.hash != ic2.hash { why = "input check rerun differs" }
    ok := why == ""
    fmt.printfln("MOBA seed=%d %s %s hash=%16x rerun_match=%v bad=%s bad_time=%d:%02d input_check=win,lose games_to_win=%d wins=%d losses=%d %s%s",
        seed, match_line(&a), net_line(&a, CHECK_COND), a.hash, a.hash == b.hash, bad.winner == 1 ? "lost" : "won", int(bad.t) / 60, int(bad.t) % 60,
        ic.games, ic.wins, ic.losses, ok ? "OK" : "FAIL ", why)
    return ok
}

// --sweep A B: the good and the bad pilot over seeds A..B.
run_sweep :: proc(a, b: u64) -> bool {
    wins, losses, n, broken := 0, 0, 0, 0
    first := ""
    for s in a ..= b {
        g := match_run(ve.rng_seed_derive(s, 0), .Good, CHECK_COND)
        d := match_run(ve.rng_seed_derive(s, 0), .Idle, CHECK_COND, quiet_at = 0)
        if g.why != "" || d.why != "" { broken += 1; if first == "" { first = fmt.aprintf("seed %d: %s%s", s, g.why, d.why) } }
        if g.winner == 0 { wins += 1 } else if first == "" { first = fmt.aprintf("seed %d: the good pilot lost (%s)", s, match_line(&g)) }
        if d.winner == 1 { losses += 1 }
        fmt.printfln("  seed %d good %s | bad %s", s, match_line(&g), match_line(&d))
        n += 1
    }
    fmt.printfln("MOBA sweep seeds=%d..%d good_wins=%d/%d bad_losses=%d/%d broken=%d %s", a, b, wins, n, losses, n, broken, first)
    return broken == 0 && wins == n && losses == n
}

// --bench: prediction, interpolation and bandwidth at 50 / 100 / 200 ms RTT
// and 0 / 5 / 20 % loss (two clients, 60 s of a match each).
run_bench :: proc(seed: u64) {
    for rtt in ([3]f64{50, 100, 200}) {
        for loss in ([3]f32{0, 0.05, 0.2}) {
            cond := Net_Conditions{latency_ms = rtt / 2, jitter_ms = rtt / 20, loss = loss}
            r := match_run(seed, .Good, cond, 60, 50)
            fmt.printfln("BENCH %s %s", net_line(&r, cond), r.ok ? "OK" : r.why)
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

script_input :: proc(p: ^Session, input: ^ve.InputState, in_: Hero_Input) {
    T :: f32(0.38)
    if in_.move.x < -T { ve.input_script_hold(&p.controls, input, "move_left") }
    if in_.move.x > T { ve.input_script_hold(&p.controls, input, "move_right") }
    if in_.move.y < -T { ve.input_script_hold(&p.controls, input, "move_up") }
    if in_.move.y > T { ve.input_script_hold(&p.controls, input, "move_down") }
    if in_.attack { ve.input_script_hold(&p.controls, input, "attack") }
    for a, k in ABILITY_ACTIONS { if in_.ability[k] { ve.input_script_hold(&p.controls, input, a) } }
}

input_check :: proc(seed: u64) -> (c: Check_Result) {
    p := new(Session)
    defer free(p)
    defer session_destroy(p)
    if !session_init(p, seed, false) { c.why = "sockets"; return }
    input: ve.InputState
    br: Brain
    MAX :: 4_000_000
    MAX_GAMES :: 4
    stage := 0 // 0 title, 1 good game, 2 result (lost: again), 3 win result, 4 bad game, 5 result, 6 done
    menu_t := 0
    for c.frames = 0; c.frames < MAX && stage < 6; c.frames += 1 {
        ve.input_script_frame(&input)
        ve.input_script_mouse(&input, 0, 0)
        menu_t += 1
        v := view(p)
        switch stage {
        case 0: if menu_t > 3 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") }
        case 1: if v.me >= 0 { script_input(p, &input, brain_input(v, v.me, &br, .Good)) }
        case 4: // the bad pilot: nothing
        case 2, 3: if menu_t > 30 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") } // Play again
        case 5:
            if menu_t == 32 { ve.input_script_hold(&p.controls, &input, "menu_down") }
            if menu_t > 34 && menu_t % 2 == 0 { ve.input_script_hold(&p.controls, &input, "menu_confirm") } // Title
        }
        before := p.flow.state
        fr := session_update(p, &input)
        if ve.game_flow_playing(&p.flow) && p.o.tick % 60 == 0 {
            if s := world_check(p.o.server.w); s != "" { c.why = s; break }
        }
        switch {
        case stage == 0 && p.flow.state == .Play: stage, menu_t = 1, 0
        case stage == 1 && fr.ended:
            c.games += 1
            if p.flow.outcome == .Win { stage = 3 } else if c.games >= MAX_GAMES { c.why = "the good pilot never won"; stage = 6 } else { stage = 2 }
            menu_t = 0
            br = {}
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
    ve.ser_write_u64(&s, world_hash(p.o.server.w))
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
    fmt.printfln("MOBA input-check seed=%d frames=%d input_check=win,lose games_to_win=%d wins=%d losses=%d restarts=%d titles=%d hash=%16x rerun_match=%v %s%s",
        seed, a.frames, a.games, a.wins, a.losses, a.restarts, a.titles, a.hash, a.hash == b.hash, ok ? "OK" : "FAIL ", a.why)
    return ok
}
