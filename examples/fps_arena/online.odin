package fps_arena

// Online play: the arena over the engine's client-server netcode
// (net_session.odin) on 127.0.0.1. One process runs a listen server (the
// authoritative arena: every human seat is a fighter, the empty ones are
// the usual bots) and its clients, each on its own UDP socket with sealed
// packets (net_secure.odin: a pinned server key and a connect token each).
//
//   client: samples its input every 60 Hz tick, sends it (with the 8 before
//           it), moves its own fighter at once (player_move: prediction) and
//           on each snapshot loads the server's state of its fighter and
//           re-applies the inputs the server has not seen (reconciliation;
//           Net_Smooth hides the jump). Everyone else is drawn from the
//           snapshot buffer a little in the past (interpolation, adaptive
//           delay, extrapolation capped at 0.1 s).
//   server: takes each seat's inputs through a jitter queue, rewinds the
//           others to where the shooter saw them for its shots (lag
//           compensation from the render time the client reports), steps,
//           and sends every client a snapshot every other tick: its own
//           fighter in full, the others quantised, the scores, tracers,
//           rockets, blasts, pickups and its events.
//
// The view a client draws is an Arena (`view`) with its own fighter at index
// 0, so the renderer, HUD, sound and the round's rule are the ones of the
// single-player game. Simulated latency, jitter and loss (Net_Link) sit on
// every socket. A bot client plays the second seat in the window.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:net"
import "core:time"
import ve "voidengine:core"

START_ONLINE :: false // the fpsonline kind (tools/new-game.sh) sets this: the window, shots and checks play online

// A fighter's bits in a snapshot: health in the low byte, then flags.
SNAP_DEAD :: u32(0x100)
SNAP_GROUNDED :: u32(0x200) // stands on something: the others see its jumps and falls

SNAP_EVERY :: 2 // a snapshot every other tick (30 Hz)
NET_LO :: [3]f32{-2, -2, -2}
NET_HI :: [3]f32{SIZE + 2, 10, SIZE + 2}
LOOK_SCALE :: f32(0.25) // radians per step at a full look axis (15 rad/s)
REWIND_MAX :: 0.3       // lag compensation reaches this far back, s
HIST :: 40
MATCH_ID :: 0x5eed_a12e

Net_Conditions :: struct {
    latency_ms, jitter_ms: f64, // one way, every socket
    loss:                  f32,
}
NET_DEFAULT :: Net_Conditions{latency_ms = 30, jitter_ms = 4, loss = 0.01}

// Set by main.odin from the command line.
want_online := START_ONLINE
net_cond := NET_DEFAULT
net_stats_on := false

// --- the input on the wire ---------------------------------------------------

BTN_JUMP :: 0
BTN_FIRE :: 1
BTN_RELOAD :: 2
BTN_ADS :: 3
BTN_NEXT :: 4

input_encode :: proc(in_: Player_Input) -> (f: ve.Input_Frame) {
    ve.input_frame_set_axis(&f, 0, in_.move.x)
    ve.input_frame_set_axis(&f, 1, in_.move.y)
    ve.input_frame_set_axis(&f, 2, in_.look.x / LOOK_SCALE)
    ve.input_frame_set_axis(&f, 3, in_.look.y / LOOK_SCALE)
    if in_.jump { f.buttons |= 1 << BTN_JUMP }
    if in_.fire { f.buttons |= 1 << BTN_FIRE }
    if in_.reload { f.buttons |= 1 << BTN_RELOAD }
    if in_.ads { f.buttons |= 1 << BTN_ADS }
    if in_.next { f.buttons |= 1 << BTN_NEXT }
    f.buttons |= u32(min(max(in_.slot, 0), 7)) << 5
    return
}

// Client and server both act on the decoded input (the same numbers).
input_decode :: proc(f: ve.Input_Frame) -> (in_: Player_Input) {
    in_.move = {ve.input_frame_axis(f, 0), ve.input_frame_axis(f, 1)}
    in_.look = {ve.input_frame_axis(f, 2), ve.input_frame_axis(f, 3)} * LOOK_SCALE
    in_.jump = ve.input_frame_button(f, BTN_JUMP)
    in_.fire = ve.input_frame_button(f, BTN_FIRE)
    in_.reload = ve.input_frame_button(f, BTN_RELOAD)
    in_.ads = ve.input_frame_button(f, BTN_ADS)
    in_.next = ve.input_frame_button(f, BTN_NEXT)
    in_.slot = int((f.buttons >> 5) & 7)
    return
}

