package voidengine_test

import "core:encoding/base64"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:testing"
import engine "../src/core"

// A triangle with two morph targets ("up": position and normal deltas,
// "side": position only), default weights {0.25, 0}, and a clip whose
// linear "weights" channel goes {0, 0} -> {1, 0.5} over one second.
@(private = "file")
morph_gltf :: proc() -> string {
    f := [?]f32{
        0, 0, 0,  1, 0, 0,  0, 1, 0,       // positions
        0, 0, 1,  0, 0, 1,  0, 0, 1,       // normals
        0, 1, 0,  0, 1, 0,  0, 2, 0,       // target 0 position deltas
        0, 1, 0,  0, 1, 0,  0, 1, 0,       // target 0 normal deltas
        1, 0, 0,  0, 0, 0,  -1, 0, 0,      // target 1 position deltas
        0, 1,                              // key times
        0, 0,  1, 0.5,                     // key values
    }
    bytes := mem.slice_to_bytes(f[:])
    b64 := base64.encode(bytes, allocator = context.temp_allocator)
    view :: proc(off, len: int) -> string { return fmt.tprintf(`{{"buffer":0,"byteOffset":%d,"byteLength":%d}}`, off, len) }
    vec3 :: proc(v: int, mn, mx: string) -> string {
        return fmt.tprintf(`{{"bufferView":%d,"componentType":5126,"count":3,"type":"VEC3","min":%s,"max":%s}}`, v, mn, mx)
    }
    return fmt.tprintf(`{{"asset":{{"version":"2.0"}},
"buffers":[{{"byteLength":%d,"uri":"data:application/octet-stream;base64,%s"}}],
"bufferViews":[%s,%s,%s,%s,%s,%s,%s],
"accessors":[%s,%s,%s,%s,%s,
 {{"bufferView":5,"componentType":5126,"count":2,"type":"SCALAR","min":[0],"max":[1]}},
 {{"bufferView":6,"componentType":5126,"count":4,"type":"SCALAR"}}],
"meshes":[{{"name":"tri","weights":[0.25,0],"extras":{{"targetNames":["up","side"]}},
  "primitives":[{{"attributes":{{"POSITION":0,"NORMAL":1}},"targets":[{{"POSITION":2,"NORMAL":3}},{{"POSITION":4}}]}}]}}],
"nodes":[{{"name":"tri","mesh":0}}],
"scenes":[{{"nodes":[0]}}],"scene":0,
"animations":[{{"name":"talk","samplers":[{{"input":5,"output":6,"interpolation":"LINEAR"}}],"channels":[{{"sampler":0,"target":{{"node":0,"path":"weights"}}}}]}}]}}`,
        len(bytes), b64,
        view(0, 36), view(36, 36), view(72, 36), view(108, 36), view(144, 36), view(180, 8), view(188, 16),
        vec3(0, "[0,0,0]", "[1,1,0]"), vec3(1, "[0,0,1]", "[0,0,1]"), vec3(2, "[0,1,0]", "[0,2,0]"),
        vec3(3, "[0,1,0]", "[0,1,0]"), vec3(4, "[-1,0,0]", "[1,0,0]"))
}

