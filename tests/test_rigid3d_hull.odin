package voidengine_test

// Genre Phase 4 (P3D): convex hulls, compounds, layers, materials, triggers,
// continuous collision and body queries on rigid3d.

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(private = "file")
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

@(private = "file")
slab :: proc(out: ^[dynamic]engine.R3D_Tri, lo, hi: [3]f32) {
    c := [8][3]f32{{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z},
                   {lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z}}
    faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {3, 7, 6, 2}, {0, 1, 5, 4}}
    for q in faces {
        append(out, engine.r3d_tri_make(c[q[0]], c[q[1]], c[q[2]], 1), engine.r3d_tri_make(c[q[0]], c[q[2]], c[q[3]], 1))
    }
}

@(private = "file")
run :: proc(bw: ^engine.R3D_Body_World, w: ^engine.R3D_Collision_World, secs: f32) {
    for _ in 0 ..< int(secs * 60) { engine.r3d_bodies_step(bw, w, 1.0 / 60) }
}

@(private = "file")
box_points :: proc(h: [3]f32, at: [3]f32 = {}) -> (p: [8][3]f32) {
    for c in 0 ..< 8 {
        p[c] = at + {(c & 1) != 0 ? h.x : -h.x, (c & 2) != 0 ? h.y : -h.y, (c & 4) != 0 ? h.z : -h.z}
    }
    return
}

// A six-sided prism (a hex "rock" slab) around the origin, radius r, half height h.
@(private = "file")
prism_points :: proc(r, h: f32) -> (p: [12][3]f32) {
    for i in 0 ..< 6 {
        a := f32(i) * math.PI / 3
        p[i] = {math.cos(a) * r, -h, math.sin(a) * r}
        p[i + 6] = {math.cos(a) * r, h, math.sin(a) * r}
    }
    return
}

