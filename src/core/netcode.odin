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

import "core:math"
import "core:net"

Net_Packet :: struct {
    deliver_at: f64,
    order:      u64, // send order (stable tie-break)
    data:       []u8,
    to:         net.Endpoint, // where it goes (the UDP host's simulated conditions); zero on an in-memory link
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

// Copies data. Jitter can reorder packets, as a real network does. `to`
// rides along for a transport that sends the packet on when it is due.
net_link_send :: proc(l: ^Net_Link, now: f64, data: []u8, to: net.Endpoint = {}) {
    l.sent += 1
    if rng_f32(&l.rng) < l.loss { l.lost += 1; return }
    at := now + l.latency + (l.jitter > 0 ? f64(rng_f32(&l.rng)) * l.jitter : 0)
    append(&l.queue, Net_Packet{deliver_at = at, order = l.next, data = slice_clone_u8(data), to = to})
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
    p, has := net_link_pop(l, now)
    return p.data, has
}

// As net_link_recv, with the whole packet (its destination too).
net_link_pop :: proc(l: ^Net_Link, now: f64) -> (pkt: Net_Packet, ok: bool) {
    best := -1
    for p, i in l.queue {
        if p.deliver_at > now { continue }
        if best < 0 || p.deliver_at < l.queue[best].deliver_at || (p.deliver_at == l.queue[best].deliver_at && p.order < l.queue[best].order) { best = i }
    }
    if best < 0 { return {}, false }
    pkt = l.queue[best]
    ordered_remove(&l.queue, best)
    l.delivered += 1
    return pkt, true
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

// ---------------------------------------------------------------------------
// Smoothing of corrections (genre Phase 7): after a reconciliation the
// predicted state may jump. A small error is added to a visual offset that
// decays (half-life `half_life` s), so the drawn player glides onto the
// corrected path; a big one (a teleport, a respawn) snaps.
//   before := my_pos(); net_predict_reconcile(...); net_smooth_correct(&sm, before, my_pos())
//   draw at my_pos() + net_smooth_step(&sm, dt)
// ---------------------------------------------------------------------------

Net_Smooth :: struct {
    offset:      [3]f32,
    snap_dist:   f32, // errors at least this big snap (0: 2 m)
    half_life:   f32, // seconds (0: 0.1)
    corrections: int, // reconciliations that moved the player by 1 mm .. snap_dist (smoothed)
    snaps:       int, // bigger ones (a respawn, a teleport): drawn at once, not in the error stats
    max_err:     f32, // of the smoothed corrections
    sum_err:     f64,
}

net_smooth_correct :: proc "contextless" (s: ^Net_Smooth, before, after: [3]f32) {
    e := before - after
    d := math.sqrt(e.x * e.x + e.y * e.y + e.z * e.z)
    if d < 0.001 { return }
    snap := s.snap_dist > 0 ? s.snap_dist : 2
    if d >= snap { s.offset = {}; s.snaps += 1; return }
    s.corrections += 1
    s.max_err = max(s.max_err, d)
    s.sum_err += f64(d)
    s.offset += e
}

// Decays the offset by dt; returns the offset to add to the drawn position.
net_smooth_step :: proc "contextless" (s: ^Net_Smooth, dt: f32) -> [3]f32 {
    hl := s.half_life > 0 ? s.half_life : 0.1
    s.offset *= math.pow(f32(0.5), dt / hl)
    if s.offset.x * s.offset.x + s.offset.y * s.offset.y + s.offset.z * s.offset.z < 1e-8 { s.offset = {} }
    return s.offset
}

// ---------------------------------------------------------------------------
// Server-side input queue per client: inputs arrive redundantly, late, twice
// and out of order (net_input_unpack); the server takes them in sequence,
// one per tick. When the next one has not arrived it repeats the last input
// without consuming a sequence number (the client's prediction then differs
// and reconciliation corrects it); when too many are queued (a burst after a
// stall) it takes extra ones so the delay does not grow, and a hole that
// newer inputs are well past is skipped (lost for good).
// ---------------------------------------------------------------------------

NET_INPUT_RING :: 128

Net_Input_Queue :: struct {
    frames:     [NET_INPUT_RING]Input_Frame,
    have:       [NET_INPUT_RING]bool,
    next:       u32, // next sequence to apply; inputs [0, next) are applied (the ack)
    newest:     u32, // newest sequence seen + 1
    last:       Input_Frame,
    max_buffer: int, // backlog that triggers catching up (0: 3)
    starved:    int, // ticks with no input to take
    late:       int, // arrived after their turn
    caught_up:  int, // extra inputs taken to drain a burst
    skipped:    int, // holes given up on
}

net_input_queue_add :: proc "contextless" (q: ^Net_Input_Queue, seq: u32, f: Input_Frame) {
    if seq < q.next { q.late += 1; return }
    if seq >= q.next + NET_INPUT_RING { return } // absurdly far ahead
    i := seq % NET_INPUT_RING
    if q.have[i] { return }
    q.frames[i] = f
    q.have[i] = true
    q.newest = max(q.newest, seq + 1)
}

// Callback shape for net_input_unpack.
net_input_queue_add_cb :: proc(user: rawptr, seq: u32, f: Input_Frame) { net_input_queue_add((^Net_Input_Queue)(user), seq, f) }

net_input_queue_backlog :: proc "contextless" (q: ^Net_Input_Queue) -> int { return int(q.newest) - int(q.next) }

// The inputs to apply this tick (one; more to drain a burst; the last input
// repeated when starved). Returns how many it wrote into out.
net_input_queue_take :: proc "contextless" (q: ^Net_Input_Queue, out: []Input_Frame) -> int {
    n := 0
    limit := q.max_buffer > 0 ? q.max_buffer : 3
    for n < len(out) {
        i := q.next % NET_INPUT_RING
        if !q.have[i] {
            if net_input_queue_backlog(q) > limit + 1 { q.next += 1; q.skipped += 1; continue }
            break
        }
        out[n] = q.frames[i]
        q.last = q.frames[i]
        q.have[i] = false
        q.next += 1
        n += 1
        if net_input_queue_backlog(q) <= limit { break }
        q.caught_up += 1
    }
    if n == 0 && len(out) > 0 { q.starved += 1; out[0] = q.last; return 1 }
    return n
}
