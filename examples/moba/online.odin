package moba

// The match is always online: one process runs a listen server (the
// authoritative World; the red heroes are its bots) and two clients on
// their own UDP sockets on 127.0.0.1 with sealed packets (a pinned server
// key and a connect token each): the player and a bot teammate on blue.
//
//   client: sends its input every 60 Hz tick (with the 8 before it), moves
//           its own hero at once (hero_move: prediction) and on each
//           snapshot loads the server's state of its hero and re-applies
//           the inputs the server has not seen (reconciliation; Net_Smooth
//           hides the jump). Attacks and abilities are the server's: their
//           results come back in the snapshot. Everything else is drawn
//           from the snapshot buffer a little in the past (interpolation).
//   server: takes each seat's inputs through a jitter queue, steps the
//           World, and every third tick (20 Hz) sends each client a
//           snapshot: its own hero in full; the other heroes; the minions
//           in its area of interest (engine aoi.odin, the nearest MAX_ENTS);
//           in the extras the clock, tower health, the scoreboard, its own
//           health, mana and cooldowns, its events and the effects.
//
// A client's view is a World (`view`) the renderer, the HUD, the sound and
// the bots read; nothing in it is simulated.

import "core:fmt"
import "core:math"
import "core:net"
import "core:slice"
import "core:time"
import ve "voidengine:core"

SNAP_EVERY :: 3 // 20 Hz
NET_LO :: [3]f32{-2, -2, -1}
NET_HI :: [3]f32{MAP + 2, MAP + 2, 1}
MATCH_ID :: 0x0b0a_1a4e
AOI_RADIUS :: f32(30)
MAX_ENTS :: 56
MAX_FX :: 14
SEATS :: 2 // blue heroes on clients

Net_Conditions :: struct {
    latency_ms, jitter_ms: f64, // one way, every socket
    loss:                  f32,
}
NET_DEFAULT :: Net_Conditions{latency_ms = 30, jitter_ms = 4, loss = 0.01}

// Set by main.odin from the command line.
net_cond := NET_DEFAULT
net_stats_on := false

// --- the input on the wire ---------------------------------------------------

input_encode :: proc(in_: Hero_Input) -> (f: ve.Input_Frame) {
    ve.input_frame_set_axis(&f, 0, in_.move.x)
    ve.input_frame_set_axis(&f, 1, in_.move.y)
    if in_.attack { f.buttons |= 1 }
    for k in 0 ..< 4 { if in_.ability[k] { f.buttons |= 2 << uint(k) } }
    return
}

input_decode :: proc(f: ve.Input_Frame) -> (in_: Hero_Input) {
    in_.move = {ve.input_frame_axis(f, 0), ve.input_frame_axis(f, 1)}
    in_.attack = f.buttons & 1 != 0
    for k in 0 ..< 4 { in_.ability[k] = f.buttons & (2 << uint(k)) != 0 }
    return
}

// --- the own hero (server -> its client) and its prediction --------------------

own_write :: proc(w: ^ve.Ser_Writer, h: ^Hero) {
    ve.ser_write_f32(w, h.pos.x)
    ve.ser_write_f32(w, h.pos.y)
    ve.ser_write_f32(w, h.speed)
    ve.ser_write_u8(w, hero_alive(h) ? 0 : 1)
}

Pred :: struct {
    pos:   [2]f32,
    speed: f32,
    dead:  bool,
    have:  bool,
}

pred_load :: proc(user: rawptr, state: []u8) {
    p := (^Pred)(user)
    r := ve.ser_reader(state)
    p.pos.x = ve.ser_read_f32(&r)
    p.pos.y = ve.ser_read_f32(&r)
    p.speed = ve.ser_read_f32(&r)
    p.dead = ve.ser_read_u8(&r) != 0
    p.have = true
}

pred_step :: proc(user: rawptr, f: ve.Input_Frame) {
    p := (^Pred)(user)
    if !p.have || p.dead { return }
    p.pos = hero_move(p.pos, input_decode(f).move, p.speed)
}

pred_pos :: proc(user: rawptr) -> [3]f32 {
    p := (^Pred)(user)
    return {p.pos.x, p.pos.y, 0}
}

// --- entity bits ---------------------------------------------------------------

