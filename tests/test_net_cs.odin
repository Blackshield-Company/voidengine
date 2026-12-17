package voidengine_test

// The client-server session end to end (net_session.odin): a server and two
// clients on real loopback UDP sockets, sealed (net_secure.odin), with 50 ms
// one-way latency, 15 ms jitter (reordering) and 5 % loss on every host.
// Clients predict their own player, the server applies their inputs in
// order, snapshots reconcile them; after the inputs stop the predicted
// players equal the server's exactly. A moving entity is drawn from the
// snapshot buffer at the clock's render time: close to the truth, rarely
// extrapolated, and the render time never runs backwards. Snapshot buffer,
// clock and input queue units first.

import "core:math"
import "core:net"
import "core:testing"
import engine "../src/core"

@(test)
test_net_snap_buffer :: proc(t: ^testing.T) {
    b: engine.Net_Snap_Buffer
    defer engine.net_snap_buffer_destroy(&b)
    ent :: proc(x: f32) -> [1]engine.Net_Snap_Entity { return {{id = 7, pos = {x, 0, 0}}} }
    // out of order and a duplicate
    for tick in ([]u32{2, 1, 4, 3, 3}) {
        e := ent(f32(tick))
        engine.net_snap_push(&b, tick, f64(tick) * 0.1, e[:])
    }
    testing.expect_value(t, b.count, 4)
    testing.expect_value(t, b.late, 1)
    for i in 0 ..< b.count - 1 { testing.expect(t, b.snaps[i].tick < b.snaps[i + 1].tick, "kept in tick order") }
    e, mode := engine.net_snap_sample(&b, 0.25, 7)
    testing.expect_value(t, mode, engine.Net_Interp_Mode.Interp)
    testing.expect(t, abs(e.pos.x - 2.5) < 1e-4, "halfway between tick 2 and 3")
    e, mode = engine.net_snap_sample(&b, 0.45, 7, 0.1)
    testing.expect_value(t, mode, engine.Net_Interp_Mode.Extrap)
    testing.expect(t, abs(e.pos.x - 4.5) < 1e-4, "extrapolated along the last velocity")
    e, mode = engine.net_snap_sample(&b, 0.9, 7, 0.1)
    testing.expect_value(t, mode, engine.Net_Interp_Mode.Hold)
    testing.expect(t, abs(e.pos.x - 5) < 1e-4, "extrapolation stops at the cap")
    // ring: old ones fall out, late ones are refused
    for tick in u32(5) ..< 60 { x := ent(f32(tick)); engine.net_snap_push(&b, tick, f64(tick) * 0.1, x[:]) }
    testing.expect_value(t, b.count, engine.NET_SNAP_RING)
    x := ent(1)
    testing.expect(t, !engine.net_snap_push(&b, 1, 0.1, x[:]), "older than the ring")
    // yaw on the short arc
    testing.expect(t, abs(engine.net_angle_lerp(3.0, -3.0, 0.5) - math.PI) < 0.02 || abs(engine.net_angle_lerp(3.0, -3.0, 0.5) + math.PI) < 0.02)
    // An entity present only in the next snapshot did not exist early in the interval.
    fresh: engine.Net_Snap_Buffer
    defer engine.net_snap_buffer_destroy(&fresh)
    testing.expect(t, engine.net_snap_push(&fresh, 0, 0, nil))
    x2 := ent(1)
    testing.expect(t, engine.net_snap_push(&fresh, 1, 0.1, x2[:]))
    _, early_mode := engine.net_snap_sample(&fresh, 0.05, 7)
    testing.expect_value(t, early_mode, engine.Net_Interp_Mode.None)
    early := make([dynamic]engine.Net_Snap_Entity, context.temp_allocator)
    engine.net_snap_sample_all(&fresh, 0.05, &early)
    testing.expect_value(t, len(early), 0)
    _, spawned_mode := engine.net_snap_sample(&fresh, 0.1, 7)
    testing.expect_value(t, spawned_mode, engine.Net_Interp_Mode.Interp)
}

@(test)
test_net_cs_rejects_invalid_public_slots :: proc(t: ^testing.T) {
    s: engine.Net_Cs_Server
    for slot in ([]int{-1, engine.NET_CS_MAX_CLIENTS}) {
        testing.expect(t, !engine.net_cs_server_snapshot(&s, slot, nil, nil))
        testing.expect(t, !engine.net_cs_server_send_game(&s, slot, nil))
    }
    testing.expect(t, !engine.net_cs_server_snapshot(&s, 0, nil, nil)) // inactive, but in range
    testing.expect(t, !engine.net_cs_server_send_game(&s, 0, nil))
}

