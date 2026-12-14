package voidengine

// ============================================================================
// formation — unit formations on the ground plane (genre Phase 6,
// docs/SCALE.md): line, column, wedge, box and blob slot layouts, placed at
// a centre with a facing, and a slot assignment that keeps paths from
// crossing. The slots are crowd goals (crowd.odin): the crowd steers each unit
// to its slot around the others, so a formation keeps its shape through a
// crowd and reforms after an obstacle on its own.
//
//   f: Formation
//   formation_make(&f, .Wedge, n, spacing = 1.2)
//   formation_place(&f, centre, facing)            // world slots
//   formation_assign(&f, unit_positions, &assign)  // unit i -> slot assign[i]
//
// Local frame: +y is forward (the facing), +x is right. Facing is an angle in
// radians from +y toward +x on the plane (world x / z as [2]f32).
//
// Assignment (formation_assign): units and slots are both put in rank-and-
// file order in the frame of the move (rank by depth along the facing, file
// by the right axis), matched in that order, then improved by pairwise swaps
// while a swap shortens the summed path (2-opt on total distance; a minimal-
// total assignment of straight paths has no crossing pair; above 2048 units
// only pairs near in that order are tried, about two ranks apart, so far
// crossings can stay). Deterministic: a
// fixed sweep order, ties by index. Stable: units already standing in their
// slots keep them, and moving the formation without turning keeps every unit
// on its slot.
// ============================================================================

import "core:math"
import "core:slice"

Formation_Shape :: enum u8 { Line, Column, Wedge, Box, Blob }

Formation :: struct {
    shape:   Formation_Shape,
    spacing: f32,
    files:   int, // slots per rank (line, box); 0 = automatic
    local:   [dynamic][2]f32, // slot offsets, local frame
    world:   [dynamic][2]f32, // slot positions after formation_place
    centre:  [2]f32,
    facing:  f32,
    swaps:   int, // improving swaps in the last assignment (stats)
}

formation_destroy :: proc(f: ^Formation) {
    delete(f.local); delete(f.world)
    f^ = {}
}

// Slot layout for n units. Line: up to `files` wide (default: a wide line of
// ranks of ~2.5x their depth); column: two files deep; wedge: a V with the
// point forward; box: a hollow-free square block; blob: hex-packed disc.
formation_make :: proc(f: ^Formation, shape: Formation_Shape, n: int, spacing: f32 = 1.2, files := 0) {
    f.shape, f.spacing, f.files = shape, spacing, files
    clear(&f.local)
    if n <= 0 { return }
    s := spacing
    switch shape {
    case .Line, .Box, .Column:
        cols := files
        if cols <= 0 {
            switch shape {
            case .Line:   cols = max(int(math.ceil(math.sqrt(f32(n) * 2.5))), 1)
            case .Box:    cols = max(int(math.ceil(math.sqrt(f32(n)))), 1)
            case .Column: cols = min(n, 2)
            case .Wedge, .Blob:
            }
        }
        cols = min(cols, n)
        ranks := (n + cols - 1) / cols
        for i in 0 ..< n {
            r, c := i / cols, i % cols
            in_rank := r == ranks - 1 ? n - r * cols : cols // the last rank is centred
            x := (f32(c) - f32(in_rank - 1) * 0.5) * s
            y := (f32(ranks - 1) * 0.5 - f32(r)) * s // rank 0 at the front
            append(&f.local, [2]f32{x, y})
        }
    case .Wedge:
        // the point at the front, then rows widening by two
        append(&f.local, [2]f32{0, 0})
        row := 1
        for len(f.local) < n {
            for k in 0 ..< 2 * row + 1 {
                if len(f.local) >= n { break }
                // fill from the middle out so a short last row stays centred
                off := (k + 1) / 2 * (k % 2 == 1 ? 1 : -1)
                append(&f.local, [2]f32{f32(off) * s, -f32(row) * s * 0.9})
            }
            row += 1
        }
        // centre the wedge on its slots' mean depth
        cy: f32
        for p in f.local { cy += p.y }
        cy /= f32(len(f.local))
        for &p in f.local { p.y -= cy }
    case .Blob:
        // hex rings around the centre
        append(&f.local, [2]f32{0, 0})
        ring := 1
        for len(f.local) < n {
            for side in 0 ..< 6 {
                a0 := f32(side) * math.PI / 3
                a1 := f32(side + 1) * math.PI / 3
                c0 := [2]f32{math.sin(a0), math.cos(a0)} * f32(ring) * s
                c1 := [2]f32{math.sin(a1), math.cos(a1)} * f32(ring) * s
                for k in 0 ..< ring {
                    if len(f.local) >= n { break }
                    t := f32(k) / f32(ring)
                    append(&f.local, c0 + (c1 - c0) * t)
                }
            }
            ring += 1
        }
    }
}

