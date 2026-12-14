package voidengine_test

// Cinematic sequencer (src/core/cine_seq.odin, cine_seq_json.odin): the
// spline, easing, event firing across big steps and loop wraps, skip and seek,
// fade, shot framing, and the *.vseq.json round trip and its error messages.

import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(private = "file")
cam_key :: proc(t: f32, eye: [3]f32, target: [3]f32 = {}, ease := engine.R3D_Ease.Linear) -> engine.R3D_Seq_Cam_Key {
    return {time = t, eye = eye, target = target, ease = ease}
}

@(test)
test_cine_seq_spline_passes_keys :: proc(t: ^testing.T) {
    seq := engine.r3d_seq_make("spline", 4)
    defer engine.r3d_seq_destroy(&seq)
    eyes := [?][3]f32{{0, 2, 0}, {5, 3, -1}, {7, 8, 4}, {-2, 1, 9}, {3, 3, 3}}
    for e, i in eyes { engine.r3d_seq_add_camera(&seq, cam_key(f32(i), e, {0, 0, 0}, .Smoothstep)) }
    for e, i in eyes {
        eye, _, _, _, has := engine.r3d_seq_camera_at(&seq, f32(i))
        testing.expect(t, has)
        testing.expectf(t, linalg.length(eye - e) < 1e-4, "key %d: %v != %v", i, eye, e)
    }
    // continuous across a key: just before and just after are close
    a, _, _, _, _ := engine.r3d_seq_camera_at(&seq, 1.999)
    b, _, _, _, _ := engine.r3d_seq_camera_at(&seq, 2.001)
    testing.expect(t, linalg.length(a - b) < 0.05)
    // the raw spline: ends land on p1 and p2 even with duplicated end points
    p := engine.r3d_catmull_rom_centripetal({1, 1, 1}, {1, 1, 1}, {4, 0, 0}, {4, 0, 0}, 0)
    q := engine.r3d_catmull_rom_centripetal({1, 1, 1}, {1, 1, 1}, {4, 0, 0}, {4, 0, 0}, 1)
    testing.expect(t, linalg.length(p - [3]f32{1, 1, 1}) < 1e-5 && linalg.length(q - [3]f32{4, 0, 0}) < 1e-5)
}

// A step (flat, rise, flat) never goes past either level: centripetal
// Catmull-Rom does not overshoot.
@(test)
test_cine_seq_spline_no_overshoot :: proc(t: ^testing.T) {
    seq := engine.r3d_seq_make("step", 5)
    defer engine.r3d_seq_destroy(&seq)
    xs := [?]f32{0, 0, 10, 10, 10, 0}
    for x, i in xs { engine.r3d_seq_add_camera(&seq, cam_key(f32(i), {x, 0, 0})) }
    prev := f32(0)
    for k in 0 ..= 300 {
        tt := f32(k) / 100
        eye, _, _, _, _ := engine.r3d_seq_camera_at(&seq, tt)
        testing.expectf(t, eye.x >= -1e-4 && eye.x <= 10 + 1e-4, "t=%v x=%v overshoots", tt, eye.x)
        testing.expectf(t, eye.x >= prev - 1e-4, "t=%v x=%v goes back from %v", tt, eye.x, prev)
        prev = eye.x
    }
    // the flat stretch between two equal keys stays put
    for k in 0 ..= 10 {
        eye, _, _, _, _ := engine.r3d_seq_camera_at(&seq, 3 + f32(k) / 10)
        testing.expect(t, abs(eye.x - 10) < 1e-4)
    }
}