// --- the own fighter's state (server -> its client) ---------------------------

own_write :: proc(w: ^ve.Ser_Writer, b: ^Fighter) {
    append(&w.buf, ..mem.ptr_to_bytes(&b.k))
    ve.ser_write_f32(w, b.yaw)
    ve.ser_write_f32(w, b.pitch)
    ve.ser_write_f32(w, b.dead_s)
    ve.ser_write_i32(w, i32(b.hp))
    ve.ser_write_f32(w, b.recoil.x)
    ve.ser_write_f32(w, b.recoil.y)
    append(&w.buf, ..mem.ptr_to_bytes(&b.rig))
}

OWN_SIZE :: size_of(ve.R3D_Kcc) + 6 * 4 + size_of(ve.Weapon_Rig)

// What a client predicts: its fighter on the static world, and its
// weapons (recoil, ammo, reload, switching: rig_step), so the view kicks and
// the gun fires at once. Hits, damage and pickups stay the server's.
Pred :: struct {
    world:  ^ve.R3D_Collision_World,
    db:     ^ve.Weapon_Db,
    f:      Fighter,
    have:   bool, // an authoritative state arrived
    live:   bool, // the step of a new input (not a replay): its events count
    events: bit_set[Event],
}

// The events a client predicts for itself (the server's copies are dropped).
PREDICTED :: bit_set[Event]{.Fire, .Jump, .Reload, .Reload_Cancel, .Empty, .Switch}

pred_load :: proc(user: rawptr, state: []u8) {
    p := (^Pred)(user)
    if len(state) < OWN_SIZE { return }
    mem.copy(&p.f.k, raw_data(state), size_of(ve.R3D_Kcc))
    r := ve.ser_reader(state[size_of(ve.R3D_Kcc):])
    p.f.yaw = ve.ser_read_f32(&r)
    p.f.pitch = ve.ser_read_f32(&r)
    p.f.dead_s = ve.ser_read_f32(&r)
    p.f.hp = int(ve.ser_read_i32(&r))
    p.f.recoil = {ve.ser_read_f32(&r), ve.ser_read_f32(&r)}
    mem.copy(&p.f.rig, raw_data(state[size_of(ve.R3D_Kcc) + 24:]), size_of(ve.Weapon_Rig))
    for k in 0 ..< min(max(p.f.rig.count, 0), ve.WEAPON_MAX_SLOTS) { if d := p.f.rig.slots[k].def; d < 0 || d >= len(p.db.weapons) { p.f.rig = {}; break } } // never a weapon this build does not have
    p.have = true
}

pred_step :: proc(user: rawptr, f: ve.Input_Frame) {
    p := (^Pred)(user)
    if !p.have || p.f.dead_s > 0 { return }
    in_ := input_decode(f)
    jumped := player_move(p.world, &p.f, in_)
    st := rig_step(p.db, &p.f, in_)
    if !p.live { return }
    if jumped { p.events += {.Jump} }
    if .Fire in st.events { p.events += {.Fire} }
    if .Reload_Start in st.events { p.events += {.Reload} }
    if .Reload_Cancel in st.events { p.events += {.Reload_Cancel} }
    if .Dry_Fire in st.events { p.events += {.Empty} }
    if .Switch_Start in st.events { p.events += {.Switch} }
}

pred_pos :: proc(user: rawptr) -> [3]f32 { return (^Pred)(user).f.k.pos }

// --- server --------------------------------------------------------------------

Hist_Entry :: struct {
    t:   f64,
    pos: [FIGHTERS][3]f32,
}

Online_Server :: struct {
    cs:      ve.Net_Cs_Server,
    sec:     ve.Net_Secure_Server,
    arena:   ^Arena,
    hist:    [HIST]Hist_Entry,
    hist_n:  int,
    ev:      [FIGHTERS]bit_set[Event], // events per seat since its last snapshot
    w:       ve.Ser_Writer,
    ents:    [dynamic]ve.Net_Snap_Entity,
    inbuf:   [16]ve.Input_Frame,
    step_ns: i64, // time spent in server ticks (cost)
    ticks:   int,
    rewinds: int, // shots taken with the others rewound
    round:   u8,  // bumped by a restart; snapshots carry it so a client drops the old round's
}

