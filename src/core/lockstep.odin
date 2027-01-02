package voidengine

// ============================================================================
// Lockstep session (genre Phase 7, docs/ONLINE.md): deterministic
// simulations (RTS, auto battler, any sim_replay.odin-contract game) run
// in step on every peer by exchanging only commands, in turns of
// `turn_ticks` simulation ticks.
//
// Host-bundled: peers send their commands for turn T + delay to one host
// (inside a peer's process, the lobby or a tool); the host bundles each turn
// once it has every present player's commands for it, or after `wait_ms`
// without a late one (whose commands then go into the next open turn), and
// sends the bundle to everyone. A peer executes only bundled turns, so all
// peers execute the same commands even when someone drops: the host gives an
// absent player empty commands, and nobody can disagree about it.
//
//   input delay   commands for turn T are sent when turn T - delay executes,
//                 so `delay` turns hide the round trip to the host.
//   desync        peers send a hash of their state every `hash_every` turns;
//                 the host compares them and reports (turn, peer, expected,
//                 got) to everyone: the expected hash is the majority's (on a
//                 tie, the lowest player's).
//   rejoin        a peer that comes back starts from the initial state and
//                 asks the host to join; the host sends the whole turn log
//                 (the commands of every turn so far) and counts the peer in
//                 from `delay` turns ahead; the peer executes the log as fast
//                 as it can (catch-up) and then plays on.
//
// Transport-agnostic, like rollback.odin: the session queues messages in
// `out`; send them reliably (lockstep_*_udp below, or the lobby relay) and
// feed what arrives to lockstep_*_receive.
//
//   peer: lockstep_peer_init(&p, players, local, delay, turn_ticks, cb)
//         per sim tick: lockstep_peer_command(&p, bytes) as orders happen;
//                       if lockstep_peer_tick(&p, now_ms) { ...the tick ran } else { stalled }
//   host: lockstep_host_init(&h, players, delay, wait_ms); lockstep_host_update(&h, now_ms)
// ============================================================================

import "core:net"

LOCKSTEP_MAX_PLAYERS :: 8
LOCKSTEP_CHUNK :: 900 // bytes of turn log per message
LOCKSTEP_MAX_AHEAD :: 100_000 // turns past the known ones a message may name (hours of play; more is damage)

Lockstep_Msg :: enum u8 { Cmd = 1, Turn, Hash, Desync, Join, Log, Welcome }

Lockstep_Callbacks :: struct {
    user:  rawptr,
    apply: proc(user: rawptr, turn: i64, cmds: [][]u8), // the turn's commands, one blob per player (empty: none)
    tick:  proc(user: rawptr),                          // one simulation tick
    hash:  proc(user: rawptr) -> u64,                   // the state's hash (ser_hash of its save)
}

Lockstep_Desync :: struct {
    found:    bool,
    turn:     i64,
    player:   int,
    expected: u64,
    got:      u64,
}

// One bundled turn: each player's command bytes (nil / empty: nothing).
Lockstep_Turn :: struct {
    cmds: [LOCKSTEP_MAX_PLAYERS][]u8,
}

@(private="file")
turn_destroy :: proc(t: ^Lockstep_Turn) { for c in t.cmds { delete(c) } }

// ---------------------------------------------------------------------------
// Peer
// ---------------------------------------------------------------------------

Lockstep_Peer :: struct {
    players, local: int,
    delay:       int, // turns
    turn_ticks:  int,
    hash_every:  int, // turns between hash reports (0: every turn)
    cb:          Lockstep_Callbacks,
    turns:       [dynamic]Lockstep_Turn, // bundled turns received (index = turn)
    have:        [dynamic]bool,
    turn:        i64, // next turn to execute
    tick_in_turn: int, // ticks of the current turn done (0: the turn has not started)
    ticks:       i64, // simulation ticks run
    send_from:   i64, // only send commands for turns >= this (a rejoin)
    pending:     [dynamic]u8, // local commands for the next submission
    out:         [dynamic][]u8, // messages for the host
    desync:      Lockstep_Desync,
    hashes:      [dynamic]u64, // own hash after each executed turn
    joined:      bool, // welcomed by the host after a join (rejoin)
    // stats
    stalls:      int, // ticks that waited for a turn
    executed:    int,
    caught_up:   int, // turns run by catch-up
    sent_at:     map[i64]i64, // turn -> when its commands were sent (input latency)
    lat_sum:     f64,
    lat_n:       int,
    lat_max:     i64,
    last_turn_ms: i64,
    turn_ms_sum: f64,
    turn_ms_n:   int,
}

