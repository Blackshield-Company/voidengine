package voidengine_test

import "core:testing"
import engine "../src/core"

@(test)
test_pixel_sprite_pixels :: proc(t: ^testing.T) {
    rows := []string{"ab.", "b"}
    pal := []engine.Pixel_Color{{'a', {255, 0, 0, 255}}, {'b', {0, 0, 255, 128}}}
    px, w, h := engine.pixel_sprite_pixels(rows, pal, context.temp_allocator)
    testing.expect_value(t, w, 3)
    testing.expect_value(t, h, 2)
    testing.expect_value(t, [4]u8{px[0], px[1], px[2], px[3]}, [4]u8{255, 0, 0, 255})
    testing.expect_value(t, [4]u8{px[4], px[5], px[6], px[7]}, [4]u8{0, 0, 255, 128})
    testing.expect_value(t, px[8 + 3], u8(0))          // '.' unmapped: transparent
    testing.expect_value(t, px[(1 * 3 + 2) * 4 + 3], u8(0)) // short row padded
    _, w0, _ := engine.pixel_sprite_pixels({}, pal, context.temp_allocator)
    testing.expect_value(t, w0, 0)
}

@(test)
test_melee_rect2d :: proc(t: ^testing.T) {
    body := engine.Rect2{100, 50, 10, 20}
    def := engine.Attack_Def{reach = 14, height = 10}
    right := engine.melee_rect2d(body, 1, def)
    testing.expect_value(t, right, engine.Rect2{110, 55, 14, 10})
    left := engine.melee_rect2d(body, -1, def)
    testing.expect_value(t, left, engine.Rect2{86, 55, 14, 10})
    full := engine.melee_rect2d(body, 1, engine.Attack_Def{reach = 8})
    testing.expect_value(t, full.h, f32(20))
    targets := []engine.Rect2{{118, 52, 10, 20}, {60, 50, 10, 20}, {112, 60, 4, 4}}
    mask: u64
    hits := engine.melee_rect2d_hits(right, targets, &mask)
    testing.expect_value(t, len(hits), 2)
    testing.expect_value(t, hits[0], 0)
    testing.expect_value(t, hits[1], 2)
    again := engine.melee_rect2d_hits(right, targets, &mask)
    testing.expect_value(t, len(again), 0) // one swing hits each target once
}
