package voidengine

// ============================================================================
// world_edits — persistent edits to a generated world (G7: survival /
// sandbox building, open-world state). The world itself is regenerated from
// its seed; the player's changes live in an ordered edit log on the
// serialize layer: props placed, moved or removed (by stable prop id; the
// generator's props keep their own ids, placed ones get ids from
// WORLD_EDIT_FIRST_ID) and terrain height brushes. `world_edits_compact`
// folds the log (place + remove = nothing, moves merge into the place or into
// one move), save/load is versioned and checksummed, and replaying the brushes
// on a freshly generated heightfield gives the same terrain every time.
// ============================================================================

import "core:math"

WORLD_EDIT_FIRST_ID :: u64(1) << 40
WORLD_EDITS_MAGIC   :: u32(0x54444557) // "WEDT"
WORLD_EDITS_VERSION :: u32(1)

World_Edit_Kind :: enum u8 { Place, Move, Remove, Height }

World_Edit :: struct {
    kind:   World_Edit_Kind,
    id:     u64,    // prop id (Place / Move / Remove)
    asset:  u32,    // Place
    pos:    [3]f32, // Place / Move: position; Height: brush centre (x, _, z)
    yaw:    f32,
    scale:  f32,
    radius: f32,    // Height
    delta:  f32,    // Height: metres at the centre, smooth falloff to 0 at radius
}

World_Edits :: struct {
    edits:   [dynamic]World_Edit,
    next_id: u64,
}

world_edits_destroy :: proc(we: ^World_Edits) { delete(we.edits); we^ = {} }

world_edits_place :: proc(we: ^World_Edits, asset: u32, pos: [3]f32, yaw: f32 = 0, scale: f32 = 1) -> u64 {
    if we.next_id < WORLD_EDIT_FIRST_ID { we.next_id = WORLD_EDIT_FIRST_ID }
    id := we.next_id
    we.next_id += 1
    append(&we.edits, World_Edit{kind = .Place, id = id, asset = asset, pos = pos, yaw = yaw, scale = scale})
    return id
}

world_edits_move :: proc(we: ^World_Edits, id: u64, pos: [3]f32, yaw: f32) {
    append(&we.edits, World_Edit{kind = .Move, id = id, pos = pos, yaw = yaw})
}

world_edits_remove :: proc(we: ^World_Edits, id: u64) {
    append(&we.edits, World_Edit{kind = .Remove, id = id})
}

world_edits_height :: proc(we: ^World_Edits, center_x, center_z, radius, delta: f32) {
    append(&we.edits, World_Edit{kind = .Height, pos = {center_x, 0, center_z}, radius = radius, delta = delta})
}

// Folds the log without changing its result. Height brushes keep their order
// (they do not commute with clamping games may add later).
world_edits_compact :: proc(we: ^World_Edits) {
    out := make([dynamic]World_Edit, 0, len(we.edits))
    for e in we.edits {
        switch e.kind {
        case .Height, .Place:
            append(&out, e)
        case .Move:
            merged := false
            #reverse for &o in out {
                if o.id != e.id || o.kind == .Height { continue }
                if o.kind == .Place || o.kind == .Move { o.pos = e.pos; o.yaw = e.yaw; merged = true }
                break
            }
            if !merged { append(&out, e) }
        case .Remove:
            placed := false
            for i := len(out) - 1; i >= 0; i -= 1 {
                if out[i].kind != .Height && out[i].id == e.id {
                    if out[i].kind == .Place { placed = true }
                    ordered_remove(&out, i)
                }
            }
            if !placed { append(&out, e) } // a generated prop: keep the removal
        }
    }
    delete(we.edits)
    we.edits = out
}

