package voidengine_test

// The lobby, matchmaking and relay server (net_lobby.odin) and the platform
// backends (platform_online.odin), all on loopback UDP: a lobby created,
// listed, joined, readied, its host migrating when the host leaves, started
// with match credentials that open a sealed game connection, closed when the
// last member leaves; matchmaking by rating with a window that widens while
// waiting; hole punching through a simulated cone NAT and, behind a
// symmetric one, the fallback to the lobby's relay, sealed end to end; ping
// round trips; the local backend (lobby, achievements and scores saved) and
// the Steam / EOS stubs.

import "core:bytes"
import "core:net"
import "core:testing"
import engine "../src/core"

@(private="file")
Who :: struct {
    host: engine.Net_Udp_Host,
    lc:   engine.Lobby_Client,
    got:  [dynamic]engine.Lobby_Event,
    msgs: [dynamic]string,
    punched, punch_failed: bool,
    game_conn: int,
}

@(private="file")
World :: struct {
    srv:  engine.Lobby_Server,
    now:  i64,
    who:  [4]Who,
    n:    int,
}

@(private="file")
world_open :: proc(t: ^testing.T, w: ^World, n: int, ratings: []int = nil) {
    if !engine.lobby_server_open(&w.srv, 0, nil, 7) { testing.fail_now(t, "lobby socket") }
    w.n = n
    names := [4]string{"Ada", "Bo", "Cy", "Di"}
    for i in 0 ..< n {
        x := &w.who[i]
        if !engine.net_udp_open(&x.host, 0, true) { testing.fail_now(t, "client socket") }
        x.game_conn = -1
        x.got = make([dynamic]engine.Lobby_Event, context.temp_allocator)
        x.msgs = make([dynamic]string, context.temp_allocator)
        r := ratings != nil ? ratings[i] : 1000
        engine.lobby_client_open(&x.lc, &x.host, engine.lobby_server_endpoint(&w.srv), names[i], r)
    }
}

@(private="file")
world_close :: proc(w: ^World) {
    for i in 0 ..< w.n {
        engine.lobby_client_close(&w.who[i].lc)
        engine.net_udp_close(&w.who[i].host)
    }
    engine.lobby_server_close(&w.srv)
}

@(private="file")
pump :: proc(w: ^World, steps: int, dt: i64 = 10) {
    for _ in 0 ..< steps {
        w.now += dt
        engine.lobby_server_update(&w.srv, w.now)
        for i in 0 ..< w.n {
            x := &w.who[i]
            engine.lobby_client_begin(&x.lc, w.now)
            for ev in engine.net_udp_poll(&x.host, w.now) {
                if engine.lobby_client_handle(&x.lc, ev) { continue }
                #partial switch ev.kind {
                case .Punched: x.punched = true
                case .Punch_Failed: x.punch_failed = true
                case .Connected: x.game_conn = ev.conn
                case .Message: append(&x.msgs, string(bytes.clone(ev.data, context.temp_allocator)))
                }
            }
            append(&x.got, ..x.lc.events[:])
        }
    }
}

@(private="file")
had :: proc(x: ^Who, k: engine.Lobby_Event_Kind) -> bool {
    for e in x.got { if e.kind == k { return true } }
    return false
}

