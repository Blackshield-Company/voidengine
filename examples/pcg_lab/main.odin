package pcg_lab

// Debug views and timings for the procedural generation kit, the hex and iso
// grids and the environment kit (genre Phase 5: docs/PROCGEN.md,
// docs/HEX-ISO.md, docs/ENVIRONMENT.md). Not a starter: a tool to look at
// what the generators make and to measure them.
//
//   pcg_lab --shot out.bmp --view wfc|dungeon|biomes|hex|iso [--seed N]
//                     one 1280 x 720 frame on a software renderer (no window)
//   pcg_lab --bench [--seed N]
//                     PCGLAB lines: WFC solve time and restart rate on 64 x 64, generation
//                     time per floor, connectivity over 1000 seeds, hex A* on a large map,
//                     environment step cost
// Exit code 1 when a generated map breaks its rules (an unsolved WFC, a
// disconnected floor) or the shot cannot be written.

import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import SDL "vendor:sdl2"
import ve "voidengine:core"

SW, SH :: 1280, 720

INK :: ve.Ui_Color{236, 232, 220, 255}
DIM :: ve.Ui_Color{150, 146, 138, 255}
GOLD :: ve.Ui_Color{255, 210, 90, 255}
SHADOW :: ve.Ui_Color{0, 0, 0, 200}

main :: proc() {
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot, view := "", "wfc"
    bench := false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--seed" && i + 1 < len(args): i += 1; seed, _ = strconv.parse_u64(args[i])
        case args[i] == "--shot" && i + 1 < len(args): i += 1; shot = args[i]
        case args[i] == "--view" && i + 1 < len(args): i += 1; view = args[i]
        case args[i] == "--bench": bench = true
        case:
            fmt.eprintln("usage: pcg_lab [--seed N] (--shot FILE.bmp --view wfc|dungeon|biomes|hex|iso | --bench)")
            os.exit(2)
        }
    }
    ok := true
    if bench { ok = run_bench(seed) }
    if len(shot) > 0 { ok = render_shot(shot, view, seed) && ok }
    if !bench && len(shot) == 0 { fmt.eprintln("pcg_lab: --shot or --bench"); os.exit(2) }
    os.exit(ok ? 0 : 1)
}

// ---------------------------------------------------------------- WFC rules

// Five terrain tiles in a chain: water - sand - grass - forest - rock; each
// touches itself and its neighbours in the chain.
WFC_NAMES := [5]string{"water", "sand", "grass", "forest", "rock"}
WFC_WEIGHTS := [5]f32{2, 0.6, 6, 4, 1.2}
WFC_COLORS := [5][4]u8{{48, 100, 170, 255}, {222, 204, 140, 255}, {108, 172, 78, 255}, {44, 112, 58, 255}, {130, 124, 120, 255}}

wfc_terrain_rules :: proc() -> (r: ve.Wfc_Rules) {
    for w in WFC_WEIGHTS { ve.wfc_rules_add_tile(&r, w) }
    for i in 0 ..< 5 {
        ve.wfc_rules_allow_all(&r, i, i)
        if i + 1 < 5 { ve.wfc_rules_allow_all(&r, i, i + 1) }
    }
    return
}

wfc_terrain :: proc(r: ^ve.Wfc_Rules, n: int, seed: u64) -> (s: ve.Wfc, res: ve.Wfc_Result, ms: f64) {
    s = ve.wfc_make(n, n, r, seed)
    ve.wfc_restrict_border(&s, 1 << 0) // water all round: an island
    ve.wfc_fix(&s, n / 2, n / 2, 4)    // a peak in the middle
    t0 := time.tick_now()
    res = ve.wfc_solve(&s)
    ms = time.duration_milliseconds(time.tick_since(t0))
    return
}

// Roads from edge labels (right, down, left, up; 1 = road): empty ground,
// straights, corners, T junctions and a crossing; neighbours must agree on
// the shared edge (wfc_rules_from_edges).
ROAD_TILES := [12]ve.Wfc_Tile{
    {{0, 0, 0, 0}, 10},
    {{1, 0, 1, 0}, 2}, {{0, 1, 0, 1}, 2},
    {{1, 1, 0, 0}, 0.5}, {{0, 1, 1, 0}, 0.5}, {{0, 0, 1, 1}, 0.5}, {{1, 0, 0, 1}, 0.5},
    {{1, 1, 1, 0}, 0.25}, {{0, 1, 1, 1}, 0.25}, {{1, 0, 1, 1}, 0.25}, {{1, 1, 0, 1}, 0.25},
    {{1, 1, 1, 1}, 0.15},
}