// Where everyone stood at server time t (lerp in the history).
hist_at :: proc(s: ^Online_Server, t_: f64) -> (pos: [FIGHTERS][3]f32, ok: bool) {
    n := min(s.hist_n, HIST)
    if n == 0 { return }
    newest := &s.hist[(s.hist_n - 1) % HIST]
    t := max(t_, newest.t - REWIND_MAX)
    if t >= newest.t { return newest.pos, true }
    for k in 1 ..< n {
        a := &s.hist[(s.hist_n - 1 - k) % HIST]
        b := &s.hist[(s.hist_n - k) % HIST]
        if a.t <= t {
            u := f32((t - a.t) / max(b.t - a.t, 1e-6))
            for j in 0 ..< FIGHTERS { pos[j] = linalg.lerp(a.pos[j], b.pos[j], u) }
            return pos, true
        }
    }
    return s.hist[(s.hist_n - n) % HIST].pos, true
}

online_server_tick :: proc(s: ^Online_Server, now: i64) {
    t0 := time.tick_now()
    defer { s.step_ns += i64(time.tick_since(t0)); s.ticks += 1 }
    ve.net_cs_server_poll(&s.cs, now)
    a := s.arena
    ins: [FIGHTERS]Player_Input
    a.lag_on = {}
    for slot in 0 ..< a.humans {
        if !s.cs.peers[slot].active { continue }
        n := ve.net_cs_server_inputs(&s.cs, slot, s.inbuf[:])
        if n == 0 { continue }
        b := &a.bots[slot]
        // a burst: the extra inputs only move (as the client predicted them)
        for k in 0 ..< n - 1 { if b.dead_s == 0 { player_move(&a.world, b, input_decode(s.inbuf[k])) } }
        ins[slot] = input_decode(s.inbuf[n - 1])
        // the render time sent with the newest input, back to the one applied now
        q := &s.cs.peers[slot].inputs
        if vt := s.cs.peers[slot].view_time - f64(ve.net_input_queue_backlog(q)) / HZ; vt > 0 && ins[slot].fire {
            if pos, ok := hist_at(s, vt); ok { a.lag_pos[slot], a.lag_on[slot] = pos, true; s.rewinds += 1 }
        }
    }
    step_all(a, ins[:])
    for slot in 0 ..< a.humans { s.ev[slot] += a.fev[slot] + (a.events & {.Bot_Fire, .Explode}) }
    h := &s.hist[s.hist_n % HIST]
    h.t = ve.net_cs_server_time(&s.cs)
    for &b, j in a.bots { h.pos[j] = b.k.pos }
    s.hist_n += 1
    if ve.net_cs_server_snap_due(&s.cs) {
        for slot in 0 ..< a.humans {
            if !s.cs.peers[slot].active { continue }
            clear(&s.ents)
            for &b, j in a.bots {
                if j == slot { continue }
                bits := u32(max(b.hp, 0)) & 0xff
                if b.dead_s > 0 { bits |= SNAP_DEAD }
                if b.k.on_floor { bits |= SNAP_GROUNDED }
                append(&s.ents, ve.Net_Snap_Entity{id = u32(j), pos = b.k.pos, yaw = b.yaw, bits = bits})
            }
            clear(&s.w.buf)
            own_write(&s.w, &a.bots[slot])
            own_len := len(s.w.buf)
            ve.ser_write_u8(&s.w, s.round)
            extra_write(&s.w, a, s.ev[slot])
            own := make([]u8, own_len, context.temp_allocator)
            copy(own, s.w.buf[:own_len])
            extra := make([]u8, len(s.w.buf) - own_len, context.temp_allocator)
            copy(extra, s.w.buf[own_len:])
            ve.net_cs_server_snapshot(&s.cs, slot, own, s.ents[:], extra)
            s.ev[slot] = {}
        }
    }
    ve.net_cs_server_end_tick(&s.cs)
}

MAX_TRACERS :: 12
MAX_ROCKETS :: 6

