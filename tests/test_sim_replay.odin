package voidengine_test

import "core:testing"
import SDL "vendor:sdl2"
import engine "../src/core"

// Toy deterministic sim: a player driven by the input frame plus 32 drifting
// motes from a seeded Rng stream.
@(private="file")
Toy :: struct {
    rng:    engine.Rng,
    player: [2]f32,
    score:  i32,
    motes:  [32][2]f32,
}

@(private="file")
toy_init :: proc(seed: u64) -> (s: Toy) {
    s.rng = engine.rng_make(seed)
    for &m in s.motes { m = {engine.rng_range_f(&s.rng, -10, 10), engine.rng_range_f(&s.rng, -10, 10)} }
    return
}

@(private="file")
toy_step :: proc(s: ^Toy, f, prev: engine.Input_Frame, dt: f32) {
    s.player += {engine.input_frame_axis(f, 0), engine.input_frame_axis(f, 1)} * 4 * dt
    if engine.input_frame_pressed(f, prev, 0) { s.score += 1 }
    for &m in s.motes { m += {engine.rng_range_f(&s.rng, -1, 1), engine.rng_range_f(&s.rng, -1, 1)} * dt }
}

@(private="file")
toy_hash :: proc(s: ^Toy) -> u64 {
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    for v in s.rng.s { engine.ser_write_u64(&w, v) }
    engine.ser_write_f32(&w, s.player.x); engine.ser_write_f32(&w, s.player.y)
    engine.ser_write_i32(&w, s.score)
    for m in s.motes { engine.ser_write_f32(&w, m.x); engine.ser_write_f32(&w, m.y) }
    return engine.ser_hash(w.buf[:])
}

@(test)
test_sim_clock_fixed_steps :: proc(t: ^testing.T) {
    c := engine.sim_clock_make(60, 4)
    total := 0
    for _ in 0 ..< 100 { total += engine.sim_clock_advance(&c, 1.0 / 144) } // 100 frames at 144 Hz
    testing.expectf(t, total == 41, "steps %d", total) // floor(100 / 144 * 60)
    a := engine.sim_clock_alpha(&c)
    testing.expect(t, a >= 0 && a < 1)
    // a 2 s hitch runs at most max_steps and drops the rest
    n := engine.sim_clock_advance(&c, 2)
    testing.expect(t, n == 4 && c.dropped > 1.8)
}

// Record a run, save, load, replay into a fresh state: same final hash and
// every checkpoint verifies; a perturbed replay fails at the right checkpoint.
@(test)
test_sim_replay_roundtrip_and_divergence :: proc(t: ^testing.T) {
    SEED :: 0xC0FFEE
    rec := engine.Replay{seed = SEED, hz = 60}
    defer engine.replay_destroy(&rec)
    live := toy_init(SEED)
    drive := engine.rng_make(99)
    prev: engine.Input_Frame
    for tick in 0 ..< 600 {
        f: engine.Input_Frame
        if (tick / 40) % 2 == 0 { engine.input_frame_set_axis(&f, 0, engine.rng_range_f(&drive, -1, 1)) }
        if tick % 37 < 3 { f.buttons |= 1 }
        engine.replay_record(&rec, f)
        toy_step(&live, f, prev, 1.0 / 60)
        prev = f
        if tick % 60 == 59 { engine.replay_checkpoint(&rec, u64(tick), toy_hash(&live)) }
    }
    blob := engine.replay_save(&rec)
    defer delete(blob)
    testing.expectf(t, len(blob) < 600 * 9, "replay %d bytes", len(blob))

    loaded: engine.Replay
    defer engine.replay_destroy(&loaded)
    testing.expect(t, engine.replay_load(blob, &loaded))
    testing.expect(t, loaded.seed == SEED && len(loaded.frames) == 600 && len(loaded.checkpoints) == 10)
    for perturb in ([]bool{false, true}) {
        s := toy_init(loaded.seed)
        p: engine.Input_Frame
        first_bad := -1
        for tick in 0 ..< 600 {
            f := engine.replay_frame(&loaded, u64(tick))
            if perturb && tick == 250 { s.player.x += 0.001 }
            toy_step(&s, f, p, 1.0 / 60)
            p = f
            if first_bad < 0 && !engine.replay_verify(&loaded, u64(tick), toy_hash(&s)) { first_bad = tick }
        }
        if perturb {
            testing.expectf(t, first_bad == 299, "first divergent checkpoint %d", first_bad)
        } else {
            testing.expect(t, first_bad < 0 && toy_hash(&s) == toy_hash(&live) && s.score == live.score && s.score > 0)
        }
    }
    // corrupt blobs are rejected, not crashed on
    blob[len(blob) / 2] ~= 0x55
    bad: engine.Replay
    defer engine.replay_destroy(&bad)
    testing.expect(t, !engine.replay_load(blob, &bad))
}

