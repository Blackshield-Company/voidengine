package rts_skirmish

// Online play: the skirmish in lockstep (the engine's lockstep.odin) over
// sealed-free UDP on 127.0.0.1. Two peers each run the whole World; only
// orders travel. Peer A (this window: the blue army) holds the lockstep host;
// peer B commands the red army (a bot peer here, with the commander's own
// utility choices turned into orders) and connects to A's host over UDP with
// simulated latency, jitter and loss.
//
//   an order: encoded (kind, point, target, the unit ids) and queued for the
//             turn `delay` turns ahead (LS_DELAY x 100 ms hides the round trip)
//   a turn:   one 10 Hz tick; the host bundles each turn's orders of both
//             peers and sends the bundle to both; a peer runs the turn when
//             its bundle is here, else it stalls (waits)
//   hashes:   each peer sends the world's hash every turn; the host compares
//             them and reports the first turn that differs and the peer
//             (the overlay shows it; --desync-at TURN changes peer B's world
//             on purpose to show the detector)
//
// Late orders slide into the next open turn (the host waits LS_WAIT_MS for a
// peer, then bundles without it); the result is the same on both peers.

import "core:fmt"
import "core:math/linalg"
import "core:net"
import "core:slice"
import "core:time"
import ve "voidengine:core"

START_ONLINE :: false // the rtsonline kind (tools/new-game.sh) sets this: the window, shots and checks play online

LS_DELAY :: 2      // turns of input delay (200 ms)
LS_TURN_TICKS :: 1 // ticks a turn (one 10 Hz tick)
LS_WAIT_MS :: 300  // the host waits this long for a late peer

Net_Conditions :: struct {
    latency_ms, jitter_ms: f64, // one way
    loss:                  f32,
}
NET_DEFAULT :: Net_Conditions{latency_ms = 30, jitter_ms = 4, loss = 0.02}

// Set by main.odin from the command line.
want_online := START_ONLINE
net_cond := NET_DEFAULT
net_stats_on := false
desync_at := i64(-1) // --desync-at TURN

// --- orders on the wire ------------------------------------------------------

order_encode :: proc(ids: []u32, cmd: Cmd) -> []u8 {
    w: ve.Ser_Writer
    ve.ser_write_u8(&w, u8(cmd.kind))
    ve.ser_write_f32(&w, cmd.point.x)
    ve.ser_write_f32(&w, cmd.point.y)
    ve.ser_write_u32(&w, cmd.target)
    ve.ser_write_uvar(&w, u64(len(ids)))
    for id in ids { ve.ser_write_uvar(&w, u64(id)) }
    return w.buf[:]
}

order_apply :: proc(w: ^World, team: int, blob: []u8) {
    r := ve.ser_reader(blob)
    cmd: Cmd
    cmd.kind = Cmd_Kind(ve.ser_read_u8(&r))
    cmd.point = {ve.ser_read_f32(&r), ve.ser_read_f32(&r)}
    cmd.target = ve.ser_read_u32(&r)
    n := int(ve.ser_read_uvar(&r))
    if r.err || n > 4 * MAX_UNITS || cmd.kind > .Attack_Base { return }
    ids := make([]u32, n, context.temp_allocator)
    for &id in ids { id = u32(ve.ser_read_uvar(&r)) }
    if r.err { return }
    give_order(w, ids, cmd, team)
}

// --- the lockstep callbacks (user: the peer's World) -------------------------

ls_apply :: proc(user: rawptr, turn: i64, cmds: [][]u8) {
    w := (^World)(user)
    for blob, p in cmds {
        pos := 0
        for {
            c, ok := ve.lockstep_next_command(blob, &pos)
            if !ok { break }
            order_apply(w, p, c)
        }
    }
}

ls_tick :: proc(user: rawptr) { step((^World)(user)) }
ls_hash :: proc(user: rawptr) -> u64 { return world_hash((^World)(user)) }

// --- a commander that gives orders (a bot peer) ------------------------------

Brain :: struct {
    team:  int,
    order: Order,
    tick:  int, // the world tick it last thought
    given: int,
}

