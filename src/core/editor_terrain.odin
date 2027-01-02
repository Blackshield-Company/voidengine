package voidengine

// Sculpted terrain: a heightfield that lives in the scene document, and the
// brushes that shape it (docs/LEVEL-TOOLS.md).
//
// A node with the `terrain` component holds `quads` x `quads` squares of
// `spacing` metres, centred on the node (only its world position counts, not
// its rotation or scale). The heights are properties, one per 32 x 32 tile of
// vertices that differs from flat ground:
//
//   "terrain.h_<tx>_<tz>" = base64 of 1024 little-endian f32, rows of z then x
//
// Vertex (0, 0) is the one at the node, so tiles left of it have negative
// numbers and a terrain that grows keeps its hills where they are. Being
// properties, heights are saved with the scene, undone and redone like every
// other edit, and a stroke's undo step holds only the tiles it changed.
//
// A stroke is one path of the brush. It has a coverage per vertex (1 on the
// path, easing to 0 at the radius), so going over the same spot twice in one
// stroke does not count twice and the result does not depend on how many
// pointer events the path came in:
//   raise, lower   strength metres where the brush is centred
//   smooth         towards the neighbours' average, strength 0..1
//   flatten        towards the height where the stroke began, strength 0..1
//
// A game reads it back as an ordinary R3D_Heightfield (scene_doc_terrain), the
// type r3d_terrain_init and the collision world take.

import "core:encoding/base64"
import "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"

ED_TERRAIN :: "terrain"
ED_TERRAIN_TILE :: 32 // vertices per tile side
ED_TERRAIN_QUADS_MAX :: 256
ED_TERRAIN_HEIGHT_MAX :: f32(4096) // metres: a brush stops there
ED_TERRAIN_SMOOTH_PASSES :: 4

@(private="file")
TILE_BYTES :: ED_TERRAIN_TILE * ED_TERRAIN_TILE * 4

Ed_Brush :: enum u8 { Raise, Lower, Smooth, Flatten }

Ed_Stroke :: struct {
    brush:    Ed_Brush,
    points:   [][2]f32, // world (x, z), the brush's path
    radius:   f32,      // metres
    strength: f32,      // Raise / Lower: metres; Smooth / Flatten: 0..1
}

ed_brush_parse :: proc(s: string) -> (b: Ed_Brush, ok: bool) {
    switch s {
    case "raise": return .Raise, true
    case "lower": return .Lower, true
    case "smooth": return .Smooth, true
    case "flatten": return .Flatten, true
    }
    return
}

@(private="file")
terrain_key :: proc(tx, tz: int) -> string { return fmt.tprintf("terrain.h_%d_%d", tx, tz) }

@(private="file")
terrain_shape :: proc(props: ^map[string]Ed_Value) -> (quads: int, spacing: f32) {
    quads, spacing = 64, 1
    #partial switch v in props["terrain.quads"] {
    case i64: quads = int(math.clamp(v, 8, ED_TERRAIN_QUADS_MAX))
    case f64: if v == v { quads = int(math.clamp(v, 8, ED_TERRAIN_QUADS_MAX)) }
    }
    #partial switch v in props["terrain.spacing"] {
    case i64: spacing = f32(math.clamp(v, 1, 16))
    case f64: if v == v { spacing = f32(math.clamp(v, 0.25, 16)) }
    }
    return
}

// The terrain of a node's properties at world position `pos`. A tile that is
// damaged (wrong length, not a finite number) stays flat and is named in
// `problem`. Free with r3d_heightfield_destroy (when made on context.allocator).
ed_terrain_read :: proc(props: ^map[string]Ed_Value, pos: [3]f32, allocator := context.allocator) -> (hf: R3D_Heightfield, problem: string) {
    quads, spacing := terrain_shape(props)
    size, half := quads + 1, quads / 2
    hf = r3d_heightfield_make(size, spacing, {pos.x - f32(half) * spacing, pos.z - f32(half) * spacing}, allocator)
    T :: ED_TERRAIN_TILE
    for tz in math.floor_div(-half, T) ..= math.floor_div(quads - half, T) {
        for tx in math.floor_div(-half, T) ..= math.floor_div(quads - half, T) {
            key := terrain_key(tx, tz)
            text, has := props[key].(string)
            if !has { continue }
            raw, derr := base64.decode(text, allocator = context.temp_allocator)
            if derr != nil || len(raw) != TILE_BYTES { problem = fmt.tprintf("%s is damaged", key); continue }
            good := true
            vals: [T * T]f32
            for &v, k in vals {
                v, _ = endian.get_f32(raw[k * 4:], .Little)
                if !(abs(v) <= ED_TERRAIN_HEIGHT_MAX) { good = false; break }
            }
            if !good { problem = fmt.tprintf("%s is damaged", key); continue }
            for z in 0 ..< T {
                j := tz * T + z + half
                if j < 0 || j >= size { continue }
                for x in 0 ..< T {
                    i := tx * T + x + half
                    if i >= 0 && i < size { hf.heights[j * size + i] = vals[z * T + x] }
                }
            }
        }
    }
    if pos.y != 0 { for &h in hf.heights { h += pos.y } }
    return
}

