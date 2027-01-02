package voidengine

import "core:math"
import "core:slice"

// ============================================================================
// Grid navigation (2D tiles or the XZ plane of a 3D world): weighted cost
// grid, A* with an octile heuristic and no corner cutting, line-of-sight path
// smoothing, and a flow field (one Dijkstra from the goal, then every cell
// points downhill) for crowds that share a destination (RTS moves, MOBA
// lanes, horde AI). Deterministic: ties break on cell index.
//
// A 3D world can bake its grid from the collision world (nav_grid_bake): each
// cell samples the ground under its centre, steep or headroom-blocked cells
// are closed. For levels with floors over floors, steps and slopes, the
// polygon navmesh (navmesh.odin) bakes from the geometry instead;
// nav_mesh_from_grid turns a grid into the same polygon queries.
// ============================================================================

NAV_BLOCKED :: u8(0) // cost 0 = wall; 1..255 = traversal weight (1 = road, higher = mud, shallows)

Nav_Grid :: struct {
    w, h:   int,
    cell:   f32,     // world units per cell
    origin: [2]f32,  // world position of cell (0, 0)'s corner (x, z on the XZ plane)
    cost:   []u8,
    height: []f32,   // baked ground height per cell (nav_grid_bake), else empty
}

nav_grid_make :: proc(w, h: int, cell: f32 = 1, origin: [2]f32 = {}, allocator := context.allocator) -> Nav_Grid {
    g := Nav_Grid{w = w, h = h, cell = cell, origin = origin, cost = make([]u8, w * h, allocator)}
    slice.fill(g.cost, 1)
    return g
}

nav_grid_destroy :: proc(g: ^Nav_Grid) {
    delete(g.cost)
    delete(g.height)
    g^ = {}
}

nav_in :: proc "contextless" (g: ^Nav_Grid, c: [2]int) -> bool { return c.x >= 0 && c.y >= 0 && c.x < g.w && c.y < g.h }
nav_cost :: proc "contextless" (g: ^Nav_Grid, c: [2]int) -> u8 { return nav_in(g, c) ? g.cost[c.y * g.w + c.x] : NAV_BLOCKED }
nav_set :: proc "contextless" (g: ^Nav_Grid, c: [2]int, cost: u8) { if nav_in(g, c) { g.cost[c.y * g.w + c.x] = cost } }

nav_cell_of :: proc "contextless" (g: ^Nav_Grid, p: [2]f32) -> [2]int {
    return {int(math.floor((p.x - g.origin.x) / g.cell)), int(math.floor((p.y - g.origin.y) / g.cell))}
}

nav_cell_center :: proc "contextless" (g: ^Nav_Grid, c: [2]int) -> [2]f32 {
    return {g.origin.x + (f32(c.x) + 0.5) * g.cell, g.origin.y + (f32(c.y) + 0.5) * g.cell}
}