// Every 2 s: the commander's choice (commander_choice), turned into orders:
// Attack -> everyone not yet on it attack-moves to the enemy HQ; Defend /
// Regroup -> everyone idle or far moves to the spot before the HQ.
brain_orders :: proc(b: ^Brain, w: ^World, out: ^ve.Lockstep_Peer) {
    if w.tick % 20 != 1 || w.tick == b.tick { return }
    b.tick = w.tick
    ti := b.team
    pick := commander_choice(w, ti, b.order)
    changed := pick != b.order
    b.order = pick
    t := &w.teams[ti]
    goal := center(t.base + {ti == 0 ? (pick == .Defend ? 5 : 10) : (pick == .Defend ? -5 : -10), 0})
    ids := make([dynamic]u32, context.temp_allocator)
    for u, i in w.units {
        if int(u.team) != ti { continue }
        switch pick {
        case .Attack: if u.cmd.kind != .Attack_Base { append(&ids, u.id) }
        case .Defend, .Regroup: if changed || (u.cmd.kind == .None && linalg.length(w.crowd.agents[i].pos - goal) > 6) { append(&ids, u.id) }
        }
    }
    if len(ids) == 0 { return }
    slice.sort(ids[:])
    cmd := pick == .Attack ? Cmd{kind = .Attack_Base, point = center(w.teams[1 - ti].base)} : Cmd{kind = .Move, point = goal}
    blob := order_encode(ids[:], cmd)
    defer delete(blob)
    ve.lockstep_peer_command(out, blob)
    b.given += 1
}

// --- the session ---------------------------------------------------------------

Rts_Online :: struct {
    host:      ve.Lockstep_Host,
    ah, bh:    ve.Net_Udp_Host, // A's (the host's) socket, B's
    conns:     [2]int,          // on ah: player -> connection
    bconn:     int,
    pa, pb:    ve.Lockstep_Peer,
    wa:        ^World,          // A's world (the session's)
    wb:        World,           // B's own copy
    brain_b:   Brain,
    brain_a:   Brain,           // headless check: A is a bot too
    a_bot:     bool,
    now_f:     f64,
    now:       i64,
    corrupted: bool,
    cond:      Net_Conditions,
    seed:      u64,
    tick_ns:   i64, // time in the peers' ticks (both worlds)
    tick_n:    int,
}

rts_online_open :: proc(o: ^Rts_Online, wa: ^World, seed: u64, cond: Net_Conditions) -> bool {
    o.wa, o.seed, o.cond = wa, seed, cond
    wa.player1 = true
    ve.lockstep_host_init(&o.host, 2, LS_DELAY, LS_WAIT_MS)
    o.conns = {-1, -1}
    if !ve.net_udp_open(&o.ah, 0, true) { return false }
    if !ve.net_udp_open(&o.bh, 0, false) { return false }
    if cond.latency_ms > 0 || cond.loss > 0 {
        ve.net_udp_simulate(&o.ah, cond.latency_ms, cond.jitter_ms, cond.loss, seed * 7 + 1)
        ve.net_udp_simulate(&o.bh, cond.latency_ms, cond.jitter_ms, cond.loss, seed * 7 + 2)
    }
    o.bconn = ve.net_udp_connect(&o.bh, {net.IP4_Loopback, o.ah.port})
    ve.lockstep_peer_init(&o.pa, 2, 0, LS_DELAY, LS_TURN_TICKS, {user = wa, apply = ls_apply, tick = ls_tick, hash = ls_hash})
    o.wb = world_make(seed, true)
    o.wb.player1 = true
    ve.lockstep_peer_init(&o.pb, 2, 1, LS_DELAY, LS_TURN_TICKS, {user = &o.wb, apply = ls_apply, tick = ls_tick, hash = ls_hash})
    o.brain_b = {team = 1, order = .Defend}
    o.brain_a = {team = 0, order = .Defend}
    return true
}

rts_online_close :: proc(o: ^Rts_Online) {
    ve.net_udp_close(&o.bh)
    ve.net_udp_close(&o.ah)
    ve.lockstep_peer_destroy(&o.pa)
    ve.lockstep_peer_destroy(&o.pb)
    ve.lockstep_host_destroy(&o.host)
    world_destroy(&o.wb)
}

// A new round on a new world: everything starts over (new sockets, so
// nothing of the old round is in flight).
rts_online_restart :: proc(o: ^Rts_Online, wa: ^World, seed: u64) {
    a_bot := o.a_bot
    cond := o.cond
    rts_online_close(o)
    o^ = {}
    o.a_bot = a_bot
    rts_online_open(o, wa, seed, cond)
}

rts_online_connected :: proc(o: ^Rts_Online) -> bool { return o.conns[1] >= 0 && ve.net_udp_connected(&o.bh, o.bconn) }

