package voidengine

// Simple 2D lights for the SDL 2D path, opt-in: an ambient level plus point
// lights, composed as a light map.
//
//   light2d_begin(&lm, ambient)        every frame: clear the light list
//   light2d_add(&lm, {pos, radius, color, intensity})   world-space lights
//   ... draw the world ...
//   light2d_apply(&lm, ren, w, h, cam_origin)
//
// light2d_apply draws the light map into a view-size target: cleared to the
// ambient colour, each light added (ADD blend) as a smooth radial falloff
// tinted by its colour; then the map is multiplied over the frame (MOD blend),
// so unlit areas fall to the ambient level and lit ones keep their albedo.
// A light's `glow` (0..1) is also added straight onto the frame afterwards:
// the overbright core a flame or lamp has, which a multiply alone cannot give.
// All blend modes used (ADD, MOD, texture colour mod, render targets) work on
// the software renderer, so headless shots match the window.
//
// Occlusion (cheap, optional): give the light map a tile grid of opaque cells
// (light2d_set_occluders, or light2d_occluders_from_grid from a collision
// grid). Each light then reaches only the tiles its tile sees (symmetric
// shadowcasting, grid_fov_compute): the light is drawn into a scratch target,
// unseen tiles blacked out, then added, so walls cast hard, tile-sized
// shadows. Cost: one FOV and one extra copy per occluded light.
//
// Intensity: 0..1 scales the light's colour. Above 1 the falloff is added
// ceil(intensity) times at intensity / ceil(intensity) each (up to
// LIGHT2D_MAX_PASSES), so the light map saturates (each channel clamps at
// full) over a wider, hotter core instead of being capped at 1; the glow pass
// scales the same way (glow * intensity). The map multiplies the frame, so a
// saturated map shows the full albedo; brighter than the albedo is the glow.
// Intensity <= 1 draws exactly as before (one pass).
//
// Lights whose square crosses the view edge are clipped to the view (the
// occluded path copies only the on-screen part of its scratch square).
//
// Use with post2d (bloom + grade): apply the lights inside post2d_begin/_end,
// so bloom picks up the lit areas.

import "core:math"
import SDL "vendor:sdl2"

Light2D :: struct {
    pos:       [2]f32, // world position
    radius:    f32,    // world units where the light reaches zero
    color:     [3]u8,
    intensity: f32,    // multiplies the colour; above 1 the light is added again (see below)
    glow:      f32,    // 0..1 additive overbright on the frame (0 = none)
    glow_radius: f32,  // radius of the glow core (0 = radius / 3)
}

Light2D_Map :: struct {
    ambient:  [3]u8,
    lights:   [dynamic]Light2D,
    // optional occluders: one bool per tile, row-major
    occ:      []bool,
    occ_w, occ_h: int,
    tile:     f32,
    occ_origin: [2]f32, // world position of tile (0, 0)'s corner
    visible:  []bool,   // scratch
    // GPU state
    ren:      ^SDL.Renderer,
    map_tex:  ^SDL.Texture,
    falloff:  ^SDL.Texture,
    scratch:  ^SDL.Texture, // per-light target for occluded lights
    w, h:     int,
}

LIGHT2D_FALLOFF :: 128
LIGHT2D_MAX_PASSES :: 8 // intensity above this is treated as this

light2d_begin :: proc(lm: ^Light2D_Map, ambient: [3]u8) {
    lm.ambient = ambient
    clear(&lm.lights)
}

light2d_add :: proc(lm: ^Light2D_Map, l: Light2D) { append(&lm.lights, l) }

// Opaque tiles for occlusion (copied). Pass nil to turn occlusion off.
light2d_set_occluders :: proc(lm: ^Light2D_Map, opaque: []bool, w, h: int, tile: f32, origin: [2]f32 = {}) {
    delete(lm.occ); delete(lm.visible)
    lm.occ, lm.visible = nil, nil
    if opaque == nil || w <= 0 || h <= 0 { return }
    lm.occ = make([]bool, w * h)
    copy(lm.occ, opaque[:w * h])
    lm.visible = make([]bool, w * h)
    lm.occ_w, lm.occ_h, lm.tile, lm.occ_origin = w, h, tile, origin
}

