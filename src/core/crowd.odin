package voidengine

// ============================================================================
// crowd — local avoidance for many agents on a plane (RTS units, MOBA creeps,
// townsfolk). Each step every agent picks a velocity from a fixed candidate
// set (its preferred velocity, 16 headings x 3 speeds, standing still) that
// minimises distance-to-preferred plus a penalty for the soonest predicted
// collision, using reciprocal velocity obstacles (each agent takes half the
// avoidance, so pairs do not oscillate). A final separation pass removes
// residual overlap. Deterministic: fixed candidate order, no randomness.
// Neighbour search is brute force within `neighbor_dist` below
// CROWD_GRID_AUTO agents (the original step, unchanged). From there on, or
// with use_grid, a uniform grid (spatial_grid.odin) finds the neighbours: each
// agent avoids its nearest max_neighbors within neighbor_dist (10 from
// crowd_init; ties by index), or every one of them with max_neighbors = 0
// (several times the cost in a dense mass, no better at keeping apart); the
// velocity choice runs in chunks on `jobs`
// when set (each agent only writes its own new velocity, so the result is
// the same with or without workers), and the separation pass walks grid
// pairs. Pathfind.odin flow fields give the goals; formation.odin gives
// slots; this only steers around other movers.
// ============================================================================

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:time"

CROWD_GRID_AUTO :: 256     // agents from which crowd_step uses the grid path
CROWD_GRID_SEPARATION_PASSES :: 2 // overlap removal sweeps on the grid path (dense masses)

Crowd_Agent :: struct {
    pos, vel, goal: [2]f32,
    radius:         f32,
    max_speed:      f32,
    arrived:        bool,
}

Crowd :: struct {
    agents:        [dynamic]Crowd_Agent,
    time_horizon:  f32, // seconds of look-ahead for collisions
    neighbor_dist: f32,
    arrive_dist:   f32,
    avoid_weight:  f32,
    side_bias:     f32, // preference for passing on the right while avoiding
    min_gap:       f32, // smallest centre distance minus radii seen (stats)
    // grid path (genre Phase 6)
    use_grid:      bool,         // the grid path below CROWD_GRID_AUTO agents too
    max_neighbors: int,          // nearest neighbours avoided on the grid path (0 = all within neighbor_dist; at most 64)
    jobs:          ^Job_System,  // the velocity choice in parallel chunks (nil = serial)
    grid:          Spatial_Grid,
    pair_checks:   int,          // neighbour distance tests in the last step (stats)
    step_ms:       f32,          // CPU time of the last step (stats)
    no_grid:       bool,         // always the brute-force step (comparisons, benches)
    parked_yield:  bool,         // grid path: walkers do not steer round parked agents, they shoulder through and the parked step back (formations, hordes)
}

crowd_init :: proc(c: ^Crowd) {
    c.time_horizon = 2.5
    c.neighbor_dist = 8
    c.arrive_dist = 0.25
    c.avoid_weight = 1.2
    c.side_bias = 0.3
    c.min_gap = max(f32)
    c.max_neighbors = 10 // grid path only (CROWD_GRID_AUTO agents and up, or use_grid)
}

crowd_destroy :: proc(c: ^Crowd) { delete(c.agents); spatial_grid_destroy(&c.grid); c^ = {} }

crowd_add :: proc(c: ^Crowd, pos, goal: [2]f32, radius: f32 = 0.4, max_speed: f32 = 1.5) -> int {
    append(&c.agents, Crowd_Agent{pos = pos, goal = goal, radius = radius, max_speed = max_speed})
    return len(c.agents) - 1
}

// Time until two discs touch along relative velocity v (inf if never).
@(private="file")
crowd_ttc :: proc "contextless" (p, v: [2]f32, r: f32) -> f32 {
    c := linalg.dot(p, p) - r * r
    if c < 0 { return 0 }
    a := linalg.dot(v, v)
    b := linalg.dot(p, v)
    if a < 1e-9 || b <= 0 { return math.INF_F32 }
    disc := b * b - a * c
    if disc <= 0 { return math.INF_F32 }
    return (b - math.sqrt(disc)) / a
}