wfc_road_rules :: proc() -> (r: ve.Wfc_Rules) {
    tiles := ROAD_TILES
    ve.wfc_rules_from_edges(&r, tiles[:])
    return
}

wfc_roads :: proc(r: ^ve.Wfc_Rules, n: int, seed: u64) -> (s: ve.Wfc, res: ve.Wfc_Result, ms: f64) {
    s = ve.wfc_make(n, n, r, seed)
    road_border(&s, n)
    ve.wfc_fix(&s, n / 2, n / 2, 11) // a crossing in the middle
    t0 := time.tick_now()
    res = ve.wfc_solve(&s)
    ms = time.duration_milliseconds(time.tick_since(t0))
    return
}

// Restrict each border cell to the tiles with no road on the outer edge(s).
road_border :: proc(s: ^ve.Wfc, n: int) {
    for y in 0 ..< n {
        for x in 0 ..< n {
            mask := u64(0)
            for t, i in ROAD_TILES {
                e := t.edges
                if (x == n - 1 && e[0] == 1) || (y == n - 1 && e[1] == 1) || (x == 0 && e[2] == 1) || (y == 0 && e[3] == 1) { continue }
                mask |= u64(1) << u64(i)
            }
            if x == 0 || y == 0 || x == n - 1 || y == n - 1 { ve.wfc_restrict(s, x, y, mask) }
        }
    }
}

// ---------------------------------------------------------------- drawing helpers

rect :: proc(ren: ^SDL.Renderer, x, y, w, h: f32, c: [4]u8) {
    SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], c[3])
    r := SDL.FRect{x, y, w, h}
    SDL.RenderFillRectF(ren, &r)
}

outline_poly :: proc(ren: ^SDL.Renderer, pts: [][2]f32, c: [4]u8) {
    SDL.SetRenderDrawColor(ren, c[0], c[1], c[2], c[3])
    for i in 0 ..< len(pts) {
        a, b := pts[i], pts[(i + 1) % len(pts)]
        SDL.RenderDrawLineF(ren, a.x, a.y, b.x, b.y)
    }
}

Lab :: struct {
    ren: ^SDL.Renderer,
    ui:  ve.Ui,
}

text :: proc(l: ^Lab, x, y: f32, s: string, c := INK, scale: f32 = 1.2) { ve.ui_text_scaled(&l.ui, x, y, s, c, scale, SHADOW) }

render_shot :: proc(path, view: string, seed: u64) -> bool {
    surf := SDL.CreateRGBSurfaceWithFormat(0, SW, SH, 32, u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return false }
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    if ren == nil { return false }
    defer SDL.DestroyRenderer(ren)
    defer ve.ui_draw_sdl_release()
    l := new(Lab)
    defer free(l)
    l.ren = ren
    ve.ui_init(&l.ui)
    defer ve.ui_destroy(&l.ui)
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    SDL.SetRenderDrawColor(ren, 14, 16, 22, 255)
    SDL.RenderClear(ren)
    ve.ui_hud_begin(&l.ui)
    ok := true
    switch view {
    case "wfc": ok = view_wfc(l, seed)
    case "dungeon": ok = view_dungeon(l, seed)
    case "biomes": view_biomes(l, seed)
    case "hex": view_hex(l, seed)
    case "iso": view_iso(l, seed)
    case:
        fmt.eprintln("--view: wfc, dungeon, biomes, hex or iso")
        return false
    }
    ve.ui_draw_sdl(ve.ui_end(&l.ui), ren)
    SDL.RenderPresent(ren)
    if SDL.SaveBMP(surf, strings.clone_to_cstring(path, context.temp_allocator)) != 0 { return false }
    fmt.printfln("PCGLAB shot=%s view=%s seed=%d %s", path, view, seed, ok ? "OK" : "FAIL")
    return ok
}

// ---------------------------------------------------------------- views

