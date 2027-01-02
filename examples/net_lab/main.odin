package net_lab

// Net lab (genre Phase 7, docs/ONLINE.md): the engine's lobby, matchmaking,
// NAT traversal and relay (net_lobby.odin over net_udp.odin) in one process
// on 127.0.0.1, with a picture and numbers.
//
//   net_lab --seed N            headless check: four lobby clients welcomed, a lobby created, listed, joined,
//                               readied and started (credentials open a sealed game connection), a 1v1
//                               matched by rating, a punch through simulated cone NATs, and behind
//                               symmetric NATs a sealed connection through the lobby's relay; prints
//                               NETLAB ... OK (exit 1 on a failure)
//   net_lab --bench [--reps N]  round trips on loopback measured with the wall clock (median / p95 / max):
//                               lobby ping, create, join, ready, start, matchmaking, punch, a reliable
//                               message direct and through the relay, relay connect
//   net_lab --shot F.bmp [--seed N] [--view lobby]
//                               the lobby screen without a window (software renderer): the lobby browser, the
//                               room with its members (host, ready, rating, ping), the matchmaking queue, the
//                               relay / NAT panel and the server counters
//
// Engine systems: net_lobby, net_udp, net_secure, platform_online (the
// local backend is what a game would call; this lab drives the lobby
// client under it directly), ui.

import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import SDL "vendor:sdl2"
import ve "voidengine:core"

TITLE :: "Net lab"
N_WHO :: 6
NAMES := [N_WHO]string{"Ada", "Bo", "Cy", "Di", "Eli", "Fen"}
RATINGS := [N_WHO]int{1210, 1180, 1030, 1490, 1000, 1000}

Who :: struct {
    host:      ve.Net_Udp_Host,
    lc:        ve.Lobby_Client,
    got:       [dynamic]ve.Lobby_Event_Kind,
    msgs:      int,
    echo:      bool, // send every message back
    game_conn: int,
    punched, punch_failed: bool,
    ping_ms:   f64,
}

Lab :: struct {
    srv:   ve.Lobby_Server,
    ident: ve.Net_Secure_Server,
    who:   [N_WHO]Who,
    n:     int,
    t0:    time.Tick,
    sim:   bool, // simulated clock (10 ms a step) instead of the wall clock
    now:   i64,
}

lab_open :: proc(l: ^Lab, n: int, seed: u64, sim: bool) -> bool {
    l.n, l.sim = n, sim
    l.t0 = time.tick_now()
    if !ve.lobby_server_open(&l.srv, 0, nil, seed) { return false }
    for i in 0 ..< n {
        x := &l.who[i]
        if !ve.net_udp_open(&x.host, 0, true) { return false }
        x.game_conn = -1
        if !ve.lobby_client_open(&x.lc, &x.host, ve.lobby_server_endpoint(&l.srv), NAMES[i], RATINGS[i]) { return false }
    }
    return true
}

lab_close :: proc(l: ^Lab) {
    for i in 0 ..< l.n {
        x := &l.who[i]
        ve.lobby_client_close(&x.lc)
        ve.net_udp_close(&x.host)
        delete(x.got)
    }
    ve.lobby_server_close(&l.srv)
}

lab_now :: proc(l: ^Lab) -> i64 {
    if l.sim { return l.now }
    return i64(time.duration_milliseconds(time.tick_since(l.t0)))
}

// One poll of everything.
pump :: proc(l: ^Lab) {
    if l.sim { l.now += 10 }
    now := lab_now(l)
    ve.lobby_server_update(&l.srv, now)
    for i in 0 ..< l.n {
        x := &l.who[i]
        ve.lobby_client_begin(&x.lc, now)
        for ev in ve.net_udp_poll(&x.host, now) {
            if ve.lobby_client_handle(&x.lc, ev) { continue }
            #partial switch ev.kind {
            case .Punched: x.punched = true
            case .Punch_Failed: x.punch_failed = true
            case .Connected: x.game_conn = ev.conn
            case .Message:
                x.msgs += 1
                if x.echo { ve.net_udp_send(&x.host, ev.conn, .Reliable, ev.data) }
            }
        }
        for e in x.lc.events {
            append(&x.got, e.kind)
            if e.kind == .Pong { x.ping_ms = f64(e.rtt_ms) }
            if e.kind == .Punch { last_punch[i] = e }
        }
    }
}

