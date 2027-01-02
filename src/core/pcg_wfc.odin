package voidengine

import "core:math"

// ============================================================================
// pcg_wfc — wave function collapse, tiled model (genre Phase 5,
// docs/PROCGEN.md). A grid where every cell starts as "any tile"; the cell
// with the least entropy is collapsed to one tile (picked by weight), and
// the adjacency rules are propagated until nothing changes. On a
// contradiction (a cell with no tile left) the solver backtracks: it undoes
// the last choices (a trail of changed cells, no grid copies), bans the tile
// that led there and goes on; past the backtrack budget it restarts from the
// constraints with the same stream (so a seed always gives the same map),
// and past the restart budget it reports the failure.
//
// Up to WFC_MAX_TILES tiles; a cell's possible tiles are a u64 bit set.
//
//   rules: Wfc_Rules
//   wfc_rules_add_tile(&rules, weight = 4)   // ids 0, 1, 2 ...
//   wfc_rules_allow(&rules, GRASS, .Right, SAND)       // or from edge labels:
//   wfc_rules_from_edges(&rules, tiles)                // Wfc_Tile{edges, weight}
//   w := wfc_make(64, 64, &rules, seed)
//   wfc_fix(&w, 0, 0, WATER); wfc_restrict_border(&w, 1 << WATER)
//   res := wfc_solve(&w)          // res.ok, res.restarts, res.backtracks, res.why
//   tile := wfc_tile(&w, x, y)
//   wfc_destroy(&w)
// ============================================================================

WFC_MAX_TILES :: 64

Wfc_Dir :: enum u8 { Right, Down, Left, Up }

WFC_DIR_OFFSET := [Wfc_Dir][2]int{.Right = {1, 0}, .Down = {0, 1}, .Left = {-1, 0}, .Up = {0, -1}}

wfc_dir_opposite :: proc "contextless" (d: Wfc_Dir) -> Wfc_Dir { return Wfc_Dir((u8(d) + 2) % 4) }

Wfc_Rules :: struct {
    count:  int,
    weight: [WFC_MAX_TILES]f32,
    allow:  [WFC_MAX_TILES][Wfc_Dir]u64, // allow[a][d]: tiles that may sit in direction d of a
}

// Add a tile; returns its id (-1 when full).
wfc_rules_add_tile :: proc "contextless" (r: ^Wfc_Rules, weight: f32 = 1) -> int {
    if r.count >= WFC_MAX_TILES { return -1 }
    r.weight[r.count] = max(weight, 1e-6)
    r.count += 1
    return r.count - 1
}

// Tile b may sit in direction d of tile a (and a in the opposite direction of b).
wfc_rules_allow :: proc "contextless" (r: ^Wfc_Rules, a: int, d: Wfc_Dir, b: int) {
    r.allow[a][d] |= u64(1) << u64(b)
    r.allow[b][wfc_dir_opposite(d)] |= u64(1) << u64(a)
}

// a and b may touch on every side (both orders).
wfc_rules_allow_all :: proc "contextless" (r: ^Wfc_Rules, a, b: int) {
    for d in Wfc_Dir { wfc_rules_allow(r, a, d, b); wfc_rules_allow(r, b, d, a) }
}

// A tile described by edge labels (right, down, left, up): two tiles may
// touch when the facing edges carry the same label.
Wfc_Tile :: struct {
    edges:  [4]u32, // indexed by Wfc_Dir: right, down, left, up
    weight: f32,
}

wfc_rules_from_edges :: proc "contextless" (r: ^Wfc_Rules, tiles: []Wfc_Tile) {
    base := r.count
    for t in tiles { wfc_rules_add_tile(r, t.weight > 0 ? t.weight : 1) }
    for a, i in tiles {
        for b, j in tiles {
            for d in Wfc_Dir {
                if a.edges[int(d)] == b.edges[int(wfc_dir_opposite(d))] { r.allow[base + i][d] |= u64(1) << u64(base + j) }
            }
        }
    }
}

Wfc_Result :: struct {
    ok:            bool,
    restarts:      int,
    backtracks:    int, // over all attempts
    collapses:     int, // choices made over all attempts
    contradiction: [2]int, // the last cell found empty (when not ok)
    why:           string, // "" when ok
}

Wfc_Options :: struct {
    max_restarts:   int, // full restarts after the backtrack budget runs out
    max_backtracks: int, // per attempt (0 = no backtracking: restart at once)
}