@(test)
test_cine_seq_easing :: proc(t: ^testing.T) {
    for kind in engine.R3D_Ease {
        testing.expectf(t, engine.r3d_ease(kind, 0) == 0, "%v at 0", kind)
        testing.expectf(t, engine.r3d_ease(kind, 1) == 1, "%v at 1", kind)
        testing.expect(t, engine.r3d_ease(kind, -1) == 0 && engine.r3d_ease(kind, 2) == 1) // clamped
        prev := f32(0)
        for k in 0 ..= 200 {
            v := engine.r3d_ease(kind, f32(k) / 200)
            testing.expectf(t, v >= prev - 1e-6 && v >= 0 && v <= 1, "%v not monotonic at %d", kind, k)
            prev = v
        }
        name := engine.R3D_EASE_NAMES[kind]
        back, ok := engine.r3d_ease_from_name(name)
        testing.expect(t, ok && back == kind)
    }
    testing.expect(t, engine.r3d_ease(.Hold, 0.99) == 0)
    testing.expect(t, engine.r3d_ease(.Step, 0.49) == 0 && engine.r3d_ease(.Step, 0.5) == 1)
    testing.expect(t, abs(engine.r3d_ease(.Smoothstep, 0.5) - 0.5) < 1e-6)
    testing.expect(t, engine.r3d_ease(.Quad_In, 0.5) < 0.5 && engine.r3d_ease(.Quad_Out, 0.5) > 0.5)
}

@(private = "file")
event_seq :: proc(loop: bool) -> engine.R3D_Sequence {
    seq := engine.r3d_seq_make("events", 2, loop = loop)
    engine.r3d_seq_add_event(&seq, 0, "e", "a")
    engine.r3d_seq_add_event(&seq, 1, "e", "b", must_fire = true)
    engine.r3d_seq_add_event(&seq, 2, "e", "c")
    engine.r3d_seq_add_cue(&seq, 0.5, "horn", 0.8, [3]f32{1, 2, 3})
    return seq
}

@(private = "file")
fired_names :: proc(fired: []engine.R3D_Seq_Fired) -> string {
    b := strings.builder_make(context.temp_allocator)
    for f in fired {
        if f.kind == .Event { strings.write_string(&b, f.event.name) } else { strings.write_string(&b, "#") }
    }
    return strings.to_string(b)
}

@(test)
test_cine_seq_events_big_dt :: proc(t: ^testing.T) {
    seq := event_seq(false)
    defer engine.r3d_seq_destroy(&seq)
    testing.expect_value(t, engine.r3d_seq_validate(&seq), "")
    p: engine.R3D_Seq_Player
    engine.r3d_seq_play(&p, &seq)
    got := fired_names(engine.r3d_seq_update(&p, 10)) // one step over everything
    testing.expect_value(t, got, "a#bc")
    testing.expect(t, engine.r3d_seq_is_done(&p) && !p.skipped && p.time == 2)
    testing.expect_value(t, len(engine.r3d_seq_update(&p, 1)), 0) // nothing twice
    // small steps: same order, each once
    engine.r3d_seq_play(&p, &seq)
    all := strings.builder_make(context.temp_allocator)
    for _ in 0 ..< 40 { strings.write_string(&all, fired_names(engine.r3d_seq_update(&p, 0.125))) }
    testing.expect_value(t, strings.to_string(all), "a#bc")
    // cue payload
    engine.r3d_seq_play(&p, &seq)
    fired := engine.r3d_seq_update(&p, 0.5)
    testing.expect(t, len(fired) == 2 && fired[1].kind == .Cue && fired[1].cue.has_pos && fired[1].cue.volume == 0.8)
}

