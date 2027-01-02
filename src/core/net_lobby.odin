package voidengine

// ============================================================================
// Lobby, matchmaking and relay (genre Phase 7, docs/ONLINE.md), built in
// the engine: a Lobby_Server runs in any engine binary or tool on one
// Net_Udp_Host; games talk to it with a Lobby_Client on their own host.
//
//   lobbies       create / list / join / leave, ready flags, the host starts
//                 the match; when the host leaves the next member (in join
//                 order) becomes host; the last one out closes the lobby.
//   matchmaking   queue for a mode and a team size with a rating; the oldest
//                 waiting player is matched with the nearest ratings inside a
//                 window that widens the longer it waits (LOBBY_WINDOW +
//                 LOBBY_WINDOW_GROW per second); a match becomes a started
//                 lobby.
//   credentials   on start the lobby makes the match's secure identity: the
//                 host member gets the game server's key pair and token
//                 secret, everyone gets the server's public key and a connect
//                 token for it (net_secure.odin), and the host's endpoints.
//   NAT traversal the lobby sees each client's public endpoint (where its
//                 packets come from) and is told its local one; Punch_Request
//                 makes the lobby send both peers each other's endpoints and
//                 a nonce for net_udp_punch. If punching fails the peers go
//                 through the lobby's relay (net_udp_connect_relayed): every
//                 lobby client is registered at the relay under its id, and
//                 Relay_Bind registers another socket of the same address
//                 (a game server or client host) under id * 16 + sub. Client
//                 ids are 1..16, then multiples of 16, so the two never meet.
//   ping          Ping / Pong for round-trip measurements.
//
// All messages ride the reliable channel of the lobby connection, which is
// sealed when the lobby has a secure identity (then the connect token's
// client id is the player's platform id).
// ============================================================================

import "core:net"
import "core:slice"
import "core:unicode/utf8"

LOBBY_MAX_MEMBERS :: 8
LOBBY_MAX_TEXT :: 64 // bytes of a player or lobby name (longer ones are cut) and of a mode (refused)
LOBBY_WINDOW :: 100.0      // rating difference matched at once
LOBBY_WINDOW_GROW :: 100.0 // added per second of waiting

Lobby_Msg :: enum u8 {
    // client -> lobby
    Hello = 1, List, Create, Join, Leave, Ready, Start, Queue, Cancel, Punch_Request, Relay_Bind, Ping,
    // lobby -> client
    Welcome = 64, Lobbies, State, Matched, Started, Punch, Error, Pong, Closed,
}

Lobby_Error :: enum u8 { None, No_Such_Lobby, Full, Not_Host, Not_Ready, In_Lobby, Bad_Request }

Lobby_Member :: struct {
    id:     u32,
    name:   string,
    ready:  bool,
    rating: int,
}

Lobby_Info :: struct {
    id:       u32,
    name:     string,
    mode:     string,
    max:      int,
    public:   bool,
    host:     u32,
    started:  bool,
    members:  [dynamic]Lobby_Member,
}

// What a member gets when its lobby starts.
Lobby_Start :: struct {
    lobby:      u32,
    match_id:   u64,
    host:       u32, // member that runs the game server
    is_host:    bool,
    server:     Net_Secure_Server, // the host member only: the game server's identity
    server_pub: [NET_KEY_SIZE]u8,
    token:      [NET_TOKEN_SIZE]u8, // to connect to the game server
    host_public, host_local: net.Endpoint,
    seed:       u64, // shared match seed
}

@(private="file")
Lobby_Peer :: struct {
    active:    bool,
    id:        u32,
    conn:      int,
    name:      string,
    rating:    int,
    public_ep: net.Endpoint,
    local_ep:  net.Endpoint,
    lobby:     u32,
    queued:    bool,
    q_mode:    string,
    q_size:    int,
    q_since:   i64,
}

