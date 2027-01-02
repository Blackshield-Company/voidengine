package voidengine

// Layouts from a typed request: "two rooms 10x12 joined by a corridor, with
// stairs up to a platform and 4 crates" becomes blockout pieces, staged as a
// proposal the author looks at before anything changes (docs/LEVEL-TOOLS.md).
//
// This is a fixed vocabulary read left to right, not a language model: the
// same words always give the same layout, nothing leaves the machine, and
// words it does not know are returned instead of guessed at.
//
// How a request becomes a level:
//   - Rooms, corridors and arenas are spaces. They stand in a row along +X in
//     the order they are named, centred on z = 0; neighbours share a wall with a
//     doorway in it. "joined by a corridor" puts one between every two spaces.
//   - Everything else goes into the space named before it (or onto open ground
//     when there is none): platforms against the back wall, stairs and ramps in
//     front of a platform and as high as it, the rest spread out so that nothing
//     overlaps and the way through the middle stays free.
//   - Sizes are metres: "10x12", "4 m high", "3 m wide". Without one each thing
//     has a usual size; small, big, tall and low change it.

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"

ED_LAYOUT_WALL :: f32(0.5)   // wall and floor thickness
ED_LAYOUT_DOOR_W :: f32(2)
ED_LAYOUT_DOOR_H :: f32(2.5)
ED_LAYOUT_MAX_COUNT :: 64    // of one thing
ED_LAYOUT_MAX_PIECES :: 600

Ed_Layout_Piece :: struct {
    name, shape: string,
    pos, size:   [3]f32, // metres, pos = the centre
    yaw:         f32,
}

Ed_Layout :: struct {
    pieces: []Ed_Layout_Piece,
    notes:  []string, // what was not understood or had no room, one sentence each
}

@(private="file")
Kind :: enum { None, Room, Corridor, Arena, Door, Platform, Tower, Wall, Floor, Ramp, Stairs, Box, Pillar }

@(private="file")
Item :: struct {
    kind:    Kind,
    count:   int,
    size:    [3]f32, // 0 = not said
    grow:    f32,    // small / big
    stretch: f32,    // tall / low
    between: bool,   // a corridor "joining" the spaces before it
}

@(private="file")
Space :: struct {
    kind:     Kind,
    x:        f32, // inner west edge
    w, d, h:  f32, // inner size
    doors:    int,
    things:   [dynamic]Item,
}

@(private="file")
Rect :: struct { x0, z0, x1, z1: f32 }

@(private="file")
noun_of :: proc(word: string) -> Kind {
    w := word
    for k in 0 ..< 2 {
        switch w {
        case "room", "chamber", "hall": return .Room
        case "corridor", "hallway", "passage", "tunnel": return .Corridor
        case "arena", "courtyard", "yard": return .Arena
        case "door", "doorway", "entrance", "exit", "opening": return .Door
        case "platform", "ledge", "stage": return .Platform
        case "tower": return .Tower
        case "wall": return .Wall
        case "floor", "ground": return .Floor
        case "ramp", "slope": return .Ramp
        case "stairs", "stair", "staircase", "stairway", "steps": return .Stairs
        case "box", "boxes", "crate", "cover", "block", "obstacle": return .Box
        case "pillar", "column": return .Pillar
        }
        if k == 0 { w = strings.trim_suffix(word, "s") }
    }
    return .None
}

@(private="file")
number_of :: proc(w: string) -> (v: f32, ok: bool) {
    NAMES := [?]string{"zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve"}
    for n, i in NAMES { if w == n { return f32(i), true } }
    if w == "a" || w == "an" { return 1, true }
    if w == "couple" { return 2, true }
    if len(w) == 0 || w[0] < '0' || w[0] > '9' { return 0, false }
    f, fok := strconv.parse_f64(w)
    if !fok || !(f >= 0 && f <= 10000) { return 0, false }
    return f32(f), true
}

