package voidengine_test

import "core:math"
import "core:strings"
import "core:testing"
import engine "../src/core"

// A finely tessellated sphere-ish grid: clustering must cut triangles, keep
// the bounds, keep every index valid, and keep the material/node.
@(private="file")
lod_grid_prim :: proc(n: int) -> (p: engine.R3D_Model_Prim) {
    p.name = strings.clone("grid")
    p.skin = -1
    p.node = 3
    p.material = 2
    for j in 0 ..= n {
        for i in 0 ..= n {
            u := f32(i) / f32(n); v := f32(j) / f32(n)
            y := math.sin(u * math.PI) * math.sin(v * math.PI) // a bump
            append(&p.vertices, engine.R3D_Skin_Vertex{pos = {u * 4, y, v * 4}, normal = {0, 1, 0}, uv = {u, v}})
        }
    }
    for j in 0 ..< n {
        for i in 0 ..< n {
            a := u32(j * (n + 1) + i)
            append(&p.indices, a, a + u32(n + 1), a + 1, a + 1, a + u32(n + 1), a + u32(n + 2))
        }
    }
    p.bounds_min = {0, 0, 0}
    p.bounds_max = {4, 1, 4}
    return
}

@(test)
test_lod_cluster_reduces_and_stays_valid :: proc(t: ^testing.T) {
    p := lod_grid_prim(40)
    defer { delete(p.name); delete(p.vertices); delete(p.indices) }
    q, ok := engine.r3d_prim_cluster(&p, 0.05)
    defer { delete(q.name); delete(q.vertices); delete(q.indices); delete(q.colors) }
    testing.expect(t, ok)
    testing.expectf(t, len(q.indices) < len(p.indices) / 4, "%d -> %d indices", len(p.indices), len(q.indices))
    testing.expect(t, len(q.indices) % 3 == 0 && len(q.indices) >= 12)
    for i in q.indices { testing.expect(t, int(i) < len(q.vertices)) }
    for v in q.vertices {
        testing.expect(t, v.pos.x >= -1e-4 && v.pos.x <= 4.0001 && v.pos.y >= -1e-4 && v.pos.y <= 1.0001)
    }
    testing.expect(t, q.node == 3 && q.material == 2 && q.skin == -1)
    // deterministic
    q2, _ := engine.r3d_prim_cluster(&p, 0.05)
    defer { delete(q2.name); delete(q2.vertices); delete(q2.indices); delete(q2.colors) }
    testing.expect(t, len(q2.indices) == len(q.indices) && len(q2.vertices) == len(q.vertices))
}

@(test)
test_lod_model_levels_and_skinned_untouched :: proc(t: ^testing.T) {
    m: engine.R3D_Model
    append(&m.prims, lod_grid_prim(40))
    sk := lod_grid_prim(10)
    sk.skin = 0
    append(&m.prims, sk)
    levels := engine.r3d_model_build_lods(&m, []f32{0.03, 0.08})
    testing.expect(t, levels == 2)
    testing.expect(t, engine.r3d_model_lod_count(&m) == 2)
    t0 := engine.r3d_model_lod_triangles(&m, 0)
    t1 := engine.r3d_model_lod_triangles(&m, 1)
    t2 := engine.r3d_model_lod_triangles(&m, 2)
    testing.expectf(t, t0 > t1 && t1 > t2, "tris %d %d %d", t0, t1, t2)
    for &p in m.prims { if p.skin >= 0 { testing.expect(t, p.lod == 0) } }
    // every LOD prim owns its name: the normal destroy path frees each exactly once
    for &p in m.prims { testing.expect(t, p.lod == 0 || raw_data(p.name) != raw_data(m.prims[0].name)) }
    engine.r3d_model_destroy(&m)
}

// Coarser with distance, capped by the model's levels, and a hysteresis band
// before going back to finer detail.
@(test)
test_lod_select_hysteresis :: proc(t: ^testing.T) {
    sizes := []f32{0.04, 0.015}
    testing.expect(t, engine.r3d_lod_select(0, 0.1, sizes, 2) == 0)
    testing.expect(t, engine.r3d_lod_select(0, 0.03, sizes, 2) == 1)
    testing.expect(t, engine.r3d_lod_select(0, 0.01, sizes, 2) == 2)
    testing.expect(t, engine.r3d_lod_select(0, 0.01, sizes, 1) == 1) // capped
    // just above the threshold: stays coarse inside the band, goes finer past it
    testing.expect(t, engine.r3d_lod_select(1, 0.041, sizes, 2) == 1)
    testing.expect(t, engine.r3d_lod_select(1, 0.04 * engine.R3D_LOD_HYSTERESIS + 0.001, sizes, 2) == 0)
    testing.expect(t, engine.r3d_lod_select(2, 0.016, sizes, 2) == 2)
    testing.expect(t, engine.r3d_lod_select(2, 0.2, sizes, 2) == 0)
}

@(test)
test_lod_authored_names_tag_levels :: proc(t: ^testing.T) {
    m: engine.R3D_Model
    defer { for &p in m.prims { delete(p.name); delete(p.vertices); delete(p.indices) }; delete(m.prims) }
    names := []string{"LOD0_Body", "LOD1_Body", "LOD2_Body", "Plume", "LODX_Odd", "LOD1"}
    for n in names {
        p := lod_grid_prim(2)
        delete(p.name)
        p.name = strings.clone(n)
        p.skin = 0
        append(&m.prims, p)
    }
    testing.expect_value(t, engine.r3d_model_tag_authored_lods(&m), 2)
    want := []u8{0, 1, 2, 0, 0, 0}
    for p, i in m.prims { testing.expectf(t, p.lod == want[i], "%s: lod %d, want %d", p.name, p.lod, want[i]) }
    testing.expect_value(t, engine.r3d_model_lod_count(&m), 2)
    // level-0 bounds: the 4 x 1 x 4 grid
    r := engine.r3d_model_lod_radius(&m)
    testing.expectf(t, abs(r - math.sqrt(f32(33)) * 0.5) < 1e-3, "radius %f", r)
    // no authored names: nothing changes
    n: engine.R3D_Model
    defer { for &p in n.prims { delete(p.name); delete(p.vertices); delete(p.indices) }; delete(n.prims) }
    append(&n.prims, lod_grid_prim(2))
    testing.expect_value(t, engine.r3d_model_tag_authored_lods(&n), 0)
    testing.expect(t, n.prims[0].lod == 0)
}
