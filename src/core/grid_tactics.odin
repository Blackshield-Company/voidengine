package voidengine

// Turn-based grid tactics (tactics RPGs, wargames, board-like strategy):
//
//   Tactics_Map      terrain move costs (0 = impassable) and who stands where
//   tactics_reach    every tile a unit can reach this turn (Dijkstra on move
//                    costs; allies can be passed through, enemies block; a
//                    move may not end on an occupied tile) with the path back
//   tactics_path     the path to a reached tile (start .. goal)
//   tactics_in_range attack range test (Manhattan min..max, optional line of
//                    sight across `opaque` tiles: a ranged unit cannot shoot
//                    through walls)
//   tactics_distance_field  full move-cost distances from a tile, ignoring
//                    move points (AI: who is nearest by walking)
//   Tactics_Turn     team phases: each unit acts once, then the next team
//
// Deterministic: ties break on tile index order. Damage rules, counters and
// AI scoring are the game's (examples/tactics shows a full battle).

import "core:slice"

TACTICS_NONE :: -1

Tactics_Map :: struct {
    w, h:     int,
    cost:     []u8,  // per tile move cost; 0 = impassable
    opaque:   []bool, // blocks line of sight (nil = nothing does)
    occupant: []int,  // unit index per tile, TACTICS_NONE when empty
    shape:    Tactics_Shape, // square (4 neighbours, Manhattan) or hex (6 neighbours, hex distance)
    hex:      Hex_Grid_Kind, // the hex layout of (x, y) offset coordinates when shape == .Hex
}

// Square maps step to 4 neighbours and measure Manhattan; hex maps keep
// tiles in offset coordinates of `hex` (grid_hex.odin), step to 6 neighbours
// and measure hex distance. Every proc below works on both.
Tactics_Shape :: enum u8 { Square, Hex }

// A hex map (offset coordinates of kind).
tactics_map_make_hex :: proc(w, h: int, kind := HEX_POINTY_ODD, allocator := context.allocator) -> Tactics_Map {
    m := tactics_map_make(w, h, allocator)
    m.shape, m.hex = .Hex, kind
    return m
}

// The neighbours of tile p that lie in the map (4 on square maps, up to 6 on hex).
tactics_neighbors :: proc "contextless" (m: ^Tactics_Map, p: [2]int) -> (out: [6][2]int, n: int) {
    if m.shape == .Hex {
        h := hex_from_offset(p, m.hex)
        for d in HEX_DIRS {
            q := hex_to_offset(h + d, m.hex)
            if tactics_in_map(m, q) { out[n] = q; n += 1 }
        }
        return
    }
    for d in TACTICS_DIRS {
        q := p + d
        if tactics_in_map(m, q) { out[n] = q; n += 1 }
    }
    return
}

// Steps between two tiles: Manhattan on square maps, hex distance on hex maps.
tactics_distance :: proc "contextless" (m: ^Tactics_Map, a, b: [2]int) -> int {
    if m.shape == .Hex { return hex_distance(hex_from_offset(a, m.hex), hex_from_offset(b, m.hex)) }
    return tactics_manhattan(a, b)
}

tactics_map_make :: proc(w, h: int, allocator := context.allocator) -> Tactics_Map {
    m := Tactics_Map{w = w, h = h, cost = make([]u8, w * h, allocator), opaque = make([]bool, w * h, allocator), occupant = make([]int, w * h, allocator)}
    slice.fill(m.cost, 1)
    slice.fill(m.occupant, TACTICS_NONE)
    return m
}

tactics_map_destroy :: proc(m: ^Tactics_Map) {
    delete(m.cost); delete(m.opaque); delete(m.occupant)
    m^ = {}
}

tactics_in_map :: proc "contextless" (m: ^Tactics_Map, p: [2]int) -> bool { return p.x >= 0 && p.y >= 0 && p.x < m.w && p.y < m.h }
tactics_index :: proc "contextless" (m: ^Tactics_Map, p: [2]int) -> int { return p.y * m.w + p.x }
tactics_tile :: proc "contextless" (m: ^Tactics_Map, i: int) -> [2]int { return {i % m.w, i / m.w} }

