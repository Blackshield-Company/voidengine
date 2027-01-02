package voidengine

// ============================================================================
// Deterministic simulation: a fixed-step clock, a compact per-tick input
// frame, and input recording / replay with state-hash checkpoints.
//
// The contract that makes replays (and later lockstep or rollback netcode)
// work: the simulation reads ONLY its previous state, the tick's Input_Frame
// and seeded Rng streams (rng.odin), and steps with Sim_Clock.dt. Rendering
// interpolates with sim_clock_alpha. Record the frames; play them back into
// a fresh state; checkpoints (a hash of the serialised state every N ticks)
// pinpoint the first tick where a replay diverged.
//
//   clock := sim_clock_make(60)
//   for step in 0 ..< sim_clock_advance(&clock, frame_dt) {
//       f := input_frame_from_actions(&map, &input, ACTIONS[:])   // or replay_frame(&rep, clock.tick)
//       replay_record(&rep, f)
//       my_sim_step(&state, f, clock.dt)
//       sim_clock_tick(&clock)
//   }
// ============================================================================

Sim_Clock :: struct {
    dt:        f64, // seconds per tick
    acc:       f64,
    tick:      u64, // ticks completed
    max_steps: int, // per advance; the rest of a long hitch is dropped (no spiral of death)
    dropped:   f64, // seconds dropped that way
}

sim_clock_make :: proc "contextless" (hz: int = 60, max_steps: int = 8) -> Sim_Clock {
    return {dt = 1 / f64(max(hz, 1)), max_steps = max(max_steps, 1)}
}

// Adds real time; returns how many ticks to run now.
sim_clock_advance :: proc "contextless" (c: ^Sim_Clock, frame_dt: f64) -> int {
    c.acc += max(frame_dt, 0)
    n := int(c.acc / c.dt)
    if n > c.max_steps {
        c.dropped += f64(n - c.max_steps) * c.dt
        c.acc -= f64(n - c.max_steps) * c.dt
        n = c.max_steps
    }
    c.acc -= f64(n) * c.dt
    return n
}

sim_clock_tick :: proc "contextless" (c: ^Sim_Clock) { c.tick += 1 }

// Fraction of a tick since the last completed one (render interpolation).
sim_clock_alpha :: proc "contextless" (c: ^Sim_Clock) -> f32 { return f32(c.acc / c.dt) }

// One tick of input: up to 32 digital actions and 4 analog axes quantised to
// 1/32767 (exactly reproducible, unlike raw floats from a device).
Input_Frame :: struct {
    buttons: u32,
    axes:    [4]i16,
}

input_frame_set_axis :: proc "contextless" (f: ^Input_Frame, i: int, v: f32) {
    f.axes[i] = i16(min(max(v, -1), 1) * 32767)
}

input_frame_axis :: proc "contextless" (f: Input_Frame, i: int) -> f32 { return f32(f.axes[i]) / 32767 }
input_frame_button :: proc "contextless" (f: Input_Frame, bit: uint) -> bool { return f.buttons & (1 << bit) != 0 }

// Pressed this tick (was up the tick before): edge detection on frames, so a
// replay sees exactly the presses the live run saw.
input_frame_pressed :: proc "contextless" (cur, prev: Input_Frame, bit: uint) -> bool {
    return cur.buttons & (1 << bit) != 0 && prev.buttons & (1 << bit) == 0
}

Replay_Checkpoint :: struct {
    tick: u64,
    hash: u64,
}

Replay :: struct {
    seed:        u64, // the Rng master seed the run started from
    hz:          u32,
    frames:      [dynamic]Input_Frame, // frames[i] = input of tick i
    checkpoints: [dynamic]Replay_Checkpoint,
}

REPLAY_MAGIC :: 0x4c50_5256 // "VRPL"
REPLAY_VERSION :: 1

replay_destroy :: proc(r: ^Replay) {
    delete(r.frames)
    delete(r.checkpoints)
    r.frames = nil
    r.checkpoints = nil
}

replay_record :: proc(r: ^Replay, f: Input_Frame) { append(&r.frames, f) }

// Input of `tick` (past the end: no input).
replay_frame :: proc "contextless" (r: ^Replay, tick: u64) -> Input_Frame {
    return tick < u64(len(r.frames)) ? r.frames[tick] : {}
}

replay_checkpoint :: proc(r: ^Replay, tick, state_hash: u64) {
    append(&r.checkpoints, Replay_Checkpoint{tick, state_hash})
}

// During playback: false if the recorded run had a checkpoint at `tick` with
// a different hash (the first false is the first divergent checkpoint).
replay_verify :: proc "contextless" (r: ^Replay, tick, state_hash: u64) -> bool {
    for c in r.checkpoints {
        if c.tick == tick { return c.hash == state_hash }
    }
    return true
}

// Runs of identical frames are stored once with a repeat count; a typical
// minute of play is a few hundred bytes.
replay_save :: proc(r: ^Replay, allocator := context.allocator) -> []u8 {
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    ser_write_u64(&w, r.seed)
    ser_write_u32(&w, r.hz)
    ser_write_uvar(&w, u64(len(r.frames)))
    i := 0
    for i < len(r.frames) {
        j := i + 1
        for j < len(r.frames) && r.frames[j] == r.frames[i] { j += 1 }
        ser_write_uvar(&w, u64(j - i))
        ser_write_uvar(&w, u64(r.frames[i].buttons))
        for a in r.frames[i].axes { ser_write_u16(&w, transmute(u16)a) }
        i = j
    }
    ser_write_uvar(&w, u64(len(r.checkpoints)))
    for c in r.checkpoints {
        ser_write_uvar(&w, c.tick)
        ser_write_u64(&w, c.hash)
    }
    return ser_container_pack(REPLAY_MAGIC, REPLAY_VERSION, w.buf[:], allocator)
}

replay_load :: proc(blob: []u8, r: ^Replay) -> bool {
    payload, version, err := ser_container_open(blob, REPLAY_MAGIC)
    if err != .None || version != REPLAY_VERSION { return false }
    rd := ser_reader(payload)
    r.seed = ser_read_u64(&rd)
    r.hz = ser_read_u32(&rd)
    n := ser_read_uvar(&rd)
    if rd.err || n > u64(len(payload)) * 1 << 20 { return false }
    clear(&r.frames)
    for u64(len(r.frames)) < n {
        count := ser_read_uvar(&rd)
        f: Input_Frame
        f.buttons = u32(ser_read_uvar(&rd))
        for &a in f.axes { a = transmute(i16)ser_read_u16(&rd) }
        if rd.err || count == 0 || u64(len(r.frames)) + count > n { return false }
        for _ in 0 ..< count { append(&r.frames, f) }
    }
    nc := ser_read_uvar(&rd)
    if rd.err || nc > u64(len(payload)) { return false }
    clear(&r.checkpoints)
    for _ in 0 ..< nc {
        tick := ser_read_uvar(&rd)
        h := ser_read_u64(&rd)
        append(&r.checkpoints, Replay_Checkpoint{tick, h})
    }
    return !rd.err
}