// glTF morph targets load (names, deltas, default weights, the weights
// channel), the CPU morph matches the formula, and the clip drives the pose.
@(test)
test_morph_gltf_roundtrip :: proc(t: ^testing.T) {
    path := test_tmpfile(test_tmpdir(t, "morph_gltf"), "ve-test-morph.gltf")
    testing.expect(t, os.write_entire_file(path, transmute([]u8)morph_gltf()) == nil)
    defer os.remove(path)
    m, ok := engine.r3d_model_load(path)
    defer engine.r3d_model_destroy(&m)
    testing.expect(t, ok)
    if !ok { return }
    testing.expect_value(t, len(m.prims), 1)
    p := &m.prims[0]
    testing.expect_value(t, len(p.targets), 2)
    testing.expect_value(t, p.targets[0].name, "up")
    testing.expect_value(t, p.targets[1].name, "side")
    testing.expect_value(t, len(p.targets[0].normal), 3)
    testing.expect_value(t, len(p.targets[1].normal), 0)
    testing.expect_value(t, p.weights[0], 0.25)
    testing.expect_value(t, p.targets[0].pos[2], [3]f32{0, 2, 0})
    testing.expect_value(t, len(m.clips), 1)
    testing.expect_value(t, len(m.clips[0].morphs), 1)
    testing.expect_value(t, m.clips[0].morphs[0].count, 2)

    pose: engine.R3D_Model_Pose
    engine.r3d_model_pose_init(&pose, &m)
    defer engine.r3d_model_pose_destroy(&pose)
    testing.expect_value(t, pose.weights[0][0], 0.25) // the mesh default
    testing.expect_value(t, engine.r3d_model_sample_weights(&m, &m.clips[0], 0.5, &pose), 1)
    testing.expect(t, abs(pose.weights[0][0] - 0.5) < 1e-6 && abs(pose.weights[0][1] - 0.25) < 1e-6)

    out: [3]engine.R3D_Skin_Vertex
    engine.r3d_morph_apply(p, pose.weights[0][:], out[:])
    // vertex 2: (0,1,0) + 0.5 * (0,2,0) + 0.25 * (-1,0,0)
    testing.expect(t, abs(out[2].pos.x + 0.25) < 1e-6 && abs(out[2].pos.y - 2) < 1e-6)
    // normals: (0,0,1) + 0.5 * (0,1,0), normalised
    want := 0.5 / math.sqrt(f32(1.25))
    testing.expect(t, abs(out[0].normal.y - want) < 1e-5)
    // the weight API by name
    testing.expect_value(t, engine.r3d_model_set_weight(&m, &pose, "side", 1), 1)
    testing.expect_value(t, engine.r3d_model_get_weight(&m, &pose, "side", 0), 1)
    engine.r3d_model_reset_weights(&m, &pose)
    testing.expect_value(t, pose.weights[0][1], 0)
    // the GPU layout: target 1, vertex 2, position texel
    tex := engine.r3d_morph_texels(p, context.temp_allocator)
    testing.expect_value(t, len(tex), 2 * 3 * 2)
    testing.expect_value(t, tex[(1 * 3 + 2) * 2], [4]f32{-1, 0, 0, 0})
    testing.expect_value(t, tex[(0 * 3 + 1) * 2 + 1], [4]f32{0, 1, 0, 0})
}

// The draw's active set: the largest |weights| first, at most 8, tiny ones out.
@(test)
test_morph_active :: proc(t: ^testing.T) {
    w := [?]f32{0.1, 0, 0.9, -0.5, 0.00005, 0.3, 0.2, 0.7, 0.05, 0.6, 0.4}
    idx, ws, n := engine.r3d_morph_active(w[:])
    testing.expect_value(t, n, engine.R3D_MORPH_MAX_ACTIVE)
    testing.expect_value(t, idx[0], 2)
    testing.expect_value(t, idx[1], 7)
    testing.expect_value(t, idx[2], 9)
    testing.expect_value(t, ws[3], -0.5)
    for i in 1 ..< n { testing.expect(t, abs(ws[i]) <= abs(ws[i - 1])) }
    for i in 0 ..< n { testing.expect(t, idx[i] != 1 && idx[i] != 4 && idx[i] != 8) } // 0.05 lost to the 8 larger
    _, _, n2 := engine.r3d_morph_active([]f32{0, 0.00001})
    testing.expect_value(t, n2, 0)
}

// Step, linear and cubic weight tracks, clamped outside their keys.
@(test)
test_morph_track_interp :: proc(t: ^testing.T) {
    times := [?]f32{0, 1}
    lin_v := [?]f32{0, 1, 1, 0}
    tr := engine.R3D_Morph_Track{interp = .Linear, count = 2, times = times[:], values = lin_v[:]}
    out: [2]f32
    engine.r3d_morph_track_sample(&tr, 0.25, out[:])
    testing.expect(t, abs(out[0] - 0.25) < 1e-6 && abs(out[1] - 0.75) < 1e-6)
    engine.r3d_morph_track_sample(&tr, 5, out[:])
    testing.expect_value(t, out, [2]f32{1, 0})
    tr.interp = .Step
    engine.r3d_morph_track_sample(&tr, 0.99, out[:])
    testing.expect_value(t, out, [2]f32{0, 1})
    // cubic: {in, value, out} per key; zero tangents give smoothstep
    cub := [?]f32{0, 0, 0, 0, 0, 0,   0, 0, 1, 1, 0, 0}
    tr = {interp = .Cubic, count = 2, times = times[:], values = cub[:]}
    engine.r3d_morph_track_sample(&tr, 0.25, out[:])
    want := f32(0.25 * 0.25 * (3 - 2 * 0.25))
    testing.expect(t, abs(out[0] - want) < 1e-6 && abs(out[1] - want) < 1e-6)
}

