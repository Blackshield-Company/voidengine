package voidengine

// ============================================================================
// r3d_cluster_lod: error-bounded, crack-free cluster LOD (rendering roadmap
// Phase 8j). A primitive becomes a DAG of clusters, finest first:
//
//   level 0  the primitive's meshlets (r3d_meshlets_build), error 0
//   level n  adjacent level n-1 clusters merged in groups of ~4, the group's
//            triangles simplified to about half with every vertex the group
//            shares with another group locked, then split into new clusters
//
// Each cluster carries its own error (object-space distance its surface may
// be off the source, with the sphere it is measured from) and its parent
// error (the error of the group it was merged into, with that group's
// sphere). Errors grow monotonically up the DAG and every parent sphere
// encloses its children's, so the projected errors are monotonic too.
//
// Selection: draw a cluster when its own projected error is within the
// threshold and its parent's is not (r3d_cluster_selected). All clusters a
// group produced share the same own error and sphere, and all clusters merged
// into one group share the same parent error and sphere, so a group is
// replaced as a whole or not at all; locked borders make the switch meet its
// neighbours exactly: the cut is watertight at any threshold and any view.
//
//   cm, ok := r3d_cluster_lod_build(prim.vertices[:], prim.indices[:])
//   defer r3d_cluster_lod_destroy(&cm)
//   for &c in cm.clusters { if r3d_cluster_selected(&c, eye, scale, 1) { draw(c) } }
//
// Simplification is quadric-guided half-edge collapse (a vertex merges into
// a neighbour), so every level indexes the source vertices: one vertex
// buffer serves the whole DAG. A step's error bound is the square root of
// its largest accepted quadric cost (unit-weight planes: at least the
// distance to every merged plane), added to the children's. Seam vertices
// (several sharing one position) and open-boundary vertices (cards, holes)
// are locked too, or the two sides of a seam could move apart.
// ============================================================================

import "core:math"
import "core:hash"
import "core:math/linalg"
import "core:os"
import "core:slice"

R3D_CLUSTER_GROUP_TRIS :: 512  // a group grows (by adjacency) until it has this many triangles
R3D_CLUSTER_GROUP_MAX :: 8     // ... or this many clusters
R3D_CLUSTER_MAX_LEVELS :: 16
R3D_CLUSTER_MIN_SAVING :: f32(0.85) // a group whose simplification keeps more than this fraction stops there

R3D_Cluster :: struct {
    index_offset, triangle_count: u32, // in R3D_Cluster_Mesh.indices (3 per triangle)
    level:         u32,
    center:        [3]f32, // bounds of the triangles (culling)
    radius:        f32,
    error:         f32,    // object-space error of this cluster (0 at level 0)
    error_center:  [3]f32, // sphere `error` is measured from
    error_radius:  f32,
    parent_error:  f32,    // error of the coarser clusters replacing it (max(f32): none, a root)
    parent_center: [3]f32,
    parent_radius: f32,
    cone_axis:     [3]f32, // backface cone (R3D_Meshlet); cutoff <= 0 disables it
    cone_cutoff:   f32,
}

R3D_Cluster_Mesh :: struct {
    vertices: [dynamic]R3D_Skin_Vertex, // a copy of the source vertices (every level indexes them)
    indices:  [dynamic]u32,
    clusters: [dynamic]R3D_Cluster,     // level 0 first, then each level in order
    levels:   int,
}

// Projected error in the units of `scale` (for pixels: viewport height /
// (2 tan(fov_y / 2))) of an object-space error measured from a sphere, seen
// from `eye` (the same space). Inside the sphere it is unbounded.
r3d_cluster_projected_error :: proc "contextless" (error: f32, center: [3]f32, radius: f32, eye: [3]f32, scale: f32) -> f32 {
    if error <= 0 { return 0 }
    if error >= max(f32) { return max(f32) }
    d := linalg.length(center - eye) - radius
    if d <= 1e-6 { return max(f32) }
    return error / d * scale
}

