package voidengine

// ============================================================================
// crowd — local avoidance for many agents on a plane (RTS units, MOBA creeps,
// townsfolk). Each step every agent picks a velocity from a fixed candidate
// set (its preferred velocity, 16 headings x 3 speeds, standing still) that
// minimises distance-to-preferred plus a penalty for the soonest predicted
// collision, using reciprocal velocity obstacles (each agent takes half the
// avoidance, so pairs do not oscillate). A final separation pass removes
// residual overlap. Deterministic: fixed candidate order, no randomness.
// Neighbour search is brute force within `neighbor_dist`; pair it with a
// spatial grid above a few hundred agents (pathfind.odin flow fields give the
// goals; this only steers around other movers).
// ============================================================================

import "core:math"
import "core:math/linalg"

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
}

crowd_init :: proc(c: ^Crowd) {
    c.time_horizon = 2.5
    c.neighbor_dist = 8
    c.arrive_dist = 0.25
    c.avoid_weight = 1.2
    c.side_bias = 0.3
    c.min_gap = max(f32)
}

crowd_destroy :: proc(c: ^Crowd) { delete(c.agents); c^ = {} }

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
    n := len(c.agents)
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