// Scores, clock, events, tracers, rockets, blasts and pickups.
extra_write :: proc(w: ^ve.Ser_Writer, a: ^Arena, ev: bit_set[Event]) {
    ve.ser_write_f32(w, a.t)
    for &b in a.bots {
        ve.ser_write_u16(w, u16(b.frags))
        ve.ser_write_u16(w, u16(b.deaths))
        ve.ser_write_u16(w, u16(min(b.shots, 65535)))
        ve.ser_write_u16(w, u16(min(b.hits, 65535)))
    }
    ve.ser_write_u16(w, transmute(u16)ev)
    ve.ser_write_u8(w, u8(a.killer + 1))
    nt := min(len(a.tracers), MAX_TRACERS)
    ve.ser_write_u8(w, u8(nt))
    for tr in a.tracers[len(a.tracers) - nt:] {
        for k in 0 ..< 3 { ve.ser_write_f32(w, tr.a[k]) }
        for k in 0 ..< 3 { ve.ser_write_f32(w, tr.b[k]) }
        ve.ser_write_u8(w, u8(min(tr.age * 255 / 0.4, 255)))
        ve.ser_write_u8(w, u8(tr.who) | (tr.hit ? 0x80 : 0))
    }
    nr := min(len(a.rockets), MAX_ROCKETS)
    ve.ser_write_u8(w, u8(nr))
    for r in a.rockets[:nr] { for k in 0 ..< 3 { ve.ser_write_f32(w, r.p.pos[k]) } }
    nb := min(len(a.blasts), MAX_ROCKETS)
    ve.ser_write_u8(w, u8(nb))
    for bl in a.blasts[:nb] { for k in 0 ..< 4 { ve.ser_write_f32(w, bl[k]) } }
    avail: u32
    for &pk, k in a.pickups { if k < 32 && ve.weapon_pickup_available(&pk) { avail |= 1 << uint(k) } }
    ve.ser_write_u32(w, avail)
}

// --- client --------------------------------------------------------------------

Online_Client :: struct {
    cs:         ve.Net_Cs_Client,
    view:       ^Arena, // what this client sees: its fighter at index 0
    pred:       Pred,
    pilot:      bool,   // a bot drives it (pilot_input)
    path:       [dynamic][2]int,
    path_t:     int,
    seen_t:     int,    // steps the pilot has had someone in sight (it reacts after REACT)
    dead_was:   [FIGHTERS]bool,
    snaps_seen: int,
    last_pos:   [FIGHTERS][3]f32,
    ticks:      int,
    first_tick: int, // the tick it was welcomed
    round:      u8,  // the round it plays (snapshots of another are dropped)
}

// The server's fighter j in this client's view, and back (a swap with 0).
view_index :: proc(c: ^Online_Client, j: int) -> int {
    s := c.cs.slot
    if s <= 0 { return j }
    if j == s { return 0 }
    if j == 0 { return s }
    return j
}

online_client_tick :: proc(c: ^Online_Client, in_: Player_Input, now: i64) {
    c.ticks += 1
    v := c.view
    v.events = {}
    v.steps += 1
    ve.net_cs_client_poll(&c.cs, now)
    if !ve.net_cs_client_connected(&c.cs) { return }
    if c.first_tick == 0 { c.first_tick = c.ticks }
    stale := len(c.cs.extra) == 0 || c.cs.extra[0] != c.round // the newest snapshot is of the last round
    if stale { c.cs.auth_new = false }
    ve.net_cs_client_reconcile(&c.cs, &c.pred, pred_load, pred_step, pred_pos)
    f := input_encode(in_)
    ve.net_cs_client_input(&c.cs, f)
    c.pred.live = true
    pred_step(&c.pred, f)
    c.pred.live = false
    v.events += c.pred.events
    c.pred.events = {}
    off := ve.net_smooth_step(&c.cs.smooth, DT)
    view_build(c, now, off)
}

ragdoll_on :: proc(v: ^Arena, i: int, push: [3]f32) {
    b := &v.bots[i]
    ve.r3d_ragdoll_humanoid_pose(&v.rag_skel, b.k.pos, b.yaw, v.rag_local[:], v.rag_global[:])
    ve.r3d_ragdoll_activate(&v.ragdolls[i], v.rag_global[:], push, push * 2, 1)
}

