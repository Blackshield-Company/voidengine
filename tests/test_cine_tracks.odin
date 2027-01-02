package voidengine_test

// Cinematic tracks of genre Phase 3 (src/core/cine_seq_tracks.odin): rails
// at constant speed with look-at, subtitles laid from a dialogue script,
// clips with their crossfade at any playhead, move-to markers, the camera
// blend in and out, every new entry firing exactly once (long steps, loops,
// skips), following an external clock, the JSON round trip and errors, and
// the export to .vev.

import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(test)
test_cine_tracks_rail_constant_speed :: proc(t: ^testing.T) {
    seq := engine.r3d_seq_make("rail", 10)
    defer engine.r3d_seq_destroy(&seq)
    // unevenly spaced points along a bent path: equal time, equal distance
    pts := [][3]f32{{0, 2, 0}, {1, 2, 0}, {6, 2, 0}, {6, 2, 8}, {7, 3, 9}}
    tr := engine.r3d_seq_add_xform_track(&seq, "hero")
    append(&tr.keys, engine.R3D_Seq_Xform_Key{time = 0, position = {3, 1, 3}, rotation = {0, 0, 0, 1}, scale = {1, 1, 1}})
    append(&tr.keys, engine.R3D_Seq_Xform_Key{time = 10, position = {5, 1, 5}, rotation = {0, 0, 0, 1}, scale = {1, 1, 1}})
    engine.r3d_seq_add_rail(&seq, 2, 8, pts, look_track = "hero", look_offset = {0, 0.5, 0}, fov = 40, ease = .Linear)
    testing.expect_value(t, engine.r3d_seq_validate(&seq), "")
    steps: [dynamic]f32
    defer delete(steps)
    prev, _, _, _ := engine.r3d_seq_rail_at(&seq, 2)
    testing.expect(t, linalg.length(prev - pts[0]) < 1e-4)
    for k in 1 ..= 60 {
        e, _, _, ok := engine.r3d_seq_rail_at(&seq, 2 + f32(k) * 0.1)
        testing.expect(t, ok)
        append(&steps, linalg.length(e - prev))
        prev = e
    }
    testing.expect(t, linalg.length(prev - pts[len(pts) - 1]) < 1e-3)
    lo, hi := f32(1e9), f32(0)
    for d in steps { lo = min(lo, d); hi = max(hi, d) }
    testing.expectf(t, hi / lo < 1.08, "rail steps %v..%v: not constant speed", lo, hi)
    // looking at the transform track (plus the offset), with the rail's fov
    p: engine.R3D_Seq_Player
    engine.r3d_seq_play(&p, &seq)
    engine.r3d_seq_update(&p, 5)
    s := engine.r3d_seq_sample(&p)
    testing.expect(t, s.has_camera && s.rail == 0)
    testing.expect(t, linalg.length(s.target - [3]f32{4, 1.5, 4}) < 1e-4)
    testing.expect(t, abs(s.fov_y - math.to_radians(f32(40))) < 1e-5)
    // outside the rail: no camera (no keys)
    engine.r3d_seq_update(&p, 4)
    testing.expect(t, !engine.r3d_seq_sample(&p).has_camera)
}

TEST_CUT_DIALOGUE :: `@brief
cmd voice v1
Handler: The yard is quiet. Too quiet.
Agent: Then we go in quiet.
cmd voice v3
Handler: Reach the gate unseen.
* Ask about guards -> guards
@guards
Handler: never reached
`

