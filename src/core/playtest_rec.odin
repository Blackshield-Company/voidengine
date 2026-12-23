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
//
// playtest_run.odin drives all of this for a game (snapshot when due, record,
// step, trace, hash) and replays clips with a per-tick check; playtest_trace.odin
// fills the event trace. Use those; the calls here are the parts they stand on.
// ============================================================================

import "core:strings"

PLAYTEST_CLIP_MAGIC :: u32(0x4c435450) // "PTCL"
PLAYTEST_CLIP_VERSION :: u32(2) // 2: event kinds, subjects and places, commands, per-tick hashes

Playtest_Event :: struct {
    tick:       u64,
    name:       string, // owned by the recorder ring / the clip
    on_screen:  bool,
    in_earshot: bool,
    // filled by playtest_trace (playtest_trace.odin)
    kind:       Playtest_Event_Kind,
    subject:    string, // what it happened to: "cellar/slimes", "trigger:0 body:3" (owned like name)
    has_pos:    bool,   // false: it has no place in the world (a quest step)
    pos:        [3]f32,
    gain:       f32,    // how loud a sound from there is at the listener, 0..1
}

Playtest_Event_Kind :: enum u8 { Note, Trigger, Quest, Script, Sound, Anim, Contact }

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
    commands:       [][]u8, // ring next to inputs: the tick's command blob (nil: none), owned
    hashes:         []u64,  // ring: the state hash after the tick (playtest_hash)
    hashed:         []bool,
    view:           Playtest_View, // what the player sees and hears now (playtest_trace.odin)
}

Playtest_Clip :: struct {
    start_tick: u64, // the snapshot's tick: inputs[0] is applied at it
    end_tick:   u64, // tick the annotation was made at (after stepping end_tick - 1)
    end_hash:   u64, // the game's state hash at end_tick (0: not known, playtest_replay then does not compare it)
    snapshot:   []u8,
    inputs:     [dynamic]Input_Frame,
    events:     [dynamic]Playtest_Event,
    note:       string,
    point:      [3]f32,
    commands:   [dynamic][]u8, // commands[i] goes with inputs[i] (nil: none; empty: no tick had any)
    hashes:     [dynamic]u64,  // hashes[i]: the state after inputs[i], 0 where it was not hashed (empty: nowhere)
}

playtest_init :: proc(r: ^Playtest_Recorder, window_ticks := 600, snapshot_every := 60) {
    r.window = max(window_ticks, 1)
    r.snapshot_every = max(snapshot_every, 1)
    r.inputs = make([]Input_Frame, r.window)
    r.input_tick = make([]u64, r.window)
    r.commands = make([][]u8, r.window)
    r.hashes = make([]u64, r.window)
    r.hashed = make([]bool, r.window)
}

playtest_destroy :: proc(r: ^Playtest_Recorder) {
    playtest_forget(r)
    delete(r.inputs)
    delete(r.input_tick)
    delete(r.commands)
    delete(r.hashes)
    delete(r.hashed)
    delete(r.snapshots)
    delete(r.events)
    r^ = {}
}

// Drop everything recorded so far (the state jumped: a save was loaded, a new
// round began). The next tick is due a snapshot, so recording goes on.
playtest_forget :: proc(r: ^Playtest_Recorder) {
    for s in r.snapshots { delete(s.data) }
    clear(&r.snapshots)
    for e in r.events { event_destroy(e) }
    clear(&r.events)
    for &c in r.commands { delete(c); c = nil }
    for &t in r.input_tick { t = 0 }
    for &h in r.hashed { h = false }
}

@(private="file")
event_destroy :: proc(e: Playtest_Event) { delete(e.name); delete(e.subject) }

@(private="file")
event_clone :: proc(e: Playtest_Event) -> Playtest_Event {
    c := e
    c.name, c.subject = strings.clone(e.name), strings.clone(e.subject)
    return c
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
    delete(r.commands[slot])
    r.commands[slot] = nil
    r.hashed[slot] = false
}

// The tick's commands (one blob, copied): whatever changes the simulation
// besides the Input_Frame. Call after playtest_input for the same tick.
playtest_commands :: proc(r: ^Playtest_Recorder, tick: u64, blob: []u8) {
    slot := int(tick % u64(r.window))
    if len(blob) == 0 || r.input_tick[slot] != tick + 1 { return }
    delete(r.commands[slot])
    r.commands[slot] = make([]u8, len(blob))
    copy(r.commands[slot], blob)
}

