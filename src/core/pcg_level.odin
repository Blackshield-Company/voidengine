package voidengine

import "core:math"

// ============================================================================
// pcg_level — the level toolkit of the procedural generation kit (genre
// Phase 5, docs/PROCGEN.md), on the grid of grid_dungeon.odin: every
// generator fills a Dungeon (wall []bool + rooms), so FOV, fog, the nav grid
// and the roguelike code take any of them unchanged.
//
//   layouts      dungeon_generate (rooms and L corridors, grid_dungeon.odin),
//                dungeon_generate_bsp, dungeon_generate_caves (cellular
//                automata), dungeon_generate_drunkard (random walkers)
//   prefabs      Pcg_Prefab text stamps with markers, dungeon_stamp
//   validation   dungeon_regions, dungeon_connect_regions, dungeon_connected,
//                dungeon_distances, dungeon_farthest, pcg_lock_solve (key-lock order)
//   scatter      pcg_poisson_disk (Bridson), dungeon_scatter (on floor cells)
//   tables       Loot_Table / loot_pick (weighted, depth windows), spawn_fill_budget,
//                Difficulty_Curve / difficulty_at
//
// Every generator is deterministic for its seed; use rng_seed_derive (rng.odin)
// to give each floor, chunk or system its own seed.
// ============================================================================

@(private = "file")
DIRS4 := [4][2]int{{1, 0}, {0, 1}, {-1, 0}, {0, -1}}

@(private = "file")
dungeon_blank :: proc(w, h: int) -> (d: Dungeon) {
    d.w, d.h = w, h
    d.wall = make([]bool, w * h)
    for &c in d.wall { c = true }
    return
}

@(private = "file")
dungeon_open :: proc "contextless" (d: ^Dungeon, x, y: int) {
    if x > 0 && y > 0 && x < d.w - 1 && y < d.h - 1 { d.wall[y * d.w + x] = false }
}

// An L-shaped corridor between two cells (horizontal or vertical leg first).
dungeon_carve_corridor :: proc(d: ^Dungeon, a, b: [2]int, horizontal_first: bool) {
    corner := horizontal_first ? [2]int{b.x, a.y} : [2]int{a.x, b.y}
    for p in ([2][2][2]int{{a, corner}, {corner, b}}) {
        x0, x1 := min(p[0].x, p[1].x), max(p[0].x, p[1].x)
        y0, y1 := min(p[0].y, p[1].y), max(p[0].y, p[1].y)
        for y in y0 ..= y1 { for x in x0 ..= x1 { dungeon_open(d, x, y) } }
    }
}

dungeon_carve_room :: proc(d: ^Dungeon, r: Dungeon_Room) {
    for y in r.y ..< r.y + r.h { for x in r.x ..< r.x + r.w { dungeon_open(d, x, y) } }
}

// ---------------------------------------------------------------- BSP layout

Bsp_Params :: struct {
    min_leaf:   int, // smallest leaf side (cells) a split may leave
    min_room:   int, // smallest room side
    room_fill:  f32, // 0..1: how much of its leaf a room may take at most
    max_depth:  int,
}

BSP_DEFAULT :: Bsp_Params{min_leaf = 8, min_room = 4, room_fill = 0.9, max_depth = 6}