pump_n :: proc(l: ^Lab, n: int) { for _ in 0 ..< n { pump(l) } }

// Polls until cond holds (or limit_ms of the lab clock); the wall time it took in microseconds (-1: timed out).
until :: proc(l: ^Lab, cond: proc(l: ^Lab) -> bool, limit_ms: i64 = 3000) -> f64 {
    t := time.tick_now()
    start := lab_now(l)
    for !cond(l) {
        if lab_now(l) - start > limit_ms { return -1 }
        pump(l)
    }
    return time.duration_microseconds(time.tick_since(t))
}

had :: proc(x: ^Who, k: ve.Lobby_Event_Kind) -> bool { return slice.contains(x.got[:], k) }
forget :: proc(l: ^Lab) { for i in 0 ..< l.n { clear(&l.who[i].got) } }

all_welcomed :: proc(l: ^Lab) -> bool {
    for i in 0 ..< l.n { if l.who[i].lc.id == 0 { return false } }
    return true
}

// --- the scenario the check and the shot share ------------------------------------

Scene :: struct {
    ok:        bool,
    why:       string,
    lobby:     u32,
    sealed:    bool, // the lobby's credentials opened a sealed game connection
    matched:   bool,
    punched:   bool,
    relayed:   bool,
    relay_msg: bool,
}

// Ada hosts "Lantern Watch" (coop, 4); Bo and Cy join and ready; Di lists
// and waits in the 1v1 queue (no one near her rating yet); everyone pings.
scene_lobby :: proc(l: ^Lab, sc: ^Scene) -> bool {
    if until(l, all_welcomed) < 0 { sc.why = "not every client was welcomed"; return false }
    a, b, c, d := &l.who[0], &l.who[1], &l.who[2], &l.who[3]
    ve.lobby_client_create(&a.lc, "Lantern Watch", "coop", 4)
    ve.lobby_client_create(&l.who[4].lc, "Ember Crossing", "moba", 4)
    ve.lobby_client_create(&l.who[5].lc, "Clockwork Brawl", "autobattler", 4)
    pump_n(l, 6)
    if !ve.lobby_client_is_host(&a.lc) { sc.why = "the creator does not host"; return false }
    ve.lobby_client_list(&d.lc)
    pump_n(l, 6)
    if len(d.lc.list) != 3 { sc.why = fmt.tprintf("%d lobbies listed", len(d.lc.list)); return false }
    sc.lobby = a.lc.lobby.id
    ve.lobby_client_join(&b.lc, sc.lobby)
    ve.lobby_client_join(&c.lc, sc.lobby)
    pump_n(l, 6)
    ve.lobby_client_ready(&b.lc, true)
    ve.lobby_client_ready(&c.lc, true)
    ve.lobby_client_queue(&d.lc, "duel", 2)
    ve.lobby_client_list(&d.lc)
    for i in 0 ..< l.n { ve.net_udp_simulate(&l.who[i].host, 6 + 4 * f64(i), 0, 0, u64(i + 1)) }
    for i in 0 ..< l.n { ve.lobby_client_ping(&l.who[i].lc) }
    pump_n(l, 12)
    if len(a.lc.lobby.members) != 3 { sc.why = fmt.tprintf("%d members", len(a.lc.lobby.members)); return false }
    return true
}

// The rest: the start with its credentials, matchmaking, the punch, the relay.
scene_rest :: proc(l: ^Lab, sc: ^Scene) -> bool {
    a, c := &l.who[0], &l.who[2]
    ve.lobby_client_start(&a.lc)
    pump_n(l, 8)
    if !a.lc.started || !c.lc.started { sc.why = "the lobby did not start"; return false }
    // the credentials open a sealed game connection to the host's server
    gs: ve.Net_Udp_Host
    ve.net_udp_open(&gs, 0, true)
    defer ve.net_udp_close(&gs)
    ident := a.lc.start.server
    gs.secure = &ident
    gc := ve.net_udp_connect_secure(&c.host, ve.net_udp_endpoint(&gs), c.lc.start.server_pub, c.lc.start.token)
    for _ in 0 ..< 30 { ve.net_udp_poll(&gs, lab_now(l)); pump(l) }
    sc.sealed = ve.net_udp_connected(&c.host, gc)
    if !sc.sealed { sc.why = "no sealed game connection with the lobby's credentials"; return false }
    // matchmaking: Eli queues near Di's rating window after a wait
    e := &l.who[4]
    ve.lobby_client_leave(&e.lc)
    pump_n(l, 4)
    ve.lobby_client_queue(&e.lc, "duel", 2)
    for k := 0; k < 600 && !l.who[3].lc.started; k += 1 { pump(l) }
    sc.matched = l.who[3].lc.started && e.lc.started
    if !sc.matched { sc.why = "the 1v1 was not matched"; return false }
    return true
}