Lobby_Server :: struct {
    host:       Net_Udp_Host,
    identity:   ^Net_Secure_Server,
    peers:      [dynamic]Lobby_Peer,
    lobbies:    [dynamic]Lobby_Info,
    next_id:    u32,
    next_lobby: u32,
    rng:        Rng,
    now:        i64,
    w:          Ser_Writer,
    // stats
    matches:    int,
    migrations: int,
    closed:     int,
}

lobby_server_open :: proc(s: ^Lobby_Server, port := 0, identity: ^Net_Secure_Server = nil, seed: u64 = 1, max_clients := 64) -> bool {
    if !net_udp_open(&s.host, port, true, max_conns = max_clients) { return false }
    s.host.secure = identity
    s.host.relay_on = true
    s.identity = identity
    s.next_id = 1
    s.next_lobby = 1
    s.rng = rng_make(seed)
    return true
}

@(private="file")
lobby_free :: proc(l: ^Lobby_Info) {
    for m in l.members { delete(m.name) }
    delete(l.members)
    delete(l.name)
    delete(l.mode)
}

lobby_server_close :: proc(s: ^Lobby_Server) {
    net_udp_close(&s.host)
    for &p in s.peers { delete(p.name); delete(p.q_mode) }
    delete(s.peers)
    for &l in s.lobbies { lobby_free(&l) }
    delete(s.lobbies)
    ser_writer_destroy(&s.w)
}

@(private="file")
peer_by_conn :: proc(s: ^Lobby_Server, conn: int) -> ^Lobby_Peer {
    for &p in s.peers { if p.active && p.conn == conn { return &p } }
    return nil
}

@(private="file")
peer_by_id :: proc(s: ^Lobby_Server, id: u32) -> ^Lobby_Peer {
    for &p in s.peers { if p.active && p.id == id { return &p } }
    return nil
}

@(private="file")
lobby_index :: proc(s: ^Lobby_Server, id: u32) -> int {
    for l, i in s.lobbies { if l.id == id { return i } }
    return -1
}

@(private="file")
write_ep :: proc(w: ^Ser_Writer, ep: net.Endpoint) {
    a, _ := ep.address.(net.IP4_Address)
    for b in a { ser_write_u8(w, b) }
    ser_write_u16(w, u16(ep.port))
}

@(private="file")
read_ep :: proc(r: ^Ser_Reader) -> net.Endpoint {
    a: net.IP4_Address
    for &b in a { b = ser_read_u8(r) }
    return {a, int(ser_read_u16(r))}
}

@(private="file")
write_lobby :: proc(w: ^Ser_Writer, l: ^Lobby_Info) {
    ser_write_u32(w, l.id)
    ser_write_string(w, l.name)
    ser_write_string(w, l.mode)
    ser_write_u8(w, u8(l.max))
    ser_write_bool(w, l.public)
    ser_write_u32(w, l.host)
    ser_write_bool(w, l.started)
    ser_write_u8(w, u8(len(l.members)))
    for m in l.members {
        ser_write_u32(w, m.id)
        ser_write_string(w, m.name)
        ser_write_bool(w, m.ready)
        ser_write_u16(w, u16(clamp_int(m.rating, 0, 65535)))
    }
}

@(private="file")
clamp_int :: proc "contextless" (v, lo, hi: int) -> int { return min(max(v, lo), hi) }

@(private="file")
read_lobby :: proc(r: ^Ser_Reader, l: ^Lobby_Info) {
    lobby_free(l)
    l^ = {}
    l.id = ser_read_u32(r)
    l.name = clone_str(ser_read_string(r))
    l.mode = clone_str(ser_read_string(r))
    l.max = int(ser_read_u8(r))
    l.public = ser_read_bool(r)
    l.host = ser_read_u32(r)
    l.started = ser_read_bool(r)
    n := int(ser_read_u8(r))
    for _ in 0 ..< min(n, LOBBY_MAX_MEMBERS) {
        m: Lobby_Member
        m.id = ser_read_u32(r)
        m.name = clone_str(ser_read_string(r))
        m.ready = ser_read_bool(r)
        m.rating = int(ser_read_u16(r))
        append(&l.members, m)
    }
}