lockstep_peer_init :: proc(p: ^Lockstep_Peer, players, local, delay, turn_ticks: int, cb: Lockstep_Callbacks, hash_every := 1) {
    p^ = {}
    p.players = min(max(players, 1), LOCKSTEP_MAX_PLAYERS)
    p.local = local
    p.delay = max(delay, 1)
    p.turn_ticks = max(turn_ticks, 1)
    p.hash_every = max(hash_every, 1)
    p.cb = cb
    p.last_turn_ms = -1
}

lockstep_peer_destroy :: proc(p: ^Lockstep_Peer) {
    for &t in p.turns { turn_destroy(&t) }
    delete(p.turns)
    delete(p.have)
    delete(p.pending)
    for m in p.out { delete(m) }
    delete(p.out)
    delete(p.hashes)
    delete(p.sent_at)
    p^ = {}
}

// Queue a command (the game's own encoding) for this peer's next submission.
lockstep_peer_command :: proc(p: ^Lockstep_Peer, cmd: []u8) {
    w: Ser_Writer
    w.buf = p.pending
    ser_write_bytes(&w, cmd)
    p.pending = w.buf
}

// The commands of one player in a turn blob, one at a time.
lockstep_next_command :: proc(blob: []u8, pos: ^int) -> (cmd: []u8, ok: bool) {
    if pos^ >= len(blob) { return nil, false }
    r := ser_reader(blob[pos^:])
    cmd = ser_read_bytes(&r)
    if r.err { return nil, false }
    pos^ += r.pos
    return cmd, true
}

@(private="file")
msg :: proc(out: ^[dynamic][]u8, w: ^Ser_Writer) {
    m := make([]u8, len(w.buf))
    copy(m, w.buf[:])
    append(out, m)
    clear(&w.buf)
}

// Send the commands for `t` (after executing turn t - delay).
@(private="file")
peer_send_cmds :: proc(p: ^Lockstep_Peer, t: i64, now: i64) {
    if t < p.send_from { clear(&p.pending); return }
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    ser_write_u8(&w, u8(Lockstep_Msg.Cmd))
    ser_write_u8(&w, u8(p.local))
    ser_write_uvar(&w, u64(t))
    ser_write_bytes(&w, p.pending[:])
    msg(&p.out, &w)
    clear(&p.pending)
    p.sent_at[t] = now
}

@(private="file")
peer_store :: proc(p: ^Lockstep_Peer, t: i64, cmds: [LOCKSTEP_MAX_PLAYERS][]u8) {
    for i64(len(p.turns)) <= t { append(&p.turns, Lockstep_Turn{}); append(&p.have, false) }
    if p.have[t] { for c in cmds { delete(c) }; return }
    p.turns[t] = {cmds = cmds}
    p.have[t] = true
}

@(private="file")
read_turn :: proc(r: ^Ser_Reader, players: int) -> (cmds: [LOCKSTEP_MAX_PLAYERS][]u8, ok: bool) {
    n := int(ser_read_u8(r))
    if n > LOCKSTEP_MAX_PLAYERS { return cmds, false }
    for i in 0 ..< n {
        b := ser_read_bytes(r)
        if len(b) > 0 { cmds[i] = make([]u8, len(b)); copy(cmds[i], b) }
    }
    if r.err { for c in cmds { delete(c) }; return {}, false }
    return cmds, true
}

