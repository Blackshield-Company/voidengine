package voidengine

import "core:math"
import SDL "vendor:sdl2"

// ============================================================================
// tilemap_iso — isometric projection for tile grids (genre Phase 5,
// docs/HEX-ISO.md): 2:1 diamonds laid out as a rotated diamond map, or
// staggered rows (every other row shifted by half a tile, a rectangular
// screen footprint). Tile (x, y) of any grid (a Tilemap, a Dungeon, the
// game's own array) maps to a screen centre, back; draw order front to back
// is given, tiles can stand at height levels (raised by level * height px),
// and picking takes the heights into account.
//
//   proj := Iso_Proj{kind = .Diamond, tile = {64, 32}, origin = {640, 80}, level_px = 16}
//   c := iso_to_screen(proj, {x, y}, level)
//   t, ok := iso_pick(proj, mouse, w, h)                 // flat
//   t, ok := iso_pick_heights(proj, mouse, w, h, heights) // raised tiles
//   for t in iso_draw_order(proj, w, h) { ... }          // back to front
//   tilemap_render_iso(ren, tm, proj, colors, heights)   // SDL: filled diamonds with sides
// ============================================================================

Iso_Kind :: enum u8 { Diamond, Staggered }

Iso_Proj :: struct {
    kind:     Iso_Kind,
    tile:     [2]f32, // diamond width and height in px (2:1, e.g. 64 x 32)
    origin:   [2]f32, // screen centre of tile (0, 0) at level 0
    level_px: f32,    // screen px per height level
}

// Screen centre of the top face of tile t at a height level.
iso_to_screen :: proc "contextless" (p: Iso_Proj, t: [2]int, level := 0) -> [2]f32 {
    hw, hh := p.tile.x / 2, p.tile.y / 2
    c: [2]f32
    switch p.kind {
    case .Diamond: c = {f32(t.x - t.y) * hw, f32(t.x + t.y) * hh}
    case .Staggered: c = {f32(t.x) * p.tile.x + f32(t.y & 1) * hw, f32(t.y) * hh}
    }
    return p.origin + c - {0, f32(level) * p.level_px}
}

// Diamond-map cell under a screen point on the level-0 plane (unbounded).
@(private = "file")
iso_diamond_cell :: proc "contextless" (p: Iso_Proj, s: [2]f32) -> [2]int {
    a := (s.x - p.origin.x) / (p.tile.x / 2)
    b := (s.y - p.origin.y) / (p.tile.y / 2)
    fx := (a + b) / 2
    fy := (b - a) / 2
    return {int(math.floor(fx + 0.5)), int(math.floor(fy + 0.5))}
}

// The tile whose level-0 diamond holds the screen point (exact on diamonds).
iso_from_screen :: proc "contextless" (p: Iso_Proj, s: [2]f32) -> [2]int {
    d := iso_diamond_cell(p, s)
    switch p.kind {
    case .Diamond: return d
    case .Staggered:
        // a staggered map is a diamond map with renamed cells: y = a + b, x = (a - b - (y & 1)) / 2
        y := d.x + d.y
        return {(d.x - d.y - (y & 1)) / 2, y}
    }
    return d
}

// Flat picking inside a w x h map.
iso_pick :: proc "contextless" (p: Iso_Proj, s: [2]f32, w, h: int) -> (t: [2]int, ok: bool) {
    t = iso_from_screen(p, s)
    return t, t.x >= 0 && t.y >= 0 && t.x < w && t.y < h
}

// Picking with raised tiles (heights[y * w + x] levels): among the tiles
// whose raised top face holds the point, the one drawn last (frontmost).
iso_pick_heights :: proc(p: Iso_Proj, s: [2]f32, w, h: int, heights: []i32) -> (t: [2]int, ok: bool) {
    top := 0
    for v in heights { top = max(top, int(v)) }
    best_depth := f32(-1e30)
    for level in 0 ..= top {
        c := iso_from_screen(p, s + {0, f32(level) * p.level_px})
        if c.x < 0 || c.y < 0 || c.x >= w || c.y >= h || int(heights[c.y * w + c.x]) != level { continue }
        d := iso_depth(p, c, level)
        if d > best_depth { best_depth, t, ok = d, c, true }
    }
    return
}