// Bakes walkability from a 3D collision world over the grid's XZ footprint:
// ground under each cell centre (ray from `top` down), slope from the
// neighbouring heights, and a clearance sphere of `radius` at standing height.
nav_grid_bake :: proc(g: ^Nav_Grid, w: ^R3D_Collision_World, mask: u32, top: f32 = 500, max_slope_deg: f32 = 40, radius: f32 = 0.4, standing: f32 = 1.0) {
    delete(g.height)
    g.height = make([]f32, g.w * g.h)
    for y in 0 ..< g.h {
        for x in 0 ..< g.w {
            p := nav_cell_center(g, {x, y})
            g.height[y * g.w + x] = r3d_ground_below(w, {p.x, top, p.y}, mask, top + 1000)
        }
    }
    max_rise := math.tan(math.to_radians(max_slope_deg)) * g.cell
    for y in 0 ..< g.h {
        for x in 0 ..< g.w {
            i := y * g.w + x
            hy := g.height[i]
            ok := !math.is_inf(hy)
            for d in ([4][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) {
                if !ok { break }
                n := [2]int{x, y} + d
                if !nav_in(g, n) { continue }
                hn := g.height[n.y * g.w + n.x]
                if math.is_inf(hn) || abs(hn - hy) > max_rise { ok = false }
            }
            if ok {
                p := nav_cell_center(g, {x, y})
                if r3d_sphere_overlaps(w, {p.x, hy + standing, p.y}, radius, mask) { ok = false }
            }
            g.cost[i] = ok ? max(g.cost[i], 1) : NAV_BLOCKED
        }
    }
}

@(private="file")
NAV_DIRS := [8][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {-1, 1}, {1, -1}, {-1, -1}}

// Diagonal step allowed only if both orthogonal neighbours are open (no
// squeezing through wall corners).
@(private="file")
nav_step_ok :: proc "contextless" (g: ^Nav_Grid, c: [2]int, d: [2]int) -> bool {
    n := c + d
    if nav_cost(g, n) == NAV_BLOCKED { return false }
    if d.x != 0 && d.y != 0 {
        if nav_cost(g, {c.x + d.x, c.y}) == NAV_BLOCKED || nav_cost(g, {c.x, c.y + d.y}) == NAV_BLOCKED { return false }
    }
    return true
}

@(private="file")
nav_step_cost :: proc "contextless" (g: ^Nav_Grid, n: [2]int, d: [2]int) -> f32 {
    base: f32 = (d.x != 0 && d.y != 0) ? math.SQRT_TWO : 1
    return base * f32(nav_cost(g, n))
}

@(private="file")
Nav_Open :: struct { f: f32, idx: int }

@(private="file")
nav_heap_push :: proc(h: ^[dynamic]Nav_Open, v: Nav_Open) {
    append(h, v)
    i := len(h) - 1
    for i > 0 {
        p := (i - 1) / 2
        if !nav_less(h[i], h[p]) { break }
        h[i], h[p] = h[p], h[i]
        i = p
    }
}

@(private="file")
nav_less :: proc "contextless" (a, b: Nav_Open) -> bool { return a.f < b.f || (a.f == b.f && a.idx < b.idx) }

@(private="file")
nav_heap_pop :: proc(h: ^[dynamic]Nav_Open) -> Nav_Open {
    top := h[0]
    last := pop(h)
    if len(h) == 0 { return top }
    h[0] = last
    i := 0
    for {
        l, r := 2 * i + 1, 2 * i + 2
        m := i
        if l < len(h) && nav_less(h[l], h[m]) { m = l }
        if r < len(h) && nav_less(h[r], h[m]) { m = r }
        if m == i { break }
        h[i], h[m] = h[m], h[i]
        i = m
    }
    return top
}

// A* from cell `start` to `goal`. Returns the cell path (start .. goal) or
// ok = false if the goal is unreachable or blocked. `max_expand` bounds the
// work per query (0 = whole grid).
nav_find_path :: proc(g: ^Nav_Grid, start, goal: [2]int, max_expand := 0, allocator := context.allocator) -> (path: [dynamic][2]int, ok: bool) {
    path = make([dynamic][2]int, allocator)
    if nav_cost(g, start) == NAV_BLOCKED || nav_cost(g, goal) == NAV_BLOCKED { return }
    n := g.w * g.h
    gs := make([]f32, n, context.temp_allocator)
    from := make([]i32, n, context.temp_allocator)
    closed := make([]bool, n, context.temp_allocator)
    slice.fill(gs, math.F32_MAX)
    slice.fill(from, -1)
    open := make([dynamic]Nav_Open, 0, 256, context.temp_allocator)
    h :: proc "contextless" (a, b: [2]int) -> f32 {
        dx, dy := f32(abs(a.x - b.x)), f32(abs(a.y - b.y))
        return max(dx, dy) + (math.SQRT_TWO - 1) * min(dx, dy) // octile, admissible for cost >= 1
    }
    si := start.y * g.w + start.x
    gi := goal.y * g.w + goal.x
    gs[si] = 0
    nav_heap_push(&open, {h(start, goal), si})
    expanded := 0
    for len(open) > 0 {
        cur := nav_heap_pop(&open)
        if closed[cur.idx] { continue }
        closed[cur.idx] = true
        if cur.idx == gi { break }
        expanded += 1
        if max_expand > 0 && expanded > max_expand { return }
        c := [2]int{cur.idx % g.w, cur.idx / g.w}
        for d in NAV_DIRS {
            if !nav_step_ok(g, c, d) { continue }
            nb := c + d
            ni := nb.y * g.w + nb.x
            if closed[ni] { continue }
            ng := gs[cur.idx] + nav_step_cost(g, nb, d)
            if ng < gs[ni] {
                gs[ni] = ng
                from[ni] = i32(cur.idx)
                nav_heap_push(&open, {ng + h(nb, goal), ni})
            }
        }
    }
    if !closed[gi] { return }
    for i := gi; i >= 0; i = int(from[i]) { append(&path, [2]int{i % g.w, i / g.w}) }
    slice.reverse(path[:])
    return path, true
}

// Grid line of sight: every cell the segment between the two cell centres
// touches is open, and its cost is no worse than `max_cost` (so smoothing
// does not cut across mud the path went around).
nav_line_clear :: proc "contextless" (g: ^Nav_Grid, a, b: [2]int, max_cost: u8 = 255) -> bool {
    // supercover DDA over cell centres
    x0, y0 := f32(a.x) + 0.5, f32(a.y) + 0.5
    dx, dy := f32(b.x - a.x), f32(b.y - a.y)
    steps := int(max(abs(dx), abs(dy)) * 4) + 1
    for s in 0 ..= steps {
        t := f32(s) / f32(steps)
        px, py := x0 + dx * t, y0 + dy * t
        // the segment's footprint: also test the cells a corner-grazing line touches
        for o in ([4][2]f32{{-0.05, -0.05}, {0.05, -0.05}, {-0.05, 0.05}, {0.05, 0.05}}) {
            c := [2]int{int(math.floor(px + o.x)), int(math.floor(py + o.y))}
            k := nav_cost(g, c)
            if k == NAV_BLOCKED || k > max_cost { return false }
        }
    }
    return true
}

// String pulling: keeps a waypoint only where line of sight to the next
// kept one breaks. Returns world-space points (cell centres), start .. goal.
nav_smooth_path :: proc(g: ^Nav_Grid, cells: [][2]int, allocator := context.allocator) -> [dynamic][2]f32 {
    out := make([dynamic][2]f32, allocator)
    if len(cells) == 0 { return out }
    max_cost: u8 = 1
    for c in cells { max_cost = max(max_cost, nav_cost(g, c)) }
    append(&out, nav_cell_center(g, cells[0]))
    anchor := 0
    for i := 2; i < len(cells); i += 1 {
        if !nav_line_clear(g, cells[anchor], cells[i], max_cost) {
            anchor = i - 1
            append(&out, nav_cell_center(g, cells[anchor]))
        }
    }
    if len(cells) > 1 { append(&out, nav_cell_center(g, cells[len(cells) - 1])) }
    return out
}

// Flow field toward one goal: `dist` = path cost to the goal (F32_MAX when
// unreachable), `dir` = the neighbour step (dx, dy) to take, {0, 0} at the
// goal or when stuck. One field serves any number of agents.
Nav_Flow :: struct {
    w, h: int,
    goal: [2]int,
    dist: []f32,
    dir:  [][2]i8,
}

nav_flow_destroy :: proc(f: ^Nav_Flow) {
    delete(f.dist)
    delete(f.dir)
    f^ = {}
}

nav_flow_build :: proc(g: ^Nav_Grid, goal: [2]int, allocator := context.allocator) -> (f: Nav_Flow) {
    n := g.w * g.h
    f = {w = g.w, h = g.h, goal = goal, dist = make([]f32, n, allocator), dir = make([][2]i8, n, allocator)}
    slice.fill(f.dist, math.F32_MAX)
    if nav_cost(g, goal) == NAV_BLOCKED { return }
    open := make([dynamic]Nav_Open, 0, 256, context.temp_allocator)
    gi := goal.y * g.w + goal.x
    f.dist[gi] = 0
    nav_heap_push(&open, {0, gi})
    for len(open) > 0 {
        cur := nav_heap_pop(&open)
        if cur.f > f.dist[cur.idx] { continue }
        c := [2]int{cur.idx % g.w, cur.idx / g.w}
        for d in NAV_DIRS {
            // reverse search: the step from nb to c must be legal
            nb := c + d
            if !nav_in(g, nb) || nav_cost(g, nb) == NAV_BLOCKED || !nav_step_ok(g, nb, -d) { continue }
            ni := nb.y * g.w + nb.x
            nd := cur.f + nav_step_cost(g, c, -d)
            if nd < f.dist[ni] {
                f.dist[ni] = nd
                nav_heap_push(&open, {nd, ni})
            }
        }
    }
    for y in 0 ..< g.h {
        for x in 0 ..< g.w {
            i := y * g.w + x
            if f.dist[i] == math.F32_MAX || i == gi { continue }
            best := f.dist[i]
            bd := [2]i8{}
            for d in NAV_DIRS {
                nb := [2]int{x, y} + d
                if !nav_in(g, nb) || !nav_step_ok(g, {x, y}, d) { continue }
                nd := f.dist[nb.y * g.w + nb.x]
                if nd < best { best = nd; bd = {i8(d.x), i8(d.y)} }
            }
            f.dir[i] = bd
        }
    }
    return
}

// World-space unit direction for an agent at `p` (zero at the goal or off the field).
nav_flow_sample :: proc "contextless" (g: ^Nav_Grid, f: ^Nav_Flow, p: [2]f32) -> [2]f32 {
    c := nav_cell_of(g, p)
    if !nav_in(g, c) { return {} }
    d := f.dir[c.y * f.w + c.x]
    v := [2]f32{f32(d.x), f32(d.y)}
    l := math.sqrt(v.x * v.x + v.y * v.y)
    return l > 0 ? v / l : {}
}
