package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

// Phase 8h: the CPU mirror of the GPU instance cull. The world sphere follows
// the instance matrix and its largest axis scale (plus the sway pad); spheres
// ahead survive, spheres behind the eye or past the far plane do not.
@(test)
test_cull_instance :: proc(t: ^testing.T) {
    cam: engine.R3D_Camera
    cam.fov_y = math.PI / 2
    cam.near_z = 0.1
    cam.far_z = 100
    fr := engine.r3d_frustum_from_matrix(engine.r3d_camera_view_proj(&cam, 1, false))

    ahead := linalg.matrix4_translate_f32({0, 0, -10}) * linalg.matrix4_scale_f32({1, 3, 2})
    c, r, vis := engine.r3d_cull_instance(ahead, {0, 1, 0}, 1, &fr)
    testing.expect(t, vis)
    testing.expect(t, abs(c.x) < 1e-4 && abs(c.y - 3) < 1e-4 && abs(c.z + 10) < 1e-4)
    testing.expect(t, abs(r - (3 + engine.GL3D_CULL_PAD)) < 1e-4)

    _, _, behind := engine.r3d_cull_instance(linalg.matrix4_translate_f32({0, 0, 10}), {}, 1, &fr)
    testing.expect(t, !behind)
    _, _, far := engine.r3d_cull_instance(linalg.matrix4_translate_f32({0, 0, -200}), {}, 1, &fr)
    testing.expect(t, !far)
    // Just outside the side plane, but the padded radius still reaches in.
    _, _, edge := engine.r3d_cull_instance(linalg.matrix4_translate_f32({10.3, 0, -10}), {}, 0.01, &fr)
    testing.expect(t, edge)
}

// Phase 8i: the cone test widens by the angle the sphere spans from the eye,
// so a large meshlet seen from close by is kept where a centre-only test
// would drop it; far away the same direction is still culled.
@(test)
test_cone_visible_spread :: proc(t: ^testing.T) {
    axis := [3]f32{0, 0, 1}
    // camera behind the face plane, 45 degrees off the back direction
    dir := linalg.normalize([3]f32{0.7071, 0, -0.7071})
    testing.expect(t, !engine.r3d_cone_visible(axis, 1, {}, 0.01, dir * 100))
    testing.expect(t, engine.r3d_cone_visible(axis, 1, {}, 1, dir * 1.2)) // asin(1/1.2) = 56 deg > 45
    testing.expect(t, !engine.r3d_cone_visible(axis, 1, {}, 1, dir * 2))  // asin(0.5) = 30 deg < 45
    testing.expect(t, engine.r3d_cone_visible(axis, 1, {}, 1, {0, 0, 0.5})) // inside the sphere
    testing.expect(t, engine.r3d_cone_visible(axis, -1, {}, 1, {0, 0, -50})) // cone disabled
    // a 60 degree half-angle cone (cutoff 0.5) plus 33 degrees of spread passes 90: always kept
    testing.expect(t, engine.r3d_cone_visible(axis, 0.5, {}, 1.1, {0, 0, -2}))
    testing.expect(t, !engine.r3d_cone_visible(axis, 0.5, {}, 0.01, {0, 0, -2}))
}

// The meshlet-ordered index buffer holds every source triangle exactly once,
// and each meshlet's range is [index_offset, index_offset + 3 x triangles).
@(test)
test_meshlets_source_indices :: proc(t: ^testing.T) {
    N :: 20
    verts := make([dynamic]engine.R3D_Skin_Vertex, context.temp_allocator)
    idx := make([dynamic]u32, context.temp_allocator)
    for y in 0 ..= N { for x in 0 ..= N {
        v: engine.R3D_Skin_Vertex
        v.pos = {f32(x), f32((x * 7 + y * 3) % 5) * 0.1, f32(y)}
        append(&verts, v)
    } }
    for y in 0 ..< N { for x in 0 ..< N {
        a := u32(y * (N + 1) + x)
        append(&idx, a, a + 1, a + N + 1, a + 1, a + N + 2, a + N + 1)
    } }
    mesh, ok := engine.r3d_meshlets_build(verts[:], idx[:], context.temp_allocator)
    testing.expect(t, ok)
    defer engine.r3d_meshlets_destroy(&mesh)
    testing.expect(t, len(mesh.meshlets) > 1)
    out := engine.r3d_meshlets_source_indices(&mesh, context.temp_allocator)
    testing.expect_value(t, len(out), len(idx))
    key :: proc(i: []u32) -> [3]u32 { // rotation-invariant (winding kept)
        k := [3]u32{i[0], i[1], i[2]}
        for k[0] > k[1] || k[0] > k[2] { k = {k[1], k[2], k[0]} }
        return k
    }
    seen := make(map[[3]u32]int, context.temp_allocator)
    for tri in 0 ..< len(idx) / 3 { seen[key(idx[tri * 3:][:3])] += 1 }
    next := u32(0)
    for &ml in mesh.meshlets {
        testing.expect_value(t, ml.index_offset, next)
        next += ml.triangle_count * 3
        for tri in 0 ..< ml.triangle_count {
            k := key(out[ml.index_offset + tri * 3:][:3])
            testing.expect(t, seen[k] == 1)
            seen[k] -= 1
        }
    }
    for _, c in seen { testing.expect_value(t, c, 0) }
}