// Hull topology and mass properties: a cube (with points inside it and on its
// faces that must be dropped), an octahedron, an off-centre box (centre of
// mass), a rotated long box (principal axes), a tetrahedron's volume.
@(test)
test_hull_build_mass_properties :: proc(t: ^testing.T) {
    pts := make([dynamic][3]f32, context.temp_allocator)
    cube := box_points({1, 1, 1})
    append(&pts, ..cube[:])
    append(&pts, [3]f32{0, 0, 0}, [3]f32{0.3, -0.2, 0.5}, [3]f32{1, 0, 0}, [3]f32{0, 1, 0.5}, [3]f32{1, 1, 0}) // inside, on faces, on an edge
    h, ok := engine.r3d_hull_build(pts[:])
    defer engine.r3d_hull_destroy(&h)
    testing.expect(t, ok)
    testing.expectf(t, len(h.verts) == 8 && len(h.faces) == 6 && len(h.edges) == 12, "cube v %d f %d e %d", len(h.verts), len(h.faces), len(h.edges))
    testing.expectf(t, abs(h.volume - 8) < 1e-3, "cube volume %v", h.volume)
    for k in 0 ..< 3 { testing.expectf(t, abs(h.inertia[k] - 2.0 / 3.0) < 1e-3, "cube inertia %v", h.inertia) }
    testing.expectf(t, linalg.length(h.com) < 1e-4, "cube com %v", h.com)
    testing.expectf(t, abs(h.inner - 1) < 1e-4 && abs(h.radius - math.sqrt(f32(3))) < 1e-3, "inner %v radius %v", h.inner, h.radius)

    octa := [6][3]f32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
    o, ok2 := engine.r3d_hull_build(octa[:])
    defer engine.r3d_hull_destroy(&o)
    testing.expect(t, ok2)
    testing.expectf(t, len(o.verts) == 6 && len(o.faces) == 8 && len(o.edges) == 12, "octa v %d f %d e %d", len(o.verts), len(o.faces), len(o.edges))
    testing.expectf(t, abs(o.volume - 4.0 / 3.0) < 1e-3, "octa volume %v", o.volume)
    // a solid regular octahedron with vertices at distance a: I = m a^2 / 5
    testing.expectf(t, abs(o.inertia.x - 0.2) < 1e-3, "octa inertia %v", o.inertia)

    off := box_points({0.5, 0.25, 0.1}, {3, -2, 1})
    b, ok3 := engine.r3d_hull_build(off[:])
    defer engine.r3d_hull_destroy(&b)
    testing.expect(t, ok3)
    testing.expectf(t, linalg.length(b.com - {3, -2, 1}) < 1e-4, "box com %v", b.com)
    // moments of a 1 x 0.5 x 0.2 box per kg, in some order
    want := [3]f32{(0.25 + 0.04) / 12, (1 + 0.04) / 12, (1 + 0.25) / 12}
    for wv in want {
        found := false
        for k in 0 ..< 3 { if abs(b.inertia[k] - wv) < 1e-4 { found = true } }
        testing.expectf(t, found, "box moments %v want %v", b.inertia, want)
    }
    // rotated long box: its long axis comes back as a principal axis
    q := engine.r3d_quat_axis_angle(linalg.normalize([3]f32{1, 1, 0}), 0.7)
    lb := box_points({2, 0.3, 0.3})
    for &p in lb { p = engine.r3d_quat_rotate(q, p) }
    r, ok4 := engine.r3d_hull_build(lb[:])
    defer engine.r3d_hull_destroy(&r)
    testing.expect(t, ok4)
    long_axis := engine.r3d_quat_rotate(q, {1, 0, 0})
    best: f32
    for k in 0 ..< 3 {
        ax: [3]f32
        ax[k] = 1
        best = max(best, abs(linalg.dot(engine.r3d_quat_rotate(r.frame, ax), long_axis)))
    }
    testing.expectf(t, best > 0.999, "principal axis alignment %v", best)
    tet := [4][3]f32{{0, 0, 0}, {1, 0, 0}, {0, 1, 0}, {0, 0, 1}}
    te, ok5 := engine.r3d_hull_build(tet[:])
    defer engine.r3d_hull_destroy(&te)
    testing.expectf(t, ok5 && abs(te.volume - 1.0 / 6.0) < 1e-4 && len(te.faces) == 4, "tet volume %v", te.volume)
    flat := [4][3]f32{{0, 0, 0}, {1, 0, 0}, {0, 0, 1}, {1, 0, 1}}
    _, okf := engine.r3d_hull_build(flat[:])
    testing.expect(t, !okf)
    // a big cloud is reduced to its extreme points first
    cloud := make([dynamic][3]f32, context.temp_allocator)
    for i in 0 ..< 400 {
        a, z := f32(i) * 2.399, 1 - 2 * (f32(i) + 0.5) / 400
        rr := math.sqrt(1 - z * z)
        append(&cloud, [3]f32{math.cos(a) * rr, z, math.sin(a) * rr})
    }
    sp, ok6 := engine.r3d_hull_build(cloud[:])
    defer engine.r3d_hull_destroy(&sp)
    testing.expectf(t, ok6 && sp.volume > 3.4 && sp.volume < 4.19 && len(sp.verts) <= engine.R3D_HULL_MAX_POINTS * 2, "sphere cloud volume %v verts %d", sp.volume, len(sp.verts))
}

