package voidengine

// ============================================================================
// Navigation mesh: build walkable polygons from level geometry, save / load
// them (cached by a hash of the geometry and the parameters), find paths
// (A* over polygons, then string pulling through the portals) and steer
// agents along them. Genre neutral: anything that walks a 3D level (or a 2D
// tile map, through nav_mesh_from_grid) uses the same queries.
//
// Build (Recast-style, kept lean and deterministic):
//   1. voxelize the triangles into columns of solid spans (several layers per
//      column, so floors under roofs and bridges work);
//   2. a span top is walkable when its triangle is flatter than max_slope,
//      there is agent_height of free space above it, or it is a low step
//      (max_climb) on top of walkable ground;
//   3. walkable cells link to their 4 neighbours when the step between them
//      is at most max_climb and the shared headroom fits the agent;
//   4. cells closer than agent_radius to an edge (wall, drop, obstacle) are
//      eroded, so paths keep the agent's radius away from geometry;
//   5. linked cells merge greedily into convex rectangles (polygons);
//      portals are the shared edge runs between polygons.
//
//   params := ve.NAV_MESH_DEFAULTS
//   mesh, ok := ve.nav_mesh_build(&world, level_min, level_max, ve.R3D_ALL, params)
//   path, found := ve.nav_mesh_find_path(&mesh, from, to)   // corners, start .. goal
//   agent := ve.Nav_Agent{pos = from, speed = 3, radius = 0.4}
//   ve.nav_agent_set_target(&mesh, &agent, goal)
//   ve.nav_agent_step(&mesh, &agent, dt)                    // each tick
//
// nav_mesh_build_cached reuses a saved mesh while the geometry hash matches.
// Debug: nav_mesh_debug_lines (any renderer) / gl3d_nav_mesh_debug.
// ============================================================================

import "core:hash"
import "core:math"
import "core:os"
import "core:slice"

Nav_Mesh_Params :: struct {
    cell_size:      f32, // XZ voxel size (m)
    cell_height:    f32, // Y voxel size (m)
    agent_radius:   f32,
    agent_height:   f32,
    max_climb:      f32, // highest step the agent walks up (m)
    max_slope_deg:  f32,
    max_poly_cells: int, // largest polygon side, in cells
}

NAV_MESH_DEFAULTS :: Nav_Mesh_Params{cell_size = 0.25, cell_height = 0.1, agent_radius = 0.4, agent_height = 1.8, max_climb = 0.4, max_slope_deg = 45, max_poly_cells = 48}

// One walkable cell (a span top) of the eroded mesh.
Nav_Cell :: struct {
    y:    f32, // surface height
    poly: i32, // polygon it belongs to
}

// A convex polygon: the cell rectangle [x0, x1) x [z0, z1).
Nav_Poly :: struct {
    x0, z0, x1, z1: i32,
    first_link:     i32,
    link_count:     i32,
    y:              f32, // mean surface height
    island:         i32, // connected component (paths never cross islands)
}

// Portal to a neighbouring polygon: the shared edge a..b (world space).
Nav_Link :: struct {
    to:   i32,
    a, b: [3]f32,
}

Nav_Mesh :: struct {
    params:    Nav_Mesh_Params,
    origin:    [3]f32, // world position of cell (0, 0)'s corner (bounds min)
    w, h:      int,    // columns in X and Z
    col_start: []i32,  // w*h + 1: cells of column (x, z) are cells[col_start[i] ..< col_start[i + 1]]
    cells:     []Nav_Cell,
    polys:     []Nav_Poly,
    links:     []Nav_Link,
    hash:      u64,    // geometry + parameter hash (nav_mesh_build_cached)
}

nav_mesh_destroy :: proc(m: ^Nav_Mesh) {
    delete(m.col_start)
    delete(m.cells)
    delete(m.polys)
    delete(m.links)
    m^ = {}
}

// ---------------------------------------------------------------------------
// Build: voxelize
// ---------------------------------------------------------------------------

@(private="file")
Nav_Span :: struct {
    ymin, ymax: i32,
    walk:       bool,
    next:       i32, // next span up in the column, -1 = none
}

@(private="file")
Nav_Hf :: struct {
    w, h:  int,
    head:  []i32, // first span per column, -1 = none
    spans: [dynamic]Nav_Span,
    free:  i32,
}

@(private="file")
nav_hf_add :: proc(hf: ^Nav_Hf, col: int, smin, smax: i32, walk: bool) {
    smin, smax, walk := smin, smax, walk
    prev: i32 = -1
    cur := hf.head[col]
    for cur != -1 {
        s := hf.spans[cur]
        if s.ymin > smax { break }
        if s.ymax < smin {
            prev = cur
            cur = s.next
            continue
        }
        // overlap: merge into the new span, drop the old one; the walkable
        // flag comes from whichever span forms the top (both when level)
        if s.ymin < smin { smin = s.ymin }
        top := max(smax, s.ymax)
        merged := (top - smax <= 1 && walk) || (top - s.ymax <= 1 && s.walk)
        smax, walk = top, merged
        nxt := s.next
        hf.spans[cur].next = hf.free
        hf.free = cur
        if prev == -1 { hf.head[col] = nxt } else { hf.spans[prev].next = nxt }
        cur = nxt
    }
    idx: i32
    if hf.free != -1 {
        idx = hf.free
        hf.free = hf.spans[idx].next
    } else {
        idx = i32(len(hf.spans))
        append(&hf.spans, Nav_Span{})
    }
    hf.spans[idx] = {ymin = smin, ymax = smax, walk = walk, next = cur}
    if prev == -1 { hf.head[col] = idx } else { hf.spans[prev].next = idx }
}

// Clips a convex polygon to lo <= p[axis] <= hi.
@(private="file")
nav_clip :: proc(src: [][3]f32, axis: int, lo, hi: f32, dst: ^[dynamic][3]f32) {
    clear(dst)
    tmp := make([dynamic][3]f32, 0, 12, context.temp_allocator)
    // keep p[axis] >= lo
    for i in 0 ..< len(src) {
        a, b := src[i], src[(i + 1) % len(src)]
        da, db := a[axis] - lo, b[axis] - lo
        if da >= 0 { append(&tmp, a) }
        if (da >= 0) != (db >= 0) { append(&tmp, a + (b - a) * (da / (da - db))) }
    }
    // keep p[axis] <= hi
    for i in 0 ..< len(tmp) {
        a, b := tmp[i], tmp[(i + 1) % len(tmp)]
        da, db := hi - a[axis], hi - b[axis]
        if da >= 0 { append(dst, a) }
        if (da >= 0) != (db >= 0) { append(dst, a + (b - a) * (da / (da - db))) }
    }
}