ent_bits :: proc(kind: Kind, team: u8, hpf: f32, level: int, dead, casting, haste: bool, lane: Lane) -> u32 {
    b := u32(kind) | u32(team) << 3 | u32(clamp(math.ceil(hpf * 127), 0, 127)) << 4 | u32(clamp(level, 0, 15)) << 11
    if dead { b |= 1 << 15 }
    if casting { b |= 1 << 16 }
    if haste { b |= 1 << 17 }
    return b | u32(lane) << 18
}

// --- server --------------------------------------------------------------------

Near :: struct {
    i: int,
    d: f32,
}

Online_Server :: struct {
    cs:       ve.Net_Cs_Server,
    sec:      ve.Net_Secure_Server,
    w:        ^World,
    aoi:      ve.Aoi_World,
    aoi_ids:  [dynamic]u32, // minions in the AOI world
    brains:   [HEROES]Brain,
    skills:   [HEROES]Skill,
    seats:    int,
    sw:       ve.Ser_Writer,
    ents:     [dynamic]ve.Net_Snap_Entity,
    near:     [dynamic]Near,
    inbuf:    [16]ve.Input_Frame,
    ev:       [HEROES]bit_set[Event],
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
    world_init(s.w, seed)
    s.w.me = -1
    ve.aoi_init(&s.aoi, 16, 4)
    for _ in 0 ..< s.seats { ve.aoi_add_client(&s.aoi, {}, AOI_RADIUS) }
    s.brains = {}
    clear(&s.aoi_ids)
}

server_world_free :: proc(s: ^Online_Server) {
    ve.aoi_destroy(&s.aoi)
    world_destroy(s.w)
    free(s.w)
}

// The minions in the AOI world follow the World's (removed when they fall).
aoi_sync :: proc(s: ^Online_Server) {
    w := s.w
    live := w.units[TOWERS:]
    keep := 0
    for id in s.aoi_ids {
        _, found := slice.binary_search_by(live, id, proc(u: Unit, id: u32) -> slice.Ordering { return slice.cmp(u.id, id) })
        if found { s.aoi_ids[keep] = id; keep += 1 } else { ve.aoi_remove(&s.aoi, id) }
    }
    resize(&s.aoi_ids, keep)
    newest := keep > 0 ? s.aoi_ids[keep - 1] : 0
    for &u in live {
        ve.aoi_set(&s.aoi, u.id, u.pos)
        if u.id > newest { append(&s.aoi_ids, u.id) } // ids only grow: the new ones
    }
    for i in 0 ..< s.seats { ve.aoi_move_client(&s.aoi, i, w.heroes[i].pos) }
    ve.aoi_update(&s.aoi)
}

online_server_tick :: proc(s: ^Online_Server, now: i64) {
    t0 := time.tick_now()
    defer { s.step_ns += i64(time.tick_since(t0)); s.ticks += 1 }
    ve.net_cs_server_poll(&s.cs, now)
    w := s.w
    ins: [HEROES]Hero_Input
    for hi in s.seats ..< HEROES { ins[hi] = brain_input(w, hi, &s.brains[hi], s.skills[hi]) }
    for slot in 0 ..< s.seats {
        if !s.cs.peers[slot].active { continue }
        n := ve.net_cs_server_inputs(&s.cs, slot, s.inbuf[:])
        if n == 0 { continue }
        h := &w.heroes[slot]
        last := input_decode(s.inbuf[n - 1])
        // a burst: the extra inputs move (as the client predicted them); their presses carry over
        for k in 0 ..< n - 1 {
            e := input_decode(s.inbuf[k])
            if hero_alive(h) && !w.over { h.pos = hero_move(h.pos, e.move, ve.stat_get(&w.db, &h.c, w.st.speed)) }
            last.attack ||= e.attack
            for a in 0 ..< 4 { last.ability[a] ||= e.ability[a] }
        }
        ins[slot] = last
    }
    world_step(w, ins[:])
    for slot in 0 ..< s.seats {
        s.ev[slot] += w.heroes[slot].ev + (w.events & {.Wave, .Tower_Down, .Hero_Down, .Minion_Down})
        w.heroes[slot].ev = {}
    }
    for &h in w.heroes[s.seats:] { h.ev = {} }
    w.events = {}
    if ve.net_cs_server_snap_due(&s.cs) {
        aoi_sync(s)
        for slot in 0 ..< s.seats {
            if !s.cs.peers[slot].active { continue }
            server_snapshot(s, slot)
        }
    }
    ve.net_cs_server_end_tick(&s.cs)
}