// The view: the predicted own fighter (plus the smoothing offset), the
// others interpolated at the render time, and the newest extras.
view_build :: proc(c: ^Online_Client, now: i64, off: [3]f32) {
    v := c.view
    me := &v.bots[0]
    if c.pred.have {
        me.k = c.pred.f.k
        me.k.pos += off
        me.yaw, me.pitch = c.pred.f.yaw, c.pred.f.pitch
        me.hp, me.dead_s, me.recoil, me.rig = c.pred.f.hp, c.pred.f.dead_s, c.pred.f.recoil, c.pred.f.rig
    }
    rt := ve.net_cs_client_render_time(&c.cs, now)
    for j in 0 ..< FIGHTERS {
        if j == c.cs.slot { continue }
        e, mode := ve.net_snap_sample(&c.cs.snaps, rt, u32(j), c.cs.clock.extrap_cap)
        if mode == .None { continue }
        c.cs.stats.samples += 1
        if mode == .Extrap { c.cs.stats.extrapolated += 1 }
        vi := view_index(c, j)
        b := &v.bots[vi]
        b.k.vel = (e.pos - c.last_pos[vi]) / DT
        if linalg.length(b.k.vel) > 20 { b.k.vel = {} } // a respawn, not a run
        c.last_pos[vi] = e.pos
        b.k.pos, b.yaw = e.pos, e.yaw
        b.hp = int(e.bits & 0xff)
        b.dead_s = e.bits & SNAP_DEAD != 0 ? 1 : 0
        b.k.on_floor = e.bits & SNAP_GROUNDED != 0
    }
    // ragdolls start where a fighter is seen to fall
    any_rag := false
    for &b, i in v.bots {
        dead := b.dead_s > 0
        if dead && !c.dead_was[i] { ragdoll_on(v, i, -fwd_of(b.yaw) * 2) }
        if !dead && c.dead_was[i] && v.ragdolls[i].active { ve.r3d_ragdoll_deactivate(&v.ragdolls[i]) }
        c.dead_was[i] = dead
        if v.ragdolls[i].active { any_rag = true }
    }
    if any_rag {
        ve.r3d_bodies_step(&v.rag_world, &v.world, DT)
        for &r in v.ragdolls { if r.active { r.age += DT } }
    }
    for &tr in v.tracers { tr.age += DT }
    if c.cs.stats.snapshots == c.snaps_seen || len(c.cs.extra) == 0 || c.cs.extra[0] != c.round { return }
    c.snaps_seen = c.cs.stats.snapshots
    r := ve.ser_reader(c.cs.extra[1:])
    v.t = ve.ser_read_f32(&r)
    for j in 0 ..< FIGHTERS {
        b := &v.bots[view_index(c, j)]
        b.frags = int(ve.ser_read_u16(&r))
        b.deaths = int(ve.ser_read_u16(&r))
        b.shots = int(ve.ser_read_u16(&r))
        b.hits = int(ve.ser_read_u16(&r))
    }
    v.events += transmute(bit_set[Event])ve.ser_read_u16(&r) - PREDICTED
    k := int(ve.ser_read_u8(&r)) - 1
    v.killer = k >= 0 ? view_index(c, k) : -1
    clear(&v.tracers)
    nt := int(ve.ser_read_u8(&r)) // read once: a range bound is evaluated every iteration
    for _ in 0 ..< nt {
        tr: Tracer
        for q in 0 ..< 3 { tr.a[q] = ve.ser_read_f32(&r) }
        for q in 0 ..< 3 { tr.b[q] = ve.ser_read_f32(&r) }
        tr.age = f32(ve.ser_read_u8(&r)) * 0.4 / 255
        fl := ve.ser_read_u8(&r)
        tr.who = view_index(c, int(fl & 0x7f))
        tr.hit, tr.mine = fl & 0x80 != 0, tr.who == 0
        append(&v.tracers, tr)
    }
    resize(&v.rockets, int(ve.ser_read_u8(&r)))
    for &rk in v.rockets { rk = {}; for q in 0 ..< 3 { rk.p.pos[q] = ve.ser_read_f32(&r) } }
    resize(&v.blasts, int(ve.ser_read_u8(&r)))
    for &bl in v.blasts { for q in 0 ..< 4 { bl[q] = ve.ser_read_f32(&r) } }
    avail := ve.ser_read_u32(&r)
    for &pk, q in v.pickups { pk.wait = q < 32 && avail & (1 << uint(q)) != 0 ? 0 : 1 }
}

