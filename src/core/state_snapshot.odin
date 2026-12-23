package voidengine

// ============================================================================
// State snapshot: write and read plain simulation state by its type, so a
// world with dozens of fields (a rigid-body world with its warm-start cache, a
// camera, a game's own actor list) is captured whole, with no field list to
// forget to extend. Built on serialize.odin; the bytes go wherever those of
// the hand-written *_write procs go: saves, rollback, playtest clips.
//
//   if err := ser_write_state(&w, &sim.bodies); err != "" { ... }   // "bodies[].owner: a pointer"
//   ok := ser_read_state(&r, &sim.bodies)
//
// Plain state is numbers, booleans, enums, bit sets, vectors, matrices,
// arrays, structs, unions and dynamic arrays of those. Slices keep the length
// they have. Padding is never written, so the same state always gives the same
// bytes and ser_hash of them is a state hash. Pointers, procs, strings and
// maps are refused by name (a map's order depends on where it was allocated,
// so it does not belong in a deterministic step): write those by hand, by id,
// or tag a field that is not simulation state with `state:"-"` and it is
// skipped on both sides.
//
// Reading fills the value in place: dynamic arrays are resized with their own
// allocator, skipped fields keep what they hold. A layout fingerprint in front
// refuses state written by a build whose type differs: a field, an enum value
// or a union variant added, renamed or moved. A failed read can leave
// the value half filled; restore into a state you are ready to drop.
// ============================================================================

import "base:runtime"
import "core:fmt"
import "core:reflect"

@(private = "file")
STATE_MAX_DEPTH :: 16

// Appends v^ to w. err names the first field that is not plain state (temp
// allocator) and nothing is appended then; "" is success. It depends on the
// type alone, never on the values: a type that works once always works.
ser_write_state :: proc(w: ^Ser_Writer, v: ^$T) -> (err: string) {
    return ser_write_state_raw(w, v, type_info_of(T))
}

// Fills v^ from what ser_write_state wrote for the same type. False on short,
// damaged or differently laid out data (r.err is set too).
ser_read_state :: proc(r: ^Ser_Reader, v: ^$T) -> bool {
    return ser_read_state_raw(r, v, type_info_of(T))
}

ser_write_state_raw :: proc(w: ^Ser_Writer, data: rawptr, ti: ^runtime.Type_Info) -> (err: string) {
    if err = state_refusal(ti, 0); err != "" { return }
    ser_write_u64(w, state_layout(ti, 0xcbf29ce484222325, 0))
    state_put(w, data, ti)
    return
}

ser_read_state_raw :: proc(r: ^Ser_Reader, data: rawptr, ti: ^runtime.Type_Info) -> bool {
    if state_refusal(ti, 0) != "" { r.err = true }
    if ser_read_u64(r) != state_layout(ti, 0xcbf29ce484222325, 0) { r.err = true }
    return !r.err && state_get(r, data, ti)
}

@(private = "file")
state_skipped :: proc(tag: string) -> bool {
    v, ok := reflect.struct_tag_lookup(reflect.Struct_Tag(tag), "state")
    return ok && v == "-"
}

// One value whose bytes are all state: no padding, nothing to follow.
@(private = "file")
state_flat :: proc(ti: ^runtime.Type_Info) -> bool {
    base := runtime.type_info_base(ti)
    #partial switch info in base.variant {
    case runtime.Type_Info_Integer, runtime.Type_Info_Rune, runtime.Type_Info_Float, runtime.Type_Info_Complex,
         runtime.Type_Info_Quaternion, runtime.Type_Info_Boolean, runtime.Type_Info_Enum, runtime.Type_Info_Bit_Set,
         runtime.Type_Info_Bit_Field:
        return true
    case runtime.Type_Info_Matrix:
        return state_flat(info.elem) && info.elem_stride * info.elem_size * (info.layout == .Row_Major ? info.row_count : info.column_count) == base.size &&
            info.elem_stride == (info.layout == .Row_Major ? info.column_count : info.row_count)
    case runtime.Type_Info_Simd_Vector: return state_flat(info.elem) && info.elem_size * info.count == base.size
    case runtime.Type_Info_Array: return state_flat(info.elem)
    case runtime.Type_Info_Enumerated_Array: return state_flat(info.elem)
    case runtime.Type_Info_Struct:
        if .raw_union in info.flags { return false }
        sum := 0
        for i in 0 ..< int(info.field_count) {
            if state_skipped(info.tags[i]) || !state_flat(info.types[i]) { return false }
            sum += info.types[i].size
        }
        return sum == base.size
    }
    return false
}