// Binary space partition: the map is split recursively (the longer side,
// at a random point), every leaf gets one room, siblings are joined by a
// corridor bottom-up, so the layout is connected by construction. Rooms come
// out in leaf order (left / top first).
dungeon_generate_bsp :: proc(w, h: int, seed: u64, p := BSP_DEFAULT) -> (d: Dungeon) {
    d = dungeon_blank(w, h)
    rng := rng_make(seed)
    Leaf :: struct { x, y, w, h: int }
    // returns the index of a room inside this subtree (to join to the sibling)
    split :: proc(d: ^Dungeon, rng: ^Rng, l: Leaf, depth: int, p: Bsp_Params) -> int {
        can_h := l.w >= 2 * p.min_leaf
        can_v := l.h >= 2 * p.min_leaf
        if depth < p.max_depth && (can_h || can_v) {
            vertical_cut := can_h && (!can_v || l.w > l.h || (l.w == l.h && rng_chance(rng, 0.5)))
            a, b: Leaf
            if vertical_cut {
                c := rng_range_i(rng, p.min_leaf, l.w - p.min_leaf)
                a, b = {l.x, l.y, c, l.h}, {l.x + c, l.y, l.w - c, l.h}
            } else {
                c := rng_range_i(rng, p.min_leaf, l.h - p.min_leaf)
                a, b = {l.x, l.y, l.w, c}, {l.x, l.y + c, l.w, l.h - c}
            }
            ra := split(d, rng, a, depth + 1, p)
            rb := split(d, rng, b, depth + 1, p)
            if ra >= 0 && rb >= 0 {
                dungeon_carve_corridor(d, dungeon_room_center(d.rooms[ra]), dungeon_room_center(d.rooms[rb]), rng_chance(rng, 0.5))
            }
            if ra < 0 { return rb }
            if rb < 0 { return ra }
            return rng_chance(rng, 0.5) ? ra : rb
        }
        // a room inside the leaf, one cell of margin on each side
        mw := l.w - 2
        mh := l.h - 2
        if mw < p.min_room || mh < p.min_room { return -1 }
        maxw := max(p.min_room, int(f32(mw) * p.room_fill))
        maxh := max(p.min_room, int(f32(mh) * p.room_fill))
        rw := rng_range_i(rng, p.min_room, maxw)
        rh := rng_range_i(rng, p.min_room, maxh)
        rx := l.x + 1 + rng_range_i(rng, 0, mw - rw)
        ry := l.y + 1 + rng_range_i(rng, 0, mh - rh)
        r := Dungeon_Room{max(rx, 1), max(ry, 1), rw, rh}
        if r.x + r.w > d.w - 1 { r.w = d.w - 1 - r.x }
        if r.y + r.h > d.h - 1 { r.h = d.h - 1 - r.y }
        if r.w < 2 || r.h < 2 { return -1 }
        dungeon_carve_room(d, r)
        append(&d.rooms, r)
        return len(d.rooms) - 1
    }
    split(&d, &rng, Leaf{0, 0, w, h}, 0, p)
    return
}

// ---------------------------------------------------------------- caves

Cave_Params :: struct {
    fill:        f32, // initial wall chance
    steps:       int, // smoothing passes (a cell becomes wall with >= birth walls around it)
    birth:       int,
    survive:     int,
    connect:     bool, // tunnel every pocket to the main cave (else small pockets are filled)
    min_pocket:  int,  // pockets smaller than this are filled in
}

CAVE_DEFAULT :: Cave_Params{fill = 0.45, steps = 5, birth = 5, survive = 4, connect = true, min_pocket = 12}

// Cellular-automata caves: random fill, then smoothing passes on the 8
// neighbours (out of the map counts as wall); pockets are then filled (small)
// or tunnelled to the main cave so the floor is one region.
dungeon_generate_caves :: proc(w, h: int, seed: u64, p := CAVE_DEFAULT) -> (d: Dungeon) {
    d = dungeon_blank(w, h)
    rng := rng_make(seed)
    for y in 1 ..< h - 1 { for x in 1 ..< w - 1 { d.wall[y * w + x] = rng_chance(&rng, p.fill) } }
    next := make([]bool, w * h, context.temp_allocator)
    for _ in 0 ..< p.steps {
        for y in 0 ..< h {
            for x in 0 ..< w {
                if x == 0 || y == 0 || x == w - 1 || y == h - 1 { next[y * w + x] = true; continue }
                n := 0
                for dy in -1 ..= 1 { for dx in -1 ..= 1 { if (dx != 0 || dy != 0) && dungeon_is_wall(&d, x + dx, y + dy) { n += 1 } } }
                was := d.wall[y * w + x]
                next[y * w + x] = was ? n >= p.survive : n >= p.birth
            }
        }
        copy(d.wall, next)
    }
    // drop small pockets, then join what is left
    labels, count := dungeon_regions(&d, context.temp_allocator)
    sizes := make([]int, count, context.temp_allocator)
    for l in labels { if l >= 0 { sizes[l] += 1 } }
    for l, i in labels { if l >= 0 && sizes[l] < p.min_pocket { d.wall[i] = true } }
    if p.connect { dungeon_connect_regions(&d, &rng) } else { dungeon_keep_largest(&d) }
    return
}

