package voidengine

// ============================================================================
// UDP transport (G2): connections over one non-blocking UDP socket, with a
// reliable-ordered and an unreliable channel, a connect/accept handshake
// that hands out a per-connection token, piggybacked acks (latest sequence
// + 32-bit history), resend of unacked reliable messages after ~1.5 RTT,
// keepalives and a timeout. The rollback / prediction layers (rollback.odin,
// netcode.odin) send their input packets over the unreliable channel and
// session control over the reliable one.
//
//   h: Net_Udp_Host
//   net_udp_open(&h, port = 0)                    // 0: any free port
//   c := net_udp_connect(&h, {net.IP4_Loopback, server_port})
//   net_udp_send(&h, c, .Reliable, bytes)
//   for ev in net_udp_poll(&h, now_ms) { ... }    // Connected / Message / Disconnected
//   net_udp_close(&h)
//
// Wire format (little endian): magic u32, kind u8, token u32, seq u16,
// ack u16, ack_bits u32, then messages: channel u8, [id u16 if reliable],
// len u16, bytes. Packets stay under NET_UDP_MTU. `drop_every` (tests) drops
// every Nth outgoing packet to exercise the resend path on a lossless loopback.
// ============================================================================

import "core:math/rand"
import "core:net"

NET_UDP_MAGIC :: u32(0x31454E56) // "VNE1"
NET_UDP_MTU :: 1200
NET_UDP_HEADER :: 17
NET_UDP_TIMEOUT_MS :: 3000
NET_UDP_KEEPALIVE_MS :: 250
NET_UDP_CONNECT_RETRY_MS :: 100
NET_UDP_MAX_CONNS :: 32 // default connection slots

Net_Udp_Channel :: enum u8 { Unreliable, Reliable }
Net_Udp_Kind :: enum u8 { Connect, Accept, Data, Disconnect }
Net_Udp_State :: enum u8 { Free, Connecting, Connected }

Net_Udp_Event_Kind :: enum u8 { Connected, Message, Disconnected }
Net_Udp_Event :: struct {
    kind:    Net_Udp_Event_Kind,
    conn:    int,
    channel: Net_Udp_Channel,
    data:    []u8, // valid until the next poll
}

@(private="file")
Net_Udp_Pending :: struct { id: u16, data: []u8, last_sent: i64, sends: int }

Net_Udp_Conn :: struct {
    state:       Net_Udp_State,
    remote:      net.Endpoint,
    token:       u32,
    salt:        u32, // client's connect nonce (matches Accept to Connect)
    local_seq:   u16,
    remote_seq:  u16,
    recv_bits:   u32, // bit i: remote_seq - 1 - i received
    have_remote: bool,
    // reliable send side
    next_id:     u16,
    pending:     [dynamic]Net_Udp_Pending,
    sent_ids:    [256][dynamic]u16, // reliable ids carried by local packet seq (ring)
    sent_time:   [256]i64,
    // reliable receive side (ordered)
    expect_id:   u16,
    held:        map[u16][]u8,
    unreliable_out: [dynamic][]u8,
    last_recv:   i64,
    last_send:   i64,
    rtt_ms:      f32,
    ack_due:     bool, // reliable data arrived: ack it on the next poll
}

Net_Udp_Host :: struct {
    sock:       net.UDP_Socket,
    open:       bool,
    port:       int,
    conns:      []Net_Udp_Conn, // max_conns slots (net_udp_open)
    accept:     bool, // accept incoming connections (servers)
    events:     [dynamic]Net_Udp_Event,
    scratch:    [dynamic][]u8, // event payloads of the last poll
    drop_every: int,  // tests: drop every Nth outgoing packet (0 = off)
    sent_count: int,
    resends:    int,
}

net_udp_open :: proc(h: ^Net_Udp_Host, port := 0, accept := true, bind := net.IP4_Loopback, max_conns := NET_UDP_MAX_CONNS) -> bool {
    sock, err := net.make_bound_udp_socket(bind, port)
    if err != nil { return false }
    if net.set_blocking(sock, false) != nil { net.close(sock); return false }
    h.sock = sock
    h.open = true
    h.conns = make([]Net_Udp_Conn, max(max_conns, 1))
    h.accept = accept
    h.port = port
    if ep, e := net.bound_endpoint(sock); e == nil { h.port = ep.port }
    return true
}