@(test)
test_lobby_flow :: proc(t: ^testing.T) {
    w := new(World)
    defer free(w)
    world_open(t, w, 3)
    defer world_close(w)
    pump(w, 20)
    for i in 0 ..< 3 { testing.expectf(t, w.who[i].lc.id != 0, "client %d welcomed", i) }
    a, b, c := &w.who[0], &w.who[1], &w.who[2]
    engine.lobby_client_create(&a.lc, "Room", "coop", 4)
    pump(w, 5)
    testing.expect(t, engine.lobby_client_is_host(&a.lc), "the creator hosts")
    engine.lobby_client_list(&b.lc)
    pump(w, 5)
    testing.expect_value(t, len(b.lc.list), 1)
    if len(b.lc.list) != 1 { return }
    id := b.lc.list[0].id
    testing.expect(t, b.lc.list[0].name == "Room" && b.lc.list[0].mode == "coop")
    engine.lobby_client_join(&b.lc, id)
    engine.lobby_client_join(&c.lc, id)
    pump(w, 5)
    testing.expect_value(t, len(a.lc.lobby.members), 3)
    engine.lobby_client_start(&b.lc)
    pump(w, 5)
    testing.expect(t, had(b, .Error), "only the host starts")
    engine.lobby_client_ready(&b.lc, true)
    engine.lobby_client_ready(&c.lc, true)
    engine.lobby_client_leave(&a.lc) // the host leaves
    pump(w, 5)
    testing.expect_value(t, b.lc.lobby.host, b.lc.id)
    testing.expect_value(t, w.srv.migrations, 1)
    testing.expect_value(t, len(c.lc.lobby.members), 2)
    engine.lobby_client_start(&b.lc)
    pump(w, 5)
    testing.expect(t, b.lc.started && c.lc.started, "both got the start")
    testing.expect(t, b.lc.start.is_host && !c.lc.start.is_host)
    testing.expect_value(t, c.lc.start.server_pub, b.lc.start.server.static_pub)
    testing.expect_value(t, c.lc.start.seed, b.lc.start.seed)
    tok, ok := engine.net_token_verify(&b.lc.start.server, c.lc.start.token[:])
    testing.expect(t, ok && tok.client_id == u64(c.lc.id), "the token names the member and verifies at the host's server")
    // the credentials open a sealed game connection
    gs: engine.Net_Udp_Host
    engine.net_udp_open(&gs, 0, true)
    defer engine.net_udp_close(&gs)
    srv_ident := b.lc.start.server
    gs.secure = &srv_ident
    gc := engine.net_udp_connect_secure(&c.host, engine.net_udp_endpoint(&gs), c.lc.start.server_pub, c.lc.start.token)
    for _ in 0 ..< 20 { engine.net_udp_poll(&gs, w.now); pump(w, 1) }
    testing.expect(t, engine.net_udp_connected(&c.host, gc), "sealed game connection with the lobby's credentials")
    engine.lobby_client_leave(&b.lc)
    engine.lobby_client_leave(&c.lc)
    pump(w, 5)
    testing.expect_value(t, len(w.srv.lobbies), 0)
    testing.expect_value(t, w.srv.closed, 1)
    // ping
    engine.net_udp_simulate(&w.who[0].host, 20, 0, 0, 1)
    engine.net_udp_simulate(&w.srv.host, 20, 0, 0, 2)
    engine.lobby_client_ping(&a.lc)
    pump(w, 10)
    testing.expect(t, a.lc.rtt_n == 1, "pong came back")
    testing.expectf(t, a.lc.rtt_sum >= 40 && a.lc.rtt_sum <= 60, "round trip %v ms at 20 ms each way (10 ms polls)", a.lc.rtt_sum)
    // A repeated Start is refused and cannot rotate live credentials.
    match_id, server_pub, matches := b.lc.start.match_id, b.lc.start.server_pub, w.srv.matches
    engine.lobby_client_start(&b.lc)
    pump(w, 5)
    testing.expect(t, b.lc.start.match_id == match_id && b.lc.start.server_pub == server_pub && w.srv.matches == matches)
}

@(test)
test_lobby_matchmaking :: proc(t: ^testing.T) {
    w := new(World)
    defer free(w)
    world_open(t, w, 4, []int{1000, 1900, 1050, 2000})
    defer world_close(w)
    pump(w, 10)
    for i in 0 ..< 4 { engine.lobby_client_queue(&w.who[i].lc, "duel", 2) }
    pump(w, 5)
    for i in 0 ..< 4 { testing.expectf(t, w.who[i].lc.started, "player %d matched and started", i) }
    testing.expect_value(t, w.who[0].lc.start.lobby, w.who[2].lc.start.lobby)
    testing.expect_value(t, w.who[1].lc.start.lobby, w.who[3].lc.start.lobby)
    testing.expect(t, w.who[0].lc.start.lobby != w.who[1].lc.start.lobby, "two matches by rating")
    testing.expect_value(t, w.srv.matches, 2)
    // far apart: matched only once the window has widened
    v := new(World)
    defer free(v)
    world_open(t, v, 2, []int{1000, 1400})
    defer world_close(v)
    pump(v, 10)
    engine.lobby_client_queue(&v.who[0].lc, "duel", 2)
    engine.lobby_client_queue(&v.who[1].lc, "duel", 2)
    pump(v, 100) // 1 s: window 200
    testing.expect(t, !v.who[0].lc.started, "400 apart is not matched at once")
    pump(v, 300) // 4 s: window 500
    testing.expect(t, v.who[0].lc.started && v.who[1].lc.started, "matched after waiting")
    waited := i64(-1)
    for e in v.who[0].got { if e.kind == .Matched { waited = e.waited_ms } }
    testing.expectf(t, waited >= 2900 && waited <= 3200, "matched when the window reached 400 (%d ms)", waited)
}

