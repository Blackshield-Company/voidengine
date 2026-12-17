package voidengine_test

// Packet security on the UDP transport (net_secure.odin, net_udp.odin):
// connect tokens, the key exchange, sealed packets that never show their
// payload on the wire, and refusal of forged, tampered, replayed and
// unknown-session packets, of a wrong server key and of bad tokens.

import "core:bytes"
import "core:net"
import "core:testing"
import engine "../src/core"

@(test)
test_net_token :: proc(t: ^testing.T) {
    s := engine.net_secure_server_from_seed(7, 42)
    s.fixed_now_ms = 1_000_000
    good := engine.net_token_issue(s.token_secret[:], {match_id = 42, client_id = 9, expires_ms = 2_000_000})
    tok, ok := engine.net_token_verify(&s, good[:])
    testing.expect(t, ok, "a fresh token for this match verifies")
    testing.expect_value(t, tok.client_id, u64(9))
    bad := good
    bad[3] ~= 1
    _, ok = engine.net_token_verify(&s, bad[:])
    testing.expect(t, !ok, "a changed token fails its MAC")
    other := engine.net_token_issue(s.token_secret[:], {match_id = 43, client_id = 9})
    _, ok = engine.net_token_verify(&s, other[:])
    testing.expect(t, !ok, "a token for another match is refused")
    old := engine.net_token_issue(s.token_secret[:], {match_id = 42, client_id = 9, expires_ms = 999_999})
    _, ok = engine.net_token_verify(&s, old[:])
    testing.expect(t, !ok, "an expired token is refused")
    forged := engine.net_token_issue([]u8{1, 2, 3}, {match_id = 42, client_id = 9})
    _, ok = engine.net_token_verify(&s, forged[:])
    testing.expect(t, !ok, "a token signed with another secret is refused")
}

@(test)
test_net_replay_window :: proc(t: ^testing.T) {
    c: engine.Net_Crypt
    for ctr in ([]u64{1, 2, 5, 3, 70}) {
        testing.expect(t, engine.net_crypt_fresh(&c, ctr))
        engine.net_crypt_mark(&c, ctr)
    }
    for ctr in ([]u64{0, 1, 2, 3, 5, 70}) { testing.expectf(t, !engine.net_crypt_fresh(&c, ctr), "counter %d is not fresh", ctr) }
    testing.expect(t, engine.net_crypt_fresh(&c, 6), "the oldest counter inside the window")
    engine.net_crypt_mark(&c, 6)
    testing.expect(t, !engine.net_crypt_fresh(&c, 6), "its replay is rejected")
    testing.expect(t, !engine.net_crypt_fresh(&c, 5), "just beyond the window")
    testing.expect(t, engine.net_crypt_fresh(&c, 69), "a late packet inside the window")
    testing.expect(t, engine.net_crypt_fresh(&c, 71))
    testing.expect(t, !engine.net_crypt_fresh(&c, 4), "older than the 64-packet window")
}

@(private="file")
Pair :: struct {
    srv, cli:  engine.Net_Udp_Host,
    sec:       engine.Net_Secure_Server,
    now:       i64,
    sconn, c:  int,
    got_s:     [dynamic]string,
    got_c:     [dynamic]string,
    srv_conns: int,
}

@(private="file")
pump :: proc(p: ^Pair, steps: int) {
    for _ in 0 ..< steps {
        p.now += 10
        for ev in engine.net_udp_poll(&p.srv, p.now) {
            if ev.kind == .Connected { p.sconn = ev.conn; p.srv_conns += 1 }
            if ev.kind == .Message { append(&p.got_s, string(bytes.clone(ev.data, context.temp_allocator))) }
        }
        for ev in engine.net_udp_poll(&p.cli, p.now) {
            if ev.kind == .Message { append(&p.got_c, string(bytes.clone(ev.data, context.temp_allocator))) }
        }
    }
}

@(private="file")
pair_open :: proc(t: ^testing.T, p: ^Pair, pub: [32]u8, token: [engine.NET_TOKEN_SIZE]u8) {
    p.sec = engine.net_secure_server_from_seed(3, 77)
    p.sconn = -1
    if !engine.net_udp_open(&p.srv, 0, true) || !engine.net_udp_open(&p.cli, 0, false) { testing.fail_now(t, "sockets") }
    p.srv.secure = &p.sec
    p.got_s = make([dynamic]string, context.temp_allocator)
    p.got_c = make([dynamic]string, context.temp_allocator)
    p.c = engine.net_udp_connect_secure(&p.cli, {net.IP4_Loopback, p.srv.port}, pub, token)
}