// Hulls rest on the floor, on boxes and on each other; a stack of five hex
// slabs stands and sleeps; spheres and capsules rest on a hull.
@(test)
test_hull_stack_and_pairs :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    floor_world(&w)
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    pp := prism_points(0.4, 0.15)
    hx, ok := engine.r3d_hull_add(&bw, pp[:])
    testing.expect(t, ok)
    stack: [5]int
    for i in 0 ..< 5 { stack[i] = engine.r3d_body_add_hull(&bw, hx, {0, 0.15 + f32(i) * 0.302, 0}, 8) }
    // a hull on a box, a ball and a capsule on a hull
    crate := engine.r3d_body_add_box(&bw, {4, 0.3, 0}, {0.3, 0.3, 0.3}, 10)
    rock := engine.r3d_body_add_hull(&bw, hx, {4, 0.75, 0}, 6)
    base := engine.r3d_body_add_hull(&bw, hx, {-4, 0.15, 0}, 20)
    ball := engine.r3d_body_add(&bw, {-4, 0.6, 0}, 0.15, 1)
    base2 := engine.r3d_body_add_hull(&bw, hx, {-8, 0.15, 0}, 20)
    cap := engine.r3d_body_add_capsule(&bw, {-8, 0.8, 0.1}, 0.08, 0.2, 1, rot = engine.r3d_quat_axis_angle({0, 0, 1}, math.PI / 2))
    settled := f64(-1)
    for step in 0 ..< 60 * 8 {
        engine.r3d_bodies_step(&bw, &w, 1.0 / 60)
        if settled < 0 {
            all := true
            for i in stack { if !bw.bodies[i].sleeping { all = false } }
            if all { settled = f64(step + 1) / 60 }
        }
    }
    top := &bw.bodies[stack[4]]
    testing.expectf(t, settled > 0 && settled < 4, "stack asleep after %v s", settled)
    testing.expectf(t, linalg.length(top.pos.xz) < 0.02 && abs(top.pos.y - (0.15 + 4 * 0.3)) < 0.02, "top slab at %v", top.pos)
    R := &bw.bodies[rock]
    testing.expectf(t, abs(R.pos.y - 0.75) < 0.02 && R.sleeping, "hull on crate y %v asleep %v", R.pos.y, R.sleeping)
    _ = crate
    B := &bw.bodies[ball]
    testing.expectf(t, abs(B.pos.y - 0.45) < 0.02, "ball on hull y %v", B.pos.y)
    C := &bw.bodies[cap]
    testing.expectf(t, abs(C.pos.y - 0.38) < 0.02, "capsule on a hull %v", C.pos.y)
    _ = base2
    testing.expectf(t, bw.bodies[base].pos.y > 0.14, "base hull %v", bw.bodies[base].pos.y)
    // dropped hulls tumble onto a face and rest at the face's distance
    bw2: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw2)
    defer engine.r3d_bodies_destroy(&bw2)
    h2, _ := engine.r3d_hull_add(&bw2, pp[:])
    tilt := engine.r3d_quat_mul(engine.r3d_quat_axis_angle({1, 0, 0}, 0.9), engine.r3d_quat_axis_angle({0, 0, 1}, 0.4))
    d := engine.r3d_body_add_hull(&bw2, h2, {0, 2, 0}, 8, rot = tilt)
    run(&bw2, &w, 6)
    D := &bw2.bodies[d]
    testing.expectf(t, D.sleeping && D.pos.y > 0.14 && D.pos.y < 0.41, "tumbled hull y %v asleep %v", D.pos.y, D.sleeping)
}

// A compound (a box handle and a sphere head): mass, centre of mass and
// summed inertia; it falls and rests on both parts.
@(test)
test_compound_body :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    floor_world(&w)
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    parts := []engine.R3D_Compound_Part{
        {shape = .Box, pos = {0, 0, 0}, half = {0.5, 0.05, 0.05}, mass = 2},
        {shape = .Sphere, pos = {0.6, 0, 0}, radius = 0.15, mass = 6},
    }
    h := engine.r3d_body_add_compound(&bw, parts, {0, 1, 0})
    B := &bw.bodies[h]
    testing.expectf(t, abs(1 / B.inv_mass - 8) < 1e-4, "compound mass %v", 1 / B.inv_mass)
    testing.expectf(t, abs(B.pos.x - 0.45) < 1e-4, "compound centre of mass %v", B.pos)
    // inertia about the long axis: box 2 * (0.01 + 0.01) / 3 + sphere 0.4 * 6 * 0.0225
    ix := f32(2 * (0.0025 + 0.0025) / 3 + 0.4 * 6 * 0.0225)
    found := false
    for k in 0 ..< 3 { if abs(1 / B.inv_inertia[k] - ix) < 1e-4 { found = true } }
    testing.expectf(t, found, "long-axis inertia %v want %v", 1 / B.inv_inertia, ix)
    testing.expect(t, engine.r3d_body_part_count(&bw, h) == 2)
    run(&bw, &w, 5)
    B = &bw.bodies[h]
    head := engine.r3d_body_part(&bw, h, 1)
    handle := engine.r3d_body_part(&bw, h, 0)
    testing.expectf(t, abs(head.pos.y - 0.15) < 0.02, "head rests on the floor %v", head.pos)
    testing.expectf(t, handle.pos.y > 0.04 && handle.pos.y < 0.16, "handle %v", handle.pos)
    testing.expect(t, B.sleeping)
}