// Lowercase words, numbers and "," for every punctuation mark; "20x30m" comes out as 20 x 30 m.
@(private="file")
words_of :: proc(text: string) -> []string {
    lower := strings.to_lower(text, context.temp_allocator)
    out := make([dynamic]string, context.temp_allocator)
    i := 0
    for i < len(lower) {
        c := lower[i]
        start := i
        switch {
        case c >= '0' && c <= '9':
            for i < len(lower) && ((lower[i] >= '0' && lower[i] <= '9') || (lower[i] == '.' && i + 1 < len(lower) && lower[i + 1] >= '0' && lower[i + 1] <= '9')) { i += 1 }
            append(&out, lower[start:i])
            // "x" glued to a number: a size, not a word
            if i + 1 < len(lower) && lower[i] == 'x' && lower[i + 1] >= '0' && lower[i + 1] <= '9' { append(&out, "x"); i += 1 }
        case (c >= 'a' && c <= 'z') || c >= 0x80:
            for i < len(lower) && ((lower[i] >= 'a' && lower[i] <= 'z') || lower[i] >= 0x80 || lower[i] == '\'') { i += 1 }
            append(&out, lower[start:i])
        case c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '-':
            i += 1
        case:
            append(&out, ",")
            i += 1
        }
    }
    return out[:]
}

@(private="file")
read_items :: proc(text: string, unknown: ^[dynamic]string) -> []Item {
    FILLER := [?]string{
        "the", "of", "at", "in", "on", "up", "down", "to", "for", "from", "leading", "leads", "going", "goes", "each", "level", "levels", "map", "layout", "it",
        "please", "make", "build", "create", "start", "blocking", "out", "me", "some", "that", "is", "are", "my", "i", "want", "need", "add", "put", "place",
        "them", "their", "there", "has", "have", "having", "into", "onto", "inside", "one's", "let's", "us", "scene", "area", "space", "side", "sides", "against",
    }
    JOIN := [?]string{"joined", "connected", "linked", "connecting", "joining", "linking", "between"}
    items := make([dynamic]Item, context.temp_allocator)
    words := words_of(text)
    cur := Item{count = -1, grow = 1, stretch = 1}
    join := false
    flush :: proc(items: ^[dynamic]Item, cur: ^Item, join: ^bool) {
        if cur.kind != .None {
            if cur.count < 0 { cur.count = 1 }
            if cur.kind == .Corridor && join^ { cur.between = true; join^ = false }
            append(items, cur^)
        }
        cur^ = {count = -1, grow = 1, stretch = 1}
    }
    for i := 0; i < len(words); i += 1 {
        w := words[i]
        next := i + 1 < len(words) ? words[i + 1] : ""
        if v, is_num := number_of(w); is_num {
            // 10 x 12 (x 4), 10 by 12
            if next == "x" || next == "by" {
                if b, bok := number_of(i + 2 < len(words) ? words[i + 2] : ""); bok && w != "a" && w != "an" {
                    cur.size.x, cur.size.z = v, b
                    i += 2
                    if i + 2 < len(words) && (words[i + 1] == "x" || words[i + 1] == "by") {
                        if c, cok := number_of(words[i + 2]); cok { cur.size.y = c; i += 2 }
                    }
                    if i + 1 < len(words) && is_metres(words[i + 1]) { i += 1 }
                    continue
                }
            }
            if is_metres(next) && w != "a" && w != "an" {
                i += 1
                axis := 0
                if i + 1 < len(words) {
                    switch words[i + 1] {
                    case "high", "tall": axis = 1; i += 1
                    case "deep": axis = 2; i += 1
                    case "wide": axis = cur.kind == .Corridor || corridor_ahead(words[i + 1:]) ? 2 : 0; i += 1
                    case "long": axis = 0; i += 1
                    }
                }
                cur.size[axis] = v
                continue
            }
            // a count starts the next thing
            if cur.kind != .None { flush(&items, &cur, &join) }
            cur.count = int(v)
            continue
        }
        if kind := noun_of(w); kind != .None {
            if cur.kind != .None { flush(&items, &cur, &join) }
            cur.kind = kind
            continue
        }
        switch w {
        case ",", "and", "then", "with", "plus", "by": if cur.kind != .None { flush(&items, &cur, &join) }
        case "small", "little", "tiny", "narrow": cur.grow = 0.6
        case "big", "large", "huge", "wide", "long": cur.grow = 1.6
        case "tall", "high": cur.stretch = 1.5
        case "low", "short": cur.stretch = 0.5
        case:
            if slice.contains(JOIN[:], w) {
                if cur.kind == .Corridor { cur.between = true } else {
                    if cur.kind != .None { flush(&items, &cur, &join) }
                    join = true
                }
            } else if !slice.contains(FILLER[:], w) && !slice.contains(unknown[:], w) {
                append(unknown, w)
            }
        }
    }
    flush(&items, &cur, &join)
    return items[:]
}

@(private="file")
is_metres :: proc(w: string) -> bool { return w == "m" || w == "metre" || w == "metres" || w == "meter" || w == "meters" }