// Solid tiles of a collision grid block light (one-way platforms and slopes do not).
light2d_occluders_from_grid :: proc(lm: ^Light2D_Map, g: ^Collision_Grid) {
    w, h := int(g.width), int(g.height)
    opaque := make([]bool, w * h, context.temp_allocator)
    for i in 0 ..< w * h { opaque[i] = g.shapes[i] == .Solid }
    light2d_set_occluders(lm, opaque, w, h, g.tile_size)
}

light2d_destroy :: proc(lm: ^Light2D_Map) {
    delete(lm.lights); delete(lm.occ); delete(lm.visible)
    if lm.map_tex != nil { SDL.DestroyTexture(lm.map_tex) }
    if lm.falloff != nil { SDL.DestroyTexture(lm.falloff) }
    if lm.scratch != nil { SDL.DestroyTexture(lm.scratch) }
    lm^ = {}
}

// Falloff at normalised distance d (0 centre, 1 edge): smooth, no hard rim,
// roughly inverse-square near the core (windowed so it reaches 0 at the radius).
light2d_falloff :: proc "contextless" (d: f32) -> f32 {
    if d >= 1 { return 0 }
    w := 1 - d * d
    return w * w / (1 + 8 * d * d)
}

@(private="file")
light2d_make_falloff :: proc(ren: ^SDL.Renderer) -> ^SDL.Texture {
    N :: LIGHT2D_FALLOFF
    px := make([]u32, N * N, context.temp_allocator)
    for y in 0 ..< N {
        for x in 0 ..< N {
            dx := (f32(x) + 0.5) / N * 2 - 1
            dy := (f32(y) + 0.5) / N * 2 - 1
            v := u32(math.clamp(light2d_falloff(math.sqrt(dx * dx + dy * dy)) * 255 + 0.5, 0, 255))
            px[y * N + x] = 0xff000000 | v << 16 | v << 8 | v // ARGB8888
        }
    }
    tex := SDL.CreateTexture(ren, .ARGB8888, .STATIC, N, N)
    if tex == nil { return nil }
    SDL.UpdateTexture(tex, nil, raw_data(px), N * 4)
    SDL.SetTextureBlendMode(tex, .ADD)
    return tex
}

// Draw the light map (view w x h, camera origin in world units) and multiply
// it over the current target; then the glow pass. Returns false when the
// target could not be made (the frame is left unlit).
light2d_apply :: proc(lm: ^Light2D_Map, ren: ^SDL.Renderer, w, h: int, cam_origin: [2]f32) -> bool {
    if ren == nil { return false }
    if lm.ren != ren || lm.map_tex == nil || lm.w != w || lm.h != h {
        if lm.map_tex != nil { SDL.DestroyTexture(lm.map_tex); lm.map_tex = nil }
        if lm.scratch != nil { SDL.DestroyTexture(lm.scratch); lm.scratch = nil }
        if lm.falloff != nil && lm.ren != ren { SDL.DestroyTexture(lm.falloff); lm.falloff = nil }
        lm.ren, lm.w, lm.h = ren, w, h
        lm.map_tex = SDL.CreateTexture(ren, .ARGB8888, .TARGET, i32(w), i32(h))
        if lm.map_tex == nil { return false }
        SDL.SetTextureBlendMode(lm.map_tex, .MOD)
    }
    if lm.falloff == nil { lm.falloff = light2d_make_falloff(ren); if lm.falloff == nil { return false } }
    prev := SDL.GetRenderTarget(ren)
    if SDL.SetRenderTarget(ren, lm.map_tex) != 0 { return false }
    SDL.SetRenderDrawBlendMode(ren, .NONE)
    SDL.SetRenderDrawColor(ren, lm.ambient.r, lm.ambient.g, lm.ambient.b, 255)
    SDL.RenderClear(ren)
    for l in lm.lights { light2d_draw_one(lm, ren, l, cam_origin, 1) }
    SDL.SetRenderTarget(ren, prev)
    SDL.RenderCopy(ren, lm.map_tex, nil, nil)
    // glow: the overbright core, added on the frame
    for l in lm.lights {
        if l.glow > 0 {
            c := l
            c.radius = l.glow_radius > 0 ? l.glow_radius : l.radius / 3
            light2d_draw_one(lm, ren, c, cam_origin, l.glow)
        }
    }
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    return true
}