@(private="file")
nav_rasterize :: proc(hf: ^Nav_Hf, t: ^R3D_Tri, origin: [3]f32, top: f32, p: ^Nav_Mesh_Params, walk_cos: f32) {
    cs, ch := p.cell_size, p.cell_height
    tmin := linalg_min3(t.a, t.b, t.c)
    tmax := linalg_max3(t.a, t.b, t.c)
    if tmax.y < origin.y || tmin.y > top { return }
    x0 := max(int(math.floor((tmin.x - origin.x) / cs)), 0)
    x1 := min(int(math.floor((tmax.x - origin.x) / cs)), hf.w - 1)
    z0 := max(int(math.floor((tmin.z - origin.z) / cs)), 0)
    z1 := min(int(math.floor((tmax.z - origin.z) / cs)), hf.h - 1)
    if x0 > x1 || z0 > z1 { return }
    walk := t.n.y >= walk_cos
    poly := [3][3]f32{t.a, t.b, t.c}
    row := make([dynamic][3]f32, 0, 12, context.temp_allocator)
    cell := make([dynamic][3]f32, 0, 12, context.temp_allocator)
    for z in z0 ..= z1 {
        zlo := origin.z + f32(z) * cs
        nav_clip(poly[:], 2, zlo, zlo + cs, &row)
        if len(row) < 3 { continue }
        for x in x0 ..= x1 {
            xlo := origin.x + f32(x) * cs
            nav_clip(row[:], 0, xlo, xlo + cs, &cell)
            if len(cell) < 3 { continue }
            ylo, yhi := cell[0].y, cell[0].y
            for v in cell { ylo = min(ylo, v.y); yhi = max(yhi, v.y) }
            if yhi < origin.y || ylo > top { continue }
            smin := i32(math.floor((max(ylo, origin.y) - origin.y) / ch))
            smax := max(i32(math.ceil((min(yhi, top) - origin.y) / ch)), smin + 1)
            nav_hf_add(hf, z * hf.w + x, smin, smax, walk)
        }
    }
}

@(private="file")
linalg_min3 :: proc "contextless" (a, b, c: [3]f32) -> [3]f32 { return {min(a.x, b.x, c.x), min(a.y, b.y, c.y), min(a.z, b.z, c.z)} }
@(private="file")
linalg_max3 :: proc "contextless" (a, b, c: [3]f32) -> [3]f32 { return {max(a.x, b.x, c.x), max(a.y, b.y, c.y), max(a.z, b.z, c.z)} }

// ---------------------------------------------------------------------------
// Build: compact cells, links, erosion
// ---------------------------------------------------------------------------

NAV_DIR :: [4][2]int{{1, 0}, {0, 1}, {-1, 0}, {0, -1}} // +x, +z, -x, -z

@(private="file")
Nav_Build_Cell :: struct {
    y:     f32,
    top:   i32, // voxel units
    ceil:  i32, // bottom of the next span up (voxel units), max(i32) = open sky
    links: [4]i32, // neighbouring cell per NAV_DIR, -1 = none
    dist:  i32,
    alive: bool,
    poly:  i32,
}

@(private="file")
Nav_Build :: struct {
    w, h:      int,
    col_start: []i32,
    cells:     []Nav_Build_Cell,
}

@(private="file")
nav_link_cells :: proc(b: ^Nav_Build, climb, height: i32) {
    for z in 0 ..< b.h {
        for x in 0 ..< b.w {
            col := z * b.w + x
            for ci in b.col_start[col] ..< b.col_start[col + 1] {
                c := &b.cells[ci]
                c.links = {-1, -1, -1, -1}
                for d, di in NAV_DIR {
                    nx, nz := x + d.x, z + d.y
                    if nx < 0 || nz < 0 || nx >= b.w || nz >= b.h { continue }
                    ncol := nz * b.w + nx
                    best: i32 = -1
                    best_dy := i32(max(i32))
                    for ni in b.col_start[ncol] ..< b.col_start[ncol + 1] {
                        n := &b.cells[ni]
                        lo := max(c.top, n.top)
                        hi := min(c.ceil, n.ceil)
                        dy := abs(n.top - c.top)
                        if hi - lo >= height && dy <= climb && dy < best_dy { best, best_dy = ni, dy }
                    }
                    c.links[di] = best
                }
            }
        }
    }
}

// Chamfer distance (2 per straight step, 3 per diagonal) to the nearest cell
// with a missing link; cells nearer than `min_dist` are removed.
@(private="file")
nav_erode :: proc(b: ^Nav_Build, min_dist: i32) {
    BIG :: i32(1 << 20)
    for &c in b.cells {
        c.dist = BIG
        for l in c.links { if l < 0 { c.dist = 0 } }
    }
    relax :: proc(b: ^Nav_Build, ci: i32, d1, d2: int) {
        c := &b.cells[ci]
        a := c.links[d1]
        if a < 0 { return }
        c.dist = min(c.dist, b.cells[a].dist + 2)
        ad := b.cells[a].links[d2]
        if ad >= 0 { c.dist = min(c.dist, b.cells[ad].dist + 3) }
    }
    // forward: from -x and -z (and the diagonals through them)
    for z in 0 ..< b.h {
        for x in 0 ..< b.w {
            col := z * b.w + x
            for ci in b.col_start[col] ..< b.col_start[col + 1] {
                relax(b, ci, 2, 3) // -x, then -z
                relax(b, ci, 3, 0) // -z, then +x
            }
        }
    }
    // backward: from +x and +z
    for z := b.h - 1; z >= 0; z -= 1 {
        for x := b.w - 1; x >= 0; x -= 1 {
            col := z * b.w + x
            for ci in b.col_start[col] ..< b.col_start[col + 1] {
                relax(b, ci, 0, 1) // +x, then +z
                relax(b, ci, 1, 2) // +z, then -x
            }
        }
    }
    for &c in b.cells { c.alive = c.dist >= min_dist }
    for &c in b.cells {
        for &l in c.links { if l >= 0 && !b.cells[l].alive { l = -1 } }
    }
}

// ---------------------------------------------------------------------------
// Build: polygons and portals
// ---------------------------------------------------------------------------