TACTICS_DIRS := [4][2]int{{1, 0}, {0, 1}, {-1, 0}, {0, -1}}

Tactics_Reach :: struct {
    start:    [2]int,
    cost:     []i32, // move cost to reach each tile, -1 = unreachable
    prev:     []i32, // previous tile index on the cheapest path, -1 at the start
    can_stop: []bool, // reachable and free (or the start)
}

tactics_reach_destroy :: proc(r: ^Tactics_Reach) { delete(r.cost); delete(r.prev); delete(r.can_stop); r^ = {} }

// Tiles reachable by the unit at `start` with `move` points. `team` gives
// each unit's team (indexed like the occupant values); units of other teams
// block, allies are passed through. move < 0 = unlimited (distance field).
tactics_reach :: proc(m: ^Tactics_Map, start: [2]int, move: int, team: []u8, allocator := context.allocator) -> (r: Tactics_Reach) {
    n := m.w * m.h
    r.start = start
    r.cost = make([]i32, n, allocator)
    r.prev = make([]i32, n, allocator)
    r.can_stop = make([]bool, n, allocator)
    slice.fill(r.cost, -1)
    slice.fill(r.prev, -1)
    if !tactics_in_map(m, start) { return }
    si := tactics_index(m, start)
    me := m.occupant[si]
    my_team := me >= 0 && me < len(team) ? team[me] : 255
    r.cost[si] = 0
    // small Dijkstra with a binary heap of (cost, index)
    Item :: struct { c: i32, i: i32 }
    heap := make([dynamic]Item, 0, 64, context.temp_allocator)
    less :: proc(a, b: Item) -> bool { return a.c < b.c || (a.c == b.c && a.i < b.i) }
    push :: proc(h: ^[dynamic]Item, v: Item, less: proc(a, b: Item) -> bool) {
        append(h, v)
        i := len(h) - 1
        for i > 0 {
            p := (i - 1) / 2
            if !less(h[i], h[p]) { break }
            h[i], h[p] = h[p], h[i]
            i = p
        }
    }
    heap_pop :: proc(h: ^[dynamic]Item, less: proc(a, b: Item) -> bool) -> Item {
        top := h[0]
        last := pop(h)
        if len(h) > 0 {
            h[0] = last
            i := 0
            for {
                l, rr := 2 * i + 1, 2 * i + 2
                s := i
                if l < len(h) && less(h[l], h[s]) { s = l }
                if rr < len(h) && less(h[rr], h[s]) { s = rr }
                if s == i { break }
                h[i], h[s] = h[s], h[i]
                i = s
            }
        }
        return top
    }
    push(&heap, {0, i32(si)}, less)
    for len(heap) > 0 {
        it := heap_pop(&heap, less)
        if it.c != r.cost[it.i] { continue }
        p := tactics_tile(m, int(it.i))
        nbs, nn := tactics_neighbors(m, p)
        for q in nbs[:nn] {
            qi := tactics_index(m, q)
            c := m.cost[qi]
            if c == 0 { continue }
            occ := m.occupant[qi]
            if occ >= 0 && occ < len(team) && team[occ] != my_team { continue } // enemies block
            nc := it.c + i32(c)
            if move >= 0 && nc > i32(move) { continue }
            if r.cost[qi] >= 0 && r.cost[qi] <= nc { continue }
            r.cost[qi] = nc
            r.prev[qi] = it.i
            push(&heap, {nc, i32(qi)}, less)
        }
    }
    for i in 0 ..< n { r.can_stop[i] = r.cost[i] >= 0 && (m.occupant[i] == TACTICS_NONE || i == si) }
    return
}

// Path from the start to `goal` (both included); empty when unreachable.
tactics_path :: proc(m: ^Tactics_Map, r: ^Tactics_Reach, goal: [2]int, allocator := context.allocator) -> [][2]int {
    if !tactics_in_map(m, goal) || r.cost[tactics_index(m, goal)] < 0 { return nil }
    out := make([dynamic][2]int, allocator)
    i := i32(tactics_index(m, goal))
    for i >= 0 {
        append(&out, tactics_tile(m, int(i)))
        i = r.prev[i]
    }
    slice.reverse(out[:])
    return out[:]
}