// Where a type holds something that is not plain state: "list[].target: a
// pointer" (temp allocator), "" when it is all plain.
@(private = "file")
state_refusal :: proc(ti: ^runtime.Type_Info, depth: int) -> string {
    base := runtime.type_info_base(ti)
    if state_flat(base) || depth > STATE_MAX_DEPTH { return "" }
    at :: proc(name, e: string) -> string { return e == "" ? "" : fmt.tprintf("%s%s%s", name, e[0] == '[' || e[0] == ':' ? "" : ".", e) }
    #partial switch info in base.variant {
    case runtime.Type_Info_Array: return at("[]", state_refusal(info.elem, depth + 1))
    case runtime.Type_Info_Enumerated_Array: return at("[]", state_refusal(info.elem, depth + 1))
    case runtime.Type_Info_Dynamic_Array: return at("[]", state_refusal(info.elem, depth + 1))
    case runtime.Type_Info_Slice: return at("[]", state_refusal(info.elem, depth + 1))
    case runtime.Type_Info_Struct:
        if .raw_union in info.flags { return ": a raw union" }
        for i in 0 ..< int(info.field_count) {
            if state_skipped(info.tags[i]) { continue }
            if e := state_refusal(info.types[i], depth + 1); e != "" { return at(info.names[i], e) }
        }
        return ""
    case runtime.Type_Info_Union:
        if reflect.type_info_union_is_pure_maybe(info) { return ": a pointer" }
        for v in info.variants { if e := state_refusal(v, depth + 1); e != "" { return e } }
        return ""
    case runtime.Type_Info_Pointer, runtime.Type_Info_Multi_Pointer: return ": a pointer"
    case runtime.Type_Info_Procedure: return ": a proc"
    case runtime.Type_Info_String: return ": a string"
    case runtime.Type_Info_Map: return ": a map"
    }
    return fmt.tprintf(": %v is not plain state", ti.id)
}

// The fewest bytes a value of this type takes, so that a count can be checked
// against the data that is left before memory is taken for it.
@(private = "file")
state_min_size :: proc(ti: ^runtime.Type_Info) -> int {
    base := runtime.type_info_base(ti)
    if state_flat(base) { return base.size }
    #partial switch info in base.variant {
    case runtime.Type_Info_Array: return info.count * state_min_size(info.elem)
    case runtime.Type_Info_Enumerated_Array: return info.count * state_min_size(info.elem)
    case runtime.Type_Info_Struct:
        sum := 0
        for i in 0 ..< int(info.field_count) { if !state_skipped(info.tags[i]) { sum += state_min_size(info.types[i]) } }
        return sum
    case runtime.Type_Info_Union:
        if !info.no_nil || len(info.variants) == 0 { return 1 }
        least := max(int)
        for v in info.variants { least = min(least, state_min_size(v)) }
        return 1 + least
    }
    return 1 // a list: its count
}

@(private = "file")
state_put_n :: proc(w: ^Ser_Writer, data: rawptr, n, stride: int, elem: ^runtime.Type_Info) {
    if n <= 0 { return }
    if state_flat(elem) && stride == elem.size { append(&w.buf, ..([^]u8)(data)[:n * stride]); return }
    for i in 0 ..< n { state_put(w, rawptr(uintptr(data) + uintptr(i * stride)), elem) }
}

// data's type passed state_refusal.
@(private = "file")
state_put :: proc(w: ^Ser_Writer, data: rawptr, ti: ^runtime.Type_Info) {
    base := runtime.type_info_base(ti)
    if state_flat(base) { append(&w.buf, ..([^]u8)(data)[:base.size]); return }
    #partial switch info in base.variant {
    case runtime.Type_Info_Array: state_put_n(w, data, info.count, info.elem_size, info.elem)
    case runtime.Type_Info_Enumerated_Array: state_put_n(w, data, info.count, info.elem_size, info.elem)
    case runtime.Type_Info_Dynamic_Array:
        a := (^runtime.Raw_Dynamic_Array)(data)
        ser_write_uvar(w, u64(a.len))
        // elements with nothing to write (every field skipped) take a byte each, so the count can still be checked
        if state_min_size(info.elem) == 0 { for _ in 0 ..< a.len { append(&w.buf, 0) }; return }
        state_put_n(w, a.data, a.len, info.elem_size, info.elem)
    case runtime.Type_Info_Slice:
        a := (^runtime.Raw_Slice)(data)
        ser_write_uvar(w, u64(a.len))
        state_put_n(w, a.data, a.len, info.elem_size, info.elem)
    case runtime.Type_Info_Struct:
        for i in 0 ..< int(info.field_count) {
            if !state_skipped(info.tags[i]) { state_put(w, rawptr(uintptr(data) + info.offsets[i]), info.types[i]) }
        }
    case runtime.Type_Info_Union:
        tag := reflect.get_union_variant_raw_tag(any{data, base.id})
        ser_write_uvar(w, u64(tag))
        if v := state_variant(info, tag); v != nil { state_put(w, data, v) }
    case: panic("ser_write_state: not plain state")
    }
}