@(test)
test_cine_seq_events_loop_wrap :: proc(t: ^testing.T) {
    seq := event_seq(true)
    defer engine.r3d_seq_destroy(&seq)
    p: engine.R3D_Seq_Player
    engine.r3d_seq_play(&p, &seq)
    counts: [3]int
    for _ in 0 ..< 24 { // 6 s in exact quarter steps: three cycles, the fourth begins
        fired := engine.r3d_seq_update(&p, 0.25)
        seen: [3]bool
        for f in fired {
            if f.kind != .Event { continue }
            testing.expectf(t, !seen[f.index], "event %d fired twice in one step", f.index)
            seen[f.index] = true
            counts[f.index] += 1
        }
    }
    testing.expect_value(t, counts, [3]int{4, 3, 3})
    testing.expect_value(t, p.cycle, 3)
    testing.expect(t, !engine.r3d_seq_is_done(&p))
    // one big step across two wraps: still in time order, once per crossing
    engine.r3d_seq_play(&p, &seq)
    testing.expect_value(t, fired_names(engine.r3d_seq_update(&p, 5)), "a#bca#bca#b")
    testing.expect(t, abs(p.time - 1) < 1e-6)
}

@(test)
test_cine_seq_skip_and_seek :: proc(t: ^testing.T) {
    seq := event_seq(false)
    defer engine.r3d_seq_destroy(&seq)
    p: engine.R3D_Seq_Player
    engine.r3d_seq_play(&p, &seq)
    testing.expect_value(t, fired_names(engine.r3d_seq_update(&p, 0.1)), "a")
    fired, ok := engine.r3d_seq_skip(&p)
    testing.expect(t, ok && p.skipped && engine.r3d_seq_is_done(&p))
    // only the must_fire event, flagged; the cue and plain events stay silent
    testing.expect_value(t, fired_names(fired), "b")
    testing.expect(t, len(fired) == 1 && fired[0].skipped)
    testing.expect_value(t, len(engine.r3d_seq_update(&p, 1)), 0)
    testing.expect_value(t, engine.r3d_seq_sample(&p).letterbox, f32(0))
    // not skippable: nothing happens unless forced
    seq.skippable = false
    engine.r3d_seq_play(&p, &seq)
    _, ok2 := engine.r3d_seq_skip(&p)
    testing.expect(t, !ok2 && !engine.r3d_seq_is_done(&p))
    _, ok3 := engine.r3d_seq_skip(&p, force = true)
    testing.expect(t, ok3 && engine.r3d_seq_is_done(&p))
    // seek forward over b: b (must_fire) fires flagged, the cue does not
    engine.r3d_seq_play(&p, &seq)
    engine.r3d_seq_update(&p, 0.1)
    sk := engine.r3d_seq_seek(&p, 1.5)
    testing.expect(t, fired_names(sk) == "b" && sk[0].skipped)
    // seek back: nothing earlier fires again; c still fires once
    testing.expect_value(t, len(engine.r3d_seq_seek(&p, 0.2)), 0)
    rest := strings.builder_make(context.temp_allocator)
    for _ in 0 ..< 20 { strings.write_string(&rest, fired_names(engine.r3d_seq_update(&p, 0.25))) }
    testing.expect_value(t, strings.to_string(rest), "c")
    // pause holds the playhead
    engine.r3d_seq_play(&p, &seq)
    engine.r3d_seq_pause(&p)
    engine.r3d_seq_update(&p, 1)
    testing.expect(t, p.time == 0)
    engine.r3d_seq_resume(&p)
    engine.r3d_seq_update(&p, 0.5)
    testing.expect(t, p.time == 0.5)
}