// Hinges with limits and a motor, a slider with limits, a weld and a ball with a cone.
@(test)
test_body_joints :: proc(t: ^testing.T) {
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    // a bar hinged to the world about z at one end, starting horizontal: it
    // swings down under gravity and must stop at -0.6 rad
    bar := engine.r3d_body_add_box(&bw, {0.5, 5, 0}, {0.5, 0.05, 0.05}, 2)
    hj := engine.r3d_body_joint_hinge(&bw, bar, -1, {0, 5, 0}, {0, 0, 1}, -0.6, 0.6)
    // a wheel on a motor about x
    wheel := engine.r3d_body_add(&bw, {5, 5, 0}, 0.3, 4)
    wj := engine.r3d_body_joint_hinge(&bw, wheel, -1, {5, 5, 0}, {1, 0, 0})
    engine.r3d_body_joint_motor(&bw, wj, 3, 50)
    // a block on a vertical slider with limits [-1, 0.5]: falls to -1
    blk := engine.r3d_body_add_box(&bw, {10, 5, 0}, {0.2, 0.2, 0.2}, 3)
    sj := engine.r3d_body_joint_slider(&bw, blk, -1, {10, 5, 0}, {0, 1, 0}, -1, 0.5)
    // two boxes welded, the pair hinged to the world: the weld holds the offset
    w1 := engine.r3d_body_add_box(&bw, {15, 5, 0}, {0.2, 0.2, 0.2}, 2)
    w2 := engine.r3d_body_add_box(&bw, {15.6, 5, 0}, {0.2, 0.2, 0.2}, 2)
    engine.r3d_body_joint_weld(&bw, w1, w2, {15.3, 5, 0})
    engine.r3d_body_joint_ball(&bw, w1, -1, {15, 5.4, 0})
    rest_off := bw.bodies[w2].pos - bw.bodies[w1].pos
    // a pendulum on a ball joint with a 0.3 rad cone, pushed hard sideways
    bob := engine.r3d_body_add(&bw, {20, 4, 0}, 0.1, 1, vel = {6, 0, 0})
    cj := engine.r3d_body_joint_ball(&bw, bob, -1, {20, 5, 0}, {0, -1, 0}, 0.3)
    _ = cj
    max_bar, min_bar: f32
    max_cone: f32
    weld_err: f32
    for step in 0 ..< 60 * 4 {
        engine.r3d_bodies_step(&bw, nil, 1.0 / 60)
        a := engine.r3d_body_joint_angle(&bw, hj)
        max_bar, min_bar = max(max_bar, a), min(min_bar, a)
        d := bw.bodies[bob].pos - [3]f32{20, 5, 0}
        max_cone = max(max_cone, math.acos(clamp(-d.y / linalg.length(d), -1, 1)))
        A, B := &bw.bodies[w1], &bw.bodies[w2]
        off := engine.r3d_quat_rotate(engine.r3d_quat_conj(A.rot), B.pos - A.pos)
        weld_err = max(weld_err, linalg.length(off - rest_off))
        _ = step
    }
    testing.expectf(t, min_bar > -0.6 - 0.04 && min_bar < -0.5, "hinge low limit reached %v", min_bar)
    testing.expectf(t, max_bar < 0.6 + 0.04, "hinge high %v", max_bar)
    // the bar's pivot stays put
    pb := bw.bodies[bar].pos + engine.r3d_quat_rotate(bw.bodies[bar].rot, {-0.5, 0, 0})
    testing.expectf(t, linalg.length(pb - {0, 5, 0}) < 0.01, "hinge anchor drift %v", pb)
    W := &bw.bodies[wheel]
    testing.expectf(t, abs(W.ang_vel.x - 3) < 0.06 && linalg.length(W.pos - {5, 5, 0}) < 0.01, "motor speed %v pos %v", W.ang_vel, W.pos)
    off := engine.r3d_body_joint_offset(&bw, sj)
    testing.expectf(t, abs(off + 1) < 0.03 && abs(bw.bodies[blk].pos.x - 10) < 0.01, "slider offset %v x %v", off, bw.bodies[blk].pos.x)
    testing.expectf(t, weld_err < 0.03, "weld drift %v", weld_err)
    testing.expectf(t, max_cone < 0.3 + 0.06, "cone %v", max_cone)
}

