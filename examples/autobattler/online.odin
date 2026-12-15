package autobattler

// The match online, server-authoritative and turn based: one process runs a
// listen server (the Match; seats 2 and 3 are its bots) and two clients on
// their own UDP sockets on 127.0.0.1 with sealed packets (you and a bot
// client), all over the engine's client-server session (net_session.odin)
// with reliable game messages only: no inputs, no snapshots.
//
//   client -> server  a command (buy, sell, bench / board, reroll, ready)
//   server -> client  its state after every change (round, phase, timer,
//                     everyone's health and place, its gold, shop, board and
//                     bench) and, when the battles start, its battle: both
//                     boards, the seed, its side and the result hash.
//
// The client replays the battle from the two boards and the seed (battle_run
// is deterministic) to draw it, and checks its hash against the server's: a
// mismatch is counted (the checks require none).

import "core:net"
import "core:time"
import ve "voidengine:core"

MATCH_ID :: 0x0a17_0ba7
SEATS :: 2 // client seats; the others are server bots
BOT_EVERY :: 8 // ticks between a bot's commands (a person's pace)
BOT_CMDS :: 40 // per round, then Ready

MSG_STATE :: 1
MSG_BATTLE :: 2
CMD_MSG :: 3

Net_Conditions :: struct {
    latency_ms, jitter_ms: f64,
    loss:                  f32,
}
NET_DEFAULT :: Net_Conditions{latency_ms = 30, jitter_ms = 4, loss = 0.01}

net_cond := NET_DEFAULT
net_stats_on := false

// --- server --------------------------------------------------------------------

Ab_Server :: struct {
    cs:        ve.Net_Cs_Server,
    sec:       ve.Net_Secure_Server,
    m:         ^Match,
    skills:    [PLAYERS]Skill,
    bot_wait:  [PLAYERS]int,
    bot_cmds:  [PLAYERS]int,
    dirty:     [PLAYERS]bool,
    phase_was: Phase,
    round_was: int,
    sw:        ve.Ser_Writer,
    step_ns:   i64,
    ticks:     int,
    msgs:      int,
    round_id:  u8, // bumped by a restart; every message carries it
}

write_pieces :: proc(w: ^ve.Ser_Writer, ps: []Piece) {
    ve.ser_write_u8(w, u8(len(ps)))
    for pc in ps { ve.ser_write_u8(w, pc.kind); ve.ser_write_u8(w, pc.star) }
}

read_pieces :: proc(r: ^ve.Ser_Reader, out: ^[dynamic]Piece) {
    clear(out)
    n := int(ve.ser_read_u8(r)) // read once: a range bound is evaluated every iteration
    for _ in 0 ..< n {
        k := ve.ser_read_u8(r)
        st := ve.ser_read_u8(r)
        append(out, Piece{kind = k, star = st})
    }
}

send_state :: proc(s: ^Ab_Server, seat: int) {
    m := s.m
    w := &s.sw
    clear(&w.buf)
    ve.ser_write_u8(w, MSG_STATE)
    ve.ser_write_u8(w, s.round_id)
    ve.ser_write_u8(w, u8(m.round))
    ve.ser_write_u8(w, u8(m.phase))
    ve.ser_write_f32(w, m.timer)
    ve.ser_write_u8(w, u8(m.winner + 1))
    for &p in m.players {
        ve.ser_write_u8(w, u8(max(p.hp, 0)))
        ve.ser_write_u8(w, (p.alive ? 1 : 0) | (p.ready ? 2 : 0))
        ve.ser_write_u8(w, u8(p.place))
        ve.ser_write_u8(w, u8(len(p.board)))
        ve.ser_write_u8(w, u8(p.wins))
        ve.ser_write_u8(w, u8(p.losses))
        ve.ser_write_u8(w, u8(p.last_won + 1))
    }
    p := &m.players[seat]
    ve.ser_write_u8(w, u8(min(p.gold, 255)))
    for k in p.shop { ve.ser_write_u8(w, u8(k + 1)) }
    write_pieces(w, p.board[:])
    for pc in p.bench { ve.ser_write_u8(w, pc.kind); ve.ser_write_u8(w, pc.star) }
    ve.ser_write_u16(w, transmute(u16)m.events[seat])
    m.events[seat] = {}
    ve.net_cs_server_send_game(&s.cs, seat, w.buf[:])
    s.msgs += 1
}