server_snapshot :: proc(s: ^Online_Server, slot: int) {
    w := s.w
    me := &w.heroes[slot]
    clear(&s.ents)
    for &h, j in w.heroes {
        if j == slot { continue }
        bits := ent_bits(.Hero, h.team, h.hp / max(h.hpmax, 1), h.level, !hero_alive(&h), h.casting, h.haste, h.lane)
        append(&s.ents, ve.Net_Snap_Entity{id = u32(j), pos = {h.pos.x, h.pos.y, 0}, yaw = h.face, bits = bits})
    }
    clear(&s.near)
    vis := &s.aoi.clients[slot].visible
    for i in TOWERS ..< len(w.units) {
        u := &w.units[i]
        if vis[u.id] { append(&s.near, Near{i, dist(u.pos, me.pos)}) }
    }
    if len(s.near) > MAX_ENTS {
        slice.sort_by(s.near[:], proc(a, b: Near) -> bool { return a.d < b.d || (a.d == b.d && a.i < b.i) })
        resize(&s.near, MAX_ENTS)
        slice.sort_by(s.near[:], proc(a, b: Near) -> bool { return a.i < b.i })
    }
    for n in s.near {
        u := &w.units[n.i]
        append(&s.ents, ve.Net_Snap_Entity{id = u.id, pos = {u.pos.x, u.pos.y, 0}, yaw = u.face, bits = ent_bits(u.kind, u.team, u.hp / u.maxhp, 0, false, false, false, u.lane)})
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

FX_Q :: f32(800) // fx positions: 1/800 unit steps

// The clock, towers, scoreboard, own state, events and effects.
extra_write :: proc(sw: ^ve.Ser_Writer, w: ^World, slot: int, ev: bit_set[Event]) {
    ve.ser_write_f32(sw, w.t)
    ve.ser_write_u16(sw, u16(w.wave))
    ve.ser_write_f32(sw, w.wave_t)
    ve.ser_write_u8(sw, u8(w.winner + 1))
    for i in 0 ..< TOWERS { ve.ser_write_u16(sw, u16(math.ceil(w.units[i].hp))) }
    for &h in w.heroes {
        ve.ser_write_u8(sw, u8(min(h.kills, 255)))
        ve.ser_write_u8(sw, u8(min(h.deaths, 255)))
        ve.ser_write_u8(sw, u8(h.level))
        ve.ser_write_u8(sw, u8(clamp(math.ceil(h.mana / max(h.manamax, 1) * 255), 0, 255)))
        ve.ser_write_u16(sw, u16(min(h.minions, 65535)))
    }
    me := &w.heroes[slot]
    ve.ser_write_f32(sw, me.hp)
    ve.ser_write_f32(sw, me.hpmax)
    ve.ser_write_f32(sw, me.mana)
    ve.ser_write_f32(sw, me.manamax)
    for k in 0 ..< 4 { ve.ser_write_u8(sw, u8(clamp(math.ceil(me.cd[k] * 255), 0, 255))) }
    ve.ser_write_u8(sw, (me.haste ? 1 : 0) | (me.mend ? 2 : 0) | (me.casting ? 4 : 0))
    ve.ser_write_u16(sw, u16(me.xp))
    ve.ser_write_f32(sw, me.dead_s)
    ve.ser_write_u16(sw, transmute(u16)ev)
    nf := min(len(w.fx), MAX_FX)
    ve.ser_write_u8(sw, u8(nf))
    for &f in w.fx[len(w.fx) - nf:] {
        ve.ser_write_u8(sw, u8(f.kind) | f.team << 4)
        for v in ([4]f32{f.from.x, f.from.y, f.to.x, f.to.y}) { ve.ser_write_u16(sw, u16(clamp(v * FX_Q, 0, 65535))) }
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
    tower_was:  [TOWERS]f32,
    deaths_was: [HEROES]int,
    have_extra: bool,
}

online_client_tick :: proc(c: ^Online_Client, in_: Hero_Input, now: i64) {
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

est_hpmax :: proc(level: int) -> f32 { return 900 + LEVEL_HP * f32(level - 1) }

view_build :: proc(c: ^Online_Client, now: i64, off: [3]f32) {
    v := c.view
    me := c.cs.slot
    v.me = me
    v.frame += 1
    for &f in v.fx { f.t += DT }
    for i := len(v.fx) - 1; i >= 0; i -= 1 { if v.fx[i].t >= FX_LIFE[v.fx[i].kind] { ordered_remove(&v.fx, i) } }
    if me < 0 || me >= HEROES { return }
    if c.pred.have {
        h := &v.heroes[me]
        h.pos = c.pred.pos + {off.x, off.y}
        h.speed = c.pred.speed
    }
    rt := ve.net_cs_client_render_time(&c.cs, now)
    for j in 0 ..< HEROES {
        if j == me { continue }
        e, mode := ve.net_snap_sample(&c.cs.snaps, rt, u32(j), c.cs.clock.extrap_cap)
        if mode == .None { continue }
        c.cs.stats.samples += 1
        if mode == .Extrap { c.cs.stats.extrapolated += 1 }
        h := &v.heroes[j]
        h.pos, h.face = {e.pos.x, e.pos.y}, e.yaw
        h.level = max(int(e.bits >> 11) & 15, 1)
        h.hpmax = est_hpmax(h.level)
        h.hp = f32((e.bits >> 4) & 127) / 127 * h.hpmax
        h.dead_s = e.bits & (1 << 15) != 0 ? 1 : 0
        h.casting = e.bits & (1 << 16) != 0
        h.haste = e.bits & (1 << 17) != 0
    }
    // the minions this client sees, from the newest snapshot's ids
    resize(&v.units, TOWERS)
    if sn := ve.net_snap_newest(&c.cs.snaps); sn != nil {
        for &se in sn.ents {
            if se.id < FIRST_MINION_ID { continue }
            e, mode := ve.net_snap_sample(&c.cs.snaps, rt, se.id, c.cs.clock.extrap_cap)
            if mode == .None { continue }
            c.cs.stats.samples += 1
            if mode == .Extrap { c.cs.stats.extrapolated += 1 }
            kind := Kind(e.bits & 7)
            u := Unit{id = e.id, kind = kind, team = u8((e.bits >> 3) & 1), lane = Lane((e.bits >> 18) & 3), pos = {e.pos.x, e.pos.y}, face = e.yaw, last_hero = -1}
            u.maxhp = kind == .Ranged ? 210 : 300
            u.hp = max(f32((e.bits >> 4) & 127) / 127 * u.maxhp, 0.01)
            u.range = kind == .Ranged ? 5 : 1.3
            append(&v.units, u)
        }
    }
    v.events = {}
    if c.cs.stats.snapshots == c.snaps_seen || len(c.cs.extra) == 0 || c.cs.extra[0] != c.round { return }
    c.snaps_seen = c.cs.stats.snapshots
    view_extras(c, c.cs.extra[1:])
}

view_extras :: proc(c: ^Online_Client, data: []u8) {
    v := c.view
    r := ve.ser_reader(data)
    v.t = ve.ser_read_f32(&r)
    v.wave = int(ve.ser_read_u16(&r))
    v.wave_t = ve.ser_read_f32(&r)
    v.winner = int(ve.ser_read_u8(&r)) - 1
    for i in 0 ..< TOWERS {
        u := &v.units[i]
        u.hp = f32(ve.ser_read_u16(&r))
        if c.have_extra && c.tower_was[i] > 0 && u.hp <= 0 {
            log_push(v, fmt.tprintf("%s %s fell", TEAM_NAME[u.team], tower_name(u)))
        }
        c.tower_was[i] = u.hp
        if u.hp <= 0 && u.maxhp > 0 { u.maxhp = -u.maxhp }
    }
    v.kills = {}
    for &h, j in v.heroes {
        h.kills = int(ve.ser_read_u8(&r))
        h.deaths = int(ve.ser_read_u8(&r))
        h.level = int(ve.ser_read_u8(&r))
        h.manamax = 300 + LEVEL_MANA * f32(h.level - 1)
        h.mana = f32(ve.ser_read_u8(&r)) / 255 * h.manamax
        h.minions = int(ve.ser_read_u16(&r))
        v.kills[h.team] += h.kills
        if c.have_extra && h.deaths > c.deaths_was[j] {
            log_push(v, fmt.tprintf("%s (%s) is down", HERO_NAME[j], TEAM_NAME[h.team]))
        }
        c.deaths_was[j] = h.deaths
    }
    me := &v.heroes[v.me]
    me.hp = ve.ser_read_f32(&r)
    me.hpmax = ve.ser_read_f32(&r)
    me.mana = ve.ser_read_f32(&r)
    me.manamax = ve.ser_read_f32(&r)
    for k in 0 ..< 4 { me.cd[k] = f32(ve.ser_read_u8(&r)) / 255 }
    fl := ve.ser_read_u8(&r)
    me.haste, me.mend, me.casting = fl & 1 != 0, fl & 2 != 0, fl & 4 != 0
    me.xp = int(ve.ser_read_u16(&r))
    me.dead_s = ve.ser_read_f32(&r)
    v.events += transmute(bit_set[Event])ve.ser_read_u16(&r)
    clear(&v.fx)
    nf := int(ve.ser_read_u8(&r)) // read once: a range bound is evaluated every iteration
    for _ in 0 ..< nf {
        f: Fx
        kt := ve.ser_read_u8(&r)
        f.kind, f.team = Fx_Kind(kt & 15), kt >> 4
        q: [4]f32
        for k in 0 ..< 4 { q[k] = f32(ve.ser_read_u16(&r)) / FX_Q }
        f.from, f.to = {q[0], q[1]}, {q[2], q[3]}
        f.t = f32(ve.ser_read_u8(&r)) / 255 * FX_LIFE[f.kind]
        append(&v.fx, f)
    }
    if v.winner >= 0 && !v.over {
        v.over = true
        v.events += {v.winner == int(me.team) ? .Won : .Lost}
    }
    c.have_extra = true
}

tower_name :: proc(u: ^Unit) -> string {
    if u.kind == .Nexus { return "nexus" }
    lanes := [Lane]string{.Top = "top", .Mid = "mid", .Bot = "bottom"}
    return fmt.tprintf("%s %s tower", u.tier == 1 ? "outer" : "inner", lanes[u.lane])
}

// --- the session: a listen server and its clients ---------------------------

Online :: struct {
    server:  Online_Server,
    clients: [dynamic]^Online_Client,
    local:   bool, // client 0 takes the player's input
    tick:    int,
    seed:    u64,
    cond:    Net_Conditions,
}

client_view :: proc(c: ^Online_Client, seed: u64) {
    c.view = new(World)
    world_init(c.view, seed, true)
    c.view.me = -1
    c.pred = {}
    c.brain = {}
    c.tower_was = {}
    c.deaths_was = {}
    c.have_extra = false
}

// skills: what drives each client (index 0 is the player's when local).
online_make :: proc(o: ^Online, seed: u64, local: bool, cond: Net_Conditions, skills: [SEATS]Skill) -> bool {
    o.seed, o.local, o.cond = seed, local, cond
    s := &o.server
    s.seats = SEATS
    s.skills = {.Good, .Good, .Bot, .Bot}
    s.sec = ve.net_secure_server_from_seed(seed ~ 0x0b0a_5eed, MATCH_ID)
    server_world(s, seed)
    if !ve.net_cs_server_open(&s.cs, 0, HZ, SNAP_EVERY, NET_LO, NET_HI, &s.sec, SEATS) { return false }
    if cond.latency_ms > 0 || cond.loss > 0 { ve.net_udp_simulate(&s.cs.host, cond.latency_ms, cond.jitter_ms, cond.loss, seed * 31 + 7) }
    for i in 0 ..< SEATS {
        c := new(Online_Client)
        append(&o.clients, c)
        client_view(c, seed)
        c.pilot = !(local && i == 0)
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
    delete(o.server.aoi_ids)
}

online_now :: proc(o: ^Online) -> i64 { return i64(o.tick) * 1000 / HZ }

// One 60 Hz tick of everything: the server, then each client (the local
// one with the player's input, the others with their bots).
online_step :: proc(o: ^Online, in_: Hero_Input) {
    now := online_now(o)
    online_server_tick(&o.server, now)
    for c in o.clients {
        ci := in_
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
