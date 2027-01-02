package voidengine_test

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

@(test)
test_projectile_aim_and_hit :: proc(t: ^testing.T) {
    // both arcs from the solver land on a target sphere 40 m away and 3 m up
    origin := [3]f32{0, 1.5, 0}
    target := [3]f32{24, 4.5, 32}
    low, high, ok := engine.r3d_ballistic_aim(origin, target, 30, 9.8)
    testing.expect(t, ok)
    testing.expect(t, high.y > low.y)
    tg := []engine.R3D_Hit_Target{{center = target, radius = 0.5}}
    for dir in ([][3]f32{low, high}) {
        p := engine.r3d_projectile_make(origin, dir * 30)
        res: engine.R3D_Projectile_Hit
        for _ in 0 ..< 600 { res = engine.r3d_projectile_step(&p, nil, 1.0 / 60, tg); if res.hit { break } }
        testing.expectf(t, res.hit && res.target == 0, "arc %v missed (ends at %v)", dir, p.pos)
    }
    _, _, far := engine.r3d_ballistic_aim(origin, {500, 0, 0}, 30, 9.8) // max range ~92 m
    testing.expect(t, !far)
}

@(test)
test_projectile_world :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    tris: [dynamic]engine.R3D_Tri
    slab(&tris, {-50, -1, -50}, {50, 0, 50})  // ground
    slab(&tris, {10, 0, -5}, {11, 4, 5})      // a wall
    engine.r3d_world_add_mesh(&w, tris)
    // an arrow (ray) into the wall stops on its face
    a := engine.r3d_projectile_make({0, 1.5, 0}, {40, 0, 0})
    res: engine.R3D_Projectile_Hit
    for _ in 0 ..< 120 { res = engine.r3d_projectile_step(&a, &w, 1.0 / 60); if res.hit { break } }
    testing.expect(t, res.hit && res.target == -1 && !a.alive)
    testing.expectf(t, abs(res.point.x - 10) < 0.05 && res.normal.x < -0.9, "arrow at %v n %v", res.point, res.normal)
    // a target standing behind the wall is safe
    tg := []engine.R3D_Hit_Target{{center = {14, 1.5, 0}, radius = 0.6}}
    b := engine.r3d_projectile_make({0, 1.5, 0}, {40, 0, 0})
    for _ in 0 ..< 120 { res = engine.r3d_projectile_step(&b, &w, 1.0 / 60, tg); if res.hit { break } }
    testing.expect(t, res.hit && res.target == -1)
    // a grenade (sphere) bounces on the ground, loses height each bounce, never sinks in
    gr := engine.r3d_projectile_make({-20, 2, 0}, {3, 4, 0}, radius = 0.1)
    gr.bounces = 3
    gr.restitution = 0.5
    bounces, min_y := 0, f32(100)
    for _ in 0 ..< 600 {
        r := engine.r3d_projectile_step(&gr, &w, 1.0 / 60)
        if r.bounced { bounces += 1 }
        min_y = min(min_y, gr.pos.y)
        if !gr.alive { break }
    }
    testing.expectf(t, bounces == 3 && !gr.alive, "bounces %d alive %v", bounces, gr.alive)
    testing.expectf(t, min_y > 0.09, "sank to %v", min_y)
    // drag shortens the flight; no-drag integration is exact (lands where the formula says)
    flat := engine.r3d_projectile_make({0, 0.0001, 20}, {10, 9.8, 0})
    dragged := engine.r3d_projectile_make({0, 0.0001, 25}, {10, 9.8, 0})
    dragged.drag = 0.3
    for _ in 0 ..< 300 { engine.r3d_projectile_step(&flat, &w, 1.0 / 60); engine.r3d_projectile_step(&dragged, &w, 1.0 / 60) }
    testing.expectf(t, abs(flat.pos.x - 20) < 0.05, "flight 2 s x 10 m/s landed at %v", flat.pos.x)
    testing.expect(t, dragged.pos.x < flat.pos.x - 1)
}
