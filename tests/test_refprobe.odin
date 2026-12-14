package voidengine_test

import "core:math/linalg"
import "core:os"
import "core:testing"
import engine "../src/core"

@(private="file")
box_tris :: proc(out: ^[dynamic]engine.R3D_Tri, mn, mx: [3]f32) {
    c := (mn + mx) * 0.5
    v :: proc(mn, mx: [3]f32, i: int) -> [3]f32 { return {i & 1 != 0 ? mx.x : mn.x, i & 2 != 0 ? mx.y : mn.y, i & 4 != 0 ? mx.z : mn.z} }
    faces := [6][4]int{{0, 2, 6, 4}, {1, 3, 7, 5}, {0, 1, 5, 4}, {2, 3, 7, 6}, {0, 1, 3, 2}, {4, 5, 7, 6}}
    for f in faces {
        q := [4][3]f32{v(mn, mx, f[0]), v(mn, mx, f[1]), v(mn, mx, f[2]), v(mn, mx, f[3])}
        fc := (q[0] + q[1] + q[2] + q[3]) * 0.25
        for tri in ([2][3]int{{0, 1, 2}, {0, 2, 3}}) {
            t := engine.r3d_tri_make(q[tri[0]], q[tri[1]], q[tri[2]], 1)
            if linalg.dot(t.n, fc - c) < 0 { t = engine.r3d_tri_make(q[tri[0]], q[tri[2]], q[tri[1]], 1) }
            append(out, t)
        }
    }
}

// A 4 x 3 x 4 m room of 0.4 m slabs, open on the +x side.
@(private="file")
open_room :: proc() -> engine.R3D_Tri_Mesh {
    tris: [dynamic]engine.R3D_Tri
    T :: f32(0.4)
    box_tris(&tris, {-2 - T, -T, -2 - T}, {2, 0, 2 + T})
    box_tris(&tris, {-2 - T, 3, -2 - T}, {2, 3 + T, 2 + T})
    box_tris(&tris, {-2 - T, 0, -2 - T}, {-2, 3, 2 + T})
    box_tris(&tris, {-2, 0, -2 - T}, {2, 3, -2})
    box_tris(&tris, {-2, 0, 2}, {2, 3, 2 + T})
    return engine.r3d_tri_mesh_build(tris)
}

// Cube faces follow the GL layout: each face centre looks down its axis.
@(test)
test_cube_dir_faces :: proc(t: ^testing.T) {
    want := [6][3]f32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
    for f in 0 ..< 6 { testing.expect(t, engine.r3d_cube_dir(f, 0.5, 0.5) == want[f]) }
    // +x face: s grows toward -z, t toward -y (GL cube-map convention)
    d := engine.r3d_cube_dir(0, 1, 1)
    testing.expect(t, d == [3]f32{1, -1, -1})
}

// Box influence: 1 inside and on the faces (the walls), 0 from fade metres
// outside, linear between.
@(test)
test_refprobe_weight :: proc(t: ^testing.T) {
    mn, mx := [3]f32{-2, 0, -2}, [3]f32{2, 3, 2}
    testing.expect(t, engine.r3d_refprobe_weight({0, 1.5, 0}, mn, mx, 0.5) == 1)
    testing.expect(t, engine.r3d_refprobe_weight({2, 1.5, 0}, mn, mx, 0.5) == 1)
    testing.expect(t, engine.r3d_refprobe_weight({5, 1.5, 0}, mn, mx, 0.5) == 0)
    testing.expect(t, engine.r3d_refprobe_weight({2.5, 1.5, 0}, mn, mx, 0.5) == 0)
    testing.expect(t, abs(engine.r3d_refprobe_weight({2.25, 1.5, 0}, mn, mx, 0.5) - 0.5) < 1e-5)
}

// Parallax correction: from anywhere in the box, a ray toward a wall point
// samples the probe toward that same point.
@(test)
test_refprobe_box_dir :: proc(t: ^testing.T) {
    mn, mx := [3]f32{-2, 0, -2}, [3]f32{2, 3, 2}
    c := [3]f32{0, 1.5, 0}
    wall := [3]f32{2, 2.5, 1}
    for p in ([3][3]f32{{0, 1.5, 0}, {-1.5, 0.5, -1}, {1, 2, 1.5}}) {
        d := linalg.normalize(wall - p)
        got := linalg.normalize(engine.r3d_refprobe_box_dir(p, d, mn, mx, c))
        testing.expect(t, linalg.length(got - linalg.normalize(wall - c)) < 1e-4)
    }
    // at the capture point the direction is unchanged
    d := linalg.normalize([3]f32{0.3, -0.2, 0.9})
    testing.expect(t, linalg.length(linalg.normalize(engine.r3d_refprobe_box_dir(c, d, mn, mx, c)) - d) < 1e-5)
}