// ---------------------------------------------------------------- drunkard walk

Drunkard_Params :: struct {
    coverage:  f32, // stop when this share of the inner map is floor
    walkers:   int, // walkers start from the centre, one after another
    max_steps: int, // per walker
    turn:      f32, // chance to pick a new direction each step
}

DRUNKARD_DEFAULT :: Drunkard_Params{coverage = 0.4, walkers = 8, max_steps = 4000, turn = 0.35}

// Random walkers from the centre carve floor until the coverage is met. The
// floor is one region by construction (every walk starts on carved floor).
dungeon_generate_drunkard :: proc(w, h: int, seed: u64, p := DRUNKARD_DEFAULT) -> (d: Dungeon) {
    d = dungeon_blank(w, h)
    rng := rng_make(seed)
    inner := max((w - 2) * (h - 2), 1)
    target := int(f32(inner) * math.clamp(p.coverage, 0.01, 0.95))
    floor := 0
    start := [2]int{w / 2, h / 2}
    dungeon_open(&d, start.x, start.y)
    floor = 1
    for k := 0; floor < target && k < max(p.walkers, 1) * 64; k += 1 {
        pos := start
        if k > 0 { // later walkers start on a random carved cell
            for _ in 0 ..< 64 {
                c := [2]int{rng_range_i(&rng, 1, w - 2), rng_range_i(&rng, 1, h - 2)}
                if !d.wall[c.y * w + c.x] { pos = c; break }
            }
        }
        dir := DIRS4[rng_range_i(&rng, 0, 3)]
        for _ in 0 ..< p.max_steps {
            if floor >= target { break }
            if rng_chance(&rng, p.turn) { dir = DIRS4[rng_range_i(&rng, 0, 3)] }
            q := pos + dir
            if q.x < 1 || q.y < 1 || q.x >= w - 1 || q.y >= h - 1 { dir = DIRS4[rng_range_i(&rng, 0, 3)]; continue }
            pos = q
            if d.wall[q.y * w + q.x] { d.wall[q.y * w + q.x] = false; floor += 1 }
        }
    }
    return
}

// ---------------------------------------------------------------- connectivity

// 4-connected floor regions: label per cell (-1 on walls) and the count.
dungeon_regions :: proc(d: ^Dungeon, allocator := context.allocator) -> (labels: []i32, count: int) {
    labels = make([]i32, d.w * d.h, allocator)
    for &l in labels { l = -1 }
    stack := make([dynamic]int, context.temp_allocator)
    for i in 0 ..< d.w * d.h {
        if d.wall[i] || labels[i] >= 0 { continue }
        labels[i] = i32(count)
        append(&stack, i)
        for len(stack) > 0 {
            c := pop(&stack)
            cx, cy := c % d.w, c / d.w
            for o in DIRS4 {
                nx, ny := cx + o.x, cy + o.y
                if dungeon_is_wall(d, nx, ny) { continue }
                ni := ny * d.w + nx
                if labels[ni] >= 0 { continue }
                labels[ni] = i32(count)
                append(&stack, ni)
            }
        }
        count += 1
    }
    return
}

// True when every floor cell reaches every other (and there is floor).
dungeon_connected :: proc(d: ^Dungeon) -> bool {
    _, n := dungeon_regions(d, context.temp_allocator)
    return n == 1
}

