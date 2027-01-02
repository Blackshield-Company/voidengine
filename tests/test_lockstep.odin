package voidengine_test

// The lockstep session (lockstep.odin) with two headless peers over real
// loopback UDP (30 ms each way, 10 % loss under the reliable channel): the
// host runs in peer A's process, peer B connects to it. Same commands give
// the same state hash on both every turn; a state changed on one peer is
// reported with the turn and the peer; a peer that drops is given empty
// commands, comes back from the initial state, gets the turn log, catches up
// and ends hash-identical, its new commands counted again.

import "core:net"
import "core:testing"
import engine "../src/core"
import testutil "./testutil"

@(private="file")
Toy :: struct {
    acc:   [4]u64,
    rng:   engine.Rng,
    ticks: u64,
    cmds_seen: [4]int,
}

@(private="file")
toy_apply :: proc(user: rawptr, turn: i64, cmds: [][]u8) {
    s := (^Toy)(user)
    for blob, p in cmds {
        pos := 0
        for {
            c, ok := engine.lockstep_next_command(blob, &pos)
            if !ok { break }
            for b in c { s.acc[p] = s.acc[p] * 31 + u64(b) + u64(turn) }
            s.cmds_seen[p] += 1
        }
    }
}

@(private="file")
toy_tick :: proc(user: rawptr) {
    s := (^Toy)(user)
    s.ticks += 1
    s.acc[3] ~= engine.rng_next(&s.rng) + s.acc[0] + s.acc[1] * 3
}

@(private="file")
toy_hash :: proc(user: rawptr) -> u64 {
    s := (^Toy)(user)
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    for v in s.acc { engine.ser_write_u64(&w, v) }
    engine.ser_write_u64(&w, s.ticks)
    return engine.ser_hash(w.buf[:])
}

@(private="file")
Net :: struct {
    host:      engine.Lockstep_Host,
    ah, bh:    engine.Net_Udp_Host,
    conns:     [2]int, // on ah: player -> conn
    bconn:     int,
    pa, pb:    engine.Lockstep_Peer,
    ta, tb:    Toy,
    gen_a, gen_b: engine.Rng,
    now:       i64,
    b_alive:   bool,
}

@(private="file")
net_open :: proc(t: ^testing.T, n: ^Net) {
    engine.lockstep_host_init(&n.host, 2, 3, 300)
    if !engine.net_udp_open(&n.ah, 0, true) { testing.fail_now(t, "host socket") }
    engine.net_udp_simulate(&n.ah, 30, 5, 0.1, 1)
    n.conns = {-1, -1}
    n.ta = {rng = engine.rng_make(5)}
    n.gen_a = engine.rng_make(100)
    engine.lockstep_peer_init(&n.pa, 2, 0, 3, 6, {user = &n.ta, apply = toy_apply, tick = toy_tick, hash = toy_hash})
    b_start(t, n, false)
}

@(private="file")
b_start :: proc(t: ^testing.T, n: ^Net, rejoin: bool) {
    if !engine.net_udp_open(&n.bh, 0, false) { testing.fail_now(t, "peer socket") }
    engine.net_udp_simulate(&n.bh, 30, 5, 0.1, rejoin ? 3 : 2)
    n.bconn = engine.net_udp_connect(&n.bh, {net.IP4_Loopback, n.ah.port})
    n.tb = {rng = engine.rng_make(5)}
    n.gen_b = engine.rng_make(rejoin ? 300 : 200)
    engine.lockstep_peer_init(&n.pb, 2, 1, 3, 6, {user = &n.tb, apply = toy_apply, tick = toy_tick, hash = toy_hash})
    if rejoin { engine.lockstep_peer_join(&n.pb) }
    n.b_alive = true
}

@(private="file")
b_drop :: proc(n: ^Net) {
    engine.net_udp_close(&n.bh)
    engine.lockstep_peer_destroy(&n.pb)
    n.b_alive = false
}

@(private="file")
net_close :: proc(n: ^Net) {
    if n.b_alive { b_drop(n) }
    engine.net_udp_close(&n.ah)
    engine.lockstep_peer_destroy(&n.pa)
    engine.lockstep_host_destroy(&n.host)
}

// One 60 Hz tick of both processes. `run` lets the peers simulate.
@(private="file")
step :: proc(n: ^Net, run: bool) {
    n.now += 1000 / 60
    testutil.loopback_settle()
    for ev in engine.net_udp_poll(&n.ah, n.now) {
        switch ev.kind {
        case .Connected: n.conns[1] = ev.conn
        case .Message: engine.lockstep_host_receive(&n.host, 1, ev.data, n.now)
        case .Disconnected:
            n.conns[1] = -1
            engine.lockstep_host_drop(&n.host, 1)
        case .Punched, .Punch_Failed:
        }
    }
    for m in n.pa.out { engine.lockstep_host_receive(&n.host, 0, m, n.now); delete(m) }
    clear(&n.pa.out)
    if run { engine.lockstep_host_update(&n.host, n.now) }
    engine.lockstep_host_flush_udp(&n.host, &n.ah, n.conns[:], &n.pa, 0)
    if n.b_alive {
        testutil.loopback_settle()
        for ev in engine.net_udp_poll(&n.bh, n.now) {
            if ev.kind == .Message { engine.lockstep_peer_receive(&n.pb, ev.data) }
        }
    }
    if !run { return }
    // each peer orders something now and then
    if engine.rng_chance(&n.gen_a, 0.2) { c := [2]u8{u8(engine.rng_next(&n.gen_a)), 1}; engine.lockstep_peer_command(&n.pa, c[:]) }
    engine.lockstep_peer_tick(&n.pa, n.now)
    if n.b_alive {
        if engine.rng_chance(&n.gen_b, 0.2) { c := [2]u8{u8(engine.rng_next(&n.gen_b)), 2}; engine.lockstep_peer_command(&n.pb, c[:]) }
        if n.pb.joined && engine.lockstep_peer_backlog(&n.pb) > 4 { engine.lockstep_peer_catch_up(&n.pb, n.now, keep = 2) }
        engine.lockstep_peer_tick(&n.pb, n.now)
        engine.lockstep_peer_flush_udp(&n.pb, &n.bh, n.bconn)
    }
}

