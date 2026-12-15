package voidengine

// ============================================================================
// ui_world_map: a top-down debug view of a World_Stream (world_stream.odin),
// drawn with the UI rects and text so it works in any game and in shots.
// The cells around the focus: loaded ones filled and coloured by the terrain
// LOD ring their nearest edge falls in, requested ones outlined, the load
// (white) and unload (red) radii as dotted circles, the player, the
// direction to the world's zero (where the origin started), and a panel with
// the budget bar and the counters (cells, pending, MB, peak, rebases,
// update / generate / integrate times, evictions).
// ============================================================================

import "core:fmt"
import "core:math"

UI_WORLD_RING_COLORS := [8]Ui_Color{
    {80, 200, 120, 230}, {150, 215, 90, 225}, {220, 210, 80, 220}, {235, 160, 70, 215},
    {225, 105, 80, 210}, {190, 80, 150, 205}, {130, 90, 200, 200}, {90, 100, 170, 195},
}

// rect: x, y, w, h in pixels (the map is square: the smaller side), scale: text scale.
ui_world_map :: proc(ui: ^Ui, ws: ^World_Stream, rect: [4]f32, scale: f32 = 1, gw: ^GL3D_World = nil) {
    d := &ws.desc
    side := min(rect[2], rect[3])
    cx, cy := rect[0] + side / 2, rect[1] + side / 2
    span := d.unload_radius * 2.3 // metres across the map
    px := side / span             // pixels per metre
    ui_rect(ui, {rect[0], rect[1], side, side}, {12, 14, 20, 225})
    fw := local_to_world(&ws.origin, ws.focus)
    fk := world_stream_key_at(ws, fw.x, fw.z)
    reach := i32(math.ceil(f64(span) / 2 / f64(d.cell_size))) + 1
    cs := d.cell_size * px
    for dz in -reach ..= reach {
        for dx in -reach ..= reach {
            k := Stream_Key{fk.x + dx, fk.y + dz}
            corner := world_stream_cell_corner(ws, k)
            x := cx + f32(corner.x - fw.x) * px
            y := cy + f32(corner.y - fw.z) * px
            if x + cs < rect[0] || y + cs < rect[1] || x > rect[0] + side || y > rect[1] + side { continue }
            x0, y0 := max(x, rect[0]), max(y, rect[1])
            x1, y1 := min(x + cs, rect[0] + side), min(y + cs, rect[1] + side)
            if c := ws.cells[k] or_else nil; c != nil {
                col := UI_WORLD_RING_COLORS[world_ring_of(ws, c.dist)]
                ui_rect(ui, {x0 + 1, y0 + 1, x1 - x0 - 2, y1 - y0 - 2}, col)
                if ed, ok := ws.edits[k]; ok && len(ed.edits) > 0 {
                    ui_rect(ui, {x0 + 3, y0 + 3, 5 * scale, 5 * scale}, {255, 255, 255, 255}) // has edits
                }
            } else if _, req := ws.requested[k]; req {
                ui_rect(ui, {x0 + 1, y0 + 1, x1 - x0 - 2, 2}, {200, 200, 210, 200})
                ui_rect(ui, {x0 + 1, y1 - 3, x1 - x0 - 2, 2}, {200, 200, 210, 200})
                ui_rect(ui, {x0 + 1, y0 + 1, 2, y1 - y0 - 2}, {200, 200, 210, 200})
                ui_rect(ui, {x1 - 3, y0 + 1, 2, y1 - y0 - 2}, {200, 200, 210, 200})
            } else {
                ui_rect(ui, {x0 + 1, y0 + 1, x1 - x0 - 2, y1 - y0 - 2}, {28, 30, 38, 200})
            }
        }
    }
    // the radii
    circle :: proc(ui: ^Ui, cx, cy, r: f32, col: Ui_Color, rect: [4]f32, side: f32) {
        n := max(int(r * 0.5), 24)
        for i in 0 ..< n {
            a := f32(i) / f32(n) * math.TAU
            x, y := cx + math.cos(a) * r, cy + math.sin(a) * r
            if x < rect[0] || y < rect[1] || x > rect[0] + side - 2 || y > rect[1] + side - 2 { continue }
            ui_rect(ui, {x - 1, y - 1, 2, 2}, col)
        }
    }
    circle(ui, cx, cy, d.load_radius * px, {240, 240, 240, 230}, rect, side)
    circle(ui, cx, cy, d.unload_radius * px, {255, 90, 80, 230}, rect, side)
    if d.full_radius > 0 { circle(ui, cx, cy, d.full_radius * px, {120, 220, 255, 200}, rect, side) }
    // the player
    ui_rect(ui, {cx - 4 * scale, cy - 4 * scale, 8 * scale, 8 * scale}, {255, 255, 255, 255})
    ui_rect(ui, {cx - 2 * scale, cy - 2 * scale, 4 * scale, 4 * scale}, {255, 60, 120, 255})
    // toward the world's zero, at the map's edge
    if fw.x * fw.x + fw.z * fw.z > 1 {
        l := math.sqrt(fw.x * fw.x + fw.z * fw.z)
        ux, uz := f32(-fw.x / l), f32(-fw.z / l)
        ex, ey := cx + ux * side * 0.45, cy + uz * side * 0.45
        ui_rect(ui, {ex - 3 * scale, ey - 3 * scale, 6 * scale, 6 * scale}, {255, 220, 90, 255})
    }
    // the panel under (or beside) the map
    st := &ws.stats
    tx := rect[0] + 8 * scale
    ty := rect[1] + side + 8 * scale
    if rect[3] - side < 120 * scale { tx, ty = rect[0] + side + 12 * scale, rect[1] + 6 * scale }
    line :: proc(ui: ^Ui, x: f32, y: ^f32, s: f32, text: string, col := Ui_Color{230, 232, 238, 255}) {
        ui_text_scaled(ui, x, y^, text, col, 1.0 * s, {0, 0, 0, 200})
        y^ += 17 * s
    }
    mb :: proc(b: int) -> f64 { return f64(b) / (1024 * 1024) }
    frac := f32(st.bytes) / f32(max(st.budget_bytes, 1))
    ui_bar(ui, {tx, ty, 220 * scale, 12 * scale}, clamp(frac, 0, 1), f32(st.peak_bytes) / f32(max(st.budget_bytes, 1)),
        Ui_Bar_Style{fill = frac > 0.9 ? Ui_Color{235, 110, 80, 255} : Ui_Color{110, 200, 255, 255}, back = {30, 34, 40, 220}, border = {90, 96, 108, 220}, border_px = 1})
    ty += 18 * scale
    line(ui, tx, &ty, scale, fmt.tprintf("budget %.2f / %.1f MB (peak %.2f)  cells %d / %d max", mb(st.bytes), mb(st.budget_bytes), mb(st.peak_bytes), st.cells, st.max_cells))
    line(ui, tx, &ty, scale, fmt.tprintf("pending %d  in %d  out %d  evicted %d  live %d", st.pending, st.loaded_total, st.unloaded_total, st.budget_evictions, st.live_cells))
    gen := st.loaded_total > 0 ? st.gen_us_sum / f64(st.loaded_total) : 0
    line(ui, tx, &ty, scale, fmt.tprintf("generate %.2f ms avg (worker)  integrate %.2f ms max  update %.2f ms", gen / 1000, st.integrate_us_max / 1000, st.update_us_last / 1000))
    line(ui, tx, &ty, scale, fmt.tprintf("origin %.0f, %.0f  rebases %d (last %.0f us)", ws.origin.offset.x, ws.origin.offset.z, st.rebases, st.rebase_us_last))
    if gw != nil {
        g := &gw.stats
        line(ui, tx, &ty, scale, fmt.tprintf("drawn cells %d  chunks %d (LOD %d/%d/%d/%d/%d)  props %d full + %d impostor", g.drawn, g.chunks,
            g.chunk_lod[0], g.chunk_lod[1], g.chunk_lod[2], g.chunk_lod[3], g.chunk_lod[4], g.near, g.far))
    }
}