// The network side of one frame: the host takes what arrived, bundles,
// sends; B takes what arrived.
rts_online_pump :: proc(o: ^Rts_Online) {
    for ev in ve.net_udp_poll(&o.ah, o.now) {
        switch ev.kind {
        case .Connected: o.conns[1] = ev.conn
        case .Message: ve.lockstep_host_receive(&o.host, 1, ev.data, o.now)
        case .Disconnected:
            o.conns[1] = -1
            ve.lockstep_host_drop(&o.host, 1)
        case .Punched, .Punch_Failed:
        }
    }
    for m in o.pa.out { ve.lockstep_host_receive(&o.host, 0, m, o.now); delete(m) }
    clear(&o.pa.out)
    if rts_online_connected(o) { ve.lockstep_host_update(&o.host, o.now) }
    ve.lockstep_host_flush_udp(&o.host, &o.ah, o.conns[:], &o.pa, 0)
    for ev in ve.net_udp_poll(&o.bh, o.now) {
        if ev.kind == .Message { ve.lockstep_peer_receive(&o.pb, ev.data) }
    }
}

// The clock advances by dt (seconds).
rts_online_advance :: proc(o: ^Rts_Online, dt: f32) {
    o.now_f += f64(dt) * 1000
    o.now = i64(o.now_f)
}

// One 10 Hz tick of both peers (each runs if its turn is here). True when
// A's world stepped (false: it waits for the turn: a stall).
rts_online_tick :: proc(o: ^Rts_Online) -> bool {
    if !rts_online_connected(o) { return false }
    t0 := time.tick_now()
    defer { o.tick_ns += i64(time.tick_since(t0)); o.tick_n += 1 }
    brain_orders(&o.brain_b, &o.wb, &o.pb)
    if o.a_bot { brain_orders(&o.brain_a, o.wa, &o.pa) }
    ran := ve.lockstep_peer_tick(&o.pa, o.now)
    if desync_at >= 0 && !o.corrupted && o.pb.turn == desync_at && o.pb.tick_in_turn == 0 {
        o.wb.teams[1].base_hp -= 7 // a bug on peer B only: the detector must find this turn and this peer
        o.corrupted = true
    }
    ve.lockstep_peer_tick(&o.pb, o.now)
    ve.lockstep_peer_flush_udp(&o.pb, &o.bh, o.bconn)
    return ran
}

// Local orders (player_apply) go through the lockstep queue.
rts_online_order :: proc(o: ^Rts_Online, ids: []u32, cmd: Cmd) {
    blob := order_encode(ids, cmd)
    defer delete(blob)
    ve.lockstep_peer_command(&o.pa, blob)
}

rts_online_overlay :: proc(o: ^Rts_Online) -> ve.Lockstep_Overlay_Info {
    rtt: f32
    if o.conns[1] >= 0 { rtt = ve.net_udp_stats(&o.ah, o.conns[1]).rtt_ms }
    n := ve.lockstep_overlay_info(&o.pa, rtt)
    if len(o.host.desyncs) > 0 { n.desync = o.host.desyncs[0] }
    return n
}

// --- the headless online check ----------------------------------------------

Lockstep_Report :: struct {
    ok:          bool,
    why:         string,
    turns:       int, // turns both peers ran
    same:        bool,
    winner_a, winner_b: int,
    orders:      [2]int,
    latency_ms:  f64,
    turn_ms:     f64,
    stalls:      [2]int,
    late_turns:  int,
    desync:      ve.Lockstep_Desync,
    tick_us:     f64, // both worlds' tick, per 10 Hz tick
    bytes:       int, // UDP bytes both ways
    seconds:     f32,
    hash:        u64,
}

