package voidengine

import "core:math"

// ============================================================================
// grid_hex — hexagonal grids (genre Phase 5, docs/HEX-ISO.md). Coordinates
// are axial (q, r); cube (q, r, s = -q - r) for rounding and distance.
// Storage is the game's: a w x h array in offset coordinates (col, row), with
// pointy-top hexes in shoved rows or flat-top hexes in shoved columns, odd or
// even. Everything here is integer and deterministic except the pixel layer.
//
//   h := hex_from_offset({col, row}, HEX_POINTY_ODD)
//   n := hex_neighbor(h, 2); d := hex_distance(a, b)
//   line := hex_line(a, b); ring := hex_ring(c, 3); area := hex_range(c, 2)
//   layout := Hex_Layout{grid = HEX_POINTY_ODD, size = {20, 20}, origin = {40, 40}}
//   p := hex_to_pixel(layout, h); h2 := hex_from_pixel(layout, mouse)
//   path, cost, ok := hex_path(&g, start, goal)      // A* on a Hex_Grid of move costs
//   hex_fov(&g, center, radius, visible)             // line-of-sight field of view
//
// Square grids keep their own code (pathfind.odin, grid_fov.odin);
// grid_tactics.odin takes either shape through Tactics_Map.shape.
// ============================================================================

Hex :: [2]int // axial (q, r)

Hex_Orientation :: enum u8 { Pointy, Flat }
Hex_Parity :: enum u8 { Odd, Even } // which rows (pointy) or columns (flat) are shoved by half a hex

Hex_Grid_Kind :: struct {
    orientation: Hex_Orientation,
    parity:      Hex_Parity,
}

HEX_POINTY_ODD :: Hex_Grid_Kind{.Pointy, .Odd}
HEX_POINTY_EVEN :: Hex_Grid_Kind{.Pointy, .Even}
HEX_FLAT_ODD :: Hex_Grid_Kind{.Flat, .Odd}
HEX_FLAT_EVEN :: Hex_Grid_Kind{.Flat, .Even}

// The six neighbours in axial coordinates, counter-clockwise from +q.
HEX_DIRS := [6]Hex{{1, 0}, {1, -1}, {0, -1}, {-1, 0}, {-1, 1}, {0, 1}}

hex_neighbor :: proc "contextless" (h: Hex, dir: int) -> Hex { return h + HEX_DIRS[((dir % 6) + 6) % 6] }

hex_s :: proc "contextless" (h: Hex) -> int { return -h.x - h.y }

hex_distance :: proc "contextless" (a, b: Hex) -> int {
    d := a - b
    return (abs(d.x) + abs(d.y) + abs(d.x + d.y)) / 2
}

hex_length :: proc "contextless" (h: Hex) -> int { return hex_distance(h, {}) }

// Rotate 60 degrees about the origin (counter-clockwise for +1 steps).
hex_rotate :: proc "contextless" (h: Hex, steps: int) -> Hex {
    q, r, s := h.x, h.y, hex_s(h)
    n := ((steps % 6) + 6) % 6
    for _ in 0 ..< n { q, r, s = -r, -s, -q }
    return {q, r}
}

// Nearest hex to fractional axial coordinates (cube rounding).
hex_round :: proc "contextless" (fq, fr: f64) -> Hex {
    fs := -fq - fr
    q, r, s := math.round(fq), math.round(fr), math.round(fs)
    dq, dr, ds := abs(q - fq), abs(r - fr), abs(s - fs)
    if dq > dr && dq > ds { q = -r - s } else if dr > ds { r = -q - s }
    return {int(q), int(r)}
}

// Hexes on the straight line from a to b, both included (distance + 1 of
// them). The end points are nudged by a tiny epsilon so lines along hex
// edges pick one side consistently.
hex_line :: proc(a, b: Hex, allocator := context.allocator) -> [dynamic]Hex {
    out := make([dynamic]Hex, allocator)
    n := hex_distance(a, b)
    EPS :: 1e-6
    aq, ar := f64(a.x) + EPS, f64(a.y) + EPS
    bq, br := f64(b.x) + EPS, f64(b.y) + EPS
    for i in 0 ..= n {
        t := n == 0 ? 0 : f64(i) / f64(n)
        append(&out, hex_round(aq + (bq - aq) * t, ar + (br - ar) * t))
    }
    return out
}