// The cut rule: the cluster is fine enough and its parent is not.
r3d_cluster_selected :: proc "contextless" (c: ^R3D_Cluster, eye: [3]f32, scale, threshold: f32) -> bool {
    if r3d_cluster_projected_error(c.error, c.error_center, c.error_radius, eye, scale) > threshold { return false }
    return r3d_cluster_projected_error(c.parent_error, c.parent_center, c.parent_radius, eye, scale) > threshold
}

r3d_cluster_lod_destroy :: proc(cm: ^R3D_Cluster_Mesh) {
    delete(cm.vertices)
    delete(cm.indices)
    delete(cm.clusters)
    cm^ = {}
}

// The smallest sphere (approximately: bounding-box centre) around spheres.
@(private="file")
cl_enclose :: proc(centers: [][3]f32, radii: []f32) -> (c: [3]f32, r: f32) {
    lo := [3]f32{max(f32), max(f32), max(f32)}
    hi := -lo
    for p, i in centers {
        lo = linalg.min(lo, p - radii[i])
        hi = linalg.max(hi, p + radii[i])
    }
    c = (lo + hi) * 0.5
    for p, i in centers { r = max(r, linalg.length(p - c) + radii[i]) }
    return
}

// Append clusters for triangles `tris` (indices into cm.vertices) from a
// meshlet split; returns the first new cluster.
@(private="file")
cl_add_clusters :: proc(cm: ^R3D_Cluster_Mesh, tris: []u32, level: u32, error: f32, ec: [3]f32, er: f32) -> (first: int, ok: bool) {
    mesh := r3d_meshlets_build(cm.vertices[:], tris) or_return
    defer r3d_meshlets_destroy(&mesh)
    src := r3d_meshlets_source_indices(&mesh, context.temp_allocator)
    first = len(cm.clusters)
    base := u32(len(cm.indices))
    append(&cm.indices, ..src)
    for &ml in mesh.meshlets {
        append(&cm.clusters, R3D_Cluster{
            index_offset = base + ml.index_offset, triangle_count = ml.triangle_count, level = level,
            center = ml.center, radius = ml.radius,
            error = error, error_center = ec, error_radius = max(er, ml.radius),
            parent_error = max(f32),
            cone_axis = ml.cone_axis, cone_cutoff = ml.cone_cutoff,
        })
        c := &cm.clusters[len(cm.clusters) - 1]
        if level == 0 { c.error_center, c.error_radius = ml.center, ml.radius }
    }
    return first, true
}

// Greedy grouping of the clusters `ids` by shared vertices: seed with the
// first ungrouped cluster (they come in spatial order), then repeatedly add
// the ungrouped cluster sharing the most vertices with the group.
@(private="file")
cl_group :: proc(cm: ^R3D_Cluster_Mesh, ids: []int) -> [dynamic][dynamic]int {
    users := make(map[u32][dynamic]int, len(ids) * 32, context.temp_allocator) // vertex -> positions in ids
    for id, k in ids {
        c := cm.clusters[id]
        for j in c.index_offset ..< c.index_offset + c.triangle_count * 3 {
            v := cm.indices[j]
            list, found := users[v]
            if !found { list = make([dynamic]int, context.temp_allocator) }
            if len(list) == 0 || list[len(list) - 1] != k { append(&list, k) }
            users[v] = list
        }
    }
    // adjacency weights per cluster (sorted neighbour list with shared counts)
    adj := make([]map[int]int, len(ids), context.temp_allocator)
    for k in 0 ..< len(ids) { adj[k] = make(map[int]int, 8, context.temp_allocator) }
    for _, list in users {
        for a in list { for b in list { if a != b { adj[a][b] += 1 } } }
    }
    grouped := make([]bool, len(ids), context.temp_allocator)
    groups := make([dynamic][dynamic]int, context.temp_allocator)
    for seed in 0 ..< len(ids) {
        if grouped[seed] { continue }
        g := make([dynamic]int, context.temp_allocator)
        append(&g, seed)
        grouped[seed] = true
        gt := int(cm.clusters[ids[seed]].triangle_count)
        for gt < R3D_CLUSTER_GROUP_TRIS && len(g) < R3D_CLUSTER_GROUP_MAX {
            best, best_w := -1, 0
            for m in g {
                for n, w in adj[m] {
                    if grouped[n] { continue }
                    if w > best_w || (w == best_w && best >= 0 && n < best) { best, best_w = n, w }
                }
            }
            if best < 0 { break }
            append(&g, best)
            grouped[best] = true
            gt += int(cm.clusters[ids[best]].triangle_count)
        }
        append(&groups, g)
    }
    // a lone leftover joins the neighbouring group it shares most with
    // (groups may then exceed the limits a little; better than a stuck root)
    group_of := make([]int, len(ids), context.temp_allocator)
    for g, gi in groups { for k in g { group_of[k] = gi } }
    for &g, gi in groups {
        if len(g) != 1 { continue }
        best, best_w := -1, 0
        for n, w in adj[g[0]] {
            if group_of[n] == gi || len(groups[group_of[n]]) == 0 { continue }
            if w > best_w || (w == best_w && n < best) { best, best_w = n, w }
        }
        if best < 0 { continue }
        append(&groups[group_of[best]], g[0])
        group_of[g[0]] = group_of[best]
        clear(&g)
    }
    out := make([dynamic][dynamic]int, context.temp_allocator)
    for &g in groups {
        if len(g) == 0 { continue }
        for &k in g { k = ids[k] }
        append(&out, g)
    }
    return out
}

