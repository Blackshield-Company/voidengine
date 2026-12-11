package mmo_server

// MMO server slice (GENRES.md G9), headless: a 20 Hz authoritative server
// with 1500 wandering NPCs and one avatar per connected client on a 1 km map.
// Each client is told only about its area of interest (aoi.odin): a spawn when
// an entity enters, its position while visible, a despawn when it leaves.
// Messages are quantised (16-bit positions) and go over the engine's UDP
// transport (net_udp.odin) through real loopback sockets with 1 in 5 packets
// dropped both ways: spawns / despawns on the reliable channel (resent until
// acked), moves on the unreliable one tagged with the tick (clients drop moves
// that are older than what they have, or for entities not spawned yet).
// Each client keeps a replica built only from what it received. At the end the
// replicas must equal the server's view of each client exactly (same entity
// set, same quantised positions), and the run reports the bandwidth against
// broadcasting the whole world.
//   mmo_server [--seed N] [--seconds N] [--clients N]
// Prints one MMO summary line; exit code 1 if a replica differs.

import "core:fmt"
import "core:math"
import "core:net"
import "core:os"
import "core:strconv"
import ve "../../src/core"

WORLD :: f32(1000)
NPCS :: 1500
HZ :: 20
VIEW :: f32(60)
CHUNK :: 1000 // bytes per message (under the transport MTU)

Kind :: enum u8 { Spawn, Move, Despawn }

Client :: struct {
    host:    ve.Net_Udp_Host,
    conn:    int,  // on the client host
    srv_conn: int, // the server's connection id for this client
    avatar:  u32,
    aoi:     int,
    replica: map[u32][2]u16,
    seen_tick: map[u32]u32, // tick of the newest state applied per entity
    stale_moves: int,       // moves dropped: unknown entity or older than what we have
    bytes:   int,
}

quant :: proc(v: f32) -> u16 { return u16(ve.ser_quantize(v, 0, WORLD, 16)) }

// A message: [reliable u8][tick u32] then records. Spawns / despawns ride the
// reliable channel (they must arrive, in order); moves ride the unreliable
// one (a lost move is replaced by the next tick's).
Out :: struct {
    w:        ve.Ser_Writer,
    reliable: bool,
    tick:     u32,
}

out_begin :: proc(o: ^Out) {
    clear(&o.w.buf)
    ve.ser_write_u8(&o.w, o.reliable ? 1 : 0)
    ve.ser_write_u32(&o.w, o.tick)
}

flush :: proc(srv: ^ve.Net_Udp_Host, conn: int, o: ^Out, sent: ^int) {
    if len(o.w.buf) <= 5 { return } // header only
    if !ve.net_udp_send(srv, conn, o.reliable ? .Reliable : .Unreliable, o.w.buf[:]) { fmt.eprintln("mmo: send refused") }
    sent^ += len(o.w.buf)
    out_begin(o)
}

record :: proc(srv: ^ve.Net_Udp_Host, conn: int, o: ^Out, sent: ^int, kind: Kind, id: u32, p: [2]f32) {
    if len(o.w.buf) > CHUNK - 16 { flush(srv, conn, o, sent) }
    ve.ser_write_u8(&o.w, u8(kind))
    ve.ser_write_uvar(&o.w, u64(id))
    if kind != .Despawn { ve.ser_write_u16(&o.w, quant(p.x)); ve.ser_write_u16(&o.w, quant(p.y)) }
}

apply :: proc(c: ^Client, data: []u8) {
    r := ve.ser_reader(data)
    _ = ve.ser_read_u8(&r) // channel tag (informational)
    tick := ve.ser_read_u32(&r)
    for r.pos < len(data) {
        kind := Kind(ve.ser_read_u8(&r))
        id := u32(ve.ser_read_uvar(&r))
        switch kind {
        case .Spawn:
            c.replica[id] = {ve.ser_read_u16(&r), ve.ser_read_u16(&r)}
            c.seen_tick[id] = tick
        case .Move:
            q := [2]u16{ve.ser_read_u16(&r), ve.ser_read_u16(&r)}
            // only for entities we know, and never older than what we have (unreliable packets reorder / repeat)
            if last, ok := c.seen_tick[id]; ok && tick >= last { c.replica[id] = q; c.seen_tick[id] = tick } else { c.stale_moves += 1 }
        case .Despawn:
            delete_key(&c.replica, id)
            delete_key(&c.seen_tick, id)
        }
    }
}

