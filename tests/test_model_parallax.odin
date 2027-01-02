package voidengine_test

import "core:testing"
import engine "../src/core"

// Which relief a material gets, and every way to have none.
@(test)
test_parallax_uniform :: proc(t: ^testing.T) {
    mt := engine.r3d_default_material()
    // nothing to march through
    testing.expect_value(t, engine.r3d_parallax_uniform(&mt, 1, 0, false, false), [4]f32{})
    // a detail map: its kind's own depth, the renderer's default distance
    mt.detail = .Tiles
    relief := engine.r3d_detail_relief(.Tiles)
    testing.expect(t, relief > 0)
    testing.expect_value(t, engine.r3d_parallax_uniform(&mt, 1, 0, true, false), [4]f32{relief, 0, 20, 0})
    testing.expect_value(t, engine.r3d_parallax_uniform(&mt, 0.5, 12, true, false), [4]f32{relief * 0.5, 0, 12, 0})
    // the material's own depth; a height map takes over from the detail map
    mt.parallax = 0.1
    testing.expect_value(t, engine.r3d_parallax_uniform(&mt, 1, 0, true, false), [4]f32{0.1, 0, 20, 0})
    testing.expect_value(t, engine.r3d_parallax_uniform(&mt, 1, 0, true, true), [4]f32{0, 0.1, 20, 0})
    // off: the renderer (the default of GL3D_Pbr), or the material
    testing.expect_value(t, engine.r3d_parallax_uniform(&mt, 0, 0, true, true), [4]f32{})
    mt.parallax = -1
    testing.expect_value(t, engine.r3d_parallax_uniform(&mt, 1, 0, true, true), [4]f32{})
    // a material written before height maps existed has height_tex 0, not -1:
    // without a depth it must not read image 0 as one
    old: engine.R3D_Material
    testing.expect_value(t, engine.r3d_parallax_uniform(&old, 1, 0, false, true), [4]f32{})
}

// Low and medium leave model parallax out, high and epic have it.
@(test)
test_parallax_tiers :: proc(t: ^testing.T) {
    testing.expect_value(t, engine.r3d_quality_settings(.Low).parallax, 0)
    testing.expect_value(t, engine.r3d_quality_settings(.Medium).parallax, 0)
    testing.expect_value(t, engine.r3d_quality_settings(.High).parallax, 1)
    testing.expect_value(t, engine.r3d_quality_settings(.Epic).parallax, 1)
}

// A generated surface adds its height image only when asked for relief.
@(test)
test_surface_relief :: proc(t: ^testing.T) {
    m: engine.R3D_Model
    defer engine.r3d_model_destroy(&m)
    flat := engine.r3d_model_add_surface(&m, .Flagstones, 32, 1, {0.5, 0.5, 0.5})
    testing.expect_value(t, len(m.images), 3)
    testing.expect(t, m.materials[flat].parallax == 0 && m.materials[flat].height_tex == -1)
    deep := engine.r3d_model_add_surface(&m, .Flagstones, 32, 1, {0.5, 0.5, 0.5}, relief = 0.05)
    testing.expect_value(t, len(m.images), 7)
    mt := &m.materials[deep]
    testing.expect(t, mt.parallax == 0.05 && mt.height_tex == 6)
    lo, hi := u8(255), u8(0)
    px := m.images[mt.height_tex].pixels
    for i := 0; i < len(px); i += 4 {
        lo, hi = min(lo, px[i]), max(hi, px[i])
        testing.expect(t, px[i] == px[i + 1] && px[i + 3] == 255)
    }
    testing.expectf(t, lo < 60 && hi > 190, "slabs and grout should differ, got %d..%d", lo, hi) // sunken grout, raised slabs
}