view_wfc :: proc(l: ^Lab, seed: u64) -> bool {
    r := wfc_road_rules()
    N :: 64
    s, res, ms := wfc_roads(&r, N, seed)
    defer ve.wfc_destroy(&s)
    C :: f32(10)
    ox, oy := f32(40), f32(40)
    for y in 0 ..< N {
        for x in 0 ..< N {
            px, py := ox + f32(x) * C, oy + f32(y) * C
            g := u8(96 + (x * 7 + y * 13) % 5 * 6)
            rect(l.ren, px, py, C, C, {g - 30, g + 50, g - 40, 255})
            t := ve.wfc_tile(&s, x, y)
            if t < 0 { rect(l.ren, px, py, C, C, {255, 0, 255, 255}); continue }
            e := ROAD_TILES[t].edges
            road := [4]u8{210, 196, 150, 255}
            if e[0] == 1 { rect(l.ren, px + 3, py + 3, C - 3, 4, road) }
            if e[1] == 1 { rect(l.ren, px + 3, py + 3, 4, C - 3, road) }
            if e[2] == 1 { rect(l.ren, px, py + 3, 7, 4, road) }
            if e[3] == 1 { rect(l.ren, px + 3, py, 4, 7, road) }
            if t == 0 && (x * 31 + y * 17 + int(seed)) % 11 == 0 { rect(l.ren, px + 2, py + 2, 5, 5, {40, 100, 50, 255}) } // a bush
        }
    }
    rect(l.ren, ox + N / 2 * C - 1, oy + N / 2 * C - 1, C + 2, C + 2, {255, 80, 90, 200})
    x := f32(740)
    text(l, x, 40, "Wave function collapse, tiled model", GOLD, 1.6)
    text(l, x, 76, fmt.tprintf("roads: %d x %d cells · 12 tiles from edge labels · seed %d", N, N, seed))
    text(l, x, 100, fmt.tprintf("solved: %v in %.1f ms", res.ok, ms), res.ok ? INK : ve.Ui_Color{255, 110, 90, 255})
    text(l, x, 124, fmt.tprintf("restarts %d · backtracks %d · collapses %d", res.restarts, res.backtracks, res.collapses))
    text(l, x, 160, "Rules and constraints", GOLD, 1.3)
    text(l, x, 184, "tiles: ground (weight 10), straights (2), corners (0.5),", DIM, 1.0)
    text(l, x, 204, "T junctions (0.25), crossing (0.15); edges must match", DIM, 1.0)
    text(l, x, 224, "border: no road leaves the map (wfc_restrict)", DIM, 1.0)
    text(l, x, 244, "centre: a crossing fixed (wfc_fix), red", DIM, 1.0)
    // the terrain chain: an island, and a contradiction it reports
    tr := wfc_terrain_rules()
    ts, tres, tms := wfc_terrain(&tr, 24, seed)
    defer ve.wfc_destroy(&ts)
    text(l, x, 290, "Terrain chain, 24 x 24: water - sand - grass - forest - rock", GOLD, 1.1)
    for yy in 0 ..< 24 {
        for xx in 0 ..< 24 {
            t := ve.wfc_tile(&ts, xx, yy)
            rect(l.ren, x + f32(xx) * 7, 318 + f32(yy) * 7, 7, 7, t >= 0 ? WFC_COLORS[t] : [4]u8{255, 0, 255, 255})
        }
    }
    text(l, x + 180, 320, fmt.tprintf("solved %v, %.1f ms", tres.ok, tms), INK, 1.0)
    text(l, x + 180, 340, "border water, rock fixed", DIM, 1.0)
    text(l, x + 180, 360, "in the middle", DIM, 1.0)
    bad := tr
    bs := ve.wfc_make(8, 8, &bad, seed)
    defer ve.wfc_destroy(&bs)
    ve.wfc_fix(&bs, 0, 0, 0)
    ve.wfc_fix(&bs, 1, 0, 4) // water next to rock: never allowed
    br := ve.wfc_solve(&bs, {max_restarts = 2, max_backtracks = 20})
    text(l, x, 520, "Failure report", GOLD, 1.3)
    text(l, x, 544, "water fixed beside rock on 8 x 8:", DIM, 1.0)
    text(l, x, 566, fmt.tprintf("ok=%v restarts=%d at cell (%d, %d)", br.ok, br.restarts, br.contradiction.x, br.contradiction.y), INK, 1.0)
    text(l, x, 588, br.why, ve.Ui_Color{255, 150, 120, 255}, 1.0)
    return res.ok && tres.ok && !br.ok
}