// A bot client's input from its view: turn to the nearest fighter in sight
// and fire when on target, else walk the nav path toward the nearest one.
pilot_input :: proc(c: ^Online_Client) -> (in_: Player_Input) {
    a := c.view
    me := &a.bots[0]
    if me.dead_s > 0 || !c.pred.have { return }
    eye := eye_of(me)
    seen, near := -1, -1
    best_seen, best_near := f32(1e9), f32(1e9)
    for &v, j in a.bots {
        if j == 0 || v.dead_s > 0 { continue }
        d := v.k.pos + {0, 1.2, 0} - eye
        l := linalg.length(d)
        if l < best_near { best_near, near = l, j }
        t, _, hit := ve.r3d_raycast(&a.world, eye, d / l, l, MASK)
        if (!hit || t >= l - 0.3) && l < best_seen { best_seen, seen = l, j }
    }
    TURN :: f32(0.05)  // rad per step: a deliberate aim (a sparring partner: it is beatable)
    REACT :: 36        // steps in sight before it fires (0.6 s)
    if seen >= 0 { c.seen_t += 1 } else { c.seen_t = 0 }
    if seen >= 0 {
        // a wobble round the target, a new one every half second: it misses a fair share
        wob := f32(((a.steps / 30) * 2654435761 + c.cs.slot * 40503) % 1000) / 1000 - 0.5
        d := a.bots[seen].k.pos + {0, 1.15, 0} + right_of(me.yaw) * wob * 1.4 - eye
        dyaw := wrap_angle(math.atan2(d.z, d.x) - aim_yaw(me))
        dpitch := math.atan2(d.y, linalg.length([2]f32{d.x, d.z})) - aim_pitch(me)
        in_.look = {min(max(dyaw, -TURN), TURN), -min(max(dpitch, -TURN), TURN)}
        in_.fire = c.seen_t > REACT && abs(dyaw) < 0.04 && abs(dpitch) < 0.06 && (me.rig.shot_index < 3 || me.recoil.x < 0.8)
        in_.move.x = (a.steps / 70) % 2 == 0 ? 0.6 : -0.6
        return
    }
    if near < 0 { return }
    c.path_t -= 1
    if c.path_t <= 0 || len(c.path) == 0 {
        delete(c.path)
        found: bool
        c.path, found = ve.nav_find_path(&a.nav, open_cell(a, me.k.pos), open_cell(a, a.bots[near].k.pos), 4000)
        if !found { clear(&c.path) }
        c.path_t = 12
    }
    next := len(c.path) > 0 ? c.path[min(len(c.path) - 1, 2)] : cell_of(a.bots[near].k.pos)
    to := [3]f32{f32(next.x) + 0.5 - me.k.pos.x, 0, f32(next.y) + 0.5 - me.k.pos.z}
    if l := linalg.length(to); l > 1e-3 {
        to /= l
        in_.look.x = min(max(wrap_angle(math.atan2(to.z, to.x) - me.yaw), -TURN), TURN)
        in_.move = {linalg.dot(to, right_of(me.yaw)), linalg.dot(to, fwd_of(me.yaw))}
    }
    return
}

// --- the session: a listen server and its clients ---------------------------

Online :: struct {
    server:      Online_Server,
    clients:     [dynamic]^Online_Client,
    local:       bool, // client 0 takes the player's input
    tick:        int,
    seed:        u64,
    frag_target: int,
    time_limit:  f32,
    cond:        Net_Conditions,
}

online_make :: proc(o: ^Online, seed: u64, clients: int, local: bool, frag_target: int, time_limit: f32, cond: Net_Conditions) -> bool {
    o.seed, o.local, o.frag_target, o.time_limit, o.cond = seed, local, frag_target, time_limit, cond
    s := &o.server
    s.sec = ve.net_secure_server_from_seed(seed ~ 0x0a11_ce55, MATCH_ID)
    s.arena = new(Arena)
    arena_make(s.arena, seed, false, frag_target, time_limit, clients)
    if !ve.net_cs_server_open(&s.cs, 0, HZ, SNAP_EVERY, NET_LO, NET_HI, &s.sec, clients) { return false }
    if cond.latency_ms > 0 || cond.loss > 0 { ve.net_udp_simulate(&s.cs.host, cond.latency_ms, cond.jitter_ms, cond.loss, seed * 31 + 7) }
    for i in 0 ..< clients {
        c := new(Online_Client)
        append(&o.clients, c)
        c.view = new(Arena)
        arena_make(c.view, seed, true, frag_target, time_limit)
        c.pred.world, c.pred.db = &c.view.world, &c.view.weapons
        c.pilot = !(local && i == 0)
        tok := ve.net_token_issue(s.sec.token_secret[:], {match_id = MATCH_ID, client_id = u64(i + 1)})
        if !ve.net_cs_client_open_secure(&c.cs, {net.IP4_Loopback, s.cs.host.port}, NET_LO, NET_HI, s.sec.static_pub, tok) { return false }
        if cond.latency_ms > 0 || cond.loss > 0 { ve.net_udp_simulate(&c.cs.host, cond.latency_ms, cond.jitter_ms, cond.loss, seed * 31 + 100 + u64(i)) }
    }
    return true
}

