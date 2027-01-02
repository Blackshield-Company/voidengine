package voidengine_test

// Level tab pieces and terrain in a running game: a scene saved by the editor
// core, loaded as a game loads it. Shapes, collision, and scenes without any
// piece (which must change nothing).

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(private="file")
Piece :: struct { shape: string, pos, size: [3]f32, yaw: f32, steps: int }

@(private="file")
WORLD :: u32(1 << 3) // some game's own collision bit

// The pieces (and a sculpted 32 m terrain at height 1) saved to a scene file; returns its path.
@(private="file")
saved :: proc(t: ^testing.T, name: string, pieces: []Piece, terrain := false) -> string {
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, "."))
    defer engine.ed_proto_destroy(&p)
    if len(pieces) > 0 {
        cmds := make([dynamic]engine.Ed_Cmd, context.temp_allocator)
        for q, i in pieces { engine.ed_blockout_cmds(&cmds, i + 1, 0, fmt.tprintf("p%d", i), q.shape, q.pos, q.size, q.yaw, q.steps) }
        _, err := engine.ed_apply_batch(&p.ed, cmds[:])
        testing.expect_value(t, err, "")
    }
    if terrain {
        id, _ := engine.ed_create_node(&p.ed, 0, "Ground", {pos = {0, 1, 0}, scale = {1, 1, 1}})
        testing.expect_value(t, engine.ed_component_add(&p.ed, id, "terrain"), "")
        engine.ed_set_prop(&p.ed, id, "terrain.quads", i64(32))
        lines := engine.ed_proto_handle(&p, fmt.tprintf(`{{"id":1,"op":"terrain_stroke","target":%d,"brush":"raise","radius":6,"strength":3,"points":[[8,8]]}}`, i64(id)))
        testing.expectf(t, strings.contains(lines[len(lines) - 1], `"ok":true`), "%s", lines[len(lines) - 1])
    }
    dir := test_tmpdir(t, name)
    delete(p.root)
    p.root = strings.clone(dir)
    lines := engine.ed_proto_handle(&p, `{"id":2,"op":"save","path":"s.vscene.json"}`)
    testing.expectf(t, strings.contains(lines[len(lines) - 1], `"ok":true`), "%s", lines[len(lines) - 1])
    return test_tmpfile(dir, "s.vscene.json")
}

// Volume enclosed by the triangles: right only when every face points out.
@(private="file")
volume :: proc(lv: ^engine.Scene_Level) -> (v: f32) {
    for t in lv.col.meshes[0].tris { v += linalg.dot(t.a, linalg.cross(t.b, t.c)) / 6 }
    return
}

@(private="file")
near :: proc(a, b: f32, eps: f32 = 0.01) -> bool { return abs(a - b) <= eps }

@(test)
test_scene_level_shapes :: proc(t: ^testing.T) {
    // 4 x 2 x 3 m: 24 m3 as a box, half of it as a ramp, (n + 1) / 2n of it as n steps
    Case :: struct { shape: string, part: engine.Scene_Level_Part, volume: f32 }
    for c in ([]Case{{"box", .Box, 24}, {"wall", .Wall, 24}, {"floor", .Floor, 24}, {"ramp", .Ramp, 12}, {"stairs", .Stairs, 15}}) {
        lv := engine.scene_level_load(saved(t, fmt.tprintf("lv_%s", c.shape), {{c.shape, {5, 1, -2}, {4, 2, 3}, 30, 4}}))
        defer engine.scene_level_destroy(&lv)
        testing.expect_value(t, lv.pieces, 1)
        testing.expectf(t, near(volume(&lv), c.volume, 0.02), "%s: volume %v, want %v", c.shape, volume(&lv), c.volume)
        testing.expectf(t, near(lv.lo.y, 0) && near(lv.hi.y, 2), "%s: %v..%v", c.shape, lv.lo, lv.hi)
        testing.expect_value(t, len(lv.model.prims), 1)
        testing.expect_value(t, lv.model.prims[0].material, int(c.part))
        for v in lv.model.prims[0].vertices { testing.expect(t, near(linalg.length(v.normal), 1)) }
    }
    // a mirrored piece still faces out
    m := engine.scene_level_load(saved(t, "lv_mirror", {{"ramp", {}, {-4, 2, 3}, 0, 0}}))
    defer engine.scene_level_destroy(&m)
    testing.expectf(t, near(volume(&m), 12, 0.02), "mirrored: %v", volume(&m))
}