@(private="file")
pair_close :: proc(p: ^Pair) {
    engine.net_udp_close(&p.cli)
    engine.net_udp_close(&p.srv)
}

@(test)
test_net_secure_session :: proc(t: ^testing.T) {
    p: Pair
    sec0 := engine.net_secure_server_from_seed(3, 77)
    tok := engine.net_token_issue(sec0.token_secret[:], {match_id = 77, client_id = 5})
    pair_open(t, &p, sec0.static_pub, tok)
    defer pair_close(&p)
    tap := make([dynamic][]u8)
    defer { for b in tap { delete(b) }; delete(tap) }
    p.cli.tap = &tap
    defer p.cli.tap = nil // before the tap goes (the hosts close later)
    pump(&p, 20)
    testing.expect(t, engine.net_udp_connected(&p.cli, p.c), "the client connected with a valid token")
    testing.expect_value(t, engine.net_udp_client_id(&p.srv, p.sconn), u64(5))
    testing.expect(t, p.cli.conns[p.c].crypt.on && p.srv.conns[p.sconn].crypt.on, "both ends hold session keys")
    SECRET :: "attack at dawn: the payload"
    engine.net_udp_send(&p.cli, p.c, .Reliable, transmute([]u8)string(SECRET))
    engine.net_udp_send(&p.srv, p.sconn, .Unreliable, transmute([]u8)string("hello client"))
    pump(&p, 5)
    testing.expect(t, len(p.got_s) == 1 && p.got_s[0] == SECRET, "the server opened the client's message")
    testing.expect(t, len(p.got_c) == 1 && p.got_c[0] == "hello client", "the client opened the server's message")
    for b in tap {
        testing.expect(t, bytes.index(b, transmute([]u8)string("attack at dawn")) < 0, "the payload never appears on the wire")
    }

    // a captured data packet, sent again from the client's address: a replay
    from := net.Endpoint{net.IP4_Loopback, p.cli.port}
    data_pkt: []u8
    for b in tap { if len(b) > 40 && b[4] == u8(engine.Net_Udp_Kind.Data) { data_pkt = b } }
    testing.expect(t, data_pkt != nil)
    n0 := len(p.got_s)
    engine.net_udp_inject(&p.srv, data_pkt, from, p.now)
    testing.expect_value(t, p.srv.rejects.replay, 1)
    // the same packet with one ciphertext byte flipped and a fresh counter: a bad tag
    tampered := make([]u8, len(data_pkt), context.temp_allocator)
    copy(tampered, data_pkt)
    tampered[15] = 0x7f // counter far ahead (fresh), and it is in the authenticated data
    tampered[len(tampered) - 20] ~= 0x40
    engine.net_udp_inject(&p.srv, tampered, from, p.now)
    testing.expect_value(t, p.srv.rejects.bad_tag, 1)
    // a packet for a session token nobody holds
    unknown := make([]u8, len(data_pkt), context.temp_allocator)
    copy(unknown, data_pkt)
    unknown[5] ~= 0xff
    engine.net_udp_inject(&p.srv, unknown, from, p.now)
    // and a data packet from an address with no connection
    engine.net_udp_inject(&p.srv, data_pkt, {net.IP4_Loopback, 9}, p.now)
    testing.expect_value(t, p.srv.rejects.unknown_session, 2)
    pump(&p, 3)
    testing.expect_value(t, len(p.got_s), n0) // nothing refused was delivered
    testing.expect(t, engine.net_udp_connected(&p.cli, p.c), "the session survives refused packets")
    // a second client with the same token (client id 5): refused while the first is in
    other: engine.Net_Udp_Host
    engine.net_udp_open(&other, 0, false)
    defer engine.net_udp_close(&other)
    oc := engine.net_udp_connect_secure(&other, {net.IP4_Loopback, p.srv.port}, sec0.static_pub, tok)
    for _ in 0 ..< 10 { p.now += 10; engine.net_udp_poll(&other, p.now); pump(&p, 1) }
    testing.expect(t, !engine.net_udp_connected(&other, oc), "a token already in use is refused")
    testing.expect(t, p.srv.rejects.bad_token >= 1)
}