DUNGEON_KINDS := [4]string{"Rooms and corridors", "BSP", "Cellular caves", "Drunkard walks"}

gen_dungeon :: proc(k: int, w, h: int, seed: u64) -> ve.Dungeon {
    switch k {
    case 0: return ve.dungeon_generate(w, h, seed)
    case 1: return ve.dungeon_generate_bsp(w, h, seed)
    case 2: return ve.dungeon_generate_caves(w, h, seed)
    }
    return ve.dungeon_generate_drunkard(w, h, seed)
}

view_dungeon :: proc(l: ^Lab, seed: u64) -> bool {
    W, H :: 72, 38
    C :: f32(8)
    ok := true
    for k in 0 ..< 4 {
        ox := 30 + f32(k % 2) * 620
        oy := 44 + f32(k / 2) * 340
        d := gen_dungeon(k, W, H, ve.rng_seed_derive(seed, u64(k)))
        defer ve.dungeon_destroy(&d)
        rng := ve.rng_sub(seed, 100 + u64(k))
        start, _ := ve.dungeon_random_floor(&d, &rng)
        dist := ve.dungeon_distances(&d, start, context.temp_allocator)
        far, steps := ve.dungeon_farthest(&d, start)
        connected := ve.dungeon_connected(&d)
        ok = ok && connected
        for y in 0 ..< H {
            for x in 0 ..< W {
                i := y * W + x
                if d.wall[i] {
                    rect(l.ren, ox + f32(x) * C, oy + f32(y) * C, C, C, {34, 32, 40, 255})
                    continue
                }
                t := dist[i] >= 0 ? f32(dist[i]) / f32(max(steps, 1)) : 0
                col := [4]u8{u8(60 + 180 * t), u8(170 - 90 * t), u8(200 - 150 * t), 255}
                rect(l.ren, ox + f32(x) * C, oy + f32(y) * C, C - 1, C - 1, col)
            }
        }
        for rm in d.rooms {
            pts := [4][2]f32{{ox + f32(rm.x) * C, oy + f32(rm.y) * C}, {ox + f32(rm.x + rm.w) * C, oy + f32(rm.y) * C}, {ox + f32(rm.x + rm.w) * C, oy + f32(rm.y + rm.h) * C}, {ox + f32(rm.x) * C, oy + f32(rm.y + rm.h) * C}}
            outline_poly(l.ren, pts[:], {255, 255, 255, 120})
        }
        // Poisson-disk loot spots on the floor
        spots := ve.dungeon_scatter(&d, 6, ve.rng_seed_derive(seed, 200 + u64(k)), context.temp_allocator)
        for s in spots { rect(l.ren, ox + f32(s.x) * C + 2, oy + f32(s.y) * C + 2, C - 4, C - 4, {255, 220, 80, 255}) }
        rect(l.ren, ox + f32(start.x) * C - 1, oy + f32(start.y) * C - 1, C + 2, C + 2, {80, 255, 120, 255})
        rect(l.ren, ox + f32(far.x) * C - 1, oy + f32(far.y) * C - 1, C + 2, C + 2, {255, 70, 90, 255})
        text(l, ox, oy - 26, fmt.tprintf("%s · %d rooms · farthest %d steps · connected %v", DUNGEON_KINDS[k], len(d.rooms), steps, connected), connected ? INK : ve.Ui_Color{255, 110, 90, 255}, 1.1)
    }
    text(l, 30, SH - 22, "distance from the start (green square) blue -> red; farthest cell red square; gold: Poisson-disk loot spots; white: rooms", DIM, 1.0)
    return ok
}

