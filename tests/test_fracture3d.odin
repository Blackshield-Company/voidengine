package voidengine_test

import "core:math/linalg"
import "core:testing"
import engine "../src/core"

// A wall 4 m wide, 2.4 m high, 0.3 m thick standing on a flat floor at y = 0.
@(private="file")
WALL_HALF :: [3]f32{2, 1.2, 0.15}

@(private="file")
Wall_Scene :: struct {
    fw:  engine.Frac_World,
    bw:  engine.R3D_Body_World,
    col: engine.R3D_Collision_World,
}

@(private="file")
floor_tris :: proc() -> [dynamic]engine.R3D_Tri {
    tris := make([dynamic]engine.R3D_Tri)
    a, b, c, d := [3]f32{-50, 0, -50}, [3]f32{50, 0, -50}, [3]f32{50, 0, 50}, [3]f32{-50, 0, 50}
    append(&tris, engine.r3d_tri_make(a, c, b, 0xffffffff), engine.r3d_tri_make(a, d, c, 0xffffffff))
    return tris
}

@(private="file")
wall_scene :: proc(s: ^Wall_Scene, seed: u64, desc := engine.Frac_Desc{}) {
    d := desc
    if d.max_debris == 0 { d = engine.frac_desc_default() }
    engine.frac_world_init(&s.fw, d)
    engine.r3d_bodies_init(&s.bw)
    engine.r3d_world_add_mesh(&s.col, floor_tris())
    engine.frac_attach(&s.fw, &s.col)
    engine.frac_add_box_voronoi(&s.fw, WALL_HALF, {0, WALL_HALF.y, 0}, {}, 20, seed)
}

@(private="file")
wall_scene_destroy :: proc(s: ^Wall_Scene) {
    engine.frac_world_destroy(&s.fw)
    engine.r3d_bodies_destroy(&s.bw)
    engine.r3d_world_destroy(&s.col)
}

@(test)
test_frac_voronoi_cells :: proc(t: ^testing.T) {
    s: Wall_Scene
    wall_scene(&s, 7)
    defer wall_scene_destroy(&s)
    fw := &s.fw
    testing.expect(t, len(fw.pieces) >= 18, "about 20 pieces")
    vol: f32
    anchored := 0
    for &p in fw.pieces {
        vol += p.volume
        testing.expect(t, len(p.hull.faces) >= 4 && p.hull.volume > 0, "every piece is a solid hull")
        testing.expect(t, abs(p.hull.volume - p.volume) < 1e-3 * max(p.volume, 1), "hull volume matches the cell")
        testing.expect(t, len(p.neighbours) > 0, "every piece touches another")
        if p.anchored { anchored += 1 }
        // neighbours are symmetric
        for j in p.neighbours {
            found := false
            for k in fw.pieces[j].neighbours { if &fw.pieces[k] == &p { found = true } }
            testing.expect(t, found, "neighbours are symmetric")
        }
    }
    box := 8 * WALL_HALF.x * WALL_HALF.y * WALL_HALF.z
    testing.expectf(t, abs(vol - box) < 1e-3 * box, "the pieces fill the box: %f of %f", vol, box)
    testing.expect(t, anchored > 0 && anchored < len(fw.pieces), "some pieces stand on the base")
    // the same seed gives the same pieces, another seed others
    s2: Wall_Scene
    wall_scene(&s2, 7)
    defer wall_scene_destroy(&s2)
    s3: Wall_Scene
    wall_scene(&s3, 8)
    defer wall_scene_destroy(&s3)
    same, other := true, false
    for i in 0 ..< len(fw.pieces) {
        if i >= len(s2.fw.pieces) || s2.fw.pieces[i].hull.com != fw.pieces[i].hull.com { same = false }
        if i < len(s3.fw.pieces) && s3.fw.pieces[i].hull.com != fw.pieces[i].hull.com { other = true }
    }
    testing.expect(t, same, "same seed, same pieces")
    testing.expect(t, other, "another seed, other pieces")
    // plane cuts fill their box too
    engine.frac_add_box_cuts(fw, {1, 0.5, 0.5}, {10, 0.5, 0}, {}, 4, 3)
    st := fw.structures[1]
    cv: f32
    for i in st.first ..< st.first + st.count { cv += fw.pieces[i].volume }
    testing.expect(t, st.count >= 4, "four cuts make several slabs")
    testing.expectf(t, abs(cv - 2) < 2e-3, "the slabs fill their box: %f", cv)
}

