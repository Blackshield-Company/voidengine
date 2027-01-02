package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file") TPos :: struct { x, y: f32 }
@(private="file") TVel :: struct { x, y: f32 }
@(private="file") THp :: struct { v: int }
@(private="file") TTag :: struct {}
@(private="file") TBig :: struct { m: [16]f32, id: u64 }
@(private="file") TSparse :: struct { v: int }

// Adding and removing components moves rows between archetypes and keeps
// every value; the swapped-in row keeps its own data too.
@(test)
test_ecs_archetype_moves_keep_data :: proc(t: ^testing.T) {
    w: engine.Ecs_World
    engine.ecs_init_tables(&w)
    defer engine.ecs_destroy(&w)
    ents: [dynamic]engine.Ecs_Entity
    defer delete(ents)
    for i in 0 ..< 300 {
        e := engine.ecs_create(&w)
        append(&ents, e)
        engine.ecs_add(&w, e, TPos{f32(i), f32(-i)})
        if i % 2 == 0 { engine.ecs_add(&w, e, TVel{f32(i) * 0.5, 1}) }
        if i % 3 == 0 { engine.ecs_add(&w, e, THp{i * 10}) }
        if i % 5 == 0 { engine.ecs_add(&w, e, TBig{id = u64(i) * 7}) }
    }
    testing.expect(t, engine.ecs_arch_live(&w) >= 6, "expected several archetypes")
    // churn: remove and re-add in mixed orders
    for e, i in ents {
        if i % 4 == 0 { engine.ecs_remove(&w, e, TPos) }
        if i % 6 == 0 { engine.ecs_remove(&w, e, TVel); engine.ecs_add(&w, e, TVel{-1, -2}) }
        if i % 7 == 0 { engine.ecs_add(&w, e, TTag{}) }
    }
    bad := 0
    for e, i in ents {
        p := engine.ecs_get(&w, e, TPos)
        if i % 4 == 0 { if p != nil { bad += 1 } } else if p == nil || p.x != f32(i) || p.y != f32(-i) { bad += 1 }
        v := engine.ecs_get(&w, e, TVel)
        switch {
        case i % 6 == 0: if v == nil || v.x != -1 || v.y != -2 { bad += 1 }
        case i % 2 == 0: if v == nil || v.x != f32(i) * 0.5 { bad += 1 }
        case: if v != nil { bad += 1 }
        }
        h := engine.ecs_get(&w, e, THp)
        if (i % 3 == 0) != (h != nil) || (h != nil && h.v != i * 10) { bad += 1 }
        b := engine.ecs_get(&w, e, TBig)
        if (i % 5 == 0) != (b != nil) || (b != nil && b.id != u64(i) * 7) { bad += 1 }
        if engine.ecs_has(&w, e, TTag) != (i % 7 == 0) { bad += 1 }
    }
    testing.expect_value(t, bad, 0)
    testing.expect_value(t, engine.ecs_count(&w, TPos), 300 - 75)
    // destroy drops the row and the swapped row stays right
    for e, i in ents { if i % 9 == 0 { engine.ecs_destroy_entity(&w, e) } }
    for e, i in ents {
        if i % 9 == 0 { testing.expect(t, engine.ecs_get(&w, e, THp) == nil); continue }
        if h := engine.ecs_get(&w, e, THp); h != nil && h.v != i * 10 { bad += 1 }
    }
    testing.expect_value(t, bad, 0)
    // an entity with every table component removed leaves the tables
    e := engine.ecs_create(&w)
    engine.ecs_add(&w, e, THp{1})
    engine.ecs_remove(&w, e, THp)
    testing.expect_value(t, engine.ecs_loc(&w, e.index).arch, i32(-1))
    testing.expect(t, engine.ecs_alive(&w, e))
}

