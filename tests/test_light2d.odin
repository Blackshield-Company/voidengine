package voidengine_test

import "core:testing"
import SDL "vendor:sdl2"
import engine "../src/core"

// Lights on the software renderer (the shot path): unlit areas fall to the
// ambient level, a point light keeps the albedo near its centre and fades
// with distance, a wall (occluder tile) between the light and a pixel keeps
// that pixel at ambient, and glow adds above the albedo.
@(test)
test_light2d_map_occlusion_glow :: proc(t: ^testing.T) {
    W, H :: 160, 96
    surf := SDL.CreateRGBSurfaceWithFormat(0, W, H, 32, u32(SDL.PixelFormatEnum.ARGB8888))
    defer SDL.FreeSurface(surf)
    ren := SDL.CreateSoftwareRenderer(surf)
    defer SDL.DestroyRenderer(ren)
    px :: proc(s: ^SDL.Surface, x, y: int) -> [3]int {
        p := ([^]u32)(s.pixels)[y * int(s.pitch) / 4 + x]
        return {int(p >> 16 & 0xff), int(p >> 8 & 0xff), int(p & 0xff)}
    }
    scene :: proc(ren: ^SDL.Renderer) {
        SDL.SetRenderDrawBlendMode(ren, .NONE)
        SDL.SetRenderDrawColor(ren, 128, 128, 128, 255)
        SDL.RenderClear(ren)
    }
    lm: engine.Light2D_Map
    defer engine.light2d_destroy(&lm)

    // no occluders
    scene(ren)
    engine.light2d_begin(&lm, {32, 32, 32})
    engine.light2d_add(&lm, {pos = {40, 48}, radius = 32, color = {255, 255, 255}, intensity = 1})
    testing.expect(t, engine.light2d_apply(&lm, ren, W, H, {}))
    SDL.RenderPresent(ren)
    centre, mid, far := px(surf, 40, 48), px(surf, 60, 48), px(surf, 140, 48)
    testing.expectf(t, centre.r >= 120, "centre not lit: %v", centre)
    testing.expectf(t, mid.r > far.r && mid.r < centre.r, "no falloff: centre %v mid %v far %v", centre, mid, far)
    testing.expectf(t, abs(far.r - 16) <= 1, "unlit area is not ambient (128 * 32/255): %v", far)

    // a wall column of tiles (16 px) at tile x = 4 (x 64..79) between the light and x = 90
    occ := make([]bool, 10 * 6); defer delete(occ)
    for y in 0 ..< 6 { occ[y * 10 + 4] = true }
    engine.light2d_set_occluders(&lm, occ, 10, 6, 16)
    scene(ren)
    engine.light2d_begin(&lm, {32, 32, 32})
    engine.light2d_add(&lm, {pos = {40, 48}, radius = 70, color = {255, 255, 255}, intensity = 1})
    engine.light2d_apply(&lm, ren, W, H, {})
    SDL.RenderPresent(ren)
    front, behind := px(surf, 58, 48), px(surf, 90, 48)
    testing.expectf(t, front.r > 40, "lit side dark: %v", front)
    testing.expectf(t, abs(behind.r - 16) <= 1, "light went through the wall: %v", behind)
    // without the occluders the same pixel is lit
    engine.light2d_set_occluders(&lm, nil, 0, 0, 0)
    scene(ren)
    engine.light2d_begin(&lm, {32, 32, 32})
    engine.light2d_add(&lm, {pos = {40, 48}, radius = 70, color = {255, 255, 255}, intensity = 1})
    engine.light2d_apply(&lm, ren, W, H, {})
    SDL.RenderPresent(ren)
    testing.expectf(t, px(surf, 90, 48).r > 20, "open pixel unlit: %v", px(surf, 90, 48))

    // glow adds above the albedo; camera origin shifts the light on screen
    scene(ren)
    engine.light2d_begin(&lm, {32, 32, 32})
    engine.light2d_add(&lm, {pos = {140, 48}, radius = 24, color = {255, 200, 120}, intensity = 1, glow = 0.5})
    engine.light2d_apply(&lm, ren, W, H, {100, 0})
    SDL.RenderPresent(ren)
    g := px(surf, 40, 48)
    testing.expectf(t, g.r > 128 && g.r > g.b, "glow did not brighten (warm): %v", g)
}

