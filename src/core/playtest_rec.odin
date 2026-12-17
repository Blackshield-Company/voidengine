package voidengine

// ============================================================================
// Playtest recorder (E-7 foundation): keeps the last few seconds of a
// deterministic session so a playtester's annotation ("this jump felt
// wrong", at a point in the world) carries a clip that restores and replays
// those seconds bit-for-bit.
//
//   rec: Playtest_Recorder
//   playtest_init(&rec, window_ticks = 600, snapshot_every = 60)
//   every tick, BEFORE stepping:
//       if playtest_snapshot_due(&rec, tick) { playtest_snapshot(&rec, tick, my_serialise(&state)) }
//       playtest_input(&rec, tick, frame)
//       my_step(&state, frame)
//       playtest_event(&rec, tick, "landed", on_screen = true)    // optional trace
//   on annotate:
//       clip := playtest_annotate(&rec, tick_after_step, my_hash(&state), "felt floaty", point)
//   later (editor, bug report):
//       state := my_deserialise(clip.snapshot)
//       for f in clip.inputs { my_step(&state, f) }
//       assert(my_hash(&state) == clip.end_hash)                 // or playtest_clip_verify
//
// Snapshots are opaque bytes from the game (serialize.odin). Inputs, events
// and snapshots live in rings sized for the window; a clip copies what it
// needs, so it outlives the recorder. Clips serialise with
// playtest_clip_save / playtest_clip_load (checksummed container).
// ============================================================================

import "core:strings"

PLAYTEST_CLIP_MAGIC :: u32(0x4c435450) // "PTCL"
PLAYTEST_CLIP_VERSION :: u32(1)

Playtest_Event :: struct {
    tick:       u64,
    name:       string, // owned by the recorder ring / the clip
    on_screen:  bool,
    in_earshot: bool,
}

@(private="file")
Playtest_Snapshot :: struct { tick: u64, data: []u8 }

Playtest_Recorder :: struct {
    window:         int, // ticks kept (inputs, events)
    snapshot_every: int,
    inputs:         []Input_Frame, // ring by tick % window
    input_tick:     []u64,         // which tick each slot holds (+1; 0 = empty)
    snapshots:      [dynamic]Playtest_Snapshot, // oldest first; trimmed to the window
    events:         [dynamic]Playtest_Event,    // oldest first; trimmed to the window
    last_tick:      u64,
}

Playtest_Clip :: struct {
    start_tick: u64, // the snapshot's tick: inputs[0] is applied at it
    end_tick:   u64, // tick the annotation was made at (after stepping end_tick - 1)
    end_hash:   u64, // the game's state hash at end_tick
    snapshot:   []u8,
    inputs:     [dynamic]Input_Frame,
    events:     [dynamic]Playtest_Event,
    note:       string,
    point:      [3]f32,
}

playtest_init :: proc(r: ^Playtest_Recorder, window_ticks := 600, snapshot_every := 60) {
    r.window = max(window_ticks, 1)
    r.snapshot_every = max(snapshot_every, 1)
    r.inputs = make([]Input_Frame, r.window)
    r.input_tick = make([]u64, r.window)
}

playtest_destroy :: proc(r: ^Playtest_Recorder) {
    delete(r.inputs)
    delete(r.input_tick)
    for s in r.snapshots { delete(s.data) }
    delete(r.snapshots)
    for e in r.events { delete(e.name) }
    delete(r.events)
    r^ = {}
}

playtest_snapshot_due :: proc(r: ^Playtest_Recorder, tick: u64) -> bool {
    return len(r.snapshots) == 0 || tick % u64(r.snapshot_every) == 0
}

// Keep a copy of the state as it is at the start of `tick`.
playtest_snapshot :: proc(r: ^Playtest_Recorder, tick: u64, state: []u8) {
    d := make([]u8, len(state))
    copy(d, state)
    append(&r.snapshots, Playtest_Snapshot{tick, d})
    // keep one snapshot at or before the window start so a full-window clip
    // always has a starting point
    lo := tick > u64(r.window) ? tick - u64(r.window) : 0
    for len(r.snapshots) >= 2 && r.snapshots[1].tick <= lo {
        delete(r.snapshots[0].data)
        ordered_remove(&r.snapshots, 0)
    }
}

playtest_input :: proc(r: ^Playtest_Recorder, tick: u64, f: Input_Frame) {
    slot := int(tick % u64(r.window))
    r.inputs[slot] = f
    r.input_tick[slot] = tick + 1
    r.last_tick = tick
}

playtest_event :: proc(r: ^Playtest_Recorder, tick: u64, name: string, on_screen := false, in_earshot := false) {
    append(&r.events, Playtest_Event{tick, strings.clone(name), on_screen, in_earshot})
    lo := tick > u64(r.window) ? tick - u64(r.window) : 0
    for len(r.events) > 0 && r.events[0].tick < lo {
        delete(r.events[0].name)
        ordered_remove(&r.events, 0)
    }
}