// ecs_query / each2 / each3 on table types agree with a brute-force check,
// with and without exclusions, and sparse and table types mix.
@(test)
test_ecs_archetype_queries :: proc(t: ^testing.T) {
    w: engine.Ecs_World
    engine.ecs_init(&w)
    defer engine.ecs_destroy(&w)
    engine.ecs_table_register(&w, TPos)
    engine.ecs_table_register(&w, TVel)
    engine.ecs_table_register(&w, THp)
    rng := engine.rng_make(5)
    ents: [dynamic]engine.Ecs_Entity
    defer delete(ents)
    for i in 0 ..< 800 {
        e := engine.ecs_create(&w)
        append(&ents, e)
        if engine.rng_chance(&rng, 0.7) { engine.ecs_add(&w, e, TPos{f32(i), 0}) }
        if engine.rng_chance(&rng, 0.5) { engine.ecs_add(&w, e, TVel{f32(i), 0}) }
        if engine.rng_chance(&rng, 0.3) { engine.ecs_add(&w, e, THp{i}) }
        if engine.rng_chance(&rng, 0.4) { engine.ecs_add(&w, e, TSparse{i}) } // a sparse pool
    }
    for e, i in ents { if i % 11 == 0 { engine.ecs_destroy_entity(&w, e) } else if i % 13 == 0 { engine.ecs_remove(&w, e, TVel) } }
    out: [dynamic]engine.Ecs_Entity
    defer delete(out)
    count :: proc(w: ^engine.Ecs_World, ents: []engine.Ecs_Entity, f: proc(w: ^engine.Ecs_World, e: engine.Ecs_Entity) -> bool) -> (n: int) {
        for e in ents { if engine.ecs_alive(w, e) && f(w, e) { n += 1 } }
        return
    }
    engine.ecs_query(&w, &out, {TPos, TVel}, {THp})
    testing.expect_value(t, len(out), count(&w, ents[:], proc(w: ^engine.Ecs_World, e: engine.Ecs_Entity) -> bool {
        return engine.ecs_has(w, e, TPos) && engine.ecs_has(w, e, TVel) && !engine.ecs_has(w, e, THp)
    }))
    engine.ecs_query(&w, &out, {TPos, TSparse}, {TVel})
    testing.expect_value(t, len(out), count(&w, ents[:], proc(w: ^engine.Ecs_World, e: engine.Ecs_Entity) -> bool {
        return engine.ecs_has(w, e, TPos) && engine.ecs_has(w, e, TSparse) && !engine.ecs_has(w, e, TVel)
    }))
    engine.ecs_query(&w, &out, {TSparse}, {TPos})
    testing.expect_value(t, len(out), count(&w, ents[:], proc(w: ^engine.Ecs_World, e: engine.Ecs_Entity) -> bool {
        return engine.ecs_has(w, e, TSparse) && !engine.ecs_has(w, e, TPos)
    }))
    C :: struct { n, bad: int }
    c: C
    engine.ecs_each3(&w, TPos, TVel, THp, &c, proc(user: rawptr, e: engine.Ecs_Entity, p: ^TPos, v: ^TVel, h: ^THp) {
        k := (^C)(user)
        k.n += 1
        if p.x != v.x || int(p.x) != h.v || int(e.index) != h.v { k.bad += 1 }
    })
    engine.ecs_query(&w, &out, {TPos, TVel, THp})
    testing.expect_value(t, c.n, len(out))
    testing.expect_value(t, c.bad, 0)
    c = {}
    engine.ecs_each2(&w, TPos, TSparse, &c, proc(user: rawptr, e: engine.Ecs_Entity, p: ^TPos, s: ^TSparse) {
        k := (^C)(user)
        k.n += 1
        if int(p.x) != s.v { k.bad += 1 }
    })
    engine.ecs_query(&w, &out, {TPos, TSparse})
    testing.expect_value(t, c.n, len(out))
    testing.expect_value(t, c.bad, 0)
    // the archetype query sees the same rows
    archs: [dynamic]^engine.Ecs_Archetype
    defer delete(archs)
    engine.ecs_arch_query(&w, &archs, {TPos, TVel})
    rows := 0
    for a in archs { rows += len(a.entities) }
    engine.ecs_query(&w, &out, {TPos, TVel})
    testing.expect_value(t, rows, len(out))
}