// Visemes from text: one key per sound at the typewriter's rate, digraphs
// merged, rests at spaces and punctuation, a rest at the end; crossfades.
@(test)
test_viseme_timing :: proc(t: ^testing.T) {
    keys: [dynamic]engine.R3D_Viseme_Key
    defer delete(keys)
    n := engine.r3d_visemes_from_text(&keys, "Mama, see.", 1, 10)
    want := [?]struct { t: f32, v: engine.R3D_Viseme }{
        {1.0, .MBP}, {1.1, .AA}, {1.2, .MBP}, {1.3, .AA}, {1.4, .Rest}, {1.6, .S}, {1.7, .EE}, {1.9, .Rest},
    }
    testing.expect_value(t, n, len(want))
    for w, i in want {
        if i >= len(keys) { break }
        testing.expectf(t, abs(keys[i].time - w.t) < 1e-5 && keys[i].viseme == w.v, "key %d: %v at %.3f, want %v at %.3f", i, keys[i].viseme, keys[i].time, w.v, w.t)
    }
    // before the line: rest; at a key + the blend: that viseme exactly; halfway: between
    testing.expect_value(t, engine.r3d_viseme_mouth_at(keys[:], 0.5), [4]f32{})
    testing.expect_value(t, engine.r3d_viseme_mouth_at(keys[:], 1.1 + engine.R3D_VISEME_BLEND), engine.R3D_VISEME_MOUTH[.AA])
    mid := engine.r3d_viseme_mouth_at(keys[:], 1.1 + engine.R3D_VISEME_BLEND / 2)
    testing.expect(t, abs(mid[0] - 0.4) < 1e-5 && abs(mid[3] - 0.5) < 1e-5) // MBP {0,0,0,1} -> AA {0.8,..}
    testing.expect_value(t, engine.r3d_viseme_mouth_at(keys[:], 3), [4]f32{})
    // digraphs and doubled letters
    clear(&keys)
    engine.r3d_visemes_from_text(&keys, "the shoe", 0, 20)
    testing.expect_value(t, keys[0].viseme, engine.R3D_Viseme.LTD)
    testing.expect_value(t, keys[1].viseme, engine.R3D_Viseme.EE)
    testing.expect(t, abs(keys[1].time - 0.1) < 1e-6) // "e" is the third letter
    testing.expect_value(t, keys[3].viseme, engine.R3D_Viseme.S)
    testing.expect_value(t, keys[4].viseme, engine.R3D_Viseme.OO)
}

// Lip-sync from samples: silence keeps the mouth shut, a voiced dark tone
// opens and rounds it, a bright one opens and spreads it.
@(test)
test_lipsync_pcm :: proc(t: ^testing.T) {
    RATE :: 22050
    pcm := make([dynamic]i16, 0, RATE * 2)
    defer delete(pcm)
    seg :: proc(pcm: ^[dynamic]i16, seconds, hz, amp: f32) {
        for k in 0 ..< int(seconds * RATE) {
            append(pcm, i16(amp * 32767 * math.sin(2 * math.PI * hz * f32(k) / RATE)))
        }
    }
    seg(&pcm, 0.3, 0, 0)
    seg(&pcm, 0.4, 200, 0.5)
    seg(&pcm, 0.3, 0, 0)
    seg(&pcm, 0.4, 3000, 0.5)
    tr := engine.r3d_lipsync_from_pcm(pcm[:], RATE)
    defer engine.r3d_lipsync_destroy(&tr)
    testing.expect(t, len(tr.mouth) >= 80)
    testing.expect(t, engine.r3d_lipsync_level_at(&tr, 0.15) < 0.01)
    dark := engine.r3d_lipsync_mouth_at(&tr, 0.55)
    testing.expect(t, engine.r3d_lipsync_level_at(&tr, 0.55) > 0.8)
    testing.expect(t, dark[0] > 0.6 && dark[2] > 0.5 && dark[1] < 0.05)
    testing.expect(t, engine.r3d_lipsync_level_at(&tr, 0.95) < 0.05) // the release has closed it
    bright := engine.r3d_lipsync_mouth_at(&tr, 1.25)
    testing.expect(t, bright[0] > 0.6 && bright[1] > 0.4 && bright[2] < 0.05)
    testing.expect_value(t, engine.r3d_lipsync_mouth_at(&tr, 9), [4]f32{})
}

