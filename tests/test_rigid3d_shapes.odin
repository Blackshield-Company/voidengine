package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(private="file")
slab :: proc(out: ^[dynamic]engine.R3D_Tri, lo, hi: [3]f32) {
    c := [8][3]f32{{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z},
                   {lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z}}
    faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {3, 7, 6, 2}, {0, 1, 5, 4}}
    for q in faces {
        append(out, engine.r3d_tri_make(c[q[0]], c[q[1]], c[q[2]], 1), engine.r3d_tri_make(c[q[0]], c[q[2]], c[q[3]], 1))
    }
}

// A 60 x 60 m floor (top at y = 0) built from a grid of triangles, as level meshes are.
@(private="file")
floor_world :: proc(w: ^engine.R3D_Collision_World, extra: []engine.R3D_Tri = nil) {
    tris: [dynamic]engine.R3D_Tri
    for x := f32(-30); x < 30; x += 5 {
        for z := f32(-30); z < 30; z += 5 {
            append(&tris, engine.r3d_tri_make({x, 0, z}, {x, 0, z + 5}, {x + 5, 0, z + 5}, 1),
                          engine.r3d_tri_make({x, 0, z}, {x + 5, 0, z + 5}, {x + 5, 0, z}, 1))
        }
    }
    append(&tris, ..extra)
    engine.r3d_world_add_mesh(w, tris)
}

@(private="file")
run :: proc(bw: ^engine.R3D_Body_World, w: ^engine.R3D_Collision_World, secs: f32) {
    for _ in 0 ..< int(secs * 60) { engine.r3d_bodies_step(bw, w, 1.0 / 60) }
}

@(private="file")
up_of :: proc(b: ^engine.R3D_Body) -> [3]f32 { return engine.r3d_quat_rotate(b.rot, {0, 1, 0}) }

// A dropped crate lands, settles flat on the floor at its half height and sleeps;
// one dropped on a corner tumbles onto a face.
@(test)
test_rigid_box_rest_and_tumble :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    floor_world(&w)
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    a := engine.r3d_body_add_box(&bw, {0, 2, 0}, {0.4, 0.3, 0.5}, 10)
    tilt := engine.r3d_quat_mul(engine.r3d_quat_axis_angle({1, 0, 0}, 0.7), engine.r3d_quat_axis_angle({0, 0, 1}, 0.5))
    b := engine.r3d_body_add_box(&bw, {4, 3, 0}, {0.5, 0.5, 0.5}, 10, rot = tilt)
    run(&bw, &w, 6)
    A, B := &bw.bodies[a], &bw.bodies[b]
    testing.expectf(t, abs(A.pos.y - 0.3) < 0.01 && A.sleeping, "crate y %v sleeping %v", A.pos.y, A.sleeping)
    testing.expectf(t, linalg.length(A.pos.xz) < 0.01, "crate drifted %v", A.pos.xz)
    // tumbled onto a face: one of its axes points up, its centre at half height
    q := B.rot
    best: f32 = 0
    for ax in ([3][3]f32{{1, 0, 0}, {0, 1, 0}, {0, 0, 1}}) { best = max(best, abs(engine.r3d_quat_rotate(q, ax).y)) }
    testing.expectf(t, best > 0.999 && abs(B.pos.y - 0.5) < 0.01 && B.sleeping, "tumbled box up %v y %v sleeping %v", best, B.pos.y, B.sleeping)
}