// The hexes exactly `radius` steps from center (6 * radius of them; the
// center alone for radius 0), walking counter-clockwise from the +r-ish corner.
hex_ring :: proc(center: Hex, radius: int, allocator := context.allocator) -> [dynamic]Hex {
    out := make([dynamic]Hex, allocator)
    if radius <= 0 { append(&out, center); return out }
    h := center + HEX_DIRS[4] * radius
    for side in 0 ..< 6 {
        for _ in 0 ..< radius {
            append(&out, h)
            h = hex_neighbor(h, side)
        }
    }
    return out
}

// Every hex within `radius` steps (1 + 3 r (r + 1) of them).
hex_range :: proc(center: Hex, radius: int, allocator := context.allocator) -> [dynamic]Hex {
    out := make([dynamic]Hex, allocator)
    for q in -radius ..= radius {
        for r in max(-radius, -q - radius) ..= min(radius, -q + radius) { append(&out, center + Hex{q, r}) }
    }
    return out
}

// ---------------------------------------------------------------- offset coordinates

hex_to_offset :: proc "contextless" (h: Hex, k: Hex_Grid_Kind) -> [2]int {
    if k.orientation == .Pointy {
        return {h.x + (h.y - (h.y & 1)) / 2 + (k.parity == .Even ? (h.y & 1) : 0), h.y}
    }
    return {h.x, h.y + (h.x - (h.x & 1)) / 2 + (k.parity == .Even ? (h.x & 1) : 0)}
}

hex_from_offset :: proc "contextless" (c: [2]int, k: Hex_Grid_Kind) -> Hex {
    if k.orientation == .Pointy {
        q := c.x - (c.y - (c.y & 1)) / 2 - (k.parity == .Even ? (c.y & 1) : 0)
        return {q, c.y}
    }
    r := c.y - (c.x - (c.x & 1)) / 2 - (k.parity == .Even ? (c.x & 1) : 0)
    return {c.x, r}
}

// ---------------------------------------------------------------- pixels

Hex_Layout :: struct {
    grid:   Hex_Grid_Kind,
    size:   [2]f32, // centre to corner, x and y (equal for regular hexes; unequal squashes them)
    origin: [2]f32, // pixel position of hex (0, 0)
}

hex_to_pixel :: proc "contextless" (l: Hex_Layout, h: Hex) -> [2]f32 {
    q, r := f32(h.x), f32(h.y)
    if l.grid.orientation == .Pointy {
        return l.origin + {l.size.x * (math.SQRT_THREE * q + math.SQRT_THREE / 2 * r), l.size.y * (1.5 * r)}
    }
    return l.origin + {l.size.x * (1.5 * q), l.size.y * (math.SQRT_THREE / 2 * q + math.SQRT_THREE * r)}
}

// The hex under a pixel (exact: the inverse of hex_to_pixel, then cube rounding).
hex_from_pixel :: proc "contextless" (l: Hex_Layout, p: [2]f32) -> Hex {
    x := f64((p.x - l.origin.x) / l.size.x)
    y := f64((p.y - l.origin.y) / l.size.y)
    S3 :: 1.7320508075688772
    if l.grid.orientation == .Pointy {
        return hex_round(S3 / 3 * x - 1.0 / 3 * y, 2.0 / 3 * y)
    }
    return hex_round(2.0 / 3 * x, -1.0 / 3 * x + S3 / 3 * y)
}

// The six corners of a hex in pixels (clockwise on screen, starting right / upper right).
hex_corners :: proc "contextless" (l: Hex_Layout, h: Hex) -> (c: [6][2]f32) {
    ctr := hex_to_pixel(l, h)
    start: f32 = l.grid.orientation == .Pointy ? 30 : 0
    for i in 0 ..< 6 {
        a := math.to_radians(start + 60 * f32(i))
        c[i] = ctr + {l.size.x * math.cos(a), l.size.y * math.sin(a)}
    }
    return
}

