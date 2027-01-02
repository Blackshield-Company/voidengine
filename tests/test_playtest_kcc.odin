package voidengine_test

// E-7 on the real on-foot controller: record a capsule run over steps, a
// wall and jumps, annotate, and replay the clip from its snapshot through
// r3d_kcc_step. The end state must match bit for bit, and a changed input
// must not.

import "core:testing"
import engine "../src/core"

@(private="file")
Sim :: struct { k: engine.R3D_Kcc, w: ^engine.R3D_Collision_World, prev_buttons: u32 }

@(private="file")
sim_step :: proc(user: rawptr, f: engine.Input_Frame) {
    s := (^Sim)(user)
    if f.buttons & 2 != 0 && s.prev_buttons & 2 == 0 { engine.r3d_kcc_request_jump(&s.k) }
    s.prev_buttons = u32(f.buttons)
    move := [2]f32{engine.input_frame_axis(f, 0), engine.input_frame_axis(f, 1)}
    engine.r3d_kcc_step(&s.k, s.w, engine.r3d_kcc_wish(&s.k, move, f.buttons & 1 != 0, 0), 1.0 / 60)
}

@(private="file")
sim_save :: proc(s: ^Sim) -> []u8 {
    w: engine.Ser_Writer
    engine.r3d_kcc_write_state(&w, &s.k)
    engine.ser_write_u32(&w, s.prev_buttons)
    return w.buf[:]
}

@(private="file")
sim_restore :: proc(user: rawptr, b: []u8) {
    s := (^Sim)(user)
    r := engine.ser_reader(b)
    engine.r3d_kcc_read_state(&r, &s.k)
    s.prev_buttons = engine.ser_read_u32(&r)
}

@(private="file")
sim_hash :: proc(user: rawptr) -> u64 {
    b := sim_save((^Sim)(user))
    defer delete(b)
    return engine.ser_hash(b)
}

@(private="file")
course_input :: proc(t: u64) -> engine.Input_Frame {
    f: engine.Input_Frame
    // run east for 3 s, strafe, back west at a run into the wall, repeat; jump every 1.5 s
    phase := int(t / 180) % 4
    switch phase {
    case 0: engine.input_frame_set_axis(&f, 0, 1); f.buttons |= 1
    case 1: engine.input_frame_set_axis(&f, 1, 0.7); engine.input_frame_set_axis(&f, 0, 0.4)
    case 2: engine.input_frame_set_axis(&f, 0, -1); f.buttons |= 1
    case 3: engine.input_frame_set_axis(&f, 1, -0.7); f.buttons |= 1
    }
    if t % 90 < 4 { f.buttons |= 2 }
    return f
}

@(private="file")
box :: proc(out: ^[dynamic]engine.R3D_Tri, lo, hi: [3]f32) {
    c := [8][3]f32{{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z},
                   {lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z}}
    faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {3, 7, 6, 2}, {0, 1, 5, 4}}
    for q in faces {
        append(out, engine.r3d_tri_make(c[q[0]], c[q[1]], c[q[2]], 3), engine.r3d_tri_make(c[q[0]], c[q[2]], c[q[3]], 3))
    }
}

@(test)
test_playtest_kcc_clip_replays :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    tris: [dynamic]engine.R3D_Tri
    box(&tris, {-40, -1, -20}, {40, 0, 20})
    for i in 0 ..< 4 { x := f32(i) * 1.2; box(&tris, {2 + x, 0, -3}, {3.2 + x, 0.3 * f32(i + 1), 3}) } // a stair east
    box(&tris, {-2, 0, -20}, {-1, 3, 20})                                                            // a wall west
    box(&tris, {6, 0, 6}, {10, 0.25, 10})                                                             // a low platform
    engine.r3d_world_add_mesh(&w, tris)

    s := Sim{k = engine.r3d_kcc_default(), w = &w}
    engine.r3d_kcc_place(&s.k, &w, {0, 0.5, 0})
    rec: engine.Playtest_Recorder
    engine.playtest_init(&rec, 600, 60)
    defer engine.playtest_destroy(&rec)
    END :: u64(2000)
    for tick in u64(0) ..< END {
        if engine.playtest_snapshot_due(&rec, tick) { b := sim_save(&s); engine.playtest_snapshot(&rec, tick, b); delete(b) }
        f := course_input(tick)
        engine.playtest_input(&rec, tick, f)
        jumps, steps := s.k.jumps, s.k.steps_up
        sim_step(&s, f)
        if s.k.jumps != jumps { engine.playtest_event(&rec, tick, "jump", on_screen = true, in_earshot = true) }
        if s.k.steps_up != steps { engine.playtest_event(&rec, tick, "step_up", on_screen = true) }
    }
    // the run really exercised the controller
    testing.expectf(t, s.k.jumps >= 10 && s.k.steps_up >= 1 && s.k.wall_hits >= 1,
        "jumps %d steps_up %d wall_hits %d", s.k.jumps, s.k.steps_up, s.k.wall_hits)
    end_hash := sim_hash(&s)
    clip, ok := engine.playtest_annotate(&rec, END, end_hash, "stair landing pops", s.k.pos)
    testing.expect(t, ok)
    defer engine.playtest_clip_destroy(&clip)
    testing.expect(t, clip.start_tick < END && len(clip.inputs) == int(END - clip.start_tick))

    // replay into a fresh controller from the clip's snapshot
    r := Sim{k = engine.r3d_kcc_default(), w = &w}
    testing.expect(t, engine.playtest_clip_verify(&clip, &r, sim_restore, sim_step, sim_hash))
    testing.expect(t, r.k.pos == s.k.pos && r.k.vel == s.k.vel)

    // and from a save/load round trip
    blob := engine.playtest_clip_save(&clip)
    defer delete(blob)
    back, lok := engine.playtest_clip_load(blob)
    testing.expect(t, lok)
    defer engine.playtest_clip_destroy(&back)
    r2 := Sim{k = engine.r3d_kcc_default(), w = &w}
    testing.expect(t, engine.playtest_clip_verify(&back, &r2, sim_restore, sim_step, sim_hash))

    // a different stick value mid-clip must change the end state
    mid := len(back.inputs) / 2
    engine.input_frame_set_axis(&back.inputs[mid], 0, -1)
    engine.input_frame_set_axis(&back.inputs[mid], 1, 1)
    r3 := Sim{k = engine.r3d_kcc_default(), w = &w}
    testing.expect(t, !engine.playtest_clip_verify(&back, &r3, sim_restore, sim_step, sim_hash))
}