// Blinks: deterministic per seed, 2.2 .. 5 s apart, each about 0.22 s, fully shut.
@(test)
test_face_blinks :: proc(t: ^testing.T) {
    count := 0
    shut, prev: f32
    first := f32(-1)
    for i in 0 ..< 20000 {
        tt := f32(i) * 0.001
        k := engine.r3d_face_blink_at(7, tt)
        if k > 0 && prev == 0 { count += 1; if first < 0 { first = tt } }
        shut = max(shut, k)
        prev = k
    }
    testing.expect(t, count >= 4 && count <= 9)
    testing.expect(t, first >= 0.5 && first <= 2.5)
    testing.expect_value(t, shut, 1)
    testing.expect_value(t, engine.r3d_face_blink_at(7, 3.21), engine.r3d_face_blink_at(7, 3.21))
    differ := false
    for i in 0 ..< 200 { if engine.r3d_face_blink_at(7, f32(i) * 0.1) != engine.r3d_face_blink_at(8, f32(i) * 0.1) { differ = true } }
    testing.expect(t, differ)
}

// The procedural head: eight named targets, the jaw opens the lower face only,
// a blink moves one side only; the face controller drives them and writes
// the pose.
@(test)
test_face_head_and_controller :: proc(t: ^testing.T) {
    m: engine.R3D_Model
    defer engine.r3d_model_destroy(&m)
    parts := engine.r3d_face_head_build(&m)
    face: engine.R3D_Face
    engine.r3d_face_init(&face, 3)
    defer engine.r3d_face_destroy(&face)
    testing.expect_value(t, engine.r3d_face_bind(&face, &m), 8)
    testing.expect_value(t, face.prim, parts.head)
    head := &m.prims[parts.head]
    jaw := &head.targets[face.target[.Jaw_Open]]
    drop: f32 = 0
    for d, v in jaw.pos {
        drop = min(drop, d.y)
        if head.vertices[v].pos.y > parts.center.y + 0.02 { testing.expect(t, abs(d.y) < 1e-6) } // above the eyes nothing moves
    }
    testing.expect(t, drop < -0.02)
    bl := &head.targets[face.target[.Blink_L]]
    moved := 0
    for d, v in bl.pos {
        if d.x * d.x + d.y * d.y + d.z * d.z > 1e-10 {
            moved += 1
            testing.expect(t, head.vertices[v].pos.x > 0) // the face's left is +x
        }
    }
    testing.expect(t, moved > 4)
    testing.expect(t, len(head.targets) * len(head.vertices) * 2 <= 65536) // fits the minimum texture buffer

    // speaking: "Mama" at t = 0, 10 letters a second
    face.blinks = false
    engine.r3d_face_say(&face, "Mama", 0, 10)
    w := engine.r3d_face_eval(&face, 0.08)
    testing.expect(t, w[.Closed] > 0.99 && w[.Jaw_Open] < 0.01)
    w = engine.r3d_face_eval(&face, 0.18)
    testing.expect(t, w[.Jaw_Open] > 0.79)
    w = engine.r3d_face_eval(&face, 2)
    testing.expect(t, w[.Jaw_Open] == 0 && w[.Closed] == 0)
    engine.r3d_face_set_expression(&face, .Smile, 2, 0.2)
    w = engine.r3d_face_eval(&face, 2.1)
    testing.expect(t, w[.Smile] > 0.3 && w[.Smile] < 0.6)
    w = engine.r3d_face_eval(&face, 2.5)
    testing.expect(t, abs(w[.Smile] - 0.85) < 1e-5)
    // write into a pose
    pose: engine.R3D_Model_Pose
    engine.r3d_model_pose_init(&pose, &m)
    defer engine.r3d_model_pose_destroy(&pose)
    testing.expect(t, engine.r3d_face_write(&face, &pose))
    testing.expect(t, abs(engine.r3d_model_get_weight(&m, &pose, "smile", parts.head) - 0.85) < 1e-5)
    // with a silent voice track the text no longer opens the jaw far
    silent := engine.R3D_Lipsync_Track{hop = 0.1}
    defer engine.r3d_lipsync_destroy(&silent)
    for _ in 0 ..< 20 { append(&silent.mouth, [4]f32{}); append(&silent.level, 0) }
    engine.r3d_face_say(&face, "Mama", 3, 10)
    engine.r3d_face_say_audio(&face, &silent, 3, .Both)
    w = engine.r3d_face_eval(&face, 3.18)
    testing.expect(t, w[.Jaw_Open] < 0.25)
}
