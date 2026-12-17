package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(private="file")
floor_world :: proc(w: ^engine.P2D_World) -> int {
    engine.p2d_world_init(w)
    return engine.p2d_add_box(w, {0, 520}, {800, 20}, mass = 0) // top surface at y = 500
}

@(private="file")
run :: proc(w: ^engine.P2D_World, secs: f32, hz: f32 = 60) {
    for _ in 0 ..< int(secs * hz) { engine.p2d_step(w, 1 / hz) }
}

@(test)
test_p2d_polygon_mass :: proc(t: ^testing.T) {
    w: engine.P2D_World
    engine.p2d_world_init(&w)
    defer engine.p2d_world_destroy(&w)
    // a box: inertia m (w^2 + h^2) / 12, centred
    b := engine.p2d_add_box(&w, {100, 100}, {30, 10}, mass = 2)
    testing.expect(t, abs(w.bodies[b].inertia - 2 * (60 * 60 + 20 * 20) / 12.0) < 0.5)
    testing.expect_value(t, w.bodies[b].pos, [2]f32{100, 100})
    // a right triangle (0,0) (30,0) (0,30) placed at (10, 10): centroid at +10 +10; points in any order
    pts := [?][2]f32{{30, 0}, {0, 30}, {0, 0}}
    tri := engine.p2d_add_polygon(&w, {10, 10}, pts[:], mass = 1)
    testing.expect(t, abs(w.bodies[tri].pos.x - 20) < 1e-3 && abs(w.bodies[tri].pos.y - 20) < 1e-3)
    testing.expect_value(t, w.bodies[tri].poly.count, 3)
    // normals point out: every vertex of the polygon is behind every face
    p := &w.bodies[tri].poly
    for i in 0 ..< p.count { for k in 0 ..< p.count { testing.expect(t, engine.p2d_dot(p.normals[i], p.verts[k] - p.verts[i]) <= 1e-4) } }
    // a hull of many points keeps only the corners; too many corners fails
    sq := [?][2]f32{{0, 0}, {10, 0}, {5, 0}, {10, 10}, {0, 10}, {5, 5}}
    s := engine.p2d_add_polygon(&w, {}, sq[:])
    testing.expect_value(t, w.bodies[s].poly.count, 4)
    circle12: [12][2]f32
    for i in 0 ..< 12 { a := f32(i) / 12 * math.TAU; circle12[i] = {math.cos(a) * 20, math.sin(a) * 20} }
    testing.expect_value(t, engine.p2d_add_polygon(&w, {}, circle12[:]), -1)
}

@(test)
test_p2d_stack_stability :: proc(t: ^testing.T) {
    w: engine.P2D_World
    floor_world(&w)
    defer engine.p2d_world_destroy(&w)
    N :: 10
    boxes: [N]int
    for i in 0 ..< N { boxes[i] = engine.p2d_add_box(&w, {0, 500 - 20 - f32(i) * 40}, {20, 20}) }
    run(&w, 10)
    top := &w.bodies[boxes[N - 1]]
    testing.expectf(t, abs(top.pos.x) < 1.5, "top box drifted %.2f px", top.pos.x)
    testing.expectf(t, abs(top.pos.y - (500 - 20 - (N - 1) * 40)) < 2, "top box sank to %.2f", top.pos.y)
    asleep := 0
    for i in boxes { if w.bodies[i].asleep { asleep += 1 } }
    testing.expect_value(t, asleep, N)
    // a pyramid of 15 also stands and sleeps
    p: engine.P2D_World
    floor_world(&p)
    defer engine.p2d_world_destroy(&p)
    first := len(p.bodies)
    for row in 0 ..< 5 { for k in 0 ..< 5 - row { engine.p2d_add_box(&p, {f32(k) * 42 - f32(4 - row) * 21, 480 - f32(row) * 40}, {20, 20}) } }
    run(&p, 8)
    for i in first ..< len(p.bodies) { testing.expect(t, p.bodies[i].asleep && abs(p.bodies[i].angle) < 0.02) }
    // a touch wakes the island
    ball := engine.p2d_add_circle(&p, {0, 200}, 10, mass = 5)
    _ = ball
    run(&p, 1)
    awake := 0
    for i in first ..< len(p.bodies) - 1 { if !p.bodies[i].asleep { awake += 1 } }
    testing.expect(t, awake > 0)
}