@(test)
test_cine_tracks_dialogue_lines :: proc(t: ^testing.T) {
    script, errs := engine.dialogue_parse(TEST_CUT_DIALOGUE)
    defer engine.dialogue_script_destroy(&script)
    defer delete(errs)
    testing.expect_value(t, len(errs), 0)
    seq := engine.r3d_seq_make("talk", 30)
    defer engine.r3d_seq_destroy(&seq)
    end, n := engine.r3d_seq_add_dialogue(&seq, &script, "brief", 1, cps = 15, gap = 0.5)
    testing.expect_value(t, n, 3) // the choice ends the cutscene's lines
    testing.expect_value(t, len(seq.lines), 3)
    testing.expect_value(t, seq.lines[0].voice, "v1")
    testing.expect_value(t, seq.lines[1].voice, "")
    testing.expect_value(t, seq.lines[2].voice, "v3")
    testing.expect_value(t, seq.lines[1].speaker, "Agent")
    testing.expect_value(t, seq.lines[1].face, "Agent")
    testing.expect(t, abs(seq.lines[0].time - 1) < 1e-5)
    testing.expect(t, abs(seq.lines[1].time - (seq.lines[0].time + seq.lines[0].duration + 0.5)) < 1e-4)
    testing.expect(t, abs(end - (seq.lines[2].time + seq.lines[2].duration)) < 1e-4)
    testing.expect(t, seq.lines[0].duration >= engine.r3d_seq_line_seconds("Then we go in quiet."))
    testing.expect_value(t, engine.r3d_seq_validate(&seq), "")
    // sampling: the line on screen and its progress
    mid := seq.lines[1].time + seq.lines[1].duration / 2
    l := engine.r3d_seq_line_at(&seq, mid)
    testing.expect(t, l.active && l.index == 1 && abs(l.progress - 0.5) < 1e-4)
    testing.expect(t, !engine.r3d_seq_line_at(&seq, 0.5).active)
    testing.expect(t, !engine.r3d_seq_line_at(&seq, seq.lines[0].time + seq.lines[0].duration + 0.25).active) // in the gap
}

@(test)
test_cine_tracks_anim_and_move :: proc(t: ^testing.T) {
    seq := engine.r3d_seq_make("act", 10)
    defer engine.r3d_seq_destroy(&seq)
    engine.r3d_seq_add_anim(&seq, 0, "guard", "idle")
    engine.r3d_seq_add_anim(&seq, 2, "guard", "walk", loop = true, speed = 2, blend = 0.5)
    engine.r3d_seq_add_anim(&seq, 3, "agent", "talk")
    engine.r3d_seq_add_move(&seq, 2, 4, "guard", {4, 0, 0}, face = 90)
    engine.r3d_seq_add_move(&seq, 7, 1, "guard", {4, 0, 4}, ease = .Linear)
    testing.expect_value(t, engine.r3d_seq_validate(&seq), "")
    a := engine.r3d_seq_anim_at(&seq, "guard", 1)
    testing.expect(t, a.has && a.clip == "idle" && a.weight == 1 && abs(a.time - 1) < 1e-5)
    a = engine.r3d_seq_anim_at(&seq, "guard", 2.25) // half way through the blend
    testing.expect(t, a.clip == "walk" && a.prev_clip == "idle" && abs(a.weight - 0.5) < 1e-4)
    testing.expect(t, abs(a.time - 0.5) < 1e-5 && abs(a.prev_time - 2.25) < 1e-5) // speed 2
    a = engine.r3d_seq_anim_at(&seq, "guard", 3)
    testing.expect(t, a.weight == 1 && a.prev_clip == "")
    testing.expect(t, !engine.r3d_seq_anim_at(&seq, "nobody", 5).has)
    // moves: from the game position, then from where the last one left it
    _, _, _, ok := engine.r3d_seq_move_at(&seq, "guard", 1, {0, 0, 0})
    testing.expect(t, !ok)
    pos, face, moving, ok2 := engine.r3d_seq_move_at(&seq, "guard", 4, {0, 0, 0})
    testing.expect(t, ok2 && moving && abs(pos.x - 2) < 1e-4 && face == 90)
    pos, _, moving, _ = engine.r3d_seq_move_at(&seq, "guard", 6.5, {0, 0, 0})
    testing.expect(t, !moving && linalg.length(pos - [3]f32{4, 0, 0}) < 1e-5)
    pos, _, _, _ = engine.r3d_seq_move_at(&seq, "guard", 7.5, {0, 0, 0})
    testing.expect(t, linalg.length(pos - [3]f32{4, 0, 2}) < 1e-4)
}

