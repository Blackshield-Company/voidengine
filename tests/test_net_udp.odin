package voidengine_test

import "core:net"
import "core:testing"
import engine "../src/core"

@(private="file")
pump :: proc(a, b: ^engine.Net_Udp_Host, now: ^i64, got_a, got_b: ^[dynamic]engine.Net_Udp_Event, keep: ^[dynamic][]u8) {
    now^ += 10
    for ev in engine.net_udp_poll(a, now^) {
        e := ev
        if ev.data != nil { d := make([]u8, len(ev.data)); copy(d, ev.data); e.data = d; append(keep, d) }
        append(got_a, e)
    }
    for ev in engine.net_udp_poll(b, now^) {
        e := ev
        if ev.data != nil { d := make([]u8, len(ev.data)); copy(d, ev.data); e.data = d; append(keep, d) }
        append(got_b, e)
    }
}

// Handshake, reliable-ordered delivery exactly once through 1-in-3 packet
// loss in both directions, unreliable delivery, then a clean disconnect and
// a timeout, all over real loopback UDP sockets.
@(test)
test_net_udp_session :: proc(t: ^testing.T) {
    srv, cli: engine.Net_Udp_Host
    if !engine.net_udp_open(&srv, 0, true) { testing.fail_now(t, "server socket") }
    defer engine.net_udp_close(&srv)
    if !engine.net_udp_open(&cli, 0, false) { testing.fail_now(t, "client socket") }
    defer engine.net_udp_close(&cli)
    now: i64 = 1000
    got_s := make([dynamic]engine.Net_Udp_Event, context.temp_allocator)
    got_c := make([dynamic]engine.Net_Udp_Event, context.temp_allocator)
    keep := make([dynamic][]u8)
    defer { for d in keep { delete(d) }; delete(keep) }

    c := engine.net_udp_connect(&cli, {net.IP4_Loopback, srv.port})
    testing.expect(t, c >= 0)
    sconn := -1
    for _ in 0 ..< 100 {
        pump(&srv, &cli, &now, &got_s, &got_c, &keep)
        if engine.net_udp_connected(&cli, c) && len(got_s) > 0 { break }
    }
    testing.expect(t, engine.net_udp_connected(&cli, c))
    for e in got_s { if e.kind == .Connected { sconn = e.conn } }
    testing.expect(t, sconn >= 0)
    clear(&got_s); clear(&got_c)

    // 1-in-3 loss both ways; 150 reliable client->server, 60 server->client
    srv.drop_every = 3
    cli.drop_every = 3
    N_C :: 150
    N_S :: 60
    sent_c, sent_s := 0, 0
    for step in 0 ..< 3000 {
        if sent_c < N_C && step % 2 == 0 {
            v := [2]u8{u8(sent_c), u8(sent_c >> 8)}
            testing.expect(t, engine.net_udp_send(&cli, c, .Reliable, v[:]))
            sent_c += 1
        }
        if sent_s < N_S && step % 5 == 0 {
            v := [2]u8{u8(sent_s), u8(sent_s >> 8)}
            engine.net_udp_send(&srv, sconn, .Reliable, v[:])
            sent_s += 1
        }
        if step % 7 == 0 { u := [1]u8{0xEE}; engine.net_udp_send(&cli, c, .Unreliable, u[:]) }
        pump(&srv, &cli, &now, &got_s, &got_c, &keep)
        rs, rc := 0, 0
        for e in got_s { if e.kind == .Message && e.channel == .Reliable { rs += 1 } }
        for e in got_c { if e.kind == .Message && e.channel == .Reliable { rc += 1 } }
        if sent_c == N_C && sent_s == N_S && rs >= N_C && rc >= N_S { break }
    }
    // in order, exactly once
    next, unrel := 0, 0
    for e in got_s {
        if e.kind != .Message { continue }
        if e.channel == .Unreliable { unrel += 1; continue }
        v := int(e.data[0]) | int(e.data[1]) << 8
        testing.expect_value(t, v, next)
        next += 1
    }
    testing.expect_value(t, next, N_C)
    testing.expect(t, unrel > 0)
    next = 0
    for e in got_c {
        if e.kind != .Message || e.channel != .Reliable { continue }
        v := int(e.data[0]) | int(e.data[1]) << 8
        testing.expect_value(t, v, next)
        next += 1
    }
    testing.expect_value(t, next, N_S)
    testing.expect(t, cli.resends > 0) // the loss was real and repaired
    testing.expect(t, engine.net_udp_connected(&srv, sconn) && engine.net_udp_connected(&cli, c))

    // clean disconnect
    srv.drop_every = 0
    cli.drop_every = 0
    clear(&got_s); clear(&got_c)
    engine.net_udp_disconnect(&cli, c)
    for _ in 0 ..< 10 { pump(&srv, &cli, &now, &got_s, &got_c, &keep) }
    disc := false
    for e in got_s { if e.kind == .Disconnected && e.conn == sconn { disc = true } }
    testing.expect(t, disc)

    // reconnect, then the client goes silent: the server times it out
    c = engine.net_udp_connect(&cli, {net.IP4_Loopback, srv.port})
    for _ in 0 ..< 100 {
        pump(&srv, &cli, &now, &got_s, &got_c, &keep)
        if engine.net_udp_connected(&cli, c) { break }
    }
    testing.expect(t, engine.net_udp_connected(&cli, c))
    clear(&got_s)
    timed_out := false
    for _ in 0 ..< 400 {
        now += 10
        for e in engine.net_udp_poll(&srv, now) { if e.kind == .Disconnected { timed_out = true } }
        if timed_out { break }
    }
    testing.expect(t, timed_out)
}