@(test)
test_p2d_pendulum_period :: proc(t: ^testing.T) {
    for kind in 0 ..< 2 {
        w: engine.P2D_World
        engine.p2d_world_init(&w)
        L :: f32(200)
        a0 :: f32(0.1)
        pivot := [2]f32{0, 0}
        bob := engine.p2d_add_circle(&w, pivot + {L * math.sin(a0), L * math.cos(a0)}, 4, mass = 1)
        if kind == 0 { engine.p2d_joint_revolute(&w, bob, -1, pivot) } else { engine.p2d_joint_distance(&w, bob, -1, w.bodies[bob].pos, pivot) }
        w.sleep_time = 1e9
        // period from successive crossings of the vertical going the same way
        hz :: f32(240)
        crossings: [dynamic]f32
        defer delete(crossings)
        prev := w.bodies[bob].pos.x
        for i in 0 ..< int(12 * hz) {
            engine.p2d_step(&w, 1 / hz)
            x := w.bodies[bob].pos.x
            if prev > 0 && x <= 0 { append(&crossings, (f32(i) + prev / (prev - x)) / hz) }
            prev = x
        }
        testing.expect(t, len(crossings) >= 3)
        period := (crossings[len(crossings) - 1] - crossings[0]) / f32(len(crossings) - 1)
        I := 0.5 * 4 * 4 + L * L // the bob's own turn (revolute: it turns with the rod)
        if kind == 1 { I = L * L } // a distance joint lets the bob keep its own spin
        want := 2 * math.PI * math.sqrt(I / (980 * L))
        testing.expectf(t, abs(period - want) / want < 0.01, "kind %d: period %.4f s, want %.4f s", kind, period, want)
        // the amplitude holds (no energy pumped in or bled out to speak of)
        testing.expect(t, abs(w.bodies[bob].pos.y - pivot.y) <= L + 0.5)
        engine.p2d_world_destroy(&w)
    }
}

@(test)
test_p2d_restitution_and_friction :: proc(t: ^testing.T) {
    for e in ([]f32{0, 0.5, 0.8}) {
        w: engine.P2D_World
        floor_world(&w)
        ball := engine.p2d_add_circle(&w, {0, 200}, 10)
        w.bodies[ball].restitution = e
        // fall 290 px to the floor, then the top of the first bounce
        drop := f32(500 - 10 - 200)
        top := f32(1e9)
        bounced := false
        for _ in 0 ..< 60 * 3 {
            engine.p2d_step(&w, 1.0 / 60)
            b := &w.bodies[ball]
            if b.vel.y < 0 { bounced = true }
            if bounced && b.vel.y >= 0 && top == 1e9 { top = b.pos.y }
        }
        if e == 0 {
            testing.expect(t, abs(w.bodies[ball].pos.y - 490) < 1)
        } else {
            h := 490 - top
            testing.expectf(t, abs(h / drop - e * e) < 0.04, "e %.1f: bounce %.1f of %.1f px (ratio %.3f, want %.3f)", e, h, drop, h / drop, e * e)
        }
        engine.p2d_world_destroy(&w)
    }
    // friction on a 20 degree ramp: mu 0.6 holds a box (tan 20 = 0.36), mu 0.1 slides
    for mu in ([]f32{0.6, 0.1}) {
        w: engine.P2D_World
        engine.p2d_world_init(&w)
        a := math.to_radians(f32(20))
        engine.p2d_add_box(&w, {0, 0}, {400, 10}, mass = 0, angle = a)
        n := [2]f32{math.sin(a), -math.cos(a)} // the ramp's top face normal (y down)
        box := engine.p2d_add_box(&w, n * 30, {20, 20}, angle = a)
        w.bodies[box].friction = mu
        w.bodies[0].friction = mu
        start := w.bodies[box].pos
        run(&w, 2)
        moved := engine.p2d_len(w.bodies[box].pos - start)
        if mu > 0.5 { testing.expectf(t, moved < 2, "mu %.1f moved %.1f", mu, moved) } else { testing.expectf(t, moved > 100, "mu %.1f moved %.1f", mu, moved) }
        engine.p2d_world_destroy(&w)
    }
}