// Bodies on layers that mask each other out pass through; others collide.
@(test)
test_body_layers :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    floor_world(&w)
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    lo := engine.r3d_body_add_box(&bw, {0, 0.3, 0}, {0.3, 0.3, 0.3}, 5)
    ghost := engine.r3d_body_add_box(&bw, {0, 1.2, 0}, {0.3, 0.3, 0.3}, 5)
    bw.bodies[ghost].layer = 2
    bw.bodies[ghost].layer_mask = 1 // sees the default layer...
    bw.bodies[lo].layer_mask = 1     // ...but the lower crate ignores layer 2: no contact
    solid := engine.r3d_body_add_box(&bw, {3, 0.3, 0}, {0.3, 0.3, 0.3}, 5)
    top := engine.r3d_body_add_box(&bw, {3, 1.2, 0}, {0.3, 0.3, 0.3}, 5)
    run(&bw, &w, 3)
    testing.expectf(t, bw.bodies[ghost].pos.y < 0.35, "ghost fell through %v", bw.bodies[ghost].pos.y)
    testing.expectf(t, abs(bw.bodies[top].pos.y - 0.9) < 0.02, "stacked %v", bw.bodies[top].pos.y)
    _ = solid
    A, B := engine.R3D_Body{layer = 2, layer_mask = 1}, engine.R3D_Body{}
    testing.expect(t, engine.r3d_bodies_collide(&A, &B))
    B.layer_mask = 1
    testing.expect(t, !engine.r3d_bodies_collide(&A, &B))
    A.collision_group, B.collision_group, B.layer_mask = 3, 3, 0
    testing.expect(t, !engine.r3d_bodies_collide(&A, &B))
}

// Combine rules, and an icy crate slides much farther than a rubber one.
@(test)
test_phys_materials :: proc(t: ^testing.T) {
    testing.expect(t, engine.r3d_combine(0.2, 0.8, .Average) == 0.5)
    testing.expect(t, abs(engine.r3d_combine(0.2, 0.8, .Geometric) - 0.4) < 1e-6)
    testing.expect(t, engine.r3d_combine(0.2, 0.8, .Min) == 0.2 && engine.r3d_combine(0.2, 0.8, .Max) == 0.8)
    testing.expect(t, abs(engine.r3d_combine(0.2, 0.8, .Multiply) - 0.16) < 1e-6)
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    floor_world(&w)
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    ice := engine.r3d_material_add(&bw, 0.02, 0, .Min)
    rubber := engine.r3d_material_add(&bw, 1.0, 0.2, .Max)
    bw.world_material = engine.r3d_material_add(&bw, 0.5, 0)
    a := engine.r3d_body_add_box(&bw, {-10, 0.25, -3}, {0.25, 0.25, 0.25}, 5, vel = {6, 0, 0})
    b := engine.r3d_body_add_box(&bw, {-10, 0.25, 3}, {0.25, 0.25, 0.25}, 5, vel = {6, 0, 0})
    bw.bodies[a].material, bw.bodies[b].material = ice, rubber
    run(&bw, &w, 4)
    da, db := bw.bodies[a].pos.x + 10, bw.bodies[b].pos.x + 10
    testing.expectf(t, da > 15 && db < 3, "ice slid %v m, rubber %v m", da, db)
    // a bouncy ball keeps bouncing on a hard floor with Max restitution
    ball := engine.r3d_body_add(&bw, {5, 2, 8}, 0.2, 1)
    bounce := engine.r3d_material_add(&bw, 0.4, 0.9, .Geometric, .Max)
    bw.bodies[ball].material = bounce
    peak: f32
    fell := false
    for _ in 0 ..< 120 {
        engine.r3d_bodies_step(&bw, &w, 1.0 / 60)
        y := bw.bodies[ball].pos.y
        if y < 0.4 { fell = true }
        if fell { peak = max(peak, y) }
    }
    testing.expectf(t, peak > 1.2, "bounce peak %v", peak)
    mu, e := engine.r3d_material_combine(&bw, &bw.bodies[a], &bw.bodies[b])
    testing.expectf(t, abs(mu - 1.0) < 1e-6 && abs(e - 0.2) < 1e-6, "ice on rubber mu %v e %v (rubber's Max rule beats ice's Min)", mu, e)
}

