package voidengine

// ============================================================================
// ecs — data-oriented entities (G6): generational ids and one sparse-set pool
// per component type. Components of a type sit packed in one array, so a
// system walks them linearly; add / remove / lookup are O(1); removing swaps
// the last element into the hole. A stale id (destroyed, slot reused) is
// rejected by its generation. This sits next to the per-entity map in
// engine.odin (`Entity`, `entity_*`), which keeps working unchanged for
// small scenes; games with thousands of things use this one.
// Systems: ecs_each2 / ecs_each3 (typed joins), ecs_query (any with / without
// set, type-erased), ecs_parallel_each (chunks on the job system), and
// Ecs_Commands to defer destroys until after an iteration.
// This is the engine's recommended entity storage; entity.odin (Ent_World)
// adds names, hierarchy, transforms and scene spawning on top. See
// docs/ENTITIES.md.
// ============================================================================

Ecs_Entity :: struct {
    index: u32,
    gen:   u32, // 0 is never a live generation, so Ecs_Entity{} is "none"
}

@(private="file")
ECS_NONE :: max(u32)

// Type-erased head of every pool: lets the world drop an entity from pools
// it does not know the type of.
Ecs_Pool_Base :: struct {
    remove:  proc(pool: rawptr, index: u32),
    destroy: proc(pool: rawptr),
    has:     proc(pool: rawptr, index: u32) -> bool,
    dense:   proc(pool: rawptr) -> []Ecs_Entity, // the entities holding this component, packed
    add_raw: proc(pool: rawptr, e: Ecs_Entity, value: rawptr) -> rawptr, // add / overwrite from bytes (command buffers)
}

Ecs_Pool :: struct($T: typeid) {
    using base: Ecs_Pool_Base,
    sparse:     [dynamic]u32,        // entity index -> dense slot (ECS_NONE = absent)
    entities:   [dynamic]Ecs_Entity, // dense slot -> entity
    data:       [dynamic]T,          // dense slot -> component
}

Ecs_World :: struct {
    gens:      [dynamic]u32,
    free:      [dynamic]u32,
    pools:     map[typeid]rawptr,
    pool_list: [dynamic]rawptr, // creation order (deterministic teardown)
    alive:     int,
    tables:    Ecs_Tables, // archetype storage for table component types (ecs_archetype.odin)
}

ecs_init :: proc(w: ^Ecs_World) {
    w.pools = make(map[typeid]rawptr)
}

ecs_destroy :: proc(w: ^Ecs_World) {
    for p in w.pool_list { (^Ecs_Pool_Base)(p).destroy(p) }
    ecs_tables_destroy(w)
    delete(w.pool_list)
    delete(w.pools)
    delete(w.gens)
    delete(w.free)
    w^ = {}
}

ecs_create :: proc(w: ^Ecs_World) -> Ecs_Entity {
    w.alive += 1
    if n := len(w.free); n > 0 {
        idx := w.free[n - 1]
        pop(&w.free)
        return {idx, w.gens[idx]}
    }
    append(&w.gens, 1)
    return {u32(len(w.gens) - 1), 1}
}

ecs_alive :: proc "contextless" (w: ^Ecs_World, e: Ecs_Entity) -> bool {
    return e.gen != 0 && int(e.index) < len(w.gens) && w.gens[e.index] == e.gen
}

// Destroys the entity and all its components; the id goes stale.
ecs_destroy_entity :: proc(w: ^Ecs_World, e: Ecs_Entity) -> bool {
    if !ecs_alive(w, e) { return false }
    for p in w.pool_list { (^Ecs_Pool_Base)(p).remove(p, e.index) }
    ecs_table_forget(w, e)
    w.gens[e.index] += 1
    if w.gens[e.index] == 0 { w.gens[e.index] = 1 }
    append(&w.free, e.index)
    w.alive -= 1
    return true
}

// The pool for T (created on first use).
ecs_pool :: proc(w: ^Ecs_World, $T: typeid) -> ^Ecs_Pool(T) {
    if p, ok := w.pools[T]; ok { return (^Ecs_Pool(T))(p) }
    pool := new(Ecs_Pool(T))
    pool.remove = proc(raw: rawptr, index: u32) { ecs_pool_remove((^Ecs_Pool(T))(raw), index) }
    pool.destroy = proc(raw: rawptr) {
        p := (^Ecs_Pool(T))(raw)
        delete(p.sparse); delete(p.entities); delete(p.data)
        free(p)
    }
    pool.has = proc(raw: rawptr, index: u32) -> bool {
        p := (^Ecs_Pool(T))(raw)
        return int(index) < len(p.sparse) && p.sparse[index] != ECS_NONE
    }
    pool.dense = proc(raw: rawptr) -> []Ecs_Entity { return (^Ecs_Pool(T))(raw).entities[:] }
    pool.add_raw = proc(raw: rawptr, e: Ecs_Entity, value: rawptr) -> rawptr {
        if value == nil { zero: T; return ecs_pool_put((^Ecs_Pool(T))(raw), e, zero) } // a tag (no bytes)
        return ecs_pool_put((^Ecs_Pool(T))(raw), e, (^T)(value)^)
    }
    w.pools[T] = pool
    append(&w.pool_list, pool)
    return pool
}