@(test)
test_cine_tracks_blend_weights :: proc(t: ^testing.T) {
    seq := engine.r3d_seq_make("blend", 10)
    defer engine.r3d_seq_destroy(&seq)
    seq.blend_in, seq.blend_out = 1, 2
    engine.r3d_seq_add_camera(&seq, {time = 0, eye = {10, 5, 0}, target = {0, 0, 0}, fov = 30})
    testing.expect_value(t, engine.r3d_seq_validate(&seq), "")
    p: engine.R3D_Seq_Player
    engine.r3d_seq_play(&p, &seq)
    testing.expect_value(t, engine.r3d_seq_camera_weight(&p), 0)
    engine.r3d_seq_update(&p, 0.5)
    testing.expect(t, abs(engine.r3d_seq_camera_weight(&p) - 0.5) < 1e-5)
    engine.r3d_seq_update(&p, 4)
    testing.expect_value(t, engine.r3d_seq_camera_weight(&p), 1)
    engine.r3d_seq_update(&p, 4.5) // 1 s before the end of a 2 s blend out
    testing.expect(t, abs(engine.r3d_seq_camera_weight(&p) - 0.5) < 1e-5)
    // weights never jump: steps of 1/60 change it by little
    engine.r3d_seq_play(&p, &seq)
    last := f32(0)
    for _ in 0 ..< 600 {
        engine.r3d_seq_update(&p, 1.0 / 60)
        w := engine.r3d_seq_camera_weight(&p)
        testing.expect(t, abs(w - last) < 0.05)
        last = w
    }
    testing.expect_value(t, last, 0)
    // the blended camera: halfway in position and fov, the short way round in yaw
    game := engine.R3D_Camera{position = {0, 2, 10}, yaw = 3.0, pitch = 0, fov_y = 1.2}
    engine.r3d_seq_play(&p, &seq)
    engine.r3d_seq_update(&p, 0.5)
    s := engine.r3d_seq_sample(&p)
    out: engine.R3D_Camera
    engine.r3d_seq_blend_camera(game, s, 0.5, &out)
    testing.expect(t, linalg.length(out.position - [3]f32{5, 3.5, 5}) < 1e-4)
    testing.expect(t, abs(out.fov_y - (1.2 + math.to_radians(f32(30))) / 2) < 1e-4)
    seq_cam := game
    engine.r3d_seq_apply_camera(s, &seq_cam)
    d := math.mod(seq_cam.yaw - game.yaw + 3 * math.PI, 2 * math.PI) - math.PI
    testing.expect(t, abs(out.yaw - (game.yaw + d / 2)) < 1e-4 && abs(d) <= math.PI)
    // a skip drops the weight at once
    engine.r3d_seq_skip(&p)
    testing.expect_value(t, engine.r3d_seq_camera_weight(&p), 0)
}

@(test)
test_cine_tracks_fire_once :: proc(t: ^testing.T) {
    seq := engine.r3d_seq_make("fires", 6, loop = true)
    defer engine.r3d_seq_destroy(&seq)
    engine.r3d_seq_add_event(&seq, 1, "state", "a")
    engine.r3d_seq_add_cue(&seq, 1, "boom")
    engine.r3d_seq_add_line(&seq, 1, 1, "A", "one", "v1", "A")
    engine.r3d_seq_add_line(&seq, 3, 1, "B", "two")
    engine.r3d_seq_add_anim(&seq, 1, "A", "wave")
    engine.r3d_seq_add_move(&seq, 2, 1, "A", {1, 0, 0})
    testing.expect_value(t, engine.r3d_seq_validate(&seq), "")
    p: engine.R3D_Seq_Player
    engine.r3d_seq_play(&p, &seq)
    counts: [engine.R3D_Seq_Fire_Kind]int
    order := make([dynamic]engine.R3D_Seq_Fire_Kind, context.temp_allocator)
    // small steps for one cycle: each fires once; the tie at t = 1 in kind order
    for _ in 0 ..< 359 { for f in engine.r3d_seq_update(&p, 1.0 / 60) { counts[f.kind] += 1; append(&order, f.kind) } }
    testing.expect_value(t, counts[.Event], 1)
    testing.expect_value(t, counts[.Cue], 1)
    testing.expect_value(t, counts[.Line], 2)
    testing.expect_value(t, counts[.Anim], 1)
    testing.expect_value(t, counts[.Move], 1)
    testing.expect(t, len(order) >= 4 && order[0] == .Event && order[1] == .Cue && order[2] == .Line && order[3] == .Anim)
    // one long step over three wraps: each entry once per cycle crossed
    counts = {}
    for f in engine.r3d_seq_update(&p, 18) { counts[f.kind] += 1 }
    testing.expect_value(t, counts[.Line], 6)
    testing.expect_value(t, counts[.Move], 3)
    // a skip: no lines, clips, moves (or cues) fire
    once := engine.r3d_seq_make("once", 6)
    defer engine.r3d_seq_destroy(&once)
    engine.r3d_seq_add_line(&once, 1, 1, "A", "one")
    engine.r3d_seq_add_anim(&once, 2, "A", "wave")
    engine.r3d_seq_add_event(&once, 5, "state", "go", must_fire = true)
    engine.r3d_seq_play(&p, &once)
    fired, ok := engine.r3d_seq_skip(&p)
    testing.expect(t, ok && len(fired) == 1 && fired[0].kind == .Event && fired[0].skipped)
}

