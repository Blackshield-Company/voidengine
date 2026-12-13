package voidengine_test

import "core:math/rand"
import "core:os"
import "core:testing"
import engine "../src/core"

// Twelve outward-facing triangles of an axis-aligned box.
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
            if (t.n.x * (fc.x - c.x) + t.n.y * (fc.y - c.y) + t.n.z * (fc.z - c.z)) < 0 {
                t = engine.r3d_tri_make(q[tri[0]], q[tri[2]], q[tri[1]], 1)
            }
            append(out, t)
        }
    }
}

// A 4 x 3 x 4 m room of 0.4 m thick slabs (floor, ceiling, three walls),
// open on the +x side.
@(private="file")
room_mesh :: proc() -> engine.R3D_Tri_Mesh {
    tris: [dynamic]engine.R3D_Tri
    T :: f32(0.4)
    box_tris(&tris, {-2 - T, -T, -2 - T}, {2, 0, 2 + T})     // floor
    box_tris(&tris, {-2 - T, 3, -2 - T}, {2, 3 + T, 2 + T})  // ceiling
    box_tris(&tris, {-2 - T, 0, -2 - T}, {-2, 3, 2 + T})     // -x wall
    box_tris(&tris, {-2, 0, -2 - T}, {2, 3, -2})             // -z wall
    box_tris(&tris, {-2, 0, 2}, {2, 3, 2 + T})               // +z wall
    return engine.r3d_tri_mesh_build(tris)
}

// The BVH ray cast finds the same closest hit as testing every triangle.
@(test)
test_tri_mesh_raycast :: proc(t: ^testing.T) {
    m := room_mesh()
    defer engine.r3d_tri_mesh_destroy(&m)
    r := rand.create(7)
    context.random_generator = rand.default_random_generator(&r)
    for _ in 0 ..< 500 {
        o := [3]f32{rand.float32_range(-4, 4), rand.float32_range(-1, 4), rand.float32_range(-4, 4)}
        d := [3]f32{rand.float32_range(-1, 1), rand.float32_range(-1, 1), rand.float32_range(-1, 1)}
        if d.x * d.x + d.y * d.y + d.z * d.z < 1e-3 { continue }
        best := f32(100)
        bhit := false
        for &tri in m.tris {
            if tt, ok := engine.r3d_ray_tri(o, d, &tri); ok && tt <= best { best = tt; bhit = true }
        }
        tt, _, _, hit := engine.r3d_tri_mesh_raycast(&m, o, d, 100)
        testing.expect_value(t, hit, bhit)
        if hit && bhit { testing.expectf(t, abs(tt - best) < 1e-4, "t %f vs %f", tt, best) }
    }
    // a ray from inside a slab leaves through a back face
    _, _, back, hit := engine.r3d_tri_mesh_raycast(&m, {0, 1.5, 2.2}, {0, 0, 1}, 10)
    testing.expect(t, hit && back)
}

// Phase 9d: visibility is low under the ceiling, directional toward the open
// side, 1 in the open, and solid voxels are filled from their neighbours.
@(test)
test_skyvis_room :: proc(t: ^testing.T) {
    m := room_mesh()
    defer engine.r3d_tri_mesh_destroy(&m)
    sv := engine.r3d_skyvis_bake(&m, {-3.5, -0.5, -3.5}, {4.5, 4.5, 3.5}, 0.25, 128)
    defer engine.r3d_skyvis_destroy(&sv)
    testing.expect_value(t, sv.res, [3]int{32, 20, 28})
    up := engine.r3d_skyvis_eval(&sv, {0, 1.5, 0}, {0, 1, 0})
    open_side := engine.r3d_skyvis_eval(&sv, {0, 1.5, 0}, {1, 0, 0})
    back_wall := engine.r3d_skyvis_eval(&sv, {0, 1.5, 0}, {-1, 0, 0})
    roof := engine.r3d_skyvis_eval(&sv, {0, 3.9, 0}, {0, 1, 0})
    testing.expectf(t, up < 0.25, "under the ceiling, facing up: %f", up)
    testing.expectf(t, open_side > 0.3, "facing the open side: %f (exact form factor 0.48)", open_side)
    testing.expectf(t, back_wall < 0.1, "facing the back wall: %f", back_wall)
    testing.expectf(t, roof > 0.9, "on the roof: %f", roof)
    testing.expect_value(t, engine.r3d_skyvis_eval(&sv, {50, 0, 0}, {0, 1, 0}), 1)
    // the inner face of the back wall, facing the opening (exact form factor
    // 0.20): no black bleeding in from the wall's core, so about what a
    // point half a metre into the room sees
    wall := engine.r3d_skyvis_eval(&sv, {-1.95, 1.5, 0}, {1, 0, 0})
    room := engine.r3d_skyvis_eval(&sv, {-1.45, 1.5, 0}, {1, 0, 0})
    testing.expectf(t, wall > 0.1 && wall > 0.8 * room, "back wall inner face: %f (0.5 m in: %f)", wall, room)
}

@(test)
test_skyvis_bake_roundtrip :: proc(t: ^testing.T) {
    m := room_mesh()
    defer engine.r3d_tri_mesh_destroy(&m)
    bmin, bmax := [3]f32{-3, -0.5, -3}, [3]f32{3, 4, 3}
    sv := engine.r3d_skyvis_bake(&m, bmin, bmax, 0.5, 64)
    defer engine.r3d_skyvis_destroy(&sv)
    key := engine.r3d_skyvis_source_hash(&m, bmin, bmax, 0.5, 64)
    testing.expect(t, key != engine.r3d_skyvis_source_hash(&m, bmin, bmax, 0.4, 64))
    path := test_tmpfile(test_tmpdir(t, "skyvis"), "skyvis.bin")
    defer os.remove(path)
    testing.expect(t, engine.r3d_skyvis_save(&sv, key, path))
    got, ok := engine.r3d_skyvis_load(path, key)
    defer engine.r3d_skyvis_destroy(&got)
    testing.expect(t, ok)
    testing.expect_value(t, got.res, sv.res)
    testing.expect_value(t, got.origin, sv.origin)
    same := len(got.data) == len(sv.data)
    for i in 0 ..< min(len(got.data), len(sv.data)) { if got.data[i] != sv.data[i] { same = false; break } }
    testing.expect(t, same)
    _, stale := engine.r3d_skyvis_load(path, key + 1)
    testing.expect(t, !stale)
    // the job pool splits the slices; the result is the same
    js: engine.Job_System
    engine.jobs_init(&js, 3)
    defer engine.jobs_destroy(&js)
    par := engine.r3d_skyvis_bake(&m, bmin, bmax, 0.5, 64, &js)
    defer engine.r3d_skyvis_destroy(&par)
    same = len(par.data) == len(sv.data)
    for i in 0 ..< min(len(par.data), len(sv.data)) { if par.data[i] != sv.data[i] { same = false; break } }
    testing.expect(t, same)
}