@(private="file")
ecs_pool_remove :: proc(p: ^Ecs_Pool($T), index: u32) -> bool {
    if int(index) >= len(p.sparse) || p.sparse[index] == ECS_NONE { return false }
    slot := p.sparse[index]
    last := u32(len(p.data) - 1)
    if slot != last {
        p.data[slot] = p.data[last]
        p.entities[slot] = p.entities[last]
        p.sparse[p.entities[slot].index] = slot
    }
    pop(&p.data)
    pop(&p.entities)
    p.sparse[index] = ECS_NONE
    return true
}

// Adds (or overwrites) T on e; returns a pointer valid until the pool grows
// or a T is removed.
ecs_add :: proc(w: ^Ecs_World, e: Ecs_Entity, value: $T) -> ^T {
    if !ecs_alive(w, e) { return nil }
    if id, ok := ecs_is_table(w, T, size_of(T), align_of(T)); ok {
        v := value
        return (^T)(ecs_table_add_raw(w, e, id, &v))
    }
    return ecs_pool_put(ecs_pool(w, T), e, value)
}

@(private="file")
ecs_pool_put :: proc(p: ^Ecs_Pool($T), e: Ecs_Entity, value: T) -> ^T {
    for int(e.index) >= len(p.sparse) { append(&p.sparse, ECS_NONE) }
    if s := p.sparse[e.index]; s != ECS_NONE {
        p.data[s] = value
        return &p.data[s]
    }
    p.sparse[e.index] = u32(len(p.data))
    append(&p.entities, e)
    append(&p.data, value)
    return &p.data[len(p.data) - 1]
}

ecs_get :: proc(w: ^Ecs_World, e: Ecs_Entity, $T: typeid) -> ^T {
    if !ecs_alive(w, e) { return nil }
    if len(w.tables.types) > 0 {
        if id, ok := w.tables.type_id[T]; ok { return (^T)(ecs_table_get_id(w, e, id)) }
    }
    raw, ok := w.pools[T]
    if !ok { return nil }
    p := (^Ecs_Pool(T))(raw)
    if int(e.index) >= len(p.sparse) || p.sparse[e.index] == ECS_NONE { return nil }
    when size_of(T) == 0 { return (^T)(&ecs_zst) } // a tag: no data, but present
    return &p.data[p.sparse[e.index]]
}

ecs_has :: proc(w: ^Ecs_World, e: Ecs_Entity, $T: typeid) -> bool { return ecs_get(w, e, T) != nil }

ecs_remove :: proc(w: ^Ecs_World, e: Ecs_Entity, $T: typeid) -> bool {
    if !ecs_alive(w, e) { return false }
    if len(w.tables.types) > 0 {
        if id, ok := w.tables.type_id[T]; ok { return ecs_table_remove_id(w, e, id) }
    }
    raw, ok := w.pools[T]
    if !ok { return false }
    return ecs_pool_remove((^Ecs_Pool(T))(raw), e.index)
}

ecs_count :: proc(w: ^Ecs_World, $T: typeid) -> int {
    if len(w.tables.types) > 0 {
        if id, ok := w.tables.type_id[T]; ok { return ecs_table_count_id(w, id) }
    }
    raw, ok := w.pools[T]
    return ok ? len((^Ecs_Pool(T))(raw).data) : 0
}

// Calls f for every entity that has both A and B, walking the smaller pool.
// Do not add or remove A / B inside f (queue structural changes instead).
ecs_each2 :: proc(w: ^Ecs_World, $A, $B: typeid, user: rawptr, f: proc(user: rawptr, e: Ecs_Entity, a: ^A, b: ^B)) {
    if ecs_any_table(w, {A, B}) {
        if ecs_all_table(w, {A, B}) { // archetype walk: matching tables, row order
            archs := make([dynamic]^Ecs_Archetype, 0, 16, context.temp_allocator)
            ecs_arch_query(w, &archs, {A, B})
            for arch in archs {
                ca, cb := ecs_column(w, arch, A), ecs_column(w, arch, B)
                for i in 0 ..< len(arch.entities) { f(user, arch.entities[i], &ca[i], &cb[i]) }
            }
            return
        }
        ents := make([dynamic]Ecs_Entity, 0, 64, context.temp_allocator)
        ecs_query(w, &ents, {A, B})
        for e in ents { f(user, e, ecs_get(w, e, A), ecs_get(w, e, B)) }
        return
    }
    pa := ecs_pool(w, A)
    pb := ecs_pool(w, B)
    if len(pa.data) <= len(pb.data) {
        for i in 0 ..< len(pa.data) {
            e := pa.entities[i]
            if int(e.index) < len(pb.sparse) && pb.sparse[e.index] != ECS_NONE { f(user, e, &pa.data[i], &pb.data[pb.sparse[e.index]]) }
        }
    } else {
        for i in 0 ..< len(pb.data) {
            e := pb.entities[i]
            if int(e.index) < len(pa.sparse) && pa.sparse[e.index] != ECS_NONE { f(user, e, &pa.data[pa.sparse[e.index]], &pb.data[i]) }
        }
    }
}