@(test)
test_cine_tracks_clock :: proc(t: ^testing.T) {
    seq := engine.r3d_seq_make("clock", 4)
    defer engine.r3d_seq_destroy(&seq)
    engine.r3d_seq_add_cue(&seq, 2, "hit")
    p: engine.R3D_Seq_Player
    engine.r3d_seq_play(&p, &seq)
    engine.r3d_seq_follow_clock(&p, 100) // the stream was at 100 s when the sequence began
    engine.r3d_seq_update_clock(&p, 101.5)
    testing.expect(t, abs(p.time - 1.5) < 1e-4)
    // a clock that went back holds the playhead
    engine.r3d_seq_update_clock(&p, 101)
    testing.expect(t, abs(p.time - 1.5) < 1e-4)
    f := engine.r3d_seq_update_clock(&p, 102.25)
    testing.expect(t, len(f) == 1 && f[0].kind == .Cue)
    testing.expect_value(t, engine.r3d_seq_cue_frame(&p, 2, 48000), u64(102 * 48000))
}

@(test)
test_cine_tracks_json :: proc(t: ^testing.T) {
    seq := engine.r3d_seq_make("json", 12, letterbox = 0.1)
    defer engine.r3d_seq_destroy(&seq)
    seq.blend_in, seq.blend_out = 0.5, 1
    tr := engine.r3d_seq_add_xform_track(&seq, "hero")
    append(&tr.keys, engine.R3D_Seq_Xform_Key{time = 0, position = {1, 0, 1}, rotation = {0, 0, 0, 1}, scale = {1, 1, 1}})
    engine.r3d_seq_add_rail(&seq, 0, 6, {{0, 3, 8}, {4, 3, 6}, {8, 2, 2}}, look_track = "hero", look_offset = {0, 1.6, 0}, fov = 35)
    engine.r3d_seq_add_line(&seq, 1, 2.5, "Handler", "Stay low, \"agent\".", "v1", "handler")
    engine.r3d_seq_add_anim(&seq, 0, "handler", "talk", loop = true, speed = 1, blend = 0.3)
    engine.r3d_seq_add_move(&seq, 6, 2, "agent", {3, 0, 3}, face = 45, from = [3]f32{0, 0, 0})
    text := engine.r3d_seq_to_json(&seq, context.temp_allocator)
    back: engine.R3D_Sequence
    err := engine.r3d_seq_parse(text, &back)
    defer engine.r3d_seq_destroy(&back)
    testing.expectf(t, err == "", "parse: %s\n%s", err, text)
    again := engine.r3d_seq_to_json(&back, context.temp_allocator)
    testing.expect_value(t, again, text)
    testing.expect_value(t, back.lines[0].text, "Stay low, \"agent\".")
    testing.expect(t, back.moves[0].has_from && back.rails[0].look_track == "hero")
    // errors name their place
    bad := []struct{ src, want: string }{
        {`{"version": 1, "duration": 5, "rails": [{"time": 1, "end": 4, "points": [[0, 0, 0]]}]}`, "rails[0].points: a rail needs at least 2 points"},
        {`{"version": 1, "duration": 5, "rails": [{"time": 3, "end": 2, "points": [[0, 0, 0], [1, 0, 0]]}]}`, "rails[0].end: 2 must be after time"},
        {`{"version": 1, "duration": 5, "rails": [{"time": 1, "end": 2, "points": [[0, 0, 0], [1, 0]]}]}`, "rails[0].points[1]: expected 3 numbers"},
        {`{"version": 1, "duration": 5, "rails": [{"time": 1, "end": 2, "look_track": "ghost", "points": [[0, 0, 0], [1, 0, 0]]}]}`, `rails[0].look_track: no transform track "ghost"`},
        {`{"version": 1, "duration": 5, "lines": [{"time": 4, "duration": 3, "text": "late"}]}`, "lines[0].duration: 3 must be above 0 and end inside the sequence"},
        {`{"version": 1, "duration": 5, "lines": [{"time": 1, "duration": 1}]}`, `lines[0]: missing "text"`},
        {`{"version": 1, "duration": 5, "anims": [{"time": 1, "target": "a", "clip": "b", "sped": 2}]}`, `anims[0]: unknown field "sped"`},
        {`{"version": 1, "duration": 5, "moves": [{"time": 1, "duration": 1, "target": "a"}]}`, `moves[0]: missing "to"`},
        {`{"version": 1, "duration": 5, "blend_in": 3, "blend_out": 3}`, "blend_in + blend_out (3 + 3) must fit in the duration (5)"},
    }
    for b in bad {
        s: engine.R3D_Sequence
        e := engine.r3d_seq_parse(b.src, &s)
        testing.expectf(t, strings.contains(e, b.want), "%s\n  got: %q\n  want: %q", b.src, e, b.want)
        engine.r3d_seq_destroy(&s)
    }
}