// Sort key for drawing: larger is nearer the viewer (draw later). Sprites
// standing on tile t at a level use the same key (plus a small bias).
iso_depth :: proc "contextless" (p: Iso_Proj, t: [2]int, level := 0) -> f32 {
    base := iso_to_screen(p, t, 0).y
    return base + f32(level) * 0.001 + f32(t.x) * 1e-5
}

// Every tile of a w x h map, back to front.
iso_draw_order :: proc(p: Iso_Proj, w, h: int, allocator := context.allocator) -> [dynamic][2]int {
    out := make([dynamic][2]int, 0, w * h, allocator)
    switch p.kind {
    case .Diamond:
        for s in 0 ..< w + h - 1 {
            for x in max(0, s - h + 1) ..= min(w - 1, s) { append(&out, [2]int{x, s - x}) }
        }
    case .Staggered:
        for y in 0 ..< h { for x in 0 ..< w { append(&out, [2]int{x, y}) } }
    }
    return out
}

// The four corners of the top face (top, right, bottom, left).
iso_diamond :: proc "contextless" (p: Iso_Proj, t: [2]int, level := 0) -> [4][2]f32 {
    c := iso_to_screen(p, t, level)
    hw, hh := p.tile.x / 2, p.tile.y / 2
    return {c + {0, -hh}, c + {hw, 0}, c + {0, hh}, c + {-hw, 0}}
}

// A filled convex polygon on the SDL 2D renderer, one span per pixel row
// (rows sampled at their centre, so polygons sharing an edge tile without gaps).
sdl_fill_convex :: proc(ren: ^SDL.Renderer, v: [][2]f32, col: [4]u8) {
    if len(v) < 3 { return }
    SDL.SetRenderDrawColor(ren, col[0], col[1], col[2], col[3])
    y0, y1 := f32(1e9), f32(-1e9)
    for p in v { y0, y1 = min(y0, p.y), max(y1, p.y) }
    for y := math.floor(y0); y <= math.ceil(y1); y += 1 {
        yc := y + 0.5
        lo, hi := f32(1e9), f32(-1e9)
        for i in 0 ..< len(v) {
            p, q := v[i], v[(i + 1) % len(v)]
            if (p.y <= yc) == (q.y <= yc) { continue }
            x := p.x + (yc - p.y) / (q.y - p.y) * (q.x - p.x)
            lo, hi = min(lo, x), max(hi, x)
        }
        x0, x1 := math.round(lo), math.round(hi)
        if x1 > x0 {
            r := SDL.FRect{x0, y, x1 - x0, 1}
            SDL.RenderFillRectF(ren, &r)
        }
    }
}

// A filled convex quad.
iso_fill_quad :: proc(ren: ^SDL.Renderer, q: [4][2]f32, col: [4]u8) {
    pts := q
    sdl_fill_convex(ren, pts[:], col)
}

@(private = "file")
shade :: proc "contextless" (c: [4]u8, k: f32) -> [4]u8 { return {u8(f32(c[0]) * k), u8(f32(c[1]) * k), u8(f32(c[2]) * k), c[3]} }

// Draw a tilemap in iso: each tile id's colour (colors[id], ids outside are
// skipped), raised by heights (nil = flat) with lit / shaded sides, back to front.
tilemap_render_iso :: proc(ren: ^SDL.Renderer, tm: ^Tilemap, p: Iso_Proj, colors: [][4]u8, heights: []i32 = nil) {
    w, h := int(tm.width), int(tm.height)
    for t in iso_draw_order(p, w, h, context.temp_allocator) {
        id := tilemap_get(tm, i32(t.x), i32(t.y))
        if id < 0 || int(id) >= len(colors) { continue }
        lv := heights != nil ? int(heights[t.y * w + t.x]) : 0
        iso_draw_block(ren, p, t, lv, colors[id])
    }
}

// One raised tile: two side faces down to level 0, then the top face.
iso_draw_block :: proc(ren: ^SDL.Renderer, p: Iso_Proj, t: [2]int, level: int, col: [4]u8) {
    top := iso_diamond(p, t, level)
    if level > 0 {
        drop := [2]f32{0, f32(level) * p.level_px}
        iso_fill_quad(ren, {top[3], top[2], top[2] + drop, top[3] + drop}, shade(col, 0.72)) // left side
        iso_fill_quad(ren, {top[2], top[1], top[1] + drop, top[2] + drop}, shade(col, 0.55)) // right side
    }
    iso_fill_quad(ren, top, col)
}