// Fill every region but the largest.
dungeon_keep_largest :: proc(d: ^Dungeon) {
    labels, count := dungeon_regions(d, context.temp_allocator)
    if count <= 1 { return }
    sizes := make([]int, count, context.temp_allocator)
    for l in labels { if l >= 0 { sizes[l] += 1 } }
    best := 0
    for s, i in sizes { if s > sizes[best] { best = i } }
    for l, i in labels { if l >= 0 && int(l) != best { d.wall[i] = true } }
}

// Join every other region to the main (largest) one: a breadth-first search
// from all main cells through rock finds the shortest tunnel to the nearest
// other region, which is carved; repeat until the floor is one region.
// Returns the tunnels carved. Ties break by scan order, so the result is
// deterministic (rng is taken for callers that want to vary it later).
dungeon_connect_regions :: proc(d: ^Dungeon, rng: ^Rng) -> int {
    carved := 0
    n := d.w * d.h
    for guard := 0; guard < 512; guard += 1 {
        labels, count := dungeon_regions(d, context.temp_allocator)
        if count <= 1 { return carved }
        sizes := make([]int, count, context.temp_allocator)
        for l in labels { if l >= 0 { sizes[l] += 1 } }
        main := 0
        for s, i in sizes { if s > sizes[main] { main = i } }
        prev := make([]i32, n, context.temp_allocator)
        for &v in prev { v = -2 }
        q := make([dynamic]int, 0, n, context.temp_allocator)
        for l, i in labels { if int(l) == main { prev[i] = -1; append(&q, i) } }
        hit := -1
        search: for head := 0; head < len(q); head += 1 {
            c := q[head]
            cx, cy := c % d.w, c / d.w
            for o in DIRS4 {
                nx, ny := cx + o.x, cy + o.y
                if nx < 1 || ny < 1 || nx >= d.w - 1 || ny >= d.h - 1 { continue }
                ni := ny * d.w + nx
                if prev[ni] != -2 { continue }
                prev[ni] = i32(c)
                if labels[ni] >= 0 { hit = ni; break search } // another region
                append(&q, ni)
            }
        }
        if hit < 0 { return carved }
        for c := int(prev[hit]); c >= 0 && prev[c] != -1; c = int(prev[c]) { d.wall[c] = false }
        carved += 1
    }
    return carved
}

// BFS steps (4-connected) from a floor cell; -1 where unreachable.
dungeon_distances :: proc(d: ^Dungeon, from: [2]int, allocator := context.allocator) -> []i32 {
    dist := make([]i32, d.w * d.h, allocator)
    for &v in dist { v = -1 }
    if dungeon_is_wall(d, from.x, from.y) { return dist }
    q := make([dynamic]int, 0, 256, context.temp_allocator)
    dist[from.y * d.w + from.x] = 0
    append(&q, from.y * d.w + from.x)
    for head := 0; head < len(q); head += 1 {
        c := q[head]
        cx, cy := c % d.w, c / d.w
        for o in DIRS4 {
            nx, ny := cx + o.x, cy + o.y
            if dungeon_is_wall(d, nx, ny) { continue }
            ni := ny * d.w + nx
            if dist[ni] >= 0 { continue }
            dist[ni] = dist[c] + 1
            append(&q, ni)
        }
    }
    return dist
}

// The reachable floor cell farthest from `from` (stairs down, the exit).
dungeon_farthest :: proc(d: ^Dungeon, from: [2]int) -> (cell: [2]int, steps: int) {
    dist := dungeon_distances(d, from, context.temp_allocator)
    steps = -1
    for v, i in dist { if v > i32(steps) { steps, cell = int(v), {i % d.w, i / d.w} } }
    return
}

