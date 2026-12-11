package voidengine

// ============================================================================
// grid_fov — roguelike foundations on a tile grid:
//   * field of view by symmetric shadowcasting (Albert Ford's formulation):
//     if A sees B then B sees A for any two floor tiles, walls are lit when
//     their face is seen, no artefacts around pillars. Slopes are exact
//     integer fractions, so results never depend on float rounding.
//   * an energy-based turn scheduler: actors gain `speed` energy per tick and
//     act at >= TURN_THRESHOLD; deterministic tie-break by insertion order.
// Grids are row-major `[]bool`, index y * w + x; out of bounds is opaque.
// ============================================================================

@(private="file")
Fov_Ctx :: struct {
    opaque:  []bool,
    visible: []bool,
    w, h:    int,
    ox, oy:  int,
    radius:  int,
    quad:    int,
}

@(private="file")
Fov_Slope :: struct { num, den: int } // den > 0

@(private="file")
fov_floor_div :: #force_inline proc "contextless" (a, b: int) -> int {
    q := a / b
    if (a % b != 0) && ((a < 0) != (b < 0)) { q -= 1 }
    return q
}

@(private="file")
fov_transform :: #force_inline proc "contextless" (c: ^Fov_Ctx, depth, col: int) -> (x, y: int) {
    switch c.quad {
    case 0: return c.ox + col, c.oy - depth // north
    case 1: return c.ox + depth, c.oy + col // east
    case 2: return c.ox + col, c.oy + depth // south
    case:   return c.ox - depth, c.oy + col // west
    }
}

@(private="file")
fov_blocks :: proc "contextless" (c: ^Fov_Ctx, depth, col: int) -> bool {
    x, y := fov_transform(c, depth, col)
    if x < 0 || y < 0 || x >= c.w || y >= c.h { return true }
    return c.opaque[y * c.w + x]
}

@(private="file")
fov_reveal :: proc "contextless" (c: ^Fov_Ctx, depth, col: int) {
    x, y := fov_transform(c, depth, col)
    if x < 0 || y < 0 || x >= c.w || y >= c.h { return }
    if c.radius > 0 && depth * depth + col * col > c.radius * c.radius + c.radius { return }
    c.visible[y * c.w + x] = true
}

@(private="file")
fov_scan :: proc "contextless" (c: ^Fov_Ctx, depth: int, start, end: Fov_Slope) {
    if c.radius > 0 && depth > c.radius { return }
    start := start
    // columns: round_ties_up(depth * start) .. round_ties_down(depth * end)
    min_col := fov_floor_div(2 * depth * start.num + start.den, 2 * start.den)
    max_col := -fov_floor_div(-(2 * depth * end.num - end.den), 2 * end.den)
    have_prev, prev_wall := false, false
    for col in min_col ..= max_col {
        wall := fov_blocks(c, depth, col)
        // symmetric: the tile centre lies inside the sector
        sym := col * start.den >= depth * start.num && col * end.den <= depth * end.num
        if wall || sym { fov_reveal(c, depth, col) }
        if have_prev && prev_wall && !wall { start = {2 * col - 1, 2 * depth} }
        if have_prev && !prev_wall && wall { fov_scan(c, depth + 1, start, {2 * col - 1, 2 * depth}) }
        have_prev, prev_wall = true, wall
    }
    if have_prev && !prev_wall { fov_scan(c, depth + 1, start, end) }
}

// Marks every tile visible from (ox, oy) in `visible` (cleared first).
// radius <= 0: unlimited. Returns the number of visible tiles.
grid_fov_compute :: proc(opaque: []bool, w, h: int, ox, oy: int, radius: int, visible: []bool) -> int {
    assert(len(opaque) >= w * h && len(visible) >= w * h)
    for &v in visible[:w * h] { v = false }
    if ox < 0 || oy < 0 || ox >= w || oy >= h { return 0 }
    visible[oy * w + ox] = true
    c := Fov_Ctx{opaque = opaque, visible = visible, w = w, h = h, ox = ox, oy = oy, radius = radius}
    for q in 0 ..< 4 {
        c.quad = q
        fov_scan(&c, 1, {-1, 1}, {1, 1})
    }
    n := 0
    for v in visible[:w * h] { if v { n += 1 } }
    return n
}