@(test)
test_net_udp_delayed_ack_does_not_alias_new_packet :: proc(t: ^testing.T) {
    srv, cli: engine.Net_Udp_Host
    if !engine.net_udp_open(&srv, 0, true) { testing.fail_now(t, "server socket") }
    defer engine.net_udp_close(&srv)
    if !engine.net_udp_open(&cli, 0, false) { testing.fail_now(t, "client socket") }
    defer engine.net_udp_close(&cli)
    now: i64 = 1000
    got_s := make([dynamic]engine.Net_Udp_Event, context.temp_allocator)
    got_c := make([dynamic]engine.Net_Udp_Event, context.temp_allocator)
    keep := make([dynamic][]u8)
    defer { for d in keep { delete(d) }; delete(keep) }
    c := engine.net_udp_connect(&cli, {net.IP4_Loopback, srv.port})
    for _ in 0 ..< 100 {
        pump(&srv, &cli, &now, &got_s, &got_c, &keep)
        if engine.net_udp_connected(&cli, c) { break }
    }
    testing.expect(t, engine.net_udp_connected(&cli, c))
    first := [1]u8{0xa1}
    testing.expect(t, engine.net_udp_send(&cli, c, .Reliable, first[:]))
    engine.net_udp_flush(&cli, now)
    conn := &cli.conns[c]
    old_seq := conn.local_seq - 1
    testing.expect_value(t, len(conn.pending), 1)
    // The next send reuses old_seq's ring slot but carries a different reliable id.
    conn.local_seq = old_seq + 256
    second := [1]u8{0xb2}
    testing.expect(t, engine.net_udp_send(&cli, c, .Reliable, second[:]))
    engine.net_udp_flush(&cli, now + 1)
    new_seq := conn.local_seq - 1
    testing.expect_value(t, len(conn.pending), 2)
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    ack :: proc(w: ^engine.Ser_Writer, conn: ^engine.Net_Udp_Conn, ack: u16) {
        engine.ser_write_u32(w, engine.NET_UDP_MAGIC)
        engine.ser_write_u8(w, u8(engine.Net_Udp_Kind.Data))
        engine.ser_write_u32(w, conn.token)
        engine.ser_write_u16(w, 1)
        engine.ser_write_u16(w, ack)
        engine.ser_write_u32(w, 0)
    }
    ack(&w, conn, old_seq)
    engine.net_udp_inject(&cli, w.buf[:], engine.net_udp_endpoint(&srv), now + 2)
    testing.expect_value(t, len(conn.pending), 2) // the delayed ACK must not acknowledge the new id
    clear(&w.buf)
    ack(&w, conn, new_seq)
    engine.net_udp_inject(&cli, w.buf[:], engine.net_udp_endpoint(&srv), now + 3)
    testing.expect_value(t, len(conn.pending), 1) // the current ACK still works
    testing.expect_value(t, conn.pending[0].id, u16(0))
}

@(test)
test_net_udp_relay_endpoint_remap :: proc(t: ^testing.T) {
    h: engine.Net_Udp_Host
    testing.expect(t, engine.net_udp_open(&h, 0, true))
    defer engine.net_udp_close(&h)
    ep := net.Endpoint{net.IP4_Loopback, 45678}
    engine.net_udp_relay_register(&h, 1, ep)
    engine.net_udp_relay_register(&h, 2, ep)
    engine.net_udp_relay_unregister(&h, 1)
    if got, ok := h.relay_ids[2]; ok { testing.expect_value(t, got, ep) } else { testing.fail(t) }
    if owner, ok := h.relay_eps[ep]; ok { testing.expect_value(t, owner, u32(2)) } else { testing.fail(t) }
    engine.net_udp_relay_unregister(&h, 2)
    if _, ok := h.relay_eps[ep]; ok { testing.fail(t) }
}
