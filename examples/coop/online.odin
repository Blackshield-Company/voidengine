package coop

// The match is always online: one process runs a listen server (the
// authoritative World, the creatures) and three clients on their own UDP
// sockets on 127.0.0.1 with sealed packets (a pinned server key and a
// connect token each): the player and two bot clients, all on one team.
//
//   client: sends its input every 60 Hz tick (with the 8 before it), moves
//           its own player at once (player_move, dash included: prediction)
//           and on each snapshot loads the server's state of its player and
//           re-applies the inputs the server has not seen (reconciliation;
//           Net_Smooth hides the jump). Shots, hits, downs and revives are
//           the server's. Teammates and creatures are drawn from the
//           snapshot buffer a little in the past (interpolation).
//   server: takes each seat's inputs through a jitter queue, steps the
//           World, and every third tick (20 Hz) sends each client a
//           snapshot: its own player in full, the teammates, the creatures
//           nearest it (MAX_ENTS), and in the extras the clock, the wave,
//           the lantern, the team board (kills, downs, revives, bleed-out
//           and revive timers), its own health and dash, its events, the
//           acid in the air and the effects.
//
// A client's view is a World (`view`) the renderer, the HUD, the sound and
// the bots read; nothing in it is simulated. With --couch the window plays
// two local players: client 1 takes the second key set instead of a bot.

import "core:fmt"
import "core:math"
import "core:net"
import "core:slice"
import "core:time"
import ve "voidengine:core"

SNAP_EVERY :: 3 // 20 Hz
NET_LO :: [3]f32{-2, -2, -1}
NET_HI :: [3]f32{MAP_W + 2, MAP_W + 2, 1}
MATCH_ID :: 0x0c00_b1a7
MAX_ENTS :: 56
MAX_FX :: 16
MAX_LOBS :: 12
SEATS :: 3 // players, every one a client

Net_Conditions :: struct {
    latency_ms, jitter_ms: f64, // one way, every socket
    loss:                  f32,
}
NET_DEFAULT :: Net_Conditions{latency_ms = 30, jitter_ms = 4, loss = 0.01}

// Set by main.odin from the command line.
net_cond := NET_DEFAULT
net_stats_on := false

// --- the input on the wire ---------------------------------------------------

input_encode :: proc(in_: Player_Input) -> (f: ve.Input_Frame) {
    ve.input_frame_set_axis(&f, 0, in_.move.x)
    ve.input_frame_set_axis(&f, 1, in_.move.y)
    if in_.shoot { f.buttons |= 1 }
    if in_.dash { f.buttons |= 2 }
    return
}

input_decode :: proc(f: ve.Input_Frame) -> (in_: Player_Input) {
    in_.move = {ve.input_frame_axis(f, 0), ve.input_frame_axis(f, 1)}
    in_.shoot = f.buttons & 1 != 0
    in_.dash = f.buttons & 2 != 0
    return
}

// --- the own player (server -> its client) and its prediction ----------------------

own_write :: proc(w: ^ve.Ser_Writer, p: ^Player) {
    ve.ser_write_f32(w, p.pos.x)
    ve.ser_write_f32(w, p.pos.y)
    ve.ser_write_f32(w, p.dash_t)
    ve.ser_write_f32(w, p.dash_cd)
    ve.ser_write_u8(w, player_up(p) ? 1 : 0)
}

Pred :: struct {
    pos:             [2]f32,
    dash_t, dash_cd: f32,
    up:              bool,
    have:            bool,
}

pred_load :: proc(user: rawptr, state: []u8) {
    p := (^Pred)(user)
    r := ve.ser_reader(state)
    p.pos.x = ve.ser_read_f32(&r)
    p.pos.y = ve.ser_read_f32(&r)
    p.dash_t = ve.ser_read_f32(&r)
    p.dash_cd = ve.ser_read_f32(&r)
    p.up = ve.ser_read_u8(&r) != 0
    p.have = true
}