@(private="file")
conn_reset :: proc(c: ^Net_Udp_Conn) {
    for p in c.pending { delete(p.data) }
    delete(c.pending)
    for &l in c.sent_ids { delete(l) }
    for _, d in c.held { delete(d) }
    delete(c.held)
    for d in c.unreliable_out { delete(d) }
    delete(c.unreliable_out)
    c^ = {}
}

@(private="file")
clear_scratch :: proc(h: ^Net_Udp_Host) {
    for d in h.scratch { delete(d) }
    clear(&h.scratch)
    clear(&h.events)
}

net_udp_close :: proc(h: ^Net_Udp_Host) {
    if !h.open { return }
    for &c, i in h.conns {
        if c.state == .Connected { send_raw(h, i, .Disconnect, nil, 0) }
        conn_reset(&c)
    }
    clear_scratch(h)
    delete(h.events)
    delete(h.scratch)
    delete(h.conns)
    h.conns = nil
    net.close(h.sock)
    h.open = false
}

// Start connecting to a server; the connection reports Connected from poll.
net_udp_connect :: proc(h: ^Net_Udp_Host, to: net.Endpoint) -> int {
    for &c, i in h.conns {
        if c.state != .Free { continue }
        c.state = .Connecting
        c.remote = to
        c.salt = rand.uint32() | 1
        c.last_send = -NET_UDP_CONNECT_RETRY_MS
        c.rtt_ms = 100
        return i
    }
    return -1
}

net_udp_connected :: proc(h: ^Net_Udp_Host, conn: int) -> bool {
    return conn >= 0 && conn < len(h.conns) && h.conns[conn].state == .Connected
}

// Queue a message (copied). Reliable ones arrive once, in order.
net_udp_send :: proc(h: ^Net_Udp_Host, conn: int, ch: Net_Udp_Channel, data: []u8) -> bool {
    if !net_udp_connected(h, conn) || len(data) > NET_UDP_MTU - NET_UDP_HEADER - 5 { return false }
    c := &h.conns[conn]
    cp := make([]u8, len(data))
    copy(cp, data)
    if ch == .Reliable {
        append(&c.pending, Net_Udp_Pending{id = c.next_id, data = cp, last_sent = -1 << 40})
        c.next_id += 1
    } else {
        append(&c.unreliable_out, cp)
    }
    return true
}

@(private="file")
put_u16 :: proc(b: ^[dynamic]u8, v: u16) { append(b, u8(v), u8(v >> 8)) }
@(private="file")
put_u32 :: proc(b: ^[dynamic]u8, v: u32) { append(b, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)) }
@(private="file")
get_u16 :: proc(b: []u8, o: int) -> u16 { return u16(b[o]) | u16(b[o + 1]) << 8 }
@(private="file")
get_u32 :: proc(b: []u8, o: int) -> u32 { return u32(b[o]) | u32(b[o + 1]) << 8 | u32(b[o + 2]) << 16 | u32(b[o + 3]) << 24 }

@(private="file")
header :: proc(b: ^[dynamic]u8, kind: Net_Udp_Kind, token: u32, seq, ack: u16, bits: u32) {
    put_u32(b, NET_UDP_MAGIC)
    append(b, u8(kind))
    put_u32(b, token)
    put_u16(b, seq)
    put_u16(b, ack)
    put_u32(b, bits)
}

@(private="file")
transmit :: proc(h: ^Net_Udp_Host, to: net.Endpoint, b: []u8) {
    h.sent_count += 1
    if h.drop_every > 0 && h.sent_count % h.drop_every == 0 { return }
    net.send_udp(h.sock, b, to)
}

// Control packets (Connect / Accept / Disconnect): token field carries the
// salt for Connect, the token for the others; payload = salt for Accept.
@(private="file")
send_raw :: proc(h: ^Net_Udp_Host, conn: int, kind: Net_Udp_Kind, extra: []u8, now: i64) {
    c := &h.conns[conn]
    b := make([dynamic]u8, 0, 32, context.temp_allocator)
    header(&b, kind, kind == .Connect ? c.salt : c.token, 0, 0, 0)
    if kind == .Accept { put_u32(&b, c.salt) }
    transmit(h, c.remote, b[:])
    c.last_send = now
}

@(private="file")
seq_newer :: proc(a, b: u16) -> bool { return a != b && u16(a - b) < 0x8000 }

