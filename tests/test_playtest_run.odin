package voidengine_test

// The playtest groundwork (docs/AI-PLAYTEST-PARTNER.md): state snapshots by
// type (state_snapshot.odin), the event trace (playtest_trace.odin) and the
// recorded, replayable run (playtest_run.odin), on a small power station: a
// ball rolls into the breaker, the quest step completes, and the generator
// starts far off. Crates, a hinged gate and a 2D world make the physics state
// real; the topdown starter's playtest_check does the same in a whole game.

import "core:testing"
import engine "../src/core"

@(private="file")
Mode :: enum u8 { Idle, Run }
@(private="file")
Order :: union { [2]f32, int }
@(private="file")
Mixed :: struct {
    flag:   bool,  // followed by padding
    x:      f64,
    mode:   Mode,
    bits:   bit_set[Mode; u8],
    lists:  [dynamic][dynamic]i16,
    order:  Order,
    per:    [Mode]f32,
    m:      matrix[3, 3]f32,
    fixed:  []u16,
    owner:  rawptr `state:"-"`,
}

@(private="file")
mixed_destroy :: proc(m: ^Mixed) { for l in m.lists { delete(l) }; delete(m.lists) }

@(test)
test_state_snapshot_round_trip :: proc(t: ^testing.T) {
    here: int
    a := Mixed{flag = true, x = 1.0 / 3, mode = .Run, bits = {.Run}, order = [2]f32{3, 4}, per = {.Idle = 1, .Run = 2}, m = 7, owner = &here}
    defer mixed_destroy(&a)
    fa, fb := [3]u16{1, 2, 3}, [3]u16{}
    a.fixed = fa[:]
    append(&a.lists, [dynamic]i16{}, [dynamic]i16{})
    append(&a.lists[0], 5, 6, 7)
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    testing.expect_value(t, engine.ser_write_state(&w, &a), "")

    // into a value that holds more, less and other things
    b := Mixed{order = 9, fixed = fb[:], owner = &fb}
    defer mixed_destroy(&b)
    append(&b.lists, [dynamic]i16{}, [dynamic]i16{}, [dynamic]i16{})
    append(&b.lists[2], 1, 2) // dropped with its memory
    r := engine.ser_reader(w.buf[:])
    testing.expect(t, engine.ser_read_state(&r, &b) && r.pos == len(w.buf))
    testing.expect(t, b.flag && b.x == a.x && b.mode == .Run && b.bits == {.Run} && b.order == a.order && b.per == a.per && b.m == a.m && fb == fa)
    testing.expect(t, len(b.lists) == 2 && len(b.lists[0]) == 3 && b.lists[0][2] == 7 && len(b.lists[1]) == 0)
    testing.expect(t, b.owner == &fb) // skipped: left as it was

    // the same state gives the same bytes whatever lies in the padding
    ([^]u8)(&b)[1] = 0xaa
    w2: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w2)
    engine.ser_write_state(&w2, &b)
    testing.expect_value(t, engine.ser_hash(w2.buf[:]), engine.ser_hash(w.buf[:]))

    // short data, another type, a slice of another length: refused
    for cut in ([]int{0, 7, 20, len(w.buf) - 1}) {
        c := Mixed{fixed = fb[:]}
        rc := engine.ser_reader(w.buf[:cut])
        testing.expect(t, !engine.ser_read_state(&rc, &c))
        mixed_destroy(&c)
    }
    other: struct { flag: bool, x: f32 }
    ro := engine.ser_reader(w.buf[:])
    testing.expect(t, !engine.ser_read_state(&ro, &other))
    short := Mixed{fixed = fb[:2]}
    defer mixed_destroy(&short)
    rs := engine.ser_reader(w.buf[:])
    testing.expect(t, !engine.ser_read_state(&rs, &short))

    // what cannot be captured is named, and nothing is written
    Bad :: struct { ok: int, list: [dynamic]struct { id: int, target: ^int } }
    bad: Bad // the list is empty: the type decides, not the values
    n := len(w.buf)
    err := engine.ser_write_state(&w, &bad)
    testing.expectf(t, err == "list[].target: a pointer", "%q", err)
    testing.expect_value(t, len(w.buf), n)
}