// "a 3 m wide corridor": the noun is still to come
@(private="file")
corridor_ahead :: proc(rest: []string) -> bool {
    for w, i in rest {
        if i > 3 || w == "," || w == "and" || w == "with" { return false }
        if k := noun_of(w); k != .None { return k == .Corridor }
    }
    return false
}

@(private="file")
half_metre :: proc(v: f32) -> f32 { return math.round(v * 2) / 2 }

// The size of one item: what was said, else the usual size.
@(private="file")
size_of_item :: proc(it: Item) -> [3]f32 {
    usual: [3]f32
    #partial switch it.kind {
    case .Room: usual = {10, 4, 10}
    case .Corridor: usual = {8, 3, 3}
    case .Arena: usual = {30, 4, 30}
    case .Platform: usual = {4, 2, 4}
    case .Tower: usual = {5, 10, 5}
    case .Wall: usual = {8, 3, ED_LAYOUT_WALL}
    case .Floor: usual = {20, ED_LAYOUT_WALL, 20}
    case .Ramp: usual = {2, 2, 0}
    case .Stairs: usual = {2, 2, 0}
    case .Box: usual = {1.5, 1.5, 1.5}
    case .Pillar: usual = {1, 4, 1}
    }
    out: [3]f32
    for k in 0 ..< 3 {
        f := k == 1 ? (it.grow > 1 && it.kind != .Room && it.kind != .Corridor && it.kind != .Arena ? it.grow : 1) * it.stretch : it.grow
        if k == 2 && it.kind == .Wall { f = 1 }
        out[k] = it.size[k] > 0 ? it.size[k] : max(half_metre(usual[k] * f), usual[k] > 0 ? 0.5 : 0)
    }
    // one number for something square: "a 3 m crate", "a room 12 m wide"
    if it.size.x > 0 && it.size.z == 0 && (it.kind == .Box || it.kind == .Pillar || it.kind == .Tower) {
        out.z = it.size.x
        if it.kind == .Box && it.size.y == 0 { out.y = it.size.x }
    }
    if out.z == 0 { out.z = max(half_metre(out.y * (it.kind == .Stairs ? 1.5 : 2.5)), 1) } // run of a climb
    for &v in out { v = clamp(v, 0.25, 500) }
    return out
}

@(private="file")
Plan :: struct {
    pieces: [dynamic]Ed_Layout_Piece,
    notes:  [dynamic]string,
    counts: map[string]int,
}

@(private="file")
add :: proc(p: ^Plan, name, shape: string, pos, size: [3]f32, yaw: f32 = 0) {
    if size.x < 1e-3 || size.y < 1e-3 || size.z < 1e-3 { return }
    p.counts[name] += 1
    append(&p.pieces, Ed_Layout_Piece{fmt.tprintf("%s %d", name, p.counts[name]), shape, pos, size, yaw})
}

// A wall along Z (across the row) or along X with `doors` evenly spaced doorways.
@(private="file")
wall_with_doors :: proc(p: ^Plan, centre: [2]f32, length, height: f32, along_x: bool, doors: int, door_w: f32) {
    T :: ED_LAYOUT_WALL
    door_h := min(ED_LAYOUT_DOOR_H, height)
    part :: proc(p: ^Plan, centre: [2]f32, along_x: bool, a, b, y0, y1: f32) {
        mid, l := (a + b) / 2, b - a
        pos := along_x ? [3]f32{centre.x + mid, (y0 + y1) / 2, centre.y} : [3]f32{centre.x, (y0 + y1) / 2, centre.y + mid}
        size := along_x ? [3]f32{l, y1 - y0, T} : [3]f32{T, y1 - y0, l}
        add(p, y0 > 0 ? "Lintel" : "Wall", "wall", pos, size)
    }
    at := -length / 2
    for k in 0 ..< doors {
        mid := -length / 2 + length * (f32(k) + 0.5) / f32(doors)
        part(p, centre, along_x, at, mid - door_w / 2, 0, height)
        part(p, centre, along_x, mid - door_w / 2, mid + door_w / 2, door_h, height)
        at = mid + door_w / 2
    }
    part(p, centre, along_x, at, length / 2, 0, height)
}

@(private="file")
rect_free :: proc(taken: []Rect, r: Rect, gap: f32) -> bool {
    for t in taken {
        if r.x0 < t.x1 + gap && r.x1 > t.x0 - gap && r.z0 < t.z1 + gap && r.z1 > t.z0 - gap { return false }
    }
    return true
}