@(test)
test_sim_replay_rejects_wrapped_run_length :: proc(t: ^testing.T) {
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.ser_write_u64(&w, 7)
    engine.ser_write_u32(&w, 60)
    engine.ser_write_uvar(&w, 2) // two frames, total
    for run in 0 ..< 2 {
        engine.ser_write_uvar(&w, run == 0 ? 1 : max(u64))
        engine.ser_write_uvar(&w, 0)
        for _ in 0 ..< 4 { engine.ser_write_u16(&w, 0) }
    }
    engine.ser_write_uvar(&w, 0) // no checkpoints
    blob := engine.ser_container_pack(engine.REPLAY_MAGIC, engine.REPLAY_VERSION, w.buf[:])
    defer delete(blob)
    r: engine.Replay
    defer engine.replay_destroy(&r)
    testing.expect(t, !engine.replay_load(blob, &r))
    testing.expect_value(t, len(r.frames), 1) // only the valid first run was read
}

// Remap flow: the first key pressed while the prompt is open becomes the
// binding; a key another action used moves over (or is shared without steal);
// Escape cancels. Held actions pack into an Input_Frame bit per name.
@(test)
test_input_action_capture_and_frame :: proc(t: ^testing.T) {
    m: engine.Input_Action_Map
    defer engine.input_action_map_destroy(&m)
    engine.input_action_bind_key(&m, "jump", .SPACE)
    engine.input_action_bind_key(&m, "fire", .F)
    in_: engine.InputState
    res, from := engine.input_action_capture(&m, &in_, "jump")
    testing.expect(t, res == .Waiting)
    in_.keys[int(SDL.Scancode.F)] = true // F pressed this frame
    res, from = engine.input_action_capture(&m, &in_, "jump")
    testing.expect(t, res == .Bound && from == "fire")
    j := engine.input_action_find(&m, "jump")
    f := engine.input_action_find(&m, "fire")
    testing.expect(t, j.nkeys == 1 && j.keys[0] == .F && f.nkeys == 0)
    // shared instead of stolen
    in_.keys_prev = in_.keys
    in_.keys = {}
    in_.keys[int(SDL.Scancode.G)] = true
    engine.input_action_bind_key(&m, "fire", .H)
    engine.input_action_bind_key(&m, "dash", .G)
    res, from = engine.input_action_capture(&m, &in_, "fire", replace = false, steal = false)
    testing.expect(t, res == .Bound && from == "dash")
    testing.expect(t, f.nkeys == 2 && engine.input_action_find(&m, "dash").nkeys == 1)
    // escape cancels
    in_.keys_prev = in_.keys
    in_.keys = {}
    in_.keys[int(SDL.Scancode.ESCAPE)] = true
    res, _ = engine.input_action_capture(&m, &in_, "jump")
    testing.expect(t, res == .Cancelled && j.keys[0] == .F)
    // pack
    in_.keys = {}
    in_.keys[int(SDL.Scancode.F)] = true
    in_.keys[int(SDL.Scancode.G)] = true
    fr := engine.input_frame_from_actions(&m, &in_, []string{"jump", "fire", "dash", "missing"})
    testing.expect(t, fr.buttons == 0b0111)
}