@(private="file")
clone_str :: proc(s: string) -> string {
    b := make([]u8, len(s))
    copy(b, s)
    return string(b)
}

// A name as the server keeps it: at most LOBBY_MAX_TEXT bytes, whole letters.
// With every text bounded, a full lobby's state fits in one message.
@(private="file")
lobby_text :: proc(s: string) -> string {
    if len(s) <= LOBBY_MAX_TEXT { return s }
    n := LOBBY_MAX_TEXT
    for n > LOBBY_MAX_TEXT - utf8.UTF_MAX && !utf8.rune_start(s[n]) { n -= 1 }
    return s[:n]
}

@(private="file")
send :: proc(s: ^Lobby_Server, p: ^Lobby_Peer) {
    net_udp_send(&s.host, p.conn, .Reliable, s.w.buf[:])
    clear(&s.w.buf)
}

@(private="file")
send_error :: proc(s: ^Lobby_Server, p: ^Lobby_Peer, e: Lobby_Error) {
    clear(&s.w.buf)
    ser_write_u8(&s.w, u8(Lobby_Msg.Error))
    ser_write_u8(&s.w, u8(e))
    send(s, p)
}

@(private="file")
broadcast_state :: proc(s: ^Lobby_Server, li: int) {
    l := &s.lobbies[li]
    for m in l.members {
        p := peer_by_id(s, m.id)
        if p == nil { continue }
        clear(&s.w.buf)
        ser_write_u8(&s.w, u8(Lobby_Msg.State))
        write_lobby(&s.w, l)
        send(s, p)
    }
}

// Removes a member; migrates the host or closes the lobby.
@(private="file")
leave_lobby :: proc(s: ^Lobby_Server, p: ^Lobby_Peer) {
    li := lobby_index(s, p.lobby)
    p.lobby = 0
    if li < 0 { return }
    l := &s.lobbies[li]
    for m, i in l.members {
        if m.id == p.id { delete(m.name); ordered_remove(&l.members, i); break }
    }
    clear(&s.w.buf)
    ser_write_u8(&s.w, u8(Lobby_Msg.Closed))
    ser_write_u32(&s.w, l.id)
    if p.active { send(s, p) }
    if len(l.members) == 0 {
        lobby_free(l)
        ordered_remove(&s.lobbies, li)
        s.closed += 1
        return
    }
    if l.host == p.id {
        l.host = l.members[0].id // the earliest remaining member
        s.migrations += 1
    }
    broadcast_state(s, li)
}

@(private="file")
new_lobby :: proc(s: ^Lobby_Server, name, mode: string, max: int, public: bool, host: u32) -> int {
    append(&s.lobbies, Lobby_Info{id = s.next_lobby, name = clone_str(name), mode = clone_str(mode), max = clamp_int(max, 1, LOBBY_MAX_MEMBERS), public = public, host = host})
    s.next_lobby += 1
    return len(s.lobbies) - 1
}

@(private="file")
add_member :: proc(s: ^Lobby_Server, li: int, p: ^Lobby_Peer) {
    append(&s.lobbies[li].members, Lobby_Member{id = p.id, name = clone_str(p.name), rating = p.rating})
    p.lobby = s.lobbies[li].id
    p.queued = false // in a lobby: not waiting for a match any more
}

