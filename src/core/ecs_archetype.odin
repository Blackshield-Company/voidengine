package voidengine

// ============================================================================
// ecs_archetype — archetype (table) storage inside the one Ecs_World (genre
// Phase 6, docs/SCALE.md). Entities are grouped by their set of table
// components (the archetype's signature); each archetype keeps one
// contiguous column per component (structure of arrays) plus the entity of
// every row, so a system walks plain arrays and touches only the columns it
// asks for. Adding or removing a component moves the entity's row to the
// archetype with the new signature (the edge is cached); removing a row swaps
// the archetype's last row into the hole.
//
// A component type is stored either in a sparse-set pool (ecs.odin, the
// default, what Ent_World uses) or in tables: ecs_table_register(w, T) before
// its first add, or w.tables.by_default = true (ecs_init_tables) so every new
// type goes to tables. The same procs work for both: ecs_add / ecs_get /
// ecs_has / ecs_remove / ecs_count / ecs_destroy_entity / ecs_query /
// ecs_each2 / ecs_each3 / ecs_parallel_each route by the type's storage.
// Pointers from ecs_add / ecs_get stay valid until the next structural change
// (an add, remove, create with components or destroy).
//
// Table-only API: ecs_arch_query (matching archetypes), ecs_chunks (row
// ranges of at most `grain` rows over the matching archetypes),
// ecs_chunk_column / ecs_column (a typed slice of a column),
// ecs_parallel_chunks (chunks on the job system: the chunk list is built
// serially in archetype creation order, so results that only depend on the
// chunk are deterministic), and the command buffer (Ecs_Commands:
// ecs_defer_create / _add / _remove / _destroy, applied in record order by
// ecs_flush at a sync point; one buffer per worker, flushed in worker order).
// ============================================================================

import "base:runtime"
import "core:mem"
import "core:slice"

ECS_TABLE_MAX :: 128 // table component types per world

Ecs_Signature :: bit_set[0 ..< ECS_TABLE_MAX; u128]

// A column: rows of one component, contiguous, aligned to 64 bytes.
Ecs_Column :: struct {
    data: rawptr,
    size: int, // bytes per row
}

Ecs_Archetype :: struct {
    sig:      Ecs_Signature,
    comps:    [dynamic]int,        // table component ids, ascending
    cols:     [dynamic]Ecs_Column, // one per comps[i]
    col_of:   [ECS_TABLE_MAX]i16,  // component id -> column (-1 = absent)
    entities: [dynamic]Ecs_Entity, // row -> entity
    cap:      int,                 // rows the columns hold
    add_edge: map[int]int,         // component id -> archetype after adding it
    del_edge: map[int]int,         // component id -> archetype after removing it
}

Ecs_Table_Type :: struct {
    id:    typeid,
    size:  int,
    align: int,
}

Ecs_Location :: struct {
    arch: i32, // -1: in no archetype
    row:  i32,
}

Ecs_Tables :: struct {
    by_default: bool,                 // new component types go to tables
    types:      [dynamic]Ecs_Table_Type,
    type_id:    map[typeid]int,
    archs:      [dynamic]^Ecs_Archetype, // creation order; 0 = the empty archetype
    arch_of:    map[Ecs_Signature]int,
    loc:        [dynamic]Ecs_Location, // entity index -> row
    moves:      int,                   // archetype moves so far (stats)
}

// A world whose component types all go to tables (unless registered as
// sparse first by using a pool through ecs_pool).
ecs_init_tables :: proc(w: ^Ecs_World) {
    ecs_init(w)
    w.tables.by_default = true
}

// Store T in tables in this world (before its first add). Returns its id.
ecs_table_register :: proc(w: ^Ecs_World, $T: typeid) -> int {
    return ecs_table_register_raw(w, T, size_of(T), align_of(T))
}

ecs_table_register_raw :: proc(w: ^Ecs_World, t: typeid, size, align: int) -> int {
    tb := &w.tables
    if id, ok := tb.type_id[t]; ok { return id }
    assert(len(tb.types) < ECS_TABLE_MAX, "ecs: too many table component types")
    if len(tb.archs) == 0 { ecs_arch_get(w, {}) }
    append(&tb.types, Ecs_Table_Type{t, size, align})
    tb.type_id[t] = len(tb.types) - 1
    return len(tb.types) - 1
}

// Is T stored in tables? (A type used through a sparse pool first stays
// sparse.) Registers it when the world's default is tables.
ecs_is_table :: proc(w: ^Ecs_World, t: typeid, size := -1, align := 1) -> (id: int, ok: bool) {
    if i, found := w.tables.type_id[t]; found { return i, true }
    if !w.tables.by_default || size < 0 { return -1, false }
    if _, sparse := w.pools[t]; sparse { return -1, false }
    return ecs_table_register_raw(w, t, size, align), true
}

