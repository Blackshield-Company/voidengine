package voidengine

// ============================================================================
// Client-server session (genre Phase 7, docs/ONLINE.md): the pieces wired
// end to end for a server-authoritative game (online FPS, MOBA, co-op).
//
// Server (Net_Cs_Server): accepts clients on a Net_Udp_Host (secure when
// given a Net_Secure_Server), gives each a slot, queues their inputs
// (Net_Input_Queue), and each tick the game takes the inputs per slot,
// steps its authoritative world and sends every client a snapshot: the tick,
// the server time, how many of that client's inputs it has applied (the ack),
// the client's own state (game bytes, for reconciliation), the entities the
// client should draw (quantised, after any AOI filter) and game extras
// (scores, clock).
//
// Client (Net_Cs_Client): samples input every tick, applies it to its own
// predicted state at once, and sends the last few unacknowledged inputs
// (redundant, unreliable) with their sequence numbers. On each snapshot it
// loads the authoritative own state and re-applies the inputs the server has
// not applied (Net_Predict), then smooths the visual correction
// (Net_Smooth). Everything else is drawn from the snapshot buffer at the
// clock's render time (net_snapshot.odin).
//
//   srv: Net_Cs_Server; net_cs_server_open(&srv, port, hz, snap_every, lo, hi, &secure)
//   per tick: net_cs_server_poll; for slot: n := net_cs_server_inputs(&srv, slot, buf[:]) -> step;
//             net_cs_server_snapshot(&srv, slot, own, ents, extra) (on snapshot ticks); net_cs_server_end_tick
//   cli: Net_Cs_Client; net_cs_client_open(&cli, server_ep, lo, hi) (or _secure)
//   per tick: net_cs_client_poll; net_cs_client_reconcile(&cli, user, load, step, pos);
//             f := my_input(); net_cs_client_input(&cli, f); my_step(f)
//   per frame: t := net_cs_client_render_time(&cli, now); net_snap_sample_all(&cli.snaps, t, &out)
// ============================================================================

import "core:fmt"
import "core:net"

NET_CS_MAX_CLIENTS :: 16
NET_CS_REDUNDANT :: 8 // inputs per input packet

Net_Cs_Msg :: enum u8 { Welcome = 1, Input, Snapshot, Game }

Net_Cs_Event_Kind :: enum u8 { Joined, Left, Game, Welcome, Lost }
Net_Cs_Event :: struct {
    kind: Net_Cs_Event_Kind,
    slot: int,
    data: []u8, // Game: valid until the next poll
}

Net_Cs_Peer :: struct {
    active:     bool,
    conn:       int,
    client_id:  u64,
    inputs:     Net_Input_Queue,
    view_time:  f64, // the render time the client reported (lag compensation)
    snap_bytes: int,
    input_bytes: int,
}

Net_Cs_Server :: struct {
    host:       Net_Udp_Host,
    peers:      [NET_CS_MAX_CLIENTS]Net_Cs_Peer,
    tick:       u32,
    hz:         int,
    snap_every: int,
    lo, hi:     [3]f32,
    events:     [dynamic]Net_Cs_Event,
    w:          Ser_Writer,
    snaps_sent: int,
    now_ms:     i64, // of the last poll
}

net_cs_server_open :: proc(s: ^Net_Cs_Server, port: int, hz: int, snap_every: int, lo, hi: [3]f32, secure: ^Net_Secure_Server = nil, max_clients := NET_CS_MAX_CLIENTS) -> bool {
    s.hz, s.snap_every, s.lo, s.hi = max(hz, 1), max(snap_every, 1), lo, hi
    if !net_udp_open(&s.host, port, true, max_conns = min(max_clients, NET_CS_MAX_CLIENTS)) { return false }
    s.host.secure = secure
    return true
}

net_cs_server_close :: proc(s: ^Net_Cs_Server) {
    net_udp_close(&s.host)
    delete(s.events)
    ser_writer_destroy(&s.w)
}

net_cs_server_time :: proc "contextless" (s: ^Net_Cs_Server) -> f64 { return f64(s.tick) / f64(s.hz) }

