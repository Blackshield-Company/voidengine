package voidengine

// Mesh LOD chains for static props: decimated copies of a model's static
// primitives built at load time by vertex clustering, stored in the same
// R3D_Model (R3D_Model_Prim.lod = 1, 2, ...) so they share its materials and
// images; the GL draw paths draw only the primitives of GL3D_Model.lod.
//
//   r3d_model_build_lods(&model, R3D_LOD_CELLS_DEFAULT[:])   // before gl3d_model_upload
//   lod := r3d_lod_select(prop.lod, radius / distance, R3D_LOD_SIZES_DEFAULT[:])
//
// Vertex clustering (Rossignac-Borrel): snap every vertex to a grid of
// `cell` x the primitive's bounding-box diagonal, merge each occupied cell
// into one vertex (mean position and normal; uv, tangent and colour from the
// member closest to the mean, so atlas UVs stay on their island), drop the
// triangles that collapse. Fast, deterministic, and good for distant props;
// it does not preserve silhouettes the way edge collapse does, which is why
// the switch distances are conservative (far props are also in the fog).

import "core:math/linalg"
import "core:strings"

// Grid cell per level as a fraction of the primitive's bbox diagonal.
R3D_LOD_CELLS_DEFAULT := [2]f32{0.045, 0.11}
// Switch to level i+1 when the projected size (radius / distance) drops
// below sizes[i]. 0.035 ~ a 4 m tree at 115 m; 0.015 ~ at 270 m.
R3D_LOD_SIZES_DEFAULT := [2]f32{0.035, 0.015}
// Hysteresis band: switching back to finer detail needs this much more size.
R3D_LOD_HYSTERESIS :: f32(1.15)

// Decimate one primitive. The result has the same name/node/material, lod
// unset (the caller sets it). Returns ok = false when nothing useful is
// left (fewer than 4 triangles) or the primitive is skinned.
r3d_prim_cluster :: proc(p: ^R3D_Model_Prim, cell_frac: f32, allocator := context.allocator) -> (out: R3D_Model_Prim, ok: bool) {
    if p.skin >= 0 || len(p.indices) < 3 || len(p.vertices) == 0 { return }
    diag := linalg.length(p.bounds_max - p.bounds_min)
    cell := max(diag * cell_frac, 1e-5)
    Cluster :: struct { sum_pos, sum_n: [3]f32, count: int, best: int, best_d: f32 }
    keys := make(map[[3]i32]int, 64, context.temp_allocator)
    clusters := make([dynamic]Cluster, context.temp_allocator)
    remap := make([]int, len(p.vertices), context.temp_allocator)
    for v, i in p.vertices {
        k := [3]i32{i32(linalg.floor((v.pos.x - p.bounds_min.x) / cell)), i32(linalg.floor((v.pos.y - p.bounds_min.y) / cell)), i32(linalg.floor((v.pos.z - p.bounds_min.z) / cell))}
        ci, found := keys[k]
        if !found {
            ci = len(clusters)
            keys[k] = ci
            append(&clusters, Cluster{best = i, best_d = max(f32)})
        }
        c := &clusters[ci]
        c.sum_pos += v.pos
        c.sum_n += v.normal
        c.count += 1
        remap[i] = ci
    }
    // representative member: closest to the cluster mean
    for v, i in p.vertices {
        c := &clusters[remap[i]]
        mean := c.sum_pos / f32(c.count)
        if d := linalg.length2(v.pos - mean); d < c.best_d { c.best_d = d; c.best = i }
    }
    out.name = strings.clone(p.name) // owned: r3d_model_destroy frees every prim name
    out.node = p.node
    out.skin = -1
    out.material = p.material
    out.gear = p.gear
    out.bounds_min = p.bounds_min
    out.bounds_max = p.bounds_max
    out.vertices = make([dynamic]R3D_Skin_Vertex, 0, len(clusters), allocator)
    out.indices = make([dynamic]u32, allocator)
    has_color := len(p.colors) == len(p.vertices)
    if has_color { out.colors = make([dynamic][4]f32, 0, len(clusters), allocator) }
    for &c in clusters {
        v := p.vertices[c.best]
        v.pos = c.sum_pos / f32(c.count)
        if n := c.sum_n; linalg.length2(n) > 1e-12 { v.normal = linalg.normalize(n) }
        append(&out.vertices, v)
        if has_color { append(&out.colors, p.colors[c.best]) }
    }
    seen := make(map[[3]u32]bool, len(p.indices) / 3, context.temp_allocator)
    for i := 0; i + 2 < len(p.indices); i += 3 {
        a, b, c := u32(remap[p.indices[i]]), u32(remap[p.indices[i + 1]]), u32(remap[p.indices[i + 2]])
        if a == b || b == c || a == c { continue }
        // the same triangle (any rotation, same winding) only once
        k := a < b && a < c ? [3]u32{a, b, c} : (b < c ? [3]u32{b, c, a} : [3]u32{c, a, b})
        if seen[k] { continue }
        seen[k] = true
        append(&out.indices, a, b, c)
    }
    if len(out.indices) < 12 {
        delete(out.vertices); delete(out.indices); delete(out.colors)
        return {}, false
    }
    return out, true
}

