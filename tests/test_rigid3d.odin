package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(private="file")
cube :: proc(out: ^[dynamic]engine.R3D_Tri, lo, hi: [3]f32) {
    c := [8][3]f32{{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z},
                   {lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z}}
    faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {3, 7, 6, 2}, {0, 1, 5, 4}}
    for q in faces {
        append(out, engine.r3d_tri_make(c[q[0]], c[q[1]], c[q[2]], 1), engine.r3d_tri_make(c[q[0]], c[q[2]], c[q[3]], 1))
    }
}

@(private="file")
steps :: proc(bw: ^engine.R3D_Body_World, w: ^engine.R3D_Collision_World, secs: f32) {
    for _ in 0 ..< int(secs * 60) { engine.r3d_bodies_step(bw, w, 1.0 / 60) }
}

@(test)
test_rigid_ball_bounce_rest_roll :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    tris: [dynamic]engine.R3D_Tri
    cube(&tris, {-30, -1, -30}, {30, 0, 30})
    // a 20 deg ramp rising toward -x from x = 10
    ang := math.to_radians(f32(20))
    rise := math.tan(ang) * 12
    append(&tris, engine.r3d_tri_make({10, 0, -3}, {10, 0, 3}, {22, rise, 3}, 1), engine.r3d_tri_make({10, 0, -3}, {22, rise, 3}, {22, rise, -3}, 1))
    engine.r3d_world_add_mesh(&w, tris)

    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    // a dropped ball bounces lower each time, then rests on the floor and sleeps
    ball := engine.r3d_body_add(&bw, {0, 3, 0}, 0.2)
    bw.bodies[ball].restitution = 0.6
    peaks := make([dynamic]f32, context.temp_allocator)
    prev_vy: f32 = 0
    for _ in 0 ..< 600 {
        engine.r3d_bodies_step(&bw, &w, 1.0 / 60)
        b := bw.bodies[ball]
        if prev_vy > 0 && b.vel.y <= 0 { append(&peaks, b.pos.y) }
        prev_vy = b.vel.y
    }
    b := bw.bodies[ball]
    testing.expectf(t, len(peaks) >= 2 && peaks[0] < 3 && peaks[1] < peaks[0], "peaks %v", peaks[:])
    testing.expectf(t, abs(b.pos.y - 0.2) < 0.01 && b.sleeping, "rest y %v sleeping %v", b.pos.y, b.sleeping)
    // a ball released on the ramp rolls down (spinning) and out onto the flat
    r := engine.r3d_body_add(&bw, {20, rise * 10 / 12 + 0.5, 0}, 0.25)
    steps(&bw, &w, 1.0)
    rb := bw.bodies[r]
    testing.expectf(t, rb.vel.x < -1 && linalg.length(rb.ang_vel) > 1, "ramp vel %v spin %v", rb.vel, rb.ang_vel)
    // rolling: contact-point speed ~ 0 (v = w x r)
    slip := rb.vel + linalg.cross(rb.ang_vel, [3]f32{0, -0.25, 0} * math.cos(ang))
    testing.expectf(t, linalg.length(slip) < 0.35 * linalg.length(rb.vel), "slipping %v of %v", slip, rb.vel)
    steps(&bw, &w, 3)
    testing.expectf(t, bw.bodies[r].pos.x < 10 && bw.bodies[r].pos.y < 0.3, "ramp ball ended at %v", bw.bodies[r].pos)
}

@(test)
test_rigid_ball_collisions :: proc(t: ^testing.T) {
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    bw.gravity = {}
    // head-on, equal mass, elastic: velocities swap; momentum kept in any case
    a := engine.r3d_body_add(&bw, {-1, 0, 0}, 0.25, 1, {2, 0, 0})
    b := engine.r3d_body_add(&bw, {1, 0, 0}, 0.25, 1, {0, 0, 0})
    bw.bodies[a].restitution = 1; bw.bodies[b].restitution = 1
    steps(&bw, nil, 1.5)
    testing.expectf(t, abs(bw.bodies[a].vel.x) < 0.05 && abs(bw.bodies[b].vel.x - 2) < 0.05, "a %v b %v", bw.bodies[a].vel, bw.bodies[b].vel)
    // heavy vs light, inelastic: total momentum conserved
    clear(&bw.bodies)
    h := engine.r3d_body_add(&bw, {-1, 0, 0}, 0.3, 4, {1.5, 0, 0})
    l := engine.r3d_body_add(&bw, {1, 0.1, 0}, 0.2, 1, {-1, 0, 0})
    p0 := 4 * bw.bodies[h].vel + 1 * bw.bodies[l].vel
    steps(&bw, nil, 2)
    p1 := 4 * bw.bodies[h].vel + 1 * bw.bodies[l].vel
    testing.expectf(t, linalg.length(p1 - p0) < 0.02, "momentum %v -> %v", p0, p1)
    testing.expect(t, bw.bodies[l].vel.x > bw.bodies[h].vel.x - 1e-3) // they separated
}

@(test)
test_rigid_pile_settles_in_box :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    tris: [dynamic]engine.R3D_Tri
    cube(&tris, {-5, -1, -5}, {5, 0, 5})      // floor
    // four walls of a 3.6 m box, tall enough that the dropped balls cannot bounce out
    cube(&tris, {-3, 0, -3}, {-1.8, 16, 3})
    cube(&tris, {1.8, 0, -3}, {3, 16, 3})
    cube(&tris, {-3, 0, -3}, {3, 16, -1.8})
    cube(&tris, {-3, 0, 1.8}, {3, 16, 3})
    engine.r3d_world_add_mesh(&w, tris)
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    rng := engine.rng_make(77)
    for i in 0 ..< 24 {
        engine.r3d_body_add(&bw, {engine.rng_range_f(&rng, -1.2, 1.2), 1 + f32(i) * 0.5, engine.rng_range_f(&rng, -1.2, 1.2)},
            engine.rng_range_f(&rng, 0.2, 0.35), 1, {engine.rng_range_f(&rng, -2, 2), 0, engine.rng_range_f(&rng, -2, 2)})
    }
    steps(&bw, &w, 12)
    asleep, worst := 0, f32(0)
    for b, i in bw.bodies {
        testing.expectf(t, abs(b.pos.x) < 1.8 && abs(b.pos.z) < 1.8 && b.pos.y > 0, "ball %d escaped to %v", i, b.pos)
        if b.sleeping { asleep += 1 }
        for o, j in bw.bodies {
            if j <= i { continue }
            worst = max(worst, b.radius + o.radius - linalg.length(b.pos - o.pos))
        }
    }
    testing.expectf(t, worst < 0.05, "worst overlap %.3f m", worst)
    vmax: f32
    for b in bw.bodies { vmax = max(vmax, linalg.length(b.vel)) }
    testing.expectf(t, asleep >= 20, "only %d of 24 asleep (fastest %.3f m/s)", asleep, vmax)
}