// The state's hash after stepping `tick`: lets a replay name the first tick
// that went another way. Call after playtest_input for the same tick.
playtest_hash :: proc(r: ^Playtest_Recorder, tick, state_hash: u64) {
    slot := int(tick % u64(r.window))
    if r.input_tick[slot] != tick + 1 { return }
    r.hashes[slot] = state_hash
    r.hashed[slot] = true
}

playtest_event :: proc(r: ^Playtest_Recorder, tick: u64, name: string, on_screen := false, in_earshot := false) {
    playtest_event_add(r, {tick = tick, name = name, on_screen = on_screen, in_earshot = in_earshot})
}

// Append an event with every field set (its strings are copied).
playtest_event_add :: proc(r: ^Playtest_Recorder, e: Playtest_Event) {
    append(&r.events, event_clone(e))
    lo := e.tick > u64(r.window) ? e.tick - u64(r.window) : 0
    old := 0
    for old < len(r.events) && r.events[old].tick < lo { event_destroy(r.events[old]); old += 1 }
    if old > 0 { remove_range(&r.events, 0, old) }
}

// Cut a clip ending at `end_tick` (state hash `end_hash` there): the newest
// snapshot that still has every input from it to end_tick, its inputs, the
// events in range. ok = false when no snapshot covers it. min_ticks asks for a
// longer clip: the newest snapshot at least that far back, or the oldest one
// that still has its inputs.
playtest_annotate :: proc(r: ^Playtest_Recorder, end_tick, end_hash: u64, note: string, point: [3]f32 = {}, min_ticks := 0) -> (clip: Playtest_Clip, ok: bool) {
    has_input :: proc(r: ^Playtest_Recorder, t: u64) -> bool {
        return r.input_tick[int(t % u64(r.window))] == t + 1
    }
    pick := -1
    checked := end_tick // inputs from here to end_tick are all there
    search: for i := len(r.snapshots) - 1; i >= 0; i -= 1 {
        s := r.snapshots[i]
        if s.tick > end_tick { continue }
        if end_tick - s.tick > u64(r.window) { break }
        for checked > s.tick {
            if !has_input(r, checked - 1) { break search }
            checked -= 1
        }
        pick = i
        if end_tick - s.tick >= u64(max(min_ticks, 0)) { break }
    }
    if pick < 0 { return }
    s := r.snapshots[pick]
    clip.start_tick = s.tick
    clip.end_tick = end_tick
    clip.end_hash = end_hash
    clip.snapshot = make([]u8, len(s.data))
    copy(clip.snapshot, s.data)
    any_command, any_hashed := false, false
    for t := s.tick; t < end_tick; t += 1 {
        slot := int(t % u64(r.window))
        append(&clip.inputs, r.inputs[slot])
        any_command ||= r.commands[slot] != nil
        any_hashed ||= r.hashed[slot]
    }
    for t := s.tick; t < end_tick; t += 1 {
        slot := int(t % u64(r.window))
        if any_command {
            c: []u8
            if len(r.commands[slot]) > 0 { c = make([]u8, len(r.commands[slot])); copy(c, r.commands[slot]) }
            append(&clip.commands, c)
        }
        if any_hashed { append(&clip.hashes, r.hashed[slot] ? r.hashes[slot] : 0) }
    }
    for e in r.events {
        if e.tick >= s.tick && e.tick <= end_tick { append(&clip.events, event_clone(e)) }
    }
    clip.note = strings.clone(note)
    clip.point = point
    return clip, true
}

playtest_clip_destroy :: proc(c: ^Playtest_Clip) {
    delete(c.snapshot)
    delete(c.inputs)
    for e in c.events { event_destroy(e) }
    delete(c.events)
    delete(c.note)
    for b in c.commands { delete(b) }
    delete(c.commands)
    delete(c.hashes)
    c^ = {}
}