@(test)
test_nat_punch_and_relay :: proc(t: ^testing.T) {
    {
        // cone NATs: punching opens a direct path
        w := new(World)
        defer free(w)
        world_open(t, w, 2)
        defer world_close(w)
        for i in 0 ..< 2 { w.who[i].host.nat = .Cone }
        pump(w, 20)
        a, b := &w.who[0], &w.who[1]
        // unsolicited: B's NAT drops A's connect
        direct := engine.net_udp_connect(&a.host, engine.net_udp_endpoint(&b.host))
        pump(w, 10)
        testing.expect(t, !engine.net_udp_connected(&a.host, direct), "no direct path before punching")
        testing.expect(t, b.host.nat_dropped > 0)
        engine.net_udp_disconnect(&a.host, direct)
        engine.lobby_client_punch(&a.lc, b.lc.id)
        pump(w, 5)
        for x in ([]^Who{a, b}) {
            for e in x.got {
                if e.kind == .Punch { engine.net_udp_punch(&x.host, e.public, e.local, e.nonce) }
            }
        }
        pump(w, 20)
        testing.expect(t, a.punched && b.punched, "both ends punched through")
        c := engine.net_udp_connect(&a.host, engine.net_udp_endpoint(&b.host))
        pump(w, 10)
        testing.expect(t, engine.net_udp_connected(&a.host, c), "direct connection after the punch")
    }
    {
        // symmetric NATs: punching fails, the relay carries a sealed connection
        w := new(World)
        defer free(w)
        world_open(t, w, 2)
        defer world_close(w)
        lobby_ep := engine.lobby_server_endpoint(&w.srv)
        for i in 0 ..< 2 { w.who[i].host.nat = .Symmetric; append(&w.who[i].host.nat_open, lobby_ep) }
        pump(w, 20)
        a, b := &w.who[0], &w.who[1]
        testing.expect(t, a.lc.id != 0 && b.lc.id != 0, "the lobby gets through")
        engine.lobby_client_punch(&a.lc, b.lc.id)
        pump(w, 5)
        for x in ([]^Who{a, b}) {
            for e in x.got { if e.kind == .Punch { engine.net_udp_punch(&x.host, e.public, e.local, e.nonce) } }
        }
        pump(w, 120)
        testing.expect(t, a.punch_failed && !a.punched, "punching fails behind a symmetric NAT")
        ident := engine.net_secure_server_from_seed(4, 9)
        b.host.secure = &ident
        tok := engine.net_token_issue(ident.token_secret[:], {match_id = 9, client_id = u64(a.lc.id)})
        tap := make([dynamic][]u8)
        defer { for x in tap { delete(x) }; delete(tap) }
        w.srv.host.tap = &tap
        defer w.srv.host.tap = nil // before the tap goes (the hosts close later)
        rc := engine.net_udp_connect_relayed_secure(&a.host, lobby_ep, engine.lobby_relay_id(b.lc.id), ident.static_pub, tok)
        pump(w, 20)
        testing.expect(t, engine.net_udp_connected(&a.host, rc), "connected through the relay")
        engine.net_udp_send(&a.host, rc, .Reliable, transmute([]u8)string("meet at the north gate"))
        pump(w, 10)
        found := false
        for m in b.msgs { if m == "meet at the north gate" { found = true } }
        testing.expect(t, found, "the message came through the relay")
        testing.expect(t, w.srv.host.relayed > 4, "the lobby forwarded the packets")
        for x in tap { testing.expect(t, bytes.index(x, transmute([]u8)string("north gate")) < 0, "the relay never sees the payload") }
        b.host.secure = nil
    }
}

@(test)
test_lobby_default_credentials_are_fresh :: proc(t: ^testing.T) {
    a, b := new(World), new(World)
    defer { free(a); free(b) }
    world_open(t, a, 2)
    defer world_close(a)
    world_open(t, b, 2)
    defer world_close(b)
    for w in ([]^World{a, b}) {
        pump(w, 10)
        for i in 0 ..< 2 { engine.lobby_client_queue(&w.who[i].lc, "duel", 2) }
        pump(w, 5)
        testing.expect(t, w.who[0].lc.started)
    }
    testing.expect(t, a.who[0].lc.start.server.static_priv != b.who[0].lc.start.server.static_priv)
    testing.expect(t, a.who[0].lc.start.server.token_secret != b.who[0].lc.start.server.token_secret)
    testing.expect(t, a.who[0].lc.start.seed == b.who[0].lc.start.seed) // the shared match seed remains deterministic
}