@(private = "file")
state_variant :: proc(info: runtime.Type_Info_Union, tag: i64) -> ^runtime.Type_Info {
    i := info.no_nil ? tag : tag - 1
    return i >= 0 && i < i64(len(info.variants)) ? info.variants[i] : nil
}

@(private = "file")
state_get_n :: proc(r: ^Ser_Reader, data: rawptr, n, stride: int, elem: ^runtime.Type_Info) -> bool {
    if n <= 0 { return !r.err }
    if state_flat(elem) && stride == elem.size { return state_get_bytes(r, data, n * stride) }
    for i in 0 ..< n {
        if !state_get(r, rawptr(uintptr(data) + uintptr(i * stride)), elem) { return false }
    }
    return true
}

@(private = "file")
state_get_bytes :: proc(r: ^Ser_Reader, data: rawptr, n: int) -> bool {
    if r.err || n > len(r.data) - r.pos { r.err = true; return false }
    copy(([^]u8)(data)[:n], r.data[r.pos:][:n])
    r.pos += n
    return true
}

@(private = "file")
state_get :: proc(r: ^Ser_Reader, data: rawptr, ti: ^runtime.Type_Info) -> bool {
    base := runtime.type_info_base(ti)
    if state_flat(base) { return state_get_bytes(r, data, base.size) }
    #partial switch info in base.variant {
    case runtime.Type_Info_Array: return state_get_n(r, data, info.count, info.elem_size, info.elem)
    case runtime.Type_Info_Enumerated_Array: return state_get_n(r, data, info.count, info.elem_size, info.elem)
    case runtime.Type_Info_Dynamic_Array:
        a := (^runtime.Raw_Dynamic_Array)(data)
        n := ser_read_uvar(r)
        // a damaged count cannot ask for more elements than the data left could hold
        least := state_min_size(info.elem)
        if r.err || n > u64((len(r.data) - r.pos) / max(least, 1)) { r.err = true; return false }
        for i in int(n) ..< a.len { state_free(rawptr(uintptr(a.data) + uintptr(i * info.elem_size)), info.elem) }
        if runtime._resize_dynamic_array(a, info.elem_size, info.elem.align, int(n), true) != nil { r.err = true; return false }
        if least == 0 { r.pos += int(n); return true }
        return state_get_n(r, a.data, a.len, info.elem_size, info.elem)
    case runtime.Type_Info_Slice:
        a := (^runtime.Raw_Slice)(data)
        if ser_read_uvar(r) != u64(a.len) { r.err = true; return false }
        return state_get_n(r, a.data, a.len, info.elem_size, info.elem)
    case runtime.Type_Info_Struct:
        for i in 0 ..< int(info.field_count) {
            if state_skipped(info.tags[i]) { continue }
            if !state_get(r, rawptr(uintptr(data) + info.offsets[i]), info.types[i]) { return false }
        }
        return !r.err
    case runtime.Type_Info_Union:
        tag := i64(ser_read_uvar(r))
        v := state_variant(info, tag)
        if r.err || (v == nil && (tag != 0 || info.no_nil)) { r.err = true; return false }
        u := any{data, base.id}
        if reflect.get_union_variant_raw_tag(u) != tag { // another variant: start it from zero
            state_free(data, base)
            runtime.mem_zero(data, base.size)
            reflect.set_union_variant_raw_tag(u, tag)
        }
        return v == nil || state_get(r, data, v)
    }
    r.err = true
    return false
}

// Frees the dynamic arrays inside a value that is about to be dropped.
@(private = "file")
state_free :: proc(data: rawptr, ti: ^runtime.Type_Info) {
    base := runtime.type_info_base(ti)
    if state_flat(base) { return }
    each :: proc(data: rawptr, n, stride: int, elem: ^runtime.Type_Info) {
        if state_flat(elem) { return }
        for i in 0 ..< n { state_free(rawptr(uintptr(data) + uintptr(i * stride)), elem) }
    }
    #partial switch info in base.variant {
    case runtime.Type_Info_Array: each(data, info.count, info.elem_size, info.elem)
    case runtime.Type_Info_Enumerated_Array: each(data, info.count, info.elem_size, info.elem)
    case runtime.Type_Info_Dynamic_Array:
        a := (^runtime.Raw_Dynamic_Array)(data)
        each(a.data, a.len, info.elem_size, info.elem)
        if a.data != nil { runtime.mem_free_with_size(a.data, a.cap * info.elem_size, a.allocator) }
        a.data, a.len, a.cap = nil, 0, 0
    case runtime.Type_Info_Struct:
        for i in 0 ..< int(info.field_count) {
            if !state_skipped(info.tags[i]) { state_free(rawptr(uintptr(data) + info.offsets[i]), info.types[i]) }
        }
    case runtime.Type_Info_Union:
        if v := state_variant(info, reflect.get_union_variant_raw_tag(any{data, base.id})); v != nil { state_free(data, v) }
    }
}