net_cs_slot_of :: proc(s: ^Net_Cs_Server, conn: int) -> int {
    for p, i in s.peers { if p.active && p.conn == conn { return i } }
    return -1
}

net_cs_server_poll :: proc(s: ^Net_Cs_Server, now_ms: i64) -> []Net_Cs_Event {
    clear(&s.events)
    s.now_ms = now_ms
    for ev in net_udp_poll(&s.host, now_ms) {
        switch ev.kind {
        case .Connected:
            slot := -1
            for &p, i in s.peers {
                if !p.active { p = {active = true, conn = ev.conn, client_id = net_udp_client_id(&s.host, ev.conn)}; slot = i; break }
            }
            if slot < 0 { net_udp_disconnect(&s.host, ev.conn); continue }
            clear(&s.w.buf)
            ser_write_u8(&s.w, u8(Net_Cs_Msg.Welcome))
            ser_write_u8(&s.w, u8(slot))
            ser_write_u16(&s.w, u16(s.hz))
            ser_write_u8(&s.w, u8(s.snap_every))
            ser_write_u32(&s.w, s.tick)
            net_udp_send(&s.host, ev.conn, .Reliable, s.w.buf[:])
            append(&s.events, Net_Cs_Event{kind = .Joined, slot = slot})
        case .Disconnected:
            if slot := net_cs_slot_of(s, ev.conn); slot >= 0 {
                s.peers[slot] = {}
                append(&s.events, Net_Cs_Event{kind = .Left, slot = slot})
            }
        case .Message:
            slot := net_cs_slot_of(s, ev.conn)
            if slot < 0 || len(ev.data) < 1 { continue }
            p := &s.peers[slot]
            switch Net_Cs_Msg(ev.data[0]) {
            case .Input:
                p.input_bytes += len(ev.data)
                r := ser_reader(ev.data[1:])
                p.view_time = ser_read_f64(&r)
                if r.err { continue }
                net_input_unpack(ev.data[1 + 8:], net_input_queue_add_cb, &p.inputs)
            case .Game:
                append(&s.events, Net_Cs_Event{kind = .Game, slot = slot, data = ev.data[1:]})
            case .Welcome, .Snapshot:
            }
        case .Punched, .Punch_Failed:
        }
    }
    return s.events[:]
}

// The inputs to apply for `slot` this tick (see net_input_queue_take).
net_cs_server_inputs :: proc(s: ^Net_Cs_Server, slot: int, out: []Input_Frame) -> int {
    if slot < 0 || slot >= NET_CS_MAX_CLIENTS || !s.peers[slot].active { return 0 }
    return net_input_queue_take(&s.peers[slot].inputs, out)
}

// Is this tick one that sends snapshots?
net_cs_server_snap_due :: proc "contextless" (s: ^Net_Cs_Server) -> bool { return s.tick % u32(s.snap_every) == 0 }

// One snapshot to one client (call after stepping, on snapshot ticks).
net_cs_server_snapshot :: proc(s: ^Net_Cs_Server, slot: int, own: []u8, ents: []Net_Snap_Entity, extra: []u8 = nil) -> bool {
    if slot < 0 || slot >= NET_CS_MAX_CLIENTS || !s.peers[slot].active { return false }
    p := &s.peers[slot]
    clear(&s.w.buf)
    ser_write_u8(&s.w, u8(Net_Cs_Msg.Snapshot))
    ser_write_u32(&s.w, s.tick)
    ser_write_f64(&s.w, net_cs_server_time(s))
    ser_write_u32(&s.w, p.inputs.next)
    ser_write_bytes(&s.w, own)
    ser_write_bytes(&s.w, extra)
    net_snap_write_entities(&s.w, ents, s.lo, s.hi)
    if len(s.w.buf) > net_udp_max_message(&s.host, p.conn) { return false }
    p.snap_bytes += len(s.w.buf)
    s.snaps_sent += 1
    return net_udp_send(&s.host, p.conn, .Unreliable, s.w.buf[:])
}

net_cs_server_send_game :: proc(s: ^Net_Cs_Server, slot: int, data: []u8) -> bool {
    if slot < 0 || slot >= NET_CS_MAX_CLIENTS || !s.peers[slot].active { return false }
    clear(&s.w.buf)
    ser_write_u8(&s.w, u8(Net_Cs_Msg.Game))
    append(&s.w.buf, ..data)
    return net_udp_send(&s.host, s.peers[slot].conn, .Reliable, s.w.buf[:])
}

