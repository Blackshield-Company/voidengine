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