send_battle :: proc(s: ^Ab_Server, seat: int) {
    m := s.m
    o := m.pairs[seat]
    if o < 0 { return }
    // the battle as the server ran it: side 0 is the lower seat of a pair
    // (a ghost fight: the seat itself)
    a, b, side := seat, o, u8(0)
    if m.pairs[o] == seat && o < seat { a, b, side = o, seat, 1 }
    w := &s.sw
    clear(&w.buf)
    ve.ser_write_u8(w, MSG_BATTLE)
    ve.ser_write_u8(w, s.round_id)
    ve.ser_write_u8(w, u8(m.round))
    ve.ser_write_u64(w, battle_seed(m, min(seat, o)))
    ve.ser_write_u8(w, side)
    ve.ser_write_u8(w, u8(o))
    write_pieces(w, m.players[a].board[:])
    write_pieces(w, m.players[b].board[:])
    r := m.battles[seat]
    ve.ser_write_u64(w, r.hash)
    ve.ser_write_u16(w, u16(r.steps))
    ve.net_cs_server_send_game(&s.cs, seat, w.buf[:])
    s.msgs += 1
}

ab_server_tick :: proc(s: ^Ab_Server, now: i64) {
    t0 := time.tick_now()
    defer { s.step_ns += i64(time.tick_since(t0)); s.ticks += 1 }
    m := s.m
    for ev in ve.net_cs_server_poll(&s.cs, now) {
        switch ev.kind {
        case .Joined: s.dirty[ev.slot] = true
        case .Game:
            if len(ev.data) < 4 || ev.data[0] != CMD_MSG || ev.data[1] != s.round_id { continue }
            cmd_apply(m, ev.slot, Cmd{kind = Cmd_Kind(min(ev.data[2], u8(Cmd_Kind.Ready))), slot = ev.data[3]})
            s.dirty[ev.slot] = true
        case .Left, .Welcome, .Lost:
        }
    }
    for pi in SEATS ..< PLAYERS {
        if m.phase != .Shop { s.bot_cmds[pi] = 0; continue }
        if s.bot_wait[pi] > 0 { s.bot_wait[pi] -= 1; continue }
        c := bot_cmd(m, pi, s.skills[pi])
        if s.bot_cmds[pi] >= BOT_CMDS { c = {kind = .Ready} }
        if c.kind != .None && !m.players[pi].ready {
            cmd_apply(m, pi, c)
            s.bot_cmds[pi] += 1
            s.bot_wait[pi] = BOT_EVERY
        }
    }
    match_tick(m)
    if m.phase != s.phase_was || m.round != s.round_was {
        for seat in 0 ..< SEATS { s.dirty[seat] = true }
        if m.phase == .Battle { for seat in 0 ..< SEATS { send_battle(s, seat) } }
        s.phase_was, s.round_was = m.phase, m.round
    }
    for seat in 0 ..< SEATS {
        if s.dirty[seat] && s.cs.peers[seat].active { send_state(s, seat); s.dirty[seat] = false }
    }
    ve.net_cs_server_end_tick(&s.cs)
}

// --- client --------------------------------------------------------------------

Ab_Client :: struct {
    cs:         ve.Net_Cs_Client,
    view:       ^Match, // what this client knows: its own player in full, the others' health and place
    me:         int,
    pilot:      bool,
    skill:      Skill,
    round_id:   u8,
    waiting:    bool, // a command is out: no new one before the next state
    sent_at:    int,  // tick it was sent
    wait_ticks: int,
    states:     int,
    rtt_sum:    int, // command -> state round trips (ticks)
    rtt_n:      int,
    cmds:       int,
    battle:     Battle,
    have_battle: bool,
    battle_side: u8,
    battle_opp: int,
    battle_t:   f32,
    replays:    int,
    mismatches: int,
    ticks:      int,
    first_tick: int,
    events:     bit_set[Event],
}

client_view :: proc(c: ^Ab_Client, seed: u64) {
    c.view = new(Match)
    match_init(c.view, seed) // the shape; everything that matters comes from the server
    c.view.round = 0
    battle_destroy(&c.battle)
    c.battle = {}
    c.have_battle = false
    c.waiting = false
}

