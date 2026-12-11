package voidengine

// ============================================================================
// Smoothing for low-poly (flat-shaded) meshes, skinned or static:
//
//   r3d_prim_weld_smooth(&prim, crease_deg)   // shared vertices, smooth normals
//   r3d_prim_subdivide_phong(&prim, alpha)    // 1 -> 4 triangles, rounded
//
// Weld merges vertices at the same position whose face normals are within
// crease_deg of each other (sharper edges keep split normals) and gives each
// merged vertex the area-weighted mean normal. Phong subdivision (Boubekeur
// & Alexa 2008, one step of Phong tessellation baked into geometry) splits
// every edge at its midpoint pulled toward both endpoints' tangent planes, so
// a coarse silhouette rounds out without the shrinkage of plain smoothing.
// Skin data rides along: an edge midpoint takes both endpoints' joints at
// half weight, keeps the four largest and renormalises. Indices into the
// skin and the material are unchanged.
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:slice"

r3d_prim_weld_smooth :: proc(p: ^R3D_Model_Prim, crease_deg: f32) {
    if len(p.indices) < 3 { return }
    nv := len(p.vertices)
    // area-weighted face normal accumulated per corner
    face_n := make([][3]f32, len(p.indices) / 3, context.temp_allocator)
    for t in 0 ..< len(p.indices) / 3 {
        a := p.vertices[p.indices[t * 3]].pos
        b := p.vertices[p.indices[t * 3 + 1]].pos
        c := p.vertices[p.indices[t * 3 + 2]].pos
        face_n[t] = linalg.cross(b - a, c - a) // length = 2 * area
    }
    corner_faces := make([][dynamic]int, nv, context.temp_allocator)
    for &cf in corner_faces { cf = make([dynamic]int, context.temp_allocator) }
    for i, k in p.indices { append(&corner_faces[i], k / 3) }
    // vertex "direction" for crease tests: its own faces' summed normal
    vdir := make([][3]f32, nv, context.temp_allocator)
    for v in 0 ..< nv {
        s: [3]f32
        for f in corner_faces[v] { s += face_n[f] }
        vdir[v] = linalg.length2(s) > 1e-20 ? linalg.normalize(s) : p.vertices[v].normal
    }
    cos_crease := math.cos(math.to_radians(crease_deg))
    // group vertices by quantised position
    q :: proc(x: [3]f32) -> [3]i64 { return {i64(math.round(x.x * 1e5)), i64(math.round(x.y * 1e5)), i64(math.round(x.z * 1e5))} }
    groups := make(map[[3]i64][dynamic]int, nv, context.temp_allocator)
    for v in 0 ..< nv {
        k := q(p.vertices[v].pos)
        g, ok := groups[k]
        if !ok { g = make([dynamic]int, context.temp_allocator) }
        append(&g, v)
        groups[k] = g
    }
    remap := make([]int, nv, context.temp_allocator)
    for v in 0 ..< nv { remap[v] = -1 }
    out := make([dynamic]R3D_Skin_Vertex, 0, nv)
    has_col := len(p.colors) == nv
    out_col: [dynamic][4]f32
    if has_col { out_col = make([dynamic][4]f32, 0, nv) }
    for _, g in groups {
        for v in g {
            if remap[v] >= 0 { continue }
            // a new welded vertex seeded by v; members: same position, within the crease
            idx := len(out)
            n_sum: [3]f32
            for w in g {
                if remap[w] >= 0 || linalg.dot(vdir[v], vdir[w]) < cos_crease { continue }
                remap[w] = idx
                for f in corner_faces[w] { n_sum += face_n[f] }
            }
            nv0 := p.vertices[v]
            if linalg.length2(n_sum) > 1e-20 { nv0.normal = linalg.normalize(n_sum) }
            append(&out, nv0)
            if has_col { append(&out_col, p.colors[v]) }
        }
    }
    for &i in p.indices { i = u32(remap[i]) }
    delete(p.vertices)
    p.vertices = out
    if has_col { delete(p.colors); p.colors = out_col }
}

@(private="file")
subdiv_merge_skin :: proc(a, b: R3D_Skin_Vertex) -> (joints: [4]u16, weights: [4]f32) {
    J :: struct { j: u16, w: f32 }
    list: [8]J
    n := 0
    add :: proc(list: ^[8]J, n: ^int, j: u16, w: f32) {
        if w <= 0 { return }
        for k in 0 ..< n^ { if list[k].j == j { list[k].w += w; return } }
        list[n^] = {j, w}
        n^ += 1
    }
    for k in 0 ..< 4 { add(&list, &n, a.joints[k], a.weights[k] * 0.5); add(&list, &n, b.joints[k], b.weights[k] * 0.5) }
    s := list[:n]
    slice.sort_by(s, proc(x, y: J) -> bool { return x.w > y.w })
    total: f32
    for k in 0 ..< min(n, 4) { joints[k] = s[k].j; weights[k] = s[k].w; total += s[k].w }
    if total > 0 { weights /= total }
    return
}

// One Phong-subdivision step (alpha in 0..1: 0 = flat midpoints, 0.75 the
// usual). Shared edges stay shared (one midpoint per edge), so a welded mesh
// stays watertight.
r3d_prim_subdivide_phong :: proc(p: ^R3D_Model_Prim, alpha: f32 = 0.75) {
    if len(p.indices) < 3 { return }
    has_col := len(p.colors) == len(p.vertices)
    mids := make(map[[2]u32]u32, len(p.indices), context.temp_allocator)
    mid :: proc(p: ^R3D_Model_Prim, mids: ^map[[2]u32]u32, i, j: u32, alpha: f32, has_col: bool) -> u32 {
        k := i < j ? [2]u32{i, j} : [2]u32{j, i}
        if m, ok := mids[k]; ok { return m }
        a, b := p.vertices[i], p.vertices[j]
        c := (a.pos + b.pos) * 0.5
        pa := c - a.normal * linalg.dot(c - a.pos, a.normal)
        pb := c - b.normal * linalg.dot(c - b.pos, b.normal)
        v := a
        v.pos = linalg.lerp(c, (pa + pb) * 0.5, alpha)
        nn := a.normal + b.normal
        v.normal = linalg.length2(nn) > 1e-12 ? linalg.normalize(nn) : a.normal
        v.uv = (a.uv + b.uv) * 0.5
        tt := a.tangent.xyz + b.tangent.xyz
        if linalg.length2(tt) > 1e-12 { v.tangent.xyz = linalg.normalize(tt) }
        v.joints, v.weights = subdiv_merge_skin(a, b)
        m := u32(len(p.vertices))
        append(&p.vertices, v)
        if has_col { append(&p.colors, (p.colors[i] + p.colors[j]) * 0.5) }
        mids[k] = m
        return m
    }
    old := p.indices
    out := make([dynamic]u32, 0, len(old) * 4)
    for t := 0; t + 2 < len(old); t += 3 {
        a, b, c := old[t], old[t + 1], old[t + 2]
        ab := mid(p, &mids, a, b, alpha, has_col)
        bc := mid(p, &mids, b, c, alpha, has_col)
        ca := mid(p, &mids, c, a, alpha, has_col)
        append(&out, a, ab, ca, ab, b, bc, ca, bc, c, ab, bc, ca)
    }
    delete(old)
    p.indices = out
    // the rounded surface bulges past the old bounds a little
    bmin := [3]f32{max(f32), max(f32), max(f32)}
    bmax := -bmin
    for v in p.vertices { bmin = linalg.min(bmin, v.pos); bmax = linalg.max(bmax, v.pos) }
    p.bounds_min, p.bounds_max = bmin, bmax
}
