package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import "core:time"
import engine "../src/core"

// The grid query returns exactly the brute-force list (same order), and the
// nearest point matches too.
@(test)
test_spatial_grid_equals_brute :: proc(t: ^testing.T) {
    rng := engine.rng_make(11)
    pts := make([][2]f32, 3000)
    defer delete(pts)
    for &p in pts { p = {engine.rng_range_f(&rng, -60, 60), engine.rng_range_f(&rng, -40, 40)} }
    pts[5] = pts[6] // a duplicate
    g: engine.Spatial_Grid
    defer engine.spatial_grid_destroy(&g)
    engine.spatial_grid_build(&g, pts, 2.5)
    a, b: [dynamic]i32
    defer { delete(a); delete(b) }
    bad := 0
    for q in 0 ..< 300 {
        p := [2]f32{engine.rng_range_f(&rng, -70, 70), engine.rng_range_f(&rng, -50, 50)}
        if q % 3 == 0 { p = pts[q] }
        r := engine.rng_range_f(&rng, 0.1, 9)
        skip := q % 3 == 0 ? q : -1
        engine.spatial_grid_query(&g, pts, p, r, &a, skip)
        engine.spatial_query_brute(pts, p, r, &b, skip)
        if len(a) != len(b) { bad += 1; continue }
        for i in 0 ..< len(a) { if a[i] != b[i] { bad += 1; break } }
        // nearest
        best, bd := -1, r * r
        for x, i in pts {
            if i == skip { continue }
            d := x - p
            if d2 := d.x * d.x + d.y * d.y; d2 < bd { best, bd = i, d2 }
        }
        if engine.spatial_grid_nearest(&g, pts, p, r, skip) != best { bad += 1 }
    }
    testing.expect_value(t, bad, 0)
    testing.expect(t, g.checks < 300 * 3000 / 4, "the grid should test far fewer pairs than brute force")
}

@(private = "file")
two_blocks :: proc(c: ^engine.Crowd, n: int, lane: f32) {
    engine.crowd_init(c)
    side := int(math.sqrt(f32(n / 2)))
    for i in 0 ..< n {
        team := i % 2
        k := i / 2
        x, z := f32(k % side) * 1.1, f32(k / side) * 1.1
        sx: f32 = team == 0 ? -10 : 10
        lz: f32 = team == 0 ? -lane : lane
        p := [2]f32{sx + x - f32(side) * 0.55, lz + z - f32(side) * 0.55}
        engine.crowd_add(c, p, p + {team == 0 ? 20 : -20, 0}, 0.35, 1.6)
    }
}

@(private = "file")
crowd_left :: proc(c: ^engine.Crowd) -> (left: f32) {
    for ag in c.agents { left += linalg.length(ag.goal - ag.pos) }
    return
}

// The grid path: two blocks of 300 march past each other in separate lanes
// and stay apart; two blocks pushing through each other (crossing lanes)
// keep overlap under a tolerance, never jump further in a step than speed
// plus separation allows, end the same with and without workers and on a
// rerun (determinism).
@(test)
test_crowd_grid_determinism_and_overlap :: proc(t: ^testing.T) {
    DT :: f32(1.0 / 10)
    { // marching past: clean
        m: engine.Crowd
        two_blocks(&m, 600, 60)
        defer engine.crowd_destroy(&m)
        start := crowd_left(&m)
        for _ in 0 ..< 160 { engine.crowd_step(&m, DT) }
        testing.expectf(t, m.min_gap > -0.1, "marching: worst overlap %.3f m", -m.min_gap)
        testing.expectf(t, crowd_left(&m) < start * 0.05, "marching: %.0f of %.0f m left", crowd_left(&m), start)
    }
    a, c: engine.Crowd
    two_blocks(&a, 600, 4)
    two_blocks(&c, 600, 4)
    defer { engine.crowd_destroy(&a); engine.crowd_destroy(&c) }
    js: engine.Job_System
    engine.jobs_init(&js, 4)
    defer engine.jobs_destroy(&js)
    c.jobs = &js
    worst_jump: f32
    prev := make([][2]f32, 600)
    defer delete(prev)
    start := crowd_left(&a)
    for step in 0 ..< 160 {
        for ag, i in a.agents { prev[i] = ag.pos }
        engine.crowd_step(&a, DT)
        engine.crowd_step(&c, DT)
        if step > 2 { for ag, i in a.agents { worst_jump = max(worst_jump, linalg.length(ag.pos - prev[i])) } }
    }
    same_par := true
    for ag, i in a.agents { if ag.pos != c.agents[i].pos { same_par = false } }
    testing.expect(t, same_par, "parallel differs from serial")
    testing.expectf(t, a.min_gap > -0.4, "crossing: worst overlap %.3f m", -a.min_gap)
    testing.expectf(t, worst_jump < 1.6 * DT + 0.5, "an agent jumped %.3f m in one step", worst_jump)
    testing.expectf(t, crowd_left(&a) < start * 0.5, "crossing: %.0f of %.0f m left", crowd_left(&a), start)
    // a rerun is identical
    b: engine.Crowd
    two_blocks(&b, 600, 4)
    defer engine.crowd_destroy(&b)
    for _ in 0 ..< 160 { engine.crowd_step(&b, DT) }
    same := true
    for ag, i in b.agents { if ag.pos != a.agents[i].pos { same = false } }
    testing.expect(t, same, "rerun differs")
}