// The terrain a scene node carries, in world space; false when it has none.
scene_doc_terrain :: proc(n: ^Scene_Doc_Node, allocator := context.allocator) -> (hf: R3D_Heightfield, ok: bool) {
    if !scene_doc_bool(n, "@terrain") { return }
    problem: string
    hf, problem = ed_terrain_read(n.props, scene_doc_pos(n), allocator)
    if problem != "" { report_eprintln("terrain:", n.name, problem) }
    return hf, true
}

// Applies a stroke. Returns the vertex rectangle it may have changed
// (inclusive; empty when i1 < i0).
ed_stroke_apply :: proc(hf: ^R3D_Heightfield, s: Ed_Stroke) -> (i0, j0, i1, j1: int) {
    i0, j0, i1, j1 = hf.size, hf.size, -1, -1
    if len(s.points) == 0 || s.radius <= 0 || hf.size < 2 { return }
    cover := make([]f32, hf.size * hf.size, context.temp_allocator)
    for p, k in s.points {
        a := k > 0 ? s.points[k - 1] : p
        lo, hi := [2]f32{min(a.x, p.x), min(a.y, p.y)} - s.radius, [2]f32{max(a.x, p.x), max(a.y, p.y)} + s.radius
        gi0 := int(math.floor(clamp((lo.x - hf.origin.x) / hf.spacing, 0, f32(hf.size))))
        gj0 := int(math.floor(clamp((lo.y - hf.origin.y) / hf.spacing, 0, f32(hf.size))))
        gi1 := int(math.ceil(clamp((hi.x - hf.origin.x) / hf.spacing, -1, f32(hf.size - 1))))
        gj1 := int(math.ceil(clamp((hi.y - hf.origin.y) / hf.spacing, -1, f32(hf.size - 1))))
        d := p - a
        len2 := d.x * d.x + d.y * d.y
        for j in gj0 ..= gj1 {
            for i in gi0 ..= gi1 {
                q := hf.origin + [2]f32{f32(i), f32(j)} * hf.spacing - a
                t := len2 > 0 ? clamp((q.x * d.x + q.y * d.y) / len2, 0, 1) : 0
                r := q - d * t
                e := 1 - math.sqrt(r.x * r.x + r.y * r.y) / s.radius
                if e <= 0 { continue }
                c := &cover[j * hf.size + i]
                c^ = max(c^, e * e * (3 - 2 * e))
                i0, i1, j0, j1 = min(i0, i), max(i1, i), min(j0, j), max(j1, j)
            }
        }
    }
    if i1 < i0 { return }

    limit :: proc(h: f32) -> f32 { return clamp(h, -ED_TERRAIN_HEIGHT_MAX, ED_TERRAIN_HEIGHT_MAX) }
    switch s.brush {
    case .Raise, .Lower:
        amount := s.brush == .Raise ? s.strength : -s.strength
        for j in j0 ..= j1 { for i in i0 ..= i1 {
            k := j * hf.size + i
            if cover[k] > 0 { hf.heights[k] = limit(hf.heights[k] + amount * cover[k]) }
        } }
    case .Flatten:
        target := r3d_hf_height(hf, s.points[0].x, s.points[0].y)
        for j in j0 ..= j1 { for i in i0 ..= i1 {
            k := j * hf.size + i
            if cover[k] > 0 { hf.heights[k] = math.lerp(hf.heights[k], target, min(cover[k] * s.strength, 1)) }
        } }
    case .Smooth:
        old := make([]f32, len(hf.heights), context.temp_allocator)
        for _ in 0 ..< ED_TERRAIN_SMOOTH_PASSES {
            copy(old, hf.heights)
            from := R3D_Heightfield{size = hf.size, spacing = hf.spacing, origin = hf.origin, heights = old}
            for j in j0 ..= j1 { for i in i0 ..= i1 {
                k := j * hf.size + i
                if cover[k] <= 0 { continue }
                avg := (r3d_hf_at(&from, i - 1, j) + r3d_hf_at(&from, i + 1, j) + r3d_hf_at(&from, i, j - 1) + r3d_hf_at(&from, i, j + 1)) / 4
                hf.heights[k] = math.lerp(old[k], avg, min(cover[k] * s.strength, 1))
            } }
        }
    }
    return
}