// Commands apply in record order: add then remove leaves nothing, remove then
// add leaves the value; pending entities from ecs_defer_create get their
// components; destroys of stale ids are skipped.
@(test)
test_ecs_command_buffer_order :: proc(t: ^testing.T) {
    w: engine.Ecs_World
    engine.ecs_init_tables(&w)
    defer engine.ecs_destroy(&w)
    a := engine.ecs_create(&w)
    b := engine.ecs_create(&w)
    engine.ecs_add(&w, a, THp{1})
    engine.ecs_add(&w, b, THp{2})
    cmd: engine.Ecs_Commands
    defer engine.ecs_commands_destroy(&cmd)
    engine.ecs_defer_add(&cmd, a, TVel{3, 4})
    engine.ecs_defer_remove(&cmd, a, TVel) // a: added then removed
    engine.ecs_defer_remove(&cmd, b, THp)
    engine.ecs_defer_add(&cmd, b, THp{20}) // b: removed then added back
    n1 := engine.ecs_defer_create(&cmd)
    engine.ecs_defer_add(&cmd, n1, TPos{7, 8})
    engine.ecs_defer_add(&cmd, n1, THp{99})
    n2 := engine.ecs_defer_create(&cmd)
    engine.ecs_defer_add(&cmd, n2, TPos{1, 1})
    engine.ecs_defer_destroy(&cmd, n2) // a pending entity destroyed in the same flush
    engine.ecs_defer_destroy(&cmd, a)
    engine.ecs_defer_destroy(&cmd, a) // stale
    testing.expect_value(t, engine.ecs_count(&w, TPos), 0) // nothing applied yet
    applied := engine.ecs_flush(&w, &cmd)
    testing.expect_value(t, applied, 12 - 1) // every command but the stale destroy
    testing.expect(t, !engine.ecs_alive(&w, a))
    hb := engine.ecs_get(&w, b, THp)
    testing.expect(t, hb != nil && hb.v == 20)
    out: [dynamic]engine.Ecs_Entity
    defer delete(out)
    engine.ecs_query(&w, &out, {TPos, THp})
    testing.expect_value(t, len(out), 1)
    if len(out) == 1 {
        p := engine.ecs_get(&w, out[0], TPos)
        testing.expect(t, p.x == 7 && p.y == 8)
    }
    testing.expect_value(t, engine.ecs_count(&w, TPos), 1)
    testing.expect_value(t, engine.ecs_commands_len(&cmd), 0)
    // tags (no bytes) through the buffer, last in it too, in tables and in a sparse pool
    engine.ecs_defer_add(&cmd, b, TPos{1, 2})
    engine.ecs_defer_add(&cmd, b, TTag{})
    engine.ecs_add(&w, b, TSparse{1})
    engine.ecs_flush(&w, &cmd)
    testing.expect(t, engine.ecs_has(&w, b, TTag))
    s: engine.Ecs_World
    engine.ecs_init(&s)
    defer engine.ecs_destroy(&s)
    STag :: struct {}
    se := engine.ecs_create(&s)
    engine.ecs_add(&s, se, STag{}) // the sparse pool exists
    se2 := engine.ecs_create(&s)
    engine.ecs_defer_add(&cmd, se2, STag{})
    engine.ecs_flush(&s, &cmd)
    testing.expect(t, engine.ecs_has(&s, se2, STag))
}

@(private="file")
integrate :: proc(user: rawptr, w: ^engine.Ecs_World, c: engine.Ecs_Chunk) {
    ps := engine.ecs_chunk_column(w, c, TPos)
    vs := engine.ecs_chunk_column(w, c, TVel)
    for i in 0 ..< len(ps) {
        for _ in 0 ..< 4 {
            ps[i].x += vs[i].x * 0.016
            ps[i].y += vs[i].y * 0.016
            vs[i].y -= 0.1
        }
    }
}