// Start: make the match identity, tell every member.
@(private="file")
start_lobby :: proc(s: ^Lobby_Server, li: int) {
    l := &s.lobbies[li]
    l.started = true
    match_id := rng_next(&s.rng) | 1
    seed := rng_next(&s.rng)
    ident := net_secure_server_from_seed(rng_next(&s.rng), match_id)
    hp := peer_by_id(s, l.host)
    s.matches += 1
    for m in l.members {
        p := peer_by_id(s, m.id)
        if p == nil { continue }
        tok := net_token_issue(ident.token_secret[:], {match_id = match_id, client_id = u64(m.id)})
        clear(&s.w.buf)
        ser_write_u8(&s.w, u8(Lobby_Msg.Started))
        ser_write_u32(&s.w, l.id)
        ser_write_u64(&s.w, match_id)
        ser_write_u64(&s.w, seed)
        ser_write_u32(&s.w, l.host)
        ser_write_bool(&s.w, m.id == l.host)
        if m.id == l.host {
            append(&s.w.buf, ..ident.static_priv[:])
            append(&s.w.buf, ..ident.token_secret[:])
        }
        append(&s.w.buf, ..ident.static_pub[:])
        append(&s.w.buf, ..tok[:])
        write_ep(&s.w, hp != nil ? hp.public_ep : {})
        write_ep(&s.w, hp != nil ? hp.local_ep : {})
        send(s, p)
    }
    broadcast_state(s, li)
}

@(private="file")
handle :: proc(s: ^Lobby_Server, p: ^Lobby_Peer, data: []u8) {
    if len(data) < 1 { return }
    r := ser_reader(data[1:])
    switch Lobby_Msg(data[0]) {
    case .Hello:
        name := ser_read_string(&r)
        rating := int(ser_read_u16(&r))
        local := read_ep(&r)
        if r.err { send_error(s, p, .Bad_Request); return }
        delete(p.name)
        p.name = clone_str(lobby_text(name))
        p.rating = rating
        p.local_ep = local
        clear(&s.w.buf)
        ser_write_u8(&s.w, u8(Lobby_Msg.Welcome))
        ser_write_u32(&s.w, p.id)
        write_ep(&s.w, p.public_ep)
        send(s, p)
    case .List:
        clear(&s.w.buf)
        ser_write_u8(&s.w, u8(Lobby_Msg.Lobbies))
        ser_write_u8(&s.w, 0) // how many, below
        n := 0
        room := net_udp_max_message(&s.host, p.conn)
        for &l in s.lobbies { // the oldest open ones, as many as one message holds
            if !l.public || l.started { continue }
            if n >= 32 { break }
            before := len(s.w.buf)
            write_lobby(&s.w, &l)
            if len(s.w.buf) > room { resize(&s.w.buf, before); break }
            n += 1
        }
        s.w.buf[1] = u8(n)
        send(s, p)
    case .Create:
        name := ser_read_string(&r)
        mode := ser_read_string(&r)
        mx := int(ser_read_u8(&r))
        public := ser_read_bool(&r)
        if r.err || len(mode) > LOBBY_MAX_TEXT { send_error(s, p, .Bad_Request); return }
        if p.lobby != 0 { send_error(s, p, .In_Lobby); return }
        li := new_lobby(s, lobby_text(name), mode, mx, public, p.id)
        add_member(s, li, p)
        broadcast_state(s, li)
    case .Join:
        id := ser_read_u32(&r)
        li := lobby_index(s, id)
        if li < 0 || s.lobbies[li].started { send_error(s, p, .No_Such_Lobby); return }
        if p.lobby != 0 { send_error(s, p, .In_Lobby); return }
        if len(s.lobbies[li].members) >= s.lobbies[li].max { send_error(s, p, .Full); return }
        add_member(s, li, p)
        broadcast_state(s, li)
    case .Leave:
        leave_lobby(s, p)
    case .Ready:
        ready := ser_read_bool(&r)
        li := lobby_index(s, p.lobby)
        if li < 0 { send_error(s, p, .No_Such_Lobby); return }
        for &m in s.lobbies[li].members { if m.id == p.id { m.ready = ready } }
        broadcast_state(s, li)
    case .Start:
        li := lobby_index(s, p.lobby)
        if li < 0 { send_error(s, p, .No_Such_Lobby); return }
        if s.lobbies[li].host != p.id { send_error(s, p, .Not_Host); return }
        for m in s.lobbies[li].members { if !m.ready && m.id != p.id { send_error(s, p, .Not_Ready); return } }
        start_lobby(s, li)
    case .Queue:
        mode := ser_read_string(&r)
        size := int(ser_read_u8(&r))
        if r.err || len(mode) > LOBBY_MAX_TEXT || size < 1 || size > LOBBY_MAX_MEMBERS { send_error(s, p, .Bad_Request); return }
        if p.lobby != 0 { send_error(s, p, .In_Lobby); return }
        delete(p.q_mode)
        p.q_mode = clone_str(mode)
        p.q_size = size
        p.queued = true
        p.q_since = s.now
    case .Cancel:
        p.queued = false
    case .Punch_Request:
        other := peer_by_id(s, ser_read_u32(&r))
        if other == nil { send_error(s, p, .Bad_Request); return }
        nonce := u32(rng_next(&s.rng)) | 1
        for pair in ([2][2]^Lobby_Peer{{p, other}, {other, p}}) {
            clear(&s.w.buf)
            ser_write_u8(&s.w, u8(Lobby_Msg.Punch))
            ser_write_u32(&s.w, pair[1].id)
            write_ep(&s.w, pair[1].public_ep)
            write_ep(&s.w, pair[1].local_ep)
            ser_write_u32(&s.w, nonce)
            send(s, pair[0])
        }
    case .Relay_Bind:
        port := int(ser_read_u16(&r))
        sub := u32(ser_read_u8(&r))
        if r.err || sub == 0 || sub > 15 { send_error(s, p, .Bad_Request); return }
        net_udp_relay_register(&s.host, p.id * 16 + sub, {p.public_ep.address, port})
    case .Ping:
        stamp := ser_read_u64(&r)
        clear(&s.w.buf)
        ser_write_u8(&s.w, u8(Lobby_Msg.Pong))
        ser_write_u64(&s.w, stamp)
        send(s, p)
    case .Welcome, .Lobbies, .State, .Matched, .Started, .Punch, .Error, .Pong, .Closed:
    }
}

