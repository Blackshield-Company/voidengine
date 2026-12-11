package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(private="file")
hiz_vp :: proc() -> linalg.Matrix4f32 {
    cam: engine.R3D_Camera
    cam.position = {0, 0, 0}
    cam.fov_y = math.PI / 2
    cam.near_z = 0.1
    cam.far_z = 1000
    return engine.r3d_camera_view_proj(&cam, 1, false)
}

// Phase 8g: mip counts down to 1 x 1 as GL counts them (sizes round down).
@(test)
test_hiz_levels :: proc(t: ^testing.T) {
    testing.expect_value(t, engine.r3d_hiz_levels(1, 1), 1)
    testing.expect_value(t, engine.r3d_hiz_levels(2, 1), 2)
    testing.expect_value(t, engine.r3d_hiz_levels(640, 360), 10) // GL: floor(log2(640)) + 1
    testing.expect_value(t, engine.r3d_hiz_levels(5, 3), 3) // 5 -> 2 -> 1
    testing.expect_value(t, engine.r3d_hiz_levels(550, 310), 10)
}

// A sphere straight ahead projects around the screen centre with its near
// side's depth; one behind the eye cannot be tested; the picked level makes
// the rectangle at most one texel wide.
@(test)
test_hiz_project :: proc(t: ^testing.T) {
    vp := hiz_vp()
    lo, hi, z, ok := engine.r3d_hiz_project_sphere({0, 0, -10}, 1, vp)
    testing.expect(t, ok)
    testing.expect(t, lo.x < 0.5 && hi.x > 0.5 && lo.y < 0.5 && hi.y > 0.5)
    _, _, zfar, _ := engine.r3d_hiz_project_sphere({0, 0, -20}, 1, vp)
    testing.expect(t, z > 0 && z < zfar && zfar < 1)
    _, _, _, ok2 := engine.r3d_hiz_project_sphere({0, 0, 5}, 1, vp)
    testing.expect(t, !ok2)
    _, _, _, ok3 := engine.r3d_hiz_project_sphere({0, 0, -0.5}, 1, vp) // the eye inside the box
    testing.expect(t, !ok3)
    size := [2]i32{640, 360}
    levels := engine.r3d_hiz_levels(size.x, size.y)
    l := engine.r3d_hiz_pick_level(lo, hi, size, levels)
    ext := max((hi.x - lo.x) * f32(size.x), (hi.y - lo.y) * f32(size.y))
    testing.expect(t, ext / f32(i32(1) << u32(l)) <= 1.0001)
    testing.expect(t, l == 0 || ext / f32(i32(1) << u32(l - 1)) > 1)
    tiny_lo, tiny_hi, _, _ := engine.r3d_hiz_project_sphere({0, 0, -900}, 0.01, vp)
    testing.expect_value(t, engine.r3d_hiz_pick_level(tiny_lo, tiny_hi, size, levels), 0)
    huge_lo, huge_hi, _, _ := engine.r3d_hiz_project_sphere({0, 0, -2}, 1.5, vp)
    testing.expect_value(t, engine.r3d_hiz_pick_level(huge_lo, huge_hi, size, levels), levels - 1)
}

// Occluded only when the nearest point is behind the farthest stored depth.
@(test)
test_hiz_occluded :: proc(t: ^testing.T) {
    testing.expect(t, engine.r3d_hiz_occluded(0.9, {0.5, 0.6, 0.7, 0.8}))
    testing.expect(t, !engine.r3d_hiz_occluded(0.75, {0.5, 0.6, 0.7, 0.8}))
    testing.expect(t, !engine.r3d_hiz_occluded(0.9, {0.5, 0.6, 0.7, 1.0})) // sky in one texel
}

// A rectangle reaching past last frame's screen edge is unknown there.
@(test)
test_hiz_on_screen :: proc(t: ^testing.T) {
    testing.expect(t, engine.r3d_hiz_on_screen({0.1, 0.2}, {0.3, 0.4}, 0.5))
    testing.expect(t, engine.r3d_hiz_on_screen({0, 0}, {1, 1}, 0))
    testing.expect(t, !engine.r3d_hiz_on_screen({-0.01, 0.2}, {0.3, 0.4}, 0.5))
    testing.expect(t, !engine.r3d_hiz_on_screen({0.1, 0.2}, {0.3, 1.2}, 0.5))
    testing.expect(t, !engine.r3d_hiz_on_screen({0.1, 0.2}, {0.3, 0.4}, -0.1))
}