view_biomes :: proc(l: ^Lab, seed: u64) {
    W, H :: 200, 130
    C :: f32(5)
    m := ve.biome_map_generate(W, H, ve.BIOME_PARAMS_DEFAULT, seed)
    defer ve.biome_map_destroy(&m)
    ox, oy := f32(24), f32(40)
    for y in 0 ..< H {
        for x in 0 ..< W {
            b := ve.biome_at(&m, x, y)
            c := ve.BIOME_COLORS[b]
            k := 0.8 + 0.4 * m.height[y * W + x]
            rect(l.ren, ox + f32(x) * C, oy + f32(y) * C, C, C, {u8(min(f32(c[0]) * k, 255)), u8(min(f32(c[1]) * k, 255)), u8(min(f32(c[2]) * k, 255)), 255})
        }
    }
    hist := ve.biome_histogram(&m)
    x := f32(1048)
    text(l, x, 40, "Biome map", GOLD, 1.6)
    text(l, x, 70, fmt.tprintf("%d x %d · seed %d", W, H, seed), DIM, 1.0)
    text(l, x, 88, "height x moisture x temperature", DIM, 1.0)
    y := f32(118)
    for b in ve.Biome {
        c := ve.BIOME_COLORS[b]
        rect(l.ren, x, y, 16, 16, {c[0], c[1], c[2], 255})
        text(l, x + 24, y, fmt.tprintf("%s %.1f%%", ve.BIOME_NAMES[b], 100 * f32(hist[b]) / f32(W * H)), INK, 1.0)
        y += 24
    }
    text(l, 24, SH - 24, "the same Biome_Map feeds tilemaps (biome_map_to_tilemap) and terrain3d heightfields (biome_map_to_heightfield)", DIM, 1.0)
}

view_hex :: proc(l: ^Lab, seed: u64) {
    W, H :: 30, 17
    kind := ve.HEX_POINTY_ODD
    lay := ve.Hex_Layout{grid = kind, size = {20, 20}, origin = {44, 70}}
    cost := make([]u8, W * H, context.temp_allocator)
    opaque := make([]bool, W * H, context.temp_allocator)
    r := ve.rng_sub(seed, 7)
    for i in 0 ..< W * H {
        v := ve.rng_f32(&r)
        switch {
        case v < 0.1: cost[i] = ve.HEX_BLOCKED; opaque[i] = true // mountain
        case v < 0.3: cost[i] = 2 // forest
        case: cost[i] = 1
        }
    }
    g := ve.Hex_Grid{w = W, h = H, kind = kind, cost = cost, opaque = opaque}
    center := ve.hex_from_offset({9, 8}, kind)
    goal := ve.hex_from_offset({27, 3}, kind)
    for h in ([2]ve.Hex{center, goal}) { i := ve.hex_grid_index(&g, h); cost[i] = 1; opaque[i] = false }
    visible := make([]bool, W * H, context.temp_allocator)
    ve.hex_fov(&g, center, 7, visible)
    in_range := make(map[ve.Hex]bool, 64, context.temp_allocator)
    for h in ve.hex_range(center, 2, context.temp_allocator) { in_range[h] = true }
    ring := ve.hex_ring(center, 5, context.temp_allocator)
    path, total, found := ve.hex_path(&g, center, goal, 0, context.temp_allocator)
    pick_px := [2]f32{760, 470}
    picked := ve.hex_from_pixel(lay, pick_px)
    for i in 0 ..< W * H {
        h := ve.hex_grid_hex(&g, i)
        pts := ve.hex_corners(lay, h)
        col: [4]u8 = cost[i] == ve.HEX_BLOCKED ? {120, 116, 112, 255} : (cost[i] == 2 ? {50, 112, 60, 255} : {104, 160, 84, 255})
        if !visible[i] { col = {col[0] / 2, col[1] / 2, col[2] / 2, 255} }
        if in_range[h] { col = {col[0] / 2 + 100, col[1] / 2 + 100, col[2] / 2 + 30, 255} }
        sl := pts
        ve.sdl_fill_convex(l.ren, sl[:], col)
        outline_poly(l.ren, sl[:], {0, 0, 0, 80})
    }
    for h in ring { if ve.hex_grid_in(&g, h) { pts := ve.hex_corners(lay, h); outline_poly(l.ren, pts[:], {120, 200, 255, 255}) } }
    if found {
        for k in 1 ..< len(path) {
            a, b := ve.hex_to_pixel(lay, path[k - 1]), ve.hex_to_pixel(lay, path[k])
            for o in ([3]f32{-1, 0, 1}) {
                SDL.SetRenderDrawColor(l.ren, 255, 230, 120, 255)
                SDL.RenderDrawLineF(l.ren, a.x + o, a.y, b.x + o, b.y)
            }
        }
    }
    for h in ([2]ve.Hex{center, goal}) {
        pts := ve.hex_corners(lay, h)
        sl := pts
        ve.sdl_fill_convex(l.ren, sl[:], h == center ? [4]u8{255, 255, 255, 255} : [4]u8{255, 80, 90, 255})
    }
    pp := ve.hex_corners(lay, picked)
    for k in 0 ..< 3 { pq := pp; for &p in pq { p += {f32(k) * 0.5, 0} }; outline_poly(l.ren, pq[:], {255, 80, 255, 255}) }
    rect(l.ren, pick_px.x - 3, pick_px.y - 3, 6, 6, {255, 80, 255, 255})
    text(l, 30, 10, fmt.tprintf("Hex grid (pointy, odd rows) · seed %d", seed), GOLD, 1.5)
    text(l, 30, SH - 50, fmt.tprintf("white: centre · range 2 tinted · ring 5 blue · field of view radius 7 (mountains block; dim = unseen) · A* to red: %d steps, cost %d", len(path) - 1, total), INK, 1.0)
    text(l, 30, SH - 28, fmt.tprintf("magenta: pixel (%.0f, %.0f) picks hex (%d, %d) = offset %v · forest costs 2, grey mountains block", pick_px.x, pick_px.y, picked.x, picked.y, ve.hex_to_offset(picked, kind)), DIM, 1.0)
}