// Two bot peers (A's brain on the blue army, B's on the red) over loopback
// UDP for `seconds` of play (or to a winner).
lockstep_run :: proc(seed: u64, seconds: f32, cond: Net_Conditions, corrupt_at: i64 = -1) -> (rep: Lockstep_Report) {
    wa := new(World)
    defer free(wa)
    wa^ = world_make(seed, true)
    defer world_destroy(wa)
    o := new(Rts_Online)
    defer free(o)
    saved := desync_at
    desync_at = corrupt_at
    defer desync_at = saved
    if !rts_online_open(o, wa, seed, cond) { rep.why = "sockets"; return }
    defer rts_online_close(o)
    o.a_bot = true
    acc := f32(0)
    for frame := 0; frame < int(seconds * 60) + 600; frame += 1 {
        rts_online_advance(o, 1.0 / 60)
        rts_online_pump(o)
        acc += 1.0 / 60
        for acc >= DT {
            if !rts_online_tick(o) { acc = min(acc, DT); break }
            acc -= DT
        }
        rts_online_pump(o)
        free_all(context.temp_allocator)
        if wa.t >= seconds || (wa.winner >= 0 && o.wb.winner >= 0) { break }
    }
    common := min(len(o.pa.hashes), len(o.pb.hashes))
    rep.turns = common
    rep.same = common > 0
    for i in 0 ..< common { if o.pa.hashes[i] != o.pb.hashes[i] { rep.same = false; break } }
    rep.winner_a, rep.winner_b = wa.winner, o.wb.winner
    rep.orders = {o.brain_a.given, o.brain_b.given}
    rep.latency_ms = (ve.lockstep_peer_input_latency_ms(&o.pa) + ve.lockstep_peer_input_latency_ms(&o.pb)) / 2
    rep.turn_ms = ve.lockstep_peer_turn_ms(&o.pa)
    rep.stalls = {o.pa.stalls, o.pb.stalls}
    rep.late_turns = o.host.late_turns
    if len(o.host.desyncs) > 0 { rep.desync = o.host.desyncs[0] }
    rep.tick_us = f64(o.tick_ns) / f64(max(o.tick_n, 1)) / 1000
    rep.bytes = o.ah.bytes_sent + o.bh.bytes_sent
    rep.seconds = wa.t
    rep.hash = world_hash(wa)
    switch {
    case common < int(seconds * 10) / 2 && wa.winner < 0: rep.why = fmt.tprintf("only %d turns ran", common)
    case corrupt_at < 0 && !rep.same: rep.why = "the peers' hashes differ"
    case corrupt_at < 0 && rep.desync.found: rep.why = "a desync was reported"
    case corrupt_at >= 0 && (!rep.desync.found || rep.desync.turn != corrupt_at || rep.desync.player != 1):
        rep.why = fmt.tprintf("the desync at turn %d on peer 1 was reported as %v", corrupt_at, rep.desync)
    case rep.orders[0] == 0 || rep.orders[1] == 0: rep.why = "a peer gave no orders"
    case: rep.ok = true
    }
    return
}

// --online --seed N: two bot peers at 60 ms RTT, 2 % loss for 120 s (twice:
// hash-identical), then a run with peer B's world changed at turn 150 (the
// host must name turn 150 and peer 1). Prints one LOCKSTEP line.
lockstep_check :: proc(seed: u64) -> bool {
    cond := Net_Conditions{latency_ms = 30, jitter_ms = 4, loss = 0.02}
    a := lockstep_run(seed, 120, cond)
    b := lockstep_run(seed, 120, cond)
    d := lockstep_run(seed, 30, cond, 150)
    why := a.why
    if why == "" && a.hash != b.hash { why = "rerun differs" }
    if why == "" { why = d.why }
    ok := why == ""
    fmt.printfln("LOCKSTEP seed=%d rtt=%.0fms loss=%.0f%% turns=%d same_hashes=%v winner=%d/%d orders=%d/%d delay=%d turn=%.0fms input_latency=%.0fms stalls=%d/%d late_turns=%d tick=%.0fus kB=%.1f hash=%x rerun_match=%v desync_test=turn %d peer %d %s%s",
        seed, cond.latency_ms * 2, cond.loss * 100, a.turns, a.same, a.winner_a, a.winner_b, a.orders[0], a.orders[1], LS_DELAY, a.turn_ms, a.latency_ms,
        a.stalls[0], a.stalls[1], a.late_turns, a.tick_us, f32(a.bytes) / 1000, a.hash, a.hash == b.hash, d.desync.turn, d.desync.player, ok ? "OK" : "FAIL ", why)
    return ok
}

// --online --bench: turn time, input latency and stalls at 50 / 100 / 200 ms RTT and 0 / 5 / 20 % loss.
lockstep_bench :: proc(seed: u64) {
    for rtt in ([3]f64{50, 100, 200}) {
        for loss in ([3]f32{0, 0.05, 0.2}) {
            cond := Net_Conditions{latency_ms = rtt / 2, jitter_ms = rtt / 20, loss = loss}
            r := lockstep_run(seed, 60, cond)
            fmt.printfln("BENCH rtt=%.0fms loss=%.0f%% turns=%d same=%v turn=%.0fms input_latency=%.0fms stalls=%d/%d late_turns=%d tick=%.0fus kB/s=%.2f %s",
                rtt, loss * 100, r.turns, r.same, r.turn_ms, r.latency_ms, r.stalls[0], r.stalls[1], r.late_turns, r.tick_us, f32(r.bytes) / 1000 / max(r.seconds, 1), r.ok ? "OK" : r.why)
        }
    }
}