@(private="file")
write_turn :: proc(w: ^Ser_Writer, t: ^Lockstep_Turn, players: int) {
    ser_write_u8(w, u8(players))
    for i in 0 ..< players { ser_write_bytes(w, t.cmds[i]) }
}

// A turn number below `end`; false for one that no honest sender writes.
@(private="file")
read_turn_number :: proc(r: ^Ser_Reader, end: i64) -> (t: i64, ok: bool) {
    v := ser_read_uvar(r)
    if r.err || v >= u64(max(end, 0)) { return 0, false }
    return i64(v), true
}

// A message from the host. False for a damaged one.
lockstep_peer_receive :: proc(p: ^Lockstep_Peer, data: []u8) -> bool {
    if len(data) < 1 { return false }
    r := ser_reader(data[1:])
    switch Lockstep_Msg(data[0]) {
    case .Turn:
        t, tok := read_turn_number(&r, i64(len(p.turns)) + LOCKSTEP_MAX_AHEAD)
        if !tok { return false }
        cmds, ok := read_turn(&r, p.players)
        if !ok { return false }
        peer_store(p, t, cmds)
    case .Log:
        first, fok := read_turn_number(&r, i64(len(p.turns)) + LOCKSTEP_MAX_AHEAD)
        n := ser_read_uvar(&r)
        if !fok || r.err || n > u64(len(data)) { return false } // a turn takes at least a byte
        for k in 0 ..< int(n) {
            cmds, ok := read_turn(&r, p.players)
            if !ok { return false }
            peer_store(p, first + i64(k), cmds)
        }
    case .Welcome:
        p.send_from = i64(ser_read_uvar(&r))
        p.joined = true
    case .Desync:
        d: Lockstep_Desync
        d.turn = i64(ser_read_uvar(&r))
        d.player = int(ser_read_u8(&r))
        d.expected = ser_read_u64(&r)
        d.got = ser_read_u64(&r)
        if r.err || d.player >= p.players { return false }
        d.found = true
        if !p.desync.found { p.desync = d }
    case .Cmd, .Hash, .Join:
    }
    return !r.err
}

// Ask the host for the turn log (a peer that starts over after a drop).
lockstep_peer_join :: proc(p: ^Lockstep_Peer) {
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    ser_write_u8(&w, u8(Lockstep_Msg.Join))
    ser_write_u8(&w, u8(p.local))
    msg(&p.out, &w)
    p.send_from = 1 << 62 // nothing until the host says from when
}

// Is the next turn here (can the next tick run)?
lockstep_peer_ready :: proc(p: ^Lockstep_Peer) -> bool {
    return p.tick_in_turn > 0 || (p.turn < i64(len(p.have)) && p.have[p.turn])
}

// Turns bundled but not executed yet (how far behind this peer is).
lockstep_peer_backlog :: proc(p: ^Lockstep_Peer) -> int {
    n := 0
    for t := p.turn; t < i64(len(p.have)) && p.have[t]; t += 1 { n += 1 }
    return n
}

@(private="file")
begin_turn :: proc(p: ^Lockstep_Peer, now: i64) {
    t := &p.turns[p.turn]
    cmds: [LOCKSTEP_MAX_PLAYERS][]u8
    for i in 0 ..< p.players { cmds[i] = t.cmds[i] }
    p.cb.apply(p.cb.user, p.turn, cmds[:p.players])
    if at, ok := p.sent_at[p.turn]; ok {
        l := now - at
        p.lat_sum += f64(l)
        p.lat_n += 1
        p.lat_max = max(p.lat_max, l)
        delete_key(&p.sent_at, p.turn)
    }
    if p.last_turn_ms >= 0 { p.turn_ms_sum += f64(now - p.last_turn_ms); p.turn_ms_n += 1 }
    p.last_turn_ms = now
}

