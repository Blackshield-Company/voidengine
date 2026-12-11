package voidengine

// ============================================================================
// Netcode building blocks (G2), transport-agnostic and testable offline:
//
//   Net_Link      an in-memory unreliable link with latency, jitter, loss and
//                 reordering from a seeded Rng: the loopback "transport" for
//                 tests and local play until the UDP transport lands.
//   Net_Predict   client-side prediction with server reconciliation for
//                 server-authoritative games (FPS, MOBA, action): the client
//                 applies its input immediately, keeps the unacknowledged
//                 inputs, and when an authoritative state arrives it loads
//                 it and re-applies the inputs the server has not seen yet.
//   Remote entities are interpolated with R3D_Lag_Track (camera_rigs.odin):
//   record (server_time, position) per snapshot, sample at now - delay.
//   Peer-to-peer rollback lives in rollback.odin.
//
// Inputs travel redundantly (the last N per packet) so a lost packet costs
// nothing; net_input_pack / net_input_unpack do that on the serialize layer.
// ============================================================================

Net_Packet :: struct {
    deliver_at: f64,
    order:      u64, // send order (stable tie-break)
    data:       []u8,
}

Net_Link :: struct {
    latency:  f64, // seconds, one way
    jitter:   f64, // + uniform [0, jitter)
    loss:     f32, // 0..1
    rng:      Rng,
    queue:    [dynamic]Net_Packet,
    sent, lost, delivered: int,
    next:     u64,
}

net_link_make :: proc(latency, jitter: f64, loss: f32, seed: u64) -> Net_Link {
    return {latency = latency, jitter = jitter, loss = loss, rng = rng_make(seed)}
}

net_link_destroy :: proc(l: ^Net_Link) {
    for p in l.queue { delete(p.data) }
    delete(l.queue)
    l.queue = nil
}

// Copies data. Jitter can reorder packets, as a real network does.
net_link_send :: proc(l: ^Net_Link, now: f64, data: []u8) {
    l.sent += 1
    if rng_f32(&l.rng) < l.loss { l.lost += 1; return }
    at := now + l.latency + (l.jitter > 0 ? f64(rng_f32(&l.rng)) * l.jitter : 0)
    append(&l.queue, Net_Packet{deliver_at = at, order = l.next, data = slice_clone_u8(data)})
    l.next += 1
}

@(private="file")
slice_clone_u8 :: proc(b: []u8) -> []u8 {
    out := make([]u8, len(b))
    copy(out, b)
    return out
}

// Next packet due by `now` (earliest first); the caller deletes `data`.
net_link_recv :: proc(l: ^Net_Link, now: f64) -> (data: []u8, ok: bool) {
    best := -1
    for p, i in l.queue {
        if p.deliver_at > now { continue }
        if best < 0 || p.deliver_at < l.queue[best].deliver_at || (p.deliver_at == l.queue[best].deliver_at && p.order < l.queue[best].order) { best = i }
    }
    if best < 0 { return nil, false }
    data = l.queue[best].data
    ordered_remove(&l.queue, best)
    l.delivered += 1
    return data, true
}

// Redundant input packet: newest sequence number, count, then that many
// frames newest first.
net_input_pack :: proc(w: ^Ser_Writer, newest_seq: u32, frames: []Input_Frame) {
    ser_write_u32(w, newest_seq)
    ser_write_uvar(w, u64(len(frames)))
    for i := len(frames) - 1; i >= 0; i -= 1 {
        f := frames[i]
        ser_write_uvar(w, u64(f.buttons))
        for a in f.axes { ser_write_u16(w, transmute(u16)a) }
    }
}

// Calls fn(seq, frame) oldest first. false on a malformed packet.
net_input_unpack :: proc(data: []u8, fn: proc(user: rawptr, seq: u32, f: Input_Frame), user: rawptr) -> bool {
    r := ser_reader(data)
    newest := ser_read_u32(&r)
    n := ser_read_uvar(&r)
    if r.err || n > 256 || u64(newest) + 1 < n { return false }
    frames: [256]Input_Frame
    for i in 0 ..< int(n) {
        frames[i].buttons = u32(ser_read_uvar(&r))
        for &a in frames[i].axes { a = transmute(i16)ser_read_u16(&r) }
    }
    if r.err { return false }
    for i := int(n) - 1; i >= 0; i -= 1 { fn(user, newest - u32(i), frames[i]) }
    return true
}

NET_PREDICT_MAX :: 128

Net_Predict :: struct {
    seq:     u32, // next input sequence number
    pending: [NET_PREDICT_MAX]Input_Frame, // by seq % NET_PREDICT_MAX
    acked:   u32, // inputs [0, acked) are reflected in the last server state
    replays: int, // inputs re-applied by reconciliation (stats)
}

// Record this tick's input; returns its sequence number. Apply it to the
// local (predicted) state yourself right away.
net_predict_push :: proc(p: ^Net_Predict, f: Input_Frame) -> u32 {
    s := p.seq
    p.pending[s % NET_PREDICT_MAX] = f
    p.seq += 1
    return s
}

// The last `n` inputs (oldest first) for a redundant input packet.
net_predict_recent :: proc(p: ^Net_Predict, n: int, out: []Input_Frame) -> (newest: u32, count: int) {
    if p.seq == 0 { return 0, 0 }
    count = min(n, int(p.seq - p.acked), len(out), NET_PREDICT_MAX)
    count = max(count, 1)
    newest = p.seq - 1
    for i in 0 ..< count { out[i] = p.pending[(newest - u32(count - 1 - i)) % NET_PREDICT_MAX] }
    return
}

// Server state that reflects inputs [0, processed): load it, then re-apply
// the inputs the server has not processed yet. Stale (older) states are
// ignored. `load` and `step` act on the client's predicted state.
net_predict_reconcile :: proc(p: ^Net_Predict, processed: u32, state: []u8, user: rawptr, load: proc(user: rawptr, state: []u8), step: proc(user: rawptr, f: Input_Frame)) -> bool {
    if processed < p.acked || processed > p.seq || p.seq - processed > NET_PREDICT_MAX { return false }
    p.acked = processed
    load(user, state)
    for s := processed; s < p.seq; s += 1 {
        step(user, p.pending[s % NET_PREDICT_MAX])
        p.replays += 1
    }
    return true
}