@(test)
test_playtest_view_flags :: proc(t: ^testing.T) {
    r: engine.Playtest_Recorder
    engine.playtest_init(&r, 60, 60)
    defer engine.playtest_destroy(&r)
    // no view: nothing seen or heard
    engine.playtest_trace(&r, .Script, "a", "", {0, 0, 0})
    // 3D: ahead, behind, ahead behind a wall, ahead out of earshot
    cam := engine.R3D_Camera{fov_y = 1, near_z = 0.1, far_z = 500}
    wall := [1][2][3]f32{{{4, -5, -11}, {6, 5, -10}}}
    boxes := engine.Audio_Box_Occluders{boxes = wall[:], per_wall = 1}
    r.view = engine.playtest_view_3d(&cam, 16.0 / 9)
    r.view.sight, r.view.sight_user = engine.audio_box_occlusion, &boxes
    engine.playtest_trace(&r, .Script, "ahead", "", {0, 0, -20})
    engine.playtest_trace(&r, .Script, "behind", "", {0, 0, 20})
    engine.playtest_trace(&r, .Script, "hidden", "", {10, 0, -20})
    engine.playtest_trace(&r, .Script, "far", "", {0, 0, -100})
    // the level's own collision world as the sight hook
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    tris: [dynamic]engine.R3D_Tri
    append(&tris, engine.r3d_tri_make({-5, -5, -10}, {5, -5, -10}, {0, 9, -10}, 1))
    engine.r3d_world_add_mesh(&w, tris)
    r.view.sight, r.view.sight_user = engine.playtest_sight_world, &w
    engine.playtest_trace(&r, .Script, "ahead", "", {0, 0, -20})
    engine.playtest_trace(&r, .Script, "before the wall", "", {0, 0, -9})
    // 2D
    r.view = engine.playtest_view_2d({100, 100, 200, 100}, {min_distance = 50, max_distance = 300, rolloff = 1})
    engine.playtest_trace(&r, .Script, "in", "", {110, 110, 0})
    engine.playtest_trace(&r, .Script, "edge", "", {95, 110, 0}, 6)
    engine.playtest_trace(&r, .Script, "out", "", {400, 150, 0})
    engine.playtest_trace(&r, .Script, "gone", "", {900, 150, 0})
    want := [][2]bool{{false, false}, {true, true}, {false, true}, {false, true}, {true, false}, {false, true}, {true, true},
        {true, true}, {true, true}, {false, true}, {false, false}}
    testing.expect_value(t, len(r.events), len(want))
    for e, i in r.events { testing.expectf(t, e.on_screen == want[i][0] && e.in_earshot == want[i][1], "%s: %v %v gain %.2f", e.name, e.on_screen, e.in_earshot, e.gain) }
}

// ---------------------------------------------------------------------------
// The power station
// ---------------------------------------------------------------------------

@(private="file")
GENERATOR :: [3]f32{0, 1, 90}

@(private="file")
Station :: struct {
    level:   engine.R3D_Collision_World, // static: not in the snapshot
    bodies:  engine.R3D_Body_World,
    pinball: engine.P2D_World,
    quests:  engine.Quest_Log,
    rng:     engine.Rng,
    power:   int, // ticks since the breaker was thrown (0: off)
    crates:  int, // dropped by command
    before:  [][2]int, // contacts before this step (the trace)
    forget_power: bool, // a save with a hole in it
}

@(private="file")
station_init :: proc(s: ^Station) {
    tris: [dynamic]engine.R3D_Tri
    append(&tris, engine.r3d_tri_make({-50, 0, -50}, {-50, 0, 150}, {50, 0, 150}, 1), engine.r3d_tri_make({-50, 0, -50}, {50, 0, 150}, {50, 0, -50}, 1))
    engine.r3d_world_add_mesh(&s.level, tris)
    engine.r3d_bodies_init(&s.bodies)
    engine.r3d_body_add(&s.bodies, {0, 0.5, 0}, 0.5, 2) // the player's ball
    for i in 0 ..< 5 { engine.r3d_body_add_box(&s.bodies, {f32(i % 2) * 0.2, 0.5 + f32(i) * 1.1, -4}, {0.5, 0.5, 0.5}) }
    gate := engine.r3d_body_add_box(&s.bodies, {3, 1, 0}, {1, 1, 0.1})
    engine.r3d_body_joint_hinge(&s.bodies, gate, -1, {2, 1, 0}, {0, 1, 0}, -1, 1)
    engine.r3d_trigger_add(&s.bodies, {shape = .Box, pos = {0, 1, 8}, half = {2, 1, 1}}) // the breaker
    engine.p2d_world_init(&s.pinball)
    engine.p2d_add_segment(&s.pinball, {-200, 0}, {200, 20})
    for i in 0 ..< 6 { engine.p2d_add_box(&s.pinball, {f32(i) * 14 - 40, -60 - f32(i) * 30}, {8, 8}) }
    ring := engine.p2d_add_circle(&s.pinball, {0, -10}, 20)
    s.pinball.bodies[ring].sensor = true
    s.quests = engine.quest_log_make()
    q := engine.quest_add(&s.quests, "power", "Restore power to the town", "")
    engine.quest_objective(&s.quests, q, "breaker", "Throw the breaker", event = "breaker")
    engine.quest_objective(&s.quests, q, "lights", "See the lights come on", event = "lights")
    engine.quest_start(&s.quests, "power")
    s.rng = engine.rng_make(5)
}