// Trigger events: two balls roll through a box trigger; enter, stay and exit
// come in (trigger, body) order; a sphere trigger follows a body.
@(test)
test_trigger_events :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    floor_world(&w)
    run_once :: proc(w: ^engine.R3D_Collision_World) -> (log: [dynamic]engine.R3D_Trigger_Event, step_of_first: [2]int, ok: bool) {
        bw: engine.R3D_Body_World
        engine.r3d_bodies_init(&bw)
        defer engine.r3d_bodies_destroy(&bw)
        bw.sleep_after = 100
        a := engine.r3d_body_add(&bw, {-3, 0.2, 0}, 0.2, 1, vel = {4, 0, 0})
        b := engine.r3d_body_add(&bw, {-4, 0.2, 0.5}, 0.2, 1, vel = {4, 0, 0})
        bw.bodies[a].friction, bw.bodies[b].friction = 0, 0
        g := engine.r3d_trigger_add_box(&bw, {0, 0.5, 0}, {0.5, 0.5, 1})
        follow := engine.r3d_trigger_add_sphere(&bw, {0, 0, 0}, 0.6)
        engine.r3d_trigger_attach(&bw, follow, a)
        step_of_first = {-1, -1}
        ok = true
        for step in 0 ..< 120 {
            engine.r3d_bodies_step(&bw, w, 1.0 / 60)
            prev := [2]i32{-1, -1}
            for e in bw.trigger_events {
                // sorted: trigger, then body
                if e.trigger < prev[0] || (e.trigger == prev[0] && e.body <= prev[1]) { ok = false }
                prev = {e.trigger, e.body}
                if e.trigger == i32(g) && e.kind == .Enter && step_of_first[e.body] < 0 { step_of_first[e.body] = step }
                append(&log, e)
            }
        }
        return
    }
    l1, first, ok := run_once(&w)
    defer delete(l1)
    l2, _, _ := run_once(&w)
    defer delete(l2)
    testing.expect(t, ok)
    // ball a (front edge reaches x = -0.5 after 2.3 m at 4 m/s) enters ~ step 34, b ~ 15 steps later
    testing.expectf(t, first[0] >= 30 && first[0] <= 38 && first[1] > first[0] + 10, "enter steps %v", first)
    enters, exits, stays := 0, 0, 0
    for e in l1 {
        if e.trigger != 0 { continue }
        switch e.kind { case .Enter: enters += 1; case .Exit: exits += 1; case .Stay: stays += 1 }
    }
    testing.expectf(t, enters == 2 && exits == 2 && stays > 20, "box trigger enters %d exits %d stays %d", enters, exits, stays)
    // the attached trigger saw ball b come near a? no: it never leaves a, and never reports a itself
    for e in l1 { if e.trigger == 1 { testing.expect(t, e.body != 0) } }
    testing.expect(t, len(l1) == len(l2))
    same := len(l1) == len(l2)
    if same { for e, i in l1 { if e != l2[i] { same = false } } }
    testing.expect(t, same)
}