// Slot layouts: n slots, no two closer than most of the spacing, centred.
@(test)
test_formation_slots :: proc(t: ^testing.T) {
    for shape in engine.Formation_Shape {
        for n in ([]int{1, 2, 7, 30, 101}) {
            f: engine.Formation
            engine.formation_make(&f, shape, n, 1.2)
            testing.expect_value(t, len(f.local), n)
            close := 0
            mean: [2]f32
            for p, i in f.local {
                mean += p
                for q in f.local[i + 1:] { if linalg.length(p - q) < 1.2 * 0.85 { close += 1 } }
            }
            mean /= f32(n)
            testing.expectf(t, close == 0, "%v n=%d: %d slots too close", shape, n, close)
            testing.expectf(t, linalg.length(mean) < 1.2 * 2, "%v n=%d: off centre %v", shape, n, mean)
            engine.formation_destroy(&f)
        }
    }
    // facing: a line placed facing +x has its slots spread along z
    f: engine.Formation
    defer engine.formation_destroy(&f)
    engine.formation_make(&f, .Line, 10, 1, 10)
    engine.formation_place(&f, {5, 5}, math.PI / 2)
    for p in f.world { testing.expect(t, abs(p.x - 5) < 1e-4) }
}

// Assignment: no crossing paths from a scatter, units on their slots keep
// them, and a formation moved without turning keeps every unit's slot.
@(test)
test_formation_assign_stable :: proc(t: ^testing.T) {
    rng := engine.rng_make(3)
    for shape in engine.Formation_Shape {
        f: engine.Formation
        defer engine.formation_destroy(&f)
        N :: 48
        engine.formation_make(&f, shape, N, 1.3)
        engine.formation_place(&f, {20, 30}, 0.4)
        units: [N][2]f32
        for &u in units { u = {engine.rng_range_f(&rng, -10, 10), engine.rng_range_f(&rng, -10, 10)} }
        assign: [dynamic]int
        defer delete(assign)
        engine.formation_assign(&f, units[:], &assign)
        testing.expectf(t, engine.formation_crossings(&f, units[:], assign[:]) == 0, "%v: crossing paths", shape)
        seen: [N]bool
        for s in assign { testing.expect(t, !seen[s]); seen[s] = true }
        // walk everyone onto their slot: a reassignment keeps it
        first := make([]int, N, context.temp_allocator)
        copy(first, assign[:])
        for &u, i in units { u = f.world[assign[i]] }
        engine.formation_assign(&f, units[:], &assign)
        for s, i in assign { testing.expect(t, s == first[i]) }
        // move the formation 80 m forward without turning: same slots
        engine.formation_place(&f, {20 + 80 * math.sin(f32(0.4)), 30 + 80 * math.cos(f32(0.4))}, 0.4)
        engine.formation_assign(&f, units[:], &assign)
        moved := 0
        for s, i in assign { if s != first[i] { moved += 1 } }
        testing.expectf(t, moved == 0, "%v: %d units changed slot on a straight move", shape, moved)
    }
}

