package voidengine

// ============================================================================
// aoi — area of interest for servers (G9: MMO, large co-op, RTS spectators):
// which entities each client should be sent. Entities live in a uniform grid
// of cells on the ground plane; a client sees everything within `radius` of
// its viewer, and stops seeing it only beyond `radius + hysteresis` (so an
// entity pacing on the edge does not flicker in and out). aoi_update returns
// enter / leave events per client, so the server sends a spawn on enter, the
// deltas while visible, and a despawn on leave. Deterministic: per client,
// leaves then enters, each in entity-id order.
// ============================================================================

import "core:math"
import "core:slice"

Aoi_Event :: struct {
    client: int,
    entity: u32,
    enter:  bool, // false = leave
}

Aoi_Client :: struct {
    pos:     [2]f32,
    radius:  f32,
    active:  bool,
    visible: map[u32]bool, // entities this client currently sees
}

Aoi_World :: struct {
    cell:       f32,
    hysteresis: f32,
    pos:        map[u32][2]f32, // entity -> position
    cells:      map[[2]i32][dynamic]u32,
    clients:    [dynamic]Aoi_Client,
    events:     [dynamic]Aoi_Event,
    // stats of the last update
    checked:    int, // entity-client distance checks (the grid keeps this near the local density)
}

aoi_init :: proc(w: ^Aoi_World, cell: f32 = 32, hysteresis: f32 = 4) {
    w.cell = cell
    w.hysteresis = hysteresis
}

aoi_destroy :: proc(w: ^Aoi_World) {
    delete(w.pos)
    for _, &list in w.cells { delete(list) }
    delete(w.cells)
    for &c in w.clients { delete(c.visible) }
    delete(w.clients)
    delete(w.events)
    w^ = {}
}

@(private="file")
aoi_cell_of :: proc "contextless" (w: ^Aoi_World, p: [2]f32) -> [2]i32 {
    return {i32(math.floor(p.x / w.cell)), i32(math.floor(p.y / w.cell))}
}

@(private="file")
aoi_cell_remove :: proc(w: ^Aoi_World, c: [2]i32, id: u32) {
    if list, ok := &w.cells[c]; ok {
        for e, i in list { if e == id { unordered_remove(list, i); break } }
    }
}

// Adds or moves an entity.
aoi_set :: proc(w: ^Aoi_World, id: u32, p: [2]f32) {
    if old, ok := w.pos[id]; ok {
        oc, nc := aoi_cell_of(w, old), aoi_cell_of(w, p)
        if oc != nc {
            aoi_cell_remove(w, oc, id)
            if _, has := w.cells[nc]; !has { w.cells[nc] = make([dynamic]u32) }
            append(&w.cells[nc], id)
        }
    } else {
        c := aoi_cell_of(w, p)
        if _, has := w.cells[c]; !has { w.cells[c] = make([dynamic]u32) }
        append(&w.cells[c], id)
    }
    w.pos[id] = p
}

// Removes an entity (clients that saw it get a leave on the next update).
aoi_remove :: proc(w: ^Aoi_World, id: u32) {
    if p, ok := w.pos[id]; ok {
        aoi_cell_remove(w, aoi_cell_of(w, p), id)
        delete_key(&w.pos, id)
    }
}

aoi_add_client :: proc(w: ^Aoi_World, pos: [2]f32, radius: f32) -> int {
    for &c, i in w.clients {
        if !c.active { c.active = true; c.pos = pos; c.radius = radius; return i }
    }
    append(&w.clients, Aoi_Client{pos = pos, radius = radius, active = true})
    return len(w.clients) - 1
}

// Drops a client (no events: its connection is gone).
aoi_remove_client :: proc(w: ^Aoi_World, client: int) {
    c := &w.clients[client]
    c.active = false
    clear(&c.visible)
}

aoi_move_client :: proc(w: ^Aoi_World, client: int, pos: [2]f32) { w.clients[client].pos = pos }

// Recomputes every client's visible set; returns this update's events
// (valid until the next update).
aoi_update :: proc(w: ^Aoi_World) -> []Aoi_Event {
    clear(&w.events)
    w.checked = 0
    found := make([dynamic]u32, context.temp_allocator)
    for &c, ci in w.clients {
        if !c.active { continue }
        clear(&found)
        keep := c.radius + w.hysteresis
        lo := aoi_cell_of(w, c.pos - keep)
        hi := aoi_cell_of(w, c.pos + keep)
        for cy in lo.y ..= hi.y {
            for cx in lo.x ..= hi.x {
                list, ok := w.cells[{cx, cy}]
                if !ok { continue }
                for id in list {
                    d := w.pos[id] - c.pos
                    d2 := d.x * d.x + d.y * d.y
                    w.checked += 1
                    r := c.visible[id] ? keep : c.radius // hysteresis: harder to leave than to enter
                    if d2 <= r * r { append(&found, id) }
                }
            }
        }
        slice.sort(found[:])
        // leaves: visible before, not found now (in id order)
        gone := make([dynamic]u32, context.temp_allocator)
        for id in c.visible {
            if _, f := slice.binary_search(found[:], id); !f { append(&gone, id) }
        }
        slice.sort(gone[:])
        for id in gone { delete_key(&c.visible, id); append(&w.events, Aoi_Event{ci, id, false}) }
        for id in found {
            if !c.visible[id] { c.visible[id] = true; append(&w.events, Aoi_Event{ci, id, true}) }
        }
    }
    return w.events[:]
}