view_iso :: proc(l: ^Lab, seed: u64) {
    W, H :: 22, 22
    m := ve.biome_map_generate(W, H, ve.BIOME_PARAMS_DEFAULT, seed)
    defer ve.biome_map_destroy(&m)
    proj := ve.Iso_Proj{kind = .Diamond, tile = {48, 24}, origin = {600, 120}, level_px = 10}
    heights := make([]i32, W * H, context.temp_allocator)
    for i in 0 ..< W * H { heights[i] = ve.biome_is_water(m.biome[i]) ? 0 : i32(m.height[i] * 9) }
    pick_px := [2]f32{735, 288}
    picked, pick_ok := ve.iso_pick_heights(proj, pick_px, W, H, heights)
    for t in ve.iso_draw_order(proj, W, H, context.temp_allocator) {
        i := t.y * W + t.x
        c := ve.BIOME_COLORS[m.biome[i]]
        col := [4]u8{c[0], c[1], c[2], 255}
        if pick_ok && t == picked { col = {255, 120, 255, 255} }
        ve.iso_draw_block(l.ren, proj, t, int(heights[i]), col)
    }
    rect(l.ren, pick_px.x - 3, pick_px.y - 3, 6, 6, {255, 255, 255, 255})
    // a staggered strip below for comparison
    sp := ve.Iso_Proj{kind = .Staggered, tile = {32, 16}, origin = {980, 470}, level_px = 0}
    for t in ve.iso_draw_order(sp, 8, 14, context.temp_allocator) {
        b := m.biome[(t.y + 4) * W + t.x + 6]
        c := ve.BIOME_COLORS[b]
        q := ve.iso_diamond(sp, t)
        ve.iso_fill_quad(l.ren, q, {c[0], c[1], c[2], 255})
    }
    text(l, 30, 16, fmt.tprintf("Isometric 2:1 diamond map with height levels · seed %d", seed), GOLD, 1.5)
    text(l, 30, SH - 50, "biome colours from the noise kit; heights from the height field; drawn back to front (iso_draw_order)", INK, 1.0)
    text(l, 30, SH - 28, fmt.tprintf("white dot: screen (%.0f, %.0f) picks tile %v (magenta) with heights (iso_pick_heights) · right: staggered rows", pick_px.x, pick_px.y, picked), DIM, 1.0)
}

// ---------------------------------------------------------------- bench

