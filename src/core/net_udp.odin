package voidengine

// ============================================================================
// UDP transport (G2): connections over one non-blocking UDP socket, with a
// reliable-ordered and an unreliable channel, a connect/accept handshake
// that hands out a per-connection token, piggybacked acks (latest sequence
// + 32-bit history), resend of unacked reliable messages after ~1.5 RTT,
// keepalives and a timeout. The rollback / prediction / lockstep layers
// (rollback.odin, netcode.odin, net_session.odin, lockstep.odin) send their
// input packets over the unreliable channel and session control over the
// reliable one.
//
//   h: Net_Udp_Host
//   net_udp_open(&h, port = 0)                    // 0: any free port
//   c := net_udp_connect(&h, {net.IP4_Loopback, server_port})
//   net_udp_send(&h, c, .Reliable, bytes)
//   for ev in net_udp_poll(&h, now_ms) { ... }    // Connected / Message / Disconnected / Punched
//   net_udp_close(&h)
//
// Genre Phase 7 (docs/ONLINE.md) on the same host and wire:
//   - security: a server opened with `secure` (net_secure.odin) accepts only
//     clients that connect with net_udp_connect_secure (the server's public
//     key and a connect token); every packet after the handshake is sealed
//     with ChaCha20-Poly1305 and checked against a replay window. Rejected
//     packets are counted in `rejects`.
//   - simulated conditions: net_udp_simulate adds latency, jitter (which
//     reorders), and loss to everything the host sends, through a Net_Link.
//   - relay: a host with `relay_on` (the lobby, net_lobby.odin) forwards
//     Relay packets between registered peers; net_udp_connect_relayed makes
//     a connection that goes through it, otherwise like a direct one
//     (end-to-end sealed when secure: the relay cannot read it).
//   - hole punching: net_udp_punch sends probes to a peer's endpoints until
//     one of its probes arrives (event Punched); `nat` simulates a NAT's
//     inbound filter for tests (Cone: only from endpoints we sent to;
//     Symmetric: only from `nat_open` endpoints, so punching fails and the
//     game falls back to the relay).
//   - stats: net_udp_stats (RTT, loss estimate, bytes and packets).
//
// Wire format (little endian): magic u32, kind u8, token u32, seq u16,
// ack u16, ack_bits u32, then messages: channel u8, [id u16 if reliable],
// len u16, bytes. A sealed packet keeps magic, kind and token in clear, then
// a u64 counter, the rest encrypted, and a 16-byte tag. A relayed packet is
// magic, kind Relay, peer id u32, then the inner packet. Packets stay under
// NET_UDP_MTU. `drop_every` (tests) drops every Nth outgoing packet to
// exercise the resend path on a lossless loopback.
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
NET_UDP_RELAY_HEAD :: 9 // magic, kind, peer id
NET_UDP_PUNCH_MS :: 40  // probe interval
NET_UDP_PUNCH_TRIES :: 25

Net_Udp_Channel :: enum u8 { Unreliable, Reliable }
Net_Udp_Kind :: enum u8 { Connect, Accept, Data, Disconnect, Punch, Relay }
Net_Udp_State :: enum u8 { Free, Connecting, Connected }

Net_Udp_Event_Kind :: enum u8 { Connected, Message, Disconnected, Punched, Punch_Failed }
Net_Udp_Event :: struct {
    kind:    Net_Udp_Event_Kind,
    conn:    int,
    channel: Net_Udp_Channel,
    data:    []u8, // valid until the next poll
    from:    net.Endpoint, // Punched / Punch_Failed: the peer endpoint
    nonce:   u32,          // Punched / Punch_Failed: the punch's nonce
}

// Simulated inbound filter of a NAT in front of this host (tests).
Net_Nat_Sim :: enum u8 { Open, Cone, Symmetric }

@(private="file")
Net_Udp_Pending :: struct { id: u16, data: []u8, last_sent: i64, sends: int }

