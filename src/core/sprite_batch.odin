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
    keep_order: bool, // draw in submission order (no texture grouping): culling and mod skipping only
    scratch: [dynamic]Sprite_Batch_Item,
}

sprite_batch_begin :: proc(b: ^Sprite_Batch, view: SDL.Rect = {}) {
    clear(&b.items)
    b.view = view
    b.stats = {}
}

sprite_batch_destroy :: proc(b: ^Sprite_Batch) {
    delete(b.items)
    delete(b.scratch)
    b.items = nil
    b.scratch = nil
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
// A frame has few distinct (layer, texture) keys, so this is a counting sort
// over the sorted key list (O(n)); with more than SPRITE_BATCH_MAX_KEYS keys it
// falls back to a comparison sort. `keep_order` skips sorting entirely.
SPRITE_BATCH_MAX_KEYS :: 256

@(private="file")
Sprite_Batch_Key :: struct { layer: i32, tex: uintptr }

@(private="file")
sprite_batch_key_less :: proc(a, c: Sprite_Batch_Key) -> bool {
    if a.layer != c.layer { return a.layer < c.layer }
    return a.tex < c.tex
}

sprite_batch_sort :: proc(b: ^Sprite_Batch) {
    n := len(b.items)
    if !b.keep_order && n > 1 {
        keys := make([dynamic]Sprite_Batch_Key, 0, 16, context.temp_allocator)
        kidx := make([]u16, n, context.temp_allocator)
        last := -1
        counting := true
        for &it, i in b.items {
            k := Sprite_Batch_Key{it.layer, uintptr(rawptr(it.texture))}
            if last >= 0 && keys[last] == k { kidx[i] = u16(last); continue }
            found := -1
            for kk, j in keys { if kk == k { found = j; break } }
            if found < 0 {
                if len(keys) >= SPRITE_BATCH_MAX_KEYS { counting = false; break }
                append(&keys, k)
                found = len(keys) - 1
            }
            kidx[i] = u16(found)
            last = found
        }
        if counting {
            order := make([]int, len(keys), context.temp_allocator)
            for i in 0 ..< len(keys) { order[i] = i }
            // sort key indices by key value (insertion sort: few keys)
            for i in 1 ..< len(order) {
                v := order[i]; j := i - 1
                for j >= 0 && sprite_batch_key_less(keys[v], keys[order[j]]) { order[j + 1] = order[j]; j -= 1 }
                order[j + 1] = v
            }
            start := make([]int, len(keys), context.temp_allocator)
            count := make([]int, len(keys), context.temp_allocator)
            for i in 0 ..< n { count[kidx[i]] += 1 }
            acc := 0
            for r in order { start[r] = acc; acc += count[r] }
            resize(&b.scratch, n)
            for &it, i in b.items {
                k := kidx[i]
                b.scratch[start[k]] = it
                start[k] += 1
            }
            b.items, b.scratch = b.scratch, b.items
        } else {
            slice.sort_by(b.items[:], proc(a, c: Sprite_Batch_Item) -> bool {
                if a.layer != c.layer { return a.layer < c.layer }
                ta, tc := uintptr(rawptr(a.texture)), uintptr(rawptr(c.texture))
                if ta != tc { return ta < tc }
                return a.order < c.order
            })
        }
    }
    runs := 0
    for it, i in b.items {
        if i == 0 || it.texture != b.items[i - 1].texture || it.layer != b.items[i - 1].layer { runs += 1 }
    }
    b.stats.drawn = n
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