@(private = "file")
ecs_table_lookup :: proc "contextless" (w: ^Ecs_World, t: typeid) -> (int, bool) {
    if len(w.tables.types) == 0 { return -1, false }
    i, ok := w.tables.type_id[t]
    return i, ok
}

ecs_tables_destroy :: proc(w: ^Ecs_World) {
    tb := &w.tables
    for a in tb.archs {
        for c in a.cols { if c.data != nil { mem.free(c.data, runtime.heap_allocator()) } }
        delete(a.cols); delete(a.comps); delete(a.entities)
        delete(a.add_edge); delete(a.del_edge)
        free(a)
    }
    delete(tb.archs); delete(tb.types); delete(tb.type_id); delete(tb.arch_of); delete(tb.loc)
    tb^ = {}
}

// The archetype for a signature (created on first use).
ecs_arch_get :: proc(w: ^Ecs_World, sig: Ecs_Signature) -> int {
    tb := &w.tables
    if i, ok := tb.arch_of[sig]; ok { return i }
    a := new(Ecs_Archetype)
    a.sig = sig
    for &c in a.col_of { c = -1 }
    for id in 0 ..< ECS_TABLE_MAX {
        if id not_in sig { continue }
        a.col_of[id] = i16(len(a.comps))
        append(&a.comps, id)
        append(&a.cols, Ecs_Column{size = tb.types[id].size})
    }
    append(&tb.archs, a)
    tb.arch_of[sig] = len(tb.archs) - 1
    return len(tb.archs) - 1
}

@(private = "file")
ecs_arch_reserve :: proc(a: ^Ecs_Archetype, rows: int) {
    if rows <= a.cap { return }
    ncap := max(a.cap * 2, rows, 16)
    heap := runtime.heap_allocator()
    for &c in a.cols {
        if c.size == 0 { continue }
        nd, _ := mem.alloc(ncap * c.size, 64, heap)
        if c.data != nil {
            mem.copy_non_overlapping(nd, c.data, len(a.entities) * c.size)
            mem.free(c.data, heap)
        }
        c.data = nd
    }
    a.cap = ncap
}

// Zero-size components (tags) have no column data; their pointers point here
// so "has it" stays a non-nil pointer.
@(private)
ecs_zst: [16]u8

@(private = "file")
ecs_col_ptr :: #force_inline proc "contextless" (c: ^Ecs_Column, row: int) -> rawptr {
    if c.size == 0 { return &ecs_zst }
    return rawptr(uintptr(c.data) + uintptr(row * c.size))
}

// Append a row for e (components zeroed); returns the row.
@(private = "file")
ecs_arch_push :: proc(w: ^Ecs_World, ai: int, e: Ecs_Entity) -> int {
    a := w.tables.archs[ai]
    row := len(a.entities)
    ecs_arch_reserve(a, row + 1)
    append(&a.entities, e)
    for &c in a.cols { if c.size > 0 { mem.zero(ecs_col_ptr(&c, row), c.size) } }
    ecs_loc_set(w, e.index, {i32(ai), i32(row)})
    return row
}

// Remove a row, swapping the last row into it.
@(private = "file")
ecs_arch_swap_remove :: proc(w: ^Ecs_World, ai: int, row: int) {
    a := w.tables.archs[ai]
    last := len(a.entities) - 1
    if row != last {
        for &c in a.cols { if c.size > 0 { mem.copy_non_overlapping(ecs_col_ptr(&c, row), ecs_col_ptr(&c, last), c.size) } }
        moved := a.entities[last]
        a.entities[row] = moved
        w.tables.loc[moved.index] = {i32(ai), i32(row)}
    }
    pop(&a.entities)
}

@(private = "file")
ecs_loc_set :: proc(w: ^Ecs_World, index: u32, l: Ecs_Location) {
    for int(index) >= len(w.tables.loc) { append(&w.tables.loc, Ecs_Location{-1, -1}) }
    w.tables.loc[index] = l
}

ecs_loc :: proc "contextless" (w: ^Ecs_World, index: u32) -> Ecs_Location {
    if int(index) >= len(w.tables.loc) { return {-1, -1} }
    return w.tables.loc[index]
}