// Parallel chunk iteration equals the serial walk, bit for bit, and two
// worlds built the same way iterate in the same order (determinism).
@(test)
test_ecs_parallel_chunks_equal_serial :: proc(t: ^testing.T) {
    build :: proc(w: ^engine.Ecs_World) {
        engine.ecs_init_tables(w)
        for i in 0 ..< 20_000 {
            e := engine.ecs_create(w)
            engine.ecs_add(w, e, TPos{f32(i % 97), f32(i % 31)})
            engine.ecs_add(w, e, TVel{f32(i % 13) - 6, f32(i % 7)})
            if i % 3 == 0 { engine.ecs_add(w, e, THp{i}) }
            if i % 10 == 0 { engine.ecs_add(w, e, TTag{}) }
        }
    }
    hash :: proc(w: ^engine.Ecs_World) -> u64 {
        h := u64(1469598103934665603)
        archs: [dynamic]^engine.Ecs_Archetype
        defer delete(archs)
        engine.ecs_arch_query(w, &archs, {TPos})
        for a in archs {
            ps := engine.ecs_column(w, a, TPos)
            for p, i in ps {
                h = (h ~ u64(transmute(u32)p.x) ~ u64(transmute(u32)p.y) << 32 ~ u64(a.entities[i].index)) * 1099511628211
            }
        }
        return h
    }
    a, b: engine.Ecs_World
    build(&a)
    build(&b)
    defer engine.ecs_destroy(&a)
    defer engine.ecs_destroy(&b)
    testing.expect_value(t, hash(&a), hash(&b))
    js: engine.Job_System
    engine.jobs_init(&js, 4)
    defer engine.jobs_destroy(&js)
    for _ in 0 ..< 3 {
        na := engine.ecs_parallel_chunks(&a, nil, {TPos, TVel}, nil, 512, nil, integrate)
        nb := engine.ecs_parallel_chunks(&b, &js, {TPos, TVel}, nil, 512, nil, integrate)
        testing.expect_value(t, na, nb)
        testing.expect(t, na > 4, "expected several chunks")
    }
    testing.expect_value(t, hash(&a), hash(&b))
    // ecs_parallel_each on a table type takes the chunk path
    bump :: proc(user: rawptr, e: engine.Ecs_Entity, h: ^THp) { h.v = h.v * 3 + int(e.index) }
    engine.ecs_parallel_each(&a, nil, THp, 256, nil, bump)
    engine.ecs_parallel_each(&b, &js, THp, 256, nil, bump)
    out: [dynamic]engine.Ecs_Entity
    defer delete(out)
    engine.ecs_query(&a, &out, {THp})
    same := engine.ecs_count(&a, THp) == engine.ecs_count(&b, THp)
    for e in out {
        ha, hb := engine.ecs_get(&a, e, THp), engine.ecs_get(&b, e, THp)
        if hb == nil || ha.v != hb.v { same = false }
    }
    testing.expect(t, same, "parallel each differs from serial")
    // per-chunk command buffers flushed in chunk order give the same world
    Ctx :: struct { bufs: []engine.Ecs_Commands }
    run :: proc(w: ^engine.Ecs_World, js: ^engine.Job_System) -> u64 {
        chunks: [dynamic]engine.Ecs_Chunk
        defer delete(chunks)
        engine.ecs_chunks(w, &chunks, {THp}, nil, 300)
        bufs := make([]engine.Ecs_Commands, len(chunks))
        defer { for &b in bufs { engine.ecs_commands_destroy(&b) }; delete(bufs) }
        ctx := Ctx{bufs}
        engine.ecs_parallel_chunks(w, js, {THp}, nil, 300, &ctx, proc(user: rawptr, w: ^engine.Ecs_World, c: engine.Ecs_Chunk) {
            k := (^Ctx)(user)
            hs := engine.ecs_chunk_column(w, c, THp)
            ents := engine.ecs_chunk_entities(c)
            for h, i in hs {
                if h.v % 4 == 0 { engine.ecs_defer_remove(&k.bufs[c.index], ents[i], TVel) }
                if h.v % 5 == 0 {
                    n := engine.ecs_defer_create(&k.bufs[c.index])
                    engine.ecs_defer_add(&k.bufs[c.index], n, TPos{f32(h.v), 0})
                }
            }
        })
        engine.ecs_flush_all(w, bufs)
        return hash(w)
    }
    testing.expect_value(t, run(&a, nil), run(&b, &js))
    testing.expect_value(t, engine.ecs_count(&a, TVel), engine.ecs_count(&b, TVel))
}