// Free spot for a w x d footprint in `room`, the nearest to `want`.
@(private="file")
find_spot :: proc(room: Rect, taken: []Rect, w, d: f32, want: [2]f32, gap: f32) -> (c: [2]f32, ok: bool) {
    best := max(f32)
    for x := room.x0 + w / 2; x <= room.x1 - w / 2 + 1e-3; x += 0.5 {
        for z := room.z0 + d / 2; z <= room.z1 - d / 2 + 1e-3; z += 0.5 {
            dist := (x - want.x) * (x - want.x) + (z - want.y) * (z - want.y)
            if dist >= best || !rect_free(taken, {x - w / 2, z - d / 2, x + w / 2, z + d / 2}, gap) { continue }
            best, c, ok = dist, {x, z}, true
        }
    }
    return
}

@(private="file")
fill_space :: proc(p: ^Plan, s: ^Space, open: bool) {
    room := Rect{s.x, -s.d / 2, s.x + s.w, s.d / 2}
    taken := make([dynamic]Rect, context.temp_allocator)
    climbs := make([dynamic]Item, context.temp_allocator)
    for it in s.things { if it.kind == .Ramp || it.kind == .Stairs { for _ in 0 ..< it.count { append(&climbs, it) } } }
    no_room :: proc(p: ^Plan, what: string) { append(&p.notes, fmt.tprintf("No room left for %s.", what)) }

    put_climb :: proc(p: ^Plan, it: Item, c: [2]f32, size: [3]f32) {
        stairs := it.kind == .Stairs
        add(p, stairs ? "Stairs" : "Ramp", stairs ? "stairs" : "ramp", {c.x, size.y / 2, c.y}, size)
    }

    // platforms against the back wall, each with the next climb in front of it
    platforms := 0
    for it in s.things { if it.kind == .Platform { platforms += it.count } }
    k := 0
    for it in s.things {
        if it.kind != .Platform { continue }
        size := size_of_item(it)
        for _ in 0 ..< it.count {
            want := [2]f32{room.x0 + s.w * (f32(k) + 0.5) / f32(platforms), room.z0}
            climb: Item
            csize: [3]f32
            if len(climbs) > 0 {
                climb = climbs[0]
                if climb.size.y == 0 { climb.size.y = size.y }
                csize = size_of_item(climb)
                csize.x = min(csize.x, size.x)
            }
            // the pair is placed as one footprint, so the climb always meets its platform
            c, ok := find_spot(room, taken[:], size.x, size.z + csize.z, want, 1)
            if !ok && climb.kind != .None {
                climb = {}
                csize = {}
                c, ok = find_spot(room, taken[:], size.x, size.z, want, 1)
            }
            if !ok { no_room(p, "a platform"); continue }
            z0 := c.y - (size.z + csize.z) / 2
            add(p, "Platform", "box", {c.x, size.y / 2, z0 + size.z / 2}, size)
            if climb.kind != .None {
                put_climb(p, climb, {c.x, z0 + size.z + csize.z / 2}, csize)
                ordered_remove(&climbs, 0)
            }
            append(&taken, Rect{c.x - size.x / 2, z0, c.x + size.x / 2, z0 + size.z + csize.z})
            k += 1
        }
    }
    for it in climbs {
        size := size_of_item(it)
        c, ok := find_spot(room, taken[:], size.x, size.z, {(room.x0 + room.x1) / 2, room.z0}, 1)
        if !ok { no_room(p, it.kind == .Stairs ? "stairs" : "a ramp"); continue }
        put_climb(p, it, c, size)
        append(&taken, Rect{c.x - size.x / 2, c.y - size.z / 2, c.x + size.x / 2, c.y + size.z / 2})
    }

    // the way from door to door stays free; if a thing only fits there, it goes there
    aisle := Rect{room.x0, -ED_LAYOUT_DOOR_W / 2, room.x1, ED_LAYOUT_DOOR_W / 2}
    for it in s.things {
        name, shape: string
        #partial switch it.kind {
        case .Box: name, shape = "Box", "box"
        case .Pillar: name, shape = "Pillar", "box"
        case .Tower: name, shape = "Tower", "box"
        case .Wall: name, shape = "Wall", "wall"
        case: continue
        }
        size := size_of_item(it)
        if it.kind == .Pillar && it.size.y == 0 && !open { size.y = s.h }
        left := 0
        cols := (it.count + 1) / 2
        for n in 0 ..< it.count {
            side: f32 = n % 2 == 0 ? 1 : -1
            want := [2]f32{room.x0 + s.w * (f32(n / 2) + 0.5) / f32(max(cols, 1)), it.count == 1 && open ? 0 : side * s.d / 4}
            c: [2]f32
            ok := false
            if !open {
                append(&taken, aisle)
                c, ok = find_spot(room, taken[:], size.x, size.z, want, 0.5)
                pop(&taken)
            }
            if !ok { c, ok = find_spot(room, taken[:], size.x, size.z, want, 0.5) }
            if !ok { left += 1; continue }
            add(p, name, shape, {c.x, size.y / 2, c.y}, size)
            append(&taken, Rect{c.x - size.x / 2, c.y - size.z / 2, c.x + size.x / 2, c.y + size.z / 2})
        }
        if left > 0 { no_room(p, fmt.tprintf("%d of %d %s", left, it.count, strings.to_lower(name, context.temp_allocator))) }
    }
}