// Move e from its archetype to `to`, copying the shared columns; returns the new row.
@(private = "file")
ecs_arch_move :: proc(w: ^Ecs_World, e: Ecs_Entity, to: int) -> int {
    l := ecs_loc(w, e.index)
    if l.arch == i32(to) { return int(l.row) }
    row := ecs_arch_push(w, to, e)
    if l.arch >= 0 {
        from := w.tables.archs[l.arch]
        dst := w.tables.archs[to]
        for id, ci in from.comps {
            dc := dst.col_of[id]
            if dc < 0 || from.cols[ci].size == 0 { continue }
            mem.copy_non_overlapping(ecs_col_ptr(&dst.cols[dc], row), ecs_col_ptr(&from.cols[ci], int(l.row)), from.cols[ci].size)
        }
        ecs_arch_swap_remove(w, int(l.arch), int(l.row))
        w.tables.moves += 1
    }
    w.tables.loc[e.index] = {i32(to), i32(row)}
    return row
}

// Add (or overwrite) table component `id` on e from raw bytes. Returns a
// pointer to the component (valid until the next structural change).
ecs_table_add_raw :: proc(w: ^Ecs_World, e: Ecs_Entity, id: int, value: rawptr) -> rawptr {
    if !ecs_alive(w, e) { return nil }
    tb := &w.tables
    if len(tb.archs) == 0 { ecs_arch_get(w, {}) }
    l := ecs_loc(w, e.index)
    sig: Ecs_Signature
    if l.arch >= 0 { sig = tb.archs[l.arch].sig }
    row: int
    ai: int
    if id in sig {
        ai, row = int(l.arch), int(l.row)
    } else {
        from := l.arch >= 0 ? int(l.arch) : 0
        to, cached := tb.archs[from].add_edge[id]
        if !cached {
            to = ecs_arch_get(w, sig + {id})
            tb.archs[from].add_edge[id] = to
        }
        ai = to
        row = ecs_arch_move(w, e, to)
    }
    a := tb.archs[ai]
    c := &a.cols[a.col_of[id]]
    p := ecs_col_ptr(c, row)
    if c.size > 0 && value != nil { mem.copy(p, value, c.size) }
    return p
}

ecs_table_remove_id :: proc(w: ^Ecs_World, e: Ecs_Entity, id: int) -> bool {
    if !ecs_alive(w, e) { return false }
    tb := &w.tables
    l := ecs_loc(w, e.index)
    if l.arch < 0 { return false }
    from := tb.archs[l.arch]
    if id not_in from.sig { return false }
    to, cached := from.del_edge[id]
    if !cached {
        to = ecs_arch_get(w, from.sig - {id})
        tb.archs[l.arch].del_edge[id] = to
    }
    if to == 0 { // no table components left: leave the tables
        ecs_arch_swap_remove(w, int(l.arch), int(l.row))
        tb.loc[e.index] = {-1, -1}
        tb.moves += 1
        return true
    }
    ecs_arch_move(w, e, to)
    return true
}

ecs_table_get_id :: proc "contextless" (w: ^Ecs_World, e: Ecs_Entity, id: int) -> rawptr {
    if !ecs_alive(w, e) { return nil }
    l := ecs_loc(w, e.index)
    if l.arch < 0 { return nil }
    a := w.tables.archs[l.arch]
    ci := a.col_of[id]
    if ci < 0 { return nil }
    return ecs_col_ptr(&a.cols[ci], int(l.row))
}

// Drop e from the tables (ecs_destroy_entity calls it).
ecs_table_forget :: proc(w: ^Ecs_World, e: Ecs_Entity) {
    l := ecs_loc(w, e.index)
    if l.arch < 0 { return }
    ecs_arch_swap_remove(w, int(l.arch), int(l.row))
    w.tables.loc[e.index] = {-1, -1}
}

ecs_table_count_id :: proc(w: ^Ecs_World, id: int) -> (n: int) {
    for a in w.tables.archs { if id in a.sig { n += len(a.entities) } }
    return
}

// Typed helpers over the raw table procs.
ecs_table_add :: proc(w: ^Ecs_World, e: Ecs_Entity, value: $T) -> ^T {
    v := value
    id := ecs_table_register(w, T)
    return (^T)(ecs_table_add_raw(w, e, id, &v))
}

// ---------------------------------------------------------------------------
// Queries over archetypes
// ---------------------------------------------------------------------------

// The signature of a list of table types; ok = false when one of them is not
// a table type (nobody can have it in tables).
ecs_signature :: proc(w: ^Ecs_World, types: []typeid) -> (sig: Ecs_Signature, ok: bool) {
    for t in types {
        id, found := ecs_table_lookup(w, t)
        if !found { return {}, false }
        sig += {id}
    }
    return sig, true
}