@(private="file")
light2d_draw_one :: proc(lm: ^Light2D_Map, ren: ^SDL.Renderer, l: Light2D, o: [2]f32, scale: f32) {
    k := l.intensity * scale
    if !(k > 0) || l.radius <= 0 { return }
    // above 1: several additive passes of k / passes each (<= 1, so the colour
    // mod never wraps); the target clamps each channel at full
    passes := 1
    if k > 1 { passes = min(int(math.ceil(k)), LIGHT2D_MAX_PASSES); k = min(k, f32(passes)) / f32(passes) }
    SDL.SetTextureColorMod(lm.falloff, u8(f32(l.color.r) * k), u8(f32(l.color.g) * k), u8(f32(l.color.b) * k))
    cx, cy := l.pos.x - o.x, l.pos.y - o.y
    if cx + l.radius < 0 || cy + l.radius < 0 || cx - l.radius > f32(lm.w) || cy - l.radius > f32(lm.h) { return }
    if lm.occ == nil {
        dst := SDL.FRect{cx - l.radius, cy - l.radius, 2 * l.radius, 2 * l.radius}
        for _ in 0 ..< passes { SDL.RenderCopyF(ren, lm.falloff, nil, &dst) }
        return
    }
    // occluded: the light goes into a scratch target, tiles its tile does not
    // see are blacked out there, and the square is added to the map (no seams
    // between tiles, one extra copy per light)
    t := lm.tile
    ox := int(math.floor((l.pos.x - lm.occ_origin.x) / t))
    oy := int(math.floor((l.pos.y - lm.occ_origin.y) / t))
    r := int(math.ceil(l.radius / t)) + 1
    grid_fov_compute(lm.occ, lm.occ_w, lm.occ_h, ox, oy, r, lm.visible)
    if lm.scratch == nil {
        lm.scratch = SDL.CreateTexture(ren, .ARGB8888, .TARGET, i32(lm.w), i32(lm.h))
        if lm.scratch == nil { return }
        SDL.SetTextureBlendMode(lm.scratch, .ADD)
    }
    target := SDL.GetRenderTarget(ren)
    SDL.SetRenderTarget(ren, lm.scratch)
    sq := light2d_clip_square(cx, cy, l.radius, lm.w, lm.h)
    if sq.w <= 0 || sq.h <= 0 { SDL.SetRenderTarget(ren, target); return }
    SDL.SetRenderDrawBlendMode(ren, .NONE)
    SDL.SetRenderDrawColor(ren, 0, 0, 0, 255)
    SDL.RenderFillRect(ren, &sq)
    dst := SDL.FRect{cx - l.radius, cy - l.radius, 2 * l.radius, 2 * l.radius}
    for _ in 0 ..< passes { SDL.RenderCopyF(ren, lm.falloff, nil, &dst) }
    for ty in oy - r ..= oy + r {
        for tx in ox - r ..= ox + r {
            inside := tx >= 0 && ty >= 0 && tx < lm.occ_w && ty < lm.occ_h
            if inside && lm.visible[ty * lm.occ_w + tx] { continue }
            tr := SDL.FRect{lm.occ_origin.x + f32(tx) * t - o.x, lm.occ_origin.y + f32(ty) * t - o.y, t, t}
            SDL.RenderFillRectF(ren, &tr)
        }
    }
    SDL.SetRenderTarget(ren, target)
    SDL.RenderCopy(ren, lm.scratch, &sq, &sq)
}

// The light's square (centre cx, cy in view pixels) clipped to the view
// (0, 0, w, h): copying a scratch square that sticks out of the target would
// clip only the source rect and stretch the rest over the destination. Empty
// (w or h <= 0) when the square is off the view.
light2d_clip_square :: proc "contextless" (cx, cy, radius: f32, w, h: int) -> SDL.Rect {
    x0 := i32(math.floor(cx - radius))
    y0 := i32(math.floor(cy - radius))
    x1 := x0 + i32(math.ceil(2 * radius)) + 2
    y1 := y0 + i32(math.ceil(2 * radius)) + 2
    x0, y0 = max(x0, 0), max(y0, 0)
    x1, y1 = min(x1, i32(w)), min(y1, i32(h))
    return {x0, y0, x1 - x0, y1 - y0}
}