@(private="file")
break_run :: proc(seed: u64) -> (hash: u64, broke, live: int, fell: bool) {
    s: Wall_Scene
    wall_scene(&s, seed)
    defer wall_scene_destroy(&s)
    broke = engine.frac_damage(&s.fw, &s.bw, {0.3, 1.4, -0.6}, 0.9, 400, push = 4)
    for _ in 0 ..< 180 {
        engine.r3d_bodies_step(&s.bw, &s.col, 1.0 / 60)
        engine.frac_step(&s.fw, &s.bw, 1.0 / 60)
    }
    // the loose pieces came down
    fell = true
    for &p, i in s.fw.pieces {
        if p.state == .Loose { if engine.frac_piece_centre(&s.fw, &s.bw, i).y > 2.4 { fell = false } }
    }
    return engine.frac_hash(&s.fw, &s.bw), broke, s.fw.stats.live, fell
}

@(test)
test_frac_wall_breaks_deterministically :: proc(t: ^testing.T) {
    h1, b1, l1, f1 := break_run(11)
    h2, b2, l2, _ := break_run(11)
    testing.expect(t, b1 > 0, "the hit breaks pieces")
    testing.expect(t, l1 >= b1, "they are loose bodies")
    testing.expect(t, f1, "loose pieces fall")
    testing.expect_value(t, b2, b1)
    testing.expect_value(t, l2, l1)
    testing.expect_value(t, h2, h1)
    h3, _, _, _ := break_run(12)
    testing.expect(t, h3 != h1, "another seed breaks another way")
}

@(test)
test_frac_support :: proc(t: ^testing.T) {
    s: Wall_Scene
    wall_scene(&s, 5)
    defer wall_scene_destroy(&s)
    fw := &s.fw
    // a chip off the top: the rest stays up
    engine.frac_damage(fw, &s.bw, {0, 2.4, 0}, 0.2, 1e6)
    testing.expect(t, fw.stats.breaks >= 1, "the top piece broke")
    testing.expect_value(t, fw.stats.falls, 0)
    // knock the anchored pieces out of the wall (pushed along +z): nothing
    // holds the rest, it falls
    start := make([]f32, len(fw.pieces))
    defer delete(start)
    for _, i in fw.pieces { start[i] = engine.frac_piece_centre(fw, &s.bw, i).y }
    for &p, i in fw.pieces {
        if p.state == .Static && p.anchored {
            c := engine.frac_piece_centre(fw, &s.bw, i)
            engine.frac_damage(fw, &s.bw, c - {0, 0, 0.5}, 0.45, 1e6, push = 4)
        }
    }
    testing.expect(t, fw.stats.falls > 0, "unsupported pieces fall")
    for p in fw.pieces { testing.expect(t, p.state != .Static, "nothing is left standing") }
    testing.expect(t, engine.frac_structure_intact(fw, 0) == 0, "the wall is gone")
    // and they really drop
    for _ in 0 ..< 240 {
        engine.r3d_bodies_step(&s.bw, &s.col, 1.0 / 60)
        engine.frac_step(&s.fw, &s.bw, 1.0 / 60)
    }
    drop: f32
    n := 0
    for &p, i in fw.pieces {
        if p.state != .Loose || p.anchored { continue }
        drop += start[i] - engine.frac_piece_centre(fw, &s.bw, i).y
        n += 1
    }
    testing.expect(t, n > 0, "pieces above the base")
    testing.expectf(t, drop / f32(max(n, 1)) > 0.3, "the unsupported pieces came down: mean drop %f m", drop / f32(max(n, 1)))
}

@(test)
test_frac_debris_budget :: proc(t: ^testing.T) {
    d := engine.frac_desc_default()
    d.max_debris = 6
    d.lifetime = 2
    d.min_split_volume = 0
    s: Wall_Scene
    wall_scene(&s, 9, d)
    defer wall_scene_destroy(&s)
    fw := &s.fw
    bodies0 := len(s.bw.bodies)
    engine.frac_damage(fw, &s.bw, {0, 1.2, 0}, 5, 1e6)
    testing.expect(t, fw.stats.breaks + fw.stats.falls == len(fw.pieces), "every piece broke")
    testing.expect(t, fw.stats.live <= 6, "never more loose pieces than the budget")
    testing.expect_value(t, fw.stats.evicted, len(fw.pieces) - 6)
    testing.expect(t, len(s.bw.bodies) - bodies0 <= 6, "the body world holds the pool, no more")
    testing.expect(t, len(s.bw.hulls) <= 6, "hull slots are reused")
    enabled := 0
    for b in s.bw.bodies { if !b.disabled { enabled += 1 } }
    testing.expect_value(t, enabled, fw.stats.live)
    for _ in 0 ..< 180 {
        engine.r3d_bodies_step(&s.bw, &s.col, 1.0 / 60)
        engine.frac_step(fw, &s.bw, 1.0 / 60)
        testing.expect(t, fw.stats.live <= 6, "budget held")
    }
    testing.expect_value(t, fw.stats.live, 0) // lifetime 2 s: all expired
    testing.expect(t, fw.stats.expired == 6, "the last six expired")
    ev := 0
    for e in fw.events { if e.kind == .Evict { ev += 1 } }
    testing.expect_value(t, ev, fw.stats.evicted)
}

