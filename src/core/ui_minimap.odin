package voidengine

// ============================================================================
// ui_minimap: a minimap widget on the immediate-mode draw list, for 2D games
// (world x, y) and 3D games (pass x, z). Minimap holds the transform: the
// world point at the map's centre, the zoom (map px per world unit) and a
// rotation (0: north-up, the world's -y at the top; set it from the
// player's heading with minimap_heading_up for a map that turns with the
// player). The map is a
// rect or a circle; everything drawn through it is clipped to that shape.
//
//   m := ve.minimap_make({x, y, w, h})          // or .Circle
//   ve.minimap_fit(&m, lo, hi, 8)               // a whole level / track, north-up
//   ve.minimap_begin(&ui, &m)                   // background and border
//   ve.minimap_grid(&ui, &m, W, H, 1, {0, 0}, tile_colour, &world)   // tiles, with fog in the colour
//   ve.minimap_polyline(&ui, &m, track[:], ink, dot = 3, every = 3)  // a track as dots
//   ve.minimap_marker(&ui, &m, pos, .Square, red, 6)                // units, items
//   ve.minimap_arrow(&ui, &m, hero_pos, hero_heading, white, 9)     // the player
//   ve.minimap_objective(&ui, &m, goal, amber, 6)                   // pinned to the edge when outside
//   ve.minimap_end(&ui, &m)
//
// The draw list is axis-aligned rects, so shapes (circles, the arrow, a
// rotated map's tiles) are drawn as rows of rects: exact on screen, a few
// more commands. A fog hook (Minimap.fog) hides markers in unseen places;
// tile fog is the grid colour callback's job (it knows explored / seen).
// ============================================================================

import "core:math"

Minimap_Shape :: enum u8 { Rect, Circle }

Minimap_Marker :: enum u8 { Square, Dot, Diamond, Cross, Ring }

Minimap :: struct {
    rect:       Ui_Rect,
    shape:      Minimap_Shape,
    center:     [2]f32, // world point at the middle of the map
    zoom:       f32,    // map px per world unit
    rotation:   f32,    // radians: the world turns by -rotation (0 = north-up)
    background: Ui_Color,
    border:     Ui_Color,
    border_px:  f32,
    fog:        proc(user: rawptr, p: [2]f32) -> bool, // false: p is unseen (markers there are hidden)
    fog_user:   rawptr,
    // while drawing
    old_clip:   Ui_Rect,
    old_clipping: bool,
}

minimap_make :: proc "contextless" (r: Ui_Rect, shape := Minimap_Shape.Rect) -> Minimap {
    return {rect = r, shape = shape, zoom = 1, background = {10, 12, 16, 220}, border = {255, 255, 255, 40}, border_px = 1}
}

// North-up, centred and zoomed so the world box lo..hi fits with `pad` px
// to spare on the tighter side.
minimap_fit :: proc "contextless" (m: ^Minimap, lo, hi: [2]f32, pad: f32 = 0) {
    span := hi - lo
    sx := span.x > 0 ? (m.rect.w - 2 * pad) / span.x : 1
    sy := span.y > 0 ? (m.rect.h - 2 * pad) / span.y : 1
    m.zoom = min(sx, sy)
    m.center = (lo + hi) * 0.5
    m.rotation = 0
}

// A map that turns with the player: `heading` (world radians, 0 = +x, the
// world's y pointing down the screen) points up the map.
minimap_heading_up :: proc "contextless" (m: ^Minimap, heading: f32) {
    m.rotation = heading + math.PI / 2
}

// World point to screen (map) point.
minimap_to_map :: proc "contextless" (m: ^Minimap, p: [2]f32) -> [2]f32 {
    d := (p - m.center) * m.zoom
    if m.rotation != 0 {
        c, s := math.cos(-m.rotation), math.sin(-m.rotation)
        d = {d.x * c - d.y * s, d.x * s + d.y * c}
    }
    return {m.rect.x + m.rect.w * 0.5 + d.x, m.rect.y + m.rect.h * 0.5 + d.y}
}