// Archetypes holding every `with` type and none of `without`, in creation
// order, appended to out (cleared first). Empty archetypes are skipped.
ecs_arch_query :: proc(w: ^Ecs_World, out: ^[dynamic]^Ecs_Archetype, with: []typeid, without: []typeid = nil) {
    clear(out)
    need, ok := ecs_signature(w, with)
    if !ok { return }
    avoid: Ecs_Signature
    for t in without { if id, found := ecs_table_lookup(w, t); found { avoid += {id} } }
    for a in w.tables.archs {
        if len(a.entities) == 0 || !(need <= a.sig) || card(a.sig & avoid) > 0 { continue }
        append(out, a)
    }
}

// A typed view of a column of an archetype (empty when it has no T).
ecs_column :: proc(w: ^Ecs_World, a: ^Ecs_Archetype, $T: typeid) -> []T {
    id, ok := ecs_table_lookup(w, T)
    if !ok || a.col_of[id] < 0 { return nil }
    c := &a.cols[a.col_of[id]]
    if c.size == 0 { return ([^]T)(&ecs_zst)[:len(a.entities)] } // tags: no data
    return ([^]T)(c.data)[:len(a.entities)]
}

// A run of rows of one archetype.
Ecs_Chunk :: struct {
    arch:       ^Ecs_Archetype,
    start, end: int, // rows [start, end)
    index:      int, // the chunk's place in the list (deterministic)
}

ecs_chunk_column :: proc(w: ^Ecs_World, c: Ecs_Chunk, $T: typeid) -> []T {
    col := ecs_column(w, c.arch, T)
    if col == nil { return nil }
    return col[c.start:c.end]
}

ecs_chunk_entities :: proc "contextless" (c: Ecs_Chunk) -> []Ecs_Entity { return c.arch.entities[c.start:c.end] }

// Split the matching archetypes into chunks of at most `grain` rows
// (out cleared first).
ecs_chunks :: proc(w: ^Ecs_World, out: ^[dynamic]Ecs_Chunk, with: []typeid, without: []typeid = nil, grain := 1024) {
    clear(out)
    archs := make([dynamic]^Ecs_Archetype, 0, 16, context.temp_allocator)
    ecs_arch_query(w, &archs, with, without)
    g := max(grain, 1)
    for a in archs {
        for s := 0; s < len(a.entities); s += g {
            append(out, Ecs_Chunk{a, s, min(s + g, len(a.entities)), len(out)})
        }
    }
}

Ecs_Chunk_Proc :: proc(user: rawptr, w: ^Ecs_World, chunk: Ecs_Chunk)

// Runs body on every chunk of the matching archetypes on the job system
// (nil = serial, chunk order). The body may write the components of its own
// rows and read shared data; structural changes go to a command buffer per
// chunk or worker, flushed after.
ecs_parallel_chunks :: proc(w: ^Ecs_World, js: ^Job_System, with: []typeid, without: []typeid, grain: int, user: rawptr, body: Ecs_Chunk_Proc) -> int {
    chunks := make([dynamic]Ecs_Chunk, 0, 64, context.temp_allocator)
    ecs_chunks(w, &chunks, with, without, grain)
    Ctx :: struct { w: ^Ecs_World, chunks: []Ecs_Chunk, user: rawptr, body: Ecs_Chunk_Proc }
    ctx := Ctx{w, chunks[:], user, body}
    jobs_parallel_for(js, len(chunks), 1, &ctx, proc(raw: rawptr, start, end: int) {
        c := (^Ctx)(raw)
        for i in start ..< end { c.body(c.user, c.w, c.chunks[i]) }
    })
    return len(chunks)
}

// Entities in tables (any archetype).
ecs_table_entities :: proc(w: ^Ecs_World) -> (n: int) {
    for a in w.tables.archs { n += len(a.entities) }
    return
}

// Archetypes that hold at least one entity.
ecs_arch_live :: proc(w: ^Ecs_World) -> (n: int) {
    for a in w.tables.archs { if len(a.entities) > 0 { n += 1 } }
    return
}

// ---------------------------------------------------------------------------
// Command buffer: structural changes recorded during iteration, applied in
// record order at a sync point. Entities created through the buffer are
// pending (ecs_defer_create's handle) until the flush; later commands in the
// same buffer may target them.
// ---------------------------------------------------------------------------

Ecs_Cmd_Kind :: enum u8 { Create, Destroy, Add, Remove }

Ecs_Cmd :: struct {
    kind:   Ecs_Cmd_Kind,
    entity: Ecs_Entity, // or a pending handle (gen == ECS_PENDING)
    type:   typeid,
    size:   int,
    align:  int,
    offset: int, // into bytes (Add)
}