// Two fresh clients behind NATs: cone (the punch works), then symmetric (the relay).
scene_nat :: proc(seed: u64, sc: ^Scene) -> bool {
    {
        l := new(Lab)
        defer free(l)
        if !lab_open(l, 2, seed, true) { sc.why = "sockets"; return false }
        defer lab_close(l)
        for i in 0 ..< 2 { l.who[i].host.nat = .Cone }
        pump_n(l, 20)
        punch(l)
        pump_n(l, 20)
        sc.punched = l.who[0].punched && l.who[1].punched
        if !sc.punched { sc.why = "the punch through cone NATs failed"; return false }
    }
    l := new(Lab)
    defer free(l)
    if !lab_open(l, 2, seed, true) { sc.why = "sockets"; return false }
    defer lab_close(l)
    ok, msg := relay_up(l, seed)
    sc.relayed, sc.relay_msg = ok, msg
    if !ok { sc.why = "no connection through the relay"; return false }
    if !msg { sc.why = "no message through the relay"; return false }
    return true
}

punch :: proc(l: ^Lab) {
    a, b := &l.who[0], &l.who[1]
    forget(l)
    ve.lobby_client_punch(&a.lc, b.lc.id)
    for k := 0; k < 50 && !(had(a, .Punch) && had(b, .Punch)); k += 1 { pump(l) }
    send_punches(l)
}

// net_lobby hands the endpoints in Lobby_Event; the lab keeps the last ones per client.
last_punch: [N_WHO]ve.Lobby_Event

send_punches :: proc(l: ^Lab) {
    for i in 0 ..< 2 {
        e := last_punch[i]
        ve.net_udp_punch(&l.who[i].host, e.public, e.local, e.nonce)
    }
}

relay_up :: proc(l: ^Lab, seed: u64) -> (connected, message: bool) {
    lobby_ep := ve.lobby_server_endpoint(&l.srv)
    for i in 0 ..< 2 { l.who[i].host.nat = .Symmetric; append(&l.who[i].host.nat_open, lobby_ep) }
    pump_n(l, 20)
    a, b := &l.who[0], &l.who[1]
    l.ident = ve.net_secure_server_from_seed(seed ~ 0x4e17, 9)
    b.host.secure = &l.ident
    b.echo = true
    tok := ve.net_token_issue(l.ident.token_secret[:], {match_id = 9, client_id = u64(a.lc.id)})
    rc := ve.net_udp_connect_relayed_secure(&a.host, lobby_ep, ve.lobby_relay_id(b.lc.id), l.ident.static_pub, tok)
    for k := 0; k < 100 && !ve.net_udp_connected(&a.host, rc); k += 1 { pump(l) }
    connected = ve.net_udp_connected(&a.host, rc)
    if !connected { return }
    ve.net_udp_send(&a.host, rc, .Reliable, transmute([]u8)string("hold the west gate"))
    for k := 0; k < 100 && a.msgs == 0; k += 1 { pump(l) }
    message = a.msgs > 0
    return
}

// --- the check ----------------------------------------------------------------------

run_check :: proc(seed: u64) -> bool {
    sc: Scene
    l := new(Lab)
    defer free(l)
    ok := lab_open(l, N_WHO, seed, true)
    if !ok { sc.why = "sockets" }
    ok = ok && scene_lobby(l, &sc) && scene_rest(l, &sc)
    migrations, matches := l.srv.migrations, l.srv.matches
    lab_close(l)
    ok = ok && scene_nat(seed, &sc)
    fmt.printfln("NETLAB seed=%d lobbies=3 members=3 sealed=%v matched=%v matches=%d migrations=%d punched=%v relayed=%v relay_msg=%v %s%s",
        seed, sc.sealed, sc.matched, matches, migrations, sc.punched, sc.relayed, sc.relay_msg, ok ? "OK" : "FAIL ", sc.why)
    return ok
}