@(private="file")
nav_build_polys :: proc(b: ^Nav_Build, origin: [3]f32, cs: f32, max_side: int, allocator := context.allocator) -> (m: Nav_Mesh) {
    for &c in b.cells { c.poly = -1 }
    polys := make([dynamic]Nav_Poly, allocator)
    row := make([dynamic]i32, context.temp_allocator)
    next := make([dynamic]i32, context.temp_allocator)
    free_cell :: proc(b: ^Nav_Build, ci: i32) -> bool { return ci >= 0 && b.cells[ci].alive && b.cells[ci].poly < 0 }
    for z in 0 ..< b.h {
        for x in 0 ..< b.w {
            col := z * b.w + x
            for ci in b.col_start[col] ..< b.col_start[col + 1] {
                if !free_cell(b, ci) { continue }
                id := i32(len(polys))
                // grow along +x
                clear(&row)
                append(&row, ci)
                for len(row) < max_side {
                    n := b.cells[row[len(row) - 1]].links[0]
                    if !free_cell(b, n) { break }
                    append(&row, n)
                }
                for r in row { b.cells[r].poly = id }
                depth := 1
                // grow along +z while the whole next row is free and linked
                for depth < max_side {
                    clear(&next)
                    ok := true
                    for r, i in row {
                        n := b.cells[r].links[1]
                        if !free_cell(b, n) { ok = false; break }
                        if i > 0 && b.cells[next[i - 1]].links[0] != n { ok = false; break }
                        append(&next, n)
                    }
                    if !ok { break }
                    for n in next { b.cells[n].poly = id }
                    row, next = next, row
                    depth += 1
                }
                append(&polys, Nav_Poly{x0 = i32(x), z0 = i32(z), x1 = i32(x + len(row)), z1 = i32(z + depth)})
            }
        }
    }
    // the cells of each polygon (for portals and mean height)
    by_poly := make([][dynamic]i32, len(polys), context.temp_allocator)
    for &l in by_poly { l = make([dynamic]i32, context.temp_allocator) }
    for c, ci in b.cells { if c.poly >= 0 { append(&by_poly[c.poly], i32(ci)) } }
    // a cell's (x, z) from its index
    cell_xz := make([][2]i32, len(b.cells), context.temp_allocator)
    for z in 0 ..< b.h {
        for x in 0 ..< b.w {
            col := z * b.w + x
            for ci in b.col_start[col] ..< b.col_start[col + 1] { cell_xz[ci] = {i32(x), i32(z)} }
        }
    }
    links := make([dynamic]Nav_Link, allocator)
    for &p, pi in polys {
        sum: f32
        for ci in by_poly[pi] { sum += b.cells[ci].y }
        p.y = sum / f32(max(len(by_poly[pi]), 1))
        p.first_link = i32(len(links))
        // per side, runs of boundary cells that link into the same polygon
        for side in 0 ..< 4 {
            run_to: i32 = -1
            run_a, run_b: [3]f32
            edge := make([dynamic]i32, context.temp_allocator)
            for ci in by_poly[pi] {
                xz := cell_xz[ci]
                on := false
                switch side {
                case 0: on = xz.x == p.x1 - 1
                case 1: on = xz.y == p.z1 - 1
                case 2: on = xz.x == p.x0
                case 3: on = xz.y == p.z0
                }
                if on { append(&edge, ci) }
            }
            // order along the side: by z for the x sides, by x for the z sides
            slice.sort_by(edge[:], proc(a, b: i32) -> bool { return a < b }) // stable base order
            sort_along(edge[:], cell_xz, side == 0 || side == 2)
            for ci in edge {
                n := b.cells[ci].links[side]
                to: i32 = n >= 0 ? b.cells[n].poly : -1
                if to == i32(pi) { to = -1 }
                xz := cell_xz[ci]
                // the cell's edge on this side
                x0 := origin.x + f32(xz.x) * cs
                z0 := origin.z + f32(xz.y) * cs
                y := n >= 0 ? max(b.cells[ci].y, b.cells[n].y) : b.cells[ci].y
                ea, eb: [3]f32
                switch side {
                case 0: ea, eb = {x0 + cs, y, z0}, {x0 + cs, y, z0 + cs}
                case 1: ea, eb = {x0, y, z0 + cs}, {x0 + cs, y, z0 + cs}
                case 2: ea, eb = {x0, y, z0}, {x0, y, z0 + cs}
                case 3: ea, eb = {x0, y, z0}, {x0 + cs, y, z0}
                }
                contiguous := run_to >= 0 && to == run_to && abs(run_b.x - ea.x) + abs(run_b.z - ea.z) < cs * 0.01
                if contiguous {
                    run_b = eb
                    continue
                }
                if run_to >= 0 { append(&links, Nav_Link{to = run_to, a = run_a, b = run_b}) }
                run_to, run_a, run_b = to, ea, eb
            }
            if run_to >= 0 { append(&links, Nav_Link{to = run_to, a = run_a, b = run_b}) }
        }
        p.link_count = i32(len(links)) - p.first_link
    }
    // islands
    for &p in polys { p.island = -1 }
    stack := make([dynamic]i32, context.temp_allocator)
    island: i32
    for start in 0 ..< len(polys) {
        if polys[start].island >= 0 { continue }
        polys[start].island = island
        append(&stack, i32(start))
        for len(stack) > 0 {
            cur := pop(&stack)
            pp := polys[cur]
            for li in pp.first_link ..< pp.first_link + pp.link_count {
                to := links[li].to
                if polys[to].island < 0 { polys[to].island = island; append(&stack, to) }
            }
        }
        island += 1
    }
    // compact cells: only the walkable ones stay
    m.w, m.h = b.w, b.h
    m.col_start = make([]i32, b.w * b.h + 1, allocator)
    cells := make([dynamic]Nav_Cell, allocator)
    for col in 0 ..< b.w * b.h {
        m.col_start[col] = i32(len(cells))
        for ci in b.col_start[col] ..< b.col_start[col + 1] {
            c := b.cells[ci]
            if c.alive { append(&cells, Nav_Cell{y = c.y, poly = c.poly}) }
        }
    }
    m.col_start[b.w * b.h] = i32(len(cells))
    m.cells = cells[:]
    m.polys = polys[:]
    m.links = links[:]
    return m
}

@(private="file")
sort_along :: proc(edge: []i32, xz: [][2]i32, by_z: bool) {
    // insertion sort (edges are short and nearly sorted)
    for i in 1 ..< len(edge) {
        v := edge[i]
        k := by_z ? xz[v].y : xz[v].x
        j := i - 1
        for j >= 0 && (by_z ? xz[edge[j]].y : xz[edge[j]].x) > k {
            edge[j + 1] = edge[j]
            j -= 1
        }
        edge[j + 1] = v
    }
}

