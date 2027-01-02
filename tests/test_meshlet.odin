package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:testing"
import engine "../src/core"

meshlet_test_vertex :: proc(x, y, z: f32) -> engine.R3D_Skin_Vertex {
    v: engine.R3D_Skin_Vertex
    v.pos = {x, y, z}
    return v
}

meshlet_test_key :: proc(a, b, c: u32) -> [3]u32 {
    k := [3]u32{a, b, c}
    if k.x > k.y { k.x, k.y = k.y, k.x }
    if k.y > k.z { k.y, k.z = k.z, k.y }
    if k.x > k.y { k.x, k.y = k.y, k.x }
    return k
}

meshlet_test_source_keys :: proc(indices: []u32) -> [dynamic][3]u32 {
    keys := make([dynamic][3]u32, context.temp_allocator)
    for i := 0; i < len(indices); i += 3 {
        append(&keys, meshlet_test_key(indices[i], indices[i + 1], indices[i + 2]))
    }
    return keys
}

meshlet_test_packed_keys :: proc(mesh: ^engine.R3D_Meshlet_Mesh) -> [dynamic][3]u32 {
    keys := make([dynamic][3]u32, context.temp_allocator)
    for m in mesh.meshlets {
        for t in 0 ..< int(m.triangle_count) {
            var_source: [3]u32
            for c in 0 ..< 3 {
                local := mesh.indices[int(m.index_offset) + t * 3 + c]
                var_source[c] = mesh.vertex_remap[int(m.vertex_offset + local)]
            }
            append(&keys, meshlet_test_key(var_source[0], var_source[1], var_source[2]))
        }
    }
    return keys
}

meshlet_test_sort_keys :: proc(keys: [][3]u32) {
    slice.sort_by(keys, proc(a, b: [3]u32) -> bool {
        if a.x != b.x { return a.x < b.x }
        if a.y != b.y { return a.y < b.y }
        return a.z < b.z
    })
}

meshlet_test_expect_same_triangles :: proc(t: ^testing.T, mesh: ^engine.R3D_Meshlet_Mesh, indices: []u32) {
    expected := meshlet_test_source_keys(indices)
    actual := meshlet_test_packed_keys(mesh)
    meshlet_test_sort_keys(expected[:])
    meshlet_test_sort_keys(actual[:])
    testing.expect_value(t, len(actual), len(expected))
    for i in 0 ..< min(len(actual), len(expected)) {
        testing.expect_value(t, actual[i], expected[i])
    }
}

@(test)
test_meshlet_packing :: proc(t: ^testing.T) {
    vertices := make([dynamic]engine.R3D_Skin_Vertex, context.temp_allocator)
    for z in 0 ..< 3 {
        for x in 0 ..< 3 {
            append(&vertices, meshlet_test_vertex(f32(x), 0, f32(z)))
        }
    }
    indices := make([dynamic]u32, context.temp_allocator)
    for z in 0 ..< 2 {
        for x in 0 ..< 2 {
            a := u32(z * 3 + x)
            b, c, d := a + 1, a + 3, a + 4
            append(&indices, a, c, b, b, c, d)
        }
    }
    original_indices := make([]u32, len(indices), context.temp_allocator)
    copy(original_indices, indices[:])
    mesh, ok := engine.r3d_meshlets_build(vertices[:], indices[:], context.temp_allocator)
    defer engine.r3d_meshlets_destroy(&mesh)
    testing.expect(t, ok)
    testing.expect_value(t, len(mesh.meshlets), 1)
    testing.expect_value(t, len(mesh.vertex_remap), 9)
    testing.expect_value(t, len(mesh.indices), 24)
    m := mesh.meshlets[0]
    testing.expect_value(t, m.vertex_count, 9)
    testing.expect_value(t, m.triangle_count, 8)
    testing.expect(t, linalg.length(m.center - [3]f32{1, 0, 1}) < 1e-5)
    testing.expect(t, abs(m.radius - linalg.sqrt(f32(2))) < 1e-5)
    testing.expect(t, linalg.length(m.cone_axis - [3]f32{0, 1, 0}) < 1e-5)
    testing.expect(t, abs(m.cone_cutoff - 1) < 1e-5)
    for local in mesh.indices {
        testing.expect(t, local < m.vertex_count)
        source := mesh.vertex_remap[m.vertex_offset + local]
        p := vertices[source].pos
        testing.expect(t, linalg.length(p - m.center) <= m.radius + 1e-5)
    }
    meshlet_test_expect_same_triangles(t, &mesh, indices[:])
    for i in 0 ..< len(indices) { testing.expect_value(t, indices[i], original_indices[i]) }
    second, second_ok := engine.r3d_meshlets_build(vertices[:], indices[:], context.temp_allocator)
    defer engine.r3d_meshlets_destroy(&second)
    testing.expect(t, second_ok)
    testing.expect_value(t, len(second.meshlets), len(mesh.meshlets))
    testing.expect_value(t, len(second.vertex_remap), len(mesh.vertex_remap))
    testing.expect_value(t, len(second.indices), len(mesh.indices))
    for i in 0 ..< len(mesh.meshlets) { testing.expect_value(t, second.meshlets[i], mesh.meshlets[i]) }
    for i in 0 ..< len(mesh.vertex_remap) { testing.expect_value(t, second.vertex_remap[i], mesh.vertex_remap[i]) }
    for i in 0 ..< len(mesh.indices) { testing.expect_value(t, second.indices[i], mesh.indices[i]) }
}