@(test)
test_p2d_joints :: proc(t: ^testing.T) {
    w: engine.P2D_World
    floor_world(&w)
    defer engine.p2d_world_destroy(&w)
    w.sleep_time = 1e9
    // a plank pinned at its left end, limited to +-0.4 rad: gravity swings it down to the limit
    plank := engine.p2d_add_box(&w, {-300, 100}, {60, 6})
    pin := engine.p2d_joint_revolute(&w, plank, -1, {-360, 100})
    engine.p2d_joint_limits(&w, pin, -0.4, 0.4)
    // a wheel on a motor at 3 rad/s
    wheel := engine.p2d_add_circle(&w, {0, 100}, 20)
    w.bodies[wheel].gravity_scale = 0
    motor := engine.p2d_joint_revolute(&w, wheel, -1, {0, 100})
    engine.p2d_joint_motor(&w, motor, 3, 1e7)
    // a box on a vertical slider limited to 0..80 px below the anchor
    slider := engine.p2d_add_box(&w, {300, 100}, {15, 15})
    pj := engine.p2d_joint_prismatic(&w, slider, -1, {300, 100}, {0, 1})
    engine.p2d_joint_limits(&w, pj, 0, 80)
    // two boxes welded, hanging from a rope 100 px long
    wa := engine.p2d_add_box(&w, {150, 150}, {10, 10})
    wb := engine.p2d_add_box(&w, {170, 150}, {10, 10})
    engine.p2d_joint_weld(&w, wa, wb, {160, 150})
    rope := engine.p2d_joint_distance(&w, wa, -1, {150, 150}, {150, 60}, rope = true)
    max_rope: f32
    max_angle: f32
    for _ in 0 ..< 60 * 4 {
        engine.p2d_step(&w, 1.0 / 60)
        max_angle = max(max_angle, engine.p2d_joint_value(&w, pin))
        max_rope = max(max_rope, engine.p2d_joint_value(&w, rope))
    }
    testing.expectf(t, max_angle < 0.43, "limit passed: %.3f", max_angle)
    testing.expectf(t, abs(engine.p2d_joint_value(&w, pin) - 0.4) < 0.02, "plank at %.3f", engine.p2d_joint_value(&w, pin))
    testing.expectf(t, abs(w.bodies[wheel].ang_vel - 3) < 0.05, "motor %.3f", w.bodies[wheel].ang_vel)
    off := engine.p2d_joint_value(&w, pj)
    testing.expectf(t, abs(off - 80) < 1.5, "slider at %.2f", off)
    testing.expect(t, abs(w.bodies[slider].pos.x - 300) < 0.5 && abs(w.bodies[slider].angle) < 0.01)
    testing.expectf(t, max_rope < 101.5, "rope stretched to %.2f", max_rope)
    d := w.bodies[wb].pos - w.bodies[wa].pos
    testing.expectf(t, abs(engine.p2d_len(d) - 20) < 0.5 && abs(w.bodies[wa].angle - w.bodies[wb].angle) < 0.02, "weld %.2f px", engine.p2d_len(d))
    // the slider's motor pulls it back up to the top limit
    engine.p2d_joint_motor(&w, pj, -100, 1e6)
    run(&w, 2)
    testing.expectf(t, abs(engine.p2d_joint_value(&w, pj)) < 1.5, "slider motor %.2f", engine.p2d_joint_value(&w, pj))
}

@(test)
test_p2d_triggers_and_queries :: proc(t: ^testing.T) {
    w: engine.P2D_World
    floor_world(&w)
    defer engine.p2d_world_destroy(&w)
    zone := engine.p2d_add_box(&w, {0, 300}, {50, 30}, mass = 0)
    w.bodies[zone].sensor = true
    a := engine.p2d_add_circle(&w, {-20, 100}, 8)
    b := engine.p2d_add_circle(&w, {20, 150}, 8)
    enters, stays, exits: [dynamic]i32
    defer { delete(enters); delete(stays); delete(exits) }
    for _ in 0 ..< 60 * 3 {
        engine.p2d_step(&w, 1.0 / 60)
        last := [2]i32{-1, -1}
        for ev in w.events {
            testing.expect_value(t, ev.sensor, i32(zone))
            key := [2]i32{ev.sensor, ev.body}
            testing.expect(t, key[0] > last[0] || key[0] == last[0] && key[1] > last[1]) // sorted
            last = key
            switch ev.kind {
            case .Enter: append(&enters, ev.body)
            case .Stay: append(&stays, ev.body)
            case .Exit: append(&exits, ev.body)
            }
        }
    }
    testing.expect(t, len(enters) == 2 && len(exits) == 2 && len(stays) > 2)
    testing.expect_value(t, enters[0], i32(b)) // b is lower: it arrives first
    testing.expect_value(t, exits[0], i32(b))
    // the sensor never pushed them: both lie on the floor
    testing.expect(t, abs(w.bodies[a].pos.y - 492) < 1 && abs(w.bodies[b].pos.y - 492) < 1)
    // ray casts: the floor from above, a circle, a segment; the sensor is skipped
    hit := engine.p2d_raycast(&w, {-200, 0}, {0, 1}, 1000)
    testing.expect(t, hit.hit && hit.body == 0 && abs(hit.t - 500) < 1e-3 && abs(hit.normal.y + 1) < 1e-4)
    hit = engine.p2d_raycast(&w, {-200, 492}, {1, 0}, 1000)
    testing.expect(t, hit.hit && hit.body == a && abs(hit.point.x - (w.bodies[a].pos.x - 8)) < 0.01)
    seg := engine.p2d_add_segment(&w, {500, 0}, {500, 400})
    hit = engine.p2d_raycast(&w, {400, 100}, {1, 0}, 1000)
    testing.expect(t, hit.hit && hit.body == seg && abs(hit.t - 100) < 1e-3 && abs(hit.normal.x + 1) < 1e-4)
    testing.expect(t, engine.p2d_raycast(&w, {400, 100}, {1, 0}, 100).hit, "a hit exactly at max_dist counts")
    testing.expect(t, !engine.p2d_raycast(&w, {400, 100}, {1, 0}, 50).hit)
    // point query
    out: [4]int
    testing.expect_value(t, engine.p2d_query_point(&w, w.bodies[a].pos, out[:]), 1)
}