@(test)
test_cine_seq_fade_and_transforms :: proc(t: ^testing.T) {
    seq := engine.r3d_seq_make("fade", 4, letterbox = 0.1)
    defer engine.r3d_seq_destroy(&seq)
    engine.r3d_seq_add_fade(&seq, 0, 1, {0, 0, 0})
    engine.r3d_seq_add_fade(&seq, 2, 0, {1, 1, 1})
    engine.r3d_seq_add_fade(&seq, 3, 0)
    engine.r3d_seq_add_fade(&seq, 4, 1, {}, .Smoothstep)
    tr := engine.r3d_seq_add_xform_track(&seq, "banner")
    append(&tr.keys, engine.R3D_Seq_Xform_Key{time = 0, position = {0, 0, 0}, rotation = {0, 0, 0, 1}, scale = {1, 1, 1}})
    append(&tr.keys, engine.R3D_Seq_Xform_Key{time = 2, position = {4, 0, 0}, rotation = engine.r3d_quat_axis_angle({0, 1, 0}, math.PI / 2), scale = {3, 3, 3}})
    testing.expect_value(t, engine.r3d_seq_validate(&seq), "")
    p: engine.R3D_Seq_Player
    engine.r3d_seq_play(&p, &seq)
    s0 := engine.r3d_seq_sample(&p)
    testing.expect(t, s0.fade == 1 && s0.letterbox == 0 && !s0.has_camera)
    engine.r3d_seq_update(&p, 1)
    s1 := engine.r3d_seq_sample(&p)
    testing.expect(t, abs(s1.fade - 0.5) < 1e-6 && abs(s1.fade_color.r - 0.5) < 1e-6)
    testing.expect(t, abs(s1.letterbox - 0.1) < 1e-6) // fully in after the ramp
    testing.expect(t, len(s1.transforms) == 1 && s1.transforms[0].target == "banner")
    x := s1.transforms[0]
    testing.expect(t, abs(x.position.x - 2) < 1e-5 && abs(x.scale.y - 2) < 1e-5)
    fwd := engine.r3d_quat_rotate(x.rotation, {0, 0, 1})
    testing.expect(t, abs(math.atan2(fwd.x, fwd.z) - math.PI / 4) < 1e-4) // slerp half way
    engine.r3d_seq_update(&p, 1.5) // 2.5: clear
    testing.expect(t, engine.r3d_seq_sample(&p).fade == 0)
    engine.r3d_seq_update(&p, 1) // 3.5: smoothstep half way back to black
    testing.expect(t, abs(engine.r3d_seq_sample(&p).fade - 0.5) < 1e-5)
}

// Each framing up to Full keeps the whole box in a 16:9 view from any angle;
// tighter framings are closer and aim at the top of the subject.
@(test)
test_cine_seq_shot_framing :: proc(t: ^testing.T) {
    lo, hi := [3]f32{-0.4, 0, -0.3}, [3]f32{0.4, 1.8, 0.3}
    w, h := f32(1280), f32(720)
    prev_d := f32(1e9)
    for framing in engine.R3D_Shot_Framing {
        for yaw in ([]f32{0, 37, 90, 200}) {
            for pitch in ([]f32{0, 15, 40}) {
                eye, target := engine.r3d_seq_frame_shot(lo, hi, framing, yaw, pitch, 45)
                cam := engine.R3D_Camera{near_z = 0.05, far_z = 1000}
                s := engine.R3D_Seq_Sample{has_camera = true, eye = eye, target = target, fov_y = math.to_radians(f32(45))}
                testing.expect(t, engine.r3d_seq_apply_camera(s, &cam))
                if framing > .Full { continue }
                for c in 0 ..< 8 {
                    p := [3]f32{c & 1 == 0 ? lo.x : hi.x, c & 2 == 0 ? lo.y : hi.y, c & 4 == 0 ? lo.z : hi.z}
                    sp, ok := engine.r3d_project_to_screen(&cam, p, w, h)
                    testing.expectf(t, ok && sp.x >= 0 && sp.x <= w && sp.y >= 0 && sp.y <= h, "%v yaw %v pitch %v: corner %v at %v", framing, yaw, pitch, p, sp)
                }
            }
        }
        eye, target := engine.r3d_seq_frame_shot(lo, hi, framing, 0, 10, 45)
        d := linalg.length(eye - target)
        testing.expectf(t, d < prev_d, "%v is not closer than the framing before", framing)
        prev_d = d
        if framing >= .Medium { testing.expect(t, target.y > 0.9) }
        // yaw 0 looks down -Z: the eye sits on +Z of the target
        testing.expect(t, eye.z > target.z)
    }
    // moves: a dolly in closes the distance, an orbit keeps it, a crane lifts
    eye, target := engine.r3d_seq_frame_shot(lo, hi, .Full, 30, 10)
    d0 := linalg.length(eye - target)
    a, b := engine.r3d_seq_shot_move(eye, target, .Dolly_In, 0.4, 1, 3)
    testing.expect(t, a.time == 1 && b.time == 3 && abs(linalg.length(b.eye - target) - d0 * 0.6) < 1e-3)
    _, o := engine.r3d_seq_shot_move(eye, target, .Orbit_Left, 90, 0, 2)
    testing.expect(t, abs(linalg.length(o.eye - target) - d0) < 1e-3 && linalg.length(o.eye - eye) > 1)
    _, c := engine.r3d_seq_shot_move(eye, target, .Crane_Up, 2, 0, 2)
    testing.expect(t, abs(c.eye.y - eye.y - 2) < 1e-5 && c.target == target)
}