Net_Udp_Conn :: struct {
    state:       Net_Udp_State,
    remote:      net.Endpoint, // the peer, or the relay for a relayed connection
    relay_id:    u32,          // 0: direct; else the peer's id at the relay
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
    ack_state:   [256]u8, // 1 sent, 2 acked (loss estimate)
    // reliable receive side (ordered)
    expect_id:   u16,
    held:        map[u16][]u8,
    unreliable_out: [dynamic][]u8,
    last_recv:   i64,
    last_send:   i64,
    rtt_ms:      f32,
    ack_due:     bool, // reliable data arrived: ack it on the next poll
    // security (net_secure.odin)
    crypt:       Net_Crypt,
    secure:      bool, // client: connect with a key exchange; server: set when it accepted one
    server_pub:  [NET_KEY_SIZE]u8, // client: the pinned server key
    eph_priv:    [NET_KEY_SIZE]u8, // client: ephemeral key until Accept
    eph_pub:     [NET_KEY_SIZE]u8,
    conn_token:  [NET_TOKEN_SIZE]u8, // client: the connect token it presents
    accept_extra: [NET_KEY_SIZE + NET_TAG_SIZE]u8, // server: resent with every Accept
    client_id:   u64, // server: from the connect token (0 on a plain host)
    // stats
    loss:        f32, // smoothed fraction of packets not acked
    packets_sent, packets_recv: int,
    bytes_sent, bytes_recv: int,
    sent_seq:    [256]u16, // full sequence in each send ring slot; rejects delayed ACKs after wrap
}

Net_Udp_Punch :: struct {
    to:      [2]net.Endpoint, // public and local endpoint of the peer (either may be zero)
    nonce:   u32,
    sends:   int,
    last:    i64,
    done:    bool,
    got:     bool, // one of the peer's probes arrived
    from:    net.Endpoint,
}

Net_Udp_Stats :: struct {
    rtt_ms:       f32,
    loss:         f32,
    packets_sent, packets_recv: int,
    bytes_sent, bytes_recv:     int,
    resends:      int,
    pending_reliable: int,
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
    // Phase 7
    secure:     ^Net_Secure_Server, // server: require a key exchange and a token (nil: plain)
    rejects:    Net_Secure_Rejects,
    sim:        Net_Link, // simulated latency / jitter / loss on outgoing packets
    sim_on:     bool,
    nat:        Net_Nat_Sim,
    nat_sent:   map[net.Endpoint]bool, // Cone: endpoints we sent to
    nat_open:   [dynamic]net.Endpoint, // Symmetric: the only endpoints that get through (lobby / relay)
    nat_dropped: int,
    relay_on:   bool, // forward Relay packets between registered peers
    relay_ids:  map[u32]net.Endpoint,
    relay_eps:  map[net.Endpoint]u32,
    relayed:    int, // packets forwarded
    relayed_bytes: int,
    punches:    [dynamic]Net_Udp_Punch,
    bytes_sent, bytes_recv: int,
    packets_recv: int,
    tap:        ^[dynamic][]u8, // tests: a copy of every packet put on the wire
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

// Latency (one way), jitter (uniform extra delay, so packets reorder) and
// loss on every packet this host sends, from a seeded Rng.
net_udp_simulate :: proc(h: ^Net_Udp_Host, latency_ms, jitter_ms: f64, loss: f32, seed: u64) {
    net_link_destroy(&h.sim)
    h.sim = net_link_make(latency_ms / 1000, jitter_ms / 1000, loss, seed)
    h.sim_on = latency_ms > 0 || jitter_ms > 0 || loss > 0
}

// The endpoint others reach this host at on loopback.
net_udp_endpoint :: proc(h: ^Net_Udp_Host) -> net.Endpoint { return {net.IP4_Loopback, h.port} }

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
        if c.state == .Connected { send_raw(h, i, .Disconnect, 0) }
        conn_reset(&c)
    }
    // packets still in the simulated link go out now (a clean goodbye)
    for {
        p, ok := net_link_pop(&h.sim, 1e18)
        if !ok { break }
        net.send_udp(h.sock, p.data, p.to)
        delete(p.data)
    }
    net_link_destroy(&h.sim)
    clear_scratch(h)
    delete(h.events)
    delete(h.scratch)
    delete(h.conns)
    delete(h.nat_sent)
    delete(h.nat_open)
    delete(h.relay_ids)
    delete(h.relay_eps)
    delete(h.punches)
    h.events, h.scratch, h.nat_sent, h.nat_open, h.relay_ids, h.relay_eps, h.punches = nil, nil, nil, nil, nil, nil, nil
    h.sim = {}
    h.sim_on = false
    h.conns = nil
    net.close(h.sock)
    h.open = false
}