// ---------------------------------------------------------------------------
// Build entry points
// ---------------------------------------------------------------------------

// Builds a navmesh from triangles over the box bmin..bmax (world space).
nav_mesh_build_tris :: proc(tris: []R3D_Tri, bmin, bmax: [3]f32, params := NAV_MESH_DEFAULTS, allocator := context.allocator) -> (m: Nav_Mesh, ok: bool) {
    p := params
    if p.cell_size <= 0 || p.cell_height <= 0 || p.max_poly_cells < 1 { return {}, false }
    w := int(math.ceil((bmax.x - bmin.x) / p.cell_size))
    h := int(math.ceil((bmax.z - bmin.z) / p.cell_size))
    if w <= 0 || h <= 0 || w * h > 16_000_000 { return {}, false }
    hf := Nav_Hf{w = w, h = h, free = -1}
    hf.head = make([]i32, w * h)
    defer delete(hf.head)
    hf.spans = make([dynamic]Nav_Span)
    defer delete(hf.spans)
    slice.fill(hf.head, -1)
    walk_cos := math.cos(math.to_radians(p.max_slope_deg))
    for &t in tris {
        nav_rasterize(&hf, &t, bmin, bmax.y, &p, walk_cos)
    }
    climb := i32(math.floor(p.max_climb / p.cell_height))
    height := i32(math.ceil(p.agent_height / p.cell_height))
    // low steps: a non-walkable span just above a walkable one becomes walkable
    for col in 0 ..< w * h {
        prev_walk := false
        prev_top: i32 = 0
        for si := hf.head[col]; si != -1; si = hf.spans[si].next {
            s := &hf.spans[si]
            was := s.walk
            if !s.walk && prev_walk && s.ymax - prev_top <= climb { s.walk = true }
            prev_walk, prev_top = was, s.ymax
        }
    }
    // walkable cells with headroom
    b := Nav_Build{w = w, h = h}
    b.col_start = make([]i32, w * h + 1)
    defer delete(b.col_start)
    cells := make([dynamic]Nav_Build_Cell)
    defer delete(cells)
    for col in 0 ..< w * h {
        b.col_start[col] = i32(len(cells))
        for si := hf.head[col]; si != -1; si = hf.spans[si].next {
            s := hf.spans[si]
            if !s.walk { continue }
            ceil := s.next != -1 ? hf.spans[s.next].ymin : i32(max(i32) / 2)
            if ceil - s.ymax < height { continue }
            append(&cells, Nav_Build_Cell{y = bmin.y + f32(s.ymax) * p.cell_height, top = s.ymax, ceil = ceil, alive = true})
        }
    }
    b.col_start[w * h] = i32(len(cells))
    b.cells = cells[:]
    nav_link_cells(&b, climb, height)
    radius_cells := i32(math.ceil(p.agent_radius / p.cell_size))
    nav_erode(&b, radius_cells * 2)
    m = nav_build_polys(&b, bmin, p.cell_size, p.max_poly_cells, allocator)
    m.params = p
    m.origin = bmin
    m.hash = nav_mesh_hash(tris, bmin, bmax, p)
    return m, true
}

// Builds from a collision world (every triangle under `mask` in the box).
nav_mesh_build :: proc(world: ^R3D_Collision_World, bmin, bmax: [3]f32, mask: u32, params := NAV_MESH_DEFAULTS, allocator := context.allocator) -> (Nav_Mesh, bool) {
    tris := r3d_world_gather(world, bmin, bmax, mask)
    return nav_mesh_build_tris(tris, bmin, bmax, params, allocator)
}

// Hash of the build input: parameters, bounds and every triangle.
nav_mesh_hash :: proc(tris: []R3D_Tri, bmin, bmax: [3]f32, params: Nav_Mesh_Params) -> u64 {
    p := params
    box := [2][3]f32{bmin, bmax}
    h := hash.fnv64a(slice.bytes_from_ptr(&p, size_of(p)))
    h = hash.fnv64a(slice.bytes_from_ptr(&box, size_of(box)), h)
    for &t in tris {
        v := [3][3]f32{t.a, t.b, t.c}
        h = hash.fnv64a(slice.bytes_from_ptr(&v, size_of(v)), h)
    }
    return h
}

// Navmesh over a 2D grid (pathfind.odin): every open cell is walkable at
// height 0, on the XZ plane (grid y = world z); no erosion (the grid already
// encodes clearance). Path queries then take {x, 0, y} positions.
nav_mesh_from_grid :: proc(g: ^Nav_Grid, max_poly_cells := 48, allocator := context.allocator) -> Nav_Mesh {
    b := Nav_Build{w = g.w, h = g.h}
    b.col_start = make([]i32, g.w * g.h + 1)
    defer delete(b.col_start)
    cells := make([dynamic]Nav_Build_Cell)
    defer delete(cells)
    for y in 0 ..< g.h {
        for x in 0 ..< g.w {
            b.col_start[y * g.w + x] = i32(len(cells))
            if g.cost[y * g.w + x] != NAV_BLOCKED { append(&cells, Nav_Build_Cell{ceil = 1 << 20, alive = true}) }
        }
    }
    b.col_start[g.w * g.h] = i32(len(cells))
    b.cells = cells[:]
    nav_link_cells(&b, 0, 1)
    m := nav_build_polys(&b, {g.origin.x, 0, g.origin.y}, g.cell, max_poly_cells, allocator)
    m.params = NAV_MESH_DEFAULTS
    m.params.cell_size = g.cell
    m.params.agent_radius = 0
    m.params.max_poly_cells = max_poly_cells
    m.origin = {g.origin.x, 0, g.origin.y}
    m.hash = hash.fnv64a(g.cost)
    return m
}

// ---------------------------------------------------------------------------
// Save / load / cache
// ---------------------------------------------------------------------------

NAV_MESH_MAGIC :: "VNAV"
NAV_MESH_VERSION :: u32(1)