// Ends the tick: the snapshots queued this tick go out now.
net_cs_server_end_tick :: proc(s: ^Net_Cs_Server) {
    net_udp_flush(&s.host, s.now_ms)
    s.tick += 1
}

net_cs_server_clients :: proc "contextless" (s: ^Net_Cs_Server) -> (n: int) {
    for p in s.peers { if p.active { n += 1 } }
    return
}

// ---------------------------------------------------------------------------
// Client
// ---------------------------------------------------------------------------

Net_Cs_Client_Stats :: struct {
    snapshots:   int, // accepted
    stale:       int, // older than the newest own state (reordered)
    inputs_sent: int,
    bytes_up:    int,
    bytes_down:  int,
    extrapolated: int, // entity samples past the newest snapshot (the game adds these)
    samples:     int,
}

Net_Cs_Client :: struct {
    host:       Net_Udp_Host,
    conn:       int,
    slot:       int, // -1 until welcomed
    hz:         int,
    snap_every: int,
    lo, hi:     [3]f32,
    predict:    Net_Predict,
    snaps:      Net_Snap_Buffer,
    clock:      Net_Snap_Clock,
    smooth:     Net_Smooth,
    auth:       [dynamic]u8, // newest own state from the server
    auth_ack:   u32,
    auth_tick:  u32,
    auth_new:   bool,
    extra:      [dynamic]u8, // newest game extras
    server_tick: u32,
    view_time:  f64, // last render time (sent with inputs for lag compensation)
    now_ms:     i64, // of the last poll
    events:     [dynamic]Net_Cs_Event,
    ents:       [dynamic]Net_Snap_Entity,
    w:          Ser_Writer,
    stats:      Net_Cs_Client_Stats,
}

@(private="file")
client_init :: proc(c: ^Net_Cs_Client, lo, hi: [3]f32) -> bool {
    c.slot = -1
    c.lo, c.hi = lo, hi
    c.clock = net_snap_clock_make(1.0 / 30)
    return net_udp_open(&c.host, 0, false, max_conns = 1)
}

net_cs_client_open :: proc(c: ^Net_Cs_Client, server: net.Endpoint, lo, hi: [3]f32) -> bool {
    if !client_init(c, lo, hi) { return false }
    c.conn = net_udp_connect(&c.host, server)
    return c.conn >= 0
}

net_cs_client_open_secure :: proc(c: ^Net_Cs_Client, server: net.Endpoint, lo, hi: [3]f32, server_pub: [NET_KEY_SIZE]u8, token: [NET_TOKEN_SIZE]u8) -> bool {
    if !client_init(c, lo, hi) { return false }
    c.conn = net_udp_connect_secure(&c.host, server, server_pub, token)
    return c.conn >= 0
}

net_cs_client_close :: proc(c: ^Net_Cs_Client) {
    net_udp_close(&c.host)
    net_snap_buffer_destroy(&c.snaps)
    delete(c.auth)
    delete(c.extra)
    delete(c.events)
    delete(c.ents)
    ser_writer_destroy(&c.w)
}

net_cs_client_connected :: proc(c: ^Net_Cs_Client) -> bool { return net_udp_connected(&c.host, c.conn) && c.slot >= 0 }

