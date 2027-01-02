package voidengine

// ============================================================================
// grid_dungeon — a seeded room-and-corridor dungeon on a tile grid for
// roguelikes: non-overlapping rectangular rooms, each joined to the previous
// one by an L-shaped corridor (so every room is reachable), optional extra
// loops. Output: opaque/walkable grid (true = wall) and the room list.
// Deterministic for a seed (Rng streams from rng.odin).
// ============================================================================

Dungeon_Room :: struct { x, y, w, h: int }

Dungeon :: struct {
    w, h:  int,
    wall:  []bool, // row-major, true = solid rock / wall
    rooms: [dynamic]Dungeon_Room,
}

dungeon_room_center :: proc "contextless" (r: Dungeon_Room) -> [2]int { return {r.x + r.w / 2, r.y + r.h / 2} }

@(private="file")
dungeon_carve :: proc "contextless" (d: ^Dungeon, x, y: int) {
    if x > 0 && y > 0 && x < d.w - 1 && y < d.h - 1 { d.wall[y * d.w + x] = false }
}

dungeon_generate :: proc(w, h: int, seed: u64, max_rooms := 14, min_size := 4, max_size := 10, extra_loops := 2) -> (d: Dungeon) {
    d.w, d.h = w, h
    d.wall = make([]bool, w * h)
    for &c in d.wall { c = true }
    rng := rng_make(seed)
    for _ in 0 ..< max_rooms * 8 {
        if len(d.rooms) >= max_rooms { break }
        rw := rng_range_i(&rng, min_size, max_size)
        rh := rng_range_i(&rng, min_size, max(min_size, max_size - 2))
        if rw >= w - 2 || rh >= h - 2 { continue }
        r := Dungeon_Room{rng_range_i(&rng, 1, w - rw - 1), rng_range_i(&rng, 1, h - rh - 1), rw, rh}
        overlap := false
        for o in d.rooms {
            // keep one wall tile between rooms
            if r.x <= o.x + o.w && o.x <= r.x + r.w && r.y <= o.y + o.h && o.y <= r.y + r.h { overlap = true; break }
        }
        if overlap { continue }
        for yy in r.y ..< r.y + r.h { for xx in r.x ..< r.x + r.w { dungeon_carve(&d, xx, yy) } }
        if n := len(d.rooms); n > 0 { dungeon_corridor(&d, dungeon_room_center(d.rooms[n - 1]), dungeon_room_center(r), &rng) }
        append(&d.rooms, r)
    }
    // a few loops so the map is not a tree
    for _ in 0 ..< extra_loops {
        if len(d.rooms) < 3 { break }
        a := rng_range_i(&rng, 0, len(d.rooms) - 1)
        b := rng_range_i(&rng, 0, len(d.rooms) - 1)
        if a != b { dungeon_corridor(&d, dungeon_room_center(d.rooms[a]), dungeon_room_center(d.rooms[b]), &rng) }
    }
    return
}

@(private="file")
dungeon_corridor :: proc(d: ^Dungeon, a, b: [2]int, rng: ^Rng) {
    horizontal_first := rng_chance(rng, 0.5)
    corner := horizontal_first ? [2]int{b.x, a.y} : [2]int{a.x, b.y}
    for p in ([2][2][2]int{{a, corner}, {corner, b}}) {
        x0, x1 := min(p[0].x, p[1].x), max(p[0].x, p[1].x)
        y0, y1 := min(p[0].y, p[1].y), max(p[0].y, p[1].y)
        for y in y0 ..= y1 { for x in x0 ..= x1 { dungeon_carve(d, x, y) } }
    }
}

dungeon_destroy :: proc(d: ^Dungeon) { delete(d.wall); delete(d.rooms); d^ = {} }

dungeon_is_wall :: proc "contextless" (d: ^Dungeon, x, y: int) -> bool {
    if x < 0 || y < 0 || x >= d.w || y >= d.h { return true }
    return d.wall[y * d.w + x]
}

// Number of floor tiles reachable from (x, y) (4-connected flood fill).
dungeon_reachable :: proc(d: ^Dungeon, x, y: int) -> int {
    if dungeon_is_wall(d, x, y) { return 0 }
    seen := make([]bool, d.w * d.h, context.temp_allocator)
    stack := make([dynamic][2]int, context.temp_allocator)
    append(&stack, [2]int{x, y})
    seen[y * d.w + x] = true
    n := 0
    for len(stack) > 0 {
        c := pop(&stack)
        n += 1
        for o in ([4][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) {
            q := c + o
            if dungeon_is_wall(d, q.x, q.y) || seen[q.y * d.w + q.x] { continue }
            seen[q.y * d.w + q.x] = true
            append(&stack, q)
        }
    }
    return n
}