// One data packet: acks, then due reliable messages, then unreliable ones.
@(private="file")
send_data :: proc(h: ^Net_Udp_Host, conn: int, now: i64) {
    c := &h.conns[conn]
    b := make([dynamic]u8, 0, NET_UDP_MTU, context.temp_allocator)
    seq := c.local_seq
    c.local_seq += 1
    header(&b, .Data, c.token, seq, c.remote_seq, c.recv_bits)
    slot := int(seq) & 255
    clear(&c.sent_ids[slot])
    c.sent_time[slot] = now
    resend_after := i64(max(c.rtt_ms * 1.5, 30))
    for &p in c.pending {
        if now - p.last_sent < resend_after { continue }
        if len(b) + 5 + len(p.data) > NET_UDP_MTU { break }
        append(&b, u8(Net_Udp_Channel.Reliable))
        put_u16(&b, p.id)
        put_u16(&b, u16(len(p.data)))
        append(&b, ..p.data)
        if p.sends > 0 { h.resends += 1 }
        p.sends += 1
        p.last_sent = now
        append(&c.sent_ids[slot], p.id)
    }
    for d in c.unreliable_out {
        if len(b) + 3 + len(d) > NET_UDP_MTU { break }
        append(&b, u8(Net_Udp_Channel.Unreliable))
        put_u16(&b, u16(len(d)))
        append(&b, ..d)
    }
    for d in c.unreliable_out { delete(d) }
    clear(&c.unreliable_out)
    transmit(h, c.remote, b[:])
    c.last_send = now
    c.ack_due = false
}

@(private="file")
event :: proc(h: ^Net_Udp_Host, kind: Net_Udp_Event_Kind, conn: int, ch: Net_Udp_Channel = .Unreliable, data: []u8 = nil) {
    d: []u8
    if data != nil {
        d = make([]u8, len(data))
        copy(d, data)
        append(&h.scratch, d)
    }
    append(&h.events, Net_Udp_Event{kind = kind, conn = conn, channel = ch, data = d})
}

@(private="file")
on_ack :: proc(c: ^Net_Udp_Conn, seq: u16, now: i64) {
    slot := int(seq) & 255
    ids := &c.sent_ids[slot]
    if len(ids) == 0 && c.sent_time[slot] == 0 { return }
    if c.sent_time[slot] > 0 {
        sample := f32(now - c.sent_time[slot])
        c.rtt_ms = c.rtt_ms * 0.9 + sample * 0.1
        c.sent_time[slot] = 0
    }
    for id in ids {
        for p, k in c.pending {
            if p.id == id { delete(p.data); ordered_remove(&c.pending, k); break }
        }
    }
    clear(ids)
}