// Quadric (symmetric 4 x 4, upper triangle) of the planes of triangles.
@(private="file")
Cl_Quadric :: [10]f64

@(private="file")
cl_quadric_plane :: proc(n: [3]f64, d, w: f64) -> (q: Cl_Quadric) {
    a, b, c := n.x, n.y, n.z
    q = {a * a, a * b, a * c, a * d, b * b, b * c, b * d, c * c, c * d, d * d}
    for &x in q { x *= w }
    return
}

@(private="file")
cl_quadric_eval :: proc(q: Cl_Quadric, p: [3]f32) -> f64 {
    x, y, z := f64(p.x), f64(p.y), f64(p.z)
    return q[0] * x * x + 2 * q[1] * x * y + 2 * q[2] * x * z + 2 * q[3] * x + q[4] * y * y + 2 * q[5] * y * z + 2 * q[6] * y + q[7] * z * z + 2 * q[8] * z + q[9]
}

// Simplify `tris` (indices into cm.vertices) toward `target` triangles by
// half-edge collapses (a vertex merged into a neighbour; no new vertices):
// cheapest first by the summed plane quadrics (unit-weight planes, so the
// cost bounds the squared distance to every merged plane), never moving a
// locked vertex and never flipping a triangle. Passes of independent
// collapses keep it deterministic. Returns the triangles and the step's
// error: the largest distance from a removed vertex to the simplified
// triangles around the vertex it merged into.
@(private="file")
cl_simplify :: proc(cm: ^R3D_Cluster_Mesh, tris: []u32, locked: map[u32]bool, target: int) -> (out: [dynamic]u32, err: f32) {
    out = make([dynamic]u32, len(tris), context.temp_allocator)
    copy(out[:], tris)
    quad := make(map[u32]Cl_Quadric, len(tris), context.temp_allocator)
    for t := 0; t + 2 < len(out); t += 3 {
        p0, p1, p2 := cm.vertices[out[t]].pos, cm.vertices[out[t + 1]].pos, cm.vertices[out[t + 2]].pos
        n := linalg.cross(p1 - p0, p2 - p0)
        l := linalg.length(n)
        if l < 1e-12 { continue }
        nn := [3]f64{f64(n.x / l), f64(n.y / l), f64(n.z / l)}
        q := cl_quadric_plane(nn, -(nn.x * f64(p0.x) + nn.y * f64(p0.y) + nn.z * f64(p0.z)), 1)
        for j in 0 ..< 3 {
            v := out[t + j]
            acc := quad[v]
            for k in 0 ..< 10 { acc[k] += q[k] }
            quad[v] = acc
        }
    }
    Cand :: struct { cost: f64, u, v: u32 }
    rep := make(map[u32]u32, len(tris) / 2, context.temp_allocator) // removed vertex -> the one it merged into
    for len(out) / 3 > target {
        // candidates over the current edges
        cands := make([dynamic]Cand, context.temp_allocator)
        for t := 0; t + 2 < len(out); t += 3 {
            for j in 0 ..< 3 {
                a, b := out[t + j], out[t + (j + 1) % 3]
                for pair in ([2][2]u32{{a, b}, {b, a}}) {
                    u, v := pair[0], pair[1]
                    if u in locked { continue }
                    qs := quad[u]
                    qv := quad[v]
                    for k in 0 ..< 10 { qs[k] += qv[k] }
                    append(&cands, Cand{max(cl_quadric_eval(qs, cm.vertices[v].pos), 0), u, v})
                }
            }
        }
        if len(cands) == 0 { break }
        sort_cands :: proc(a, b: Cand) -> bool {
            if a.cost != b.cost { return a.cost < b.cost }
            if a.u != b.u { return a.u < b.u }
            return a.v < b.v
        }
        slice.sort_by(cands[:], sort_cands)
        // vertex -> triangles (start offsets) of the current mesh
        around := make(map[u32][dynamic]int, len(out) / 2, context.temp_allocator)
        for t := 0; t + 2 < len(out); t += 3 {
            for j in 0 ..< 3 {
                l, found := around[out[t + j]]
                if !found { l = make([dynamic]int, context.temp_allocator) }
                append(&l, t)
                around[out[t + j]] = l
            }
        }
        touched := make(map[u32]bool, 64, context.temp_allocator)
        dead := make(map[int]bool, 64, context.temp_allocator)
        tri_count := len(out) / 3
        done := 0
        for c in cands {
            if tri_count <= target { break }
            if c.u in touched || c.v in touched { continue }
            // every triangle of u not containing v must keep its facing
            ok := true
            tu, tu_ok := around[c.u]
            tv, tv_ok := around[c.v]
            if !tu_ok || !tv_ok { continue }
            for t in tu {
                if dead[t] { continue }
                has_v := out[t] == c.v || out[t + 1] == c.v || out[t + 2] == c.v
                if has_v { continue }
                p: [3][3]f32
                q: [3][3]f32
                for j in 0 ..< 3 {
                    p[j] = cm.vertices[out[t + j]].pos
                    q[j] = out[t + j] == c.u ? cm.vertices[c.v].pos : p[j]
                }
                n0 := linalg.cross(p[1] - p[0], p[2] - p[0])
                n1 := linalg.cross(q[1] - q[0], q[2] - q[0])
                if linalg.dot(n0, n1) <= 0.2 * linalg.length(n0) * linalg.length(n1) { ok = false; break }
            }
            if !ok { continue }
            // u's neighbours too: two collapses in one pass must not share a triangle
            for t in tu { for j in 0 ..< 3 { touched[out[t + j]] = true } }
            for t in tv { for j in 0 ..< 3 { touched[out[t + j]] = true } }
            for t in tu {
                if dead[t] { continue }
                for j in 0 ..< 3 { if out[t + j] == c.u { out[t + j] = c.v } }
                if out[t] == out[t + 1] || out[t + 1] == out[t + 2] || out[t] == out[t + 2] { dead[t] = true; tri_count -= 1 }
            }
            qv := quad[c.v]
            qu := quad[c.u]
            for k in 0 ..< 10 { qv[k] += qu[k] }
            quad[c.v] = qv
            rep[c.u] = c.v
            done += 1
        }
        if done == 0 { break }
        kept := make([dynamic]u32, 0, len(out), context.temp_allocator)
        for t := 0; t + 2 < len(out); t += 3 { if !dead[t] { append(&kept, out[t], out[t + 1], out[t + 2]) } }
        out = kept
    }
    // error: each removed vertex against the triangles around its final representative
    around := make(map[u32][dynamic]int, len(out) / 2, context.temp_allocator)
    for t := 0; t + 2 < len(out); t += 3 {
        for j in 0 ..< 3 {
            l, found := around[out[t + j]]
            if !found { l = make([dynamic]int, context.temp_allocator) }
            append(&l, t)
            around[out[t + j]] = l
        }
    }
    for u in rep {
        r := rep[u]
        for {
            nr, more := rep[r]
            if !more { break }
            r = nr
        }
        p := cm.vertices[u].pos
        best := linalg.length(p - cm.vertices[r].pos)
        // (a representative may have no triangle left: then only its distance counts)
        if tl, has := around[r]; has {
            for t in tl {
                best = min(best, r3d_point_triangle_distance(p, cm.vertices[out[t]].pos, cm.vertices[out[t + 1]].pos, cm.vertices[out[t + 2]].pos))
            }
        }
        err = max(err, best)
    }
    return
}

