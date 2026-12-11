package voidengine_test

import "core:testing"
import SDL "vendor:sdl2"
import engine "../src/core"

@(private="file")
fake_tex :: proc(id: uintptr) -> ^SDL.Texture {
    return (^SDL.Texture)(rawptr(id * 64))
}

@(test)
test_sprite_batch_sorts_by_layer_then_texture_stably :: proc(t: ^testing.T) {
    b: engine.Sprite_Batch
    defer engine.sprite_batch_destroy(&b)
    engine.sprite_batch_begin(&b)
    a, c := fake_tex(1), fake_tex(2)
    // interleaved textures on layer 0, then a background on layer -1 submitted last
    seq := []^SDL.Texture{a, c, a, c, a, c}
    for tex, i in seq {
        engine.sprite_batch_add(&b, {texture = tex, layer = 0, dst = {i32(i) * 10, 0, 8, 8}, color = {255, 255, 255, 255}})
    }
    engine.sprite_batch_add(&b, {texture = c, layer = -1, dst = {0, 0, 100, 100}, color = {255, 255, 255, 255}})
    engine.sprite_batch_flush(&b, nil) // sort + stats only
    testing.expect_value(t, b.stats.submitted, 7)
    testing.expect_value(t, b.stats.drawn, 7)
    // unsorted: 6 texture switches on layer 0; sorted: background + one run per texture
    testing.expect_value(t, b.stats.runs, 3)
    testing.expect(t, b.items[0].layer == -1)
    // inside a run the submission order is kept (x grows)
    for i in 2 ..< len(b.items) {
        if b.items[i].texture == b.items[i - 1].texture && b.items[i].layer == b.items[i - 1].layer {
            testing.expect(t, b.items[i].dst.x > b.items[i - 1].dst.x)
        }
    }
    // one atlas texture collapses the layer to a single run
    engine.sprite_batch_begin(&b)
    for i in 0 ..< 50 {
        engine.sprite_batch_add(&b, {texture = a, src = {i32(i % 5) * 16, 0, 16, 16}, dst = {i32(i), 0, 16, 16}, color = {255, 255, 255, 255}})
    }
    engine.sprite_batch_flush(&b, nil)
    testing.expect_value(t, b.stats.runs, 1)
}

@(test)
test_sprite_batch_culls_against_view :: proc(t: ^testing.T) {
    b: engine.Sprite_Batch
    defer engine.sprite_batch_destroy(&b)
    engine.sprite_batch_begin(&b, {0, 0, 320, 180})
    tex := fake_tex(3)
    engine.sprite_batch_add(&b, {texture = tex, dst = {10, 10, 16, 16}})      // inside
    engine.sprite_batch_add(&b, {texture = tex, dst = {-8, 100, 16, 16}})     // straddles the left edge
    engine.sprite_batch_add(&b, {texture = tex, dst = {400, 10, 16, 16}})     // right of the view
    engine.sprite_batch_add(&b, {texture = tex, dst = {10, -40, 16, 16}})     // above
    engine.sprite_batch_add(&b, {texture = tex, dst = {-30, 10, 26, 4}, angle = 90}) // rotated into view
    engine.sprite_batch_flush(&b, nil)
    testing.expect_value(t, b.stats.submitted, 5)
    testing.expect_value(t, b.stats.culled, 2)
    testing.expect_value(t, b.stats.drawn, 3)
}

@(test)
test_tilemap_visible_range_culls_to_view :: proc(t: ^testing.T) {
    tm := engine.tilemap_create(100, 60, 16)
    defer engine.tilemap_destroy(tm)
    x0, y0, x1, y1 := engine.tilemap_visible_range(tm, 0, 0, 0, 0)
    testing.expect(t, x0 == 0 && y0 == 0 && x1 == 100 && y1 == 60) // no view: whole map
    x0, y0, x1, y1 = engine.tilemap_visible_range(tm, 0, 0, 320, 180)
    testing.expect(t, x0 == 0 && y0 == 0 && x1 == 20 && y1 == 12) // 180/16 = 11.25 -> 12 rows
    // scrolled by 40.5 tiles right / 10 down (map drawn at negative offsets)
    x0, y0, x1, y1 = engine.tilemap_visible_range(tm, -648, -160, 320, 180)
    testing.expect(t, x0 == 40 && x1 == 61 && y0 == 10 && y1 == 22)
    // map entirely off screen: empty range
    x0, y0, x1, y1 = engine.tilemap_visible_range(tm, 2000, 0, 320, 180)
    testing.expect(t, x1 - x0 == 0)
    x0, y0, x1, y1 = engine.tilemap_visible_range(tm, -5000, -5000, 320, 180)
    testing.expect(t, x1 - x0 == 0 && y1 - y0 == 0)
}