// Local -> world for a centre and facing.
formation_to_world :: proc "contextless" (local, centre: [2]f32, facing: f32) -> [2]f32 {
    fw := [2]f32{math.sin(facing), math.cos(facing)}
    rt := [2]f32{fw.y, -fw.x}
    return centre + rt * local.x + fw * local.y
}

// Put the slots at a centre with a facing (radians). blocked (optional) moves
// a slot that lands on blocked ground to the nearest free point on rings of
// spacing / 2 around it (the formation bends round an obstacle and reforms
// when it is clear).
formation_place :: proc(f: ^Formation, centre: [2]f32, facing: f32, user: rawptr = nil, blocked: proc(user: rawptr, p: [2]f32) -> bool = nil) {
    f.centre, f.facing = centre, facing
    resize(&f.world, len(f.local))
    for l, i in f.local { f.world[i] = formation_to_world(l, centre, facing) }
    if blocked == nil { return }
    // move blocked slots, in slot order, to the nearest free point that keeps
    // clear of every other slot
    for i in 0 ..< len(f.world) {
        p := f.world[i]
        if !blocked(user, p) { continue }
        found := false
        for ring in 1 ..= 16 {
            r := f32(ring) * f.spacing * 0.5
            steps := 6 * ring
            for k in 0 ..< steps {
                a := f32(k) / f32(steps) * math.TAU
                q := p + [2]f32{math.cos(a), math.sin(a)} * r
                if blocked(user, q) { continue }
                clear_of := true
                for w, j in f.world { if j != i && dist2d(w, q) < f.spacing * 0.8 { clear_of = false; break } }
                if clear_of { f.world[i] = q; found = true; break }
            }
            if found { break }
        }
    }
}

// Facing from a move: the direction from `from` to `to` (radians, as above).
formation_facing :: proc "contextless" (from, to: [2]f32, keep: f32 = 0) -> f32 {
    d := to - from
    if d.x * d.x + d.y * d.y < 1e-6 { return keep }
    return math.atan2(d.x, d.y)
}

@(private = "file")
Rank_Key :: struct { depth, side: f32, idx: int }

// Rank-and-file order of points in the frame (facing): front rank first,
// then left to right; depth rounded to ranks of `band` metres.
@(private = "file")
formation_order :: proc(pts: [][2]f32, centre: [2]f32, facing: f32, band: f32, out: []int, sizes: ^[dynamic]int = nil) {
    fw := [2]f32{math.sin(facing), math.cos(facing)}
    rt := [2]f32{fw.y, -fw.x}
    keys := make([]Rank_Key, len(pts), context.temp_allocator)
    for p, i in pts {
        d := p - centre
        keys[i] = {-math.floor((d.x * fw.x + d.y * fw.y) / band + 0.5), d.x * rt.x + d.y * rt.y, i}
    }
    slice.sort_by(keys, proc(a, b: Rank_Key) -> bool {
        if a.depth != b.depth { return a.depth < b.depth }
        if a.side != b.side { return a.side < b.side }
        return a.idx < b.idx
    })
    for k, i in keys { out[i] = k.idx }
    if sizes != nil {
        clear(sizes)
        for k, i in keys {
            if i == 0 || k.depth != keys[i - 1].depth { append(sizes, 0) }
            sizes[len(sizes) - 1] += 1
        }
    }
}