// A probe in a room open on +x: the open side is sky (coverage 0), the walls
// return albedo x ambient, the mean coverage is the closed share; the cache
// round-trips and rejects another key.
@(test)
test_refprobe_bake_room :: proc(t: ^testing.T) {
    m := open_room()
    defer engine.r3d_tri_mesh_destroy(&m)
    albedo := [2][3]f32{{0.5, 0.5, 0.5}, {0.5, 0.25, 0.125}}
    env := engine.R3D_Bake_Env{sun_dir = {0, -1, 0}, amb_up = {1, 1, 1}, amb_down = {1, 1, 1}, albedo = albedo[:]}
    p := engine.r3d_refprobe_bake(nil, &m, &env, nil, {0, 1.5, 0}, {-2, 0, -2}, {2, 3, 2}, size = 16, samples = 1)
    defer engine.r3d_refprobe_destroy(&p)
    at :: proc(p: ^engine.R3D_Reflection_Probe, f: int) -> [4]f32 {
        k := ((p.size / 2) * p.size + p.size / 2) * 4
        return {p.data[f][k], p.data[f][k + 1], p.data[f][k + 2], p.data[f][k + 3]}
    }
    testing.expect(t, at(&p, 0) == [4]f32{0, 0, 0, 0})                       // +x: the opening
    testing.expect(t, linalg.length(at(&p, 1) - [4]f32{0.5, 0.25, 0.125, 1}) < 1e-5) // -x wall
    testing.expect(t, at(&p, 2).w == 1 && at(&p, 3).w == 1)                  // ceiling, floor
    cov := engine.r3d_refprobe_coverage(&p)
    testing.expect(t, cov > 0.7 && cov < 0.9)

    key := engine.r3d_refprobe_source_hash(42, nil, p.center, p.box_min, p.box_max, 16, 1)
    testing.expect(t, key != engine.r3d_refprobe_source_hash(43, nil, p.center, p.box_min, p.box_max, 16, 1))
    path := test_tmpfile(test_tmpdir(t, "refprobe"), "probe.bin")
    defer os.remove(path)
    testing.expect(t, engine.r3d_refprobe_save(&p, key, path))
    q, ok := engine.r3d_refprobe_load(path, key)
    defer engine.r3d_refprobe_destroy(&q)
    testing.expect(t, ok && q.size == 16 && q.center == p.center && q.box_max == p.box_max)
    same := true
    for f in 0 ..< 6 { for v, i in p.data[f] { if q.data[f][i] != v { same = false } } }
    testing.expect(t, same)
    _, bad := engine.r3d_refprobe_load(path, key + 1)
    testing.expect(t, !bad)
}

// Live capture order: faces 0..5 of slot 0, then slot 1, one face per due
// frame (interval 2: every other frame); no slots or interval 0 never capture.
@(test)
test_refprobe_live_schedule :: proc(t: ^testing.T) {
    s := engine.R3D_Refprobe_Schedule{count = 2, interval = 2}
    got: [dynamic][2]int
    defer delete(got)
    for f in 0 ..< 26 {
        slot, face, due := engine.r3d_refprobe_schedule_next(&s)
        testing.expectf(t, due == (f % 2 == 0), "frame %d due %v", f, due)
        if due { append(&got, [2]int{slot, face}) }
    }
    testing.expect_value(t, len(got), 13)
    for e, i in got { testing.expect_value(t, e, [2]int{(i / 6) % 2, i % 6}) }
    off := engine.R3D_Refprobe_Schedule{count = 2, interval = 0}
    _, _, due := engine.r3d_refprobe_schedule_next(&off)
    testing.expect(t, !due)
    none := engine.R3D_Refprobe_Schedule{count = 0, interval = 1}
    _, _, due = engine.r3d_refprobe_schedule_next(&none)
    testing.expect(t, !due)
}

// Blending: inside one box the probe has it all, between two overlapping
// boxes they share it (normalised), outside every box the sky reflection is
// all there is. Selection keeps the probes whose boxes hold the camera.
@(test)
test_refprobe_blend_select :: proc(t: ^testing.T) {
    boxes := []engine.R3D_Refprobe_Box{
        {box_min = {0, 0, 0}, box_max = {4, 3, 4}, fade = 0.5},
        {box_min = {3, 0, 0}, box_max = {8, 3, 4}, fade = 0.5},
        {box_min = {20, 0, 20}, box_max = {24, 3, 24}, fade = 0.5},
    }
    w: [3]f32
    sky := engine.r3d_refprobe_blend({1, 1, 1}, boxes, w[:])
    testing.expect_value(t, sky, f32(0))
    testing.expect_value(t, w[0], f32(1))
    sky = engine.r3d_refprobe_blend({3.5, 1, 2}, boxes, w[:])
    testing.expect_value(t, sky, f32(0))
    testing.expectf(t, abs(w[0] + w[1] - 1) < 1e-6 && abs(w[0] - 0.5) < 1e-6, "overlap shares: %v", w)
    sky = engine.r3d_refprobe_blend({12, 1, 12}, boxes, w[:])
    testing.expect_value(t, sky, f32(1))
    testing.expect_value(t, w, [3]f32{0, 0, 0})
    sky = engine.r3d_refprobe_blend({8.25, 1, 2}, boxes, w[:]) // half way through the fade of box 1
    testing.expectf(t, abs(sky - 0.5) < 1e-5 && abs(w[1] - 0.5) < 1e-5, "fade edge: sky %v w %v", sky, w)
    pick: [2]int
    n := engine.r3d_refprobe_select(boxes, {6, 1, 2}, pick[:])
    testing.expect_value(t, n, 2)
    testing.expect_value(t, pick[0], 1) // the box that holds the camera
    testing.expect_value(t, pick[1], 0) // then the nearest centre
    n = engine.r3d_refprobe_select(boxes, {22, 1, 22}, pick[:1])
    testing.expect_value(t, n, 1)
    testing.expect_value(t, pick[0], 2)
}