// Continuous collision: a 2 cm ball at 300 m/s stops at a 1 cm world wall and
// at a 1 cm static box; without ccd it passes the wall.
@(test)
test_ccd_no_tunnel :: proc(t: ^testing.T) {
    extra: [dynamic]engine.R3D_Tri
    defer delete(extra)
    slab(&extra, {4.995, 0, -2}, {5.005, 3, 2})
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    floor_world(&w, extra[:])
    for speed in ([3]f32{60, 150, 300}) {
        bw: engine.R3D_Body_World
        engine.r3d_bodies_init(&bw)
        bw.gravity = {}
        fast := engine.r3d_body_add(&bw, {0.37, 1.5, 0}, 0.02, 0.05, vel = {speed, 0, 0})
        bw.bodies[fast].ccd = true
        plain := engine.r3d_body_add(&bw, {0.37, 1.5, 1}, 0.02, 0.05, vel = {speed, 0, 0})
        wall := engine.r3d_body_add_box(&bw, {-5, 1.5, 0}, {0.005, 1, 1}, 0) // static thin box body
        boxed := engine.r3d_body_add(&bw, {-0.37, 1.5, -0.5}, 0.02, 0.05, vel = {-speed, 0, 0})
        bw.bodies[boxed].ccd = true
        _ = wall
        for _ in 0 ..< 30 { engine.r3d_bodies_step(&bw, &w, 1.0 / 60) }
        F, P, X := &bw.bodies[fast], &bw.bodies[plain], &bw.bodies[boxed]
        testing.expectf(t, F.pos.x < 4.995, "ccd ball at %v m/s ended at x %v", speed, F.pos.x)
        testing.expectf(t, X.pos.x > -4.995, "ccd ball vs box at %v m/s ended at x %v", speed, X.pos.x)
        testing.expectf(t, P.pos.x > 5.1, "plain ball at %v m/s should tunnel (x %v)", speed, P.pos.x)
        engine.r3d_bodies_destroy(&bw)
    }
}

// Raycasts and sphere casts against bodies (spheres, boxes, capsules, hulls, compounds).
@(test)
test_body_queries :: proc(t: ^testing.T) {
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    s := engine.r3d_body_add(&bw, {5, 0, 0}, 0.5, 1)
    b := engine.r3d_body_add_box(&bw, {0, 0, 5}, {0.5, 0.5, 0.5}, 1, rot = engine.r3d_quat_axis_angle({0, 1, 0}, math.PI / 4))
    c := engine.r3d_body_add_capsule(&bw, {-5, 0, 0}, 0.25, 0.5, 1)
    pp := prism_points(0.5, 0.2)
    hx, _ := engine.r3d_hull_add(&bw, pp[:])
    h := engine.r3d_body_add_hull(&bw, hx, {0, 0, -5}, 1)
    k := engine.r3d_body_add_compound(&bw, []engine.R3D_Compound_Part{{shape = .Sphere, pos = {0, 5, 0}, radius = 0.5, mass = 1}, {shape = .Box, pos = {0, 6, 0}, half = {0.2, 0.2, 0.2}, mass = 1}}, {})
    r := engine.r3d_bodies_raycast(&bw, {}, {1, 0, 0}, 50)
    testing.expectf(t, r.hit && r.body == s && abs(r.t - 4.5) < 1e-3 && linalg.length(r.normal - {-1, 0, 0}) < 1e-3, "sphere %v", r)
    testing.expect(t, engine.r3d_bodies_raycast(&bw, {}, {1, 0, 0}, 4.5).hit, "a ray hit exactly at max_dist counts")
    r = engine.r3d_bodies_raycast(&bw, {}, {0, 0, 1}, 50)
    testing.expectf(t, r.hit && r.body == b && abs(r.t - (5 - 0.5 * math.sqrt(f32(2)))) < 1e-3, "box corner %v", r)
    r = engine.r3d_bodies_raycast(&bw, {}, {-1, 0, 0}, 50)
    testing.expectf(t, r.hit && r.body == c && abs(r.t - 4.75) < 2e-3, "capsule %v", r)
    r = engine.r3d_bodies_raycast(&bw, {0, 0.1, 0}, {0, 0, -1}, 50)
    testing.expectf(t, r.hit && r.body == h && abs(r.t - (5 - 0.5 * math.cos(f32(math.PI / 6)))) < 2e-3, "hull %v", r) // a hex side faces -z at r cos 30
    r = engine.r3d_bodies_raycast(&bw, {0, 0, 0}, {0, 1, 0}, 50)
    testing.expectf(t, r.hit && r.body == k && abs(r.t - 4.5) < 1e-3, "compound %v", r)
    r = engine.r3d_bodies_raycast(&bw, {}, {1, 0, 0}, 50, skip = s)
    testing.expect(t, !r.hit)
    // sphere cast of radius 0.25 toward the sphere: touches at 5 - 0.75
    sc := engine.r3d_bodies_sphere_cast(&bw, {}, 0.25, {10, 0, 0})
    testing.expectf(t, sc.hit && sc.body == s && abs(sc.t * 10 - 4.25) < 0.01, "sphere cast %v", sc)
    sc = engine.r3d_bodies_sphere_cast(&bw, {}, 0.25, {4.25, 0, 0})
    testing.expect(t, sc.hit && sc.body == s && sc.t == 1, "a cast contact exactly at the motion endpoint counts")
    sc = engine.r3d_bodies_sphere_cast(&bw, {}, 0.25, {0, 0, 10})
    testing.expectf(t, sc.hit && sc.body == b && abs(sc.t * 10 - (5 - 0.5 * math.sqrt(f32(2)) - 0.25)) < 0.01, "box sphere cast %v", sc)
}

