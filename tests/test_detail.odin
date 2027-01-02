package voidengine_test

import "core:testing"
import engine "../src/core"

// Every authored detail pattern tiles (periodic in U and V), is deterministic,
// and averages to a flat normal so it never tilts a surface overall.
@(test)
test_detail_maps_tile_and_average_flat :: proc(t: ^testing.T) {
    for k in engine.R3D_Detail {
        if k == .None {
            testing.expect(t, engine.r3d_detail_generate(k, 32) == nil)
            continue
        }
        for s in 0 ..< 16 {
            u := f32(s) * 0.0613 + 0.01
            v := f32(s) * 0.0371 + 0.02
            h := engine.r3d_detail_height(k, u, v)
            testing.expectf(t, h >= 0 && h <= 1, "%v height %v", k, h)
            testing.expectf(t, abs(h - engine.r3d_detail_height(k, u + 1, v)) < 1e-3, "%v not periodic in U", k)
            testing.expectf(t, abs(h - engine.r3d_detail_height(k, u, v + 1)) < 1e-3, "%v not periodic in V", k)
        }
        px := engine.r3d_detail_generate(k, 64)
        defer delete(px)
        testing.expect(t, len(px) == 64 * 64 * 4)
        sr, sg: f64
        hmin, hmax: u8 = 255, 0
        for i := 0; i < len(px); i += 4 {
            sr += f64(px[i]); sg += f64(px[i + 1])
            testing.expect(t, px[i + 2] > 128) // z stays dominant
            hmin = min(hmin, px[i + 3]); hmax = max(hmax, px[i + 3])
        }
        n := f64(64 * 64)
        testing.expectf(t, abs(sr / n - 127.5) < 6 && abs(sg / n - 127.5) < 6, "%v mean normal %v %v", k, sr / n, sg / n)
        testing.expectf(t, hmax - hmin > 40, "%v has no relief (%d..%d)", k, hmin, hmax)
        again := engine.r3d_detail_generate(k, 64)
        defer delete(again)
        same := true
        for i in 0 ..< len(px) { if px[i] != again[i] { same = false; break } }
        testing.expect(t, same)
        sc, st := engine.r3d_detail_defaults(k)
        testing.expect(t, sc > 0 && st > 0)
    }
}

@(test)
test_detail_for_material_names :: proc(t: ^testing.T) {
    testing.expect(t, engine.r3d_detail_for_name("Stone_Dark") == .Stone)
    testing.expect(t, engine.r3d_detail_for_name("Rocks") == .Stone)
    testing.expect(t, engine.r3d_detail_for_name("Wood_Side") == .Wood)
    testing.expect(t, engine.r3d_detail_for_name("DarkWood") == .Wood)
    testing.expect(t, engine.r3d_detail_for_name("Bark_NormalTree") == .Bark)
    testing.expect(t, engine.r3d_detail_for_name("RoofTiles") == .Tiles)
    testing.expect(t, engine.r3d_detail_for_name("Plaster") == .Plaster)
    testing.expect(t, engine.r3d_detail_for_name("Hay") == .Fibre)
    testing.expect(t, engine.r3d_detail_for_name("Leaves_Pine") == .None)
    testing.expect(t, engine.r3d_detail_for_name("Skin") == .None)
    m := engine.r3d_default_material()
    testing.expect(t, m.detail == .None) // opt-in per material
}
