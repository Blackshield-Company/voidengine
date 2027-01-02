package voidengine_test

import "core:testing"
import engine "../src/core"

// Two-player deterministic toy fight: positions, health, a shared Rng.
@(private="file")
Duel :: struct {
    rng: engine.Rng,
    pos: [2][2]f32,
    hp:  [2]i32,
    prev: [2]engine.Input_Frame,
}

@(private="file")
duel_step :: proc(d: ^Duel, inputs: []engine.Input_Frame) {
    for p in 0 ..< 2 {
        f := inputs[p]
        d.pos[p] += {engine.input_frame_axis(f, 0), engine.input_frame_axis(f, 1)} * 0.05
        if engine.input_frame_pressed(f, d.prev[p], 0) {
            dx := d.pos[p] - d.pos[1 - p]
            if dx.x * dx.x + dx.y * dx.y < 4 { d.hp[1 - p] -= 1 + i32(engine.rng_range_i(&d.rng, 0, 3)) }
        }
        d.prev[p] = f
    }
}

@(private="file")
duel_save :: proc(user: rawptr, out: ^[dynamic]u8) {
    d := (^Duel)(user)
    w := engine.Ser_Writer{buf = out^}
    for v in d.rng.s { engine.ser_write_u64(&w, v) }
    for p in 0 ..< 2 {
        engine.ser_write_f32(&w, d.pos[p].x); engine.ser_write_f32(&w, d.pos[p].y)
        engine.ser_write_i32(&w, d.hp[p])
        engine.ser_write_u32(&w, d.prev[p].buttons)
        for a in d.prev[p].axes { engine.ser_write_u16(&w, transmute(u16)a) }
    }
    out^ = w.buf
}

@(private="file")
duel_load :: proc(user: rawptr, state: []u8) {
    d := (^Duel)(user)
    r := engine.ser_reader(state)
    for &v in d.rng.s { v = engine.ser_read_u64(&r) }
    for p in 0 ..< 2 {
        d.pos[p] = {engine.ser_read_f32(&r), engine.ser_read_f32(&r)}
        d.hp[p] = engine.ser_read_i32(&r)
        d.prev[p].buttons = engine.ser_read_u32(&r)
        for &a in d.prev[p].axes { a = transmute(i16)engine.ser_read_u16(&r) }
    }
}

@(private="file")
duel_hash :: proc(d: ^Duel) -> u64 {
    buf: [dynamic]u8
    defer delete(buf)
    duel_save(d, &buf)
    return engine.ser_hash(buf[:])
}

@(private="file")
Packet :: struct { arrive: int, tick: i64, f: engine.Input_Frame }

// Peers over a link with 4-7 ticks of jittery, reordering latency and an input
// delay of 2: predictions miss, rollbacks fix them, and both peers end on the
// exact state of an oracle that knew every input in advance.
@(test)
test_rollback_two_peers_converge :: proc(t: ^testing.T) {
    sims: [2]Duel
    sess: [2]engine.Rollback_Session
    for i in 0 ..< 2 {
        sims[i] = {rng = engine.rng_make(0xFEED), pos = {{-1, 0}, {1, 0}}, hp = {100, 100}}
        engine.rollback_init(&sess[i], 2, i, 2, {user = &sims[i], save = duel_save, load = duel_load, step = proc(user: rawptr, inputs: []engine.Input_Frame) { duel_step((^Duel)(user), inputs) }})
    }
    defer for &s in sess { engine.rollback_destroy(&s) }
    links: [2][dynamic]Packet // links[i] = packets travelling to peer i
    defer for l in links { delete(l) }
    log := make(map[i64][2]engine.Input_Frame)
    defer delete(log)
    drive := [2]engine.Rng{engine.rng_make(1), engine.rng_make(2)}
    jitter := engine.rng_make(3)
    FRAMES :: 400
    for frame in 0 ..< FRAMES + 40 {
        for i in 0 ..< 2 {
            f: engine.Input_Frame
            if frame < FRAMES {
                engine.input_frame_set_axis(&f, 0, engine.rng_range_f(&drive[i], -1, 1))
                engine.input_frame_set_axis(&f, 1, engine.rng_range_f(&drive[i], -1, 1))
                if engine.rng_chance(&drive[i], 0.15) { f.buttons = 1 }
            }
            tick := engine.rollback_add_local_input(&sess[i], f)
            e := log[tick]; e[i] = f; log[tick] = e
            append(&links[1 - i], Packet{frame + 4 + engine.rng_range_i(&jitter, 0, 3), tick, f})
        }
        for i in 0 ..< 2 {
            #reverse for pk, k in links[i] {
                if pk.arrive <= frame {
                    testing.expect(t, engine.rollback_add_remote_input(&sess[i], 1 - i, pk.tick, pk.f))
                    unordered_remove(&links[i], k)
                }
            }
            engine.rollback_advance(&sess[i])
        }
    }
    // oracle: every input known, no prediction
    oracle := Duel{rng = engine.rng_make(0xFEED), pos = {{-1, 0}, {1, 0}}, hp = {100, 100}}
    for tick in 0 ..< sess[0].tick {
        in_ := log[tick] or_else {}
        duel_step(&oracle, in_[:])
    }
    for i in 0 ..< 2 {
        testing.expect(t, !sess[i].desync)
        testing.expectf(t, sess[i].rollbacks > 20, "peer %d rollbacks %d", i, sess[i].rollbacks)
        testing.expectf(t, duel_hash(&sims[i]) == duel_hash(&oracle), "peer %d diverged: hp %v vs %v", i, sims[i].hp, oracle.hp)
        testing.expect(t, engine.rollback_confirmed_tick(&sess[i]) >= sess[i].tick - 10)
    }
    testing.expect(t, oracle.hp[0] < 100 || oracle.hp[1] < 100) // hits landed: the inputs mattered
    // a correction older than the window cannot be fixed: flagged, not silently wrong
    testing.expect(t, !engine.rollback_add_remote_input(&sess[0], 1, sess[0].tick - engine.RB_REACH - 1, {buttons = 1}))
    testing.expect(t, sess[0].desync)
}