@(test)
test_scene_level_empty_changes_nothing :: proc(t: ^testing.T) {
    missing := engine.scene_level_load("no/such/scene.vscene.json")
    bare := engine.scene_level_load(saved(t, "lv_bare", {}))
    for lv in ([]^engine.Scene_Level{&missing, &bare}) {
        testing.expect(t, engine.scene_level_empty(lv))
        w: engine.R3D_Collision_World
        testing.expect_value(t, engine.scene_level_collide(lv, &w, WORLD), -1)
        src := engine.Scene_Level_Source{level = lv}
        engine.scene_level_collide_moving(&src, &w)
        testing.expect_value(t, len(w.meshes) + len(w.sources), 0)
        testing.expect(t, !engine.scene_level_blocks(lv, {-100, -100, -100}, {100, 100, 100}))
        testing.expect_value(t, engine.scene_level_push(lv, {1, 2, 3}, 0.5, 1.8), [3]f32{1, 2, 3})
        _, ground := engine.scene_level_ground(lv, {0, 10, 0})
        testing.expect(t, !ground)
        engine.scene_level_draw(lv, nil, nil) // no renderer needed: nothing to draw
        engine.scene_level_destroy(lv)
    }
}

@(test)
test_scene_level_args :: proc(t: ^testing.T) {
    a := saved(t, "lv_args_a", {{"box", {}, {1, 1, 1}, 0, 0}})
    b := saved(t, "lv_args_b", {{"box", {3, 0, 0}, {1, 1, 1}, 0, 0}, {"wall", {6, 0, 0}, {1, 1, 1}, 0, 0}})
    one := engine.scene_level_load_args({"game", "--scene", a})
    two := engine.scene_level_load_args({"game", "--scene", a}, b)
    same := engine.scene_level_load_args({"game", "--scene", a}, a)
    testing.expect_value(t, one.pieces, 1)
    testing.expect_value(t, two.pieces, 3)
    testing.expect_value(t, same.pieces, 1)
    for lv in ([]^engine.Scene_Level{&one, &two, &same}) { engine.scene_level_destroy(lv) }
}

// The player controller on a level: up a ramp or stairs, and stopped by a wall.
@(test)
test_scene_level_walk :: proc(t: ^testing.T) {
    walk :: proc(t: ^testing.T, name: string, pieces: []Piece, offset: [3]f32) -> [3]f32 {
        lv := engine.scene_level_load(saved(t, name, pieces))
        defer engine.scene_level_destroy(&lv)
        src := engine.Scene_Level_Source{level = &lv, offset = offset}
        w: engine.R3D_Collision_World
        defer engine.r3d_world_destroy(&w)
        if offset == {} { engine.scene_level_collide(&lv, &w, WORLD) } else { engine.scene_level_collide_moving(&src, &w, WORLD) }
        k := engine.r3d_kcc_default()
        k.mask = WORLD
        engine.r3d_kcc_place(&k, &w, offset + {0, 0.2, 5})
        for _ in 0 ..< 60 * 4 { engine.r3d_kcc_step(&k, &w, {0, 0, -3}, 1.0 / 60) } // 12 m towards -z
        return k.pos - offset
    }
    floor := Piece{"floor", {0, -0.1, 0}, {20, 0.2, 40}, 0, 0}
    top := Piece{"floor", {0, 1.9, -9}, {20, 0.2, 12}, 0, 0} // its upper side at 2 m, from z -3 on
    for offset in ([][3]f32{{}, {1000, 0, -500}}) {
        up := walk(t, "lv_ramp", {floor, top, {"ramp", {0, 1, 0}, {4, 2, 6}, 0, 0}}, offset)
        testing.expectf(t, near(up.y, 2, 0.05) && up.z < -5, "ramp: %v", up)
        st := walk(t, "lv_stairs", {floor, top, {"stairs", {0, 1, 0}, {4, 2, 6}, 0, 8}}, offset)
        testing.expectf(t, near(st.y, 2, 0.05) && st.z < -5, "stairs: %v", st)
        wall := walk(t, "lv_wall", {floor, {"wall", {0, 1.5, 0}, {8, 3, 0.2}, 0, 0}}, offset)
        testing.expectf(t, near(wall.y, 0, 0.05) && near(wall.z, 0.5, 0.05), "wall: %v", wall)
    }
}