// ---------------------------------------------------------------- grids: A* and FOV

HEX_BLOCKED :: u8(0)

// A w x h hex map in offset coordinates: move cost per hex (0 = impassable)
// and what blocks sight. The game owns the slices.
Hex_Grid :: struct {
    w, h:   int,
    kind:   Hex_Grid_Kind,
    cost:   []u8,   // 0 = blocked, 1..255 = cost to enter
    opaque: []bool, // nil = nothing blocks sight
}

hex_grid_in :: proc "contextless" (g: ^Hex_Grid, h: Hex) -> bool {
    c := hex_to_offset(h, g.kind)
    return c.x >= 0 && c.y >= 0 && c.x < g.w && c.y < g.h
}

hex_grid_index :: proc "contextless" (g: ^Hex_Grid, h: Hex) -> int {
    c := hex_to_offset(h, g.kind)
    return c.y * g.w + c.x
}

hex_grid_hex :: proc "contextless" (g: ^Hex_Grid, i: int) -> Hex { return hex_from_offset({i % g.w, i / g.w}, g.kind) }

// Cheapest path by A* (costs of the hexes entered; the heuristic is the hex
// distance times the cheapest cost, so the path is optimal). Ties break on
// index order: deterministic. max_expand 0 = no limit.
hex_path :: proc(g: ^Hex_Grid, start, goal: Hex, max_expand := 0, allocator := context.allocator) -> (path: [dynamic]Hex, total: int, ok: bool) {
    path = make([dynamic]Hex, allocator)
    if !hex_grid_in(g, start) || !hex_grid_in(g, goal) { return }
    gi := hex_grid_index(g, goal)
    if g.cost[gi] == HEX_BLOCKED || g.cost[hex_grid_index(g, start)] == HEX_BLOCKED { return }
    min_cost := 255
    for c in g.cost { if c != HEX_BLOCKED && int(c) < min_cost { min_cost = int(c) } }
    n := g.w * g.h
    best := make([]i32, n, context.temp_allocator)
    prev := make([]i32, n, context.temp_allocator)
    closed := make([]bool, n, context.temp_allocator)
    for i in 0 ..< n { best[i], prev[i] = -1, -1 }
    Node :: struct { f: i32, g: i32, i: i32 }
    heap := make([dynamic]Node, 0, 256, context.temp_allocator)
    less :: proc "contextless" (a, b: Node) -> bool { return a.f < b.f || (a.f == b.f && (a.g > b.g || (a.g == b.g && a.i < b.i))) }
    push :: proc(h: ^[dynamic]Node, v: Node) {
        append(h, v)
        i := len(h) - 1
        for i > 0 {
            p := (i - 1) / 2
            if !less(h[i], h[p]) { break }
            h[i], h[p] = h[p], h[i]
            i = p
        }
    }
    hpop :: proc(h: ^[dynamic]Node) -> Node {
        top := h[0]
        last := pop(h)
        if len(h) > 0 {
            h[0] = last
            i := 0
            for {
                l, r := 2 * i + 1, 2 * i + 2
                s := i
                if l < len(h) && less(h[l], h[s]) { s = l }
                if r < len(h) && less(h[r], h[s]) { s = r }
                if s == i { break }
                h[i], h[s] = h[s], h[i]
                i = s
            }
        }
        return top
    }
    si := hex_grid_index(g, start)
    best[si] = 0
    push(&heap, {i32(hex_distance(start, goal) * min_cost), 0, i32(si)})
    expanded := 0
    for len(heap) > 0 {
        cur := hpop(&heap)
        if closed[cur.i] { continue }
        closed[cur.i] = true
        if int(cur.i) == gi { break }
        expanded += 1
        if max_expand > 0 && expanded > max_expand { return }
        h := hex_grid_hex(g, int(cur.i))
        for d in 0 ..< 6 {
            nb := h + HEX_DIRS[d]
            if !hex_grid_in(g, nb) { continue }
            ni := hex_grid_index(g, nb)
            c := g.cost[ni]
            if c == HEX_BLOCKED || closed[ni] { continue }
            ng := cur.g + i32(c)
            if best[ni] >= 0 && best[ni] <= ng { continue }
            best[ni] = ng
            prev[ni] = cur.i
            push(&heap, {ng + i32(hex_distance(nb, goal) * min_cost), ng, i32(ni)})
        }
    }
    if best[gi] < 0 { return }
    for i := i32(gi); i >= 0; i = prev[i] { append(&path, hex_grid_hex(g, int(i))) }
    for a, b := 0, len(path) - 1; a < b; a, b = a + 1, b - 1 { path[a], path[b] = path[b], path[a] }
    return path, int(best[gi]), true
}