WFC_DEFAULT_OPTIONS :: Wfc_Options{max_restarts = 20, max_backtracks = 400}

@(private = "file")
Wfc_Change :: struct { cell: i32, old: u64 }

@(private = "file")
Wfc_Choice :: struct { trail: int, cell: i32, tile: i32 }

Wfc :: struct {
    w, h:    int,
    rules:   ^Wfc_Rules,
    cells:   []u64, // possible tiles per cell
    initial: []u64, // the constraints (restarts begin here)
    rng:     Rng,
    trail:   [dynamic]Wfc_Change,
    choices: [dynamic]Wfc_Choice,
    stack:   [dynamic]i32,
    entropy: []f32,
    last_empty: i32,
}

wfc_make :: proc(w, h: int, rules: ^Wfc_Rules, seed: u64, allocator := context.allocator) -> (s: Wfc) {
    s.w, s.h, s.rules = w, h, rules
    s.cells = make([]u64, w * h, allocator)
    s.initial = make([]u64, w * h, allocator)
    s.entropy = make([]f32, w * h, allocator)
    s.trail = make([dynamic]Wfc_Change, allocator)
    s.choices = make([dynamic]Wfc_Choice, allocator)
    s.stack = make([dynamic]i32, allocator)
    all := rules.count >= 64 ? max(u64) : (u64(1) << u64(rules.count)) - 1
    for &c in s.initial { c = all }
    s.rng = rng_make(seed)
    s.last_empty = -1
    return
}

wfc_destroy :: proc(s: ^Wfc) {
    delete(s.cells); delete(s.initial); delete(s.entropy)
    delete(s.trail); delete(s.choices); delete(s.stack)
    s^ = {}
}

// Constraint: the cell may only be this tile.
wfc_fix :: proc "contextless" (s: ^Wfc, x, y, tile: int) {
    if x < 0 || y < 0 || x >= s.w || y >= s.h { return }
    s.initial[y * s.w + x] &= u64(1) << u64(tile)
}

// Constraint: the cell may only be one of these tiles (bit set).
wfc_restrict :: proc "contextless" (s: ^Wfc, x, y: int, mask: u64) {
    if x < 0 || y < 0 || x >= s.w || y >= s.h { return }
    s.initial[y * s.w + x] &= mask
}

// Constraint on every edge cell.
wfc_restrict_border :: proc "contextless" (s: ^Wfc, mask: u64) {
    for x in 0 ..< s.w { wfc_restrict(s, x, 0, mask); wfc_restrict(s, x, s.h - 1, mask) }
    for y in 0 ..< s.h { wfc_restrict(s, 0, y, mask); wfc_restrict(s, s.w - 1, y, mask) }
}

// The solved tile of a cell (-1 when not collapsed to one tile).
wfc_tile :: proc "contextless" (s: ^Wfc, x, y: int) -> int {
    c := s.cells[y * s.w + x]
    if c == 0 || c & (c - 1) != 0 { return -1 }
    return int(trailing_zeros_u64(c))
}

@(private = "file")
trailing_zeros_u64 :: proc "contextless" (x: u64) -> u64 {
    n: u64
    v := x
    for v & 1 == 0 && n < 64 { v >>= 1; n += 1 }
    return n
}

@(private = "file")
popcount :: proc "contextless" (x: u64) -> int {
    n := 0
    v := x
    for v != 0 { v &= v - 1; n += 1 }
    return n
}

@(private = "file")
wfc_entropy :: proc "contextless" (r: ^Wfc_Rules, m: u64) -> f32 {
    sw, swl: f32
    v := m
    for v != 0 {
        t := trailing_zeros_u64(v)
        v &= v - 1
        w := r.weight[t]
        sw += w
        swl += w * math.ln(w)
    }
    if sw <= 0 { return 0 }
    return math.ln(sw) - swl / sw
}

@(private = "file")
wfc_set :: proc(s: ^Wfc, i: i32, m: u64) {
    append(&s.trail, Wfc_Change{i, s.cells[i]})
    s.cells[i] = m
    s.entropy[i] = wfc_entropy(s.rules, m)
    append(&s.stack, i)
}