// Cut a clip ending at `end_tick` (state hash `end_hash` there): the newest
// snapshot that still has every input from it to end_tick, its inputs, the
// events in range. ok = false when no snapshot covers it.
playtest_annotate :: proc(r: ^Playtest_Recorder, end_tick, end_hash: u64, note: string, point: [3]f32 = {}) -> (clip: Playtest_Clip, ok: bool) {
    has_input :: proc(r: ^Playtest_Recorder, t: u64) -> bool {
        return r.input_tick[int(t % u64(r.window))] == t + 1
    }
    for i := len(r.snapshots) - 1; i >= 0; i -= 1 {
        s := r.snapshots[i]
        if s.tick > end_tick { continue }
        if end_tick - s.tick > u64(r.window) { break }
        complete := true
        for t := s.tick; t < end_tick; t += 1 {
            if !has_input(r, t) { complete = false; break }
        }
        if !complete { continue }
        clip.start_tick = s.tick
        clip.end_tick = end_tick
        clip.end_hash = end_hash
        clip.snapshot = make([]u8, len(s.data))
        copy(clip.snapshot, s.data)
        for t := s.tick; t < end_tick; t += 1 { append(&clip.inputs, r.inputs[int(t % u64(r.window))]) }
        for e in r.events {
            if e.tick >= s.tick && e.tick <= end_tick {
                append(&clip.events, Playtest_Event{e.tick, strings.clone(e.name), e.on_screen, e.in_earshot})
            }
        }
        clip.note = strings.clone(note)
        clip.point = point
        return clip, true
    }
    return
}

playtest_clip_destroy :: proc(c: ^Playtest_Clip) {
    delete(c.snapshot)
    delete(c.inputs)
    for e in c.events { delete(e.name) }
    delete(c.events)
    delete(c.note)
    c^ = {}
}

// Replay a clip through the game's own restore/step/hash and compare.
playtest_clip_verify :: proc(c: ^Playtest_Clip, user: rawptr,
                             restore: proc(user: rawptr, snapshot: []u8),
                             step: proc(user: rawptr, f: Input_Frame),
                             hash: proc(user: rawptr) -> u64) -> bool {
    restore(user, c.snapshot)
    for f in c.inputs { step(user, f) }
    return hash(user) == c.end_hash
}

playtest_clip_save :: proc(c: ^Playtest_Clip, allocator := context.allocator) -> []u8 {
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    ser_write_u64(&w, c.start_tick)
    ser_write_u64(&w, c.end_tick)
    ser_write_u64(&w, c.end_hash)
    ser_write_bytes(&w, c.snapshot)
    ser_write_u32(&w, u32(len(c.inputs)))
    for f in c.inputs {
        ser_write_u32(&w, f.buttons)
        for a in f.axes { ser_write_u16(&w, u16(a)) }
    }
    ser_write_u32(&w, u32(len(c.events)))
    for e in c.events {
        ser_write_u64(&w, e.tick)
        ser_write_string(&w, e.name)
        ser_write_u8(&w, u8(e.on_screen) | u8(e.in_earshot) << 1)
    }
    ser_write_string(&w, c.note)
    for k in 0 ..< 3 { ser_write_f32(&w, c.point[k]) }
    return ser_container_pack(PLAYTEST_CLIP_MAGIC, PLAYTEST_CLIP_VERSION, w.buf[:], allocator)
}

playtest_clip_load :: proc(blob: []u8) -> (c: Playtest_Clip, ok: bool) {
    payload, version, err := ser_container_open(blob, PLAYTEST_CLIP_MAGIC)
    if err != .None || version != PLAYTEST_CLIP_VERSION { return }
    rd := ser_reader(payload)
    c.start_tick = ser_read_u64(&rd)
    c.end_tick = ser_read_u64(&rd)
    c.end_hash = ser_read_u64(&rd)
    snap := ser_read_bytes(&rd)
    c.snapshot = make([]u8, len(snap))
    copy(c.snapshot, snap)
    n := int(ser_read_u32(&rd))
    if n > len(payload) { playtest_clip_destroy(&c); return }
    for _ in 0 ..< n {
        f: Input_Frame
        f.buttons = ser_read_u32(&rd)
        for &a in f.axes { a = i16(ser_read_u16(&rd)) }
        append(&c.inputs, f)
    }
    m := int(ser_read_u32(&rd))
    if m > len(payload) { playtest_clip_destroy(&c); return }
    for _ in 0 ..< m {
        e: Playtest_Event
        e.tick = ser_read_u64(&rd)
        e.name = strings.clone(ser_read_string(&rd))
        fl := ser_read_u8(&rd)
        e.on_screen = fl & 1 != 0
        e.in_earshot = fl & 2 != 0
        append(&c.events, e)
    }
    c.note = strings.clone(ser_read_string(&rd))
    for k in 0 ..< 3 { c.point[k] = ser_read_f32(&rd) }
    if rd.err { playtest_clip_destroy(&c); return }
    return c, true
}
