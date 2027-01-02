package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file") QA :: struct { v: int }
@(private="file") QB :: struct { v: int }
@(private="file") QC :: struct { v: int }
@(private="file") Never :: struct { x: u8 }

// ecs_query / ecs_each3 agree with a brute-force check on a random world;
// a type with no pool means nobody has it.
@(test)
test_ecs_query_matches_brute_force :: proc(t: ^testing.T) {
    w: engine.Ecs_World
    engine.ecs_init(&w)
    defer engine.ecs_destroy(&w)
    rng := engine.rng_make(77)
    ents: [dynamic]engine.Ecs_Entity
    defer delete(ents)
    for i in 0 ..< 600 {
        e := engine.ecs_create(&w)
        append(&ents, e)
        if engine.rng_chance(&rng, 0.6) { engine.ecs_add(&w, e, QA{i}) }
        if engine.rng_chance(&rng, 0.5) { engine.ecs_add(&w, e, QB{i}) }
        if engine.rng_chance(&rng, 0.3) { engine.ecs_add(&w, e, QC{i}) }
    }
    // churn: destroy some, strip components from others
    for e, i in ents {
        if i % 7 == 0 { engine.ecs_destroy_entity(&w, e) } else if i % 5 == 0 { engine.ecs_remove(&w, e, QA) }
    }
    out: [dynamic]engine.Ecs_Entity
    defer delete(out)
    engine.ecs_query(&w, &out, {QA, QB}, {QC})
    want := 0
    for e in ents {
        if engine.ecs_alive(&w, e) && engine.ecs_has(&w, e, QA) && engine.ecs_has(&w, e, QB) && !engine.ecs_has(&w, e, QC) { want += 1 }
    }
    testing.expect_value(t, len(out), want)
    for e in out { testing.expect(t, engine.ecs_has(&w, e, QA) && engine.ecs_has(&w, e, QB) && !engine.ecs_has(&w, e, QC)) }
    engine.ecs_query(&w, &out, {QA, Never})
    testing.expect_value(t, len(out), 0)
    engine.ecs_query(&w, &out, {QC}, {Never})
    testing.expect_value(t, len(out), engine.ecs_count(&w, QC))
    // each3 visits exactly the A & B & C entities, with their own components
    Count :: struct { n, bad: int }
    c: Count
    engine.ecs_each3(&w, QA, QB, QC, &c, proc(user: rawptr, e: engine.Ecs_Entity, a: ^QA, b: ^QB, cc: ^QC) {
        k := (^Count)(user)
        k.n += 1
        if a.v != b.v || b.v != cc.v || int(e.index) != a.v { k.bad += 1 }
    })
    engine.ecs_query(&w, &out, {QA, QB, QC})
    testing.expect_value(t, c.n, len(out))
    testing.expect_value(t, c.bad, 0)
}

// Destroys queued during an iteration apply afterwards; the parallel each
// over the job system gives the same result as the serial one.
@(test)
test_ecs_commands_and_parallel_each :: proc(t: ^testing.T) {
    w: engine.Ecs_World
    engine.ecs_init(&w)
    defer engine.ecs_destroy(&w)
    for i in 0 ..< 5000 {
        e := engine.ecs_create(&w)
        engine.ecs_add(&w, e, QA{i})
        if i % 3 == 0 { engine.ecs_add(&w, e, QB{i}) }
    }
    cmd: engine.Ecs_Commands
    defer engine.ecs_commands_destroy(&cmd)
    Ctx :: struct { cmd: ^engine.Ecs_Commands, seen: int }
    ctx := Ctx{cmd = &cmd}
    engine.ecs_each2(&w, QA, QB, &ctx, proc(user: rawptr, e: engine.Ecs_Entity, a: ^QA, b: ^QB) {
        c := (^Ctx)(user)
        c.seen += 1
        if a.v % 2 == 0 { engine.ecs_defer_destroy(c.cmd, e); engine.ecs_defer_destroy(c.cmd, e) } // twice: second is stale
    })
    testing.expect_value(t, ctx.seen, 1667)
    testing.expect_value(t, engine.ecs_flush(&w, &cmd), 834)
    testing.expect_value(t, engine.ecs_count(&w, QB), 1667 - 834)
    testing.expect_value(t, engine.ecs_count(&w, QA), 5000 - 834)
    // parallel vs serial
    js: engine.Job_System
    engine.jobs_init(&js, 4)
    defer engine.jobs_destroy(&js)
    bump :: proc(user: rawptr, e: engine.Ecs_Entity, a: ^QA) { a.v = a.v * 3 + int(e.index) }
    serial: [dynamic]int
    defer delete(serial)
    engine.ecs_parallel_each(&w, nil, QA, 64, nil, bump)
    pool := engine.ecs_pool(&w, QA)
    for d in pool.data { append(&serial, d.v) }
    // undo, then run in parallel
    for &d, i in pool.data { d.v = (d.v - int(pool.entities[i].index)) / 3 }
    engine.ecs_parallel_each(&w, &js, QA, 64, nil, bump)
    same := len(pool.data) == len(serial)
    for d, i in pool.data { if d.v != serial[i] { same = false } }
    testing.expect(t, same, "parallel each differs from serial")
}