@(test)
test_frac_runtime_split :: proc(t: ^testing.T) {
    d := engine.frac_desc_default()
    d.min_split_volume = 0.01
    d.split_pieces = 3
    s: Wall_Scene
    wall_scene(&s, 4, d)
    defer wall_scene_destroy(&s)
    fw := &s.fw
    // break the biggest piece loose, then hit it again
    big := 0
    for p, i in fw.pieces { if p.volume > fw.pieces[big].volume { big = i } }
    c := engine.frac_piece_centre(fw, &s.bw, big)
    vol := fw.pieces[big].volume
    engine.frac_damage(fw, &s.bw, c, 0.01, 1e6, push = 0)
    testing.expect(t, fw.pieces[big].state == .Loose, "loose")
    n0 := len(fw.pieces)
    engine.frac_damage(fw, &s.bw, engine.frac_piece_centre(fw, &s.bw, big), 0.01, 1e6, push = 1)
    testing.expect(t, fw.pieces[big].state == .Gone, "the piece split")
    testing.expect_value(t, fw.stats.splits, 1)
    testing.expect(t, len(fw.pieces) > n0 + 1, "into several")
    sum: f32
    for i in n0 ..< len(fw.pieces) {
        sum += fw.pieces[i].volume
        testing.expect(t, fw.pieces[i].state == .Loose && fw.pieces[i].gen == 1, "children are loose debris")
    }
    testing.expectf(t, abs(sum - vol) < 2e-3 * vol, "the children keep the volume: %f of %f", sum, vol)
    // the children sit where the parent was
    cc: [3]f32
    for i in n0 ..< len(fw.pieces) { cc += engine.frac_piece_centre(fw, &s.bw, i) * fw.pieces[i].volume }
    cc /= sum
    testing.expectf(t, linalg.length(cc - c) < 0.02, "same centre of mass: %v vs %v", cc, c)
}

@(test)
test_frac_slivers_crumble :: proc(t: ^testing.T) {
    // a wall 4 cm thick: every piece is thinner than min_thickness, so breaking it makes dust, not bodies
    fw: engine.Frac_World
    bw: engine.R3D_Body_World
    col: engine.R3D_Collision_World
    engine.frac_world_init(&fw, engine.frac_desc_default())
    engine.r3d_bodies_init(&bw)
    engine.r3d_world_add_mesh(&col, floor_tris())
    engine.frac_attach(&fw, &col)
    defer { engine.frac_world_destroy(&fw); engine.r3d_bodies_destroy(&bw); engine.r3d_world_destroy(&col) }
    engine.frac_add_box_voronoi(&fw, {1, 0.5, 0.02}, {0, 0.5, 0}, {}, 8, 3)
    broke := engine.frac_damage(&fw, &bw, {0, 0.5, 0}, 3, 1e6)
    testing.expect(t, broke > 0, "the hit broke the wall")
    testing.expect_value(t, fw.stats.crumbled, broke + fw.stats.falls)
    testing.expect_value(t, fw.stats.live, 0)
    crumbles := 0
    for e in fw.events { if e.kind == .Crumble { crumbles += 1 } }
    testing.expect_value(t, crumbles, fw.stats.crumbled)
}

@(test)
test_hull_thin_plate_lands :: proc(t: ^testing.T) {
    // a plate 3 cm thick dropped fast onto the floor lands on it (its centre stays in front of the floor)
    bw: engine.R3D_Body_World
    col: engine.R3D_Collision_World
    engine.r3d_bodies_init(&bw)
    engine.r3d_world_add_mesh(&col, floor_tris())
    defer { engine.r3d_bodies_destroy(&bw); engine.r3d_world_destroy(&col) }
    pts := [8][3]f32{{-0.5, -0.015, -0.5}, {0.5, -0.015, -0.5}, {0.5, -0.015, 0.5}, {-0.5, -0.015, 0.5}, {-0.5, 0.015, -0.5}, {0.5, 0.015, -0.5}, {0.5, 0.015, 0.5}, {-0.5, 0.015, 0.5}}
    h, ok := engine.r3d_hull_build(pts[:])
    testing.expect(t, ok, "a hull")
    append(&bw.hulls, h)
    rot := engine.r3d_quat_axis_angle({1, 0, 0}, 1.3) // nearly on its edge
    b := engine.r3d_body_add_hull(&bw, len(bw.hulls) - 1, {0, 1, 0}, 2, rot, {0, -20, 0})
    for _ in 0 ..< 180 { engine.r3d_bodies_step(&bw, &col, 1.0 / 60) }
    y := bw.bodies[b].pos.y
    testing.expectf(t, y > 0 && y < 0.6, "the plate rests on the floor: y = %f", y)
}