@(private="file")
end_turn :: proc(p: ^Lockstep_Peer, now: i64) {
    t := p.turn
    h := p.cb.hash != nil ? p.cb.hash(p.cb.user) : 0
    append(&p.hashes, h)
    if p.cb.hash != nil && t % i64(p.hash_every) == 0 && t >= p.send_from { // a rejoined peer counts from send_from
        w: Ser_Writer
        defer ser_writer_destroy(&w)
        ser_write_u8(&w, u8(Lockstep_Msg.Hash))
        ser_write_u8(&w, u8(p.local))
        ser_write_uvar(&w, u64(t))
        ser_write_u64(&w, h)
        msg(&p.out, &w)
    }
    p.turn += 1
    p.tick_in_turn = 0
    p.executed += 1
    peer_send_cmds(p, t + i64(p.delay), now)
}

// One simulation tick. Starts a turn (its commands applied) when it is time
// and the bundle is here; false (a stall) when it is not.
lockstep_peer_tick :: proc(p: ^Lockstep_Peer, now_ms: i64) -> bool {
    if p.tick_in_turn == 0 {
        if !lockstep_peer_ready(p) { p.stalls += 1; return false }
        begin_turn(p, now_ms)
    }
    p.cb.tick(p.cb.user)
    p.ticks += 1
    p.tick_in_turn += 1
    if p.tick_in_turn >= p.turn_ticks { end_turn(p, now_ms) }
    return true
}

// Execute bundled turns without waiting for real time (after a rejoin);
// stops `keep` turns short of the newest so play resumes paced. Returns the
// turns run.
lockstep_peer_catch_up :: proc(p: ^Lockstep_Peer, now_ms: i64, max_turns := 1 << 30, keep := 0) -> int {
    n := 0
    for n < max_turns && lockstep_peer_backlog(p) > keep {
        for _ in 0 ..< p.turn_ticks - p.tick_in_turn { lockstep_peer_tick(p, now_ms) }
        n += 1
    }
    p.caught_up += n
    return n
}

lockstep_peer_input_latency_ms :: proc(p: ^Lockstep_Peer) -> f64 { return p.lat_n > 0 ? p.lat_sum / f64(p.lat_n) : 0 }
lockstep_peer_turn_ms :: proc(p: ^Lockstep_Peer) -> f64 { return p.turn_ms_n > 0 ? p.turn_ms_sum / f64(p.turn_ms_n) : 0 }

// ---------------------------------------------------------------------------
// Host
// ---------------------------------------------------------------------------

Lockstep_Out :: struct {
    to:   int, // player, or -1: every present player
    data: []u8,
}

@(private="file")
Lockstep_Cmd :: struct { turn: i64, data: []u8 }

Lockstep_Host :: struct {
    players:      int,
    delay:        int,
    wait_ms:      i64, // how long a turn waits for a late player
    next:         i64, // next turn to bundle
    log:          [dynamic]Lockstep_Turn,
    queued:       [LOCKSTEP_MAX_PLAYERS][dynamic]Lockstep_Cmd,
    newest:       [LOCKSTEP_MAX_PLAYERS]i64, // newest turn each player sent commands for
    present:      [LOCKSTEP_MAX_PLAYERS]bool,
    present_from: [LOCKSTEP_MAX_PLAYERS]i64,
    waiting_since: i64,
    hashes:       map[i64][LOCKSTEP_MAX_PLAYERS]u64,
    hash_have:    map[i64]u8, // bit per player
    desyncs:      [dynamic]Lockstep_Desync,
    out:          [dynamic]Lockstep_Out,
    // stats
    late_turns:   int, // bundled without someone's commands (timeout)
    bundled:      int,
}

lockstep_host_init :: proc(h: ^Lockstep_Host, players, delay: int, wait_ms: i64 = 250) {
    h^ = {}
    h.players = min(max(players, 1), LOCKSTEP_MAX_PLAYERS)
    h.delay = max(delay, 1)
    h.wait_ms = wait_ms
    h.waiting_since = -1
    for i in 0 ..< h.players { h.present[i] = true; h.newest[i] = -1 }
}