// Matchmaking pass: the longest-waiting player first.
@(private="file")
matchmake :: proc(s: ^Lobby_Server) {
    order := make([dynamic]int, context.temp_allocator)
    for p, i in s.peers { if p.active && p.queued { append(&order, i) } }
    slice.sort_by(order[:], proc(a, b: int) -> bool { return a < b })
    // stable: by waiting time, then id
    peers := s.peers[:]
    for i := 1; i < len(order); i += 1 {
        for j := i; j > 0 && peers[order[j]].q_since < peers[order[j - 1]].q_since; j -= 1 { order[j], order[j - 1] = order[j - 1], order[j] }
    }
    for oi in order {
        a := &s.peers[oi]
        if !a.queued { continue }
        window := LOBBY_WINDOW + LOBBY_WINDOW_GROW * f64(s.now - a.q_since) / 1000
        cand := make([dynamic]int, context.temp_allocator)
        for &b, bi in s.peers {
            if bi == oi || !b.active || !b.queued || b.q_mode != a.q_mode || b.q_size != a.q_size { continue }
            if f64(abs(b.rating - a.rating)) <= window { append(&cand, bi) }
        }
        if len(cand) < a.q_size - 1 { continue }
        rating := a.rating
        sp := s.peers[:]
        slice.sort_by(cand[:], proc(x, y: int) -> bool { return x < y })
        // nearest ratings first (ties: earlier id)
        for i := 1; i < len(cand); i += 1 {
            for j := i; j > 0 && abs(sp[cand[j]].rating - rating) < abs(sp[cand[j - 1]].rating - rating); j -= 1 { cand[j], cand[j - 1] = cand[j - 1], cand[j] }
        }
        li := new_lobby(s, "match", a.q_mode, a.q_size, false, a.id)
        group := make([dynamic]int, context.temp_allocator)
        append(&group, oi)
        for k in 0 ..< a.q_size - 1 { append(&group, cand[k]) }
        for gi in group {
            g := &s.peers[gi]
            add_member(s, li, g)
        }
        for &m in s.lobbies[li].members { m.ready = true }
        for gi in group {
            clear(&s.w.buf)
            ser_write_u8(&s.w, u8(Lobby_Msg.Matched))
            ser_write_u32(&s.w, s.lobbies[li].id)
            ser_write_u32(&s.w, u32(f64(s.now - s.peers[gi].q_since)))
            send(s, &s.peers[gi])
        }
        start_lobby(s, li)
    }
}