ECS_PENDING :: max(u32) - 1

ecs_entity_pending :: proc "contextless" (e: Ecs_Entity) -> bool { return e.gen == ECS_PENDING }

// A new entity, created at the flush. Returns a pending handle for later
// commands of this buffer.
ecs_defer_create :: proc(c: ^Ecs_Commands) -> Ecs_Entity {
    h := Ecs_Entity{u32(c.pending), ECS_PENDING}
    c.pending += 1
    append(&c.ops, Ecs_Cmd{kind = .Create, entity = h})
    return h
}

ecs_defer_add :: proc(c: ^Ecs_Commands, e: Ecs_Entity, value: $T) {
    v := value
    off := len(c.bytes)
    off = (off + 15) &~ 15
    when size_of(T) > 0 { // a tag carries no bytes
        resize(&c.bytes, off + size_of(T))
        mem.copy(&c.bytes[off], &v, size_of(T))
    }
    append(&c.ops, Ecs_Cmd{kind = .Add, entity = e, type = T, size = size_of(T), align = align_of(T), offset = off})
}

ecs_defer_remove :: proc(c: ^Ecs_Commands, e: Ecs_Entity, $T: typeid) {
    append(&c.ops, Ecs_Cmd{kind = .Remove, entity = e, type = T})
}

// Commands recorded (destroys included).
ecs_commands_len :: proc "contextless" (c: ^Ecs_Commands) -> int { return len(c.ops) + len(c.destroy) }

@(private = "file")
ecs_cmd_resolve :: proc(made: []Ecs_Entity, e: Ecs_Entity) -> Ecs_Entity {
    if e.gen == ECS_PENDING { return int(e.index) < len(made) ? made[e.index] : {} }
    return e
}

// Applies the typed / created commands (ecs_flush calls it before the
// destroys queued by ecs_defer_destroy). Returns how many applied.
ecs_flush_ops :: proc(w: ^Ecs_World, c: ^Ecs_Commands) -> (n: int) {
    if len(c.ops) == 0 { return }
    made := make([dynamic]Ecs_Entity, 0, c.pending, context.temp_allocator)
    for op in c.ops {
        e := ecs_cmd_resolve(made[:], op.entity)
        switch op.kind {
        case .Create:
            append(&made, ecs_create(w))
            n += 1
        case .Destroy:
            if ecs_destroy_entity(w, e) { n += 1 }
        case .Add:
            if ecs_add_raw(w, e, op.type, op.size, op.align, op.size > 0 ? &c.bytes[op.offset] : nil) != nil { n += 1 }
        case .Remove:
            if ecs_remove_raw(w, e, op.type) { n += 1 }
        }
    }
    clear(&c.ops)
    clear(&c.bytes)
    c.pending = 0
    return
}

// Several buffers (one per worker or chunk), applied in slice order.
ecs_flush_all :: proc(w: ^Ecs_World, bufs: []Ecs_Commands) -> (n: int) {
    for &b in bufs { n += ecs_flush(w, &b) }
    return
}

// Type-erased add: tables when the type is a table type, else a sparse pool
// that already exists for it (a sparse type never added before cannot be
// made from raw bytes; register it or add it typed once).
ecs_add_raw :: proc(w: ^Ecs_World, e: Ecs_Entity, t: typeid, size, align: int, value: rawptr) -> rawptr {
    if !ecs_alive(w, e) { return nil }
    if id, ok := ecs_is_table(w, t, size, align); ok { return ecs_table_add_raw(w, e, id, value) }
    raw, ok := w.pools[t]
    if !ok { return nil }
    base := (^Ecs_Pool_Base)(raw)
    if base.add_raw == nil { return nil }
    return base.add_raw(raw, e, value)
}

ecs_remove_raw :: proc(w: ^Ecs_World, e: Ecs_Entity, t: typeid) -> bool {
    if !ecs_alive(w, e) { return false }
    if id, ok := ecs_table_lookup(w, t); ok { return ecs_table_remove_id(w, e, id) }
    raw, ok := w.pools[t]
    if !ok { return false }
    base := (^Ecs_Pool_Base)(raw)
    if !base.has(raw, e.index) { return false }
    base.remove(raw, e.index)
    return true
}

// Sorted copy of the live archetype signatures' sizes (debug views).
ecs_arch_sizes :: proc(w: ^Ecs_World, allocator := context.temp_allocator) -> []int {
    out := make([dynamic]int, 0, len(w.tables.archs), allocator)
    for a in w.tables.archs { if len(a.entities) > 0 { append(&out, len(a.entities)) } }
    slice.reverse_sort(out[:])
    return out[:]
}
