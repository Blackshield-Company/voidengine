package voidengine_test

// The lobby server with a crowd: more lobbies than fit in one message, long
// names, players who queue and then open a lobby, relay ids past the
// sixteenth client, and clients that come and go.

import "core:strings"
import "core:testing"
import engine "../src/core"
import testutil "./testutil"

@(private="file")
Client :: struct {
    host:   engine.Net_Udp_Host,
    lc:     engine.Lobby_Client,
    open:   bool,
    states, errors, matched: int,
}

@(private="file")
Crowd :: struct {
    srv: engine.Lobby_Server,
    now: i64,
    c:   [20]Client,
}

@(private="file")
crowd_open :: proc(t: ^testing.T) -> ^Crowd {
    w := new(Crowd)
    if !engine.lobby_server_open(&w.srv, 0, nil, 7) { testing.fail_now(t, "lobby socket") }
    return w
}

@(private="file")
come :: proc(t: ^testing.T, w: ^Crowd, i: int, name: string) {
    x := &w.c[i]
    x^ = {}
    if !engine.net_udp_open(&x.host, 0, false) { testing.fail_now(t, "client socket") }
    x.open = true
    engine.lobby_client_open(&x.lc, &x.host, engine.lobby_server_endpoint(&w.srv), name)
}

@(private="file")
go :: proc(w: ^Crowd, i: int) {
    if !w.c[i].open { return }
    engine.lobby_client_close(&w.c[i].lc)
    engine.net_udp_close(&w.c[i].host)
    w.c[i].open = false
}

@(private="file")
crowd_close :: proc(w: ^Crowd) {
    for i in 0 ..< len(w.c) { go(w, i) }
    engine.lobby_server_close(&w.srv)
    free(w)
}

@(private="file")
run :: proc(w: ^Crowd, steps: int) {
    for _ in 0 ..< steps {
        w.now += 10
        testutil.loopback_settle()
        engine.lobby_server_update(&w.srv, w.now)
        testutil.loopback_settle()
        for &x in w.c {
            if !x.open { continue }
            for e in engine.lobby_client_update(&x.lc, w.now) {
                #partial switch e.kind {
                case .State: x.states += 1
                case .Error: x.errors += 1
                case .Matched: x.matched += 1
                }
            }
        }
    }
}

// The list holds as many lobbies as one message can; it does not vanish.
@(test)
test_lobby_list_longer_than_a_message :: proc(t: ^testing.T) {
    w := crowd_open(t)
    defer crowd_close(w)
    long := strings.repeat("x", 60, context.temp_allocator)
    for i in 0 ..< 13 { come(t, w, i, long) }
    run(w, 20)
    for i in 0 ..< 12 { engine.lobby_client_create(&w.c[i].lc, long, "coop", 4) }
    run(w, 10)
    testing.expect_value(t, len(w.srv.lobbies), 12)
    engine.lobby_client_list(&w.c[12].lc)
    run(w, 10)
    n := len(w.c[12].lc.list)
    testing.expectf(t, n >= 5 && n < 12, "%d lobbies listed", n)
    for l in w.c[12].lc.list { testing.expect(t, l.name == long && l.mode == "coop" && len(l.members) == 1) }
}