// The occluded path clips a light's square to the view: a shadowed light
// centred near a corner or an edge lights the same view pixels as the same
// light rendered into a larger target (padded on every side) does.
@(test)
test_light2d_occluded_edge_matches_padded :: proc(t: ^testing.T) {
    W, H, P :: 96, 64, 64
    // clip maths: inside, crossing the top-left corner, crossing the right edge, off the view
    testing.expect_value(t, engine.light2d_clip_square(48, 32, 10, W, H), SDL.Rect{38, 22, 22, 22})
    testing.expect_value(t, engine.light2d_clip_square(4, 6, 20, W, H), SDL.Rect{0, 0, 26, 28})
    testing.expect_value(t, engine.light2d_clip_square(90, 32, 10, W, H), SDL.Rect{80, 22, 16, 22})
    r := engine.light2d_clip_square(-50, 32, 10, W, H)
    testing.expect(t, r.w <= 0)

    render :: proc(w, h: int, origin: [2]f32, lights: []engine.Light2D) -> ^SDL.Surface {
        surf := SDL.CreateRGBSurfaceWithFormat(0, i32(w), i32(h), 32, u32(SDL.PixelFormatEnum.ARGB8888))
        ren := SDL.CreateSoftwareRenderer(surf)
        defer SDL.DestroyRenderer(ren)
        SDL.SetRenderDrawBlendMode(ren, .NONE)
        SDL.SetRenderDrawColor(ren, 128, 128, 128, 255)
        SDL.RenderClear(ren)
        lm: engine.Light2D_Map
        defer engine.light2d_destroy(&lm)
        // open occluder grid over the padded world (only the occluded path is under test) plus one wall tile
        occ := make([]bool, 16 * 14, context.temp_allocator)
        occ[6 * 16 + 9] = true
        engine.light2d_set_occluders(&lm, occ, 16, 14, 16, {-P, -P})
        engine.light2d_begin(&lm, {32, 32, 32})
        for l in lights { engine.light2d_add(&lm, l) }
        engine.light2d_apply(&lm, ren, w, h, origin)
        SDL.RenderPresent(ren)
        return surf
    }
    px :: proc(s: ^SDL.Surface, x, y: int) -> [3]int {
        p := ([^]u32)(s.pixels)[y * int(s.pitch) / 4 + x]
        return {int(p >> 16 & 0xff), int(p >> 8 & 0xff), int(p & 0xff)}
    }
    cases := [?][]engine.Light2D{
        {{pos = {6, 4}, radius = 40, color = {255, 220, 160}, intensity = 1, glow = 0.4}},   // top-left corner
        {{pos = {48, -10}, radius = 36, color = {255, 255, 255}, intensity = 1}},            // above the top edge
        {{pos = {92, 60}, radius = 30, color = {160, 200, 255}, intensity = 0.8, glow = 0.3}}, // bottom-right corner
    }
    for lights, ci in cases {
        view := render(W, H, {0, 0}, lights)
        defer SDL.FreeSurface(view)
        padded := render(W + 2 * P, H + 2 * P, {-P, -P}, lights)
        defer SDL.FreeSurface(padded)
        // each view pixel must lie within the range of the reference's 3x3
        // neighbourhood, allowing 8 levels outside it: the software renderer on
        // Windows lands up to 4 levels off on steep cores (0 under Linux and
        // Wine), while a shifted, stretched or missing light is off by 50 or
        // more and does not pass
        worst, lit := 0, 0
        for y in 0 ..< H {
            for x in 0 ..< W {
                a := px(view, x, y)
                lo, hi := [3]int{255, 255, 255}, [3]int{0, 0, 0}
                for dy in -1 ..= 1 { for dx in -1 ..= 1 {
                    b := px(padded, x + P + dx, y + P + dy)
                    for c in 0 ..< 3 { lo[c] = min(lo[c], b[c]); hi[c] = max(hi[c], b[c]) }
                } }
                for c in 0 ..< 3 { worst = max(worst, lo[c] - a[c], a[c] - hi[c]) }
                if px(padded, x + P, y + P).r > 20 { lit += 1 }
            }
        }
        testing.expectf(t, lit > 50, "case %d: reference lit only %d pixels", ci, lit)
        testing.expectf(t, worst <= 8, "case %d: edge light differs from the padded render by %d", ci, worst)
    }
}

// Intensity above 1 adds the light again (a hotter, wider core); 1 and below
// keep the single pass.
@(test)
test_light2d_intensity_above_one :: proc(t: ^testing.T) {
    W, H :: 96, 64
    shot :: proc(intensity: f32, occluded: bool) -> [2]int {
        surf := SDL.CreateRGBSurfaceWithFormat(0, W, H, 32, u32(SDL.PixelFormatEnum.ARGB8888))
        defer SDL.FreeSurface(surf)
        ren := SDL.CreateSoftwareRenderer(surf)
        defer SDL.DestroyRenderer(ren)
        SDL.SetRenderDrawBlendMode(ren, .NONE)
        SDL.SetRenderDrawColor(ren, 200, 200, 200, 255)
        SDL.RenderClear(ren)
        lm: engine.Light2D_Map
        defer engine.light2d_destroy(&lm)
        if occluded {
            occ := make([]bool, 6 * 4, context.temp_allocator)
            engine.light2d_set_occluders(&lm, occ, 6, 4, 16)
        }
        engine.light2d_begin(&lm, {0, 0, 0})
        engine.light2d_add(&lm, {pos = {48, 32}, radius = 30, color = {255, 255, 255}, intensity = intensity})
        engine.light2d_apply(&lm, ren, W, H, {})
        SDL.RenderPresent(ren)
        at :: proc(s: ^SDL.Surface, x, y: int) -> int { return int(([^]u32)(s.pixels)[y * int(s.pitch) / 4 + x] >> 16 & 0xff) }
        return {at(surf, 48 + 12, 32), at(surf, 48 + 20, 32)}
    }
    for occluded in ([2]bool{false, true}) {
        one, two, many := shot(1, occluded), shot(2, occluded), shot(50, occluded)
        testing.expectf(t, two[0] > one[0] && two[1] > one[1], "intensity 2 not brighter: %v vs %v", two, one)
        testing.expectf(t, abs(two[1] - min(2 * one[1], 200)) <= 3, "intensity 2 is not twice the light: %v vs %v", two, one)
        testing.expectf(t, many[0] == 200, "a capped hot light does not saturate to the albedo: %v", many)
    }
}