pred_step :: proc(user: rawptr, f: ve.Input_Frame) {
    p := (^Pred)(user)
    if !p.have || !p.up { return }
    p.pos = player_move(p.pos, &p.dash_t, &p.dash_cd, input_decode(f))
}

pred_pos :: proc(user: rawptr) -> [3]f32 {
    p := (^Pred)(user)
    return {p.pos.x, p.pos.y, 0}
}

// --- entity bits -------------------------------------------------------------------

hp_bits :: proc(f: f32) -> u32 { return u32(clamp(math.ceil(f * 127), 0, 127)) }

player_bits :: proc(p: ^Player) -> u32 {
    b := hp_bits(p.hp / PLAYER_HP) << 4
    if p.down { b |= 1 << 11 }
    if p.dead { b |= 1 << 12 }
    if p.dash_t > 0 { b |= 1 << 13 }
    return b
}

enemy_bits :: proc(e: ^Enemy) -> u32 { return u32(e.kind) | hp_bits(e.hp / e.maxhp) << 4 | u32(e.gate) << 11 }

// --- server --------------------------------------------------------------------

Near :: struct {
    i: int,
    d: f32,
}

Online_Server :: struct {
    cs:       ve.Net_Cs_Server,
    sec:      ve.Net_Secure_Server,
    w:        ^World,
    sw:       ve.Ser_Writer,
    ents:     [dynamic]ve.Net_Snap_Entity,
    near:     [dynamic]Near,
    inbuf:    [16]ve.Input_Frame,
    ev:       [SEATS]bit_set[Event],
    step_ns:  i64, // time spent in server ticks (cost)
    ticks:    int,
    round:    u8,  // bumped by a restart; snapshots carry it so a client drops the old match's
    unsent:   int, // snapshots over the size limit (must stay 0)
    snaps:    int,
    ent_sum:  int,
    ent_max:  int,
    snap_max: int, // bytes
}

server_world :: proc(s: ^Online_Server, seed: u64) {
    s.w = new(World)
    world_init(s.w, seed, SEATS)
}

server_world_free :: proc(s: ^Online_Server) {
    world_destroy(s.w)
    free(s.w)
}

online_server_tick :: proc(s: ^Online_Server, now: i64) {
    t0 := time.tick_now()
    defer { s.step_ns += i64(time.tick_since(t0)); s.ticks += 1 }
    ve.net_cs_server_poll(&s.cs, now)
    w := s.w
    ins: [MAX_PLAYERS]Player_Input
    for slot in 0 ..< SEATS {
        if !s.cs.peers[slot].active { continue }
        n := ve.net_cs_server_inputs(&s.cs, slot, s.inbuf[:])
        if n == 0 { continue }
        p := &w.players[slot]
        last := input_decode(s.inbuf[n - 1])
        // a burst: the extra inputs move (as the client predicted them); a shot carries over
        for k in 0 ..< n - 1 {
            e := input_decode(s.inbuf[k])
            if player_up(p) && !w.over { p.pos = player_move(p.pos, &p.dash_t, &p.dash_cd, e) }
            last.shoot ||= e.shoot
        }
        ins[slot] = last
    }
    world_step(w, ins[:])
    for slot in 0 ..< SEATS {
        s.ev[slot] += w.players[slot].ev + (w.events & {.Down, .Revive, .Bleed_Out, .Kill, .Lob, .Splash, .Lantern_Hit, .Wave, .Clear})
        w.players[slot].ev = {}
    }
    w.events = {}
    if ve.net_cs_server_snap_due(&s.cs) {
        for slot in 0 ..< SEATS {
            if !s.cs.peers[slot].active { continue }
            server_snapshot(s, slot)
        }
    }
    ve.net_cs_server_end_tick(&s.cs)
}