// Screen (map) point back to the world (a click on the minimap).
minimap_to_world :: proc "contextless" (m: ^Minimap, q: [2]f32) -> [2]f32 {
    d := q - [2]f32{m.rect.x + m.rect.w * 0.5, m.rect.y + m.rect.h * 0.5}
    if m.rotation != 0 {
        c, s := math.cos(m.rotation), math.sin(m.rotation)
        d = {d.x * c - d.y * s, d.x * s + d.y * c}
    }
    return m.center + d / (m.zoom != 0 ? m.zoom : 1)
}

// Is a screen point inside the map's shape?
minimap_inside :: proc "contextless" (m: ^Minimap, q: [2]f32) -> bool {
    if !ui_rect_contains(m.rect, q) { return false }
    if m.shape == .Rect { return true }
    c := [2]f32{m.rect.x + m.rect.w * 0.5, m.rect.y + m.rect.h * 0.5}
    r := min(m.rect.w, m.rect.h) * 0.5
    d := q - c
    return d.x * d.x + d.y * d.y <= r * r
}

// The x span of the circle on screen row y (Circle maps).
@(private = "file")
minimap_row_span :: proc "contextless" (m: ^Minimap, y: f32) -> (x0, x1: f32, ok: bool) {
    if m.shape == .Rect { return m.rect.x, m.rect.x + m.rect.w, y >= m.rect.y && y < m.rect.y + m.rect.h }
    c := [2]f32{m.rect.x + m.rect.w * 0.5, m.rect.y + m.rect.h * 0.5}
    r := min(m.rect.w, m.rect.h) * 0.5
    dy := y - c.y
    if abs(dy) >= r { return 0, 0, false }
    hw := math.sqrt(r * r - dy * dy)
    return c.x - hw, c.x + hw, true
}

// A rect clipped to the map's shape (rows of rects for a circle).
minimap_rect :: proc(ui: ^Ui, m: ^Minimap, r: Ui_Rect, c: Ui_Color) {
    if m.shape == .Rect { ui_rect(ui, r, c); return } // the clip rect does it
    y := math.floor(r.y)
    for y < r.y + r.h {
        y1 := min(y + 1, r.y + r.h)
        y0 := max(y, r.y)
        if x0, x1, ok := minimap_row_span(m, y + 0.5); ok {
            a, b := max(x0, r.x), min(x1, r.x + r.w)
            if b > a { ui_rect(ui, {a, y0, b - a, y1 - y0}, c) }
        }
        y += 1
    }
}

// Starts drawing: the background in the map's shape, and clipping to its
// rect (circles clip per row as well).
minimap_begin :: proc(ui: ^Ui, m: ^Minimap) {
    m.old_clip, m.old_clipping = ui.clip, ui.clipping
    r := m.rect
    if m.border[3] > 0 && m.border_px > 0 {
        b := m.border_px
        if m.shape == .Rect {
            ui_rect(ui, {r.x - b, r.y - b, r.w + 2 * b, r.h + 2 * b}, m.border)
        } else {
            big := m^
            big.rect = {r.x - b, r.y - b, r.w + 2 * b, r.h + 2 * b}
            minimap_rect(ui, &big, big.rect, m.border)
        }
    }
    ui.clip, ui.clipping = r, true
    if m.background[3] > 0 { minimap_rect(ui, m, r, m.background) }
}

minimap_end :: proc(ui: ^Ui, m: ^Minimap) {
    ui.clip, ui.clipping = m.old_clip, m.old_clipping
}