// A new round: the server's arena and every view start over; the
// connections stay.
online_restart :: proc(o: ^Online) {
    s := &o.server
    arena_destroy(s.arena)
    s.arena^ = {}
    arena_make(s.arena, o.seed, false, o.frag_target, o.time_limit, len(o.clients))
    s.hist_n, s.ev = 0, {}
    s.round += 1
    for c in o.clients {
        arena_destroy(c.view)
        c.view^ = {}
        arena_make(c.view, o.seed, true, o.frag_target, o.time_limit)
        c.pred.world, c.pred.db = &c.view.world, &c.view.weapons
        c.pred.have = false
        c.round = s.round
        c.dead_was = {}
        c.cs.snaps.count = 0
        clear(&c.cs.auth)
        c.cs.auth_new = false
    }
}

online_destroy :: proc(o: ^Online) {
    for c in o.clients {
        ve.net_cs_client_close(&c.cs)
        arena_destroy(c.view)
        free(c.view)
        delete(c.path)
        free(c)
    }
    delete(o.clients)
    ve.net_cs_server_close(&o.server.cs)
    arena_destroy(o.server.arena)
    free(o.server.arena)
    ve.ser_writer_destroy(&o.server.w)
    delete(o.server.ents)
}

online_now :: proc(o: ^Online) -> i64 { return i64(o.tick) * 1000 / HZ }