// Calls f for every entity that has A, B and C, walking the smallest pool.
// Same rule as ecs_each2: no structural changes to A / B / C inside f.
ecs_each3 :: proc(w: ^Ecs_World, $A, $B, $C: typeid, user: rawptr, f: proc(user: rawptr, e: Ecs_Entity, a: ^A, b: ^B, c: ^C)) {
    if ecs_any_table(w, {A, B, C}) {
        if ecs_all_table(w, {A, B, C}) {
            archs := make([dynamic]^Ecs_Archetype, 0, 16, context.temp_allocator)
            ecs_arch_query(w, &archs, {A, B, C})
            for arch in archs {
                ca, cb, cc := ecs_column(w, arch, A), ecs_column(w, arch, B), ecs_column(w, arch, C)
                for i in 0 ..< len(arch.entities) { f(user, arch.entities[i], &ca[i], &cb[i], &cc[i]) }
            }
            return
        }
        ents := make([dynamic]Ecs_Entity, 0, 64, context.temp_allocator)
        ecs_query(w, &ents, {A, B, C})
        for e in ents { f(user, e, ecs_get(w, e, A), ecs_get(w, e, B), ecs_get(w, e, C)) }
        return
    }
    pa, pb, pc := ecs_pool(w, A), ecs_pool(w, B), ecs_pool(w, C)
    smallest := pa.entities[:]
    if len(pb.entities) < len(smallest) { smallest = pb.entities[:] }
    if len(pc.entities) < len(smallest) { smallest = pc.entities[:] }
    for i := 0; i < len(smallest); i += 1 {
        e := smallest[i]
        ia, ib, ic := ecs_slot(pa, e.index), ecs_slot(pb, e.index), ecs_slot(pc, e.index)
        if ia == ECS_NONE || ib == ECS_NONE || ic == ECS_NONE { continue }
        f(user, e, &pa.data[ia], &pb.data[ib], &pc.data[ic])
    }
}

@(private="file")
ecs_slot :: proc "contextless" (p: ^Ecs_Pool($T), index: u32) -> u32 {
    return int(index) < len(p.sparse) ? p.sparse[index] : ECS_NONE
}

// ---------------------------------------------------------------------------
// Queries by component set, without knowing the types at the call site's
// iteration: every entity that has all of `with` and none of `without`,
// appended to `out` (cleared first) in the dense order of the smallest `with`
// pool. A type that never had a pool counts as "nobody has it".
//   ecs_query(&w, &list, {Position, Velocity}, {Frozen})
// ---------------------------------------------------------------------------

ecs_query :: proc(w: ^Ecs_World, out: ^[dynamic]Ecs_Entity, with: []typeid, without: []typeid = nil) {
    clear(out)
    if len(with) == 0 { return }
    if ecs_any_table(w, with) || ecs_any_table(w, without) { ecs_query_mixed(w, out, with, without); return }
    base := (^Ecs_Pool_Base)(nil)
    for t in with {
        raw, ok := w.pools[t]
        if !ok { return } // nobody has it
        b := (^Ecs_Pool_Base)(raw)
        if base == nil || len(b.dense(raw)) < len(base.dense(base)) { base = b }
    }
    outer: for e in base.dense(base) {
        for t in with {
            raw := w.pools[t]
            if raw != base && !(^Ecs_Pool_Base)(raw).has(raw, e.index) { continue outer }
        }
        for t in without {
            raw, ok := w.pools[t]
            if ok && (^Ecs_Pool_Base)(raw).has(raw, e.index) { continue outer }
        }
        append(out, e)
    }
}

// Deferred structural changes: queue them while iterating, apply after
// (ecs_archetype.odin adds create / add / remove: ecs_defer_create,
// ecs_defer_add, ecs_defer_remove).
Ecs_Commands :: struct {
    destroy: [dynamic]Ecs_Entity, // destroys queued straight onto the list (applied after ops)
    ops:     [dynamic]Ecs_Cmd,    // every recorded command, in record order
    bytes:   [dynamic]u8,         // component values of Add commands
    pending: int,                 // entities ecs_defer_create made so far
}