@(private="file")
new_conn :: proc(h: ^Net_Udp_Host, to: net.Endpoint) -> int {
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

// Start connecting to a server; the connection reports Connected from poll.
net_udp_connect :: proc(h: ^Net_Udp_Host, to: net.Endpoint) -> int { return new_conn(h, to) }

// Connect with a key exchange: `server_pub` is the server's static public key
// (from the lobby or config), `token` a connect token for it (net_token_issue).
net_udp_connect_secure :: proc(h: ^Net_Udp_Host, to: net.Endpoint, server_pub: [NET_KEY_SIZE]u8, token: [NET_TOKEN_SIZE]u8) -> int {
    i := new_conn(h, to)
    if i < 0 { return -1 }
    c := &h.conns[i]
    c.secure = true
    c.server_pub = server_pub
    c.conn_token = token
    c.eph_priv, c.eph_pub = net_keypair()
    return i
}

// Connect to `peer_id` through the relay at `relay` (both registered with it).
net_udp_connect_relayed :: proc(h: ^Net_Udp_Host, relay: net.Endpoint, peer_id: u32) -> int {
    i := new_conn(h, relay)
    if i >= 0 { h.conns[i].relay_id = peer_id }
    return i
}

net_udp_connect_relayed_secure :: proc(h: ^Net_Udp_Host, relay: net.Endpoint, peer_id: u32, server_pub: [NET_KEY_SIZE]u8, token: [NET_TOKEN_SIZE]u8) -> int {
    i := net_udp_connect_secure(h, relay, server_pub, token)
    if i >= 0 { h.conns[i].relay_id = peer_id }
    return i
}

net_udp_connected :: proc(h: ^Net_Udp_Host, conn: int) -> bool {
    return conn >= 0 && conn < len(h.conns) && h.conns[conn].state == .Connected
}

// The client id from the connect token (secure servers; 0 otherwise).
net_udp_client_id :: proc(h: ^Net_Udp_Host, conn: int) -> u64 {
    return conn >= 0 && conn < len(h.conns) ? h.conns[conn].client_id : 0
}

@(private="file")
overhead :: proc "contextless" (c: ^Net_Udp_Conn) -> int {
    return (c.crypt.on || c.secure ? NET_SECURE_OVERHEAD : 0) + (c.relay_id != 0 ? NET_UDP_RELAY_HEAD : 0)
}

// The largest message net_udp_send takes on this connection.
net_udp_max_message :: proc(h: ^Net_Udp_Host, conn: int) -> int {
    if conn < 0 || conn >= len(h.conns) { return 0 }
    return NET_UDP_MTU - NET_UDP_HEADER - 5 - overhead(&h.conns[conn])
}

// Queue a message (copied). Reliable ones arrive once, in order.
net_udp_send :: proc(h: ^Net_Udp_Host, conn: int, ch: Net_Udp_Channel, data: []u8) -> bool {
    if !net_udp_connected(h, conn) || len(data) > net_udp_max_message(h, conn) { return false }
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

net_udp_stats :: proc(h: ^Net_Udp_Host, conn: int) -> Net_Udp_Stats {
    if conn < 0 || conn >= len(h.conns) { return {} }
    c := &h.conns[conn]
    return {rtt_ms = c.rtt_ms, loss = c.loss, packets_sent = c.packets_sent, packets_recv = c.packets_recv,
        bytes_sent = c.bytes_sent, bytes_recv = c.bytes_recv, resends = h.resends, pending_reliable = len(c.pending)}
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
transmit :: proc(h: ^Net_Udp_Host, to: net.Endpoint, b: []u8, now: i64) {
    h.sent_count += 1
    if h.drop_every > 0 && h.sent_count % h.drop_every == 0 { return }
    h.bytes_sent += len(b)
    if h.nat != .Open { h.nat_sent[to] = true }
    if h.tap != nil {
        cp := make([]u8, len(b))
        copy(cp, b)
        append(h.tap, cp)
    }
    if h.sim_on {
        net_link_send(&h.sim, f64(now) / 1000, b, to)
        return
    }
    net.send_udp(h.sock, b, to)
}

// A connection's packet: wrapped for the relay when it goes through one.
@(private="file")
conn_transmit :: proc(h: ^Net_Udp_Host, ci: int, b: []u8, now: i64) {
    c := &h.conns[ci]
    c.packets_sent += 1
    c.bytes_sent += len(b)
    if c.relay_id == 0 { transmit(h, c.remote, b, now); return }
    w := make([dynamic]u8, 0, len(b) + NET_UDP_RELAY_HEAD, context.temp_allocator)
    put_u32(&w, NET_UDP_MAGIC)
    append(&w, u8(Net_Udp_Kind.Relay))
    put_u32(&w, c.relay_id)
    append(&w, ..b)
    transmit(h, c.remote, w[:], now)
}

// Seal (secure connections) and send a packet built in the plain layout.
@(private="file")
conn_send_packet :: proc(h: ^Net_Udp_Host, ci: int, plain: []u8, now: i64) {
    c := &h.conns[ci]
    if !c.crypt.on { conn_transmit(h, ci, plain, now); return }
    out := make([dynamic]u8, 0, len(plain) + NET_SECURE_OVERHEAD, context.temp_allocator)
    net_crypt_seal_packet(&c.crypt, plain[:9], plain[9:], &out)
    conn_transmit(h, ci, out[:], now)
}

// Control packets (Connect / Accept / Disconnect): token field carries the
// salt for Connect, the token for the others; payload = salt for Accept
// (plus the server's ephemeral key and a confirmation tag when secure); a
// secure Connect carries version, the client's ephemeral key and its token.
@(private="file")
send_raw :: proc(h: ^Net_Udp_Host, conn: int, kind: Net_Udp_Kind, now: i64) {
    c := &h.conns[conn]
    b := make([dynamic]u8, 0, 128, context.temp_allocator)
    header(&b, kind, kind == .Connect ? c.salt : c.token, 0, 0, 0)
    switch kind {
    case .Accept:
        put_u32(&b, c.salt)
        if c.crypt.on { append(&b, ..c.accept_extra[:]) }
    case .Connect:
        if c.secure {
            append(&b, 1)
            append(&b, ..c.eph_pub[:])
            append(&b, ..c.conn_token[:])
        }
    case .Disconnect:
        conn_send_packet(h, conn, b[:], now)
        c.last_send = now
        return
    case .Data, .Punch, .Relay:
    }
    conn_transmit(h, conn, b[:], now)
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
    // nothing received yet: ack nothing (0xFFFF names a packet the peer has
    // not sent, so a default "ack 0" cannot retire a lost first packet)
    header(&b, .Data, c.token, seq, c.have_remote ? c.remote_seq : 0xFFFF, c.have_remote ? c.recv_bits : 0)
    slot := int(seq) & 255
    // loss estimate: was the packet 64 sends ago ever acked?
    old := int(seq - 64) & 255
    if c.ack_state[old] != 0 {
        lost: f32 = c.ack_state[old] == 1 ? 1 : 0
        c.loss = c.loss * 0.95 + lost * 0.05
        c.ack_state[old] = 0
    }
    c.ack_state[slot] = 1
    c.sent_seq[slot] = seq
    clear(&c.sent_ids[slot])
    c.sent_time[slot] = now
    limit := NET_UDP_MTU - overhead(c)
    resend_after := i64(max(c.rtt_ms * 1.5, 30))
    for &p in c.pending {
        if now - p.last_sent < resend_after { continue }
        if len(b) + 5 + len(p.data) > limit { break }
        append(&b, u8(Net_Udp_Channel.Reliable))
        put_u16(&b, p.id)
        put_u16(&b, u16(len(p.data)))
        append(&b, ..p.data)
        if p.sends > 0 { h.resends += 1 }
        p.sends += 1
        p.last_sent = now
        append(&c.sent_ids[slot], p.id)
    }
    sent := 0
    for d in c.unreliable_out {
        if len(b) + 3 + len(d) > limit { break }
        append(&b, u8(Net_Udp_Channel.Unreliable))
        put_u16(&b, u16(len(d)))
        append(&b, ..d)
        sent += 1
    }
    // what did not fit goes in the next packet
    for d in c.unreliable_out[:sent] { delete(d) }
    remove_range(&c.unreliable_out, 0, sent)
    conn_send_packet(h, conn, b[:], now)
    c.last_send = now
    c.ack_due = false
}

@(private="file")
event :: proc(h: ^Net_Udp_Host, kind: Net_Udp_Event_Kind, conn: int, ch: Net_Udp_Channel = .Unreliable, data: []u8 = nil, from: net.Endpoint = {}, nonce: u32 = 0) {
    d: []u8
    if data != nil {
        d = make([]u8, len(data))
        copy(d, data)
        append(&h.scratch, d)
    }
    append(&h.events, Net_Udp_Event{kind = kind, conn = conn, channel = ch, data = d, from = from, nonce = nonce})
}

@(private="file")
on_ack :: proc(c: ^Net_Udp_Conn, seq: u16, now: i64) {
    slot := int(seq) & 255
    if c.ack_state[slot] != 1 || c.sent_seq[slot] != seq { return }
    c.ack_state[slot] = 2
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
find_conn :: proc(h: ^Net_Udp_Host, from: net.Endpoint, rid: u32) -> int {
    for &c, i in h.conns {
        if c.state != .Free && c.remote == from && c.relay_id == rid { return i }
    }
    return -1
}

// A packet from the wire (or net_udp_inject).
@(private="file")
receive :: proc(h: ^Net_Udp_Host, pkt: []u8, from: net.Endpoint, now: i64) {
    if len(pkt) < 9 || get_u32(pkt, 0) != NET_UDP_MAGIC { h.rejects.malformed += 1; return }
    h.packets_recv += 1
    h.bytes_recv += len(pkt)
    buf := pkt
    rid: u32 = 0
    if Net_Udp_Kind(buf[4]) == .Relay {
        id := get_u32(buf, 5)
        if h.relay_on { relay_forward(h, buf, from, id, now); return }
        rid = id // from peer `id` through the relay at `from`
        buf = buf[NET_UDP_RELAY_HEAD:]
        if len(buf) < 9 || get_u32(buf, 0) != NET_UDP_MAGIC { h.rejects.malformed += 1; return }
    }
    kind := Net_Udp_Kind(buf[4])
    token := get_u32(buf, 5)
    if kind == .Punch { on_punch(h, buf, from, now); return }
    ci := find_conn(h, from, rid)
    if ci >= 0 { h.conns[ci].packets_recv += 1; h.conns[ci].bytes_recv += len(pkt) }
    switch kind {
    case .Connect:
        if !h.accept || len(buf) < NET_UDP_HEADER { return }
        if ci < 0 {
            ci = accept_new(h, buf, from, rid, token, now)
            if ci < 0 { return }
        }
        // (re)send Accept: the client may have lost the first one
        if h.conns[ci].salt == token { send_raw(h, ci, .Accept, now) }
        return
    case .Accept:
        if ci < 0 || h.conns[ci].state != .Connecting || len(buf) < NET_UDP_HEADER + 4 { return }
        c := &h.conns[ci]
        if get_u32(buf, NET_UDP_HEADER) != c.salt { return }
        if c.secure && !finish_key_exchange(h, c, buf, token) { return }
        c.token = token
        c.state = .Connected
        c.last_recv = now
        event(h, .Connected, ci)
        send_data(h, ci, now) // first ack so the server learns the path works
        return
    case .Disconnect:
        if ci < 0 || h.conns[ci].token != token { h.rejects.unknown_session += 1; return }
        if h.conns[ci].crypt.on {
            body := make([dynamic]u8, context.temp_allocator)
            if !net_crypt_open_packet(&h.conns[ci].crypt, buf, 9, &body, &h.rejects) { return }
        }
        event(h, .Disconnected, ci)
        conn_reset(&h.conns[ci])
        return
    case .Data:
    case .Punch, .Relay:
        return
    case:
        h.rejects.malformed += 1
        return
    }
    if ci >= 0 && h.conns[ci].state == .Connecting { h.rejects.early += 1; return } // overtook the Accept
    if ci < 0 || h.conns[ci].state != .Connected || h.conns[ci].token != token { h.rejects.unknown_session += 1; return }
    c := &h.conns[ci]
    if c.crypt.on {
        body := make([dynamic]u8, 0, len(buf), context.temp_allocator)
        if !net_crypt_open_packet(&c.crypt, buf, 9, &body, &h.rejects) { return }
        plain := make([dynamic]u8, 0, 9 + len(body), context.temp_allocator)
        append(&plain, ..buf[:9])
        append(&plain, ..body[:])
        buf = plain[:]
    }
    if len(buf) < NET_UDP_HEADER { h.rejects.malformed += 1; return }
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

// A server takes a new connection: plain, or (secure host) only with a valid
// token and a key exchange. Returns the slot or -1.
@(private="file")
accept_new :: proc(h: ^Net_Udp_Host, buf: []u8, from: net.Endpoint, rid: u32, salt: u32, now: i64) -> int {
    tok: Net_Connect_Token
    c_eph: [NET_KEY_SIZE]u8
    if h.secure != nil {
        if len(buf) < NET_UDP_HEADER + 1 + NET_KEY_SIZE + NET_TOKEN_SIZE || buf[NET_UDP_HEADER] != 1 { h.rejects.malformed += 1; return -1 }
        o := NET_UDP_HEADER + 1
        copy(c_eph[:], buf[o:][:NET_KEY_SIZE])
        ok: bool
        tok, ok = net_token_verify(h.secure, buf[o + NET_KEY_SIZE:][:NET_TOKEN_SIZE])
        if !ok { h.rejects.bad_token += 1; return -1 }
        for &c in h.conns { // one connection per client id
            if c.state != .Free && c.client_id == tok.client_id { h.rejects.bad_token += 1; return -1 }
        }
    }
    for &c, i in h.conns {
        if c.state != .Free { continue }
        c.state = .Connected
        c.remote = from
        c.relay_id = rid
        c.salt = salt
        c.token = rand.uint32() | 1
        c.rtt_ms = 100
        c.last_recv = now
        if h.secure != nil {
            s_priv, s_pub := net_keypair()
            dh1 := net_dh(s_priv, c_eph)
            dh2 := net_dh(h.secure.static_priv, c_eph)
            c2s, s2c := net_derive_keys(dh1, dh2, c_eph, s_pub)
            c.crypt = {on = true, send_key = s2c, recv_key = c2s, send_dir = 2, send_ctr = 1}
            c.secure = true
            c.client_id = tok.client_id
            // confirmation: a tag over the Accept's clear fields under the server->client key
            aad := make([dynamic]u8, 0, 64, context.temp_allocator)
            put_u32(&aad, NET_UDP_MAGIC)
            append(&aad, u8(Net_Udp_Kind.Accept))
            put_u32(&aad, c.token)
            put_u32(&aad, salt)
            append(&aad, ..s_pub[:])
            copy(c.accept_extra[:NET_KEY_SIZE], s_pub[:])
            net_seal(s2c, 2, 0, aad[:], nil, nil, c.accept_extra[NET_KEY_SIZE:])
        }
        event(h, .Connected, i)
        return i
    }
    return -1 // full
}

// Client: derive the keys from the Accept and check the server's confirmation.
@(private="file")
finish_key_exchange :: proc(h: ^Net_Udp_Host, c: ^Net_Udp_Conn, buf: []u8, token: u32) -> bool {
    o := NET_UDP_HEADER + 4
    if len(buf) < o + NET_KEY_SIZE + NET_TAG_SIZE { h.rejects.malformed += 1; return false }
    s_pub: [NET_KEY_SIZE]u8
    copy(s_pub[:], buf[o:][:NET_KEY_SIZE])
    dh1 := net_dh(c.eph_priv, s_pub)
    dh2 := net_dh(c.eph_priv, c.server_pub)
    c2s, s2c := net_derive_keys(dh1, dh2, c.eph_pub, s_pub)
    aad := make([dynamic]u8, 0, 64, context.temp_allocator)
    put_u32(&aad, NET_UDP_MAGIC)
    append(&aad, u8(Net_Udp_Kind.Accept))
    put_u32(&aad, token)
    put_u32(&aad, c.salt)
    append(&aad, ..s_pub[:])
    if !net_open(s2c, 2, 0, aad[:], nil, buf[o + NET_KEY_SIZE:][:NET_TAG_SIZE], nil) { h.rejects.bad_tag += 1; return false }
    c.crypt = {on = true, send_key = c2s, recv_key = s2c, send_dir = 1, send_ctr = 1}
    c.eph_priv = {}
    return true
}

// ---------------------------------------------------------------------------
// Relay (the lobby host forwards between registered peers)
// ---------------------------------------------------------------------------

// Lets peer `id` at `ep` send and receive through this relay host.
net_udp_relay_register :: proc(h: ^Net_Udp_Host, id: u32, ep: net.Endpoint) {
    if old, ok := h.relay_ids[id]; ok {
        if owner, has := h.relay_eps[old]; has && owner == id { delete_key(&h.relay_eps, old) }
    }
    if old_id, ok := h.relay_eps[ep]; ok && old_id != id { delete_key(&h.relay_ids, old_id) }
    h.relay_ids[id] = ep
    h.relay_eps[ep] = id
}

net_udp_relay_unregister :: proc(h: ^Net_Udp_Host, id: u32) {
    if ep, ok := h.relay_ids[id]; ok {
        if owner, has := h.relay_eps[ep]; has && owner == id { delete_key(&h.relay_eps, ep) }
    }
    delete_key(&h.relay_ids, id)
}

@(private="file")
relay_forward :: proc(h: ^Net_Udp_Host, buf: []u8, from: net.Endpoint, target: u32, now: i64) {
    src, known := h.relay_eps[from]
    to, ok := h.relay_ids[target]
    if !known || !ok { h.rejects.unknown_session += 1; return }
    out := make([]u8, len(buf), context.temp_allocator)
    copy(out, buf)
    out[5], out[6], out[7], out[8] = u8(src), u8(src >> 8), u8(src >> 16), u8(src >> 24)
    h.relayed += 1
    h.relayed_bytes += len(buf)
    transmit(h, to, out, now)
}

// ---------------------------------------------------------------------------
// Hole punching
// ---------------------------------------------------------------------------

// Probe a peer's public and local endpoints every NET_UDP_PUNCH_MS until one
// of its probes (same nonce) arrives: event Punched (from = the endpoint that
// worked), or Punch_Failed after NET_UDP_PUNCH_TRIES probes.
net_udp_punch :: proc(h: ^Net_Udp_Host, public, local: net.Endpoint, nonce: u32) {
    append(&h.punches, Net_Udp_Punch{to = {public, local}, nonce = nonce, last = -1 << 40})
}

@(private="file")
punch_packet :: proc(h: ^Net_Udp_Host, to: net.Endpoint, nonce: u32, ack: bool, now: i64) {
    b := make([dynamic]u8, 0, 16, context.temp_allocator)
    put_u32(&b, NET_UDP_MAGIC)
    append(&b, u8(Net_Udp_Kind.Punch))
    put_u32(&b, nonce)
    append(&b, ack ? 1 : 0)
    transmit(h, to, b[:], now)
}

@(private="file")
on_punch :: proc(h: ^Net_Udp_Host, buf: []u8, from: net.Endpoint, now: i64) {
    if len(buf) < 10 { return }
    nonce := get_u32(buf, 5)
    for &p in h.punches {
        if p.nonce != nonce || p.done { continue }
        p.got = true
        p.from = from
        if buf[9] == 0 { punch_packet(h, from, nonce, true, now) } // tell them theirs got through
        p.done = true
        event(h, .Punched, -1, from = from, nonce = nonce)
        return
    }
    // a probe for a punch we finished (or have not started): answer it so the peer finishes too
    if buf[9] == 0 { punch_packet(h, from, nonce, true, now) }
}

@(private="file")
punch_step :: proc(h: ^Net_Udp_Host, now: i64) {
    for i := 0; i < len(h.punches); {
        p := &h.punches[i]
        if p.done { ordered_remove(&h.punches, i); continue }
        if now - p.last >= NET_UDP_PUNCH_MS {
            if p.sends >= NET_UDP_PUNCH_TRIES {
                event(h, .Punch_Failed, -1, from = p.to[0], nonce = p.nonce)
                ordered_remove(&h.punches, i)
                continue
            }
            for ep in p.to { if ep.port != 0 { punch_packet(h, ep, p.nonce, false, now) } }
            p.sends += 1
            p.last = now
        }
        i += 1
    }
}

@(private="file")
nat_admits :: proc(h: ^Net_Udp_Host, from: net.Endpoint) -> bool {
    for ep in h.nat_open { if ep == from { return true } }
    switch h.nat {
    case .Open: return true
    case .Cone: return h.nat_sent[from]
    case .Symmetric: return false
    }
    return true
}

// Tests: hand a packet to the host as if it came from `from` (spoofed or
// replayed traffic).
net_udp_inject :: proc(h: ^Net_Udp_Host, pkt: []u8, from: net.Endpoint, now_ms: i64) {
    receive(h, pkt, from, now_ms)
}

// Pump the socket: send due simulated packets, read everything waiting,
// (re)send connects, data, resends, keepalives and punch probes, time out
// silent connections. Returns this poll's events (payloads valid until the
// next poll).
net_udp_poll :: proc(h: ^Net_Udp_Host, now_ms: i64) -> []Net_Udp_Event {
    clear_scratch(h)
    if !h.open { return nil }
    for {
        p, ok := net_link_pop(&h.sim, f64(now_ms) / 1000)
        if !ok { break }
        net.send_udp(h.sock, p.data, p.to)
        delete(p.data)
    }
    buf: [2048]u8
    for _ in 0 ..< 4096 {
        n, from, err := net.recv_udp(h.sock, buf[:])
        if err != nil || n <= 0 { break }
        if h.nat != .Open && !nat_admits(h, from) { h.nat_dropped += 1; continue }
        receive(h, buf[:n], from, now_ms)
    }
    for &c, i in h.conns {
        switch c.state {
        case .Free:
        case .Connecting:
            if now_ms - c.last_send >= NET_UDP_CONNECT_RETRY_MS {
                send_raw(h, i, .Connect, now_ms)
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
    punch_step(h, now_ms)
    return h.events[:]
}

// Send what was queued since the last poll now (messages queued while
// handling this poll's events), without reading the socket: saves a poll of
// latency on every reply.
net_udp_flush :: proc(h: ^Net_Udp_Host, now_ms: i64) {
    if !h.open { return }
    for &c, i in h.conns {
        if c.state != .Connected { continue }
        due := len(c.unreliable_out) > 0
        for p in c.pending { if p.sends == 0 { due = true; break } }
        if due { send_data(h, i, now_ms) }
    }
    for {
        p, ok := net_link_pop(&h.sim, f64(now_ms) / 1000)
        if !ok { break }
        net.send_udp(h.sock, p.data, p.to)
        delete(p.data)
    }
}

// Leave a connection (the peer sees Disconnected).
net_udp_disconnect :: proc(h: ^Net_Udp_Host, conn: int) {
    if conn < 0 || conn >= len(h.conns) || h.conns[conn].state == .Free { return }
    if h.conns[conn].state == .Connected { send_raw(h, conn, .Disconnect, 0) }
    conn_reset(&h.conns[conn])
}