// Units in the order of slots ranked by formation_order: sorted by depth
// (front first), cut into consecutive ranks of the slots' rank sizes, each
// rank left to right. No banding, so jitter cannot split a rank.
@(private = "file")
formation_order_ranks :: proc(pts: [][2]f32, centre: [2]f32, facing: f32, sizes: []int, out: []int) {
    fw := [2]f32{math.sin(facing), math.cos(facing)}
    rt := [2]f32{fw.y, -fw.x}
    keys := make([]Rank_Key, len(pts), context.temp_allocator)
    for p, i in pts {
        d := p - centre
        keys[i] = {-(d.x * fw.x + d.y * fw.y), d.x * rt.x + d.y * rt.y, i}
    }
    by_depth :: proc(a, b: Rank_Key) -> bool {
        if a.depth != b.depth { return a.depth < b.depth }
        return a.idx < b.idx
    }
    by_side :: proc(a, b: Rank_Key) -> bool {
        if a.side != b.side { return a.side < b.side }
        return a.idx < b.idx
    }
    slice.sort_by(keys, by_depth)
    at := 0
    for sz in sizes {
        if at >= len(keys) { break }
        end := min(at + sz, len(keys))
        slice.sort_by(keys[at:end], by_side)
        at = end
    }
    if at < len(keys) { slice.sort_by(keys[at:], by_side) }
    for k, i in keys { out[i] = k.idx }
}

@(private = "file")
dist2d :: #force_inline proc "contextless" (a, b: [2]f32) -> f32 {
    d := a - b
    return math.sqrt(d.x * d.x + d.y * d.y)
}

@(private = "file")
dist64 :: #force_inline proc "contextless" (a, b: [2]f32) -> f64 {
    dx, dy := f64(a.x) - f64(b.x), f64(a.y) - f64(b.y)
    return math.sqrt(dx * dx + dy * dy)
}

// Assign units (positions) to the placed slots: assign[i] = slot of unit i
// (resized to len(units)). Needs len(units) <= len(f.world); spare slots stay
// empty. Units that already stand within spacing / 5 of distinct slots keep
// them (stability), the rest follow the rank-and-file match and swaps.
FORMATION_FULL_2OPT :: 2048 // units; larger groups swap within a window
FORMATION_2OPT_WINDOW :: 64 // at least; two ranks wide when ranks are wider (up to 512)