lockstep_host_destroy :: proc(h: ^Lockstep_Host) {
    for &t in h.log { turn_destroy(&t) }
    delete(h.log)
    for &q in h.queued { for c in q { delete(c.data) }; delete(q) }
    delete(h.hashes)
    delete(h.hash_have)
    delete(h.desyncs)
    lockstep_out_clear(&h.out)
    delete(h.out)
    h^ = {}
}

lockstep_out_clear :: proc(out: ^[dynamic]Lockstep_Out) {
    for o in out { delete(o.data) }
    clear(out)
}

@(private="file")
host_send :: proc(h: ^Lockstep_Host, to: int, w: ^Ser_Writer) {
    m := make([]u8, len(w.buf))
    copy(m, w.buf[:])
    append(&h.out, Lockstep_Out{to = to, data = m})
    clear(&w.buf)
}

// A player is gone (its connection dropped): it gets empty commands.
lockstep_host_drop :: proc(h: ^Lockstep_Host, player: int) {
    if player < 0 || player >= h.players { return }
    h.present[player] = false
    for c in h.queued[player] { delete(c.data) }
    clear(&h.queued[player])
    // hash comparisons that only waited for this player can finish now
    waiting := make([dynamic]i64, context.temp_allocator)
    for t in h.hash_have { append(&waiting, t) }
    for t in waiting { host_check_hashes(h, t) }
}

@(private="file")
counts :: proc(h: ^Lockstep_Host, p: int, t: i64) -> bool { return h.present[p] && t >= h.present_from[p] }

// A message from `player`.
lockstep_host_receive :: proc(h: ^Lockstep_Host, player: int, data: []u8, now_ms: i64) -> bool {
    if len(data) < 1 || player < 0 || player >= h.players { return false }
    r := ser_reader(data[1:])
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    switch Lockstep_Msg(data[0]) {
    case .Cmd:
        _ = ser_read_u8(&r)
        t, tok := read_turn_number(&r, h.next + LOCKSTEP_MAX_AHEAD)
        b := ser_read_bytes(&r)
        if !tok || r.err || !h.present[player] { return false }
        cp := make([]u8, len(b))
        copy(cp, b)
        append(&h.queued[player], Lockstep_Cmd{turn = t, data = cp})
        h.newest[player] = max(h.newest[player], t)
    case .Hash:
        _ = ser_read_u8(&r)
        t, tok := read_turn_number(&r, h.next) // only bundled turns can have run
        hv := ser_read_u64(&r)
        if !tok || r.err { return false }
        hs := h.hashes[t]
        hs[player] = hv
        h.hashes[t] = hs
        h.hash_have[t] = h.hash_have[t] | (1 << uint(player))
        host_check_hashes(h, t)
    case .Join:
        // the turn log so far, then count the player in from `delay` turns ahead
        from := h.next + i64(h.delay)
        h.present[player] = true
        h.present_from[player] = from
        h.newest[player] = from - 1
        for c in h.queued[player] { delete(c.data) }
        clear(&h.queued[player])
        ser_write_u8(&w, u8(Lockstep_Msg.Welcome))
        ser_write_uvar(&w, u64(from))
        host_send(h, player, &w)
        start := 0
        for start < len(h.log) {
            ser_write_u8(&w, u8(Lockstep_Msg.Log))
            ser_write_uvar(&w, u64(start))
            body: Ser_Writer
            n := 0
            for k := start; k < len(h.log) && len(body.buf) < LOCKSTEP_CHUNK; k += 1 {
                write_turn(&body, &h.log[k], h.players)
                n += 1
            }
            ser_write_uvar(&w, u64(n))
            append(&w.buf, ..body.buf[:])
            ser_writer_destroy(&body)
            host_send(h, player, &w)
            start += n
        }
    case .Turn, .Log, .Desync, .Welcome:
    }
    return !r.err
}

