package voidengine_test

import "core:testing"
import engine "../src/core"

// A tiny deterministic sim: a body pushed by the input axes, jumping on
// button 0, with a xorshift state so drift anywhere shows in the hash.
@(private="file")
Toy :: struct { x, y, vx, vy: f32, seed: u32, jumps: u32 }

@(private="file")
toy_step :: proc(user: rawptr, f: engine.Input_Frame) {
    s := (^Toy)(user)
    s.seed ~= s.seed << 13; s.seed ~= s.seed >> 17; s.seed ~= s.seed << 5
    s.vx = s.vx * 0.9 + engine.input_frame_axis(f, 0) * 0.5 + f32(s.seed & 7) * 0.001
    if engine.input_frame_button(f, 0) && s.y <= 0 { s.vy = 4; s.jumps += 1 }
    s.vy -= 9.8 / 60
    s.x += s.vx / 60
    s.y = max(s.y + s.vy / 60, 0)
}

@(private="file")
toy_save :: proc(s: ^Toy) -> []u8 {
    w: engine.Ser_Writer
    engine.ser_write_f32(&w, s.x); engine.ser_write_f32(&w, s.y)
    engine.ser_write_f32(&w, s.vx); engine.ser_write_f32(&w, s.vy)
    engine.ser_write_u32(&w, s.seed); engine.ser_write_u32(&w, s.jumps)
    return w.buf[:]
}

@(private="file")
toy_restore :: proc(user: rawptr, b: []u8) {
    s := (^Toy)(user)
    r := engine.ser_reader(b)
    s.x = engine.ser_read_f32(&r); s.y = engine.ser_read_f32(&r)
    s.vx = engine.ser_read_f32(&r); s.vy = engine.ser_read_f32(&r)
    s.seed = engine.ser_read_u32(&r); s.jumps = engine.ser_read_u32(&r)
}

@(private="file")
toy_hash :: proc(user: rawptr) -> u64 {
    b := toy_save((^Toy)(user))
    defer delete(b)
    return engine.ser_hash(b)
}

@(private="file")
toy_input :: proc(t: u64) -> engine.Input_Frame {
    f: engine.Input_Frame
    engine.input_frame_set_axis(&f, 0, f32(int(t / 37) % 3 - 1))
    if t % 45 < 3 { f.buttons |= 1 }
    return f
}

@(test)
test_playtest_clip_replays_bit_for_bit :: proc(t: ^testing.T) {
    rec: engine.Playtest_Recorder
    engine.playtest_init(&rec, 600, 60)
    defer engine.playtest_destroy(&rec)
    s := Toy{seed = 0x9e3779b9}
    clip: engine.Playtest_Clip
    got := false
    for tick in u64(0) ..< 1500 {
        if engine.playtest_snapshot_due(&rec, tick) {
            b := toy_save(&s); engine.playtest_snapshot(&rec, tick, b); delete(b)
        }
        f := toy_input(tick)
        engine.playtest_input(&rec, tick, f)
        jumps := s.jumps
        toy_step(&s, f)
        if s.jumps != jumps { engine.playtest_event(&rec, tick, "jump", on_screen = true) }
    }
    clip, got = engine.playtest_annotate(&rec, 1500, toy_hash(&s), "landing felt floaty", {1, 2, 3})
    testing.expect(t, got)
    defer engine.playtest_clip_destroy(&clip)
    // the newest snapshot with a full input run: 1440, ~1 s before the note
    testing.expect_value(t, clip.start_tick, 1440)
    testing.expect_value(t, len(clip.inputs), 60)
    for e in clip.events { testing.expect(t, e.tick >= 1440 && e.tick <= 1500 && e.name == "jump" && e.on_screen) }
    // restore + replay reproduces the annotated state exactly
    r := Toy{}
    testing.expect(t, engine.playtest_clip_verify(&clip, &r, toy_restore, toy_step, toy_hash))
    // ...and survives a save/load round trip
    blob := engine.playtest_clip_save(&clip)
    defer delete(blob)
    back, ok := engine.playtest_clip_load(blob)
    testing.expect(t, ok)
    defer engine.playtest_clip_destroy(&back)
    testing.expect_value(t, back.note, "landing felt floaty")
    testing.expect_value(t, back.point, [3]f32{1, 2, 3})
    testing.expect_value(t, len(back.events), len(clip.events))
    r2 := Toy{}
    testing.expect(t, engine.playtest_clip_verify(&back, &r2, toy_restore, toy_step, toy_hash))
    // A checksummed container with an unsupported layout version is refused.
    newer := make([]u8, len(blob))
    defer delete(newer)
    copy(newer, blob)
    newer[4] += 1
    _, version_ok := engine.playtest_clip_load(newer)
    testing.expect(t, !version_ok)
    // a single changed input breaks the match (the check has teeth)
    back.inputs[10].axes[0] += 5000
    r3 := Toy{}
    testing.expect(t, !engine.playtest_clip_verify(&back, &r3, toy_restore, toy_step, toy_hash))
    // a corrupted blob is refused
    blob[len(blob) / 2] ~= 0xff
    _, ok2 := engine.playtest_clip_load(blob)
    testing.expect(t, !ok2)
    // older than the window: no snapshot covers it
    _, old := engine.playtest_annotate(&rec, 700, 0, "too old")
    testing.expect(t, !old)
    // the rings stay bounded
    testing.expect(t, len(rec.snapshots) <= 600 / 60 + 2)
}