// Append decimated copies of every static level-0 primitive, one level per
// entry of cells (coarser cells for later levels). Returns the number of
// levels built (a level is skipped when it would not save at least 15 % of
// the previous level's triangles). Call before gl3d_model_upload.
r3d_model_build_lods :: proc(m: ^R3D_Model, cells: []f32) -> int {
    base := len(m.prims)
    prev_tris := 0
    for i in 0 ..< base { if m.prims[i].lod == 0 && m.prims[i].skin < 0 { prev_tris += len(m.prims[i].indices) / 3 } }
    levels := 0
    for cell in cells {
        added := make([dynamic]R3D_Model_Prim, context.temp_allocator)
        tris := 0
        for i in 0 ..< base {
            p := &m.prims[i]
            if p.lod != 0 || p.skin >= 0 { continue }
            q, ok := r3d_prim_cluster(p, cell)
            if !ok { continue }
            q.lod = u8(levels + 1)
            tris += len(q.indices) / 3
            append(&added, q)
        }
        if len(added) == 0 || f32(tris) > 0.85 * f32(prev_tris) {
            for &q in added { delete(q.name); delete(q.vertices); delete(q.indices); delete(q.colors) }
            break
        }
        for q in added { append(&m.prims, q) }
        prev_tris = tris
        levels += 1
    }
    return levels
}

// Authored LODs (skinned characters, where clustering does not apply): a
// primitive named "LOD<n>_..." (node name, n = 0..9) is level n. The whole
// model is drawn at one level (GL3D_Model.lod), so every part needs a copy at
// every level it should show at. Returns the highest level tagged, or 0 when
// the model has no such names (nothing is changed then).
r3d_model_tag_authored_lods :: proc(m: ^R3D_Model) -> int {
    top := 0
    for &p in m.prims {
        if len(p.name) >= 5 && strings.has_prefix(p.name, "LOD") && p.name[4] == '_' && p.name[3] >= '0' && p.name[3] <= '9' {
            p.lod = p.name[3] - '0'
            top = max(top, int(p.lod))
        }
    }
    return top
}

// Bounding-sphere radius of a model's level-0 primitives (model units), for
// r3d_lod_select's projected size (radius * scale / distance).
r3d_model_lod_radius :: proc(m: ^R3D_Model) -> f32 {
    lo, hi: [3]f32 = max(f32), min(f32)
    for &p in m.prims {
        if p.lod != 0 { continue }
        lo = linalg.min(lo, p.bounds_min)
        hi = linalg.max(hi, p.bounds_max)
    }
    if lo.x > hi.x { return 0 }
    return linalg.length(hi - lo) * 0.5
}

// Number of LOD levels beyond 0 in a model.
r3d_model_lod_count :: proc(m: ^R3D_Model) -> int {
    n := 0
    for &p in m.prims { n = max(n, int(p.lod)) }
    return n
}

// Triangles drawn at a level (static and skinned level-0 prims count at 0).
r3d_model_lod_triangles :: proc(m: ^R3D_Model, level: int) -> int {
    n := 0
    for &p in m.prims {
        if int(p.lod) == level || (level > 0 && p.lod == 0 && p.skin >= 0) { n += len(p.indices) / 3 }
    }
    return n
}

// Pick a level from the projected size (radius / distance) with hysteresis
// around each threshold; `levels` caps the result (a model's LOD count).
r3d_lod_select :: proc "contextless" (current: u8, size: f32, sizes: []f32, levels: int) -> u8 {
    want := 0
    for s in sizes {
        if size < s { want += 1 } else { break }
    }
    want = min(want, levels)
    cur := min(int(current), levels)
    if want < cur {
        // going finer: only once the size is clearly above the threshold
        for want < cur && size >= sizes[cur - 1] * R3D_LOD_HYSTERESIS { cur -= 1 }
        return u8(cur)
    }
    return u8(want)
}