crowd_step :: proc(c: ^Crowd, dt: f32) {
    t0 := time.tick_now()
    defer c.step_ms = f32(time.duration_milliseconds(time.tick_since(t0)))
    n := len(c.agents)
    if !c.no_grid && (c.use_grid || n >= CROWD_GRID_AUTO) { crowd_step_grid(c, dt); return }
    c.pair_checks = n * n
    new_vel := make([]([2]f32), n, context.temp_allocator)
    for &a, i in c.agents {
        to_goal := a.goal - a.pos
        d := linalg.length(to_goal)
        // hysteresis: parked agents only start again when pushed well off their goal
        if d < c.arrive_dist { a.arrived = true } else if d > 4 * c.arrive_dist { a.arrived = false }
        if a.arrived { new_vel[i] = {}; continue } // parked agents hold still; walkers go around them
        pref: [2]f32
        if d > 1e-6 {
            speed := min(a.max_speed, d / max(dt, 1e-3) * 0.5, a.max_speed * max(d, 0.3)) // ease in near the goal
            pref = to_goal / d * speed
        }
        best := pref
        best_cost := max(f32)
        // everyone prefers passing on the same side, which breaks the
        // symmetric head-on / circle deadlocks into a roundabout
        right: [2]f32
        if linalg.length2(pref) > 1e-9 { right = linalg.normalize([2]f32{pref.y, -pref.x}) }
        // candidates: preferred first (wins ties), then a fixed ring set, then stop
        for k in 0 ..< 1 + 16 * 3 + 1 {
            cand: [2]f32
            switch {
            case k == 0: cand = pref
            case k == 16 * 3 + 1: cand = {}
            case:
                j := k - 1
                ang := f32(j % 16) / 16 * math.TAU
                SPEEDS := [3]f32{1, 0.6, 0.3}
                s := a.max_speed * SPEEDS[j / 16]
                cand = {math.cos(ang) * s, math.sin(ang) * s}
            }
            t_min := math.INF_F32
            for b, bi in c.agents {
                if bi == i { continue }
                p := b.pos - a.pos
                if linalg.length2(p) > c.neighbor_dist * c.neighbor_dist { continue }
                // reciprocal: this agent takes half of the change from its current velocity
                rv := 2 * cand - a.vel - b.vel
                if b.arrived { rv = cand - b.vel } // parked agents do not dodge: take it all
                t_min = min(t_min, crowd_ttc(p, rv, a.radius + b.radius))
            }
            cost := linalg.length(cand - pref)
            if t_min < c.time_horizon {
                cost += c.avoid_weight * a.max_speed * (c.time_horizon - t_min) / max(t_min, 0.05)
                cost -= c.side_bias * linalg.dot(cand, right)
            }
            if cost < best_cost - 1e-5 { best_cost = cost; best = cand }
        }
        new_vel[i] = best
    }
    for &a, i in c.agents {
        a.vel = new_vel[i]
        a.pos += a.vel * dt
    }
    // separation: push overlapping pairs apart (half each)
    for i in 0 ..< n {
        for j in i + 1 ..< n {
            a, b := &c.agents[i], &c.agents[j]
            p := b.pos - a.pos
            d := linalg.length(p)
            r := a.radius + b.radius
            c.min_gap = min(c.min_gap, d - r)
            if d < r && d > 1e-6 {
                // half each; a parked agent is a wall, the walker takes all of it
                wa: f32 = b.arrived && !a.arrived ? 1 : (a.arrived && !b.arrived ? 0 : 0.5)
                push := p / d * (r - d)
                a.pos -= push * wa; b.pos += push * (1 - wa)
            }
        }
    }
}

crowd_all_arrived :: proc(c: ^Crowd) -> bool {
    for a in c.agents { if !a.arrived { return false } }
    return true
}

