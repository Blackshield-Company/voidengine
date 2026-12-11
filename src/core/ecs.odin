package voidengine

// ============================================================================
// ecs — data-oriented entities (G6): generational ids and one sparse-set pool
// per component type. Components of a type sit packed in one array, so a
// system walks them linearly; add / remove / lookup are O(1); removing swaps
// the last element into the hole. A stale id (destroyed, slot reused) is
// rejected by its generation. This sits next to the per-entity map in
// engine.odin (`Entity`, `entity_*`), which keeps working unchanged for
// small scenes; games with thousands of things use this one.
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
}

ecs_init :: proc(w: ^Ecs_World) {
    w.pools = make(map[typeid]rawptr)
}

ecs_destroy :: proc(w: ^Ecs_World) {
    for p in w.pool_list { (^Ecs_Pool_Base)(p).destroy(p) }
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
    p := ecs_pool(w, T)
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
    raw, ok := w.pools[T]
    if !ok { return nil }
    p := (^Ecs_Pool(T))(raw)
    if int(e.index) >= len(p.sparse) || p.sparse[e.index] == ECS_NONE { return nil }
    return &p.data[p.sparse[e.index]]
}

ecs_has :: proc(w: ^Ecs_World, e: Ecs_Entity, $T: typeid) -> bool { return ecs_get(w, e, T) != nil }

ecs_remove :: proc(w: ^Ecs_World, e: Ecs_Entity, $T: typeid) -> bool {
    if !ecs_alive(w, e) { return false }
    raw, ok := w.pools[T]
    if !ok { return false }
    return ecs_pool_remove((^Ecs_Pool(T))(raw), e.index)
}

ecs_count :: proc(w: ^Ecs_World, $T: typeid) -> int {
    raw, ok := w.pools[T]
    return ok ? len((^Ecs_Pool(T))(raw).data) : 0
}

// Calls f for every entity that has both A and B, walking the smaller pool.
// Do not add or remove A / B inside f (queue structural changes instead).
ecs_each2 :: proc(w: ^Ecs_World, $A, $B: typeid, user: rawptr, f: proc(user: rawptr, e: Ecs_Entity, a: ^A, b: ^B)) {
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
