package voidengine

import "core:slice"
import SDL "vendor:sdl2"

// ============================================================================
// Sprite batch (2D, SDL_Renderer path)
//
// SDL_Renderer already merges consecutive copies that share a texture and
// render state into one GPU draw (SDL_HINT_RENDER_BATCHING); what breaks the
// merge is interleaving textures and changing colour/alpha mods. The batch
// collects a frame's sprites, culls them against the view, sorts them stably
// by (layer, texture) so each layer draws one run per texture (draw order
// inside a run is kept, and layers keep painter's order), skips redundant
// colour/alpha mod calls, and reports how many texture runs it issued.
// Use an atlas (one texture with src rects) to collapse a layer to one run.
// ============================================================================

Sprite_Batch_Item :: struct {
    texture: ^SDL.Texture, // nil = filled rect in `color`
    layer:   i32,          // lower draws first
    src:     SDL.Rect,     // w == 0: whole texture
    dst:     SDL.Rect,
    angle:   f64,          // degrees
    flip:    SDL.RendererFlip,
    color:   SDL.Color,
    order:   int,          // submission index (stable tie-break)
}

Sprite_Batch_Stats :: struct {
    submitted: int,
    culled:    int,
    drawn:     int,
    runs:      int, // texture runs: an upper bound on GPU draws after SDL's merge
    mod_calls: int, // colour/alpha mod calls issued
}

Sprite_Batch :: struct {
    items: [dynamic]Sprite_Batch_Item,
    view:  SDL.Rect, // cull rect in destination pixels; w == 0: no culling
    stats: Sprite_Batch_Stats,
}

sprite_batch_begin :: proc(b: ^Sprite_Batch, view: SDL.Rect = {}) {
    clear(&b.items)
    b.view = view
    b.stats = {}
}

sprite_batch_destroy :: proc(b: ^Sprite_Batch) {
    delete(b.items)
    b.items = nil
}

@(private="file")
sprite_batch_overlaps :: proc "contextless" (a, v: SDL.Rect) -> bool {
    return a.x < v.x + v.w && a.x + a.w > v.x && a.y < v.y + v.h && a.y + a.h > v.y
}

sprite_batch_add :: proc(b: ^Sprite_Batch, item: Sprite_Batch_Item) {
    b.stats.submitted += 1
    if b.view.w > 0 && b.view.h > 0 {
        d := item.dst
        // rotated sprites: cull with the bounding square of the diagonal
        if item.angle != 0 {
            r := i32(f32(max(d.w, d.h)) * 0.7072) + 1
            cx, cy := d.x + d.w / 2, d.y + d.h / 2
            d = {cx - r, cy - r, 2 * r, 2 * r}
        }
        if !sprite_batch_overlaps(d, b.view) {
            b.stats.culled += 1
            return
        }
    }
    it := item
    it.order = len(b.items)
    append(&b.items, it)
}

// Stable (layer, texture) order; the submission index keeps the draw order
// inside a run. Exposed for tests and for callers that issue draws themselves.
sprite_batch_sort :: proc(b: ^Sprite_Batch) {
    slice.sort_by(b.items[:], proc(a, c: Sprite_Batch_Item) -> bool {
        if a.layer != c.layer { return a.layer < c.layer }
        ta, tc := uintptr(rawptr(a.texture)), uintptr(rawptr(c.texture))
        if ta != tc { return ta < tc }
        return a.order < c.order
    })
    runs := 0
    for it, i in b.items {
        if i == 0 || it.texture != b.items[i - 1].texture || it.layer != b.items[i - 1].layer { runs += 1 }
    }
    b.stats.drawn = len(b.items)
    b.stats.runs = runs
}

// Sort and draw everything submitted since sprite_batch_begin.
sprite_batch_flush :: proc(b: ^Sprite_Batch, renderer: ^SDL.Renderer) {
    sprite_batch_sort(b)
    if renderer == nil { return }
    last_tex: ^SDL.Texture = nil
    last_color: SDL.Color
    have_color := false
    for &it in b.items {
        if it.texture == nil {
            SDL.SetRenderDrawColor(renderer, it.color.r, it.color.g, it.color.b, it.color.a)
            SDL.RenderFillRect(renderer, &it.dst)
            continue
        }
        if it.texture != last_tex || !have_color || it.color != last_color {
            SDL.SetTextureColorMod(it.texture, it.color.r, it.color.g, it.color.b)
            SDL.SetTextureAlphaMod(it.texture, it.color.a)
            b.stats.mod_calls += 1
            last_tex, last_color, have_color = it.texture, it.color, true
        }
        src: ^SDL.Rect = it.src.w > 0 ? &it.src : nil
        if it.angle == 0 && it.flip == .NONE {
            SDL.RenderCopy(renderer, it.texture, src, &it.dst)
        } else {
            SDL.RenderCopyEx(renderer, it.texture, src, &it.dst, it.angle, nil, it.flip)
        }
    }
}