net_cs_client_poll :: proc(c: ^Net_Cs_Client, now_ms: i64) -> []Net_Cs_Event {
    clear(&c.events)
    c.now_ms = now_ms
    for ev in net_udp_poll(&c.host, now_ms) {
        #partial switch ev.kind {
        case .Disconnected:
            c.slot = -1
            append(&c.events, Net_Cs_Event{kind = .Lost})
        case .Message:
            if len(ev.data) < 1 { continue }
            c.stats.bytes_down += len(ev.data)
            r := ser_reader(ev.data[1:])
            switch Net_Cs_Msg(ev.data[0]) {
            case .Welcome:
                c.slot = int(ser_read_u8(&r))
                c.hz = int(ser_read_u16(&r))
                c.snap_every = int(max(ser_read_u8(&r), 1))
                c.server_tick = ser_read_u32(&r)
                c.clock = net_snap_clock_make(f64(c.snap_every) / f64(max(c.hz, 1)))
                append(&c.events, Net_Cs_Event{kind = .Welcome, slot = c.slot})
            case .Snapshot:
                tick := ser_read_u32(&r)
                stime := ser_read_f64(&r)
                ack := ser_read_u32(&r)
                own := ser_read_bytes(&r)
                extra := ser_read_bytes(&r)
                clear(&c.ents)
                if r.err || !net_snap_read_entities(&r, c.lo, c.hi, &c.ents) { continue }
                net_snap_clock_on_snapshot(&c.clock, stime, f64(now_ms) / 1000)
                net_snap_push(&c.snaps, tick, stime, c.ents[:])
                if c.auth_tick != 0 && tick <= c.auth_tick { c.stats.stale += 1; continue }
                c.stats.snapshots += 1
                c.auth_tick = tick
                c.server_tick = max(c.server_tick, tick)
                clear(&c.auth)
                append(&c.auth, ..own)
                clear(&c.extra)
                append(&c.extra, ..extra)
                c.auth_ack = ack
                c.auth_new = true
            case .Game:
                append(&c.events, Net_Cs_Event{kind = .Game, data = ev.data[1:]})
            case .Input:
            }
        }
    }
    return c.events[:]
}

// If a new authoritative own state arrived: load it, re-apply the inputs
// the server has not applied, and smooth the visual jump. `pos` reads the
// predicted position (for the smoothing). True when it reconciled.
net_cs_client_reconcile :: proc(c: ^Net_Cs_Client, user: rawptr, load: proc(user: rawptr, state: []u8), step: proc(user: rawptr, f: Input_Frame), pos: proc(user: rawptr) -> [3]f32) -> bool {
    if !c.auth_new { return false }
    c.auth_new = false
    before := pos(user)
    if !net_predict_reconcile(&c.predict, c.auth_ack, c.auth[:], user, load, step) { return false }
    net_smooth_correct(&c.smooth, before, pos(user))
    return true
}

// Record this tick's input and send the recent unacknowledged ones. Apply
// it to the predicted state yourself. Returns its sequence number.
net_cs_client_input :: proc(c: ^Net_Cs_Client, f: Input_Frame) -> u32 {
    seq := net_predict_push(&c.predict, f)
    if !net_cs_client_connected(c) { return seq }
    recent: [NET_CS_REDUNDANT]Input_Frame
    newest, n := net_predict_recent(&c.predict, NET_CS_REDUNDANT, recent[:])
    clear(&c.w.buf)
    ser_write_u8(&c.w, u8(Net_Cs_Msg.Input))
    ser_write_f64(&c.w, c.view_time)
    net_input_pack(&c.w, newest, recent[:n])
    if net_udp_send(&c.host, c.conn, .Unreliable, c.w.buf[:]) {
        c.stats.inputs_sent += 1
        c.stats.bytes_up += len(c.w.buf)
        net_udp_flush(&c.host, c.now_ms) // the input goes out this tick
    }
    return seq
}

net_cs_client_send_game :: proc(c: ^Net_Cs_Client, data: []u8) -> bool {
    clear(&c.w.buf)
    ser_write_u8(&c.w, u8(Net_Cs_Msg.Game))
    append(&c.w.buf, ..data)
    return net_udp_send(&c.host, c.conn, .Reliable, c.w.buf[:])
}

// Server time to draw remote entities at this frame.
net_cs_client_render_time :: proc(c: ^Net_Cs_Client, now_ms: i64) -> f64 {
    c.view_time = net_snap_clock_render_time(&c.clock, f64(now_ms) / 1000)
    return c.view_time
}

// ---------------------------------------------------------------------------
// Debug overlay: ping, loss, corrections, interpolation delay, bandwidth
// ---------------------------------------------------------------------------