lobby_server_update :: proc(s: ^Lobby_Server, now_ms: i64) {
    s.now = now_ms
    for ev in net_udp_poll(&s.host, now_ms) {
        switch ev.kind {
        case .Connected:
            c := &s.host.conns[ev.conn]
            append(&s.peers, Lobby_Peer{active = true, id = s.next_id, conn = ev.conn, public_ep = c.remote, rating = 1000})
            net_udp_relay_register(&s.host, s.next_id, c.remote)
            s.next_id += s.next_id < 16 ? 1 : 16 // never another client's id * 16 + sub
        case .Disconnected:
            for &p, i in s.peers {
                if !p.active || p.conn != ev.conn { continue }
                p.active = false
                p.queued = false
                leave_lobby(s, &p)
                net_udp_relay_unregister(&s.host, p.id)
                for sub in u32(1) ..< 16 { net_udp_relay_unregister(&s.host, p.id * 16 + sub) }
                delete(p.name)
                delete(p.q_mode)
                ordered_remove(&s.peers, i) // the order is the waiting order's tie break
                break
            }
        case .Message:
            if p := peer_by_conn(s, ev.conn); p != nil { handle(s, p, ev.data) }
        case .Punched, .Punch_Failed:
        }
    }
    matchmake(s)
    net_udp_flush(&s.host, now_ms) // replies go out now, not on the next poll
}

lobby_server_endpoint :: proc(s: ^Lobby_Server) -> net.Endpoint { return net_udp_endpoint(&s.host) }

// ---------------------------------------------------------------------------
// Client (on a host the game owns; it can share it with game traffic)
// ---------------------------------------------------------------------------

Lobby_Event_Kind :: enum u8 { Welcome, Lobbies, State, Matched, Started, Punch, Error, Pong, Closed, Lost }

Lobby_Event :: struct {
    kind:   Lobby_Event_Kind,
    err:    Lobby_Error,
    peer:   u32, // Punch: the other client
    public, local: net.Endpoint, // Punch: its endpoints
    nonce:  u32,
    rtt_ms: i64, // Pong
    waited_ms: i64, // Matched
}

Lobby_Client :: struct {
    host:      ^Net_Udp_Host,
    conn:      int,
    id:        u32, // 0 until welcomed
    public_ep: net.Endpoint, // as the lobby sees us
    name:      string,
    rating:    int,
    lobby:     Lobby_Info, // the lobby we are in (id 0: none)
    list:      [dynamic]Lobby_Info,
    start:     Lobby_Start,
    started:   bool,
    queued:    bool,
    queued_at: i64,
    events:    [dynamic]Lobby_Event,
    w:         Ser_Writer,
    now:       i64,
    rtt_sum:   f64,
    rtt_n:     int,
}

// Connect to the lobby at `to` (secure when `token` is given; then pin `lobby_pub`).
lobby_client_open :: proc(c: ^Lobby_Client, host: ^Net_Udp_Host, to: net.Endpoint, name: string, rating := 1000, lobby_pub: [NET_KEY_SIZE]u8 = {}, token: ^[NET_TOKEN_SIZE]u8 = nil) -> bool {
    c.host = host
    c.name = clone_str(name)
    c.rating = rating
    c.conn = token != nil ? net_udp_connect_secure(host, to, lobby_pub, token^) : net_udp_connect(host, to)
    return c.conn >= 0
}