// A w x h grid of world cells (cell world units each, the first at
// `origin`): colour_at gives each cell's colour (alpha 0: not drawn) and is
// where fog of war belongs. North-up rect maps draw runs of equal colour per
// row; rotated or circular maps draw each cell's footprint as rows of rects.
minimap_grid :: proc(ui: ^Ui, m: ^Minimap, w, h: int, cell: f32, origin: [2]f32, colour_at: proc(user: rawptr, x, y: int) -> Ui_Color, user: rawptr) {
    if m.rotation == 0 && m.shape == .Rect {
        k := cell * m.zoom
        o := minimap_to_map(m, origin)
        for y in 0 ..< h {
            run_x, run_col := 0, Ui_Color{}
            for x in 0 ..= w {
                col := x < w ? colour_at(user, x, y) : Ui_Color{}
                if x == w || col != run_col {
                    if x > run_x && run_col[3] > 0 { ui_rect(ui, {o.x + f32(run_x) * k, o.y + f32(y) * k, f32(x - run_x) * k, k}, run_col) }
                    run_x, run_col = x, col
                }
            }
        }
        return
    }
    // general case: a square of the cell's size at its transformed centre
    k := max(cell * m.zoom, 1)
    for y in 0 ..< h {
        for x in 0 ..< w {
            col := colour_at(user, x, y)
            if col[3] == 0 { continue }
            q := minimap_to_map(m, origin + {(f32(x) + 0.5) * cell, (f32(y) + 0.5) * cell})
            minimap_rect(ui, m, {q.x - k * 0.5 - 0.35, q.y - k * 0.5 - 0.35, k + 0.7, k + 0.7}, col)
        }
    }
}

// Is p hidden by the fog hook?
minimap_fogged :: proc(m: ^Minimap, p: [2]f32) -> bool { return m.fog != nil && !m.fog(m.fog_user, p) }

// A marker at a world point, `size` px; hidden outside the map or in fog
// (unless always). Returns false when not drawn.
minimap_marker :: proc(ui: ^Ui, m: ^Minimap, p: [2]f32, kind: Minimap_Marker, color: Ui_Color, size: f32 = 5, always := false, thickness: f32 = 2) -> bool {
    if !always && minimap_fogged(m, p) { return false }
    q := minimap_to_map(m, p)
    if !minimap_inside(m, q) { return false }
    minimap_marker_at(ui, m, q, kind, color, size, thickness)
    return true
}

// A marker at a screen point (already on the map).
minimap_marker_at :: proc(ui: ^Ui, m: ^Minimap, q: [2]f32, kind: Minimap_Marker, color: Ui_Color, size: f32, thickness: f32 = 2) {
    h := size * 0.5
    switch kind {
    case .Square:
        minimap_rect(ui, m, {q.x - h, q.y - h, size, size}, color)
    case .Cross:
        t := thickness
        minimap_rect(ui, m, {q.x - h, q.y - t * 0.5, size, t}, color)
        minimap_rect(ui, m, {q.x - t * 0.5, q.y - h, t, size}, color)
    case .Dot, .Ring, .Diamond:
        y := math.floor(q.y - h)
        for y < q.y + h {
            dy := y + 0.5 - q.y
            hw: f32
            if kind == .Diamond { hw = h - abs(dy) } else { hw = h * h - dy * dy > 0 ? math.sqrt(h * h - dy * dy) : 0 }
            if hw > 0 {
                if kind == .Ring {
                    ih := h - thickness
                    iw := ih * ih - dy * dy > 0 ? math.sqrt(ih * ih - dy * dy) : 0
                    if iw <= 0 {
                        minimap_rect(ui, m, {q.x - hw, y, 2 * hw, 1}, color)
                    } else {
                        minimap_rect(ui, m, {q.x - hw, y, hw - iw, 1}, color)
                        minimap_rect(ui, m, {q.x + iw, y, hw - iw, 1}, color)
                    }
                } else {
                    minimap_rect(ui, m, {q.x - hw, y, 2 * hw, 1}, color)
                }
            }
            y += 1
        }
    }
}

// The player arrow: a triangle `size` px long pointing along heading (world
// radians, 0 = +x, y down as the world's y), drawn in rows of rects.
minimap_arrow :: proc(ui: ^Ui, m: ^Minimap, p: [2]f32, heading: f32, color: Ui_Color, size: f32 = 9) {
    q := minimap_to_map(m, p)
    a := heading - m.rotation
    dir := [2]f32{math.cos(a), math.sin(a)}
    side := [2]f32{-dir.y, dir.x}
    tip := q + dir * size * 0.6
    l := q - dir * size * 0.4 + side * size * 0.38
    r := q - dir * size * 0.4 - side * size * 0.38
    notch := q - dir * size * 0.15
    minimap_triangle(ui, m, tip, l, notch, color)
    minimap_triangle(ui, m, tip, notch, r, color)
}

