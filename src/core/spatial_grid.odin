package voidengine

// ============================================================================
// spatial_grid — a uniform grid over points on a plane, rebuilt each step
// (genre Phase 6, docs/SCALE.md): crowd neighbours, horde enemies, creeps,
// bullets. Build is a counting sort (two passes over the points, no maps, no
// per-cell allocations); inside a cell the points keep their index order, so
// queries are deterministic. spatial_grid_query returns every point within r
// of p in ascending index order: the same list a brute-force scan gives.
//
//   g: Spatial_Grid
//   spatial_grid_build(&g, positions, cell = 2)   // bounds from the points
//   spatial_grid_query(&g, positions, p, r, &out)
//   spatial_grid_destroy(&g)
// ============================================================================

import "core:math"
import "core:slice"

Spatial_Grid :: struct {
    cell:    f32,
    inv:     f32,
    origin:  [2]f32,
    w, h:    int,
    start:   [dynamic]i32, // per cell: first item (w * h + 1 entries)
    items:   [dynamic]i32, // point indices, grouped by cell, ascending inside a cell
    cell_of: [dynamic]i32, // per point: its cell
    checks:  int,          // distance tests by queries since the build (stats)
}

SPATIAL_GRID_MAX_CELLS :: 1 << 22

spatial_grid_destroy :: proc(g: ^Spatial_Grid) {
    delete(g.start); delete(g.items); delete(g.cell_of)
    g^ = {}
}

// Build over pts with square cells of `cell` metres; the grid covers the
// points' bounding box (cells are widened when the box would need more than
// SPATIAL_GRID_MAX_CELLS).
spatial_grid_build :: proc(g: ^Spatial_Grid, pts: [][2]f32, cell: f32) {
    mn, mx := [2]f32{0, 0}, [2]f32{0, 0}
    if len(pts) > 0 {
        mn, mx = pts[0], pts[0]
        for p in pts { mn = {min(mn.x, p.x), min(mn.y, p.y)}; mx = {max(mx.x, p.x), max(mx.y, p.y)} }
    }
    spatial_grid_build_bounds(g, pts, cell, mn, mx)
}

// Same over a fixed box (points outside it go to the border cells).
spatial_grid_build_bounds :: proc(g: ^Spatial_Grid, pts: [][2]f32, cell: f32, mn, mx: [2]f32) {
    c := max(cell, 1e-3)
    for {
        w := int((mx.x - mn.x) / c) + 1
        h := int((mx.y - mn.y) / c) + 1
        // Check the dimensions before multiplying: a huge world can overflow
        // the product even when each dimension still fits in an int.
        if w > 0 && h > 0 && w <= SPATIAL_GRID_MAX_CELLS && h <= SPATIAL_GRID_MAX_CELLS / w { g.w, g.h = w, h; break }
        c *= 2
    }
    g.cell, g.inv, g.origin = c, 1 / c, mn
    g.checks = 0
    cells := g.w * g.h
    resize(&g.start, cells + 1)
    slice.zero(g.start[:])
    resize(&g.cell_of, len(pts))
    for p, i in pts {
        ci := spatial_grid_cell(g, p)
        g.cell_of[i] = i32(ci)
        g.start[ci + 1] += 1
    }
    for k in 0 ..< cells { g.start[k + 1] += g.start[k] }
    resize(&g.items, len(pts))
    fill := make([]i32, cells, context.temp_allocator)
    for i in 0 ..< len(pts) {
        ci := g.cell_of[i]
        g.items[g.start[ci] + fill[ci]] = i32(i)
        fill[ci] += 1
    }
}

// The cell of a point (clamped into the grid).
spatial_grid_cell :: #force_inline proc "contextless" (g: ^Spatial_Grid, p: [2]f32) -> int {
    x := min(max(int((p.x - g.origin.x) * g.inv), 0), g.w - 1)
    y := min(max(int((p.y - g.origin.y) * g.inv), 0), g.h - 1)
    return y * g.w + x
}

// The points of one cell (indices, ascending).
spatial_grid_cell_items :: #force_inline proc "contextless" (g: ^Spatial_Grid, ci: int) -> []i32 {
    return g.items[g.start[ci]:g.start[ci + 1]]
}

// Cell rectangle covering a circle (inclusive).
spatial_grid_span :: proc "contextless" (g: ^Spatial_Grid, p: [2]f32, r: f32) -> (x0, y0, x1, y1: int) {
    x0 = min(max(int(math.floor((p.x - r - g.origin.x) * g.inv)), 0), g.w - 1)
    y0 = min(max(int(math.floor((p.y - r - g.origin.y) * g.inv)), 0), g.h - 1)
    x1 = min(max(int(math.floor((p.x + r - g.origin.x) * g.inv)), 0), g.w - 1)
    y1 = min(max(int(math.floor((p.y + r - g.origin.y) * g.inv)), 0), g.h - 1)
    return
}

// Every point within r of p (distance <= r), ascending index order, into out
// (cleared first). skip >= 0 leaves that index out. sorted = false skips the
// sort: cell by cell, ascending inside a cell (still deterministic), for
// callers that only count or visit the points (many hits per query).
spatial_grid_query :: proc(g: ^Spatial_Grid, pts: [][2]f32, p: [2]f32, r: f32, out: ^[dynamic]i32, skip := -1, sorted := true) {
    clear(out)
    if g.w == 0 { return }
    r2 := r * r
    x0, y0, x1, y1 := spatial_grid_span(g, p, r)
    for y in y0 ..= y1 {
        for x in x0 ..= x1 {
            for i in spatial_grid_cell_items(g, y * g.w + x) {
                if int(i) == skip { continue }
                d := pts[i] - p
                g.checks += 1
                if d.x * d.x + d.y * d.y <= r2 { append(out, i) }
            }
        }
    }
    if sorted { slice.sort(out[:]) }
}

// Brute-force reference of spatial_grid_query (tests, benches).
spatial_query_brute :: proc(pts: [][2]f32, p: [2]f32, r: f32, out: ^[dynamic]i32, skip := -1) {
    clear(out)
    r2 := r * r
    for q, i in pts {
        if i == skip { continue }
        d := q - p
        if d.x * d.x + d.y * d.y <= r2 { append(out, i32(i)) }
    }
}

// The nearest point to p within r (ties: lower index); -1 when none.
spatial_grid_nearest :: proc(g: ^Spatial_Grid, pts: [][2]f32, p: [2]f32, r: f32, skip := -1) -> int {
    if g.w == 0 { return -1 }
    best, best_d := -1, r * r
    x0, y0, x1, y1 := spatial_grid_span(g, p, r)
    for y in y0 ..= y1 {
        for x in x0 ..= x1 {
            for i in spatial_grid_cell_items(g, y * g.w + x) {
                if int(i) == skip { continue }
                d := pts[i] - p
                d2 := d.x * d.x + d.y * d.y
                if d2 < best_d || (d2 == best_d && (best < 0 || int(i) < best)) { best, best_d = int(i), d2 }
            }
        }
    }
    return best
}