// Stacks stand: a tower of eight crates and a pyramid of ten stay put (no
// drift, no creep) and go to sleep.
@(test)
test_rigid_box_stacks :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    floor_world(&w)
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    H :: f32(0.25)
    tower: [8]int
    for i in 0 ..< 8 { tower[i] = engine.r3d_body_add_box(&bw, {0, H + f32(i) * 2 * H, 0}, {H, H, H}, 5) }
    pyr: [dynamic]int
    defer delete(pyr)
    for row in 0 ..< 4 {
        for k in 0 ..< 4 - row {
            x := 3 + f32(k) * 2.02 * H + f32(row) * 1.01 * H
            append(&pyr, engine.r3d_body_add_box(&bw, {x, H + f32(row) * 2 * H, 0}, {H, H, H}, 5))
        }
    }
    run(&bw, &w, 10)
    top := &bw.bodies[tower[7]]
    testing.expectf(t, linalg.length(top.pos.xz) < 0.01 && abs(top.pos.y - 15 * H) < 0.02, "tower top at %v", top.pos)
    asleep := 0
    for i in tower { if bw.bodies[i].sleeping { asleep += 1 } }
    for i in pyr { if bw.bodies[i].sleeping { asleep += 1 } }
    testing.expectf(t, asleep == 18, "%d of 18 asleep", asleep)
    apex := &bw.bodies[pyr[len(pyr) - 1]]
    testing.expectf(t, abs(apex.pos.x - (3 + 3 * 1.01 * H)) < 0.01 && abs(apex.pos.y - 7 * H) < 0.02, "pyramid apex at %v", apex.pos)
}

// Capsules: a log dropped at an angle comes to rest lying down; logs stacked
// side by side on two others hold; a capsule rolls down a ramp.
@(test)
test_rigid_capsules :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    ang := math.to_radians(f32(15))
    rise := math.tan(ang) * 8
    ramp := []engine.R3D_Tri{
        engine.r3d_tri_make({10, 0, -2}, {10, 0, 2}, {18, rise, 2}, 1),
        engine.r3d_tri_make({10, 0, -2}, {18, rise, 2}, {18, rise, -2}, 1),
    }
    floor_world(&w, ramp)
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    R :: f32(0.15)
    lying := engine.r3d_quat_axis_angle({1, 0, 0}, math.PI / 2) // along z
    log := engine.r3d_body_add_capsule(&bw, {-4, 2, 0}, R, 0.8, 20, rot = engine.r3d_quat_axis_angle({0, 0, 1}, 0.6))
    l1 := engine.r3d_body_add_capsule(&bw, {0, R, -0.16}, R, 0.8, 20, rot = engine.r3d_quat_axis_angle({0, 0, 1}, math.PI / 2))
    l2 := engine.r3d_body_add_capsule(&bw, {0, R, 0.16}, R, 0.8, 20, rot = engine.r3d_quat_axis_angle({0, 0, 1}, math.PI / 2))
    l3 := engine.r3d_body_add_capsule(&bw, {0, R + 2 * R * 0.87, 0}, R, 0.8, 20, rot = engine.r3d_quat_axis_angle({0, 0, 1}, math.PI / 2))
    roll := engine.r3d_body_add_capsule(&bw, {16, rise * 6 / 8 + R + 0.05, 0}, R, 0.6, 10, rot = lying)
    run(&bw, &w, 1)
    rv := bw.bodies[roll].vel
    testing.expectf(t, rv.x < -0.5 && linalg.length(bw.bodies[roll].ang_vel) > 1, "ramp capsule vel %v spin %v", rv, bw.bodies[roll].ang_vel)
    run(&bw, &w, 7)
    L := &bw.bodies[log]
    testing.expectf(t, abs(L.pos.y - R) < 0.01 && abs(up_of(L).y) < 0.02 && L.sleeping, "log y %v axis %v sleeping %v", L.pos.y, up_of(L), L.sleeping)
    top := &bw.bodies[l3]
    testing.expectf(t, top.pos.y > R + 2 * R * 0.8 && abs(top.pos.z) < 0.03, "log pile top at %v", top.pos)
    testing.expect(t, bw.bodies[l1].sleeping && bw.bodies[l2].sleeping && top.sleeping)
    testing.expectf(t, bw.bodies[roll].pos.x < 10, "ramp capsule stopped at %v", bw.bodies[roll].pos)
}