// Serialized mesh (little endian, deterministic: the same build gives the same bytes).
nav_mesh_save :: proc(m: ^Nav_Mesh, allocator := context.allocator) -> []u8 {
    w := Ser_Writer{buf = make([dynamic]u8, allocator)}
    ser_write_bytes(&w, transmute([]u8)string(NAV_MESH_MAGIC))
    ser_write_u32(&w, NAV_MESH_VERSION)
    ser_write_u64(&w, m.hash)
    p := m.params
    ser_write_f32(&w, p.cell_size); ser_write_f32(&w, p.cell_height); ser_write_f32(&w, p.agent_radius)
    ser_write_f32(&w, p.agent_height); ser_write_f32(&w, p.max_climb); ser_write_f32(&w, p.max_slope_deg)
    ser_write_u32(&w, u32(p.max_poly_cells))
    for v in m.origin { ser_write_f32(&w, v) }
    ser_write_u32(&w, u32(m.w)); ser_write_u32(&w, u32(m.h))
    ser_write_u32(&w, u32(len(m.cells))); ser_write_u32(&w, u32(len(m.polys))); ser_write_u32(&w, u32(len(m.links)))
    for s in m.col_start { ser_write_u32(&w, u32(s)) }
    for c in m.cells { ser_write_f32(&w, c.y); ser_write_u32(&w, u32(c.poly)) }
    for p in m.polys {
        ser_write_u32(&w, u32(p.x0)); ser_write_u32(&w, u32(p.z0)); ser_write_u32(&w, u32(p.x1)); ser_write_u32(&w, u32(p.z1))
        ser_write_u32(&w, u32(p.first_link)); ser_write_u32(&w, u32(p.link_count)); ser_write_f32(&w, p.y); ser_write_u32(&w, u32(p.island))
    }
    for l in m.links {
        ser_write_u32(&w, u32(l.to))
        for v in l.a { ser_write_f32(&w, v) }
        for v in l.b { ser_write_f32(&w, v) }
    }
    return w.buf[:]
}

nav_mesh_load :: proc(data: []u8, allocator := context.allocator) -> (m: Nav_Mesh, ok: bool) {
    r := ser_reader(data)
    if string(ser_read_bytes(&r)) != NAV_MESH_MAGIC || ser_read_u32(&r) != NAV_MESH_VERSION { return {}, false }
    m.hash = ser_read_u64(&r)
    p := &m.params
    p.cell_size = ser_read_f32(&r); p.cell_height = ser_read_f32(&r); p.agent_radius = ser_read_f32(&r)
    p.agent_height = ser_read_f32(&r); p.max_climb = ser_read_f32(&r); p.max_slope_deg = ser_read_f32(&r)
    p.max_poly_cells = int(ser_read_u32(&r))
    for i in 0 ..< 3 { m.origin[i] = ser_read_f32(&r) }
    m.w, m.h = int(ser_read_u32(&r)), int(ser_read_u32(&r))
    nc, np, nl := int(ser_read_u32(&r)), int(ser_read_u32(&r)), int(ser_read_u32(&r))
    if r.err || m.w <= 0 || m.h <= 0 || m.w > 16_000_000 || m.h > 16_000_000 || m.w * m.h > 16_000_000 || (m.w * m.h + 1 + nc * 2 + np * 8 + nl * 7) * 4 > len(data) { return {}, false }
    m.col_start = make([]i32, m.w * m.h + 1, allocator)
    for &s in m.col_start { s = i32(ser_read_u32(&r)) }
    m.cells = make([]Nav_Cell, nc, allocator)
    for &c in m.cells { c.y = ser_read_f32(&r); c.poly = i32(ser_read_u32(&r)) }
    m.polys = make([]Nav_Poly, np, allocator)
    for &q in m.polys {
        q.x0 = i32(ser_read_u32(&r)); q.z0 = i32(ser_read_u32(&r)); q.x1 = i32(ser_read_u32(&r)); q.z1 = i32(ser_read_u32(&r))
        q.first_link = i32(ser_read_u32(&r)); q.link_count = i32(ser_read_u32(&r)); q.y = ser_read_f32(&r); q.island = i32(ser_read_u32(&r))
    }
    m.links = make([]Nav_Link, nl, allocator)
    for &l in m.links {
        l.to = i32(ser_read_u32(&r))
        for i in 0 ..< 3 { l.a[i] = ser_read_f32(&r) }
        for i in 0 ..< 3 { l.b[i] = ser_read_f32(&r) }
    }
    // structural checks: a damaged file must not index out of range
    bad := r.err || m.col_start[m.w * m.h] != i32(nc)
    for c in m.cells { if c.poly < 0 || int(c.poly) >= np { bad = true } }
    for q in m.polys { if q.first_link < 0 || q.link_count < 0 || int(q.first_link) + int(q.link_count) > nl { bad = true } }
    for l in m.links { if l.to < 0 || int(l.to) >= np { bad = true } }
    for i in 0 ..< m.w * m.h { if m.col_start[i] < 0 || m.col_start[i] > m.col_start[i + 1] { bad = true } }
    if bad {
        nav_mesh_destroy(&m)
        return {}, false
    }
    return m, true
}

// Loads `cache_path` when it holds a mesh of the same input (geometry hash),
// else builds and writes it ("" = no cache). from_cache tells which happened.
nav_mesh_build_cached :: proc(world: ^R3D_Collision_World, bmin, bmax: [3]f32, mask: u32, params: Nav_Mesh_Params, cache_path: string, allocator := context.allocator) -> (m: Nav_Mesh, from_cache: bool, ok: bool) {
    tris := r3d_world_gather(world, bmin, bmax, mask)
    want := nav_mesh_hash(tris, bmin, bmax, params)
    if len(cache_path) > 0 {
        if data, err := os.read_entire_file_from_path(cache_path, context.temp_allocator); err == nil {
            if cached, lok := nav_mesh_load(data, allocator); lok {
                if cached.hash == want { return cached, true, true }
                nav_mesh_destroy(&cached)
            }
        }
    }
    m, ok = nav_mesh_build_tris(tris, bmin, bmax, params, allocator)
    if ok && len(cache_path) > 0 {
        bytes := nav_mesh_save(&m, context.temp_allocator)
        _ = os.write_entire_file(cache_path, bytes)
    }
    return m, false, ok
}

// ---------------------------------------------------------------------------
// Queries
// ---------------------------------------------------------------------------

nav_mesh_column :: proc "contextless" (m: ^Nav_Mesh, x, z: int) -> (lo, hi: i32) {
    if x < 0 || z < 0 || x >= m.w || z >= m.h { return 0, 0 }
    col := z * m.w + x
    return m.col_start[col], m.col_start[col + 1]
}

// The walkable cell under `p` whose surface is nearest p.y (within reach_y).
nav_mesh_cell_at :: proc "contextless" (m: ^Nav_Mesh, p: [3]f32, reach_y: f32 = 2) -> (cell: i32, ok: bool) {
    x := int(math.floor((p.x - m.origin.x) / m.params.cell_size))
    z := int(math.floor((p.z - m.origin.z) / m.params.cell_size))
    lo, hi := nav_mesh_column(m, x, z)
    best_d := reach_y
    cell = -1
    for ci in lo ..< hi {
        d := abs(m.cells[ci].y - p.y)
        if d <= best_d { best_d, cell = d, ci }
    }
    return cell, cell >= 0
}

