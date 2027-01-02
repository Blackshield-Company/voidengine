package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
Mover :: struct { pos: [2]f32, shots: i32, prev: engine.Input_Frame }

@(private="file")
mover_step :: proc(user: rawptr, f: engine.Input_Frame) {
    m := (^Mover)(user)
    m.pos += {engine.input_frame_axis(f, 0), engine.input_frame_axis(f, 1)} * (1.0 / 60) * 5
    if engine.input_frame_pressed(f, m.prev, 0) { m.shots += 1 }
    m.prev = f
}

@(private="file")
mover_save :: proc(m: ^Mover, w: ^engine.Ser_Writer) {
    engine.ser_write_f32(w, m.pos.x); engine.ser_write_f32(w, m.pos.y)
    engine.ser_write_i32(w, m.shots)
    engine.ser_write_u32(w, m.prev.buttons)
    for a in m.prev.axes { engine.ser_write_u16(w, transmute(u16)a) }
}

@(private="file")
mover_load :: proc(user: rawptr, state: []u8) {
    m := (^Mover)(user)
    r := engine.ser_reader(state)
    m.pos = {engine.ser_read_f32(&r), engine.ser_read_f32(&r)}
    m.shots = engine.ser_read_i32(&r)
    m.prev.buttons = engine.ser_read_u32(&r)
    for &a in m.prev.axes { a = transmute(i16)engine.ser_read_u16(&r) }
}

@(private="file")
Server :: struct { m: Mover, processed: u32 }

// Server-authoritative movement over a 50 ms +- 20 ms link with 15 % loss
// both ways: the client predicts every input, reconciles on each state, never
// drifts (after the inputs stop, client == server exactly), and the server
// saw every input exactly once thanks to the redundant input packets.
@(test)
test_net_prediction_reconciliation :: proc(t: ^testing.T) {
    up := engine.net_link_make(0.05, 0.02, 0.15, 11)
    down := engine.net_link_make(0.05, 0.02, 0.15, 12)
    defer engine.net_link_destroy(&up)
    defer engine.net_link_destroy(&down)
    client: Mover
    pred: engine.Net_Predict
    srv: Server
    drive := engine.rng_make(5)
    DT :: 1.0 / 60
    mismatches := 0
    for tick in 0 ..< 960 { // the last 60 ticks only drain: unacked inputs are resent until the server has them
        now := f64(tick) * DT
        // client: sample input, predict, send the last 8 inputs
        f: engine.Input_Frame
        if tick < 700 {
            engine.input_frame_set_axis(&f, 0, engine.rng_range_f(&drive, -1, 1))
            engine.input_frame_set_axis(&f, 1, engine.rng_range_f(&drive, -1, 1))
            if engine.rng_chance(&drive, 0.1) { f.buttons = 1 }
        }
        if tick < 900 {
            engine.net_predict_push(&pred, f)
            mover_step(&client, f)
        }
        recent: [8]engine.Input_Frame
        newest, n := engine.net_predict_recent(&pred, 8, recent[:])
        w: engine.Ser_Writer
        engine.net_input_pack(&w, newest, recent[:n])
        engine.net_link_send(&up, now, w.buf[:])
        engine.ser_writer_destroy(&w)
        // server: apply each new input once, in order; send state + processed count
        for {
            data, ok := engine.net_link_recv(&up, now)
            if !ok { break }
            testing.expect(t, engine.net_input_unpack(data, proc(user: rawptr, seq: u32, f: engine.Input_Frame) {
                s := (^Server)(user)
                if seq != s.processed { return } // duplicate, or a gap (filled by a later packet)
                mover_step(&s.m, f)
                s.processed += 1
            }, &srv))
            delete(data)
        }
        sw: engine.Ser_Writer
        engine.ser_write_u32(&sw, srv.processed)
        mover_save(&srv.m, &sw)
        engine.net_link_send(&down, now, sw.buf[:])
        engine.ser_writer_destroy(&sw)
        // client: reconcile on every state that arrived
        for {
            data, ok := engine.net_link_recv(&down, now)
            if !ok { break }
            r := engine.ser_reader(data)
            processed := engine.ser_read_u32(&r)
            before := client.pos
            if engine.net_predict_reconcile(&pred, processed, data[4:], &client, mover_load, mover_step) {
                if before != client.pos { mismatches += 1 }
            }
            delete(data)
        }
    }
    testing.expect(t, up.lost > 50 && down.lost > 50) // the link really dropped packets
    testing.expectf(t, srv.processed == pred.seq, "server processed %d of %d inputs", srv.processed, pred.seq)
    testing.expect(t, pred.acked == pred.seq)
    testing.expectf(t, client.pos == srv.m.pos && client.shots == srv.m.shots && client.shots > 20, "client %v/%d server %v/%d", client.pos, client.shots, srv.m.pos, srv.m.shots)
    testing.expectf(t, mismatches == 0, "%d reconciliations moved the predicted state", mismatches)
    testing.expect(t, pred.replays > 0)
}

@(test)
test_net_link_and_packets :: proc(t: ^testing.T) {
    l := engine.net_link_make(0.1, 0.05, 0, 3)
    defer engine.net_link_destroy(&l)
    for i in 0 ..< 50 { engine.net_link_send(&l, f64(i) * 0.01, []u8{u8(i)}) }
    _, early := engine.net_link_recv(&l, 0.09)
    testing.expect(t, !early) // nothing before the latency
    got, reordered := 0, false
    last := -1
    for now := 0.1; now < 1.5; now += 0.01 {
        for {
            d, ok := engine.net_link_recv(&l, now)
            if !ok { break }
            if int(d[0]) < last { reordered = true }
            last = int(d[0])
            got += 1
            delete(d)
        }
    }
    testing.expect(t, got == 50 && reordered)
    // malformed input packets are rejected
    testing.expect(t, !engine.net_input_unpack([]u8{1, 2}, proc(user: rawptr, seq: u32, f: engine.Input_Frame) {}, nil))
    testing.expect(t, !engine.net_input_unpack([]u8{0, 0, 0, 0, 5}, proc(user: rawptr, seq: u32, f: engine.Input_Frame) {}, nil))
}