// Replay a clip through the game's own restore/step/hash and compare. For
// clips of inputs alone and a known end_hash: one with commands fails here (use
// playtest_replay).
playtest_clip_verify :: proc(c: ^Playtest_Clip, user: rawptr,
                             restore: proc(user: rawptr, snapshot: []u8),
                             step: proc(user: rawptr, f: Input_Frame),
                             hash: proc(user: rawptr) -> u64) -> bool {
    if len(c.commands) > 0 { return false }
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
    // version 2: after everything version 1 had
    for e in c.events {
        ser_write_u8(&w, u8(e.kind))
        ser_write_string(&w, e.subject)
        ser_write_bool(&w, e.has_pos)
        for v in e.pos { ser_write_f32(&w, v) }
        ser_write_f32(&w, e.gain)
    }
    ser_write_uvar(&w, u64(len(c.commands)))
    for b in c.commands { ser_write_bytes(&w, b) }
    ser_write_uvar(&w, u64(len(c.hashes)))
    for h in c.hashes { ser_write_u64(&w, h) }
    return ser_container_pack(PLAYTEST_CLIP_MAGIC, PLAYTEST_CLIP_VERSION, w.buf[:], allocator)
}

playtest_clip_load :: proc(blob: []u8) -> (c: Playtest_Clip, ok: bool) {
    payload, version, err := ser_container_open(blob, PLAYTEST_CLIP_MAGIC)
    if err != .None || version > PLAYTEST_CLIP_VERSION { return }
    rd := ser_reader(payload)
    c.start_tick = ser_read_u64(&rd)
    c.end_tick = ser_read_u64(&rd)
    c.end_hash = ser_read_u64(&rd)
    snap := ser_read_bytes(&rd)
    c.snapshot = make([]u8, len(snap))
    copy(c.snapshot, snap)
    // a count the rest of the file cannot hold is refused before anything is
    // allocated for it, and the loops stop where the data does
    INPUT_BYTES :: 12
    EVENT_BYTES :: 10 // tick, an empty name, flags
    left :: proc(rd: ^Ser_Reader) -> int { return len(rd.data) - rd.pos }
    n := int(ser_read_u32(&rd))
    if rd.err || n > left(&rd) / INPUT_BYTES { playtest_clip_destroy(&c); return }
    for _ in 0 ..< n {
        f: Input_Frame
        f.buttons = ser_read_u32(&rd)
        for &a in f.axes { a = i16(ser_read_u16(&rd)) }
        append(&c.inputs, f)
    }
    m := int(ser_read_u32(&rd))
    if rd.err || m > left(&rd) / EVENT_BYTES { playtest_clip_destroy(&c); return }
    for _ in 0 ..< m {
        e: Playtest_Event
        e.tick = ser_read_u64(&rd)
        e.name = strings.clone(ser_read_string(&rd))
        fl := ser_read_u8(&rd)
        e.on_screen = fl & 1 != 0
        e.in_earshot = fl & 2 != 0
        append(&c.events, e)
        if rd.err { playtest_clip_destroy(&c); return }
    }
    c.note = strings.clone(ser_read_string(&rd))
    for k in 0 ..< 3 { c.point[k] = ser_read_f32(&rd) }
    if version >= 2 {
        for &e in c.events {
            e.kind = Playtest_Event_Kind(min(ser_read_u8(&rd), u8(max(Playtest_Event_Kind))))
            e.subject = strings.clone(ser_read_string(&rd))
            e.has_pos = ser_read_bool(&rd)
            for &v in e.pos { v = ser_read_f32(&rd) }
            e.gain = ser_read_f32(&rd)
            if rd.err { playtest_clip_destroy(&c); return }
        }
        nc := ser_read_uvar(&rd)
        if nc != 0 && nc != u64(len(c.inputs)) { rd.err = true }
        for _ in 0 ..< (rd.err ? 0 : nc) {
            b := ser_read_bytes(&rd)
            d: []u8
            if len(b) > 0 { d = make([]u8, len(b)); copy(d, b) }
            append(&c.commands, d)
            if rd.err { playtest_clip_destroy(&c); return }
        }
        nh := ser_read_uvar(&rd)
        if nh != 0 && (nh != u64(len(c.inputs)) || nh > u64(left(&rd) / 8)) { rd.err = true }
        for _ in 0 ..< (rd.err ? 0 : nh) { append(&c.hashes, ser_read_u64(&rd)) }
    }
    if rd.err { playtest_clip_destroy(&c); return }
    return c, true
}