@(test)
test_net_input_queue :: proc(t: ^testing.T) {
    q: engine.Net_Input_Queue
    out: [8]engine.Input_Frame
    f :: proc(b: u32) -> engine.Input_Frame { return {buttons = b} }
    engine.net_input_queue_add(&q, 1, f(2))
    engine.net_input_queue_add(&q, 0, f(1))
    engine.net_input_queue_add(&q, 0, f(1)) // duplicate
    n := engine.net_input_queue_take(&q, out[:])
    testing.expect(t, n == 1 && out[0].buttons == 1)
    n = engine.net_input_queue_take(&q, out[:])
    testing.expect(t, n == 1 && out[0].buttons == 2)
    n = engine.net_input_queue_take(&q, out[:])
    testing.expect(t, n == 1 && out[0].buttons == 2 && q.starved == 1, "starved: the last input again")
    testing.expect_value(t, q.next, u32(2)) // the repeat consumed no sequence number
    engine.net_input_queue_add(&q, 1, f(9))
    testing.expect_value(t, q.late, 1)
    for s in u32(2) ..< 9 { engine.net_input_queue_add(&q, s, f(s)) }
    n = engine.net_input_queue_take(&q, out[:])
    testing.expect(t, n > 1, "a burst is drained faster than one a tick")
    testing.expect(t, engine.net_input_queue_backlog(&q) <= 3)
}

@(private="file")
SPEED :: f32(5)
@(private="file")
HZ :: 60
@(private="file")
LO :: [3]f32{-100, -10, -100}
@(private="file")
HI :: [3]f32{100, 10, 100}

@(private="file")
Body :: struct { pos: [3]f32, jumps: i32 }

@(private="file")
body_step :: proc(b: ^Body, f: engine.Input_Frame) {
    b.pos.x += engine.input_frame_axis(f, 0) * SPEED / HZ
    b.pos.z += engine.input_frame_axis(f, 1) * SPEED / HZ
    if f.buttons & 1 != 0 { b.jumps += 1 }
}

@(private="file")
body_write :: proc(b: ^Body, w: ^engine.Ser_Writer) {
    for k in 0 ..< 3 { engine.ser_write_f32(w, b.pos[k]) }
    engine.ser_write_i32(w, b.jumps)
}

@(private="file")
pred_load :: proc(user: rawptr, state: []u8) {
    b := (^Body)(user)
    r := engine.ser_reader(state)
    for k in 0 ..< 3 { b.pos[k] = engine.ser_read_f32(&r) }
    b.jumps = engine.ser_read_i32(&r)
}
@(private="file")
pred_step :: proc(user: rawptr, f: engine.Input_Frame) { body_step((^Body)(user), f) }
@(private="file")
pred_pos :: proc(user: rawptr) -> [3]f32 { return (^Body)(user).pos }

@(private="file")
npc_at :: proc(t: f64) -> [3]f32 { return {f32(-30 + 3 * t), 1, 4} }

@(private="file")
pilot :: proc(tick, who: int) -> engine.Input_Frame {
    f: engine.Input_Frame
    phase := f32(tick + who * 37) / 50
    engine.input_frame_set_axis(&f, 0, math.sin(phase))
    engine.input_frame_set_axis(&f, 1, math.cos(phase * 0.7))
    if (tick + who) % 45 == 0 { f.buttons = 1 }
    return f
}