@(private="file")
station_destroy :: proc(s: ^Station) {
    engine.r3d_world_destroy(&s.level)
    engine.r3d_bodies_destroy(&s.bodies)
    engine.p2d_world_destroy(&s.pinball)
    engine.quest_log_destroy(&s.quests)
}

@(private="file")
station_save :: proc(user: rawptr, out: ^[dynamic]u8) {
    s := (^Station)(user)
    w := engine.Ser_Writer{buf = out^}
    engine.r3d_bodies_write_state(&w, &s.bodies)
    engine.p2d_write_state(&w, &s.pinball)
    engine.quest_log_write(&w, &s.quests)
    engine.ser_write_state(&w, &s.rng)
    if !s.forget_power { engine.ser_write_i32(&w, i32(s.power)) }
    engine.ser_write_i32(&w, i32(s.crates))
    out^ = w.buf
}

@(private="file")
station_load :: proc(user: rawptr, state: []u8) -> bool {
    s := (^Station)(user)
    r := engine.ser_reader(state)
    if !engine.r3d_bodies_read_state(&r, &s.bodies) || !engine.p2d_read_state(&r, &s.pinball) || !engine.quest_log_read(&r, &s.quests) || !engine.ser_read_state(&r, &s.rng) { return false }
    if !s.forget_power { s.power = int(engine.ser_read_i32(&r)) }
    s.crates = int(engine.ser_read_i32(&r))
    return !r.err
}

@(private="file")
station_step :: proc(user: rawptr, input: engine.Playtest_Input) {
    s := (^Station)(user)
    engine.quest_events_clear(&s.quests)
    pos := 0
    for {
        cmd, ok := engine.lockstep_next_command(input.commands, &pos)
        if !ok { break }
        engine.r3d_body_add_box(&s.bodies, {f32(cmd[0]) * 0.1 - 4, 6, -4}, {0.4, 0.4, 0.4}) // a crate from the crane
        s.crates += 1
    }
    ball := &s.bodies.bodies[0]
    ball.vel += {engine.input_frame_axis(input.frame, 0), 0, engine.input_frame_axis(input.frame, 1)} * 0.2
    engine.r3d_body_wake(ball)
    if engine.rng_range_i(&s.rng, 0, 20) == 0 { // the ground shakes
        b := &s.bodies.bodies[engine.rng_range_i(&s.rng, 1, 5)]
        b.vel += {engine.rng_range_f(&s.rng, -1, 1), 2, engine.rng_range_f(&s.rng, -1, 1)}
        engine.r3d_body_wake(b)
        engine.p2d_body_wake(&s.pinball, 1)
        s.pinball.bodies[1].vel.y -= 200
    }
    s.before = engine.playtest_contact_pairs(&s.bodies)
    engine.r3d_bodies_step(&s.bodies, &s.level, 1.0 / 60)
    engine.p2d_step(&s.pinball, 1.0 / 60)
    for e in s.bodies.trigger_events { if e.kind == .Enter && e.body == 0 && s.power == 0 { s.power = 1; engine.quest_notify(&s.quests, "breaker") } }
    if s.power > 0 { s.power += 1 }
}

@(private="file")
station_trace :: proc(user: rawptr, r: ^engine.Playtest_Recorder) {
    s := (^Station)(user)
    cam := engine.R3D_Camera{position = s.bodies.bodies[0].pos + {0, 3, 8}, fov_y = 1, near_z = 0.1, far_z = 200} // looks down -Z: the generator is behind it
    r.view = engine.playtest_view_3d(&cam, 16.0 / 9)
    r.view.sight, r.view.sight_user = engine.playtest_sight_world, &s.level
    engine.playtest_trace_triggers(r, &s.bodies)
    engine.playtest_trace_contacts(r, &s.bodies, s.before)
    engine.playtest_trace_quests(r, &s.quests)
    engine.playtest_trace_p2d(r, &s.pinball, 50)
    if s.power == 30 { engine.playtest_trace(r, .Script, "generator_on", "generator", GENERATOR) }
}