// A formation marches through the crowd step to a new place and facing,
// bends round a blocked area and ends on its slots with no crossing paths.
@(test)
test_formation_march :: proc(t: ^testing.T) {
    c: engine.Crowd
    engine.crowd_init(&c)
    c.use_grid = true
    c.parked_yield = true
    defer engine.crowd_destroy(&c)
    f: engine.Formation
    defer engine.formation_destroy(&f)
    N :: 60
    engine.formation_make(&f, .Box, N, 1.1)
    engine.formation_place(&f, {0, 0}, 0)
    for p in f.world { engine.crowd_add(&c, p, p, 0.35, 2) }
    blocked :: proc(user: rawptr, p: [2]f32) -> bool { return linalg.length(p - [2]f32{30, 2}) < 2 } // a rock
    engine.formation_place(&f, {30, 0}, math.PI / 2, nil, blocked)
    pos := make([][2]f32, N, context.temp_allocator)
    for a, i in c.agents { pos[i] = a.pos }
    assign: [dynamic]int
    defer delete(assign)
    engine.formation_assign(&f, pos, &assign)
    for &a, i in c.agents { a.goal = f.world[assign[i]] }
    for p in f.world { testing.expect(t, !blocked(nil, p)) }
    for _ in 0 ..< 60 * 30 {
        engine.crowd_step(&c, 1.0 / 30)
        if engine.crowd_all_arrived(&c) { break }
    }
    // parked units shouldered aside stay parked within the crowd's restart
    // distance (4 x arrive_dist = 1 m)
    far := 0
    for a in c.agents { if linalg.length(a.goal - a.pos) > 1.0 { far += 1 } }
    testing.expectf(t, far == 0, "%d units not on their slots", far)
    testing.expect_value(t, engine.formation_crossings(&f, pos, assign[:]), 0)
    testing.expectf(t, c.min_gap > -0.15, "worst overlap %.3f m", -c.min_gap)
}

// A large block (above the full 2-opt size) assigns fast and stays a valid
// one-to-one assignment: an exact block moved forward lands with no crossing
// paths, units on their slots keep them, and a jittered block ends with no
// more crossings than its rank-and-file match (swaps only shorten paths).
@(test)
test_formation_assign_large :: proc(t: ^testing.T) {
    f: engine.Formation
    defer engine.formation_destroy(&f)
    N :: 6000
    engine.formation_make(&f, .Box, N, 1.1, 120)
    for jitter in ([]f32{0, 0.3}) {
        engine.formation_place(&f, {-60, 0}, math.PI / 2)
        rng := engine.rng_make(9)
        units := make([][2]f32, N, context.temp_allocator)
        for p, i in f.world { units[i] = p + {engine.rng_range_f(&rng, -jitter, jitter), engine.rng_range_f(&rng, -jitter, jitter)} }
        engine.formation_place(&f, {0, 0}, math.PI / 2)
        assign: [dynamic]int
        defer delete(assign)
        engine.formation_assign(&f, units, &assign, 0)
        matched := engine.formation_crossings(&f, units, assign[:])
        t0 := time.tick_now()
        engine.formation_assign(&f, units, &assign)
        ms := time.duration_milliseconds(time.tick_since(t0))
        testing.expectf(t, ms < 2000, "assign took %.0f ms", ms)
        seen := make([]bool, N, context.temp_allocator)
        for s in assign { testing.expect(t, !seen[s]); seen[s] = true }
        crossings := engine.formation_crossings(&f, units, assign[:])
        if jitter == 0 { testing.expect_value(t, crossings, 0) }
        testing.expectf(t, crossings <= matched, "jitter %.1f: %d crossings after swaps, %d before", jitter, crossings, matched)
        // everyone on their slot: a reassignment keeps every slot
        first := make([]int, N, context.temp_allocator)
        copy(first, assign[:])
        for &u, i in units { u = f.world[assign[i]] }
        engine.formation_assign(&f, units, &assign)
        same := 0
        for s, i in assign { if s == first[i] { same += 1 } }
        testing.expect_value(t, same, N)
    }
}
