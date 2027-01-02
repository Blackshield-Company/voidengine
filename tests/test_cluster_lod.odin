package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

// A closed, welded UV sphere (poles shared, seam welded), outward winding.
@(private="file")
cl_sphere :: proc(rings, segs: int, r: f32, seam := false) -> (verts: [dynamic]engine.R3D_Skin_Vertex, idx: [dynamic]u32) {
    verts = make([dynamic]engine.R3D_Skin_Vertex, context.temp_allocator)
    idx = make([dynamic]u32, context.temp_allocator)
    vert :: proc(verts: ^[dynamic]engine.R3D_Skin_Vertex, p: [3]f32) -> u32 {
        v: engine.R3D_Skin_Vertex
        v.pos = p
        v.normal = linalg.normalize(p)
        append(verts, v)
        return u32(len(verts) - 1)
    }
    top := vert(&verts, {0, r, 0})
    // with a seam, column segs is its own copy of column 0 (as a UV seam is)
    cols := seam ? segs + 1 : segs
    ring := proc(i, j, cols: int) -> u32 { return u32(1 + (i - 1) * cols + j % cols) }
    for i in 1 ..< rings {
        th := math.PI * f32(i) / f32(rings)
        for j in 0 ..< cols {
            jj := j % segs // the seam copy sits exactly on column 0
            ph := 2 * math.PI * f32(jj) / f32(segs)
            // a little relief so simplification has real error
            rr := r * (1 + 0.03 * math.sin(0.4 * f32(i)) * math.cos(0.25 * f32(jj)))
            vert(&verts, {rr * math.sin(th) * math.cos(ph), rr * math.cos(th), rr * math.sin(th) * math.sin(ph)})
        }
    }
    bot := vert(&verts, {0, -r, 0})
    for j in 0 ..< segs {
        append(&idx, top, ring(1, j + 1, cols), ring(1, j, cols))
        append(&idx, bot, ring(rings - 1, j, cols), ring(rings - 1, j + 1, cols))
    }
    for i in 1 ..< rings - 1 {
        for j in 0 ..< segs {
            a, b := ring(i, j, cols), ring(i, j + 1, cols)
            c, d := ring(i + 1, j, cols), ring(i + 1, j + 1, cols)
            append(&idx, a, b, d, a, d, c)
        }
    }
    return
}

// Every directed edge of the selection is matched by its reverse: no cracks.
@(private="file")
cl_watertight :: proc(cm: ^engine.R3D_Cluster_Mesh, sel: []bool, by_position := false) -> (ok: bool, tris: int) {
    canon := make([]u32, len(cm.vertices), context.temp_allocator)
    first := make(map[[3]f32]u32, len(cm.vertices), context.temp_allocator)
    for v, i in cm.vertices {
        f, found := first[v.pos]
        if !found { f = u32(i); first[v.pos] = f }
        canon[i] = by_position ? f : u32(i)
    }
    bal := make(map[[2]u32]int, 4096, context.temp_allocator)
    for &c, k in cm.clusters {
        if !sel[k] { continue }
        tris += int(c.triangle_count)
        for t in 0 ..< c.triangle_count {
            i := cm.indices[c.index_offset + t * 3:][:3]
            for e in 0 ..< 3 {
                a, b := canon[i[e]], canon[i[(e + 1) % 3]]
                if a == b { continue }
                if a < b { bal[{a, b}] += 1 } else { bal[{b, a}] -= 1 }
            }
        }
    }
    for _, n in bal { if n != 0 { return false, tris } }
    return true, tris
}