@(private = "file")
full_seq :: proc() -> engine.R3D_Sequence {
    seq := engine.r3d_seq_make("intro \"yard\"", 12.5, letterbox = 0.11)
    engine.r3d_seq_add_camera(&seq, {time = 0, eye = {1.5, 20, -3.25}, target = {16, 0, 16}, fov = 50, ease = .Smoothstep})
    engine.r3d_seq_add_camera(&seq, {time = 6.1, eye = {30, 9, 2}, target = {16, 1, 16}, roll = -3.5, ease = .Cubic_In_Out})
    engine.r3d_seq_add_camera(&seq, {time = 12.5, eye = {16, 22, 40}, target = {16, 0, 15}, fov = 38})
    tr := engine.r3d_seq_add_xform_track(&seq, "flag")
    append(&tr.keys, engine.R3D_Seq_Xform_Key{time = 0, rotation = {0, 0, 0, 1}, scale = {1, 1, 1}, ease = .Quad_Out})
    append(&tr.keys, engine.R3D_Seq_Xform_Key{time = 3, position = {0, 2.5, 0}, rotation = {0, 0.70710677, 0, 0.70710677}, scale = {1, 1.25, 1}})
    engine.r3d_seq_add_event(&seq, 1, "title", "show", "Ashfall Yard")
    engine.r3d_seq_add_event(&seq, 12.5, "state", "battle", "", must_fire = true)
    engine.r3d_seq_add_cue(&seq, 0.2, "horn", 0.7)
    engine.r3d_seq_add_cue(&seq, 4, "wind", 0.3, [3]f32{16, 3, 16})
    engine.r3d_seq_add_fade(&seq, 0, 1, {0.02, 0.02, 0.03})
    engine.r3d_seq_add_fade(&seq, 1.6, 0, {0.02, 0.02, 0.03}, .Smoothstep)
    return seq
}