@(private="file")
host_check_hashes :: proc(h: ^Lockstep_Host, t: i64) {
    need: u8
    for p in 0 ..< h.players { if counts(h, p, t) { need |= 1 << uint(p) } }
    have := h.hash_have[t]
    if need == 0 || have & need != need { return }
    hs := h.hashes[t]
    // the majority hash (tie: the lowest player's)
    best, best_n := u64(0), 0
    for p in 0 ..< h.players {
        if need & (1 << uint(p)) == 0 { continue }
        n := 0
        for q in 0 ..< h.players { if need & (1 << uint(q)) != 0 && hs[q] == hs[p] { n += 1 } }
        if n > best_n { best, best_n = hs[p], n }
    }
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    for p in 0 ..< h.players {
        if need & (1 << uint(p)) == 0 || hs[p] == best { continue }
        d := Lockstep_Desync{found = true, turn = t, player = p, expected = best, got = hs[p]}
        append(&h.desyncs, d)
        ser_write_u8(&w, u8(Lockstep_Msg.Desync))
        ser_write_uvar(&w, u64(t))
        ser_write_u8(&w, u8(p))
        ser_write_u64(&w, best)
        ser_write_u64(&w, hs[p])
        host_send(h, -1, &w)
    }
    delete_key(&h.hashes, t)
    delete_key(&h.hash_have, t)
}

// Bundle every turn that is complete (or waited long enough). Returns how many.
lockstep_host_update :: proc(h: ^Lockstep_Host, now_ms: i64) -> int {
    n := 0
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    for {
        t := h.next
        complete := true
        if t >= i64(h.delay) { // the first `delay` turns are empty for everyone
            for p in 0 ..< h.players { if counts(h, p, t) && h.newest[p] < t { complete = false } }
        }
        if !complete {
            if h.waiting_since < 0 { h.waiting_since = now_ms }
            if now_ms - h.waiting_since < h.wait_ms { break }
            h.late_turns += 1
        }
        h.waiting_since = -1
        turn: Lockstep_Turn
        for p in 0 ..< h.players {
            if !counts(h, p, t) { continue }
            // every queued command for this turn or earlier (late ones slide here)
            buf: [dynamic]u8
            q := &h.queued[p]
            for i := 0; i < len(q); {
                if q[i].turn <= t {
                    append(&buf, ..q[i].data)
                    delete(q[i].data)
                    ordered_remove(q, i)
                } else { i += 1 }
            }
            if len(buf) > 0 { turn.cmds[p] = buf[:] } else { delete(buf) }
        }
        append(&h.log, turn)
        ser_write_u8(&w, u8(Lockstep_Msg.Turn))
        ser_write_uvar(&w, u64(t))
        write_turn(&w, &h.log[t], h.players)
        host_send(h, -1, &w)
        h.next += 1
        h.bundled += 1
        n += 1
        if n >= 64 { break }
    }
    return n
}

// ---------------------------------------------------------------------------
// Over the UDP transport (reliable channel)
// ---------------------------------------------------------------------------

// Send a peer's queued messages to the host connection.
lockstep_peer_flush_udp :: proc(p: ^Lockstep_Peer, h: ^Net_Udp_Host, conn: int) {
    for m in p.out { net_udp_send(h, conn, .Reliable, m); delete(m) }
    clear(&p.out)
}

// Send the host's queued messages; conns[player] is that player's
// connection (-1: none / handled in process). `local` gets messages for an
// in-process peer (the host's own player), or nil.
lockstep_host_flush_udp :: proc(hs: ^Lockstep_Host, h: ^Net_Udp_Host, conns: []int, local: ^Lockstep_Peer = nil, local_player := -1) {
    for o in hs.out {
        for p in 0 ..< hs.players {
            if o.to >= 0 && o.to != p { continue }
            if o.to < 0 && !hs.present[p] { continue }
            if p == local_player && local != nil { lockstep_peer_receive(local, o.data); continue }
            if p < len(conns) && conns[p] >= 0 { net_udp_send(h, conns[p], .Reliable, o.data) }
        }
    }
    lockstep_out_clear(&hs.out)
}

// The host endpoint helper for a peer: where to connect.
lockstep_host_endpoint :: proc(h: ^Net_Udp_Host) -> net.Endpoint { return net_udp_endpoint(h) }