// Polygon under `p`, or -1.
nav_mesh_poly_at :: proc "contextless" (m: ^Nav_Mesh, p: [3]f32, reach_y: f32 = 2) -> i32 {
    c, ok := nav_mesh_cell_at(m, p, reach_y)
    return ok ? m.cells[c].poly : -1
}

// Nearest point on the mesh within `max_dist` (horizontal) of p, at the
// surface height; searches rings of cells outwards.
nav_mesh_nearest :: proc "contextless" (m: ^Nav_Mesh, p: [3]f32, max_dist: f32 = 2, reach_y: f32 = 2) -> (q: [3]f32, poly: i32, ok: bool) {
    cs := m.params.cell_size
    if c, found := nav_mesh_cell_at(m, p, reach_y); found { return {p.x, m.cells[c].y, p.z}, m.cells[c].poly, true }
    cx := int(math.floor((p.x - m.origin.x) / cs))
    cz := int(math.floor((p.z - m.origin.z) / cs))
    rings := int(math.ceil(max_dist / cs))
    best := max_dist * max_dist
    poly = -1
    for r in 1 ..= rings {
        for dz in -r ..= r {
            for dx in -r ..= r {
                if max(abs(dx), abs(dz)) != r { continue }
                lo, hi := nav_mesh_column(m, cx + dx, cz + dz)
                for ci in lo ..< hi {
                    if abs(m.cells[ci].y - p.y) > reach_y { continue }
                    // closest point of that cell's square
                    x0 := m.origin.x + f32(cx + dx) * cs
                    z0 := m.origin.z + f32(cz + dz) * cs
                    sx := min(max(p.x, x0 + cs * 0.01), x0 + cs * 0.99)
                    sz := min(max(p.z, z0 + cs * 0.01), z0 + cs * 0.99)
                    d := (sx - p.x) * (sx - p.x) + (sz - p.z) * (sz - p.z)
                    if d < best { best, q, poly = d, {sx, m.cells[ci].y, sz}, m.cells[ci].poly }
                }
            }
        }
        if poly >= 0 { return q, poly, true }
    }
    return {}, -1, false
}

// Surface height under p (nearest layer to p.y).
nav_mesh_height :: proc "contextless" (m: ^Nav_Mesh, p: [3]f32, reach_y: f32 = 2) -> (y: f32, ok: bool) {
    c, found := nav_mesh_cell_at(m, p, reach_y)
    if !found { return 0, false }
    return m.cells[c].y, true
}

nav_poly_center :: proc "contextless" (m: ^Nav_Mesh, p: ^Nav_Poly) -> [3]f32 {
    cs := m.params.cell_size
    return {m.origin.x + f32(p.x0 + p.x1) * 0.5 * cs, p.y, m.origin.z + f32(p.z0 + p.z1) * 0.5 * cs}
}

@(private="file")
Nav_Node :: struct {
    g:      f32,
    pos:    [3]f32,
    parent: i32,
    link:   i32, // link taken from the parent
    state:  u8,  // 0 new, 1 open, 2 closed
}

@(private="file")
Nav_Q :: struct { f: f32, poly: i32 }

@(private="file")
nav_q_less :: proc "contextless" (a, b: Nav_Q) -> bool { return a.f < b.f || (a.f == b.f && a.poly < b.poly) }

@(private="file")
nav_q_push :: proc(h: ^[dynamic]Nav_Q, v: Nav_Q) {
    append(h, v)
    i := len(h) - 1
    for i > 0 {
        parent := (i - 1) / 2
        if !nav_q_less(h[i], h[parent]) { break }
        h[i], h[parent] = h[parent], h[i]
        i = parent
    }
}

@(private="file")
nav_q_pop :: proc(h: ^[dynamic]Nav_Q) -> Nav_Q {
    top := h[0]
    last := pop(h)
    if len(h) > 0 {
        h[0] = last
        i := 0
        for {
            l, r := 2 * i + 1, 2 * i + 2
            s := i
            if l < len(h) && nav_q_less(h[l], h[s]) { s = l }
            if r < len(h) && nav_q_less(h[r], h[s]) { s = r }
            if s == i { break }
            h[i], h[s] = h[s], h[i]
            i = s
        }
    }
    return top
}

@(private="file")
nav_dist :: proc "contextless" (a, b: [3]f32) -> f32 {
    d := b - a
    return math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)
}

// Polygon corridor from start to goal (A* over polygons; node positions are
// portal midpoints). Returns the polygons and the links taken between them.
nav_mesh_find_corridor :: proc(m: ^Nav_Mesh, start, goal: [3]f32, start_poly, goal_poly: i32, allocator := context.temp_allocator) -> (polys: []i32, links: []i32, ok: bool) {
    if start_poly < 0 || goal_poly < 0 { return nil, nil, false }
    if m.polys[start_poly].island != m.polys[goal_poly].island { return nil, nil, false }
    nodes := make([]Nav_Node, len(m.polys), context.temp_allocator)
    open := make([dynamic]Nav_Q, context.temp_allocator)
    nodes[start_poly] = {g = 0, pos = start, parent = -1, link = -1, state = 1}
    nav_q_push(&open, {nav_dist(start, goal), start_poly})
    found := false
    for len(open) > 0 {
        cur := nav_q_pop(&open)
        n := &nodes[cur.poly]
        if n.state == 2 { continue }
        n.state = 2
        if cur.poly == goal_poly { found = true; break }
        p := &m.polys[cur.poly]
        for li in p.first_link ..< p.first_link + p.link_count {
            l := &m.links[li]
            nb := &nodes[l.to]
            if nb.state == 2 { continue }
            mid := (l.a + l.b) * 0.5
            end := l.to == goal_poly ? goal : mid
            g := n.g + nav_dist(n.pos, mid) + (l.to == goal_poly ? nav_dist(mid, goal) : 0)
            if nb.state == 1 && g >= nb.g { continue }
            nb^ = {g = g, pos = mid, parent = cur.poly, link = li, state = 1}
            nav_q_push(&open, {g + nav_dist(end, goal) * 0.999, l.to})
        }
    }
    if !found { return nil, nil, false }
    rp := make([dynamic]i32, context.temp_allocator)
    rl := make([dynamic]i32, context.temp_allocator)
    for c := goal_poly; c != -1; c = nodes[c].parent {
        append(&rp, c)
        if nodes[c].link >= 0 { append(&rl, nodes[c].link) }
    }
    slice.reverse(rp[:])
    slice.reverse(rl[:])
    polys = make([]i32, len(rp), allocator)
    links = make([]i32, len(rl), allocator)
    copy(polys, rp[:])
    copy(links, rl[:])
    return polys, links, true
}