client_state :: proc(c: ^Ab_Client, data: []u8) {
    v := c.view
    r := ve.ser_reader(data)
    _ = ve.ser_read_u8(&r) // kind
    if ve.ser_read_u8(&r) != c.round_id { return }
    v.round = int(ve.ser_read_u8(&r))
    v.phase = Phase(min(ve.ser_read_u8(&r), u8(Phase.Over)))
    v.timer = ve.ser_read_f32(&r)
    v.winner = int(ve.ser_read_u8(&r)) - 1
    for &p in v.players {
        p.hp = int(ve.ser_read_u8(&r))
        fl := ve.ser_read_u8(&r)
        p.alive, p.ready = fl & 1 != 0, fl & 2 != 0
        p.place = int(ve.ser_read_u8(&r))
        _ = ve.ser_read_u8(&r) // board size
        p.wins = int(ve.ser_read_u8(&r))
        p.losses = int(ve.ser_read_u8(&r))
        p.last_won = int(ve.ser_read_u8(&r)) - 1
    }
    if c.me < 0 { return }
    p := &v.players[c.me]
    p.gold = int(ve.ser_read_u8(&r))
    for &k in p.shop { k = i8(int(ve.ser_read_u8(&r)) - 1) }
    read_pieces(&r, &p.board)
    for &pc in p.bench { pc.kind = ve.ser_read_u8(&r); pc.star = ve.ser_read_u8(&r) }
    c.events += transmute(bit_set[Event])ve.ser_read_u16(&r)
    if c.waiting {
        c.rtt_sum += c.ticks - c.sent_at
        c.rtt_n += 1
        c.waiting = false
    }
    c.states += 1
    if v.phase == .Over { c.events += {v.winner == c.me ? .Won : .Lost} }
}

client_battle :: proc(c: ^Ab_Client, data: []u8) {
    r := ve.ser_reader(data)
    _ = ve.ser_read_u8(&r)
    if ve.ser_read_u8(&r) != c.round_id { return }
    _ = ve.ser_read_u8(&r) // round
    seed := ve.ser_read_u64(&r)
    side := ve.ser_read_u8(&r)
    opp := int(ve.ser_read_u8(&r))
    a, b: [dynamic]Piece
    defer { delete(a); delete(b) }
    read_pieces(&r, &a)
    read_pieces(&r, &b)
    want := ve.ser_read_u64(&r)
    _ = ve.ser_read_u16(&r)
    battle_destroy(&c.battle)
    c.battle = {record = true}
    res := battle_run(&c.battle, a[:], b[:], seed)
    c.replays += 1
    if res.hash != want { c.mismatches += 1 }
    c.have_battle = true
    c.battle_side, c.battle_opp, c.battle_t = side, opp, 0
}

ab_client_send :: proc(c: ^Ab_Client, cmd: Cmd) {
    if cmd.kind == .None || c.me < 0 { return }
    msg := [4]u8{CMD_MSG, c.round_id, u8(cmd.kind), cmd.slot}
    ve.net_cs_client_send_game(&c.cs, msg[:])
    c.waiting, c.sent_at = true, c.ticks
    c.cmds += 1
}

ab_client_tick :: proc(c: ^Ab_Client, now: i64) {
    c.ticks += 1
    for ev in ve.net_cs_client_poll(&c.cs, now) {
        switch ev.kind {
        case .Welcome: c.me = ev.slot
        case .Game:
            if len(ev.data) == 0 { continue }
            switch ev.data[0] {
            case MSG_STATE: client_state(c, ev.data)
            case MSG_BATTLE: client_battle(c, ev.data)
            }
        case .Joined, .Left, .Lost:
        }
    }
    if c.first_tick == 0 && c.me >= 0 { c.first_tick = c.ticks }
    v := c.view
    if v.phase != .Over { v.timer = max(v.timer - DT, 0) }
    if c.have_battle { c.battle_t += DT }
    // a stuck command (lost state? the channel is reliable, but be safe)
    if c.waiting && c.ticks - c.sent_at > 4 * HZ { c.waiting = false }
    if c.pilot && c.me >= 0 && !c.waiting && v.round > 0 {
        c.wait_ticks -= 1
        if c.wait_ticks <= 0 {
            cmd := bot_cmd(v, c.me, c.skill)
            if cmd.kind != .None { ab_client_send(c, cmd); c.wait_ticks = BOT_EVERY }
        }
    }
}