// --- the bench (wall clock) -------------------------------------------------------------

Stat :: struct {
    name: string,
    us:   [dynamic]f64,
    fail: int,
}

stat_add :: proc(s: ^Stat, us: f64) { if us < 0 { s.fail += 1 } else { append(&s.us, us) } }

stat_line :: proc(s: ^Stat) -> string {
    if len(s.us) == 0 { return fmt.tprintf("%-24s no samples (%d timed out)", s.name, s.fail) }
    slice.sort(s.us[:])
    n := len(s.us)
    return fmt.tprintf("%-24s n=%d median=%.0fus p95=%.0fus max=%.0fus timeouts=%d", s.name, n, s.us[n / 2], s.us[min(n * 95 / 100, n - 1)], s.us[n - 1], s.fail)
}

bench_who: ^Lab
bench_k: int

run_bench :: proc(seed: u64, reps: int) {
    stats := [?]Stat{{name = "lobby ping"}, {name = "create -> state"}, {name = "join -> state (both)"}, {name = "ready -> host sees"},
        {name = "start -> both started"}, {name = "matchmaking 1v1"}, {name = "punch (cone NATs)"}, {name = "relay connect (sealed)"},
        {name = "message rtt direct"}, {name = "message rtt relayed"}}
    defer for &s in stats { delete(s.us) }
    for r in 0 ..< reps {
        l := new(Lab)
        if !lab_open(l, 2, seed + u64(r), false) { fmt.println("NETLAB bench: sockets"); free(l); return }
        bench_who = l
        until(l, all_welcomed)
        a, b := &l.who[0], &l.who[1]
        // ping
        ve.lobby_client_ping(&a.lc)
        forget(l)
        stat_add(&stats[0], until(l, proc(l: ^Lab) -> bool { return had(&l.who[0], .Pong) }))
        // create
        forget(l)
        ve.lobby_client_create(&a.lc, "Bench", "coop", 4)
        stat_add(&stats[1], until(l, proc(l: ^Lab) -> bool { return had(&l.who[0], .State) }))
        // join
        forget(l)
        ve.lobby_client_join(&b.lc, a.lc.lobby.id)
        stat_add(&stats[2], until(l, proc(l: ^Lab) -> bool { return had(&l.who[0], .State) && had(&l.who[1], .State) }))
        // ready
        forget(l)
        ve.lobby_client_ready(&b.lc, true)
        stat_add(&stats[3], until(l, proc(l: ^Lab) -> bool { return len(l.who[0].lc.lobby.members) == 2 && l.who[0].lc.lobby.members[1].ready }))
        // start
        forget(l)
        ve.lobby_client_start(&a.lc)
        stat_add(&stats[4], until(l, proc(l: ^Lab) -> bool { return l.who[0].lc.started && l.who[1].lc.started }))
        // matchmaking: both leave, queue
        ve.lobby_client_leave(&a.lc)
        ve.lobby_client_leave(&b.lc)
        until(l, proc(l: ^Lab) -> bool { return l.who[0].lc.lobby.id == 0 && l.who[1].lc.lobby.id == 0 })
        a.lc.started, b.lc.started = false, false
        ve.lobby_client_queue(&a.lc, "duel", 2)
        ve.lobby_client_queue(&b.lc, "duel", 2)
        stat_add(&stats[5], until(l, proc(l: ^Lab) -> bool { return l.who[0].lc.started && l.who[1].lc.started }))
        // a direct reliable message round trip (b echoes)
        b.echo = true
        dc := ve.net_udp_connect(&a.host, ve.net_udp_endpoint(&b.host))
        bench_k = dc
        until(l, proc(l: ^Lab) -> bool { return ve.net_udp_connected(&l.who[0].host, bench_k) })
        a.msgs = 0
        ve.net_udp_send(&a.host, dc, .Reliable, transmute([]u8)string("ping"))
        stat_add(&stats[8], until(l, proc(l: ^Lab) -> bool { return l.who[0].msgs > 0 }))
        ve.net_udp_disconnect(&a.host, dc)
        lab_close(l)
        free(l)
        // punch through cone NATs
        p := new(Lab)
        lab_open(p, 2, seed + u64(r), false)
        bench_who = p
        for i in 0 ..< 2 { p.who[i].host.nat = .Cone }
        until(p, all_welcomed)
        forget(p)
        t := time.tick_now()
        ve.lobby_client_punch(&p.who[0].lc, p.who[1].lc.id)
        if until(p, proc(l: ^Lab) -> bool { return had(&l.who[0], .Punch) && had(&l.who[1], .Punch) }) >= 0 {
            send_punches(p)
            if until(p, proc(l: ^Lab) -> bool { return l.who[0].punched && l.who[1].punched }) >= 0 {
                stat_add(&stats[6], time.duration_microseconds(time.tick_since(t)))
            } else { stats[6].fail += 1 }
        } else { stats[6].fail += 1 }
        lab_close(p)
        free(p)
        // the relay (symmetric NATs)
        q := new(Lab)
        lab_open(q, 2, seed + u64(r), false)
        bench_who = q
        lobby_ep := ve.lobby_server_endpoint(&q.srv)
        for i in 0 ..< 2 { q.who[i].host.nat = .Symmetric; append(&q.who[i].host.nat_open, lobby_ep) }
        until(q, all_welcomed)
        qa, qb := &q.who[0], &q.who[1]
        q.ident = ve.net_secure_server_from_seed(seed ~ u64(r), 9)
        qb.host.secure = &q.ident
        qb.echo = true
        tok := ve.net_token_issue(q.ident.token_secret[:], {match_id = 9, client_id = u64(qa.lc.id)})
        rc := ve.net_udp_connect_relayed_secure(&qa.host, lobby_ep, ve.lobby_relay_id(qb.lc.id), q.ident.static_pub, tok)
        bench_k = rc
        stat_add(&stats[7], until(q, proc(l: ^Lab) -> bool { return ve.net_udp_connected(&l.who[0].host, bench_k) }))
        qa.msgs = 0
        ve.net_udp_send(&qa.host, rc, .Reliable, transmute([]u8)string("ping"))
        stat_add(&stats[9], until(q, proc(l: ^Lab) -> bool { return l.who[0].msgs > 0 }))
        qb.host.secure = nil
        lab_close(q)
        free(q)
        free_all(context.temp_allocator)
    }
    fmt.printfln("NETLAB bench reps=%d loopback 127.0.0.1, wall clock, busy polling (no simulated latency)", reps)
    for &s in stats { fmt.printfln("BENCH %s", stat_line(&s)) }
}