// True when all four cells around a grid vertex are walkable at its height
// (an interior vertex, not on the mesh border).
@(private="file")
nav_vertex_open :: proc "contextless" (m: ^Nav_Mesh, v: [3]f32) -> bool {
    cs := m.params.cell_size
    vx := int(math.round((v.x - m.origin.x) / cs))
    vz := int(math.round((v.z - m.origin.z) / cs))
    for d in ([4][2]int{{-1, -1}, {0, -1}, {-1, 0}, {0, 0}}) {
        lo, hi := nav_mesh_column(m, vx + d.x, vz + d.y)
        found := false
        for ci in lo ..< hi { if abs(m.cells[ci].y - v.y) <= m.params.max_climb + 0.01 { found = true; break } }
        if !found { return false }
    }
    return true
}

// How far path corners on the mesh border sit inside their portal (m).
NAV_CORNER_INSET :: f32(0.05)

@(private="file")
nav_cross :: proc "contextless" (o, a, b: [3]f32) -> f32 {
    return (a.x - o.x) * (b.z - o.z) - (a.z - o.z) * (b.x - o.x)
}

@(private="file")
nav_same :: proc "contextless" (a, b: [3]f32) -> bool { return abs(a.x - b.x) < 1e-4 && abs(a.z - b.z) < 1e-4 }

// Shortest path from start to goal on the mesh: the corridor's portals
// string-pulled (funnel algorithm) into corner points, start first and goal
// last (both snapped onto the mesh). Empty and false when unreachable.
nav_mesh_find_path :: proc(m: ^Nav_Mesh, start, goal: [3]f32, allocator := context.allocator) -> (path: [dynamic][3]f32, ok: bool) {
    path = make([dynamic][3]f32, allocator)
    s, sp, sok := nav_mesh_nearest(m, start)
    g, gp, gok := nav_mesh_nearest(m, goal)
    if !sok || !gok { return path, false }
    polys, links, cok := nav_mesh_find_corridor(m, s, g, sp, gp)
    if !cok { return path, false }
    // portals as (left, right) seen walking from one polygon into the next
    n := len(links) + 2
    left := make([][3]f32, n, context.temp_allocator)
    right := make([][3]f32, n, context.temp_allocator)
    left[0], right[0] = s, s
    for li, i in links {
        l := &m.links[li]
        from := nav_poly_center(m, &m.polys[polys[i]])
        to := nav_poly_center(m, &m.polys[polys[i + 1]])
        dir := to - from
        mid := (l.a + l.b) * 0.5
        // portal ends pulled a little inwards: a corner exactly on the mesh
        // border would put a path follower off the mesh on the smallest drift
        half := nav_dist(l.a, mid)
        pull := half > 1e-4 ? min(NAV_CORNER_INSET, half * 0.5) / half : 0
        pa, pb := l.a, l.b
        if !nav_vertex_open(m, l.a) { pa = l.a + (mid - l.a) * pull }
        if !nav_vertex_open(m, l.b) { pb = l.b + (mid - l.b) * pull }
        // left of the travel direction = positive cross
        if (dir.x * (l.a.z - mid.z) - dir.z * (l.a.x - mid.x)) > 0 {
            left[i + 1], right[i + 1] = pa, pb
        } else {
            left[i + 1], right[i + 1] = pb, pa
        }
    }
    left[n - 1], right[n - 1] = g, g
    // simple stupid funnel
    append(&path, s)
    apex, fl, fr := s, left[0], right[0]
    apex_i, left_i, right_i := 0, 0, 0
    for i := 1; i < n; i += 1 {
        l, r := left[i], right[i]
        // tighten the right side: r on or left of apex->fr
        if nav_cross(apex, fr, r) >= 0 {
            if nav_same(apex, fr) || !(nav_cross(apex, fl, r) > 0) {
                fr, right_i = r, i
            } else {
                // right crossed the left: the left corner becomes the apex
                if !nav_same(path[len(path) - 1], fl) { append(&path, fl) }
                apex, apex_i = fl, left_i
                fl, fr, left_i, right_i = apex, apex, apex_i, apex_i
                i = apex_i
                continue
            }
        }
        // tighten the left side: l on or right of apex->fl
        if nav_cross(apex, fl, l) <= 0 {
            if nav_same(apex, fl) || !(nav_cross(apex, fr, l) < 0) {
                fl, left_i = l, i
            } else {
                if !nav_same(path[len(path) - 1], fr) { append(&path, fr) }
                apex, apex_i = fr, right_i
                fl, fr, left_i, right_i = apex, apex, apex_i, apex_i
                i = apex_i
                continue
            }
        }
    }
    if !nav_same(path[len(path) - 1], g) { append(&path, g) } else { path[len(path) - 1] = g }
    return path, true
}

nav_path_length :: proc "contextless" (path: [][3]f32) -> f32 {
    total: f32
    for i in 1 ..< len(path) { total += nav_dist(path[i - 1], path[i]) }
    return total
}

// ---------------------------------------------------------------------------
// Agent: follow a path, keep apart from other agents, stay on the mesh
// ---------------------------------------------------------------------------

Nav_Agent :: struct {
    pos:        [3]f32,
    vel:        [3]f32,
    speed:      f32,  // m/s
    radius:     f32,  // for separation between agents
    target:     [3]f32,
    has_target: bool,
    path:       [dynamic][3]f32,
    corner:     int,  // next path point
    arrived:    bool,
    repath_in:  f32,  // seconds until the next repath (while a target is set)
}

nav_agent_destroy :: proc(a: ^Nav_Agent) { delete(a.path) }

// Sets (or moves) the target. Re-plans when it moved more than `replan` m;
// false when the target cannot be reached.
nav_agent_set_target :: proc(m: ^Nav_Mesh, a: ^Nav_Agent, target: [3]f32, replan: f32 = 0.5) -> bool {
    if a.has_target && nav_dist(a.target, target) < replan && len(a.path) > 0 { return true }
    a.target = target
    a.has_target = true
    a.arrived = false
    delete(a.path)
    path, ok := nav_mesh_find_path(m, a.pos, target)
    a.path = path
    a.corner = min(1, len(path))
    a.repath_in = 1
    if !ok { a.has_target = false }
    return ok
}