lobby_client_close :: proc(c: ^Lobby_Client) {
    if c.host != nil && net_udp_connected(c.host, c.conn) { net_udp_disconnect(c.host, c.conn) }
    delete(c.name)
    lobby_free(&c.lobby)
    for &l in c.list { lobby_free(&l) }
    delete(c.list)
    delete(c.events)
    ser_writer_destroy(&c.w)
    c^ = {}
}

@(private="file")
csend :: proc(c: ^Lobby_Client) -> bool {
    ok := net_udp_send(c.host, c.conn, .Reliable, c.w.buf[:])
    clear(&c.w.buf)
    return ok
}

@(private="file")
cbegin :: proc(c: ^Lobby_Client, m: Lobby_Msg) {
    clear(&c.w.buf)
    ser_write_u8(&c.w, u8(m))
}

lobby_client_list :: proc(c: ^Lobby_Client) -> bool { cbegin(c, .List); return csend(c) }
lobby_client_create :: proc(c: ^Lobby_Client, name, mode: string, max: int, public := true) -> bool {
    cbegin(c, .Create)
    ser_write_string(&c.w, name)
    ser_write_string(&c.w, mode)
    ser_write_u8(&c.w, u8(max))
    ser_write_bool(&c.w, public)
    c.queued = false // the server takes us out of the queue
    return csend(c)
}
lobby_client_join :: proc(c: ^Lobby_Client, lobby: u32) -> bool { cbegin(c, .Join); c.queued = false; ser_write_u32(&c.w, lobby); return csend(c) }
lobby_client_leave :: proc(c: ^Lobby_Client) -> bool { cbegin(c, .Leave); return csend(c) }
lobby_client_ready :: proc(c: ^Lobby_Client, ready: bool) -> bool { cbegin(c, .Ready); ser_write_bool(&c.w, ready); return csend(c) }
lobby_client_start :: proc(c: ^Lobby_Client) -> bool { cbegin(c, .Start); return csend(c) }
lobby_client_queue :: proc(c: ^Lobby_Client, mode: string, size: int) -> bool {
    cbegin(c, .Queue)
    ser_write_string(&c.w, mode)
    ser_write_u8(&c.w, u8(size))
    c.queued = true
    c.queued_at = c.now
    return csend(c)
}
lobby_client_cancel :: proc(c: ^Lobby_Client) -> bool { cbegin(c, .Cancel); c.queued = false; return csend(c) }
lobby_client_punch :: proc(c: ^Lobby_Client, peer: u32) -> bool { cbegin(c, .Punch_Request); ser_write_u32(&c.w, peer); return csend(c) }
lobby_client_ping :: proc(c: ^Lobby_Client) -> bool { cbegin(c, .Ping); ser_write_u64(&c.w, u64(c.now)); return csend(c) }

// Register another socket of ours (port) at the relay as id * 16 + sub.
lobby_client_relay_bind :: proc(c: ^Lobby_Client, port: int, sub: u32) -> bool {
    cbegin(c, .Relay_Bind)
    ser_write_u16(&c.w, u16(port))
    ser_write_u8(&c.w, u8(sub))
    return csend(c)
}

lobby_relay_id :: proc "contextless" (client: u32, sub: u32 = 0) -> u32 { return sub == 0 ? client : client * 16 + sub }