// Distance from p to the triangle (a, b, c) (closest-point regions).
r3d_point_triangle_distance :: proc "contextless" (p, a, b, c: [3]f32) -> f32 {
    ab, ac, ap := b - a, c - a, p - a
    d1, d2 := linalg.dot(ab, ap), linalg.dot(ac, ap)
    if d1 <= 0 && d2 <= 0 { return linalg.length(p - a) }
    bp := p - b
    d3, d4 := linalg.dot(ab, bp), linalg.dot(ac, bp)
    if d3 >= 0 && d4 <= d3 { return linalg.length(p - b) }
    vc := d1 * d4 - d3 * d2
    if vc <= 0 && d1 >= 0 && d3 <= 0 { return linalg.length(p - (a + ab * (d1 / (d1 - d3)))) }
    cp := p - c
    d5, d6 := linalg.dot(ab, cp), linalg.dot(ac, cp)
    if d6 >= 0 && d5 <= d6 { return linalg.length(p - c) }
    vb := d5 * d2 - d1 * d6
    if vb <= 0 && d2 >= 0 && d6 <= 0 { return linalg.length(p - (a + ac * (d2 / (d2 - d6)))) }
    va := d3 * d6 - d5 * d4
    if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0 {
        w := (d4 - d3) / ((d4 - d3) + (d5 - d6))
        return linalg.length(p - (b + (c - b) * w))
    }
    if va + vb + vc <= 1e-30 { return linalg.length(p - a) } // zero-area triangle
    den := 1 / (va + vb + vc)
    v, w := vb * den, vc * den
    return linalg.length(p - (a + ab * v + ac * w))
}