nav_agent_stop :: proc(a: ^Nav_Agent) {
    a.has_target = false
    a.vel = {}
    clear(&a.path)
}

// One tick: steer to the next corner (slowing for the last one), push away
// from `others` (agents to keep clear of; the agent itself is skipped), then
// move and stay on the mesh (sliding along its edges).
nav_agent_step :: proc(m: ^Nav_Mesh, a: ^Nav_Agent, dt: f32, others: []^Nav_Agent = nil) {
    desired: [3]f32
    if a.has_target && !a.arrived {
        a.repath_in -= dt
        if a.repath_in <= 0 {
            t := a.target
            a.has_target = false
            nav_agent_set_target(m, a, t)
        }
        for a.corner < len(a.path) - 1 {
            c := a.path[a.corner]
            if (c.x - a.pos.x) * (c.x - a.pos.x) + (c.z - a.pos.z) * (c.z - a.pos.z) > 0.15 * 0.15 { break }
            a.corner += 1
        }
        if a.corner < len(a.path) {
            c := a.path[a.corner]
            d := [3]f32{c.x - a.pos.x, 0, c.z - a.pos.z}
            dist := math.sqrt(d.x * d.x + d.z * d.z)
            last := a.corner == len(a.path) - 1
            if last && dist < 0.1 {
                a.arrived = true
            } else if dist > 1e-5 {
                speed := a.speed
                if last { speed = min(speed, dist * 2) } // arrive
                desired = d / dist * speed
            }
        } else {
            a.arrived = true
        }
    }
    // separation, plus a side step to the right of travel for agents ahead
    // (two agents meeting head-on pass instead of pushing each other back)
    push: [3]f32
    dsp := math.sqrt(desired.x * desired.x + desired.z * desired.z)
    for o in others {
        if o == a { continue }
        d := [3]f32{a.pos.x - o.pos.x, 0, a.pos.z - o.pos.z}
        dist := math.sqrt(d.x * d.x + d.z * d.z)
        if dsp > 1e-4 && dist < (a.radius + o.radius) * 3 {
            fwd := desired / dsp
            if -(d.x * fwd.x + d.z * fwd.z) > 0 { // the other is ahead
                right := [3]f32{-fwd.z, 0, fwd.x}
                push += right * (1 - dist / ((a.radius + o.radius) * 3)) * 0.8
            }
        }
        reach := a.radius + o.radius + 0.2
        if dist >= reach { continue }
        if dist < 1e-4 { d, dist = {1, 0, 0}, 1 } // coincident: a fixed side, deterministic
        push += d / dist * ((reach - dist) / reach)
    }
    v := desired + push * max(a.speed, 0.5)
    sp := math.sqrt(v.x * v.x + v.z * v.z)
    if sp > a.speed && sp > 0 { v *= a.speed / sp }
    a.vel = v
    // move, staying on the mesh: try the full step, then each axis alone
    try := [3][3]f32{{a.pos.x + v.x * dt, a.pos.y, a.pos.z + v.z * dt}, {a.pos.x + v.x * dt, a.pos.y, a.pos.z}, {a.pos.x, a.pos.y, a.pos.z + v.z * dt}}
    for p in try {
        if y, ok := nav_mesh_height(m, p, m.params.max_climb + 0.5); ok {
            a.pos = {p.x, y, p.z}
            return
        }
    }
    // blocked on every axis (or pushed off the mesh): back onto the nearest walkable point
    if q, _, ok := nav_mesh_nearest(m, try[0], 1, m.params.max_climb + 0.5); ok { a.pos = q }
}

// ---------------------------------------------------------------------------
// Debug drawing (any renderer)
// ---------------------------------------------------------------------------

Nav_Line_Emit :: #type proc(user: rawptr, a, b: [3]f32, color: [4]f32)

NAV_DEBUG_EDGE :: [4]f32{0.25, 0.8, 1.0, 0.9}
NAV_DEBUG_PORTAL :: [4]f32{0.25, 0.8, 1.0, 0.3}
NAV_DEBUG_PATH :: [4]f32{1.0, 0.75, 0.2, 1}

// Polygon outlines (solid on walls and drops, faint on portals) and an
// optional path, lifted `lift` m above the surface.
nav_mesh_debug_lines :: proc(m: ^Nav_Mesh, emit: Nav_Line_Emit, user: rawptr, path: [][3]f32 = nil, lift: f32 = 0.06) {
    cs := m.params.cell_size
    for z in 0 ..< m.h {
        for x in 0 ..< m.w {
            lo, hi := nav_mesh_column(m, x, z)
            for ci in lo ..< hi {
                c := m.cells[ci]
                y := c.y + lift
                x0, z0 := m.origin.x + f32(x) * cs, m.origin.z + f32(z) * cs
                corners := [4][3]f32{{x0 + cs, y, z0}, {x0 + cs, y, z0 + cs}, {x0, y, z0 + cs}, {x0, y, z0}}
                // each side: draw when the neighbour cell is in another polygon or missing
                for d, di in NAV_DIR {
                    nlo, nhi := nav_mesh_column(m, x + d.x, z + d.y)
                    other: i32 = -1
                    for ni in nlo ..< nhi {
                        if abs(m.cells[ni].y - c.y) <= m.params.max_climb + 0.01 { other = m.cells[ni].poly; break }
                    }
                    if other == c.poly { continue }
                    a, b: [3]f32
                    switch di {
                    case 0: a, b = corners[0], corners[1]
                    case 1: a, b = corners[1], corners[2]
                    case 2: a, b = corners[2], corners[3]
                    case 3: a, b = corners[3], corners[0]
                    }
                    if other >= 0 {
                        if di < 2 { emit(user, a, b, NAV_DEBUG_PORTAL) } // shared edges once
                    } else {
                        emit(user, a, b, NAV_DEBUG_EDGE)
                    }
                }
            }
        }
    }
    for i in 1 ..< len(path) {
        up := [3]f32{0, lift * 3, 0}
        emit(user, path[i - 1] + up, path[i] + up, NAV_DEBUG_PATH)
    }
}

// Navmesh and path overlay on the GL 3D renderer's debug lines.
gl3d_nav_mesh_debug :: proc(r: ^GL3D_Renderer, m: ^Nav_Mesh, path: [][3]f32 = nil, lift: f32 = 0.06) {
    emit :: proc(user: rawptr, a, b: [3]f32, color: [4]f32) { gl3d_debug_line((^GL3D_Renderer)(user), a, b, color) }
    nav_mesh_debug_lines(m, emit, r, path, lift)
}