server_snapshot :: proc(s: ^Online_Server, slot: int) {
    w := s.w
    me := &w.players[slot]
    clear(&s.ents)
    for &p, j in w.players {
        if j == slot || !p.active { continue }
        append(&s.ents, ve.Net_Snap_Entity{id = u32(j), pos = {p.pos.x, p.pos.y, 0}, yaw = p.face, bits = player_bits(&p)})
    }
    clear(&s.near)
    for &e, i in w.enemies { append(&s.near, Near{i, dist(e.pos, me.pos)}) }
    if len(s.near) > MAX_ENTS {
        slice.sort_by(s.near[:], proc(a, b: Near) -> bool { return a.d < b.d || (a.d == b.d && a.i < b.i) })
        resize(&s.near, MAX_ENTS)
        slice.sort_by(s.near[:], proc(a, b: Near) -> bool { return a.i < b.i })
    }
    for n in s.near {
        e := &w.enemies[n.i]
        append(&s.ents, ve.Net_Snap_Entity{id = e.id, pos = {e.pos.x, e.pos.y, 0}, yaw = e.face, bits = enemy_bits(e)})
    }
    clear(&s.sw.buf)
    own_write(&s.sw, me)
    own_len := len(s.sw.buf)
    ve.ser_write_u8(&s.sw, s.round)
    extra_write(&s.sw, w, slot, s.ev[slot])
    s.ev[slot] = {}
    own := make([]u8, own_len, context.temp_allocator)
    copy(own, s.sw.buf[:own_len])
    extra := make([]u8, len(s.sw.buf) - own_len, context.temp_allocator)
    copy(extra, s.sw.buf[own_len:])
    sent_before := s.cs.peers[slot].snap_bytes
    if !ve.net_cs_server_snapshot(&s.cs, slot, own, s.ents[:], extra) && s.cs.peers[slot].snap_bytes == sent_before { s.unsent += 1 }
    s.snaps += 1
    s.ent_sum += len(s.ents)
    s.ent_max = max(s.ent_max, len(s.ents))
    s.snap_max = max(s.snap_max, s.cs.peers[slot].snap_bytes - sent_before)
}

FX_Q :: f32(800) // positions: 1/800 unit steps

q16 :: proc(v: f32) -> u16 { return u16(clamp(v * FX_Q, 0, 65535)) }

// The clock, the wave, the lantern, the team board, own state, events, acid, effects.
extra_write :: proc(sw: ^ve.Ser_Writer, w: ^World, slot: int, ev: bit_set[Event]) {
    ve.ser_write_f32(sw, w.t)
    ve.ser_write_u8(sw, u8(w.wave))
    ve.ser_write_f32(sw, w.break_t)
    ve.ser_write_f32(sw, w.lantern)
    ve.ser_write_u16(sw, u16(queued(w) + len(w.enemies)))
    ve.ser_write_u8(sw, w.over ? (w.won ? 1 : 2) : 0)
    for &p in w.players[:SEATS] {
        ve.ser_write_u16(sw, u16(min(p.kills, 65535)))
        ve.ser_write_u8(sw, u8(min(p.downs, 255)))
        ve.ser_write_u8(sw, u8(min(p.revives, 255)))
        ve.ser_write_u8(sw, u8(clamp(math.ceil(p.bleed / BLEED_TIME * 255), 0, 255)))
        ve.ser_write_u8(sw, u8(clamp(p.revive / REVIVE_TIME * 255, 0, 255)))
    }
    me := &w.players[slot]
    ve.ser_write_f32(sw, me.hp)
    ve.ser_write_u16(sw, transmute(u16)ev)
    nl := min(len(w.lobs), MAX_LOBS)
    ve.ser_write_u8(sw, u8(nl))
    for &l in w.lobs[len(w.lobs) - nl:] {
        ve.ser_write_u16(sw, q16(l.at.x))
        ve.ser_write_u16(sw, q16(l.at.y))
        ve.ser_write_u8(sw, u8(clamp(l.t / LOB_TIME * 255, 0, 255)))
    }
    nf := min(len(w.fx), MAX_FX)
    ve.ser_write_u8(sw, u8(nf))
    for &f in w.fx[len(w.fx) - nf:] {
        ve.ser_write_u8(sw, u8(f.kind))
        for v in ([4]f32{f.from.x, f.from.y, f.to.x, f.to.y}) { ve.ser_write_u16(sw, q16(v)) }
        ve.ser_write_u8(sw, u8(clamp(f.t / FX_LIFE[f.kind] * 255, 0, 255)))
    }
}