ecs_defer_destroy :: proc(c: ^Ecs_Commands, e: Ecs_Entity) { append(&c.ops, Ecs_Cmd{kind = .Destroy, entity = e}) }

// Applies the queue in record order (stale or repeated ids are skipped);
// returns how many commands applied (for destroys only: entities destroyed).
ecs_flush :: proc(w: ^Ecs_World, c: ^Ecs_Commands) -> (n: int) {
    n = ecs_flush_ops(w, c)
    for e in c.destroy { if ecs_destroy_entity(w, e) { n += 1 } }
    clear(&c.destroy)
    return
}

ecs_commands_destroy :: proc(c: ^Ecs_Commands) { delete(c.destroy); delete(c.ops); delete(c.bytes); c^ = {} }

// Runs f over every A in parallel chunks on the job system (nil = serial).
// f may only touch its own component (and read shared data): the chunks run
// at the same time.
ecs_parallel_each :: proc(w: ^Ecs_World, js: ^Job_System, $A: typeid, grain: int, user: rawptr, f: proc(user: rawptr, e: Ecs_Entity, a: ^A)) {
    if ecs_any_table(w, {A}) {
        Tctx :: struct { user: rawptr, f: proc(user: rawptr, e: Ecs_Entity, a: ^A) }
        tc := Tctx{user, f}
        ecs_parallel_chunks(w, js, {A}, nil, grain, &tc, proc(raw: rawptr, w: ^Ecs_World, c: Ecs_Chunk) {
            t := (^Tctx)(raw)
            col := ecs_chunk_column(w, c, A)
            ents := ecs_chunk_entities(c)
            for i in 0 ..< len(col) { t.f(t.user, ents[i], &col[i]) }
        })
        return
    }
    Ctx :: struct { pool: ^Ecs_Pool(A), user: rawptr, f: proc(user: rawptr, e: Ecs_Entity, a: ^A) }
    ctx := Ctx{ecs_pool(w, A), user, f}
    jobs_parallel_for(js, len(ctx.pool.data), grain, &ctx, proc(raw: rawptr, start, end: int) {
        c := (^Ctx)(raw)
        for i in start ..< end { c.f(c.user, c.pool.entities[i], &c.pool.data[i]) }
    })
}

// Is any / every type of the list stored in tables?
ecs_any_table :: proc(w: ^Ecs_World, types: []typeid) -> bool {
    if len(w.tables.types) == 0 { return false }
    for t in types { if _, ok := w.tables.type_id[t]; ok { return true } }
    return false
}

ecs_all_table :: proc(w: ^Ecs_World, types: []typeid) -> bool {
    for t in types { if _, ok := w.tables.type_id[t]; !ok { return false } }
    return true
}

// Has e a component of type t, in either storage?
ecs_has_type :: proc(w: ^Ecs_World, e: Ecs_Entity, t: typeid) -> bool {
    if !ecs_alive(w, e) { return false }
    if id, ok := w.tables.type_id[t]; ok {
        l := ecs_loc(w, e.index)
        return l.arch >= 0 && id in w.tables.archs[l.arch].sig
    }
    raw, ok := w.pools[t]
    return ok && (^Ecs_Pool_Base)(raw).has(raw, e.index)
}

// ecs_query when table types are involved: walk the matching archetypes when
// every `with` type is a table type, else the smallest sparse pool; then test
// the rest per entity.
@(private="file")
ecs_query_mixed :: proc(w: ^Ecs_World, out: ^[dynamic]Ecs_Entity, with: []typeid, without: []typeid) {
    sparse_with := make([dynamic]typeid, 0, len(with), context.temp_allocator)
    table_with := make([dynamic]typeid, 0, len(with), context.temp_allocator)
    for t in with {
        if _, ok := w.tables.type_id[t]; ok { append(&table_with, t); continue }
        if _, ok := w.pools[t]; !ok { return } // nobody has it
        append(&sparse_with, t)
    }
    if len(sparse_with) == 0 {
        archs := make([dynamic]^Ecs_Archetype, 0, 16, context.temp_allocator)
        ecs_arch_query(w, &archs, table_with[:])
        for a in archs {
            next: for e in a.entities {
                for t in without { if ecs_has_type(w, e, t) { continue next } }
                append(out, e)
            }
        }
        return
    }
    base := (^Ecs_Pool_Base)(nil)
    for t in sparse_with {
        raw := w.pools[t]
        b := (^Ecs_Pool_Base)(raw)
        if base == nil || len(b.dense(raw)) < len(base.dense(base)) { base = b }
    }
    outer: for e in base.dense(base) {
        for t in with { if !ecs_has_type(w, e, t) { continue outer } }
        for t in without { if ecs_has_type(w, e, t) { continue outer } }
        append(out, e)
    }
}