// A random floor cell (rejection sampling, then a scan); ok false if no floor.
dungeon_random_floor :: proc(d: ^Dungeon, rng: ^Rng) -> (cell: [2]int, ok: bool) {
    for _ in 0 ..< 256 {
        c := [2]int{rng_range_i(rng, 0, d.w - 1), rng_range_i(rng, 0, d.h - 1)}
        if !d.wall[c.y * d.w + c.x] { return c, true }
    }
    start := rng_range_i(rng, 0, d.w * d.h - 1)
    for k in 0 ..< d.w * d.h {
        i := (start + k) % (d.w * d.h)
        if !d.wall[i] { return {i % d.w, i / d.w}, true }
    }
    return {}, false
}

// ---------------------------------------------------------------- key-lock ordering

Pcg_Lock :: struct {
    door: [2]int, // a floor cell that blocks until its key is held
    key:  [2]int, // where the key lies
}

// Can a player starting at `start` reach `goal`, picking up keys and opening
// doors (each door needs its own key)? Doors block until opened. Returns the
// order the doors open in (indices into locks); ok false when some door the
// goal needs is never opened (its key behind itself or a cycle).
pcg_lock_solve :: proc(d: ^Dungeon, start, goal: [2]int, locks: []Pcg_Lock, allocator := context.allocator) -> (order: [dynamic]int, ok: bool) {
    order = make([dynamic]int, allocator)
    n := d.w * d.h
    door_at := make([]i32, n, context.temp_allocator)
    for &v in door_at { v = -1 }
    for l, i in locks { door_at[l.door.y * d.w + l.door.x] = i32(i) }
    opened := make([]bool, len(locks), context.temp_allocator)
    have := make([]bool, len(locks), context.temp_allocator)
    seen := make([]bool, n, context.temp_allocator)
    for {
        // flood from start through floor and opened doors
        for &s in seen { s = false }
        stack := make([dynamic]int, context.temp_allocator)
        if dungeon_is_wall(d, start.x, start.y) { return order, false }
        append(&stack, start.y * d.w + start.x)
        seen[start.y * d.w + start.x] = true
        for len(stack) > 0 {
            c := pop(&stack)
            cx, cy := c % d.w, c / d.w
            for o in DIRS4 {
                nx, ny := cx + o.x, cy + o.y
                if dungeon_is_wall(d, nx, ny) { continue }
                ni := ny * d.w + nx
                if seen[ni] { continue }
                if di := door_at[ni]; di >= 0 && !opened[di] { continue }
                seen[ni] = true
                append(&stack, ni)
            }
        }
        if seen[goal.y * d.w + goal.x] { return order, true }
        for l, i in locks { if seen[l.key.y * d.w + l.key.x] { have[i] = true } }
        // open the first door we hold the key for and stand next to
        progress := false
        for l, i in locks {
            if opened[i] || !have[i] { continue }
            next_to := false
            for o in DIRS4 {
                q := l.door + o
                if q.x >= 0 && q.y >= 0 && q.x < d.w && q.y < d.h && seen[q.y * d.w + q.x] { next_to = true; break }
            }
            if !next_to { continue }
            opened[i] = true
            append(&order, i)
            progress = true
            break
        }
        if !progress { return order, false }
    }
}

// ---------------------------------------------------------------- prefabs

// A room template as text rows: '#' wall, '.' floor, ' ' keep what is there;
// any other character is floor with a marker (stairs, chest, altar...).
Pcg_Prefab :: struct {
    rows: []string,
}

Pcg_Marker :: struct {
    ch:  u8,
    pos: [2]int,
}

pcg_prefab_size :: proc(p: Pcg_Prefab) -> [2]int {
    w := 0
    for r in p.rows { w = max(w, len(r)) }
    return {w, len(p.rows)}
}