// A mixed scene (hulls, a compound, joints, a trigger, a ccd ball) twice: identical.
@(test)
test_p3d_determinism :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    floor_world(&w)
    scene :: proc(w: ^engine.R3D_Collision_World) -> (hash: u64) {
        bw: engine.R3D_Body_World
        engine.r3d_bodies_init(&bw)
        defer engine.r3d_bodies_destroy(&bw)
        pp := prism_points(0.3, 0.12)
        hx, _ := engine.r3d_hull_add(&bw, pp[:])
        for i in 0 ..< 6 { engine.r3d_body_add_hull(&bw, hx, {f32(i % 3) * 0.2, 0.2 + f32(i) * 0.3, 0}, 4, rot = engine.r3d_quat_axis_angle({0, 1, 0}, f32(i) * 0.3)) }
        engine.r3d_body_add_compound(&bw, []engine.R3D_Compound_Part{{shape = .Box, half = {0.4, 0.05, 0.05}, mass = 1}, {shape = .Capsule, pos = {0.4, 0, 0}, radius = 0.08, half = {0, 0.1, 0}, mass = 2}}, {2, 2, 0})
        door := engine.r3d_body_add_box(&bw, {-2, 1, 0.5}, {0.05, 1, 0.5}, 10)
        j := engine.r3d_body_joint_hinge(&bw, door, -1, {-2, 1, 0}, {0, 1, 0}, -1.5, 1.5)
        engine.r3d_body_joint_motor(&bw, j, 1, 20)
        ball := engine.r3d_body_add(&bw, {-6, 1, 0.4}, 0.05, 0.2, vel = {80, 0, 0})
        bw.bodies[ball].ccd = true
        engine.r3d_trigger_add_box(&bw, {0, 1, 0}, {1, 1, 1})
        for step in 0 ..< 240 {
            engine.r3d_bodies_step(&bw, w, 1.0 / 60)
            for e in bw.trigger_events { hash = hash * 31 + u64(e.kind) * 7 + u64(e.body) + u64(step) }
        }
        for b in bw.bodies {
            for k in 0 ..< 3 { hash = hash * 1099511628211 + u64(transmute(u32)b.pos[k]) }
            for k in 0 ..< 4 { hash = hash * 1099511628211 + u64(transmute(u32)b.rot[k]) }
        }
        return
    }
    a := scene(&w)
    b := scene(&w)
    testing.expectf(t, a == b, "rerun hash %x vs %x", a, b)
}