// Arc consistency from the cells on the stack; false on a contradiction.
@(private = "file")
wfc_propagate :: proc(s: ^Wfc) -> bool {
    for len(s.stack) > 0 {
        i := pop(&s.stack)
        x, y := int(i) % s.w, int(i) / s.w
        m := s.cells[i]
        for d in Wfc_Dir {
            o := WFC_DIR_OFFSET[d]
            nx, ny := x + o.x, y + o.y
            if nx < 0 || ny < 0 || nx >= s.w || ny >= s.h { continue }
            allowed: u64
            v := m
            for v != 0 {
                t := trailing_zeros_u64(v)
                v &= v - 1
                allowed |= s.rules.allow[t][d]
            }
            ni := i32(ny * s.w + nx)
            old := s.cells[ni]
            nm := old & allowed
            if nm == old { continue }
            wfc_set(s, ni, nm)
            if nm == 0 { s.last_empty = ni; clear(&s.stack); return false }
        }
    }
    return true
}

@(private = "file")
wfc_undo_to :: proc(s: ^Wfc, n: int) {
    for len(s.trail) > n {
        c := pop(&s.trail)
        s.cells[c.cell] = c.old
        s.entropy[c.cell] = wfc_entropy(s.rules, c.old)
    }
}

// Start an attempt from the constraints; false when they contradict.
@(private = "file")
wfc_reset :: proc(s: ^Wfc) -> bool {
    clear(&s.trail); clear(&s.choices); clear(&s.stack)
    copy(s.cells, s.initial)
    for c, i in s.cells {
        s.entropy[i] = wfc_entropy(s.rules, c)
        if c == 0 { s.last_empty = i32(i); return false }
        append(&s.stack, i32(i))
    }
    ok := wfc_propagate(s)
    clear(&s.trail) // the constraints are the floor of every undo
    return ok
}

// Solve with the given budgets. Deterministic for the seed and constraints.
wfc_solve :: proc(s: ^Wfc, opt := WFC_DEFAULT_OPTIONS) -> (res: Wfc_Result) {
    if s.rules.count == 0 || s.w <= 0 || s.h <= 0 { res.why = "no tiles or empty grid"; return }
    for attempt := 0; attempt <= opt.max_restarts; attempt += 1 {
        res.restarts = attempt
        if !wfc_reset(s) {
            res.contradiction = {int(s.last_empty) % s.w, int(s.last_empty) / s.w}
            res.why = "the constraints contradict each other (no tiling exists)"
            return
        }
        backtracks := 0
        for {
            // the undecided cell with the least entropy (ties: a small random nudge)
            best := i32(-1)
            best_e := f32(1e30)
            for c, i in s.cells {
                if c & (c - 1) == 0 { continue }
                e := s.entropy[i] + rng_f32(&s.rng) * 1e-4
                if e < best_e { best_e, best = e, i32(i) }
            }
            if best < 0 { res.ok = true; return }
            // pick a tile by weight among the possible ones
            m := s.cells[best]
            ws: [WFC_MAX_TILES]f32
            v := m
            for v != 0 { t := trailing_zeros_u64(v); v &= v - 1; ws[t] = s.rules.weight[t] }
            tile := rng_pick_weighted(&s.rng, ws[:s.rules.count])
            append(&s.choices, Wfc_Choice{len(s.trail), best, i32(tile)})
            res.collapses += 1
            wfc_set(s, best, u64(1) << u64(tile))
            ok := wfc_propagate(s)
            // contradiction: undo the last choice, ban its tile, propagate; repeat up the stack
            for !ok {
                if backtracks >= opt.max_backtracks || len(s.choices) == 0 { break }
                backtracks += 1
                res.backtracks += 1
                ch := pop(&s.choices)
                wfc_undo_to(s, ch.trail)
                clear(&s.stack)
                rest := s.cells[ch.cell] &~ (u64(1) << u64(ch.tile))
                wfc_set(s, ch.cell, rest)
                if rest == 0 { s.last_empty = ch.cell; continue }
                ok = wfc_propagate(s)
            }
            if !ok { break } // budget gone: restart
        }
        res.contradiction = {int(s.last_empty) % s.w, int(s.last_empty) / s.w}
    }
    res.why = "no solution within the restart budget (last contradiction at the cell given)"
    return
}

// Hash of the solved grid (determinism checks).
wfc_hash :: proc(s: ^Wfc) -> u64 {
    h := u64(0xCBF29CE484222325)
    for c in s.cells { h = (h ~ c) * 0x100000001B3 }
    return h
}