// Stamp a prefab with its top-left at (x, y). Markers found are appended to
// markers (if given). False (nothing stamped) when it does not fit inside the
// solid border.
dungeon_stamp :: proc(d: ^Dungeon, p: Pcg_Prefab, x, y: int, markers: ^[dynamic]Pcg_Marker = nil) -> bool {
    sz := pcg_prefab_size(p)
    if x < 1 || y < 1 || x + sz.x > d.w - 1 || y + sz.y > d.h - 1 { return false }
    for row, j in p.rows {
        for i in 0 ..< len(row) {
            c := row[i]
            idx := (y + j) * d.w + x + i
            switch c {
            case ' ':
            case '#': d.wall[idx] = true
            case '.': d.wall[idx] = false
            case:
                d.wall[idx] = false
                if markers != nil { append(markers, Pcg_Marker{c, {x + i, y + j}}) }
            }
        }
    }
    return true
}

// A spot where the prefab fits entirely over solid rock next to existing
// floor (so stamping and joining with a short corridor stays tidy); tries
// random positions. ok false when none is found.
dungeon_find_prefab_spot :: proc(d: ^Dungeon, p: Pcg_Prefab, rng: ^Rng, tries := 200) -> (pos: [2]int, ok: bool) {
    sz := pcg_prefab_size(p)
    if sz.x + 2 >= d.w || sz.y + 2 >= d.h { return }
    for _ in 0 ..< tries {
        x := rng_range_i(rng, 1, d.w - 1 - sz.x)
        y := rng_range_i(rng, 1, d.h - 1 - sz.y)
        solid := true
        for j in -1 ..= sz.y { for i in -1 ..= sz.x {
            if !dungeon_is_wall(d, x + i, y + j) { solid = false }
        } }
        if solid { return {x, y}, true }
    }
    return
}

// ---------------------------------------------------------------- Poisson-disk scatter

// Bridson's Poisson-disk sampling in [0, w) x [0, h): no two points closer
// than min_dist, dense up to `tries` candidates per active point.
pcg_poisson_disk :: proc(w, h, min_dist: f32, seed: u64, tries := 30, allocator := context.allocator) -> [dynamic][2]f32 {
    pts := make([dynamic][2]f32, allocator)
    if w <= 0 || h <= 0 || min_dist <= 0 { return pts }
    rng := rng_make(seed)
    cell := min_dist / math.SQRT_TWO
    gw := int(math.ceil(w / cell))
    gh := int(math.ceil(h / cell))
    grid := make([]i32, gw * gh, context.temp_allocator)
    for &g in grid { g = -1 }
    active := make([dynamic]int, context.temp_allocator)
    put :: proc(pts: ^[dynamic][2]f32, grid: []i32, active: ^[dynamic]int, p: [2]f32, cell: f32, gw: int) {
        append(pts, p)
        grid[int(p.y / cell) * gw + int(p.x / cell)] = i32(len(pts) - 1)
        append(active, len(pts) - 1)
    }
    put(&pts, grid, &active, {rng_range_f(&rng, 0, w) * 0.999, rng_range_f(&rng, 0, h) * 0.999}, cell, gw)
    r2 := min_dist * min_dist
    for len(active) > 0 {
        ai := rng_range_i(&rng, 0, len(active) - 1)
        base := pts[active[ai]]
        placed := false
        for _ in 0 ..< tries {
            ang := rng_range_f(&rng, 0, math.TAU)
            rad := rng_range_f(&rng, min_dist, 2 * min_dist)
            c := base + [2]f32{math.cos(ang), math.sin(ang)} * rad
            if c.x < 0 || c.y < 0 || c.x >= w || c.y >= h { continue }
            gx, gy := int(c.x / cell), int(c.y / cell)
            ok := true
            check: for yy in max(gy - 2, 0) ..= min(gy + 2, gh - 1) {
                for xx in max(gx - 2, 0) ..= min(gx + 2, gw - 1) {
                    k := grid[yy * gw + xx]
                    if k < 0 { continue }
                    dv := pts[k] - c
                    if dv.x * dv.x + dv.y * dv.y < r2 { ok = false; break check }
                }
            }
            if !ok { continue }
            put(&pts, grid, &active, c, cell, gw)
            placed = true
            break
        }
        if !placed { unordered_remove(&active, ai) }
    }
    return pts
}