// Phase 8j: the DAG has several levels, errors and spheres grow monotonically
// up it, and every cut (many eyes x thresholds) is watertight; a tiny
// threshold draws exactly the source triangles, a huge one far fewer.
@(test)
test_cluster_lod_crack_free :: proc(t: ^testing.T) {
    verts, idx := cl_sphere(48, 96, 10)
    src_tris := len(idx) / 3
    cm, ok := engine.r3d_cluster_lod_build(verts[:], idx[:], context.temp_allocator)
    testing.expect(t, ok)
    testing.expect(t, cm.levels >= 4)
    for &c in cm.clusters {
        if c.parent_error >= max(f32) { continue }
        testing.expect(t, c.parent_error > c.error)
        // parent sphere encloses the own-error sphere
        testing.expect(t, linalg.length(c.parent_center - c.error_center) + c.error_radius <= c.parent_radius * 1.0001 + 1e-4)
    }
    sel := make([]bool, len(cm.clusters), context.temp_allocator)
    eyes := [?][3]f32{{0, 0, 30}, {40, 5, 0}, {0, 60, 1}, {-15, -12, 9}, {200, 0, 0}, {0, 0, 12}, {0, 0, 300}, {500, 300, 0}}
    thresholds := [?]f32{0.25, 1, 4, 16}
    min_tris := src_tris
    most_levels := 0
    for eye in eyes {
        for th in thresholds {
            levels: bit_set[0 ..< 32]
            for &c, k in cm.clusters {
                sel[k] = engine.r3d_cluster_selected(&c, eye, 1000, th)
                if sel[k] { levels += {int(c.level)} }
            }
            most_levels = max(most_levels, card(levels))
            wt, n := cl_watertight(&cm, sel)
            testing.expectf(t, wt, "crack at eye %v threshold %v", eye, th)
            testing.expect(t, n > 0)
            min_tris = min(min_tris, n)
        }
    }
    for &c, k in cm.clusters { sel[k] = engine.r3d_cluster_selected(&c, {0, 0, 30}, 1000, 1e-6) }
    _, fine := cl_watertight(&cm, sel)
    testing.expect_value(t, fine, src_tris)
    for &c, k in cm.clusters { sel[k] = engine.r3d_cluster_selected(&c, {0, 0, 5000}, 1000, 1e6) }
    wt, coarse := cl_watertight(&cm, sel)
    testing.expect(t, wt)
    testing.expectf(t, coarse * 8 < src_tris, "coarsest cut %d of %d triangles", coarse, src_tris)
    testing.expect(t, min_tris < src_tris)
    testing.expectf(t, most_levels >= 3, "some cut mixes levels (%d)", most_levels) // the transitions are what can crack
}

// Projected error: zero error is zero, inside the sphere it is unbounded,
// it falls with distance, and the cut rule needs own <= threshold < parent.
@(test)
test_cluster_projected_error :: proc(t: ^testing.T) {
    testing.expect_value(t, engine.r3d_cluster_projected_error(0, {}, 1, {0, 0, 0.5}, 1000), 0)
    testing.expect_value(t, engine.r3d_cluster_projected_error(0.1, {}, 1, {0, 0, 0.5}, 1000), max(f32))
    near := engine.r3d_cluster_projected_error(0.1, {}, 1, {0, 0, 11}, 1000)
    far := engine.r3d_cluster_projected_error(0.1, {}, 1, {0, 0, 101}, 1000)
    testing.expect(t, abs(near - 10) < 1e-3 && abs(far - 1) < 1e-3)
    c := engine.R3D_Cluster{error = 0.1, error_radius = 1, parent_error = 0.4, parent_radius = 2}
    testing.expect(t, !engine.r3d_cluster_selected(&c, {0, 0, 11}, 1000, 5))   // own 10 > 5: refine
    testing.expect(t, engine.r3d_cluster_selected(&c, {0, 0, 101}, 1000, 3))   // own 1 <= 3 < parent 4.04
    testing.expect(t, !engine.r3d_cluster_selected(&c, {0, 0, 101}, 1000, 5))  // parent 4.04 <= 5: the parent draws
}