// The preferred velocity toward the goal (eases in near it); updates arrived.
@(private = "file")
crowd_pref :: proc(c: ^Crowd, a: ^Crowd_Agent, dt: f32) -> (pref: [2]f32) {
    to_goal := a.goal - a.pos
    d := linalg.length(to_goal)
    if d < c.arrive_dist { a.arrived = true } else if d > 4 * c.arrive_dist { a.arrived = false }
    if a.arrived || d <= 1e-6 { return }
    speed := min(a.max_speed, d / max(dt, 1e-3) * 0.5, a.max_speed * max(d, 0.3))
    return to_goal / d * speed
}

@(private = "file")
Crowd_Grid_Ctx :: struct {
    c:    ^Crowd,
    pts:  [][2]f32,
    pref: [][2]f32,
    out:  [][2]f32,
    k:    int,
    yield: bool,
    checks: []int, // per chunk
}

// The grid path of crowd_step (see the header).
@(private = "file")
crowd_step_grid :: proc(c: ^Crowd, dt: f32) {
    n := len(c.agents)
    if n == 0 { return }
    pts := make([][2]f32, n, context.temp_allocator)
    pref := make([][2]f32, n, context.temp_allocator)
    out := make([][2]f32, n, context.temp_allocator)
    max_r: f32
    for &a, i in c.agents {
        pts[i] = a.pos
        pref[i] = crowd_pref(c, &a, dt) // arrived flags first: every agent then reads the same ones
        max_r = max(max_r, a.radius)
    }
    spatial_grid_build(&c.grid, pts, max(c.neighbor_dist * 0.5, 1))
    GRAIN :: 256
    k := c.max_neighbors > 0 ? min(c.max_neighbors, 64) : 0
    checks := make([]int, (n + GRAIN - 1) / GRAIN, context.temp_allocator)
    ctx := Crowd_Grid_Ctx{c, pts, pref, out, k, c.parked_yield, checks}
    jobs_parallel_for(c.jobs, n, GRAIN, &ctx, proc(raw: rawptr, start, end: int) {
        x := (^Crowd_Grid_Ctx)(raw)
        c := x.c
        g := &c.grid
        nd2 := c.neighbor_dist * c.neighbor_dist
        nb: [64]i32
        nd: [64]f32
        all := make([dynamic]i32, 0, 256, runtime.heap_allocator()) // every neighbour (max_neighbors = 0)
        defer delete(all)
        checks := 0
        for i in start ..< end {
            a := &c.agents[i]
            if a.arrived { x.out[i] = {}; continue }
            // the k nearest within neighbor_dist (ties: lower index), insertion-sorted;
            // or all of them (the minimum time to collision does not depend on their order)
            cnt := 0
            clear(&all)
            x0, y0, x1, y1 := spatial_grid_span(g, x.pts[i], c.neighbor_dist)
            for y in y0 ..= y1 {
                for xx in x0 ..= x1 {
                    for j in spatial_grid_cell_items(g, y * g.w + xx) {
                        if int(j) == i { continue }
                        d := x.pts[j] - x.pts[i]
                        d2 := d.x * d.x + d.y * d.y
                        checks += 1
                        if d2 > nd2 { continue }
                        if x.k == 0 { append(&all, j); continue }
                        if cnt == x.k && (d2 > nd[cnt - 1] || (d2 == nd[cnt - 1] && j > nb[cnt - 1])) { continue }
                        at := cnt < x.k ? cnt : x.k - 1
                        for at > 0 && (nd[at - 1] > d2 || (nd[at - 1] == d2 && nb[at - 1] > j)) {
                            nd[at], nb[at] = nd[at - 1], nb[at - 1]
                            at -= 1
                        }
                        nd[at], nb[at] = d2, j
                        if cnt < x.k { cnt += 1 }
                    }
                }
            }
            pref := x.pref[i]
            best, best_cost := pref, max(f32)
            right: [2]f32
            if linalg.length2(pref) > 1e-9 { right = linalg.normalize([2]f32{pref.y, -pref.x}) }
            for kk in 0 ..< 1 + 16 * 3 + 1 {
                cand: [2]f32
                switch {
                case kk == 0: cand = pref
                case kk == 16 * 3 + 1: cand = {}
                case:
                    j := kk - 1
                    ang := f32(j % 16) / 16 * math.TAU
                    SPEEDS := [3]f32{1, 0.6, 0.3}
                    s := a.max_speed * SPEEDS[j / 16]
                    cand = {math.cos(ang) * s, math.sin(ang) * s}
                }
                t_min := math.INF_F32
                list := x.k == 0 ? all[:] : nb[:cnt]
                for jn in list {
                    b := &c.agents[jn]
                    p := x.pts[jn] - x.pts[i]
                    if b.arrived && x.yield { continue } // parked agents step aside (separation) instead of walling
                    rv := 2 * cand - a.vel - b.vel
                    if b.arrived { rv = cand - b.vel }
                    t_min = min(t_min, crowd_ttc(p, rv, a.radius + b.radius))
                }
                cost := linalg.length(cand - pref)
                if t_min < c.time_horizon {
                    cost += c.avoid_weight * a.max_speed * (c.time_horizon - t_min) / max(t_min, 0.05)
                    cost -= c.side_bias * linalg.dot(cand, right)
                }
                if cost < best_cost - 1e-5 { best_cost = cost; best = cand }
            }
            x.out[i] = best
        }
        x.checks[start / 256] = checks
    })
    c.pair_checks = 0
    for v in checks { c.pair_checks += v }
    for &a, i in c.agents {
        a.vel = out[i]
        a.pos += a.vel * dt
        pts[i] = a.pos
    }
    // separation over grid pairs (cells from the moved positions, distances
    // from the live ones as pushes happen), i ascending then j ascending
    SLACK :: f32(0.5)
    spatial_grid_build(&c.grid, pts, max(2 * max_r + SLACK, 0.5))
    g := &c.grid
    near := make([dynamic]i32, 0, 64, context.temp_allocator)
    for pass in 0 ..< CROWD_GRID_SEPARATION_PASSES do for i in 0 ..< n {
        a := &c.agents[i]
        clear(&near)
        x0, y0, x1, y1 := spatial_grid_span(g, pts[i], a.radius + max_r + SLACK)
        for y in y0 ..= y1 {
            for xx in x0 ..= x1 {
                for j in spatial_grid_cell_items(g, y * g.w + xx) { if int(j) > i { append(&near, j) } }
            }
        }
        crowd_sort_i32(near[:])
        for j in near {
            b := &c.agents[j]
            p := b.pos - a.pos
            d := linalg.length(p)
            r := a.radius + b.radius
            c.pair_checks += 1
            if d > r + SLACK { continue }
            if pass == CROWD_GRID_SEPARATION_PASSES - 1 { c.min_gap = min(c.min_gap, d - r) }
            if d < r && d > 1e-6 {
                // a parked agent is mostly a wall, but gives a little so a walker
                // squeezed between parked ones is not crushed into them
                wa: f32 = b.arrived && !a.arrived ? 0.8 : (a.arrived && !b.arrived ? 0.2 : 0.5)
                if c.parked_yield { wa = 0.5 }
                push := p / d * (r - d)
                a.pos -= push * wa; b.pos += push * (1 - wa)
            }
        }
    }
}

@(private = "file")
crowd_sort_i32 :: proc "contextless" (v: []i32) {
    for i in 1 ..< len(v) {
        x := v[i]
        j := i
        for j > 0 && v[j - 1] > x { v[j] = v[j - 1]; j -= 1 }
        v[j] = x
    }
}

// Mean speed of the agents (stats).
crowd_mean_speed :: proc(c: ^Crowd) -> f32 {
    if len(c.agents) == 0 { return 0 }
    s: f32
    for a in c.agents { s += linalg.length(a.vel) }
    return s / f32(len(c.agents))
}