Net_Overlay_Info :: struct {
    ping_ms:       f32,
    loss:          f32, // 0..1 (estimate)
    sim_rtt_ms:    f32, // simulated conditions, when on (0 = none)
    sim_loss:      f32,
    interp_delay:  f64, // s
    jitter:        f64, // s
    corrections:   int,
    max_err:       f32,
    replays:       int,
    snapshots:     int,
    extrapolated:  int,
    up_bps, down_bps: f32,
    rejected:      int, // packets refused (tag, replay, session, token)
    secure:        bool,
}

// The overlay figures of a client (the game adds bandwidth over its time).
net_cs_client_overlay_info :: proc(c: ^Net_Cs_Client) -> Net_Overlay_Info {
    st := net_udp_stats(&c.host, c.conn)
    r := c.host.rejects
    info := Net_Overlay_Info{
        ping_ms = st.rtt_ms, loss = st.loss, interp_delay = c.clock.delay, jitter = c.clock.jitter,
        corrections = c.smooth.corrections, max_err = c.smooth.max_err, replays = c.predict.replays,
        snapshots = c.stats.snapshots, extrapolated = c.stats.extrapolated,
        rejected = r.bad_tag + r.replay + r.unknown_session + r.bad_token,
        secure = c.conn >= 0 && c.conn < len(c.host.conns) && c.host.conns[c.conn].crypt.on,
    }
    if c.host.sim_on {
        info.sim_rtt_ms = f32(c.host.sim.latency * 2000)
        info.sim_loss = c.host.sim.loss
    }
    return info
}

// A debug panel at (x0, y0); returns its height.
net_overlay_draw :: proc(ui: ^Ui, n: Net_Overlay_Info, x0, y0: f32, scale: f32 = 1, title := "Network") -> f32 {
    line := 17 * scale
    rows := 10
    w := 310 * scale
    h := 10 * scale + line * f32(rows + 1) + 10 * scale
    ui_rect(ui, {x0, y0, w, h}, {10, 12, 16, 215})
    ink := Ui_Color{226, 228, 232, 255}
    dim := Ui_Color{150, 156, 166, 255}
    warn := Ui_Color{240, 190, 90, 255}
    x, y := x0 + 10 * scale, y0 + 8 * scale
    ui_text_scaled(ui, x, y, n.secure ? fmt.tprintf("%s (sealed)", title) : title, {150, 200, 240, 255}, 1.25 * scale)
    y += line
    row :: proc(ui: ^Ui, x, y, scale: f32, k, v: string, ink, dim: Ui_Color) {
        ui_text_scaled(ui, x, y, k, dim, 1.1 * scale)
        ui_text_scaled(ui, x + 150 * scale, y, v, ink, 1.1 * scale)
    }
    row(ui, x, y, scale, "ping (rtt)", fmt.tprintf("%.0f ms", n.ping_ms), n.ping_ms > 150 ? warn : ink, dim); y += line
    row(ui, x, y, scale, "loss", fmt.tprintf("%.1f %%", n.loss * 100), n.loss > 0.05 ? warn : ink, dim); y += line
    sim := n.sim_rtt_ms > 0 || n.sim_loss > 0 ? fmt.tprintf("%.0f ms, %.0f %%", n.sim_rtt_ms, n.sim_loss * 100) : "off"
    row(ui, x, y, scale, "simulated", sim, ink, dim); y += line
    row(ui, x, y, scale, "interp delay", fmt.tprintf("%.0f ms", n.interp_delay * 1000), ink, dim); y += line
    row(ui, x, y, scale, "jitter", fmt.tprintf("%.1f ms", n.jitter * 1000), ink, dim); y += line
    row(ui, x, y, scale, "corrections", fmt.tprintf("%d (max %.2f m)", n.corrections, n.max_err), ink, dim); y += line
    row(ui, x, y, scale, "inputs replayed", fmt.tprintf("%d", n.replays), ink, dim); y += line
    row(ui, x, y, scale, "snapshots / extrap", fmt.tprintf("%d / %d", n.snapshots, n.extrapolated), ink, dim); y += line
    row(ui, x, y, scale, "up / down", fmt.tprintf("%.1f / %.1f kB/s", n.up_bps / 1000, n.down_bps / 1000), ink, dim); y += line
    row(ui, x, y, scale, "packets refused", fmt.tprintf("%d", n.rejected), n.rejected > 0 ? warn : ink, dim); y += line
    return h
}