// --- the session -----------------------------------------------------------------

Online :: struct {
    server:  Ab_Server,
    clients: [dynamic]^Ab_Client,
    tick:    int,
    seed:    u64,
    cond:    Net_Conditions,
}

online_make :: proc(o: ^Online, seed: u64, local: bool, cond: Net_Conditions, skills: [SEATS]Skill) -> bool {
    o.seed, o.cond = seed, cond
    s := &o.server
    s.m = new(Match)
    match_init(s.m, seed)
    s.skills = {.Good, .Good, .Bot, .Bot}
    s.round_was = s.m.round
    s.sec = ve.net_secure_server_from_seed(seed ~ 0x0ab7_5eed, MATCH_ID)
    if !ve.net_cs_server_open(&s.cs, 0, HZ, 60, {}, {1, 1, 1}, &s.sec, SEATS) { return false }
    if cond.latency_ms > 0 || cond.loss > 0 { ve.net_udp_simulate(&s.cs.host, cond.latency_ms, cond.jitter_ms, cond.loss, seed * 31 + 7) }
    for i in 0 ..< SEATS {
        c := new(Ab_Client)
        append(&o.clients, c)
        c.me = -1
        client_view(c, seed)
        c.pilot = !(local && i == 0)
        c.skill = skills[i]
        tok := ve.net_token_issue(s.sec.token_secret[:], {match_id = MATCH_ID, client_id = u64(i + 1)})
        if !ve.net_cs_client_open_secure(&c.cs, {net.IP4_Loopback, s.cs.host.port}, {}, {1, 1, 1}, s.sec.static_pub, tok) { return false }
        if cond.latency_ms > 0 || cond.loss > 0 { ve.net_udp_simulate(&c.cs.host, cond.latency_ms, cond.jitter_ms, cond.loss, seed * 31 + 100 + u64(i)) }
    }
    return true
}

// A new match on the same connections.
online_restart :: proc(o: ^Online, seed: u64) {
    o.seed = seed
    s := &o.server
    match_destroy(s.m)
    s.m^ = {}
    match_init(s.m, seed)
    s.round_id += 1
    s.bot_wait, s.bot_cmds = {}, {}
    s.phase_was, s.round_was = s.m.phase, s.m.round
    for seat in 0 ..< SEATS { s.dirty[seat] = true }
    for c in o.clients {
        match_destroy(c.view)
        free(c.view)
        client_view(c, seed)
        c.round_id = s.round_id
        c.events = {}
    }
}

online_destroy :: proc(o: ^Online) {
    for c in o.clients {
        ve.net_cs_client_close(&c.cs)
        match_destroy(c.view)
        free(c.view)
        battle_destroy(&c.battle)
        free(c)
    }
    delete(o.clients)
    ve.net_cs_server_close(&o.server.cs)
    match_destroy(o.server.m)
    free(o.server.m)
    ve.ser_writer_destroy(&o.server.sw)
}

online_now :: proc(o: ^Online) -> i64 { return i64(o.tick) * 1000 / HZ }

online_step :: proc(o: ^Online) {
    now := online_now(o)
    ab_server_tick(&o.server, now)
    for c in o.clients { ab_client_tick(c, now) }
    o.tick += 1
}

online_overlay :: proc(o: ^Online, i: int) -> ve.Net_Overlay_Info {
    c := o.clients[i]
    n := ve.net_cs_client_overlay_info(&c.cs)
    secs := f32(max(c.ticks - c.first_tick, 1)) / HZ
    st := ve.net_udp_stats(&c.cs.host, c.cs.conn)
    n.up_bps = f32(st.bytes_sent) / secs
    n.down_bps = f32(st.bytes_recv) / secs
    return n
}

// Is this client's game over (out, or the match ended)?
client_done :: proc(c: ^Ab_Client) -> bool {
    v := c.view
    if c.me < 0 || v.round == 0 { return false }
    return v.phase == .Over || !v.players[c.me].alive
}

client_won :: proc(c: ^Ab_Client) -> bool { return c.view.phase == .Over && c.view.winner == c.me }