// --- client --------------------------------------------------------------------

Online_Client :: struct {
    cs:         ve.Net_Cs_Client,
    view:       ^World,
    pred:       Pred,
    pilot:      bool, // a bot drives it
    skill:      Skill,
    brain:      Brain,
    snaps_seen: int,
    ticks:      int,
    first_tick: int, // the tick it was welcomed
    round:      u8,
    downs_was:  [MAX_PLAYERS]int,
    revs_was:   [MAX_PLAYERS]int,
    wave_was:   int,
    have_extra: bool,
}

online_client_tick :: proc(c: ^Online_Client, in_: Player_Input, now: i64) {
    c.ticks += 1
    ve.net_cs_client_poll(&c.cs, now)
    if !ve.net_cs_client_connected(&c.cs) { return }
    if c.first_tick == 0 { c.first_tick = c.ticks }
    stale := len(c.cs.extra) == 0 || c.cs.extra[0] != c.round
    if stale { c.cs.auth_new = false }
    ve.net_cs_client_reconcile(&c.cs, &c.pred, pred_load, pred_step, pred_pos)
    f := input_encode(in_)
    ve.net_cs_client_input(&c.cs, f)
    pred_step(&c.pred, f)
    off := ve.net_smooth_step(&c.cs.smooth, DT)
    view_build(c, now, off)
}

view_build :: proc(c: ^Online_Client, now: i64, off: [3]f32) {
    v := c.view
    me := c.cs.slot
    v.me = me
    v.frame += 1
    for &f in v.fx { f.t += DT }
    for i := len(v.fx) - 1; i >= 0; i -= 1 { if v.fx[i].t >= FX_LIFE[v.fx[i].kind] { ordered_remove(&v.fx, i) } }
    for &l in v.lobs { l.t = max(l.t - DT, 0) }
    if me < 0 || me >= SEATS { return }
    if c.pred.have {
        p := &v.players[me]
        p.pos = c.pred.pos + {off.x, off.y}
        p.dash_t, p.dash_cd = c.pred.dash_t, c.pred.dash_cd
    }
    rt := ve.net_cs_client_render_time(&c.cs, now)
    for j in 0 ..< SEATS {
        if j == me { continue }
        e, mode := ve.net_snap_sample(&c.cs.snaps, rt, u32(j), c.cs.clock.extrap_cap)
        if mode == .None { continue }
        c.cs.stats.samples += 1
        if mode == .Extrap { c.cs.stats.extrapolated += 1 }
        p := &v.players[j]
        p.pos, p.face = {e.pos.x, e.pos.y}, e.yaw
        p.hp = f32((e.bits >> 4) & 127) / 127 * PLAYER_HP
        p.down = e.bits & (1 << 11) != 0
        p.dead = e.bits & (1 << 12) != 0
        p.dash_t = e.bits & (1 << 13) != 0 ? DASH_TIME : 0
    }
    // the creatures this client sees, from the newest snapshot's ids
    clear(&v.enemies)
    if sn := ve.net_snap_newest(&c.cs.snaps); sn != nil {
        for &se in sn.ents {
            if se.id < FIRST_ENEMY_ID { continue }
            e, mode := ve.net_snap_sample(&c.cs.snaps, rt, se.id, c.cs.clock.extrap_cap)
            if mode == .None { continue }
            c.cs.stats.samples += 1
            if mode == .Extrap { c.cs.stats.extrapolated += 1 }
            kind := Enemy_Kind(e.bits & 3)
            en := Enemy{id = e.id, kind = kind, gate = u8((e.bits >> 11) & 3), pos = {e.pos.x, e.pos.y}, face = e.yaw}
            en.maxhp = ENEMIES[kind].hp
            en.hp = max(f32((e.bits >> 4) & 127) / 127 * en.maxhp, 0.01)
            append(&v.enemies, en)
        }
    }
    v.events = {}
    if c.cs.stats.snapshots == c.snaps_seen || len(c.cs.extra) == 0 || c.cs.extra[0] != c.round { return }
    c.snaps_seen = c.cs.stats.snapshots
    view_extras(c, c.cs.extra[1:])
}