@(test)
test_net_cs_loopback :: proc(t: ^testing.T) {
    sec := engine.net_secure_server_from_seed(11, 5)
    srv: engine.Net_Cs_Server
    if !engine.net_cs_server_open(&srv, 0, HZ, 2, LO, HI, &sec) { testing.fail_now(t, "server socket") }
    defer engine.net_cs_server_close(&srv)
    engine.net_udp_simulate(&srv.host, 50, 15, 0.05, 101)
    N :: 2
    clis: [N]engine.Net_Cs_Client
    preds: [N]Body
    for &c, i in clis {
        tok := engine.net_token_issue(sec.token_secret[:], {match_id = 5, client_id = u64(i + 1)})
        if !engine.net_cs_client_open_secure(&c, {net.IP4_Loopback, srv.host.port}, LO, HI, sec.static_pub, tok) { testing.fail_now(t, "client socket") }
        engine.net_udp_simulate(&c.host, 50, 15, 0.05, u64(200 + i))
    }
    defer for &c in clis { engine.net_cs_client_close(&c) }
    bodies: [engine.NET_CS_MAX_CLIENTS]Body
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    ents := make([dynamic]engine.Net_Snap_Entity, context.temp_allocator)
    inbuf: [8]engine.Input_Frame
    MOVE :: 8 * HZ  // ticks with input
    TOTAL :: MOVE + 2 * HZ
    max_npc_err: f32
    samples, extrap, backwards: int
    last_rt := -1.0
    rt_steps := make([dynamic]f64, context.temp_allocator)
    for tick in 0 ..< TOTAL {
        now := i64(f64(tick) * 1000 / HZ)
        engine.net_cs_server_poll(&srv, now)
        for p, slot in srv.peers {
            if !p.active { continue }
            n := engine.net_cs_server_inputs(&srv, slot, inbuf[:])
            for k in 0 ..< n { body_step(&bodies[slot], inbuf[k]) }
        }
        if engine.net_cs_server_snap_due(&srv) {
            for p, slot in srv.peers {
                if !p.active { continue }
                clear(&w.buf)
                body_write(&bodies[slot], &w)
                clear(&ents)
                append(&ents, engine.Net_Snap_Entity{id = 1000, pos = npc_at(engine.net_cs_server_time(&srv))})
                for q, other in srv.peers { if q.active && other != slot { append(&ents, engine.Net_Snap_Entity{id = u32(other), pos = bodies[other].pos}) } }
                engine.net_cs_server_snapshot(&srv, slot, w.buf[:], ents[:])
            }
        }
        engine.net_cs_server_end_tick(&srv)
        for &c, i in clis {
            engine.net_cs_client_poll(&c, now)
            if !engine.net_cs_client_connected(&c) { continue }
            engine.net_cs_client_reconcile(&c, &preds[i], pred_load, pred_step, pred_pos)
            f := tick < MOVE ? pilot(tick, i) : engine.Input_Frame{}
            engine.net_cs_client_input(&c, f)
            body_step(&preds[i], f)
            engine.net_smooth_step(&c.smooth, 1.0 / HZ)
            if i == 0 && c.clock.have && tick > HZ {
                rt := engine.net_cs_client_render_time(&c, now)
                e, mode := engine.net_snap_sample(&c.snaps, rt, 1000, c.clock.extrap_cap)
                if mode != .None {
                    samples += 1
                    if mode != .Interp { extrap += 1 }
                    d := e.pos - npc_at(rt)
                    max_npc_err = max(max_npc_err, math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z))
                }
                if last_rt >= 0 {
                    if rt < last_rt { backwards += 1 }
                    append(&rt_steps, rt - last_rt)
                }
                last_rt = rt
            }
        }
    }
    for &c, i in clis {
        testing.expectf(t, c.slot >= 0, "client %d joined (%v, %v, rejects %v / %v)", i, c.host.conns[c.conn].state, c.stats, c.host.rejects, srv.host.rejects)
        if c.slot < 0 { continue }
        testing.expectf(t, preds[i].pos == bodies[c.slot].pos && preds[i].jumps == bodies[c.slot].jumps,
            "client %d: prediction %v/%d equals the server %v/%d after reconciliation", i, preds[i].pos, preds[i].jumps, bodies[c.slot].pos, bodies[c.slot].jumps)
        testing.expectf(t, c.predict.replays > 0, "client %d re-applied unacknowledged inputs", i)
        testing.expectf(t, c.host.conns[c.conn].crypt.on, "client %d is sealed", i)
        testing.expectf(t, c.smooth.max_err < 0.5, "client %d: corrections stay small (%v m)", i, c.smooth.max_err)
    }
    testing.expect(t, srv.host.sim.lost > 0 && clis[0].host.sim.lost > 0, "the links lost packets")
    testing.expect(t, samples > 300, "the entity was drawn every tick")
    testing.expectf(t, max_npc_err < 0.06, "interpolated entity within 6 cm of the truth (%v)", max_npc_err)
    testing.expectf(t, f64(extrap) < 0.05 * f64(samples), "rarely extrapolated (%d of %d)", extrap, samples)
    testing.expect_value(t, backwards, 0)
    // smooth: the render clock advances close to real time every frame
    big := 0
    for s in rt_steps { if s > 2.5 / HZ { big += 1 } }
    testing.expectf(t, big <= 2, "render time steps stay near one tick (%d large)", big)
    d := clis[0].clock.delay
    testing.expectf(t, d >= 0.04 && d <= 0.2, "interpolation delay %v s", d)
    r := srv.host.rejects
    testing.expect_value(t, r.bad_tag + r.replay + r.bad_token, 0)
}