// A filled triangle in rows of rects (clipped to the map).
minimap_triangle :: proc(ui: ^Ui, m: ^Minimap, a, b, c: [2]f32, color: Ui_Color) {
    y0 := math.floor(min(a.y, b.y, c.y))
    y1 := math.ceil(max(a.y, b.y, c.y))
    edges := [3][2][2]f32{{a, b}, {b, c}, {c, a}}
    for y := y0; y < y1; y += 1 {
        yc := y + 0.5
        lo, hi := f32(1e9), f32(-1e9)
        for e in edges {
            p0, p1 := e[0], e[1]
            if (p0.y <= yc && p1.y > yc) || (p1.y <= yc && p0.y > yc) {
                x := p0.x + (yc - p0.y) / (p1.y - p0.y) * (p1.x - p0.x)
                lo, hi = min(lo, x), max(hi, x)
            }
        }
        if hi > lo { minimap_rect(ui, m, {math.round(lo), y, max(math.round(hi) - math.round(lo), 1), 1}, color) }
    }
}

// A polyline as dots of `dot` px: every `every`-th point (1: all), or, with
// step_px > 0, a dot every step_px along the segments. closed joins the
// last point to the first.
minimap_polyline :: proc(ui: ^Ui, m: ^Minimap, pts: [][2]f32, color: Ui_Color, dot: f32 = 2, every := 1, step_px: f32 = 0, closed := false) {
    n := len(pts)
    if n == 0 { return }
    if step_px <= 0 {
        for i := 0; i < n; i += max(every, 1) {
            q := minimap_to_map(m, pts[i])
            if minimap_inside(m, q) { minimap_rect(ui, m, {q.x - dot * 0.5, q.y - dot * 0.5, dot, dot}, color) }
        }
        return
    }
    segs := closed ? n : n - 1
    carry: f32
    for i in 0 ..< segs {
        a, b := minimap_to_map(m, pts[i]), minimap_to_map(m, pts[(i + 1) % n])
        d := b - a
        l := math.sqrt(d.x * d.x + d.y * d.y)
        t := carry
        for t < l {
            q := a + d * (t / l)
            if minimap_inside(m, q) { minimap_rect(ui, m, {q.x - dot * 0.5, q.y - dot * 0.5, dot, dot}, color) }
            t += step_px
        }
        carry = t - l
    }
}

// An objective marker: on the map where it is, or pinned to the map's edge
// in its direction when outside (so the player knows which way to go).
// Returns true when pinned.
minimap_objective :: proc(ui: ^Ui, m: ^Minimap, p: [2]f32, color: Ui_Color, size: f32 = 6) -> (pinned: bool) {
    q := minimap_to_map(m, p)
    if minimap_inside(m, q) {
        minimap_marker_at(ui, m, q, .Diamond, color, size + 2)
        return false
    }
    c := [2]f32{m.rect.x + m.rect.w * 0.5, m.rect.y + m.rect.h * 0.5}
    d := q - c
    l := math.sqrt(d.x * d.x + d.y * d.y)
    if l <= 0 { return false }
    d /= l
    edge: f32
    if m.shape == .Circle {
        edge = min(m.rect.w, m.rect.h) * 0.5 - size * 0.7
    } else {
        ex := abs(d.x) > 1e-6 ? (m.rect.w * 0.5 - size * 0.7) / abs(d.x) : 1e9
        ey := abs(d.y) > 1e-6 ? (m.rect.h * 0.5 - size * 0.7) / abs(d.y) : 1e9
        edge = min(ex, ey)
    }
    minimap_marker_at(ui, m, c + d * edge, .Diamond, color, size)
    return true
}