@(private="file")
receive :: proc(h: ^Net_Udp_Host, buf: []u8, from: net.Endpoint, now: i64) {
    if len(buf) < NET_UDP_HEADER || get_u32(buf, 0) != NET_UDP_MAGIC { return }
    kind := Net_Udp_Kind(buf[4])
    token := get_u32(buf, 5)
    // find the connection for this endpoint
    ci := -1
    for &c, i in h.conns {
        if c.state != .Free && c.remote == from { ci = i; break }
    }
    switch kind {
    case .Connect:
        if !h.accept { return }
        if ci < 0 {
            for &c, i in h.conns {
                if c.state != .Free { continue }
                c.state = .Connected
                c.remote = from
                c.salt = token
                c.token = rand.uint32() | 1
                c.rtt_ms = 100
                c.last_recv = now
                ci = i
                event(h, .Connected, i)
                break
            }
            if ci < 0 { return } // full
        }
        // (re)send Accept: the client may have lost the first one
        if h.conns[ci].salt == token { send_raw(h, ci, .Accept, nil, now) }
        return
    case .Accept:
        if ci < 0 || h.conns[ci].state != .Connecting || len(buf) < NET_UDP_HEADER + 4 { return }
        c := &h.conns[ci]
        if get_u32(buf, NET_UDP_HEADER) != c.salt { return }
        c.token = token
        c.state = .Connected
        c.last_recv = now
        event(h, .Connected, ci)
        send_data(h, ci, now) // first ack so the server learns the path works
        return
    case .Disconnect:
        if ci >= 0 && h.conns[ci].token == token {
            event(h, .Disconnected, ci)
            conn_reset(&h.conns[ci])
        }
        return
    case .Data:
    case:
        return
    }
    if ci < 0 { return }
    c := &h.conns[ci]
    if c.state != .Connected || c.token != token { return }
    c.last_recv = now
    seq := get_u16(buf, 9)
    ack := get_u16(buf, 11)
    bits := get_u32(buf, 13)
    // acks for our packets
    on_ack(c, ack, now)
    for i in 0 ..< u16(32) {
        if bits & (1 << i) != 0 { on_ack(c, ack - 1 - i, now) }
    }
    // record their sequence
    if !c.have_remote {
        c.have_remote = true
        c.remote_seq = seq
        c.recv_bits = 0
    } else if seq_newer(seq, c.remote_seq) {
        shift := u32(seq - c.remote_seq)
        c.recv_bits = shift >= 32 ? 0 : (c.recv_bits << shift)
        if shift <= 32 { c.recv_bits |= 1 << (shift - 1) }
        c.remote_seq = seq
    } else {
        d := u32(c.remote_seq - seq)
        if d >= 1 && d <= 32 { c.recv_bits |= 1 << (d - 1) }
    }
    // messages
    o := NET_UDP_HEADER
    for o < len(buf) {
        ch := Net_Udp_Channel(buf[o])
        o += 1
        if ch == .Reliable {
            if o + 4 > len(buf) { return }
            id := get_u16(buf, o)
            n := int(get_u16(buf, o + 2))
            o += 4
            if o + n > len(buf) { return }
            data := buf[o:][:n]
            o += n
            c.ack_due = true
            if id == c.expect_id {
                event(h, .Message, ci, .Reliable, data)
                c.expect_id += 1
                // release held successors in order
                for {
                    nd, ok := c.held[c.expect_id]
                    if !ok { break }
                    event(h, .Message, ci, .Reliable, nd)
                    delete(nd)
                    delete_key(&c.held, c.expect_id)
                    c.expect_id += 1
                }
            } else if seq_newer(id, c.expect_id) && id not_in c.held {
                cp := make([]u8, n)
                copy(cp, data)
                c.held[id] = cp
            } // else a duplicate of something delivered
        } else {
            if o + 2 > len(buf) { return }
            n := int(get_u16(buf, o))
            o += 2
            if o + n > len(buf) { return }
            event(h, .Message, ci, .Unreliable, buf[o:][:n])
            o += n
        }
    }
}

// Pump the socket: read everything waiting, (re)send connects, data,
// resends and keepalives, time out silent connections. Returns this poll's
// events (payloads valid until the next poll).
net_udp_poll :: proc(h: ^Net_Udp_Host, now_ms: i64) -> []Net_Udp_Event {
    clear_scratch(h)
    if !h.open { return nil }
    buf: [2048]u8
    for _ in 0 ..< 1024 {
        n, from, err := net.recv_udp(h.sock, buf[:])
        if err != nil || n <= 0 { break }
        receive(h, buf[:n], from, now_ms)
    }
    for &c, i in h.conns {
        switch c.state {
        case .Free:
        case .Connecting:
            if now_ms - c.last_send >= NET_UDP_CONNECT_RETRY_MS {
                send_raw(h, i, .Connect, nil, now_ms)
                if c.last_recv == 0 { c.last_recv = now_ms } // connect timeout clock
            }
            if now_ms - c.last_recv > NET_UDP_TIMEOUT_MS {
                event(h, .Disconnected, i)
                conn_reset(&c)
            }
        case .Connected:
            if now_ms - c.last_recv > NET_UDP_TIMEOUT_MS {
                event(h, .Disconnected, i)
                conn_reset(&c)
                continue
            }
            due := c.ack_due || len(c.unreliable_out) > 0 || now_ms - c.last_send >= NET_UDP_KEEPALIVE_MS
            resend_after := i64(max(c.rtt_ms * 1.5, 30))
            for p in c.pending { if now_ms - p.last_sent >= resend_after { due = true; break } }
            if due { send_data(h, i, now_ms) }
        }
    }
    return h.events[:]
}

// Leave a connection (the peer sees Disconnected).
net_udp_disconnect :: proc(h: ^Net_Udp_Host, conn: int) {
    if conn < 0 || conn >= len(h.conns) || h.conns[conn].state == .Free { return }
    if h.conns[conn].state == .Connected { send_raw(h, conn, .Disconnect, nil, 0) }
    conn_reset(&h.conns[conn])
}
