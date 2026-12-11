package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(private="file")
near3 :: proc(a, b: [3]f32, eps: f32 = 1e-4) -> bool {
    return abs(a.x - b.x) < eps && abs(a.y - b.y) < eps && abs(a.z - b.z) < eps
}

@(test)
test_look_neutral_grade_is_identity :: proc(t: ^testing.T) {
    g := engine.r3d_grade_neutral()
    for v in ([][3]f32{{0, 0, 0}, {1, 1, 1}, {0.18, 0.18, 0.18}, {0.9, 0.2, 0.05}}) {
        testing.expectf(t, near3(engine.r3d_grade_apply(g, v), v), "neutral grade changed %v", v)
    }
}

@(test)
test_look_templar_dusk_signature :: proc(t: ^testing.T) {
    l := engine.r3d_look_templar_dusk()
    // lifted blue shadows: black maps to a cool, still very dark value
    black := engine.r3d_grade_apply(l.grade, {0, 0, 0})
    testing.expect(t, black.b > black.r && black.b > black.g)
    testing.expect(t, max(black.r, black.g, black.b) < 0.03)
    // white stays white-ish and slightly warm (bone highlights, not blown blue)
    white := engine.r3d_grade_apply(l.grade, {1, 1, 1})
    testing.expect(t, white.r >= white.b)
    testing.expect(t, white.g > 0.9)
    // shadows lean cooler than highlights
    lo := engine.r3d_grade_apply(l.grade, {0.05, 0.05, 0.05})
    testing.expect(t, lo.b / lo.r > white.b / white.r)
    // low sun (under 30 deg), sun points down
    elev := math.to_degrees(math.asin(-l.sun_direction.y))
    testing.expectf(t, elev > 10 && elev < 30, "sun elevation %.1f", elev)
}

@(test)
test_look_presets_by_name :: proc(t: ^testing.T) {
    for name in engine.R3D_LOOK_NAMES {
        l, ok := engine.r3d_look_by_name(name)
        testing.expect(t, ok)
        testing.expect_value(t, l.name, name)
        testing.expect(t, l.exposure > 0 && l.env.fog_max <= 1)
    }
    _, ok := engine.r3d_look_by_name("nope")
    testing.expect(t, !ok)
    day := engine.r3d_look_clear_day()
    testing.expect(t, near3(engine.r3d_grade_apply(day.grade, {0.3, 0.5, 0.7}), {0.3, 0.5, 0.7}))
}

@(test)
test_look_quality_tiers_scale :: proc(t: ^testing.T) {
    lo := engine.r3d_quality_settings(.Low)
    md := engine.r3d_quality_settings(.Medium)
    hi := engine.r3d_quality_settings(.High)
    testing.expect(t, lo.shadow_res < md.shadow_res && md.shadow_res < hi.shadow_res)
    testing.expect(t, !lo.bloom && md.bloom && hi.bloom)
    q, ok := engine.r3d_quality_from_name("high")
    testing.expect(t, ok && q == .High)
    _, bad := engine.r3d_quality_from_name("ultra")
    testing.expect(t, !bad)
}

@(test)
test_look_brand_colors_linear :: proc(t: ^testing.T) {
    blood := engine.r3d_srgb_hex_to_linear(engine.R3D_TEMPLAR_BLOOD)
    testing.expect(t, blood.r > 0.5 && blood.g < 0.02 && blood.b < 0.02)
    black := engine.r3d_srgb_hex_to_linear(engine.R3D_TEMPLAR_BLACK)
    testing.expect(t, max(black.r, black.g, black.b) < 0.01)
}