formation_assign :: proc(f: ^Formation, units: [][2]f32, assign: ^[dynamic]int, max_sweeps := 64) {
    n := len(units)
    resize(assign, n)
    f.swaps = 0
    if n == 0 { return }
    m := len(f.world)
    assert(n <= m, "formation: more units than slots")
    // stability: a unit on a slot keeps it
    taken := make([]bool, m, context.temp_allocator)
    for &a in assign { a = -1 }
    keep := f.spacing * 0.2
    all_on := true
    {
        // the nearest free slot within keep (ties: lower slot), through a grid
        // over the slots: the same choice as a scan of every slot
        g: Spatial_Grid
        defer spatial_grid_destroy(&g)
        spatial_grid_build(&g, f.world[:], max(f.spacing, 1e-3))
        near := make([dynamic]i32, 0, 16, context.temp_allocator)
        for u, i in units {
            best, bd := -1, keep
            spatial_grid_query(&g, f.world[:], u, keep, &near)
            for s in near { if !taken[s] { if d := dist2d(u, f.world[s]); d < bd { best, bd = int(s), d } } }
            if best >= 0 { assign[i] = best; taken[best] = true } else { all_on = false }
        }
    }
    if all_on { return }
    // rank-and-file match of the free units and slots
    free_u := make([dynamic]int, 0, n, context.temp_allocator)
    free_s := make([dynamic]int, 0, m, context.temp_allocator)
    for a, i in assign { if a < 0 { append(&free_u, i) } }
    for t, s in taken { if !t { append(&free_s, s) } }
    up := make([][2]f32, len(free_u), context.temp_allocator)
    sp := make([][2]f32, len(free_s), context.temp_allocator)
    for u, k in free_u { up[k] = units[u] }
    for s, k in free_s { sp[k] = f.world[s] }
    // the units' own centre in the same frame: ranks map onto ranks
    uc: [2]f32
    for p in up { uc += p }
    uc /= f32(len(up))
    uo := make([]int, len(up), context.temp_allocator)
    so := make([]int, len(sp), context.temp_allocator)
    band := f.spacing * 0.75
    sc: [2]f32
    for p in sp { sc += p }
    sc /= f32(len(sp))
    sizes := make([dynamic]int, 0, 64, context.temp_allocator)
    formation_order(sp, sc, f.facing, band, so, &sizes)
    // more slots than units: the units fill the front-most ranks
    formation_order_ranks(up, uc, f.facing, sizes[:], uo)
    // more slots than units: use the front-most slots
    for k in 0 ..< len(uo) { assign[free_u[uo[k]]] = free_s[so[k]] }
    // 2-opt: swap pairs while the total path shortens. Every pair up to
    // FORMATION_FULL_2OPT units; above that, pairs within a window of the
    // rank-and-file order (neighbours on the ground), so a 20 000-unit block
    // assigns in milliseconds; crossings are then only removed locally.
    order := make([]int, n, context.temp_allocator)
    {
        ok := make([]bool, n, context.temp_allocator)
        k := 0
        for j in 0 ..< len(uo) { order[k] = free_u[uo[j]]; ok[order[k]] = true; k += 1 }
        for i in 0 ..< n { if !ok[i] { order[k] = i; k += 1 } }
    }
    widest := 0
    for sz in sizes { widest = max(widest, sz) }
    window := n <= FORMATION_FULL_2OPT ? n : min(max(FORMATION_2OPT_WINDOW, 2 * widest + 1), 4 * FORMATION_2OPT_WINDOW * 2)
    for _ in 0 ..< max_sweeps {
        improved := false
        for ka in 0 ..< n {
            for kb in ka + 1 ..< min(n, ka + 1 + window) {
                a, b := order[ka], order[kb]
                sa, sb := assign[a], assign[b]
                before := dist64(units[a], f.world[sa]) + dist64(units[b], f.world[sb])
                after := dist64(units[a], f.world[sb]) + dist64(units[b], f.world[sa])
                if after < before - 1e-9 {
                    assign[a], assign[b] = sb, sa
                    f.swaps += 1
                    improved = true
                }
            }
        }
        if !improved { break }
    }
}

// Pairs of units whose straight paths to their slots cross (tests, stats).
formation_crossings :: proc(f: ^Formation, units: [][2]f32, assign: []int) -> (n: int) {
    seg :: proc "contextless" (p1, p2, p3, p4: [2]f32) -> bool {
        o :: proc "contextless" (a, b, c: [2]f32) -> f32 { return (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x) }
        // proper crossings only: near-collinear paths (one behind the other
        // on the same line) do not count
        E :: 1e-3
        d1, d2 := o(p3, p4, p1), o(p3, p4, p2)
        d3, d4 := o(p1, p2, p3), o(p1, p2, p4)
        return ((d1 > E && d2 < -E) || (d1 < -E && d2 > E)) && ((d3 > E && d4 < -E) || (d3 < -E && d4 > E))
    }
    for a in 0 ..< len(units) {
        for b in a + 1 ..< len(units) {
            if seg(units[a], f.world[assign[a]], units[b], f.world[assign[b]]) { n += 1 }
        }
    }
    return
}
