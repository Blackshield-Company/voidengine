package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
fill :: proc(w, h: int, c: [3]u8) -> []u8 {
    px := make([]u8, w * h * 4)
    for i in 0 ..< w * h { px[i * 4 + 0] = c.b; px[i * 4 + 1] = c.g; px[i * 4 + 2] = c.r; px[i * 4 + 3] = 255 }
    return px
}

@(private="file")
at :: proc(px: []u8, w, x, y: int) -> [3]int {
    o := (y * w + x) * 4
    return {int(px[o + 2]), int(px[o + 1]), int(px[o])}
}

// Bloom: a dark frame stays untouched, a bright spot spreads light to its
// neighbours (falling off with distance) and the disabled/neutral settings are
// an exact pass-through. The grade LUT matches post2d_grade_color (built on
// r3d_grade_apply, the 3D composite's model) within LUT quantisation; the
// vignette darkens corners, not the centre.
@(test)
test_post2d_bloom_grade_vignette :: proc(t: ^testing.T) {
    W, H :: 64, 48
    // neutral: identity
    {
        p: engine.Post2D
        p.settings = engine.POST2D_OFF
        px := fill(W, H, {37, 120, 201}); defer delete(px)
        px[(10 * W + 10) * 4 + 2] = 250
        ref := make([]u8, len(px)); defer delete(ref)
        copy(ref, px)
        engine.post2d_process(&p, px, W, H, W * 4)
        testing.expect(t, string(px) == string(ref), "neutral post changed the frame")
        engine.post2d_destroy(&p)
    }
    // bloom only
    {
        p: engine.Post2D
        p.settings = engine.POST2D_OFF
        p.settings.bloom_threshold = 0.7
        p.settings.bloom_knee = 0.2
        p.settings.bloom_strength = 1
        px := fill(W, H, {30, 30, 40}); defer delete(px)
        engine.post2d_process(&p, px, W, H, W * 4)
        testing.expect(t, at(px, W, 5, 5) == {30, 30, 40}, "dark frame bloomed")
        // a 4x4 bright block in the middle
        px2 := fill(W, H, {30, 30, 40}); defer delete(px2)
        for y in 22 ..< 26 { for x in 30 ..< 34 { o := (y * W + x) * 4; px2[o], px2[o + 1], px2[o + 2] = 255, 255, 255 } }
        engine.post2d_process(&p, px2, W, H, W * 4)
        near := at(px2, W, 35, 24)
        far := at(px2, W, 46, 24)
        corner := at(px2, W, 0, 0)
        testing.expectf(t, near.r >= 38, "no glow next to the spot: %v", near)
        testing.expectf(t, near.r > far.r, "glow does not fall off: near %v far %v", near, far)
        testing.expectf(t, corner == {30, 30, 40}, "glow reached the corner: %v", corner)
        engine.post2d_destroy(&p)
    }
    // grade through the LUT (neon_night: lifted shadows, saturation push)
    {
        s, ok := engine.post2d_from_look_name("neon_night")
        testing.expect(t, ok)
        testing.expect(t, s.enabled && s.bloom_strength > 0 && s.vignette > 0)
        s.bloom_strength = 0
        s.vignette = 0
        p: engine.Post2D
        p.settings = s
        cols := [][3]u8{{0, 0, 0}, {128, 128, 128}, {200, 40, 120}, {20, 220, 230}, {255, 255, 255}}
        for c in cols {
            px := fill(4, 4, c)
            engine.post2d_process(&p, px, 4, 4, 16)
            want := engine.post2d_grade_color(s, {f32(c.r) / 255, f32(c.g) / 255, f32(c.b) / 255})
            got := at(px, 4, 1, 1)
            for i in 0 ..< 3 {
                testing.expectf(t, abs(f32(got[i]) - want[i] * 255) <= 6, "grade %v: got %v want %v", c, got, want * 255)
            }
            delete(px)
        }
        engine.post2d_destroy(&p)
        // saturation > 1 pushes a muted colour away from grey
        s2 := engine.POST2D_OFF
        s2.saturation = 1.5
        g := engine.post2d_grade_color(s2, {0.6, 0.4, 0.4})
        testing.expect(t, g.r - g.g > 0.2 + 0.01)
    }
    // vignette
    {
        p: engine.Post2D
        p.settings = engine.POST2D_OFF
        p.settings.vignette = 0.4
        px := fill(W, H, {200, 200, 200}); defer delete(px)
        engine.post2d_process(&p, px, W, H, W * 4)
        testing.expect(t, at(px, W, W / 2, H / 2) == {200, 200, 200}, "vignette darkened the centre")
        testing.expect(t, at(px, W, 0, 0).r < 150, "vignette left the corner bright")
        engine.post2d_destroy(&p)
    }
}