@(test)
test_lobby_peer_slots_are_reused :: proc(t: ^testing.T) {
    w := new(World)
    defer free(w)
    world_open(t, w, 1)
    defer world_close(w)
    pump(w, 10)
    for cycle in 0 ..< 3 {
        x := &w.who[0]
        engine.lobby_client_close(&x.lc)
        engine.net_udp_close(&x.host)
        for _ in 0 ..< 5 { w.now += 10; engine.lobby_server_update(&w.srv, w.now) }
        x^ = {}
        x.game_conn = -1
        x.got = make([dynamic]engine.Lobby_Event, context.temp_allocator)
        x.msgs = make([dynamic]string, context.temp_allocator)
        testing.expect(t, engine.net_udp_open(&x.host, 0, true))
        engine.lobby_client_open(&x.lc, &x.host, engine.lobby_server_endpoint(&w.srv), "Ada", 1000)
        pump(w, 10)
        testing.expectf(t, len(w.srv.peers) == 1, "cycle %d retained %d peer records", cycle, len(w.srv.peers))
    }
}

@(test)
test_online_backends :: proc(t: ^testing.T) {
    srv: engine.Lobby_Server
    engine.lobby_server_open(&srv, 0)
    defer engine.lobby_server_close(&srv)
    dir := test_tmpdir(t, "online_backend")
    save := test_tmpfile(dir, "online.txt")
    hosts: [2]engine.Net_Udp_Host
    bs: [2]engine.Online_Backend
    for i in 0 ..< 2 {
        engine.net_udp_open(&hosts[i], 0, false)
        bs[i] = engine.online_backend_local(&hosts[i], engine.lobby_server_endpoint(&srv), i == 0 ? "Ada" : "Bo", 1000 + i * 20, i == 0 ? save : "")
        testing.expect_value(t, engine.online_init(&bs[i]), engine.Online_Result.Pending)
    }
    now: i64
    started: [2]bool
    for _ in 0 ..< 40 {
        now += 10
        engine.lobby_server_update(&srv, now)
        for i in 0 ..< 2 {
            for e in engine.online_update(&bs[i], now) {
                if e.kind == .Signed_In { engine.online_find_match(&bs[i], "duel", 2) }
                if e.kind == .Match_Started { started[i] = true }
            }
        }
    }
    testing.expect(t, started[0] && started[1], "the local backend matched both")
    m0, ok0 := engine.online_match(&bs[0])
    m1, _ := engine.online_match(&bs[1])
    testing.expect(t, ok0 && m0.match_id == m1.match_id)
    testing.expect(t, engine.online_user(&bs[0]).name == "Ada")
    testing.expect_value(t, engine.online_unlock_achievement(&bs[0], "first_win"), engine.Online_Result.Ok)
    engine.online_submit_score(&bs[0], "kills", 12)
    engine.online_submit_score(&bs[0], "kills", 7) // not better
    for i in 0 ..< 2 { engine.online_shutdown(&bs[i]); engine.net_udp_close(&hosts[i]) }
    // saved and loaded again
    h: engine.Net_Udp_Host
    engine.net_udp_open(&h, 0, false)
    defer engine.net_udp_close(&h)
    again := engine.online_backend_local(&h, engine.lobby_server_endpoint(&srv), "Ada", 1000, save)
    engine.online_init(&again)
    defer engine.online_shutdown(&again)
    testing.expect(t, engine.online_local_achieved(&again, "first_win"), "achievement kept")
    best, has := engine.online_local_best(&again, "kills")
    testing.expect(t, has && best == 12, "best score kept")
    for stub in ([]engine.Online_Backend{engine.online_backend_steam(), engine.online_backend_eos()}) {
        s := stub
        testing.expect_value(t, engine.online_init(&s), engine.Online_Result.Unavailable)
        testing.expect_value(t, engine.online_find_match(&s, "duel", 2), engine.Online_Result.Unavailable)
        testing.expect_value(t, engine.online_unlock_achievement(&s, "x"), engine.Online_Result.Unavailable)
        testing.expect(t, len(engine.online_update(&s, 0)) == 0)
    }
}