// Move costs from start to every hex (Dijkstra; -1 = unreachable); hexes
// whose cost to reach is over max_cost are left out (max_cost < 0 = no limit):
// a unit's movement range.
hex_reach :: proc(g: ^Hex_Grid, start: Hex, max_cost := -1, allocator := context.allocator) -> []i32 {
    n := g.w * g.h
    dist := make([]i32, n, allocator)
    for &d in dist { d = -1 }
    if !hex_grid_in(g, start) || g.cost[hex_grid_index(g, start)] == HEX_BLOCKED { return dist }
    Node :: struct { c: i32, i: i32 }
    q := make([dynamic]Node, 0, 128, context.temp_allocator)
    si := hex_grid_index(g, start)
    dist[si] = 0
    append(&q, Node{0, i32(si)})
    // small n: a sorted insert queue is plenty and stays deterministic
    for len(q) > 0 {
        k := 0
        for e, j in q { if e.c < q[k].c || (e.c == q[k].c && e.i < q[k].i) { k = j } }
        cur := q[k]
        unordered_remove(&q, k)
        if cur.c != dist[cur.i] { continue }
        h := hex_grid_hex(g, int(cur.i))
        for d in 0 ..< 6 {
            nb := h + HEX_DIRS[d]
            if !hex_grid_in(g, nb) { continue }
            ni := hex_grid_index(g, nb)
            c := g.cost[ni]
            if c == HEX_BLOCKED { continue }
            nc := cur.c + i32(c)
            if max_cost >= 0 && nc > i32(max_cost) { continue }
            if dist[ni] >= 0 && dist[ni] <= nc { continue }
            dist[ni] = nc
            append(&q, Node{nc, i32(ni)})
        }
    }
    return dist
}

// Is the line from a to b clear of opaque hexes (the end points excluded)?
// Symmetric: both edge-nudged lines are tried, and the sight is clear when
// either is, so a sees b exactly when b sees a.
hex_line_clear :: proc "contextless" (g: ^Hex_Grid, a, b: Hex) -> bool {
    if g.opaque == nil { return true }
    n := hex_distance(a, b)
    if n <= 1 { return true }
    clear_with :: proc "contextless" (g: ^Hex_Grid, a, b: Hex, n: int, eps: f64) -> bool {
        for i in 1 ..< n {
            t := f64(i) / f64(n)
            h := hex_round(f64(a.x) + eps + f64(b.x - a.x) * t, f64(a.y) + eps + f64(b.y - a.y) * t)
            if !hex_grid_in(g, h) || g.opaque[hex_grid_index(g, h)] { return false }
        }
        return true
    }
    return clear_with(g, a, b, n, 1e-6) || clear_with(g, a, b, n, -1e-6)
}

// Field of view: every hex within radius whose line from center is clear
// (opaque hexes themselves are seen, like walls). visible is w * h; returns
// the count.
hex_fov :: proc(g: ^Hex_Grid, center: Hex, radius: int, visible: []bool) -> int {
    for &v in visible { v = false }
    n := 0
    for q in -radius ..= radius {
        for r in max(-radius, -q - radius) ..= min(radius, -q + radius) {
            h := center + Hex{q, r}
            if !hex_grid_in(g, h) { continue }
            if hex_line_clear(g, center, h) {
                visible[hex_grid_index(g, h)] = true
                n += 1
            }
        }
    }
    return n
}