@(test)
test_cine_seq_json_round_trip :: proc(t: ^testing.T) {
    seq := full_seq()
    defer engine.r3d_seq_destroy(&seq)
    text := engine.r3d_seq_to_json(&seq, context.temp_allocator)
    back: engine.R3D_Sequence
    err := engine.r3d_seq_parse(text, &back)
    defer engine.r3d_seq_destroy(&back)
    testing.expectf(t, err == "", "parse: %s\n%s", err, text)
    testing.expect_value(t, back.name, seq.name)
    testing.expect(t, back.duration == seq.duration && back.letterbox == seq.letterbox && back.loop == seq.loop && back.skippable == seq.skippable)
    testing.expect(t, len(back.camera) == 3 && len(back.transforms) == 1 && len(back.events) == 2 && len(back.cues) == 2 && len(back.fade) == 2)
    for k, i in seq.camera { testing.expect_value(t, back.camera[i], k) }
    for k, i in seq.fade { testing.expect_value(t, back.fade[i], k) }
    for k, i in seq.transforms[0].keys { testing.expect_value(t, back.transforms[0].keys[i], k) }
    testing.expect_value(t, back.transforms[0].target, "flag")
    for e, i in seq.events {
        b := back.events[i]
        testing.expect(t, b.time == e.time && b.kind == e.kind && b.name == e.name && b.args == e.args && b.must_fire == e.must_fire)
    }
    for c, i in seq.cues {
        b := back.cues[i]
        testing.expect(t, b.time == c.time && b.cue == c.cue && b.volume == c.volume && b.has_pos == c.has_pos && b.position == c.position)
    }
    testing.expect_value(t, engine.r3d_seq_to_json(&back, context.temp_allocator), text) // stable text
    // through a file
    dir := test_tmpdir(t, "cine_seq")
    path := test_tmpfile(dir, "intro.vseq.json")
    testing.expect_value(t, engine.r3d_seq_save(path, &seq), "")
    again: engine.R3D_Sequence
    testing.expect_value(t, engine.r3d_seq_load(path, &again), "")
    defer engine.r3d_seq_destroy(&again)
    testing.expect(t, again.duration == seq.duration && len(again.events) == 2)
    os.remove(path)
    // defaults: a minimal file
    mini: engine.R3D_Sequence
    testing.expect_value(t, engine.r3d_seq_parse(`{"version": 1, "duration": 3, "transforms": [{"target": "x", "keys": [{"time": 1}]}], "cues": [{"time": 0, "cue": "a"}]}`, &mini), "")
    defer engine.r3d_seq_destroy(&mini)
    testing.expect(t, mini.skippable && !mini.loop && mini.cues[0].volume == 1 && !mini.cues[0].has_pos)
    testing.expect(t, mini.transforms[0].keys[0].rotation == engine.R3D_Quat{0, 0, 0, 1} && mini.transforms[0].keys[0].scale == [3]f32{1, 1, 1})
}

@(test)
test_cine_seq_validation_errors :: proc(t: ^testing.T) {
    cases := [?][2]string{
        {`{"version": 1, "duration": 5, "camera": [{"time": 0, "eye": [0,0,0], "target": [0,0,1], "tme": 3}]}`, `camera[0]: unknown field "tme"`},
        {`{"version": 1, "duration": 5, "camera": [{"time": 2, "eye": [0,0,0], "target": [0,0,1]}, {"time": 1, "eye": [0,0,0], "target": [0,0,1]}]}`, "camera[1].time: keys out of order (1 after 2)"},
        {`{"version": 1, "duration": 5, "events": [{"time": 7, "kind": "x"}]}`, "events[0].time: 7 is outside the sequence (0..5)"},
        {`{"version": 1, "duration": 5, "fade": [{"time": 0, "amount": 1, "ease": "fast"}]}`, `fade[0].ease: unknown easing "fast" (linear, smoothstep`},
        {`{"version": 2, "duration": 5}`, "version 2 is not supported"},
        {`{"version": 1}`, `sequence: missing "duration"`},
        {`{"version": 1, "duration": 5, "colour": 1}`, `sequence: unknown field "colour"`},
        {`{"version": 1, "duration": 5, "cues": [{"time": 1, "cue": "a", "position": [1, 2]}]}`, "cues[0].position: expected 3 numbers"},
        {`{"version": 1, "duration": 5, "transforms": [{"target": "a", "keys": [{"time": 1}, {"time": 1}]}]}`, "transforms[0].keys[1].time: keys out of order"},
        {`{"version": 1, "duration": 5, "fade": [{"time": 0, "amount": 2}]}`, "fade[0].amount: 2 is outside 0..1"},
        {`not json`, "not valid JSON"},
    }
    for c in cases {
        seq: engine.R3D_Sequence
        err := engine.r3d_seq_parse(c[0], &seq)
        testing.expectf(t, strings.contains(err, c[1]), "want %q, got %q", c[1], err)
        testing.expect(t, len(seq.camera) == 0 && len(seq.name) == 0) // nothing kept on error
    }
}