@(private="file")
connect :: proc(t: ^testing.T, n: ^Net) {
    for _ in 0 ..< 100 {
        step(n, false)
        if n.conns[1] >= 0 && engine.net_udp_connected(&n.bh, n.bconn) { return }
    }
    testing.fail_now(t, "peer B did not connect")
}

@(test)
test_lockstep_same_hashes :: proc(t: ^testing.T) {
    n := new(Net)
    defer free(n)
    net_open(t, n)
    defer net_close(n)
    connect(t, n)
    for _ in 0 ..< 600 { step(n, true) }
    common := min(len(n.pa.hashes), len(n.pb.hashes))
    testing.expectf(t, common > 80, "both ran (%d turns in common)", common)
    for i in 0 ..< common { if n.pa.hashes[i] != n.pb.hashes[i] { testing.fail_now(t, "hashes differ") } }
    testing.expect(t, !n.pa.desync.found && !n.pb.desync.found && len(n.host.desyncs) == 0, "no desync reported")
    testing.expect(t, n.ta.cmds_seen[0] > 20 && n.ta.cmds_seen[1] > 20, "both players' commands executed")
    testing.expect(t, abs(n.ta.cmds_seen[1] - n.tb.cmds_seen[1]) < 15, "B saw what A saw, give or take the turns between them")
    lat := engine.lockstep_peer_input_latency_ms(&n.pb)
    testing.expectf(t, lat > 60 && lat < 400, "input latency %v ms (3 turns of 100 ms hide the round trip)", lat)
    testing.expectf(t, n.pb.stalls < 150, "stalls under a quarter of the ticks at 10 %% loss (%d)", n.pb.stalls)
}

@(test)
test_lockstep_desync_detected :: proc(t: ^testing.T) {
    n := new(Net)
    defer free(n)
    net_open(t, n)
    defer net_close(n)
    connect(t, n)
    corrupted := i64(-1)
    for _ in 0 ..< 400 {
        step(n, true)
        if corrupted < 0 && n.pb.turn == 20 && n.pb.tick_in_turn == 0 {
            n.tb.acc[2] += 1 // a bug on peer B only
            corrupted = n.pb.turn
        }
    }
    testing.expect(t, corrupted == 20, "B was changed at turn 20")
    testing.expect(t, len(n.host.desyncs) > 0, "the host found the desync")
    if len(n.host.desyncs) == 0 { return }
    d := n.host.desyncs[0]
    testing.expect_value(t, d.player, 1)
    testing.expectf(t, d.turn == 20, "first divergent turn %d", d.turn)
    testing.expect(t, n.pa.desync.found && n.pb.desync.found, "both peers were told")
    testing.expect_value(t, n.pb.desync.turn, i64(20))
}

@(test)
test_lockstep_rejoin :: proc(t: ^testing.T) {
    n := new(Net)
    defer free(n)
    net_open(t, n)
    defer net_close(n)
    connect(t, n)
    for _ in 0 ..< 240 { step(n, true) }
    before := n.pb.turn
    engine.net_udp_disconnect(&n.bh, n.bconn)
    engine.net_udp_poll(&n.bh, n.now)
    b_drop(n)
    for _ in 0 ..< 180 { step(n, true) } // A plays on alone
    testing.expect(t, n.host.late_turns <= 3, "a dropped player does not hold the turns up")
    a_alone := n.pa.turn
    testing.expect(t, a_alone > before + 20, "A kept going while B was away")
    seen_b := n.ta.cmds_seen[1]
    b_start(t, n, true)
    connect(t, n)
    for _ in 0 ..< 360 { step(n, true) }
    testing.expectf(t, n.pb.caught_up > 20, "B caught up from the log (%d turns)", n.pb.caught_up)
    testing.expectf(t, n.pb.turn > a_alone, "B is playing live again (turn %d)", n.pb.turn)
    common := min(len(n.pa.hashes), len(n.pb.hashes))
    testing.expect(t, i64(common) > a_alone, "B re-ran every turn")
    for i in 0 ..< common {
        if n.pa.hashes[i] != n.pb.hashes[i] { testing.expectf(t, false, "turn %d differs after the rejoin", i); break }
    }
    testing.expect(t, n.ta.cmds_seen[1] > seen_b, "B's new commands count again")
    testing.expect(t, len(n.host.desyncs) == 0 && !n.pb.desync.found, "no desync")
}