// Handle one event of the shared host; true if it was the lobby's.
lobby_client_handle :: proc(c: ^Lobby_Client, ev: Net_Udp_Event) -> bool {
    if ev.conn != c.conn { return false }
    switch ev.kind {
    case .Connected:
        cbegin(c, .Hello)
        ser_write_string(&c.w, c.name)
        ser_write_u16(&c.w, u16(clamp_int(c.rating, 0, 65535)))
        write_ep(&c.w, net_udp_endpoint(c.host))
        csend(c)
    case .Disconnected:
        append(&c.events, Lobby_Event{kind = .Lost})
    case .Message:
        if len(ev.data) < 1 { return true }
        r := ser_reader(ev.data[1:])
        switch Lobby_Msg(ev.data[0]) {
        case .Welcome:
            c.id = ser_read_u32(&r)
            c.public_ep = read_ep(&r)
            append(&c.events, Lobby_Event{kind = .Welcome})
        case .Lobbies:
            for &l in c.list { lobby_free(&l) }
            clear(&c.list)
            n := int(ser_read_u8(&r))
            for _ in 0 ..< n {
                l: Lobby_Info
                read_lobby(&r, &l)
                append(&c.list, l)
            }
            append(&c.events, Lobby_Event{kind = .Lobbies})
        case .State:
            read_lobby(&r, &c.lobby)
            append(&c.events, Lobby_Event{kind = .State})
        case .Closed:
            id := ser_read_u32(&r)
            if c.lobby.id == id { lobby_free(&c.lobby); c.lobby = {} }
            append(&c.events, Lobby_Event{kind = .Closed})
        case .Matched:
            _ = ser_read_u32(&r)
            waited := i64(ser_read_u32(&r))
            c.queued = false
            append(&c.events, Lobby_Event{kind = .Matched, waited_ms = waited})
        case .Started:
            st: Lobby_Start
            st.lobby = ser_read_u32(&r)
            st.match_id = ser_read_u64(&r)
            st.seed = ser_read_u64(&r)
            st.host = ser_read_u32(&r)
            st.is_host = ser_read_bool(&r)
            take :: proc(r: ^Ser_Reader, dst: []u8) { for &b in dst { b = ser_read_u8(r) } }
            if st.is_host {
                take(&r, st.server.static_priv[:])
                take(&r, st.server.token_secret[:])
                st.server.match_id = st.match_id
            }
            take(&r, st.server_pub[:])
            take(&r, st.token[:])
            st.server.static_pub = st.server_pub
            st.host_public = read_ep(&r)
            st.host_local = read_ep(&r)
            if r.err { return true }
            c.start = st
            c.started = true
            append(&c.events, Lobby_Event{kind = .Started})
        case .Punch:
            e := Lobby_Event{kind = .Punch}
            e.peer = ser_read_u32(&r)
            e.public = read_ep(&r)
            e.local = read_ep(&r)
            e.nonce = ser_read_u32(&r)
            append(&c.events, e)
        case .Error:
            append(&c.events, Lobby_Event{kind = .Error, err = Lobby_Error(ser_read_u8(&r))})
        case .Pong:
            rtt := c.now - i64(ser_read_u64(&r))
            c.rtt_sum += f64(rtt)
            c.rtt_n += 1
            append(&c.events, Lobby_Event{kind = .Pong, rtt_ms = rtt})
        case .Hello, .List, .Create, .Join, .Leave, .Ready, .Start, .Queue, .Cancel, .Punch_Request, .Relay_Bind, .Ping:
        }
    case .Punched, .Punch_Failed:
        return false
    }
    return true
}

// Poll a host used only by the lobby client; returns the lobby events.
lobby_client_update :: proc(c: ^Lobby_Client, now_ms: i64) -> []Lobby_Event {
    clear(&c.events)
    c.now = now_ms
    for ev in net_udp_poll(c.host, now_ms) { lobby_client_handle(c, ev) }
    return c.events[:]
}

// With a shared host: call before handling this poll's events yourself.
lobby_client_begin :: proc(c: ^Lobby_Client, now_ms: i64) { clear(&c.events); c.now = now_ms }

lobby_client_is_host :: proc(c: ^Lobby_Client) -> bool { return c.lobby.id != 0 && c.lobby.host == c.id }