// ---------------------------------------------------------------------------
// Turn scheduler
// ---------------------------------------------------------------------------

TURN_THRESHOLD :: 100

Turn_Actor :: struct {
    id:     u32,
    speed:  int, // energy per tick; 100 = one action per tick
    energy: int,
}

Turn_Scheduler :: struct {
    actors: [dynamic]Turn_Actor,
    ticks:  u64, // elapsed scheduler time
}

turn_add :: proc(s: ^Turn_Scheduler, id: u32, speed: int, energy := 0) {
    append(&s.actors, Turn_Actor{id = id, speed = speed, energy = energy})
}

turn_remove :: proc(s: ^Turn_Scheduler, id: u32) -> bool {
    for a, i in s.actors {
        if a.id == id { ordered_remove(&s.actors, i); return true }
    }
    return false
}

turn_destroy :: proc(s: ^Turn_Scheduler) {
    delete(s.actors)
    s^ = {}
}

// The next actor to act: the one with the most energy at or above the
// threshold (ties: earliest added). Advances time only as far as needed.
// ok = false when nobody can ever act (no actors, or all speeds <= 0).
turn_next :: proc(s: ^Turn_Scheduler) -> (id: u32, ok: bool) {
    for {
        best := -1
        for a, i in s.actors {
            if a.energy >= TURN_THRESHOLD && (best < 0 || a.energy > s.actors[best].energy) { best = i }
        }
        if best >= 0 { return s.actors[best].id, true }
        wait := -1
        for a in s.actors {
            if a.speed <= 0 { continue }
            need := (TURN_THRESHOLD - a.energy + a.speed - 1) / a.speed
            if wait < 0 || need < wait { wait = need }
        }
        if wait < 0 { return 0, false }
        wait = max(wait, 1)
        for &a in s.actors { if a.speed > 0 { a.energy += a.speed * wait } }
        s.ticks += u64(wait)
    }
}

// The actor spends energy on its action (default one full action).
turn_spend :: proc(s: ^Turn_Scheduler, id: u32, cost := TURN_THRESHOLD) {
    for &a in s.actors {
        if a.id == id { a.energy -= cost; return }
    }
}

// ---------------------------------------------------------------------------
// Fog of war (RTS / roguelike): per team, tiles are Unexplored, Explored
// (seen before: terrain remembered, units hidden) or Visible (seen now).
// Each update clears Visible to Explored, then unions the FOV of every unit.
// ---------------------------------------------------------------------------

Fog_State :: enum u8 { Unexplored, Explored, Visible }

Fog_Map :: struct {
    w, h:    int,
    state:   []Fog_State,
    scratch: []bool,
}

fog_init :: proc(f: ^Fog_Map, w, h: int) {
    f.w, f.h = w, h
    f.state = make([]Fog_State, w * h)
    f.scratch = make([]bool, w * h)
}

fog_destroy :: proc(f: ^Fog_Map) { delete(f.state); delete(f.scratch); f^ = {} }

fog_begin :: proc(f: ^Fog_Map) {
    for &s in f.state { if s == .Visible { s = .Explored } }
}

// Adds one viewer (a unit at tile x, y with a sight radius).
fog_reveal :: proc(f: ^Fog_Map, opaque: []bool, x, y, radius: int) {
    grid_fov_compute(opaque, f.w, f.h, x, y, radius, f.scratch)
    for v, i in f.scratch { if v { f.state[i] = .Visible } }
}

fog_at :: proc "contextless" (f: ^Fog_Map, x, y: int) -> Fog_State {
    if x < 0 || y < 0 || x >= f.w || y >= f.h { return .Unexplored }
    return f.state[y * f.w + x]
}