@(test)
test_p2d_grid_and_one_way :: proc(t: ^testing.T) {
    rows := [?]string{
        "..........",
        "..........",
        "....===...",
        "..........",
        "#........#",
        "##########",
    }
    g := engine.collision_grid_from_strings(rows[:], 32)
    defer engine.collision_grid_destroy(&g)
    w: engine.P2D_World
    engine.p2d_world_init(&w)
    defer engine.p2d_world_destroy(&w)
    n := engine.p2d_add_grid(&w, &g)
    testing.expect(t, n <= 6) // the floor and walls merge into few boxes; three one-way pieces
    // dropped from above, a ball lands on the one-way platform (top at y = 64)
    top := engine.p2d_add_circle(&w, {4.5 * 32, 10}, 8)
    // thrown up from below, another passes up through it, then lands on it from above
    up := engine.p2d_add_circle(&w, {6.5 * 32, 140}, 8)
    w.bodies[up].vel = {0, -700}
    peak := f32(1e9)
    for _ in 0 ..< 60 * 3 {
        engine.p2d_step(&w, 1.0 / 60)
        peak = min(peak, w.bodies[up].pos.y)
    }
    testing.expectf(t, abs(w.bodies[top].pos.y - (64 - 8)) < 1, "landed at %.2f", w.bodies[top].pos.y)
    testing.expect(t, peak < 64 - 20) // it went through, well up past the platform
    testing.expectf(t, abs(w.bodies[up].pos.y - (64 - 8)) < 1, "came down to %.2f", w.bodies[up].pos.y)
}

@(test)
test_p2d_determinism :: proc(t: ^testing.T) {
    build :: proc(w: ^engine.P2D_World) {
        floor_world(w)
        for i in 0 ..< 24 {
            x := f32(i % 6) * 37 - 100
            y := 400 - f32(i / 6) * 45
            switch i % 3 {
            case 0: engine.p2d_add_box(w, {x, y}, {15, 12}, angle = f32(i) * 0.1)
            case 1: engine.p2d_add_circle(w, {x, y}, 13)
            case: pts := [?][2]f32{{0, -16}, {14, 8}, {-14, 8}}; engine.p2d_add_polygon(w, {x, y}, pts[:])
            }
        }
        b := engine.p2d_add_box(w, {-300, 100}, {50, 5})
        engine.p2d_joint_revolute(w, b, -1, {-300, 100})
    }
    a, b: engine.P2D_World
    build(&a); build(&b)
    defer { engine.p2d_world_destroy(&a); engine.p2d_world_destroy(&b) }
    run(&a, 2); run(&b, 2)
    testing.expect_value(t, engine.p2d_hash(&a), engine.p2d_hash(&b))
    c := engine.p2d_world_clone(&a)
    defer engine.p2d_world_destroy(&c)
    run(&a, 2); run(&c, 2)
    testing.expect_value(t, engine.p2d_hash(&a), engine.p2d_hash(&c))
    // nothing fell through the floor or flew away
    for &body, i in a.bodies { if body.kind == .Dynamic do testing.expectf(t, body.pos.y < 505 && abs(body.pos.x) < 800, "body %d at %v", i, body.pos) }
}