PLAYER_NAME := [MAX_PLAYERS]string{"Vesper", "Rook", "Juno", "Ash"}

view_extras :: proc(c: ^Online_Client, data: []u8) {
    v := c.view
    r := ve.ser_reader(data)
    v.t = ve.ser_read_f32(&r)
    v.wave = int(ve.ser_read_u8(&r))
    v.break_t = ve.ser_read_f32(&r)
    v.lantern = ve.ser_read_f32(&r)
    v.left = int(ve.ser_read_u16(&r))
    state := ve.ser_read_u8(&r)
    for &p, j in v.players[:SEATS] {
        p.kills = int(ve.ser_read_u16(&r))
        p.downs = int(ve.ser_read_u8(&r))
        p.revives = int(ve.ser_read_u8(&r))
        p.bleed = f32(ve.ser_read_u8(&r)) / 255 * BLEED_TIME
        p.revive = f32(ve.ser_read_u8(&r)) / 255 * REVIVE_TIME
        if c.have_extra && p.downs > c.downs_was[j] { log_push(v, fmt.tprintf("%s is down: stand by them to revive", PLAYER_NAME[j])) }
        c.downs_was[j] = p.downs
        if c.have_extra && p.revives > c.revs_was[j] { log_push(v, fmt.tprintf("%s got a teammate back up", PLAYER_NAME[j])) }
        c.revs_was[j] = p.revives
    }
    if c.have_extra && v.wave > c.wave_was { log_push(v, fmt.tprintf("Wave %d of %d", v.wave, WAVES)) }
    c.wave_was = v.wave
    me := &v.players[v.me]
    me.hp = ve.ser_read_f32(&r)
    me.down = me.hp <= 0 && v.players[v.me].bleed > 0
    me.dead = me.hp <= 0 && !me.down
    v.events += transmute(bit_set[Event])ve.ser_read_u16(&r)
    clear(&v.lobs)
    nl := int(ve.ser_read_u8(&r)) // read once: a range bound is evaluated every iteration
    for _ in 0 ..< nl {
        l: Lob
        l.at.x = f32(ve.ser_read_u16(&r)) / FX_Q
        l.at.y = f32(ve.ser_read_u16(&r)) / FX_Q
        l.t = f32(ve.ser_read_u8(&r)) / 255 * LOB_TIME
        append(&v.lobs, l)
    }
    clear(&v.fx)
    nf := int(ve.ser_read_u8(&r))
    for _ in 0 ..< nf {
        f: Fx
        f.kind = Fx_Kind(ve.ser_read_u8(&r))
        q: [4]f32
        for k in 0 ..< 4 { q[k] = f32(ve.ser_read_u16(&r)) / FX_Q }
        f.from, f.to = {q[0], q[1]}, {q[2], q[3]}
        f.t = f32(ve.ser_read_u8(&r)) / 255 * FX_LIFE[f.kind]
        append(&v.fx, f)
    }
    if state != 0 && !v.over {
        v.over, v.won = true, state == 1
        v.events += {v.won ? .Won : .Lost}
    }
    c.have_extra = true
}

// --- the session: a listen server and its clients ---------------------------

Online :: struct {
    server:  Online_Server,
    clients: [dynamic]^Online_Client,
    tick:    int,
    seed:    u64,
    cond:    Net_Conditions,
}