@(test)
test_meshlet_limits_and_validation :: proc(t: ^testing.T) {
    vertices := [3]engine.R3D_Skin_Vertex{
        meshlet_test_vertex(0, 0, 0),
        meshlet_test_vertex(1, 0, 0),
        meshlet_test_vertex(0, 0, 1),
    }
    repeated := make([dynamic]u32, context.temp_allocator)
    for _ in 0 ..< 130 { append(&repeated, 0, 2, 1) }
    mesh, ok := engine.r3d_meshlets_build(vertices[:], repeated[:], context.temp_allocator)
    defer engine.r3d_meshlets_destroy(&mesh)
    testing.expect(t, ok)
    testing.expect_value(t, len(mesh.meshlets), 2)
    testing.expect_value(t, mesh.meshlets[0].triangle_count, 124)
    testing.expect_value(t, mesh.meshlets[1].triangle_count, 6)
    testing.expect_value(t, mesh.meshlets[0].vertex_count, 3)
    testing.expect_value(t, len(mesh.indices), 130 * 3)
    meshlet_test_expect_same_triangles(t, &mesh, repeated[:])

    unique_vertices := make([dynamic]engine.R3D_Skin_Vertex, context.temp_allocator)
    unique_indices := make([dynamic]u32, context.temp_allocator)
    for i in 0 ..< 25 {
        base := u32(len(unique_vertices))
        x := f32(i * 3)
        append(&unique_vertices, meshlet_test_vertex(x, 0, 0), meshlet_test_vertex(x + 1, 0, 0), meshlet_test_vertex(x, 0, 1))
        append(&unique_indices, base, base + 2, base + 1)
    }
    unique_mesh, unique_ok := engine.r3d_meshlets_build(unique_vertices[:], unique_indices[:], context.temp_allocator)
    defer engine.r3d_meshlets_destroy(&unique_mesh)
    testing.expect(t, unique_ok)
    total := 0
    for m in unique_mesh.meshlets {
        testing.expect(t, m.vertex_count <= engine.R3D_MESHLET_MAX_VERTICES)
        testing.expect(t, m.triangle_count <= engine.R3D_MESHLET_MAX_TRIANGLES)
        total += int(m.triangle_count)
    }
    testing.expect_value(t, total, 25)
    testing.expect_value(t, len(unique_mesh.meshlets), 2)
    meshlet_test_expect_same_triangles(t, &unique_mesh, unique_indices[:])

    _, trailing_ok := engine.r3d_meshlets_build(vertices[:], []u32{0, 1}, context.temp_allocator)
    testing.expect(t, !trailing_ok)
    _, range_ok := engine.r3d_meshlets_build(vertices[:], []u32{0, 1, 3}, context.temp_allocator)
    testing.expect(t, !range_ok)
    nonfinite := vertices
    nonfinite[0].pos.x = math.nan_f32()
    _, finite_ok := engine.r3d_meshlets_build(nonfinite[:], []u32{0, 2, 1}, context.temp_allocator)
    testing.expect(t, !finite_ok)
    empty, empty_ok := engine.r3d_meshlets_build(vertices[:], nil, context.temp_allocator)
    defer engine.r3d_meshlets_destroy(&empty)
    testing.expect(t, empty_ok && len(empty.meshlets) == 0 && len(empty.indices) == 0)
}