// Poisson-disk points (in cells) that land on floor: decorations, loot,
// spawns spread evenly over a level.
dungeon_scatter :: proc(d: ^Dungeon, min_dist: f32, seed: u64, allocator := context.allocator) -> [dynamic][2]int {
    out := make([dynamic][2]int, allocator)
    pts := pcg_poisson_disk(f32(d.w), f32(d.h), min_dist, seed, allocator = context.temp_allocator)
    for p in pts {
        c := [2]int{int(p.x), int(p.y)}
        if !dungeon_is_wall(d, c.x, c.y) { append(&out, c) }
    }
    return out
}

// ---------------------------------------------------------------- loot / spawn tables

Loot_Entry :: struct {
    id:        int, // the game's item or monster id
    weight:    f32,
    min_depth: int, // inclusive depth window (0 = from the start)
    max_depth: int, // 0 = no upper limit
    cost:      f32, // spawn budget cost (spawn_fill_budget); 0 counts as 1
}

Loot_Table :: struct {
    entries: []Loot_Entry,
}

loot_entry_allowed :: proc "contextless" (e: Loot_Entry, depth: int) -> bool {
    return e.weight > 0 && depth >= e.min_depth && (e.max_depth == 0 || depth <= e.max_depth)
}

// A weighted pick among the entries allowed at this depth; returns the entry
// index (-1 when none is allowed).
loot_pick :: proc(t: Loot_Table, rng: ^Rng, depth := 0) -> int {
    total: f32
    for e in t.entries { if loot_entry_allowed(e, depth) { total += e.weight } }
    if total <= 0 { return -1 }
    x := rng_f32(rng) * total
    last := -1
    for e, i in t.entries {
        if !loot_entry_allowed(e, depth) { continue }
        last = i
        if x < e.weight { return i }
        x -= e.weight
    }
    return last
}

// The probability of each entry at this depth (for tests, tooltips, balancing).
loot_odds :: proc(t: Loot_Table, depth: int, allocator := context.allocator) -> []f32 {
    out := make([]f32, len(t.entries), allocator)
    total: f32
    for e in t.entries { if loot_entry_allowed(e, depth) { total += e.weight } }
    if total <= 0 { return out }
    for e, i in t.entries { if loot_entry_allowed(e, depth) { out[i] = e.weight / total } }
    return out
}

// Pick entries until the budget is spent (entries that no longer fit are
// skipped); appends entry indices to out and returns the budget used.
spawn_fill_budget :: proc(t: Loot_Table, rng: ^Rng, depth: int, budget: f32, out: ^[dynamic]int, max_picks := 64) -> f32 {
    used: f32
    for _ in 0 ..< max_picks {
        left := budget - used
        weights := make([]f32, len(t.entries), context.temp_allocator)
        for e, i in t.entries {
            c := e.cost > 0 ? e.cost : 1
            if loot_entry_allowed(e, depth) && c <= left + 1e-4 { weights[i] = e.weight }
        }
        k := rng_pick_weighted(rng, weights)
        if k < 0 { break }
        append(out, k)
        used += t.entries[k].cost > 0 ? t.entries[k].cost : 1
    }
    return used
}

// Difficulty by depth: base + per_depth * depth, times growth^depth, capped.
Difficulty_Curve :: struct {
    base:      f32,
    per_depth: f32,
    growth:    f32, // multiplicative per depth (1 = linear only)
    cap:       f32, // 0 = no cap
}

difficulty_at :: proc "contextless" (c: Difficulty_Curve, depth: int) -> f32 {
    g := c.growth > 0 ? c.growth : 1
    v := (c.base + c.per_depth * f32(depth)) * math.pow(g, f32(depth))
    if c.cap > 0 { v = min(v, c.cap) }
    return v
}