// Point-triangle distance in each closest-point region.
@(test)
test_point_triangle_distance :: proc(t: ^testing.T) {
    a, b, c := [3]f32{0, 0, 0}, [3]f32{2, 0, 0}, [3]f32{0, 2, 0}
    near :: proc(x, y: f32) -> bool { return abs(x - y) < 1e-5 }
    testing.expect(t, near(engine.r3d_point_triangle_distance({0.5, 0.5, 3}, a, b, c), 3))       // face
    testing.expect(t, near(engine.r3d_point_triangle_distance({-1, -1, 0}, a, b, c), math.SQRT_TWO)) // vertex a
    testing.expect(t, near(engine.r3d_point_triangle_distance({1, -2, 0}, a, b, c), 2))           // edge ab
    testing.expect(t, near(engine.r3d_point_triangle_distance({2, 2, 0}, a, b, c), math.SQRT_TWO)) // edge bc
    testing.expect(t, near(engine.r3d_point_triangle_distance({3, 0, 0}, a, b, a), 1))            // degenerate: no NaN
}

// Phase 8k: a UV seam (vertices duplicated at one position) is not an open
// boundary; it is locked, so every cut is still watertight by position.
@(test)
test_cluster_lod_seam :: proc(t: ^testing.T) {
    verts, idx := cl_sphere(32, 64, 10, seam = true)
    cm, ok := engine.r3d_cluster_lod_build(verts[:], idx[:], context.temp_allocator)
    testing.expect(t, ok)
    testing.expect(t, cm.levels >= 3)
    sel := make([]bool, len(cm.clusters), context.temp_allocator)
    for eye in ([?][3]f32{{0, 0, 40}, {300, 0, 0}, {0, 0, 2000}}) {
        for th in ([?]f32{0.5, 2, 8}) {
            for &c, k in cm.clusters { sel[k] = engine.r3d_cluster_selected(&c, eye, 1000, th) }
            wt, _ := cl_watertight(&cm, sel, by_position = true)
            testing.expectf(t, wt, "seam crack at eye %v threshold %v", eye, th)
        }
    }
    // the far cut did simplify
    for &c, k in cm.clusters { sel[k] = engine.r3d_cluster_selected(&c, {0, 0, 5000}, 1000, 1e6) }
    _, n := cl_watertight(&cm, sel, by_position = true)
    testing.expect(t, n * 4 < len(idx) / 3)
}

// The bake round-trips, and a different source (or a corrupt file) is refused.
@(test)
test_cluster_lod_bake :: proc(t: ^testing.T) {
    verts, idx := cl_sphere(16, 32, 5)
    cm, ok := engine.r3d_cluster_lod_build(verts[:], idx[:], context.temp_allocator)
    testing.expect(t, ok)
    src := engine.r3d_cluster_lod_source_hash(verts[:], idx[:])
    tmp := test_tmpdir(t, "cluster_lod")
    path := test_tmpfile(tmp, "test.clod")
    testing.expect(t, engine.r3d_cluster_lod_save(&cm, src, path))
    got, lok := engine.r3d_cluster_lod_load(path, src, context.temp_allocator)
    testing.expect(t, lok)
    testing.expect_value(t, got.levels, cm.levels)
    testing.expect_value(t, len(got.clusters), len(cm.clusters))
    testing.expect_value(t, len(got.indices), len(cm.indices))
    same := len(got.indices) == len(cm.indices)
    for i in 0 ..< min(len(got.indices), len(cm.indices)) { if got.indices[i] != cm.indices[i] { same = false } }
    for i in 0 ..< min(len(got.clusters), len(cm.clusters)) { if got.clusters[i] != cm.clusters[i] { same = false } }
    testing.expect(t, same)
    _, wrong := engine.r3d_cluster_lod_load(path, src ~ 1, context.temp_allocator)
    testing.expect(t, !wrong)
    verts[3].pos.y += 0.001
    testing.expect(t, engine.r3d_cluster_lod_source_hash(verts[:], idx[:]) != src)
    _, missing := engine.r3d_cluster_lod_load(test_tmpfile(tmp, "no_such.clod"), src, context.temp_allocator)
    testing.expect(t, !missing)
}