@(test)
test_meshlet_simple_vertices :: proc(t: ^testing.T) {
    vertices := [3]engine.R3D_Vertex{}
    vertices[0].pos = {0, 0, 0}
    vertices[1].pos = {1, 0, 0}
    vertices[2].pos = {0, 0, 1}
    indices := []u32{0, 2, 1}
    mesh, ok := engine.r3d_meshlets_build(vertices[:], indices, context.temp_allocator)
    defer engine.r3d_meshlets_destroy(&mesh)
    testing.expect(t, ok)
    testing.expect_value(t, len(mesh.meshlets), 1)
    testing.expect(t, linalg.length(mesh.meshlets[0].cone_axis - [3]f32{0, 1, 0}) < 1e-5)
    meshlet_test_expect_same_triangles(t, &mesh, indices)
}

@(test)
test_meshlet_visibility :: proc(t: ^testing.T) {
    vertices := [3]engine.R3D_Skin_Vertex{
        meshlet_test_vertex(0, 0, 0),
        meshlet_test_vertex(1, 0, 0),
        meshlet_test_vertex(0, 1, 0),
    }
    indices := []u32{0, 1, 2}
    mesh, ok := engine.r3d_meshlets_build(vertices[:], indices, context.temp_allocator)
    defer engine.r3d_meshlets_destroy(&mesh)
    testing.expect(t, ok)
    m := &mesh.meshlets[0]
    testing.expect(t, linalg.length(m.cone_axis - [3]f32{0, 0, 1}) < 1e-5)
    front := [3]f32{0.5, 0.5, 5}
    back := [3]f32{0.5, 0.5, -5}
    testing.expect(t, engine.r3d_meshlet_cone_visible(m, front))
    testing.expect(t, !engine.r3d_meshlet_cone_visible(m, back))

    frustum := engine.r3d_frustum_from_matrix(linalg.MATRIX4F32_IDENTITY)
    testing.expect(t, engine.r3d_meshlet_visible(m, &frustum, front))
    testing.expect(t, !engine.r3d_meshlet_visible(m, &frustum, back))
    testing.expect(t, engine.r3d_meshlet_visible(m, &frustum, back, false))
    outside := m^
    outside.center = {100, 100, 100}
    testing.expect(t, !engine.r3d_meshlet_visible(&outside, &frustum, front))
    inside := m^
    inside.radius = 10
    testing.expect(t, engine.r3d_meshlet_cone_visible(&inside, back))
    mixed := m^
    mixed.cone_cutoff = -1
    testing.expect(t, engine.r3d_meshlet_cone_visible(&mixed, back))
}

@(test)
test_meshlet_mixed_and_degenerate_cones :: proc(t: ^testing.T) {
    vertices := [3]engine.R3D_Skin_Vertex{
        meshlet_test_vertex(0, 0, 0),
        meshlet_test_vertex(1, 0, 0),
        meshlet_test_vertex(0, 0, 1),
    }
    indices := []u32{0, 2, 1, 0, 1, 2, 0, 0, 0}
    mesh, ok := engine.r3d_meshlets_build(vertices[:], indices, context.temp_allocator)
    defer engine.r3d_meshlets_destroy(&mesh)
    testing.expect(t, ok)
    testing.expect_value(t, len(mesh.meshlets), 1)
    m := mesh.meshlets[0]
    testing.expect(t, linalg.length(m.cone_axis) < 1e-6)
    testing.expect_value(t, m.cone_cutoff, -1)
    meshlet_test_expect_same_triangles(t, &mesh, indices)
}
