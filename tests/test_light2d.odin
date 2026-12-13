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