// The counting sort gives exactly the order of a stable (layer, texture,
// submission) comparison sort, including the >256-key fallback.
@(test)
test_sprite_batch_counting_sort_matches_reference :: proc(t: ^testing.T) {
    for keys in ([]int{5, 400}) {
        b: engine.Sprite_Batch
        defer engine.sprite_batch_destroy(&b)
        engine.sprite_batch_begin(&b)
        n := 3000
        for i in 0 ..< n {
            h := u32(i) * 2654435761
            tex := fake_tex(uintptr(h % u32(keys)) + 1)
            if h % 17 == 0 { tex = nil } // fill rects mixed in
            engine.sprite_batch_add(&b, {texture = tex, layer = i32(h >> 7) % 3, dst = {i32(i), 0, 4, 4}})
        }
        engine.sprite_batch_sort(&b)
        testing.expect_value(t, b.stats.drawn, n)
        ok := true
        for i in 1 ..< len(b.items) {
            p, q := b.items[i - 1], b.items[i]
            tp, tq := uintptr(rawptr(p.texture)), uintptr(rawptr(q.texture))
            in_order := p.layer < q.layer || (p.layer == q.layer && (tp < tq || (tp == tq && p.order < q.order)))
            if !in_order { ok = false; break }
        }
        testing.expectf(t, ok, "%d keys: not in (layer, texture, submission) order", keys)
    }
}

// keep_order: painter's order exactly as submitted (sprite_render's mode).
@(test)
test_sprite_batch_keep_order :: proc(t: ^testing.T) {
    b := engine.Sprite_Batch{keep_order = true}
    defer engine.sprite_batch_destroy(&b)
    engine.sprite_batch_begin(&b, {0, 0, 100, 100})
    a, c := fake_tex(1), fake_tex(2)
    seq := []^SDL.Texture{a, c, a, nil, c}
    for tex, i in seq { engine.sprite_batch_add(&b, {texture = tex, layer = i32(4 - i), dst = {i32(i) * 10, 0, 8, 8}}) }
    engine.sprite_batch_add(&b, {texture = a, dst = {500, 500, 8, 8}}) // off view: culled
    engine.sprite_batch_flush(&b, nil)
    testing.expect_value(t, b.stats.culled, 1)
    testing.expect_value(t, len(b.items), 5)
    for it, i in b.items { testing.expect(t, it.order == i && it.texture == seq[i]) }
}

// sprite_render_batched submits active Transform + Sprite entities centred on
// their position, with the Animation frame as the source rect.
@(test)
test_sprite_render_batched_submits_entities :: proc(t: ^testing.T) {
    scene := engine.Scene{entities = make([dynamic]^engine.Entity)}
    defer engine.scene_cleanup(&scene)
    e := engine.entity_create(&scene)
    tr := new(engine.Transform); tr^ = engine.make_transform(50, 40)
    engine.entity_add_component(e, engine.Transform, tr)
    sp := new(engine.Sprite); sp^ = {color = {1, 2, 3, 4}, width = 10, height = 6, texture = fake_tex(3)}
    engine.entity_add_component(e, engine.Sprite, sp)
    off := engine.entity_create(&scene) // no sprite: skipped
    tr2 := new(engine.Transform); tr2^ = engine.make_transform(0, 0)
    engine.entity_add_component(off, engine.Transform, tr2)
    b: engine.Sprite_Batch
    defer engine.sprite_batch_destroy(&b)
    engine.sprite_batch_begin(&b)
    engine.sprite_render_batched(&scene, &b, 7)
    testing.expect_value(t, len(b.items), 1)
    it := b.items[0]
    testing.expect(t, it.dst == SDL.Rect{45, 37, 10, 6} && it.layer == 7 && it.color == SDL.Color{1, 2, 3, 4})
    testing.expect(t, it.src.w == 0) // no Animation: whole texture
}