// Reads the request and works out the pieces. The layout stands on y = 0 and
// begins at x = 0. err is a sentence for the author when nothing in the request
// is a thing it can build. Temp-allocated.
ed_layout_plan :: proc(text: string) -> (layout: Ed_Layout, err: string) {
    unknown := make([dynamic]string, context.temp_allocator)
    items := read_items(text, &unknown)
    p := Plan{
        pieces = make([dynamic]Ed_Layout_Piece, context.temp_allocator),
        notes = make([dynamic]string, context.temp_allocator),
        counts = make(map[string]int, context.temp_allocator),
    }
    if len(unknown) > 0 { append(&p.notes, fmt.tprintf("Not understood: %s.", strings.join(unknown[:], ", ", context.temp_allocator))) }

    spaces := make([dynamic]Space, context.temp_allocator)
    loose := Space{things = make([dynamic]Item, context.temp_allocator)}
    for item in items {
        it := item
        if it.count > ED_LAYOUT_MAX_COUNT {
            append(&p.notes, fmt.tprintf("Made %d of the %d asked for.", ED_LAYOUT_MAX_COUNT, it.count))
            it.count = ED_LAYOUT_MAX_COUNT
        }
        #partial switch it.kind {
        case .Room, .Corridor, .Arena:
            size := size_of_item(it)
            size.x, size.z = max(size.x, 2), max(size.z, 1)
            one := Space{kind = it.kind, w = size.x, h = max(size.y, 1), d = size.z}
            if it.between && len(spaces) > 1 {
                joined := make([dynamic]Space, context.temp_allocator)
                for s, i in spaces {
                    if i > 0 && s.kind != .Corridor && spaces[i - 1].kind != .Corridor {
                        c := one
                        c.things = make([dynamic]Item, context.temp_allocator)
                        append(&joined, c)
                    }
                    append(&joined, s)
                }
                spaces = joined
                continue
            }
            for _ in 0 ..< it.count {
                c := one
                c.things = make([dynamic]Item, context.temp_allocator)
                append(&spaces, c)
            }
        case .Door:
            if len(spaces) == 0 { append(&p.notes, "A door needs a room before it."); continue }
            spaces[len(spaces) - 1].doors += it.count
        case .Floor:
            if len(spaces) > 0 { continue } // every space has one
            append(&loose.things, it)
        case:
            append(len(spaces) > 0 ? &spaces[len(spaces) - 1].things : &loose.things, it)
        }
    }
    if len(spaces) == 0 && len(loose.things) == 0 {
        return {}, "Nothing here to build. It knows rooms, corridors, arenas, doors, platforms, towers, walls, floors, ramps, stairs, boxes and pillars, for example: two rooms 10x12 joined by a corridor, with stairs up to a platform"
    }

    T :: ED_LAYOUT_WALL
    // things on open ground, before the first space
    if len(loose.things) > 0 {
        loose.w, loose.d, loose.h = 24, 24, 4
        for it in loose.things {
            size := size_of_item(it)
            if it.kind == .Floor { loose.w, loose.d = size.x, size.z } else {
                loose.w, loose.d = max(loose.w, half_metre(size.x + 4)), max(loose.d, half_metre(size.z + 4))
            }
        }
        for it in loose.things {
            if it.kind != .Floor { continue }
            size := size_of_item(it)
            add(&p, "Floor", "floor", {loose.w / 2, -size.y / 2, 0}, size)
            if it.count > 1 { append(&p.notes, "One floor is enough: made one.") }
            break
        }
        fill_space(&p, &loose, true)
    }

    x := len(loose.things) > 0 ? loose.w + 2 : 0
    for &s, i in spaces {
        first, last := i == 0, i == len(spaces) - 1
        s.x = x + T
        // doors asked for: the free ends of the row first, then the long sides
        west, east, south, north := 0, 0, 0, 0
        fit := max(int(s.w / (ED_LAYOUT_DOOR_W + 1)), 1)
        for _ in 0 ..< s.doors {
            switch {
            case first && west == 0: west = 1
            case last && east == 0: east = 1
            case south <= north && south < fit: south += 1
            case north < fit: north += 1
            case: append(&p.notes, "A door did not fit.")
            }
        }
        door_w := min(ED_LAYOUT_DOOR_W, s.d)
        add(&p, "Floor", "floor", {x + (T + s.w + (last ? T : 0)) / 2, -T / 2, 0}, {T + s.w + (last ? T : 0), T, s.d + 2 * T})
        if first { wall_with_doors(&p, {x + T / 2, 0}, s.d + 2 * T, s.h, false, west, door_w) }
        wall_with_doors(&p, {s.x + s.w / 2, s.d / 2 + T / 2}, s.w, s.h, true, south, ED_LAYOUT_DOOR_W)
        wall_with_doors(&p, {s.x + s.w / 2, -s.d / 2 - T / 2}, s.w, s.h, true, north, ED_LAYOUT_DOOR_W)
        x = s.x + s.w
        if last {
            wall_with_doors(&p, {x + T / 2, 0}, s.d + 2 * T, s.h, false, east, door_w)
        } else {
            next := &spaces[i + 1]
            wall_with_doors(&p, {x + T / 2, 0}, max(s.d, next.d) + 2 * T, max(s.h, next.h), false, 1, min(ED_LAYOUT_DOOR_W, s.d, next.d))
        }
        fill_space(&p, &s, false)
    }
    if len(p.pieces) > ED_LAYOUT_MAX_PIECES { return {}, fmt.tprintf("That is %d pieces; at most %d at a time.", len(p.pieces), ED_LAYOUT_MAX_PIECES) }
    if len(p.pieces) == 0 { return {}, "Nothing in this request has a size to build." }
    return {p.pieces[:], p.notes[:]}, ""
}