@(private="file")
station_sim :: proc(s: ^Station) -> engine.Playtest_Sim {
    return {user = s, save = station_save, load = station_load, step = station_step, trace = station_trace}
}

@(private="file")
station_input :: proc(tick: u64) -> (f: engine.Input_Frame) {
    engine.input_frame_set_axis(&f, 1, tick < 760 ? 0 : 1) // dawdle, then roll to the breaker
    engine.input_frame_set_axis(&f, 0, f32(int(tick / 50) % 3 - 1) * 0.02)
    return
}

@(test)
test_playtest_checkpoint_replays_physics_quests_and_trace :: proc(t: ^testing.T) {
    s: Station
    station_init(&s)
    defer station_destroy(&s)
    run: engine.Playtest_Run
    engine.playtest_run_init(&run, station_sim(&s))
    defer engine.playtest_run_destroy(&run)
    for tick in u64(0) ..< 930 {
        if tick % 200 == 150 { engine.playtest_run_command(&run, {u8(tick / 20)}) }
        engine.playtest_run_tick(&run, station_input(tick))
        free_all(context.temp_allocator)
    }
    testing.expect_value(t, run.cuts, 0)
    clip, ok := engine.playtest_run_checkpoint(&run, "I threw the breaker and nothing happened", GENERATOR)
    testing.expect(t, ok)
    defer engine.playtest_clip_destroy(&clip)
    // the whole ten seconds, from a snapshot at or before the window's start
    testing.expect_value(t, clip.start_tick, 300)
    testing.expect(t, len(clip.inputs) == 630 && len(clip.hashes) == 630 && len(clip.commands) == 630)

    // what the partner reads: the step completed, the generator started unseen and unheard
    find :: proc(ev: []engine.Playtest_Event, name: string) -> int { for e, i in ev { if e.name == name { return i } }; return -1 }
    in_, done, on := find(clip.events[:], "trigger_enter"), find(clip.events[:], "objective_done"), find(clip.events[:], "generator_on")
    if testing.expect(t, in_ >= 0 && done >= 0 && on > done) {
        testing.expect_value(t, clip.events[done].subject, "power/breaker")
        g := clip.events[on]
        testing.expect(t, g.kind == .Script && g.has_pos && !g.on_screen && !g.in_earshot)
        testing.expect_value(t, g.tick, clip.events[done].tick + 28)
    }
    contacts := 0
    for e in clip.events { if e.kind == .Contact { contacts += 1 } }
    testing.expectf(t, contacts > 20, "%d contacts", contacts)

    // saved, loaded, and replayed in a station that never saw any of it
    blob := engine.playtest_clip_save(&clip)
    defer delete(blob)
    back, lok := engine.playtest_clip_load(blob)
    testing.expect(t, lok)
    defer engine.playtest_clip_destroy(&back)
    testing.expect_value(t, engine.playtest_trace_diff(clip.events[:], back.events[:]), -1)
    fresh: Station
    station_init(&fresh)
    defer station_destroy(&fresh)
    rep := engine.playtest_replay(&back, station_sim(&fresh))
    testing.expectf(t, rep.ok && rep.ticks == 630, "%v", rep)
    testing.expect_value(t, engine.p2d_hash(&fresh.pinball), engine.p2d_hash(&s.pinball))

    // the running station goes back and plays on; the other keeps step with it
    for tick in u64(930) ..< 1100 { engine.playtest_run_tick(&run, station_input(tick)) }
    testing.expect(t, engine.p2d_hash(&fresh.pinball) != engine.p2d_hash(&s.pinball))
    testing.expect(t, engine.playtest_run_restore(&run, &clip).ok)
    for tick in u64(930) ..< 1100 { engine.playtest_run_tick(&run, station_input(tick)); station_step(&fresh, {frame = station_input(tick)}) }
    a, b: [dynamic]u8
    defer { delete(a); delete(b) }
    station_save(&s, &a)
    station_save(&fresh, &b)
    testing.expect_value(t, engine.ser_hash(a[:]), engine.ser_hash(b[:]))

    // a changed input is found at its own tick; so is a lost command
    back.inputs[100].axes[0] += 9000
    rep = engine.playtest_replay(&back, station_sim(&fresh))
    testing.expectf(t, !rep.ok && rep.diverged_tick == i64(back.start_tick) + 100, "%v", rep)
    back.inputs[100] = clip.inputs[100]
    delete(back.commands[50])
    back.commands[50] = nil
    rep = engine.playtest_replay(&back, station_sim(&fresh))
    testing.expectf(t, !rep.ok && rep.diverged_tick == 350, "%v", rep)

    // a damaged file is refused
    blob[len(blob) / 2] ~= 1
    _, dok := engine.playtest_clip_load(blob)
    testing.expect(t, !dok)
}