main :: proc() {
    seed: u64 = 9
    seconds := 60
    n_clients := 6
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; v, _ := strconv.parse_u64(args[i]); seed = v
        case args[i] == "--seconds" && i + 1 < len(args): i += 1; v, _ := strconv.parse_int(args[i]); seconds = max(v, 1)
        case args[i] == "--clients" && i + 1 < len(args): i += 1; v, _ := strconv.parse_int(args[i]); n_clients = min(max(v, 1), 16)
        case args[i] == "--shot" && i + 1 < len(args): i += 1 // headless sample: no picture (accepted for make samples)
        }
    }
    rng := ve.rng_make(seed)
    total := NPCS + n_clients
    pos := make([][2]f32, total)
    vel := make([][2]f32, total)
    defer { delete(pos); delete(vel) }
    for i in 0 ..< total {
        pos[i] = {ve.rng_range_f(&rng, 0, WORLD), ve.rng_range_f(&rng, 0, WORLD)}
        a := ve.rng_range_f(&rng, 0, math.TAU)
        s := i < NPCS ? ve.rng_range_f(&rng, 0.5, 1.5) : f32(4) // avatars run
        vel[i] = {math.cos(a), math.sin(a)} * s
    }
    aoi: ve.Aoi_World
    ve.aoi_init(&aoi, 32, 4)
    defer ve.aoi_destroy(&aoi)
    for i in 0 ..< total { ve.aoi_set(&aoi, u32(i), pos[i]) }

    srv: ve.Net_Udp_Host
    if !ve.net_udp_open(&srv, 0, true) { fmt.eprintln("mmo: no server socket"); os.exit(1) }
    defer ve.net_udp_close(&srv)
    clients := make([]Client, n_clients)
    defer for &c in clients { ve.net_udp_close(&c.host); delete(c.replica); delete(c.seen_tick) }
    for &c, i in clients {
        if !ve.net_udp_open(&c.host, 0, false) { fmt.eprintln("mmo: no client socket"); os.exit(1) }
        c.conn = ve.net_udp_connect(&c.host, {net.IP4_Loopback, srv.port})
        c.srv_conn = -1
        c.avatar = u32(NPCS + i)
    }
    now: i64 = 0
    pump :: proc(srv: ^ve.Net_Udp_Host, clients: []Client, now: i64, handshake: bool) {
        for ev in ve.net_udp_poll(srv, now) {
            if ev.kind == .Connected && handshake {
                // match by order of arrival: the next client without a server connection
                for &c in clients { if c.srv_conn < 0 && ve.net_udp_connected(&c.host, c.conn) { c.srv_conn = ev.conn; break } }
            }
        }
        for &c in clients {
            for ev in ve.net_udp_poll(&c.host, now) { if ev.kind == .Message { apply(&c, ev.data); c.bytes += len(ev.data) } }
        }
    }
    // handshake one client at a time so the server's connection ids map to clients
    for &c in clients {
        for _ in 0 ..< 200 {
            now += 10
            for ev in ve.net_udp_poll(&srv, now) { if ev.kind == .Connected { c.srv_conn = ev.conn } }
            ve.net_udp_poll(&c.host, now)
            if c.srv_conn >= 0 && ve.net_udp_connected(&c.host, c.conn) { break }
        }
        if c.srv_conn < 0 { fmt.eprintln("mmo: handshake failed"); os.exit(1) }
        c.aoi = ve.aoi_add_client(&aoi, pos[c.avatar], VIEW)
    }
    srv.drop_every = 5
    for &c in clients { c.host.drop_every = 5 }

    rel, unrel := Out{reliable = true}, Out{reliable = false}
    defer { ve.ser_writer_destroy(&rel.w); ve.ser_writer_destroy(&unrel.w) }
    sent_bytes := 0
    events_total := 0
    ticks := seconds * HZ
    DT :: f32(1) / HZ
    for tick in 0 ..< ticks {
        // simulate: wander, bounce off the world edge, drift the heading
        for i in 0 ..< total {
            if ve.rng_chance(&rng, 0.02) {
                a := math.atan2(vel[i].y, vel[i].x) + ve.rng_range_f(&rng, -1, 1)
                s := math.sqrt(vel[i].x * vel[i].x + vel[i].y * vel[i].y)
                vel[i] = {math.cos(a), math.sin(a)} * s
            }
            pos[i] += vel[i] * DT
            for k in 0 ..< 2 {
                if pos[i][k] < 0 { pos[i][k] = -pos[i][k]; vel[i][k] = -vel[i][k] }
                if pos[i][k] > WORLD { pos[i][k] = 2 * WORLD - pos[i][k]; vel[i][k] = -vel[i][k] }
            }
            ve.aoi_set(&aoi, u32(i), pos[i])
        }
        for &c in clients { ve.aoi_move_client(&aoi, c.aoi, pos[c.avatar]) }
        // replicate: enter -> spawn, leave -> despawn, visible -> move
        evs := ve.aoi_update(&aoi)
        events_total += len(evs)
        for &c in clients {
            rel.tick, unrel.tick = u32(tick), u32(tick)
            out_begin(&rel); out_begin(&unrel)
            entered := make(map[u32]bool, context.temp_allocator)
            for ev in evs {
                if ev.client != c.aoi { continue }
                if ev.enter { entered[ev.entity] = true; record(&srv, c.srv_conn, &rel, &sent_bytes, .Spawn, ev.entity, pos[ev.entity]) } else { record(&srv, c.srv_conn, &rel, &sent_bytes, .Despawn, ev.entity, {}) }
            }
            for id in aoi.clients[c.aoi].visible { if !entered[id] { record(&srv, c.srv_conn, &unrel, &sent_bytes, .Move, id, pos[id]) } }
            flush(&srv, c.srv_conn, &rel, &sent_bytes)
            flush(&srv, c.srv_conn, &unrel, &sent_bytes)
        }
        // network: a few transport polls per tick (50 ms of wall time, simulated)
        for _ in 0 ..< 5 { now += 10; pump(&srv, clients, now, false) }
        free_all(context.temp_allocator)
    }
    // drain: let the resends finish, then compare every replica with the server's view
    mismatched := 0
    drain := 0
    for drain = 0; drain < 1000; drain += 1 {
        now += 10
        pump(&srv, clients, now, false)
        if drain % 20 == 0 {
            // keyframe: the final state of everything visible, unreliable, repeated until it lands
            for &c in clients {
                unrel.tick = u32(ticks)
                out_begin(&unrel)
                for id in aoi.clients[c.aoi].visible { record(&srv, c.srv_conn, &unrel, &sent_bytes, .Move, id, pos[id]) }
                flush(&srv, c.srv_conn, &unrel, &sent_bytes)
            }
        }
        if drain % 20 != 19 { continue }
        mismatched = 0
        for &c in clients {
            vis := &aoi.clients[c.aoi].visible
            if len(vis) != len(c.replica) { mismatched += 1; continue }
            for id in vis {
                q, ok := c.replica[id]
                if !ok || q != {quant(pos[id].x), quant(pos[id].y)} { mismatched += 1; break }
            }
        }
        if mismatched == 0 { break }
    }
    seen, recv := 0, 0
    stale := 0
    for &c in clients { seen += len(c.replica); recv += c.bytes; stale += c.stale_moves }
    broadcast := ticks * n_clients * total * 7 // every entity every tick to every client (id + two u16, ~7 bytes)
    fmt.printfln("MMO seed=%d seconds=%d clients=%d entities=%d avg_visible=%.1f aoi_events=%d sent_kb=%d received_kb=%d broadcast_kb=%d saving=%.0fx packets=%d resends=%d stale_moves=%d drain_ms=%d replicas_match=%v",
        seed, seconds, n_clients, total, f32(seen) / f32(n_clients), events_total, sent_bytes / 1024, recv / 1024, broadcast / 1024,
        f32(broadcast) / f32(max(sent_bytes, 1)), srv.sent_count, srv.resends, stale, (drain + 1) * 10, mismatched == 0)
    if mismatched > 0 { fmt.eprintfln("mmo: %d replicas differ from the server view", mismatched); os.exit(1) }
}