// Build the cluster DAG of one triangle list. ok = false for malformed input.
r3d_cluster_lod_build :: proc(vertices: []R3D_Skin_Vertex, indices: []u32, allocator := context.allocator) -> (cm: R3D_Cluster_Mesh, ok: bool) {
    if len(indices) % 3 != 0 { return }
    for i in indices { if int(i) >= len(vertices) { return } }
    cm.vertices = make([dynamic]R3D_Skin_Vertex, 0, len(vertices), allocator)
    cm.indices = make([dynamic]u32, 0, len(indices) * 2, allocator)
    cm.clusters = make([dynamic]R3D_Cluster, allocator)
    append(&cm.vertices, ..vertices)
    if len(indices) == 0 { return cm, true }
    if _, built := cl_add_clusters(&cm, indices, 0, 0, {}, 0); !built { r3d_cluster_lod_destroy(&cm); return {}, false }
    cm.levels = 1
    current := make([dynamic]int, context.temp_allocator)
    for i in 0 ..< len(cm.clusters) { append(&current, i) }
    // clusters that stopped coarsening (lone, or their group did not
    // simplify): later levels must keep every vertex they share locked
    stuck := make([dynamic]int, context.temp_allocator)
    // Vertices sharing a position (UV / normal seams) are one point of the
    // surface: they are locked (both copies must stay together), and seams
    // are not open boundaries. Open-boundary vertices (an edge, by position,
    // whose reverse is not in the mesh: cards, holes) are locked too.
    canon := make([]u32, len(vertices), context.temp_allocator)
    first_at := make(map[[3]f32]u32, len(vertices), context.temp_allocator)
    boundary := make(map[u32]bool, 64, context.temp_allocator)
    for v, i in vertices {
        if f, found := first_at[v.pos]; found {
            canon[i] = f
            boundary[f] = true
            boundary[u32(i)] = true
        } else {
            first_at[v.pos] = u32(i)
            canon[i] = u32(i)
        }
    }
    edges := make(map[[2]u32]bool, len(indices), context.temp_allocator)
    for t := 0; t + 2 < len(indices); t += 3 {
        for j in 0 ..< 3 { edges[{canon[indices[t + j]], canon[indices[t + (j + 1) % 3]]}] = true }
    }
    for t := 0; t + 2 < len(indices); t += 3 {
        for j in 0 ..< 3 {
            a, b := indices[t + j], indices[t + (j + 1) % 3]
            if !({canon[b], canon[a]} in edges) { boundary[a] = true; boundary[b] = true }
        }
    }
    for level := u32(1); len(current) > 1 && level < R3D_CLUSTER_MAX_LEVELS; level += 1 {
        groups := cl_group(&cm, current[:])
        // a vertex used by two groups is on a group border: locked
        owner := make(map[u32]int, len(cm.vertices), context.temp_allocator)
        locked := make(map[u32]bool, len(cm.vertices) / 4, context.temp_allocator)
        for v in boundary { locked[v] = true }
        own :: proc(cm: ^R3D_Cluster_Mesh, id, gi: int, owner: ^map[u32]int, locked: ^map[u32]bool) {
            c := cm.clusters[id]
            for j in c.index_offset ..< c.index_offset + c.triangle_count * 3 {
                v := cm.indices[j]
                if o, found := owner[v]; !found { owner[v] = gi } else if o != gi { locked[v] = true }
            }
        }
        for g, gi in groups { for id in g { own(&cm, id, gi, &owner, &locked) } }
        for id, k in stuck { own(&cm, id, len(groups) + k, &owner, &locked) }
        next := make([dynamic]int, context.temp_allocator)
        for g in groups {
            if len(g) < 2 { append(&stuck, ..g[:]); continue } // a lone cluster stays a root
            tris := make([dynamic]u32, context.temp_allocator)
            centers := make([dynamic][3]f32, context.temp_allocator)
            radii := make([dynamic]f32, context.temp_allocator)
            child_err: f32
            lo := [3]f32{max(f32), max(f32), max(f32)}
            hi := -lo
            for id in g {
                c := cm.clusters[id]
                append(&tris, ..cm.indices[c.index_offset:][:c.triangle_count * 3])
                append(&centers, c.error_center)
                append(&radii, c.error_radius)
                child_err = max(child_err, c.error)
                lo = linalg.min(lo, c.center - c.radius)
                hi = linalg.max(hi, c.center + c.radius)
            }
            ntri := len(tris) / 3
            diag := linalg.length(hi - lo)
            simp, moved := cl_simplify(&cm, tris[:], locked, ntri / 2)
            if f32(len(simp) / 3) > f32(ntri) * R3D_CLUSTER_MIN_SAVING || len(simp) == 0 {
                append(&stuck, ..g[:])
                continue // these clusters stay roots
            }
            gc, gr := cl_enclose(centers[:], radii[:])
            // this step's error measured against the children's surface, so
            // against the source it adds up; strictly above the children's
            // (monotonic: a parent is never projected finer than its child)
            gerr := child_err + max(moved, diag * 1e-5)
            first, built := cl_add_clusters(&cm, simp[:], level, gerr, gc, gr)
            if !built { append(&stuck, ..g[:]); continue }
            for id in g {
                c := &cm.clusters[id]
                c.parent_error, c.parent_center, c.parent_radius = gerr, gc, gr
            }
            for k in first ..< len(cm.clusters) {
                // the produced clusters' own sphere must enclose their children's
                cm.clusters[k].error_center, cm.clusters[k].error_radius = gc, gr
                append(&next, k)
            }
        }
        if len(next) == 0 { break }
        cm.levels += 1
        // clusters left out of a group (or of a failed one) keep parent = none
        // and stay drawable; the next level groups only the new ones
        clear(&current)
        append(&current, ..next[:])
    }
    return cm, true
}