@(private = "file")
Export_Test :: struct { frames: int, lines_seen: int }

@(test)
test_cine_tracks_export :: proc(t: ^testing.T) {
    seq := engine.r3d_seq_make("bake", 1)
    defer engine.r3d_seq_destroy(&seq)
    engine.r3d_seq_add_fade(&seq, 0, 1)
    engine.r3d_seq_add_fade(&seq, 1, 0)
    engine.r3d_seq_add_line(&seq, 0.25, 0.5, "A", "hello")
    st: Export_Test
    // each frame: grey by the fade amount (so the frames differ and decode back)
    render :: proc(user: rawptr, p: ^engine.R3D_Seq_Player, s: engine.R3D_Seq_Sample, rgba: []u8) -> bool {
        e := (^Export_Test)(user)
        v := u8((1 - s.fade) * 255)
        for i := 0; i < len(rgba); i += 4 { rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3] = v, v, s.line.active ? 255 : 0, 255 }
        e.frames += 1
        return true
    }
    on_fired :: proc(user: rawptr, f: []engine.R3D_Seq_Fired) {
        for x in f { if x.kind == .Line { (^Export_Test)(user).lines_seen += 1 } }
    }
    data, stats := engine.r3d_seq_export(&seq, 32, 16, 24, render, &st, on_fired)
    defer delete(data)
    testing.expect_value(t, stats.frames, 25) // 0 .. 1 s at 24 fps, both ends
    testing.expect_value(t, st.lines_seen, 1)
    testing.expect(t, stats.bytes == len(data) && stats.bytes > 0)
    v, verr := engine.video_open(data)
    defer engine.video_close(&v)
    testing.expect_value(t, verr, engine.Video_Error.None)
    testing.expect_value(t, v.info.frames, 25)
    rgb := make([]u8, 32 * 16 * 3)
    defer delete(rgb)
    for k in 0 ..< 25 { testing.expect(t, engine.video_decode_frame(&v, k, rgb)) }
    // the last frame: fade 0 -> white, no line -> blue 0
    testing.expect(t, rgb[0] == 255 && rgb[2] == 0)
    // t = 0.5 (frame 12: decoded from its key frame on): the line on
    for k in engine.video_key_before(v.info, 12) ..= 12 { testing.expect(t, engine.video_decode_frame(&v, k, rgb)) }
    testing.expectf(t, rgb[2] == 255, "frame 12 rgb %v", rgb[:6])
}