// --- the shot ------------------------------------------------------------------------

SW, SH :: 1280, 720
INK :: ve.Ui_Color{236, 238, 244, 255}
DIM :: ve.Ui_Color{150, 156, 170, 255}
GOLD :: ve.Ui_Color{255, 210, 100, 255}
GREEN :: ve.Ui_Color{120, 230, 140, 255}
PANEL :: ve.Ui_Color{22, 26, 36, 235}
SHADOW :: ve.Ui_Color{0, 0, 0, 200}

panel :: proc(ui: ^ve.Ui, x, y, w, h: f32, title: string) {
    ve.ui_rect(ui, {x, y, w, h}, PANEL)
    ve.ui_rect(ui, {x, y, w, 30}, {34, 40, 56, 255})
    ve.ui_text_scaled(ui, x + 12, y + 7, title, GOLD, 1.15, SHADOW)
}

render_shot :: proc(path: string, seed: u64) -> bool {
    l := new(Lab)
    defer free(l)
    sc: Scene
    if !lab_open(l, N_WHO, seed, true) { return false }
    defer lab_close(l)
    if !scene_lobby(l, &sc) { fmt.eprintln("net_lab:", sc.why); return false }
    // a second wait in the queue so the window has widened
    pump_n(l, 150)
    // the NAT panel numbers from their own labs
    nat: Scene
    nat_ok := scene_nat(seed, &nat)
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    defer ve.ui_draw_sdl_release()
    ui: ve.Ui
    ve.ui_init(&ui)
    defer ve.ui_destroy(&ui)
    SDL.SetRenderDrawColor(ren, 14, 16, 24, 255)
    SDL.RenderClear(ren)
    ve.ui_hud_begin(&ui)
    for k in 0 ..< 18 { ve.ui_rect(&ui, {0, f32(k) * 40, SW, 1}, {28, 32, 44, 255}) }
    ve.ui_rect(&ui, {0, 0, SW, 48}, {20, 24, 34, 255})
    ve.ui_text_scaled(&ui, 18, 12, "Play online", INK, 1.7, SHADOW)
    ve.ui_text_scaled(&ui, 230, 18, fmt.tprintf("lobby server 127.0.0.1:%d · signed in as Di (rating %d) · local backend", l.srv.host.port, RATINGS[3]), DIM, 1.0, SHADOW)
    // the browser (Di's list)
    d := &l.who[3]
    panel(&ui, 18, 64, 400, 300, "Lobbies")
    ve.ui_text_scaled(&ui, 30, 104, "name                       mode           players", DIM, 0.9)
    for &li, k in d.lc.list {
        y := 128 + f32(k) * 34
        sel := li.id == sc.lobby
        if sel { ve.ui_rect(&ui, {24, y - 6, 388, 30}, {52, 64, 96, 255}) }
        ve.ui_text_scaled(&ui, 30, y, li.name, sel ? INK : DIM, 1.05, SHADOW)
        ve.ui_text_scaled(&ui, 230, y, li.mode, DIM, 1.0)
        ve.ui_text_scaled(&ui, 350, y, fmt.tprintf("%d / %d", len(li.members), li.max), INK, 1.0)
    }
    ve.ui_text_scaled(&ui, 30, 330, "Enter join · C create · R refresh", DIM, 0.9)
    // the room (Ada's view)
    a := &l.who[0]
    room := &a.lc.lobby
    panel(&ui, 436, 64, 440, 300, fmt.tprintf("%s  (%s, %d / %d)", room.name, room.mode, len(room.members), room.max))
    ve.ui_text_scaled(&ui, 450, 104, "player        rating     ping      ready", DIM, 0.9)
    for &m, k in room.members {
        y := 128 + f32(k) * 34
        idx := 0
        for i in 0 ..< N_WHO { if l.who[i].lc.id == m.id { idx = i } }
        host := m.id == room.host
        ve.ui_text_scaled(&ui, 450, y, fmt.tprintf("%s%s", m.name, host ? "  (host)" : ""), host ? GOLD : INK, 1.05, SHADOW)
        ve.ui_text_scaled(&ui, 590, y, fmt.tprintf("%d", m.rating), INK, 1.0)
        ve.ui_text_scaled(&ui, 670, y, fmt.tprintf("%.0f ms", l.who[idx].ping_ms), DIM, 1.0)
        r := m.ready || host
        ve.ui_rect(&ui, {770, y - 2, 70, 22}, r ? ve.Ui_Color{40, 110, 60, 255} : ve.Ui_Color{80, 50, 40, 255})
        ve.ui_text_scaled(&ui, 780, y, host ? "host" : (r ? "ready" : "not yet"), INK, 0.95)
    }
    for k in len(room.members) ..< room.max { ve.ui_text_scaled(&ui, 450, 128 + f32(k) * 34, "open seat", DIM, 1.0) }
    ve.ui_text_scaled(&ui, 450, 300, "Everyone ready: the host starts. The start hands out the game", DIM, 0.85)
    ve.ui_text_scaled(&ui, 450, 320, "server key, a connect token each and a shared match seed.", DIM, 0.85)
    // the queue (Di)
    panel(&ui, 894, 64, 368, 300, "Matchmaking")
    waited := f64(lab_now(l) - d.lc.queued_at) / 1000
    window := ve.LOBBY_WINDOW + ve.LOBBY_WINDOW_GROW * waited
    ve.ui_text_scaled(&ui, 910, 108, "Queued for duel (1v1)", INK, 1.1, SHADOW)
    ve.ui_text_scaled(&ui, 910, 140, fmt.tprintf("waiting      %.1f s", waited), INK, 1.0)
    ve.ui_text_scaled(&ui, 910, 166, fmt.tprintf("rating        %d", d.lc.rating), INK, 1.0)
    ve.ui_text_scaled(&ui, 910, 192, fmt.tprintf("window       ± %.0f", window), INK, 1.0)
    ve.ui_rect(&ui, {910, 224, 330, 12}, {40, 44, 60, 255})
    lo, hi := f32(800), f32(1800)
    wx := func_x(f32(d.lc.rating) - f32(window), lo, hi)
    wx2 := func_x(f32(d.lc.rating) + f32(window), lo, hi)
    ve.ui_rect(&ui, {wx, 224, wx2 - wx, 12}, {90, 140, 220, 255})
    for i in 0 ..< N_WHO {
        x := func_x(f32(RATINGS[i]), lo, hi)
        ve.ui_rect(&ui, {x - 1, 218, 3, 24}, i == 3 ? GOLD : INK)
    }
    ve.ui_text_scaled(&ui, 910, 248, "800", DIM, 0.8)
    ve.ui_text_scaled(&ui, 1210, 248, "1800", DIM, 0.8)
    ve.ui_text_scaled(&ui, 910, 280, "The window widens 100 a second;", DIM, 0.85)
    ve.ui_text_scaled(&ui, 910, 300, "the nearest rating inside it is matched.", DIM, 0.85)
    ve.ui_rect(&ui, {910, 326, 120, 28}, {80, 50, 40, 255})
    ve.ui_text_scaled(&ui, 930, 331, "Cancel", INK, 1.0)
    // NAT / relay
    panel(&ui, 18, 382, 620, 250, "Connection")
    rows := [?][2]string{
        {"your public endpoint", fmt.tprintf("127.0.0.1:%d (as the lobby sees it)", d.lc.public_ep.port)},
        {"direct (cone NAT)", nat.punched ? "hole punched: both ends reached" : "punch failed"},
        {"symmetric NAT", nat.relayed ? "punch failed: relay through the lobby" : "no relay"},
        {"relay", nat.relay_msg ? "sealed end to end: the relay forwards bytes it cannot read" : "no message"},
        {"game credentials", "a pinned server key, a connect token, sealed packets"},
    }
    for r, k in rows {
        y := 422 + f32(k) * 36
        ve.ui_text_scaled(&ui, 34, y, r[0], DIM, 1.0)
        ok := !(k == 1 && !nat.punched) && !(k >= 2 && k <= 3 && !nat.relayed)
        ve.ui_text_scaled(&ui, 220, y, r[1], ok ? GREEN : ve.Ui_Color{255, 120, 100, 255}, 1.0, SHADOW)
    }
    _ = nat_ok
    // the server counters
    panel(&ui, 656, 382, 606, 250, "Lobby server")
    peers := 0
    for &p in l.srv.peers { if p.active { peers += 1 } }
    counters := [?][2]string{
        {"clients", fmt.tprintf("%d", peers)},
        {"lobbies", fmt.tprintf("%d open", len(l.srv.lobbies))},
        {"matches made", fmt.tprintf("%d", l.srv.matches)},
        {"host migrations", fmt.tprintf("%d", l.srv.migrations)},
        {"relay", l.srv.host.relay_on ? "on (registered under each client id)" : "off"},
    }
    for r, k in counters {
        y := 422 + f32(k) * 36
        ve.ui_text_scaled(&ui, 672, y, r[0], DIM, 1.0)
        ve.ui_text_scaled(&ui, 860, y, r[1], INK, 1.0)
    }
    ve.ui_text_scaled(&ui, 18, 650, "Platform backends: local (this lobby server, achievements and scores in a file) · Steam / EOS stubs answer Unavailable", DIM, 0.95)
    ve.ui_text_scaled(&ui, 18, 676, "docs/ONLINE.md · net_lab --bench for the loopback round trips", DIM, 0.95)
    ve.ui_draw_sdl(ve.ui_end(&ui), ren)
    SDL.RenderPresent(ren)
    return SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) == 0
}

func_x :: proc(v, lo, hi: f32) -> f32 { return 910 + 330 * clamp((v - lo) / (hi - lo), 0, 1) }

main :: proc() {
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot := ""
    bench := false
    reps := 50
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = max(v, 1)
        case args[i] == "--bench": bench = true
        case args[i] == "--reps" && i + 1 < len(args): i += 1; v, _ := strconv.parse_int(args[i]); reps = clamp(v, 1, 10000)
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--view" && i + 1 < len(args): i += 1 // lobby (the only view)
        case:
            fmt.eprintln("usage: net_lab [--seed N] [--bench [--reps N]] [--shot FILE.bmp [--view lobby]]")
            os.exit(2)
        }
    }
    _ = net.IP4_Loopback
    ok := true
    if len(shot) > 0 {
        ok = render_shot(shot, seed)
        if !ok { fmt.eprintln("net_lab: cannot write", shot) }
    } else if bench {
        run_bench(seed, reps)
    } else {
        ok = run_check(seed)
    }
    os.exit(ok ? 0 : 1)
}