@(test)
test_scene_level_terrain :: proc(t: ^testing.T) {
    lv := engine.scene_level_load(saved(t, "lv_terrain", {}, terrain = true))
    defer engine.scene_level_destroy(&lv)
    testing.expect_value(t, lv.terrains, 1)
    testing.expect_value(t, lv.pieces, 0)
    flat, ok := engine.scene_level_ground(&lv, {-10, 20, -10})
    testing.expectf(t, ok && near(flat, 1), "flat: %v", flat)
    hill, _ := engine.scene_level_ground(&lv, {8, 20, 8})
    testing.expectf(t, near(hill, 4), "hill: %v", hill)
    _, off := engine.scene_level_ground(&lv, {100, 20, 0})
    testing.expect(t, !off)
    testing.expect(t, near(engine.scene_level_lift(&lv, {8, 2, 8}, 0.1).y, 4.1))
    // drawn just above where it is solid
    top := min(f32)
    for v in lv.model.prims[0].vertices { top = max(top, v.pos.y) }
    testing.expect(t, near(top, 4 + engine.SCENE_LEVEL_TERRAIN_LIFT, 0.001))
    // solid with the game's own mask, and only with that
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    engine.scene_level_collide(&lv, &w, WORLD)
    testing.expect(t, near(engine.r3d_ground_below(&w, {8, 20, 8}, WORLD), 4))
    testing.expect(t, math.is_inf(engine.r3d_ground_below(&w, {8, 20, 8}, WORLD << 1)))
}

@(test)
test_scene_level_grid_and_push :: proc(t: ^testing.T) {
    lv := engine.scene_level_load(saved(t, "lv_grid", {
        {"wall", {0, 1.5, 0}, {6, 3, 0.2}, 0, 0}, // thinner than a cell
        {"box", {20, 2, 0}, {8, 4, 8}, 0, 0}, // cells deep inside
        {"floor", {40, 0.1, 0}, {8, 0.2, 8}, 0, 0}, // low enough to step on
        {"ramp", {60, 2, 0}, {8, 4, 8}, 0, 0},
    }))
    defer engine.scene_level_destroy(&lv)
    cell :: proc(lv: ^engine.Scene_Level, x, z: f32) -> bool { return engine.scene_level_blocks(lv, {x, 0.4, z}, {x + 1, 1.8, z + 1}) }
    testing.expect(t, cell(&lv, 0, -0.5) && cell(&lv, 2, 0) && !cell(&lv, 0, 0.5) && !cell(&lv, 3, 0))
    testing.expect(t, cell(&lv, 20, 0) && cell(&lv, 16, -4) && !cell(&lv, 24, 0))
    testing.expect(t, !cell(&lv, 40, 0))
    testing.expect(t, cell(&lv, 60, -3) && !cell(&lv, 60, 5))

    p := engine.scene_level_push(&lv, {0, 0, 0.3}, 0.5, 1.8)
    testing.expectf(t, near(p.z, 0.61, 0.02) && near(p.x, 0) && p.y == 0, "out of the wall: %v", p)
    testing.expect_value(t, engine.scene_level_push(&lv, {40, 0, 0}, 0.5, 1.8), [3]f32{40, 0, 0})
    // a ball carried into the low floor comes out on top; one beside or above it stays
    testing.expect(t, near(engine.scene_level_lift(&lv, {40, 0.1, 0}, 0.11).y, 0.31, 0.001))
    testing.expect_value(t, engine.scene_level_lift(&lv, {46, 0.1, 0}, 0.11), [3]f32{46, 0.1, 0})
    testing.expect_value(t, engine.scene_level_lift(&lv, {40, 0.5, 0}, 0.11), [3]f32{40, 0.5, 0})

    // walking into the wall never crosses it
    q := [3]f32{0, 0, 3}
    for _ in 0 ..< 120 { q = engine.scene_level_push(&lv, q + {0, 0, -0.1}, 0.5, 1.8) }
    testing.expectf(t, q.z > 0.5, "crossed the wall: %v", q)
}