run_bench :: proc(seed: u64) -> bool {
    ok := true
    // WFC 64 x 64: time and restart rate over 50 seeds
    {
        r := wfc_terrain_rules()
        total, worst: f64
        restarts, with_restart, failed := 0, 0, 0
        N :: 50
        for k in 0 ..< N {
            s, res, ms := wfc_terrain(&r, 64, ve.rng_seed_derive(seed, u64(k)))
            ve.wfc_destroy(&s)
            total += ms
            worst = max(worst, ms)
            restarts += res.restarts
            if res.restarts > 0 { with_restart += 1 }
            if !res.ok { failed += 1 }
        }
        ok = ok && failed == 0
        fmt.printfln("PCGLAB wfc terrain 64x64 seeds=%d mean_ms=%.2f worst_ms=%.2f restarts_total=%d runs_with_restart=%d/%d failed=%d", N, total / N, worst, restarts, with_restart, N, failed)
    }
    {
        r := wfc_road_rules()
        total, worst: f64
        restarts, with_restart, failed, backtracks := 0, 0, 0, 0
        N :: 50
        for k in 0 ..< N {
            s, res, ms := wfc_roads(&r, 64, ve.rng_seed_derive(seed, 1000 + u64(k)))
            ve.wfc_destroy(&s)
            total += ms
            worst = max(worst, ms)
            restarts += res.restarts
            backtracks += res.backtracks
            if res.restarts > 0 { with_restart += 1 }
            if !res.ok { failed += 1 }
        }
        ok = ok && failed == 0
        fmt.printfln("PCGLAB wfc roads 64x64 seeds=%d mean_ms=%.2f worst_ms=%.2f restarts_total=%d runs_with_restart=%d/%d backtracks_total=%d failed=%d", N, total / N, worst, restarts, with_restart, N, backtracks, failed)
    }
    // dungeon generation per floor and connectivity over 1000 seeds
    for k in 0 ..< 4 {
        N :: 1000
        connected := 0
        t: time.Duration
        for s in 0 ..< N {
            t0 := time.tick_now()
            d := gen_dungeon(k, 80, 50, ve.rng_seed_derive(seed, u64(s)))
            t += time.tick_since(t0)
            if ve.dungeon_connected(&d) { connected += 1 }
            ve.dungeon_destroy(&d)
        }
        ok = ok && connected == N
        fmt.printfln("PCGLAB dungeon %s 80x50 seeds=%d mean_ms=%.3f connected=%d/%d", DUNGEON_KINDS[k], N, time.duration_milliseconds(t) / N, connected, N)
    }
    // biome map
    {
        t0 := time.tick_now()
        m := ve.biome_map_generate(256, 256, ve.BIOME_PARAMS_DEFAULT, seed)
        ms := time.duration_milliseconds(time.tick_since(t0))
        ve.biome_map_destroy(&m)
        fmt.printfln("PCGLAB biomes 256x256 ms=%.2f", ms)
    }
    // hex A* on a 256 x 256 map, corner to corner
    {
        W, H :: 256, 256
        cost := make([]u8, W * H)
        defer delete(cost)
        r := ve.rng_sub(seed, 9)
        for &c in cost { v := ve.rng_f32(&r); c = v < 0.12 ? ve.HEX_BLOCKED : (v < 0.35 ? 2 : 1) }
        g := ve.Hex_Grid{w = W, h = H, kind = ve.HEX_POINTY_ODD, cost = cost}
        a, b := ve.hex_from_offset({2, 2}, g.kind), ve.hex_from_offset({W - 3, H - 3}, g.kind)
        cost[ve.hex_grid_index(&g, a)], cost[ve.hex_grid_index(&g, b)] = 1, 1
        t: time.Duration
        found := false
        steps := 0
        RUNS :: 10
        for _ in 0 ..< RUNS {
            t0 := time.tick_now()
            path, _, f := ve.hex_path(&g, a, b, 0, context.temp_allocator)
            t += time.tick_since(t0)
            found, steps = f, len(path)
            free_all(context.temp_allocator)
        }
        ok = ok && found
        fmt.printfln("PCGLAB hex_astar 256x256 mean_ms=%.2f found=%v path=%d", time.duration_milliseconds(t) / RUNS, found, steps)
    }
    // environment: clock + weather + sky per frame, and the look built from them
    {
        e := ve.env_state_make(seed, scale = 1.0 / 10)
        base, _ := ve.r3d_look_by_name("clear_day")
        N :: 100_000
        t0 := time.tick_now()
        for _ in 0 ..< N { ve.env_state_step(&e, 1.0 / 60) }
        step := time.duration_microseconds(time.tick_since(t0)) / N
        sink: f32
        t1 := time.tick_now()
        for _ in 0 ..< N { lk := ve.env_look_apply(base, e.sky, e.weather.mix); sink += lk.sun_color.r }
        look := time.duration_microseconds(time.tick_since(t1)) / N
        fmt.printfln("PCGLAB env step_us=%.3f look_us=%.3f (day %d, %s) %v", step, look, e.clock.day, ve.WEATHER_NAMES[ve.env_weather_now(&e.weather)], sink > 0)
    }
    fmt.printfln("PCGLAB bench %s", ok ? "OK" : "FAIL")
    return ok
}

_ :: math
