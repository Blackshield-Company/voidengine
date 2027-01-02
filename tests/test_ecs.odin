package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file") Pos :: struct { p: [2]f32 }
@(private="file") Vel :: struct { v: [2]f32 }
@(private="file") Tag :: struct { name: string }

@(private="file")
move :: proc(user: rawptr, e: engine.Ecs_Entity, p: ^Pos, v: ^Vel) {
    p.p += v.v * (^f32)(user)^
}

@(test)
test_ecs_sparse_sets :: proc(t: ^testing.T) {
    w: engine.Ecs_World
    engine.ecs_init(&w)
    defer engine.ecs_destroy(&w)
    a := engine.ecs_create(&w)
    b := engine.ecs_create(&w)
    c := engine.ecs_create(&w)
    engine.ecs_add(&w, a, Pos{{0, 0}})
    engine.ecs_add(&w, a, Vel{{1, 0}})
    engine.ecs_add(&w, b, Pos{{5, 5}})               // no velocity: does not move
    engine.ecs_add(&w, c, Vel{{0, 2}})               // no position: skipped
    engine.ecs_add(&w, c, Pos{{1, 1}})
    engine.ecs_add(&w, b, Tag{"b"})
    dt: f32 = 0.5
    engine.ecs_each2(&w, Pos, Vel, &dt, move)
    testing.expect_value(t, engine.ecs_get(&w, a, Pos).p, [2]f32{0.5, 0})
    testing.expect_value(t, engine.ecs_get(&w, b, Pos).p, [2]f32{5, 5})
    testing.expect_value(t, engine.ecs_get(&w, c, Pos).p, [2]f32{1, 2})
    // overwrite, remove (swap-with-last keeps the others intact)
    engine.ecs_add(&w, a, Pos{{9, 9}})
    testing.expect_value(t, engine.ecs_count(&w, Pos), 3)
    testing.expect(t, engine.ecs_remove(&w, a, Pos))
    testing.expect(t, !engine.ecs_remove(&w, a, Pos))
    testing.expect(t, !engine.ecs_has(&w, a, Pos) && engine.ecs_has(&w, a, Vel))
    testing.expect_value(t, engine.ecs_get(&w, c, Pos).p, [2]f32{1, 2})
    testing.expect_value(t, engine.ecs_get(&w, b, Tag).name, "b")
    // destroy: components gone, the id goes stale, the slot is reused with a new generation
    testing.expect(t, engine.ecs_destroy_entity(&w, b))
    testing.expect(t, !engine.ecs_alive(&w, b) && engine.ecs_get(&w, b, Pos) == nil && engine.ecs_count(&w, Tag) == 0)
    testing.expect(t, !engine.ecs_destroy_entity(&w, b))
    d := engine.ecs_create(&w)
    testing.expect(t, d.index == b.index && d.gen != b.gen)
    testing.expect(t, engine.ecs_add(&w, b, Pos{}) == nil) // stale id writes nothing
    testing.expect(t, engine.ecs_get(&w, d, Pos) == nil)
    testing.expect(t, !engine.ecs_alive(&w, engine.Ecs_Entity{}))
    testing.expect_value(t, w.alive, 3)
}

@(test)
test_ecs_scale :: proc(t: ^testing.T) {
    w: engine.Ecs_World
    engine.ecs_init(&w)
    defer engine.ecs_destroy(&w)
    N :: 50_000
    ents := make([]engine.Ecs_Entity, N)
    defer delete(ents)
    for i in 0 ..< N {
        ents[i] = engine.ecs_create(&w)
        engine.ecs_add(&w, ents[i], Pos{{f32(i), 0}})
        if i % 2 == 0 { engine.ecs_add(&w, ents[i], Vel{{0, 1}}) }
    }
    // destroy every third, then step: only live movers move
    for i := 0; i < N; i += 3 { engine.ecs_destroy_entity(&w, ents[i]) }
    dt: f32 = 1
    engine.ecs_each2(&w, Pos, Vel, &dt, move)
    moved, still := 0, 0
    for i in 0 ..< N {
        p := engine.ecs_get(&w, ents[i], Pos)
        if i % 3 == 0 { testing.expect(t, p == nil); continue }
        testing.expect(t, p != nil && p.p.x == f32(i))
        if p.p.y == 1 { moved += 1 } else { still += 1 }
    }
    // live: i % 3 != 0; movers: also even
    exp_moved := 0
    for i in 0 ..< N { if i % 3 != 0 && i % 2 == 0 { exp_moved += 1 } }
    testing.expect_value(t, moved, exp_moved)
    testing.expect_value(t, moved + still, N - (N + 2) / 3)
    testing.expect_value(t, engine.ecs_count(&w, Pos), N - (N + 2) / 3)
}