world_edits_save :: proc(we: ^World_Edits, allocator := context.allocator) -> []u8 {
    body: Ser_Writer
    defer ser_writer_destroy(&body)
    ser_write_u64(&body, we.next_id)
    ser_write_uvar(&body, u64(len(we.edits)))
    for e in we.edits {
        ser_write_u8(&body, u8(e.kind))
        ser_write_u64(&body, e.id)
        ser_write_u32(&body, e.asset)
        for v in e.pos { ser_write_f32(&body, v) }
        ser_write_f32(&body, e.yaw)
        ser_write_f32(&body, e.scale)
        ser_write_f32(&body, e.radius)
        ser_write_f32(&body, e.delta)
    }
    out := Ser_Writer{buf = make([dynamic]u8, allocator)}
    ser_write_u32(&out, WORLD_EDITS_MAGIC)
    ser_write_u32(&out, WORLD_EDITS_VERSION)
    ser_write_u64(&out, ser_hash(body.buf[:]))
    ser_write_bytes(&out, body.buf[:])
    return out.buf[:]
}

world_edits_load :: proc(blob: []u8) -> (we: World_Edits, ok: bool) {
    r := ser_reader(blob)
    if ser_read_u32(&r) != WORLD_EDITS_MAGIC || ser_read_u32(&r) != WORLD_EDITS_VERSION { return }
    sum := ser_read_u64(&r)
    body := ser_read_bytes(&r)
    if r.err || ser_hash(body) != sum { return }
    b := ser_reader(body)
    we.next_id = ser_read_u64(&b)
    n := ser_read_uvar(&b)
    if b.err || n > u64(len(body)) { return }
    we.edits = make([dynamic]World_Edit, 0, int(n))
    for _ in 0 ..< n {
        e: World_Edit
        k := ser_read_u8(&b)
        if k > u8(max(World_Edit_Kind)) { world_edits_destroy(&we); return {}, false }
        e.kind = World_Edit_Kind(k)
        e.id = ser_read_u64(&b)
        e.asset = ser_read_u32(&b)
        for &v in e.pos { v = ser_read_f32(&b) }
        e.yaw = ser_read_f32(&b)
        e.scale = ser_read_f32(&b)
        e.radius = ser_read_f32(&b)
        e.delta = ser_read_f32(&b)
        append(&we.edits, e)
    }
    if b.err { world_edits_destroy(&we); return {}, false }
    return we, true
}

// Applies the height brushes in order (smoothstep falloff).
world_edits_apply_heights :: proc(we: ^World_Edits, hf: ^R3D_Heightfield) {
    for e in we.edits {
        if e.kind != .Height || e.radius <= 0 { continue }
        gx0 := int(math.floor((e.pos.x - e.radius - hf.origin.x) / hf.spacing))
        gx1 := int(math.ceil((e.pos.x + e.radius - hf.origin.x) / hf.spacing))
        gz0 := int(math.floor((e.pos.z - e.radius - hf.origin.y) / hf.spacing))
        gz1 := int(math.ceil((e.pos.z + e.radius - hf.origin.y) / hf.spacing))
        for gz in max(gz0, 0) ..= min(gz1, hf.size - 1) {
            for gx in max(gx0, 0) ..= min(gx1, hf.size - 1) {
                x := hf.origin.x + f32(gx) * hf.spacing
                z := hf.origin.y + f32(gz) * hf.spacing
                d := math.sqrt((x - e.pos.x) * (x - e.pos.x) + (z - e.pos.z) * (z - e.pos.z))
                if d >= e.radius { continue }
                s := 1 - d / e.radius
                hf.heights[gz * hf.size + gx] += e.delta * s * s * (3 - 2 * s)
            }
        }
    }
}

// The final state of one prop after the log: exists, and where.
world_edits_prop :: proc(we: ^World_Edits, id: u64, base_exists: bool, base_pos: [3]f32 = {}, base_yaw: f32 = 0) -> (exists: bool, pos: [3]f32, yaw: f32) {
    exists, pos, yaw = base_exists, base_pos, base_yaw
    for e in we.edits {
        if e.id != id || e.kind == .Height { continue }
        switch e.kind {
        case .Place:  exists = true; pos = e.pos; yaw = e.yaw
        case .Move:   if exists { pos = e.pos; yaw = e.yaw }
        case .Remove: exists = false
        case .Height:
        }
    }
    return
}