// Bresenham line between tile centres, excluding the end points, clear of opaque tiles.
tactics_line_clear :: proc "contextless" (m: ^Tactics_Map, a, b: [2]int) -> bool {
    if m.opaque == nil { return true }
    if m.shape == .Hex {
        g := Hex_Grid{w = m.w, h = m.h, kind = m.hex, cost = m.cost, opaque = m.opaque}
        return hex_line_clear(&g, hex_from_offset(a, m.hex), hex_from_offset(b, m.hex))
    }
    x0, y0 := a.x, a.y
    dx, dy := abs(b.x - a.x), -abs(b.y - a.y)
    sx := a.x < b.x ? 1 : -1
    sy := a.y < b.y ? 1 : -1
    err := dx + dy
    for {
        if (x0 != a.x || y0 != a.y) && (x0 != b.x || y0 != b.y) && m.opaque[y0 * m.w + x0] { return false }
        if x0 == b.x && y0 == b.y { break }
        e2 := 2 * err
        if e2 >= dy { err += dy; x0 += sx }
        if e2 <= dx { err += dx; y0 += sy }
    }
    return true
}

tactics_manhattan :: proc "contextless" (a, b: [2]int) -> int { return abs(a.x - b.x) + abs(a.y - b.y) }

// Can a unit at `from` hit `to` with a range of min_r..max_r (Manhattan, or
// hex distance on hex maps)?
// los: the line must not cross opaque tiles (ranged attacks).
tactics_in_range :: proc "contextless" (m: ^Tactics_Map, from, to: [2]int, min_r, max_r: int, los: bool) -> bool {
    d := tactics_distance(m, from, to)
    if d < min_r || d > max_r { return false }
    return !los || tactics_line_clear(m, from, to)
}

// Walking distance (move cost) from `start` to every tile, enemies of the
// unit standing there blocking; -1 = no path.
tactics_distance_field :: proc(m: ^Tactics_Map, start: [2]int, team: []u8, allocator := context.allocator) -> Tactics_Reach {
    return tactics_reach(m, start, -1, team, allocator)
}

// Move the occupant of `from` to `to` (both in the map; `to` free).
tactics_move :: proc "contextless" (m: ^Tactics_Map, from, to: [2]int) -> bool {
    fi, ti := tactics_index(m, from), tactics_index(m, to)
    if from == to { return true }
    if m.occupant[ti] != TACTICS_NONE || m.cost[ti] == 0 { return false }
    m.occupant[ti] = m.occupant[fi]
    m.occupant[fi] = TACTICS_NONE
    return true
}

// ---------------------------------------------------------------------------
// Team phases
// ---------------------------------------------------------------------------

Tactics_Turn :: struct {
    teams: int,    // number of teams, phases run 0, 1, .. teams-1, 0, ...
    team:  int,    // whose phase it is
    round: int,    // full rounds completed + 1
    acted: [dynamic]bool, // per unit: acted this phase
}

tactics_turn_destroy :: proc(t: ^Tactics_Turn) { delete(t.acted); t^ = {} }

tactics_turn_begin :: proc(t: ^Tactics_Turn, teams, units: int) {
    t.teams, t.team, t.round = teams, 0, 1
    resize(&t.acted, units)
    for &a in t.acted { a = false }
}

// The next unit of the current team that has not acted (alive[i] filters),
// or -1 when the phase is over.
tactics_turn_next_unit :: proc(t: ^Tactics_Turn, team: []u8, alive: []bool) -> int {
    for i in 0 ..< len(t.acted) {
        if !t.acted[i] && int(team[i]) == t.team && alive[i] { return i }
    }
    return -1
}

// End the current team's phase: the next team (skipping teams with no living
// units), a new round after the last team.
tactics_turn_end_phase :: proc(t: ^Tactics_Turn, team: []u8, alive: []bool) {
    for _ in 0 ..< t.teams {
        t.team += 1
        if t.team >= t.teams { t.team = 0; t.round += 1 }
        has := false
        for i in 0 ..< len(team) { if int(team[i]) == t.team && alive[i] { has = true; break } }
        if has { break }
    }
    for &a in t.acted { a = false }
}