// A save that forgets part of the state: the hash cannot see it, the trace does.
@(test)
test_playtest_trace_shows_forgotten_state :: proc(t: ^testing.T) {
    s := Station{forget_power = true}
    station_init(&s)
    defer station_destroy(&s)
    run: engine.Playtest_Run
    engine.playtest_run_init(&run, station_sim(&s), seconds = 1)
    defer engine.playtest_run_destroy(&run)
    tick := u64(0)
    for ; s.power < 20 && tick < 3000; tick += 1 { engine.playtest_run_tick(&run, station_input(tick + 760)) }
    // the window starts after the breaker, so only the forgotten counter leads to the generator
    for ; tick % 60 != 0 || run.tick < 60; tick += 1 { engine.playtest_run_tick(&run, station_input(tick + 760)) }
    engine.playtest_run_cut(&run)
    s.power = 5
    for _ in 0 ..< 60 { engine.playtest_run_tick(&run, station_input(tick + 760)); tick += 1 }
    clip, ok := engine.playtest_run_checkpoint(&run, "")
    testing.expect(t, ok)
    defer engine.playtest_clip_destroy(&clip)
    fresh := Station{forget_power = true}
    station_init(&fresh)
    defer station_destroy(&fresh)
    rep := engine.playtest_replay(&clip, station_sim(&fresh))
    testing.expectf(t, !rep.ok && rep.diverged_tick < 0 && rep.event_diff >= 0, "%v", rep)
}

// A state changed behind the run's back: the history before it is dropped, so
// every checkpoint it hands out still replays.
@(test)
test_playtest_run_cuts_at_outside_changes :: proc(t: ^testing.T) {
    s: Station
    station_init(&s)
    defer station_destroy(&s)
    run: engine.Playtest_Run
    engine.playtest_run_init(&run, station_sim(&s), seconds = 2)
    defer engine.playtest_run_destroy(&run)
    _, none := engine.playtest_run_checkpoint(&run, "")
    testing.expect(t, !none)
    for tick in u64(0) ..< 120 { engine.playtest_run_tick(&run, station_input(tick)) }
    s.bodies.bodies[0].pos.x += 1
    for tick in u64(120) ..< 150 { engine.playtest_run_tick(&run, station_input(tick)) }
    testing.expect_value(t, run.cuts, 1)
    clip, ok := engine.playtest_run_checkpoint(&run, "")
    testing.expect(t, ok)
    defer engine.playtest_clip_destroy(&clip)
    testing.expect_value(t, clip.start_tick, 120)
    testing.expect(t, engine.playtest_replay(&clip, station_sim(&s)).ok)
}

// Clips written before event kinds, commands and hashes still load.
@(test)
test_playtest_clip_version_1_loads :: proc(t: ^testing.T) {
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    for v in ([]u64{60, 61, 99}) { engine.ser_write_u64(&w, v) }
    engine.ser_write_bytes(&w, {1, 2, 3})
    engine.ser_write_u32(&w, 1) // one input
    engine.ser_write_u32(&w, 5)
    for _ in 0 ..< 4 { engine.ser_write_u16(&w, 7) }
    engine.ser_write_u32(&w, 1) // one event
    engine.ser_write_u64(&w, 60)
    engine.ser_write_string(&w, "jump")
    engine.ser_write_u8(&w, 1)
    engine.ser_write_string(&w, "note")
    for _ in 0 ..< 3 { engine.ser_write_f32(&w, 2) }
    blob := engine.ser_container_pack(engine.PLAYTEST_CLIP_MAGIC, 1, w.buf[:])
    defer delete(blob)
    c, ok := engine.playtest_clip_load(blob)
    testing.expect(t, ok)
    defer engine.playtest_clip_destroy(&c)
    testing.expect(t, c.end_hash == 99 && c.inputs[0].buttons == 5 && c.events[0].name == "jump" && c.events[0].on_screen && c.note == "note" && len(c.hashes) == 0)
    newer := engine.ser_container_pack(engine.PLAYTEST_CLIP_MAGIC, engine.PLAYTEST_CLIP_VERSION + 1, w.buf[:])
    defer delete(newer)
    _, nok := engine.playtest_clip_load(newer)
    testing.expect(t, !nok)
}