Ed_Terrain_Tile :: struct { key, text: string }

// What a stroke makes of a terrain node: the tiles that change, encoded. The
// document is not touched (Studio's live preview is exactly this). Everything
// returned is temp-allocated.
ed_terrain_stroke_tiles :: proc(e: ^Ed_Editor, id: Ed_Id, s: Ed_Stroke) -> (tiles: []Ed_Terrain_Tile, err: string) {
    n := ed_node(e, id)
    if n == nil { return nil, "node does not exist" }
    if !ed_node_has_component(n, ED_TERRAIN) { return nil, fmt.tprintf("%s has no terrain", n.name) }
    finite :: proc(v: f32) -> bool { return abs(v) < 1e7 }
    if !finite(s.radius) || s.radius <= 0 { return nil, "the brush radius must be more than 0 metres" }
    top: f32 = s.brush == .Raise || s.brush == .Lower ? 100 : 1
    if !(s.strength > 0 && s.strength <= top) { return nil, fmt.tprintf("the brush strength must be above 0 and at most %v", top) }
    if len(s.points) == 0 { return nil, "a stroke needs at least one point" }
    for p in s.points { if !finite(p.x) || !finite(p.y) { return nil, "a stroke point is out of range" } }

    w := ed_node_world_affine(e, id)
    // heights relative to the node: only x and z matter to the brush
    hf, problem := ed_terrain_read(&n.props, {w.t.x, 0, w.t.z}, context.temp_allocator)
    if problem != "" { return nil, fmt.tprintf("%s; undo or restore the scene file before sculpting", problem) }
    before := slice.clone(hf.heights, context.temp_allocator)
    i0, j0, i1, j1 := ed_stroke_apply(&hf, s)
    if i1 < i0 { return nil, "" }

    T :: ED_TERRAIN_TILE
    half := (hf.size - 1) / 2
    out := make([dynamic]Ed_Terrain_Tile, context.temp_allocator)
    for tz in math.floor_div(j0 - half, T) ..= math.floor_div(j1 - half, T) {
        for tx in math.floor_div(i0 - half, T) ..= math.floor_div(i1 - half, T) {
            // vertices of the tile beyond a terrain made smaller keep their stored heights
            key := terrain_key(tx, tz)
            raw := make([]u8, TILE_BYTES, context.temp_allocator)
            if text, has := n.props[key].(string); has {
                if old, derr := base64.decode(text, allocator = context.temp_allocator); derr == nil && len(old) == TILE_BYTES { copy(raw, old) }
            }
            changed := false
            for z in 0 ..< T {
                j := tz * T + z + half
                if j < 0 || j >= hf.size { continue }
                for x in 0 ..< T {
                    i := tx * T + x + half
                    if i < 0 || i >= hf.size { continue }
                    k := j * hf.size + i
                    if hf.heights[k] == before[k] { continue }
                    changed = true
                    endian.put_f32(raw[(z * T + x) * 4:], .Little, hf.heights[k])
                }
            }
            if !changed { continue }
            append(&out, Ed_Terrain_Tile{key, base64.encode(raw, allocator = context.temp_allocator)})
        }
    }
    return out[:], ""
}

// Applies a stroke as one undo step. No tile changed: nothing happens, no step.
ed_terrain_stroke :: proc(e: ^Ed_Editor, id: Ed_Id, s: Ed_Stroke) -> (tiles: []Ed_Terrain_Tile, err: string) {
    tiles, err = ed_terrain_stroke_tiles(e, id, s)
    if err != "" || len(tiles) == 0 { return }
    LABELS := [Ed_Brush]string{.Raise = "Raise terrain", .Lower = "Lower terrain", .Smooth = "Smooth terrain", .Flatten = "Flatten terrain"}
    ed_begin_group(e, LABELS[s.brush])
    for t in tiles { ed_set_prop(e, id, strings.clone(t.key, context.temp_allocator), t.text) }
    ed_end_group(e)
    return
}