// A fingerprint of everything the bytes and their meaning depend on: kinds,
// sizes, signedness, field names, enum names and values, union variants.
@(private = "file")
state_layout :: proc(ti: ^runtime.Type_Info, seed: u64, depth: int) -> u64 {
    base := runtime.type_info_base(ti)
    mix :: proc(h: u64, vals: ..int) -> u64 {
        h := h
        for v in vals { b := transmute([8]u8)u64(v); h = ser_hash(b[:], h) }
        return h
    }
    name :: proc(h: u64, s: string) -> u64 { return ser_hash(transmute([]u8)s, mix(h, len(s))) }
    h := mix(seed, base.size)
    if depth > STATE_MAX_DEPTH { return h } // a type that holds itself through a dynamic array
    #partial switch info in base.variant {
    case runtime.Type_Info_Integer: h = mix(h, 1, int(info.signed), int(info.endianness))
    case runtime.Type_Info_Float: h = mix(h, 2, int(info.endianness))
    case runtime.Type_Info_Boolean: h = mix(h, 3)
    case runtime.Type_Info_Enum:
        h = state_layout(info.base, mix(h, 4, len(info.names)), depth + 1)
        for n, i in info.names { h = mix(name(h, n), int(info.values[i])) }
    case runtime.Type_Info_Array: h = state_layout(info.elem, mix(h, 5, info.count), depth + 1)
    case runtime.Type_Info_Enumerated_Array:
        h = state_layout(info.index, mix(h, 6, info.count), depth + 1)
        h = state_layout(info.elem, h, depth + 1)
    case runtime.Type_Info_Dynamic_Array: h = state_layout(info.elem, mix(h, 7), depth + 1)
    case runtime.Type_Info_Slice: h = state_layout(info.elem, mix(h, 8), depth + 1)
    case runtime.Type_Info_Struct:
        h = mix(h, 9)
        for i in 0 ..< int(info.field_count) {
            if state_skipped(info.tags[i]) { continue }
            h = state_layout(info.types[i], name(h, info.names[i]), depth + 1)
        }
    case runtime.Type_Info_Union:
        h = mix(h, 10, int(info.no_nil), len(info.variants))
        for v in info.variants {
            // two variants can be alike in everything but their name
            if named, ok := v.variant.(runtime.Type_Info_Named); ok { h = name(h, named.name) }
            h = state_layout(v, h, depth + 1)
        }
    case runtime.Type_Info_Bit_Set:
        h = state_layout(info.elem, mix(h, 11, int(info.lower), int(info.upper)), depth + 1)
        if info.underlying != nil { h = state_layout(info.underlying, h, depth + 1) }
    case runtime.Type_Info_Bit_Field:
        h = mix(h, 12)
        for i in 0 ..< info.field_count {
            h = mix(name(h, info.names[i]), int(info.bit_offsets[i]), int(info.bit_sizes[i]))
            h = state_layout(info.types[i], h, depth + 1)
        }
    case runtime.Type_Info_Matrix: h = state_layout(info.elem, mix(h, 13, info.row_count, info.column_count, int(info.layout)), depth + 1)
    case runtime.Type_Info_Simd_Vector: h = state_layout(info.elem, mix(h, 14, info.count), depth + 1)
    case runtime.Type_Info_Rune: h = mix(h, 15)
    case runtime.Type_Info_Complex: h = mix(h, 16)
    case runtime.Type_Info_Quaternion: h = mix(h, 17)
    }
    return h
}

// ---------------------------------------------------------------------------
// The physics worlds: every body, joint, hull, trigger and the solver's
// memory between steps (warm-start impulses, open overlaps, sleep timers), so
// the step after a restore solves exactly as the step after the save did. The
// static collision world (R3D_Collision_World) is level data, not in here.
// ---------------------------------------------------------------------------

r3d_bodies_write_state :: proc(w: ^Ser_Writer, bw: ^R3D_Body_World) {
    err := ser_write_state(w, bw)
    assert(err == "", "R3D_Body_World holds a field that is not plain state")
}

r3d_bodies_read_state :: proc(r: ^Ser_Reader, bw: ^R3D_Body_World) -> bool { return ser_read_state(r, bw) }

p2d_write_state :: proc(w: ^Ser_Writer, world: ^P2D_World) {
    err := ser_write_state(w, world)
    assert(err == "", "P2D_World holds a field that is not plain state")
}

p2d_read_state :: proc(r: ^Ser_Reader, world: ^P2D_World) -> bool { return ser_read_state(r, world) }