// Friction: a crate holds on a 20 degree slope (tan 20 < 0.6) and slides on 40.
@(test)
test_rigid_box_friction_slopes :: proc(t: ^testing.T) {
    for deg, i in ([2]f32{20, 40}) {
        w: engine.R3D_Collision_World
        defer engine.r3d_world_destroy(&w)
        a := math.to_radians(deg)
        n := [3]f32{-math.sin(a), math.cos(a), 0}
        // a 20 m slope through the origin, rising toward -x
        d := [3]f32{math.cos(a), math.sin(a), 0}
        p0, p1 := -d * 10, d * 10
        tris: [dynamic]engine.R3D_Tri
        append(&tris, engine.r3d_tri_make(p0 + {0, 0, -3}, p0 + {0, 0, 3}, p1 + {0, 0, 3}, 1),
            engine.r3d_tri_make(p0 + {0, 0, -3}, p1 + {0, 0, 3}, p1 + {0, 0, -3}, 1))
        if linalg.dot(tris[0].n, n) < 0 { tris[0] = engine.r3d_tri_make(p0 + {0, 0, -3}, p1 + {0, 0, 3}, p0 + {0, 0, 3}, 1); tris[1] = engine.r3d_tri_make(p0 + {0, 0, -3}, p1 + {0, 0, -3}, p1 + {0, 0, 3}, 1) }
        engine.r3d_world_add_mesh(&w, tris)
        bw: engine.R3D_Body_World
        engine.r3d_bodies_init(&bw)
        defer engine.r3d_bodies_destroy(&bw)
        b := engine.r3d_body_add_box(&bw, n * 0.3 + {0, 0.005, 0}, {0.3, 0.3, 0.3}, 8, rot = engine.r3d_quat_axis_angle({0, 0, 1}, a))
        start := bw.bodies[b].pos
        run(&bw, &w, 2)
        moved := linalg.length(bw.bodies[b].pos - start)
        if i == 0 { testing.expectf(t, moved < 0.02, "crate slid %v m on %v deg", moved, deg) }
        if i == 1 { testing.expectf(t, moved > 2 && abs(up_of(&bw.bodies[b]).y - math.cos(a)) < 0.02, "crate on %v deg moved %v m, up %v", deg, moved, up_of(&bw.bodies[b])) }
    }
}

// A thrown ball knocks the top crate off a stack; a crate thrown hard at a
// thin wall (two triangles) does not pass through; the same scene run twice
// ends bit for bit the same.
@(test)
test_rigid_shapes_impact_tunnel_determinism :: proc(t: ^testing.T) {
    scene :: proc(bw: ^engine.R3D_Body_World, w: ^engine.R3D_Collision_World) -> (top, ball, crate: int) {
        wall := []engine.R3D_Tri{
            engine.r3d_tri_make({10, 0, -2}, {10, 3, 2}, {10, 3, -2}, 1),
            engine.r3d_tri_make({10, 0, -2}, {10, 0, 2}, {10, 3, 2}, 1),
        }
        floor_world(w, wall)
        engine.r3d_bodies_init(bw)
        for i in 0 ..< 3 { top = engine.r3d_body_add_box(bw, {0, 0.25 + f32(i) * 0.5, 0}, {0.25, 0.25, 0.25}, 4) }
        ball = engine.r3d_body_add(bw, {-3, 1.25, 0}, 0.15, 2, vel = {9, 1.2, 0})
        crate = engine.r3d_body_add_box(bw, {7, 0.31, 0}, {0.3, 0.3, 0.3}, 5, vel = {40, 0, 0})
        return
    }
    w1, w2: engine.R3D_Collision_World
    defer { engine.r3d_world_destroy(&w1); engine.r3d_world_destroy(&w2) }
    b1, b2: engine.R3D_Body_World
    defer { engine.r3d_bodies_destroy(&b1); engine.r3d_bodies_destroy(&b2) }
    top, ball, crate := scene(&b1, &w1)
    scene(&b2, &w2)
    run(&b1, &w1, 3)
    run(&b2, &w2, 3)
    T := &b1.bodies[top]
    testing.expectf(t, T.pos.x > 0.6 && T.pos.y < 0.3, "top crate at %v (ball at %v)", T.pos, b1.bodies[ball].pos)
    testing.expectf(t, b1.bodies[crate].pos.x < 10, "crate went through the wall: %v", b1.bodies[crate].pos)
    for b, i in b1.bodies {
        o := b2.bodies[i]
        testing.expectf(t, b.pos == o.pos && b.rot == o.rot && b.vel == o.vel, "body %d differs: %v vs %v", i, b.pos, o.pos)
        testing.expectf(t, b.pos.y > -0.01, "body %d under the floor: %v", i, b.pos)
    }
}