// ---------------------------------------------------------------------------
// Bake: building a large primitive's DAG takes seconds, so it is saved next
// to the generated assets and reloaded while the source geometry (positions
// and indices) and this builder's parameters are unchanged.

R3D_CLUSTER_BAKE_MAGIC :: u32(0x4C434556) // "VECL"
R3D_CLUSTER_BAKE_VERSION :: u32(2)

@(private="file")
Cl_Bake_Header :: struct {
    magic, version: u32,
    source:         u64, // r3d_cluster_lod_source_hash
    cluster_size:   u32, // size_of(R3D_Cluster)
    levels:         u32,
    nclusters, nindices: u32,
}

// Hash of what the DAG depends on: positions, indices and the build constants.
r3d_cluster_lod_source_hash :: proc(vertices: []R3D_Skin_Vertex, indices: []u32) -> u64 {
    params := [?]u32{R3D_CLUSTER_BAKE_VERSION, R3D_CLUSTER_GROUP_TRIS, R3D_CLUSTER_GROUP_MAX, R3D_CLUSTER_MAX_LEVELS, R3D_MESHLET_MAX_VERTICES, R3D_MESHLET_MAX_TRIANGLES, transmute(u32)R3D_CLUSTER_MIN_SAVING}
    h := hash.fnv64a(slice.to_bytes(params[:]))
    for &v in vertices { h = hash.fnv64a(slice.bytes_from_ptr(&v.pos, size_of(v.pos)), h) }
    return hash.fnv64a(slice.to_bytes(indices), h)
}