// One 60 Hz tick of everything: the server, then each client (the local
// one with the player's input, the others with their pilots).
online_step :: proc(o: ^Online, in_: Player_Input) {
    now := online_now(o)
    online_server_tick(&o.server, now)
    for c, i in o.clients {
        ci := c.pilot ? pilot_input(c) : in_
        if !c.pilot { ci = in_ }
        online_client_tick(c, ci, now)
        _ = i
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

// --- Play hooks (menus.odin) -------------------------------------------------

online_attach :: proc(p: ^Play) {
    o := new(Online)
    if !online_make(o, p.seed, 2, true, p.frag_target, p.time_limit, net_cond) {
        fmt.eprintln("fps_arena: no loopback sockets for online play")
        online_destroy(o)
        free(o)
        return
    }
    arena_destroy(p.arena)
    free(p.arena)
    p.arena = o.clients[0].view
    p.online = o
}

// --- the headless online check ----------------------------------------------

Online_Report :: struct {
    ok:            bool,
    why:           string,
    clients:       int,
    joined:        int,
    frags:         [FIGHTERS]int,
    player_frags:  int,
    corrections:   int,
    snaps:         int, // respawns and other teleports (not in the error)
    max_err:       f32,
    mean_err:      f32,
    replays:       int,
    interp_delay:  f64,
    extrap_pct:    f32,
    up_bps, down_bps: f32, // per client
    step_us:       f64,   // server tick cost
    exact:         bool,  // predicted == server after the quiet phase
    airborne:      bool,  // the clients saw each other jump and land
    rewinds:       int,
    rejected:      int,
    hash:          u64,
}

// `clients` pilot clients against the listen server for `seconds` of play,
// then a quiet second and a half (no input, the server's bots stood down):
// every client's prediction must then equal the server exactly.
online_run :: proc(seed: u64, clients: int, seconds: f32, cond: Net_Conditions, frag_target := FRAG_TARGET) -> (rep: Online_Report) {
    o := new(Online)
    defer free(o)
    defer online_destroy(o)
    rep.clients = clients
    if !online_make(o, seed, clients, false, frag_target, seconds + 10, cond) { rep.why = "sockets"; return }
    PLAY := int(seconds * HZ)
    for o.tick < PLAY { online_step(o, {}); free_all(context.temp_allocator) }
    // quiet: the bots stand down, the clients stop
    sa := o.server.arena
    for c in o.clients { c.pilot = false }
    for &b, i in sa.bots { if i >= sa.humans { b.dead_s = 1e9 } }
    // first everyone hops on the spot: each client must see every other one in the air, then standing
    hopped := make([][FIGHTERS]bool, clients)
    defer delete(hopped)
    for k in 0 ..< 3 * HZ {
        online_step(o, {jump = k % 40 == 0})
        for c, i in o.clients { for &b, j in c.view.bots { if j > 0 && b.dead_s == 0 && !b.k.on_floor { hopped[i][j] = true } } }
        free_all(context.temp_allocator)
    }
    for _ in 0 ..< int(2.5 * HZ) { online_step(o, {}); free_all(context.temp_allocator) }
    rep.airborne = true
    for c, i in o.clients {
        if c.cs.slot < 0 { continue }
        for other in 0 ..< clients { if j := view_index(c, other); j > 0 && (!hopped[i][j] || !c.view.bots[j].k.on_floor) { rep.airborne = false } }
    }
    rep.exact = true
    errs, n_err: f64 = 0, 0
    for c in o.clients {
        if c.cs.slot < 0 { rep.exact = false; continue }
        rep.joined += 1
        if c.pred.f.k.pos != sa.bots[c.cs.slot].k.pos || c.pred.f.yaw != sa.bots[c.cs.slot].yaw { rep.exact = false }
        sm := &c.cs.smooth
        rep.corrections += sm.corrections
        rep.snaps += sm.snaps
        rep.max_err = max(rep.max_err, sm.max_err)
        errs += sm.sum_err
        n_err += f64(sm.corrections)
        rep.replays += c.cs.predict.replays
        rep.interp_delay += c.cs.clock.delay / f64(clients)
        if c.cs.stats.samples > 0 { rep.extrap_pct += 100 * f32(c.cs.stats.extrapolated) / f32(c.cs.stats.samples) / f32(clients) }
        st := ve.net_udp_stats(&c.cs.host, c.cs.conn)
        secs := f32(max(c.ticks - c.first_tick, 1)) / HZ
        rep.up_bps += f32(st.bytes_sent) / secs / f32(clients)
        rep.down_bps += f32(st.bytes_recv) / secs / f32(clients)
        r := c.cs.host.rejects
        rep.rejected += r.bad_tag + r.replay + r.bad_token // (a data packet before a lost Accept counts as early, not refused)
    }
    if n_err > 0 { rep.mean_err = f32(errs / n_err) }
    for &b, i in sa.bots { rep.frags[i] = b.frags; if i < sa.humans { rep.player_frags += b.frags } }
    rep.step_us = f64(o.server.step_ns) / f64(max(o.server.ticks, 1)) / 1000
    rep.rewinds = o.server.rewinds
    rep.hash = arena_hash(sa)
    switch {
    case rep.joined != clients: rep.why = fmt.tprintf("%d of %d clients joined", rep.joined, clients)
    case !rep.exact: rep.why = "a prediction differs from the server after the quiet phase"
    case !rep.airborne: rep.why = "a client did not see another jump and land"
    case rep.player_frags == 0: rep.why = "no client scored"
    case rep.rejected > 0: rep.why = "packets refused"
    case: rep.ok = true
    }
    return
}

online_line :: proc(r: ^Online_Report, cond: Net_Conditions) -> string {
    return fmt.tprintf("rtt=%.0fms loss=%.0f%% clients=%d frags=%d/%d/%d/%d corrections=%d snaps=%d err_mean=%.3fm err_max=%.3fm replays=%d interp=%.0fms extrap=%.1f%% up=%.1fkB/s down=%.1fkB/s server_tick=%.0fus rewinds=%d exact=%v airborne_seen=%v hash=%x",
        cond.latency_ms * 2, cond.loss * 100, r.clients, r.frags[0], r.frags[1], r.frags[2], r.frags[3], r.corrections, r.snaps, r.mean_err, r.max_err, r.replays,
        r.interp_delay * 1000, r.extrap_pct, r.up_bps / 1000, r.down_bps / 1000, r.step_us, r.rewinds, r.exact, r.airborne, r.hash)
}

// --online --seed N: two pilot clients at 80 ms RTT, 6 ms jitter, 5 % loss;
// twice (rerun hash-identical). Prints one ONLINE line.
online_check :: proc(seed: u64) -> bool {
    cond := Net_Conditions{latency_ms = 40, jitter_ms = 6, loss = 0.05}
    a := online_run(seed, 2, 45, cond, 5)
    b := online_run(seed, 2, 45, cond, 5)
    why := a.why
    if why == "" && a.hash != b.hash { why = "rerun differs" }
    ok := why == ""
    fmt.printfln("ONLINE seed=%d %s rerun_match=%v %s%s", seed, online_line(&a, cond), a.hash == b.hash, ok ? "OK" : "FAIL ", why)
    return ok
}

// --online --bench: prediction, interpolation and bandwidth at 50 / 100 /
// 200 ms RTT and 0 / 5 / 20 % loss (two clients, 30 s each).
online_bench :: proc(seed: u64) {
    for rtt in ([3]f64{50, 100, 200}) {
        for loss in ([3]f32{0, 0.05, 0.2}) {
            cond := Net_Conditions{latency_ms = rtt / 2, jitter_ms = rtt / 20, loss = loss}
            r := online_run(seed, 2, 30, cond)
            fmt.printfln("BENCH %s %s", online_line(&r, cond), r.ok ? "OK" : r.why)
        }
    }
}