@(test)
test_net_secure_refusals :: proc(t: ^testing.T) {
    sec0 := engine.net_secure_server_from_seed(3, 77)
    {
        // a client pinning the wrong server key never connects (it cannot check the confirmation)
        p: Pair
        wrong := engine.net_secure_server_from_seed(99, 77)
        tok := engine.net_token_issue(sec0.token_secret[:], {match_id = 77, client_id = 1})
        pair_open(t, &p, wrong.static_pub, tok)
        defer pair_close(&p)
        pump(&p, 20)
        testing.expect(t, !engine.net_udp_connected(&p.cli, p.c), "wrong server key: no connection")
        testing.expect(t, p.cli.rejects.bad_tag > 0, "the client refused the confirmation")
    }
    {
        // a forged token
        p: Pair
        tok := engine.net_token_issue([]u8{9, 9, 9}, {match_id = 77, client_id = 1})
        pair_open(t, &p, sec0.static_pub, tok)
        defer pair_close(&p)
        pump(&p, 20)
        testing.expect(t, !engine.net_udp_connected(&p.cli, p.c), "forged token: no connection")
        testing.expect(t, p.srv.rejects.bad_token > 0 && p.srv_conns == 0, "the server refused it and made no connection")
    }
    {
        // a plain client at a secure server
        p: Pair
        pair_open(t, &p, sec0.static_pub, {})
        defer pair_close(&p)
        p.cli.conns[p.c].secure = false
        pump(&p, 20)
        testing.expect(t, p.srv_conns == 0 && p.srv.rejects.malformed > 0, "a plain connect is refused by a secure server")
    }
}

// Seal then open every length up to a few blocks: the body comes back as
// sealed (a broken stream cipher path passes the tag but not this).
@(test)
test_net_seal_lengths :: proc(t: ^testing.T) {
    key: [engine.NET_KEY_SIZE]u8
    for i in 0 ..< len(key) { key[i] = u8(i * 7 + 1) }
    aad := []u8{1, 2, 3, 4, 5, 6, 7, 8, 9}
    bad := 0
    for n in 0 ..< 600 {
        pt := make([]u8, n, context.temp_allocator)
        for i in 0 ..< n { pt[i] = u8(i * 13 + n) }
        ct := make([]u8, n, context.temp_allocator)
        out := make([]u8, n, context.temp_allocator)
        tag: [engine.NET_TAG_SIZE]u8
        engine.net_seal(key, 1, u64(n + 1), aad, pt, ct, tag[:])
        ok := engine.net_open(key, 1, u64(n + 1), aad, ct, tag[:], out)
        same := true
        for i in 0 ..< n { if out[i] != pt[i] { same = false } }
        if !ok || !same { bad += 1 }
    }
    testing.expectf(t, bad == 0, "%d of 600 lengths do not round trip", bad)
}

// A data packet that overtakes the Accept on a reordering link reaches a
// connection still connecting: dropped and counted as early, not refused.
@(test)
test_net_data_before_accept :: proc(t: ^testing.T) {
    p: Pair
    sec0 := engine.net_secure_server_from_seed(3, 77)
    tok := engine.net_token_issue(sec0.token_secret[:], {match_id = 77, client_id = 5})
    pair_open(t, &p, sec0.static_pub, tok)
    defer pair_close(&p)
    pkt: [40]u8
    m := engine.NET_UDP_MAGIC
    for i in 0 ..< 4 { pkt[i] = u8(m >> uint(8 * i)) }
    pkt[4] = u8(engine.Net_Udp_Kind.Data)
    pkt[5] = 0x2b
    engine.net_udp_inject(&p.cli, pkt[:], {net.IP4_Loopback, p.srv.port}, p.now)
    testing.expect_value(t, p.cli.rejects.early, 1)
    testing.expect_value(t, p.cli.rejects.unknown_session, 0)
    pump(&p, 5)
    testing.expect(t, engine.net_udp_connected(&p.cli, p.c), "the handshake completes after the early packet")
}