// Save the clusters and indices (not the vertices: they are the source's).
r3d_cluster_lod_save :: proc(cm: ^R3D_Cluster_Mesh, source: u64, path: string) -> bool {
    hd := Cl_Bake_Header{R3D_CLUSTER_BAKE_MAGIC, R3D_CLUSTER_BAKE_VERSION, source, size_of(R3D_Cluster), u32(cm.levels), u32(len(cm.clusters)), u32(len(cm.indices))}
    buf := make([dynamic]byte, 0, size_of(hd) + len(cm.clusters) * size_of(R3D_Cluster) + len(cm.indices) * 4, context.temp_allocator)
    append(&buf, ..slice.bytes_from_ptr(&hd, size_of(hd)))
    append(&buf, ..slice.to_bytes(cm.clusters[:]))
    append(&buf, ..slice.to_bytes(cm.indices[:]))
    return os.write_entire_file(path, buf[:]) == nil
}

// Load a bake made from the same source (hash); vertices stay empty.
r3d_cluster_lod_load :: proc(path: string, source: u64, allocator := context.allocator) -> (cm: R3D_Cluster_Mesh, ok: bool) {
    data, err := os.read_entire_file_from_path(path, context.temp_allocator)
    if err != nil || len(data) < size_of(Cl_Bake_Header) { return }
    hd := (^Cl_Bake_Header)(raw_data(data))^
    if hd.magic != R3D_CLUSTER_BAKE_MAGIC || hd.version != R3D_CLUSTER_BAKE_VERSION || hd.source != source || hd.cluster_size != size_of(R3D_Cluster) { return }
    nc, ni := int(hd.nclusters), int(hd.nindices)
    if len(data) != size_of(Cl_Bake_Header) + nc * size_of(R3D_Cluster) + ni * 4 { return }
    cm.clusters = make([dynamic]R3D_Cluster, nc, allocator)
    cm.indices = make([dynamic]u32, ni, allocator)
    copy(slice.to_bytes(cm.clusters[:]), data[size_of(Cl_Bake_Header):][:nc * size_of(R3D_Cluster)])
    copy(slice.to_bytes(cm.indices[:]), data[size_of(Cl_Bake_Header) + nc * size_of(R3D_Cluster):])
    cm.levels = int(hd.levels)
    return cm, true
}