// Names are cut to LOBBY_MAX_TEXT bytes (whole letters), so a full lobby's
// state always fits; before, members of such a lobby heard nothing any more.
@(test)
test_lobby_long_names :: proc(t: ^testing.T) {
    w := crowd_open(t)
    defer crowd_close(w)
    long := strings.concatenate({"a", strings.repeat("я", 200, context.temp_allocator)}, context.temp_allocator)
    for i in 0 ..< 8 { come(t, w, i, long) }
    run(w, 20)
    engine.lobby_client_create(&w.c[0].lc, long, "coop", 8)
    run(w, 5)
    if !testing.expect_value(t, len(w.srv.lobbies), 1) { return }
    for i in 1 ..< 8 { engine.lobby_client_join(&w.c[i].lc, w.srv.lobbies[0].id) }
    run(w, 10)
    for i in 0 ..< 8 {
        l := &w.c[i].lc.lobby
        testing.expectf(t, len(l.members) == 8, "client %d sees %d members", i, len(l.members))
        for m in l.members { testing.expect(t, len(m.name) == 63 && strings.has_prefix(long, m.name)) }
        testing.expect_value(t, len(l.name), 63)
    }
    // a mode is a key for matchmaking: not cut, refused
    come(t, w, 8, "Cy")
    run(w, 20)
    engine.lobby_client_queue(&w.c[8].lc, long, 2)
    run(w, 5)
    engine.lobby_client_create(&w.c[8].lc, "room", long, 2)
    run(w, 5)
    testing.expect_value(t, w.c[8].errors, 2)
    testing.expect_value(t, len(w.srv.lobbies), 1)
}

// Opening or joining a lobby leaves the matchmaking queue: nobody is in two
// lobbies.
@(test)
test_lobby_queue_then_lobby :: proc(t: ^testing.T) {
    w := crowd_open(t)
    defer crowd_close(w)
    for i in 0 ..< 4 { come(t, w, i, "p") }
    run(w, 20)
    engine.lobby_client_queue(&w.c[0].lc, "duel", 2)
    run(w, 5)
    engine.lobby_client_create(&w.c[0].lc, "room", "coop", 4)
    run(w, 5)
    engine.lobby_client_queue(&w.c[1].lc, "duel", 2)
    run(w, 5)
    testing.expect_value(t, w.c[0].matched, 0)
    testing.expect_value(t, w.c[1].matched, 0)
    testing.expect_value(t, len(w.srv.lobbies), 1)
    testing.expect(t, w.c[0].lc.lobby.name == "room" && !w.c[0].lc.queued)
    engine.lobby_client_join(&w.c[1].lc, w.srv.lobbies[0].id) // the same by joining
    run(w, 5)
    engine.lobby_client_queue(&w.c[2].lc, "duel", 2)
    run(w, 5)
    testing.expect_value(t, w.c[1].matched, 0)
    engine.lobby_client_queue(&w.c[3].lc, "duel", 2) // the queue itself still works
    run(w, 5)
    testing.expect(t, w.c[2].matched == 1 && w.c[3].matched == 1)
}

// A client's own relay id is never the id of another client's extra socket.
@(test)
test_lobby_relay_ids_are_distinct :: proc(t: ^testing.T) {
    w := crowd_open(t)
    defer crowd_close(w)
    seen := make(map[u32]bool, context.temp_allocator)
    for i in 0 ..< len(w.c) { come(t, w, i, "p") }
    run(w, 30)
    for &x in w.c {
        testing.expect(t, x.lc.id != 0)
        for sub in u32(0) ..< 16 {
            id := engine.lobby_relay_id(x.lc.id, sub)
            testing.expectf(t, !seen[id], "client %d socket %d: relay id %d is taken", x.lc.id, sub, id)
            seen[id] = true
        }
    }
}

// The server keeps nothing of the clients that left.
@(test)
test_lobby_server_forgets_clients :: proc(t: ^testing.T) {
    w := crowd_open(t)
    defer crowd_close(w)
    come(t, w, 0, "stays")
    for _ in 0 ..< 6 {
        come(t, w, 1, "guest")
        come(t, w, 2, "other")
        run(w, 20)
        engine.lobby_client_create(&w.c[1].lc, "room", "coop", 4)
        engine.lobby_client_queue(&w.c[2].lc, "duel", 2)
        run(w, 5)
        testing.expect_value(t, len(w.srv.lobbies), 1)
        go(w, 1)
        go(w, 2)
        run(w, 5)
    }
    testing.expect_value(t, len(w.srv.peers), 1)
    testing.expect_value(t, len(w.srv.lobbies), 0)
    engine.lobby_client_create(&w.c[0].lc, "mine", "coop", 4)
    run(w, 5)
    testing.expect(t, engine.lobby_client_is_host(&w.c[0].lc))
}