// The commands that add a layout to a document: a folder with every piece in
// it, centred on the origin in an empty scene, else beside the blockout that is
// already there. The folder makes the whole layout movable in one piece.
ed_layout_cmds :: proc(e: ^Ed_Editor, layout: Ed_Layout, name: string) -> []Ed_Cmd {
    lo, hi := max(f32), min(f32) // of the layout along x
    for q in layout.pieces { lo, hi = min(lo, q.pos.x - q.size.x / 2), max(hi, q.pos.x + q.size.x / 2) }
    at := [3]f32{-half_metre((lo + hi) / 2), 0, 0}
    edge := min(f32)
    for &n in e.nodes { if n.alive && ed_is_blockout(&n) { edge = max(edge, ed_node_aabb(e, n.id).max.x) } }
    if edge > min(f32) { at.x = max(at.x, math.ceil(edge) + 2 - lo) }
    out := make([dynamic]Ed_Cmd, context.temp_allocator)
    append(&out, Ed_Cmd{kind = .Create_Node, name = name, transform = {pos = at, scale = {1, 1, 1}}})
    append(&out, Ed_Cmd{kind = .Set_Prop, target = -1, key = "oracle_ignore", value = true})
    for q, i in layout.pieces { ed_blockout_cmds(&out, i + 2, -1, q.name, q.shape, q.pos, q.size, q.yaw) }
    return out[:]
}

// Plans `text` and stages it as the active proposal. Nothing in the document
// changes until the proposal is applied (one undo step). notes: see Ed_Layout.
ed_level_stage :: proc(p: ^Ed_Proto, text: string) -> (pieces: int, notes: []string, err: string) {
    layout: Ed_Layout
    layout, err = ed_layout_plan(text)
    if err != "" { return }
    // the request itself is the undo label, cut at a whole character
    label := strings.trim_space(text)
    if strings.rune_count(label) > 48 { label = strings.concatenate({strings.cut(label, 0, 47), "…"}, context.temp_allocator) }
    ok: bool
    ok, err = ed_proposal_stage(p, ed_layout_cmds(&p.ed, layout, "Blockout"), fmt.tprintf("Block out: %s", label), p.issuer, {})
    if !ok { return }
    return len(layout.pieces), layout.notes, ""
}