client_view :: proc(c: ^Online_Client, seed: u64) {
    c.view = new(World)
    world_init(c.view, seed, SEATS, true)
    c.pred = {}
    c.brain = {}
    c.downs_was = {}
    c.revs_was = {}
    c.wave_was = 0
    c.have_extra = false
}

// pilots: which clients a bot drives (the others take online_step's inputs);
// skills: the bots' skills.
online_make :: proc(o: ^Online, seed: u64, pilots: [SEATS]bool, cond: Net_Conditions, skills: [SEATS]Skill) -> bool {
    o.seed, o.cond = seed, cond
    s := &o.server
    s.sec = ve.net_secure_server_from_seed(seed ~ 0x0c00_5eed, MATCH_ID)
    server_world(s, seed)
    if !ve.net_cs_server_open(&s.cs, 0, HZ, SNAP_EVERY, NET_LO, NET_HI, &s.sec, SEATS) { return false }
    if cond.latency_ms > 0 || cond.loss > 0 { ve.net_udp_simulate(&s.cs.host, cond.latency_ms, cond.jitter_ms, cond.loss, seed * 31 + 7) }
    for i in 0 ..< SEATS {
        c := new(Online_Client)
        append(&o.clients, c)
        client_view(c, seed)
        c.pilot = pilots[i]
        c.skill = skills[i]
        tok := ve.net_token_issue(s.sec.token_secret[:], {match_id = MATCH_ID, client_id = u64(i + 1)})
        if !ve.net_cs_client_open_secure(&c.cs, {net.IP4_Loopback, s.cs.host.port}, NET_LO, NET_HI, s.sec.static_pub, tok) { return false }
        if cond.latency_ms > 0 || cond.loss > 0 { ve.net_udp_simulate(&c.cs.host, cond.latency_ms, cond.jitter_ms, cond.loss, seed * 31 + 100 + u64(i)) }
    }
    return true
}

// A new match on the same connections: the server's World and every view
// start over from `seed`.
online_restart :: proc(o: ^Online, seed: u64) {
    o.seed = seed
    s := &o.server
    server_world_free(s)
    server_world(s, seed)
    s.ev = {}
    s.round += 1
    for c in o.clients {
        world_destroy(c.view)
        free(c.view)
        client_view(c, seed)
        c.round = s.round
        c.cs.snaps.count = 0
        clear(&c.cs.auth)
        c.cs.auth_new = false
    }
}

online_destroy :: proc(o: ^Online) {
    for c in o.clients {
        ve.net_cs_client_close(&c.cs)
        world_destroy(c.view)
        free(c.view)
        free(c)
    }
    delete(o.clients)
    ve.net_cs_server_close(&o.server.cs)
    server_world_free(&o.server)
    ve.ser_writer_destroy(&o.server.sw)
    delete(o.server.ents)
    delete(o.server.near)
}

online_now :: proc(o: ^Online) -> i64 { return i64(o.tick) * 1000 / HZ }

// One 60 Hz tick of everything: the server, then each client (a local one
// with its input from ins, the others with their bots).
online_step :: proc(o: ^Online, ins: [SEATS]Player_Input) {
    now := online_now(o)
    online_server_tick(&o.server, now)
    for c, i in o.clients {
        ci := ins[i]
        if c.pilot { ci = c.cs.slot >= 0 ? brain_input(c.view, c.cs.slot, &c.brain, c.skill) : {} }
        online_client_tick(c, ci, now)
    }
    o.tick += 1
}

// The overlay numbers of client i (bandwidth over the session).
online_overlay :: proc(o: ^Online, i: int) -> ve.Net_Overlay_Info {
    c := o.clients[i]
    n := ve.net_cs_client_overlay_info(&c.cs)
    secs := f32(max(c.ticks - c.first_tick, 1)) / HZ
    st := ve.net_udp_stats(&c.cs.host, c.cs.conn)
    n.up_bps = f32(st.bytes_sent) / secs
    n.down_bps = f32(st.bytes_recv) / secs
    return n
}
