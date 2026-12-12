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

@(test)
test_look_contact_shadows_by_tier_and_look :: proc(t: ^testing.T) {
    lo := engine.r3d_quality_settings(.Low)
    md := engine.r3d_quality_settings(.Medium)
    hi := engine.r3d_quality_settings(.High)
    testing.expect(t, lo.contact_steps == 0)
    testing.expect(t, md.contact_steps > 0 && hi.contact_steps > md.contact_steps)
    testing.expect(t, lo.detail_normal == 0 && md.detail_normal > 0 && hi.detail_normal >= md.detail_normal)
    dusk := engine.r3d_look_templar_dusk()
    testing.expect(t, dusk.contact_strength > 0 && dusk.contact_strength < 1)
    testing.expect(t, dusk.contact_length > 0.2 && dusk.contact_length < 2)
    // the Godot-matched reference stays free of screen-space shadowing
    day := engine.r3d_look_clear_day()
    testing.expect(t, day.contact_strength == 0)
}

@(test)
test_dir_to_view_maps_world_axes :: proc(t: ^testing.T) {
    cam: engine.R3D_Camera
    cam.position = {3, 2, 1}
    // yaw 0 looks down -Z: view space == world axes
    cam.fov_y = 1
    cam.near_z = 0.1
    cam.far_z = 100
    fwd := engine.r3d_dir_to_view(&cam, {0, 0, -1})
    testing.expect(t, abs(fwd.z + 1) < 1e-4 && abs(fwd.x) < 1e-4 && abs(fwd.y) < 1e-4)
    up := engine.r3d_dir_to_view(&cam, {0, 5, 0})
    testing.expect(t, abs(up.y - 1) < 1e-4)
    // looking down +X: world +X is view -Z
    cam.yaw = math.PI / 2
    x := engine.r3d_dir_to_view(&cam, {1, 0, 0})
    testing.expect(t, abs(x.z + 1) < 1e-4)
}

@(test)
test_taa_only_on_high_fxaa_below :: proc(t: ^testing.T) {
    lo := engine.r3d_quality_settings(.Low)
    md := engine.r3d_quality_settings(.Medium)
    hi := engine.r3d_quality_settings(.High)
    testing.expect(t, !lo.taa && !md.taa && hi.taa)
    testing.expect(t, lo.fxaa && md.fxaa)
}

@(test)
test_taa_jitter_halton_subpixel :: proc(t: ^testing.T) {
    W, H :: i32(1100), i32(620)
    sum: [2]f32
    seen: [8][2]f32
    for i in 0 ..< 8 {
        j := engine.r3d_taa_jitter(i, W, H)
        px := [2]f32{j.x * f32(W) / 2, j.y * f32(H) / 2}
        testing.expect(t, px.x >= -0.5 && px.x < 0.5 && px.y >= -0.5 && px.y < 0.5)
        for k in 0 ..< i { testing.expect(t, seen[k] != px) }
        seen[i] = px
        sum += px
    }
    // a full cycle is (nearly) centred: no net image shift
    testing.expect(t, abs(sum.x / 8) < 0.07 && abs(sum.y / 8) < 0.07)
    testing.expect(t, engine.r3d_taa_jitter(3, W, H) == engine.r3d_taa_jitter(11, W, H))
}

@(test)
test_camera_jitter_shifts_ndc_only :: proc(t: ^testing.T) {
    cam: engine.R3D_Camera
    cam.position = {1, 2, 3}
    cam.yaw = 0.4
    cam.pitch = -0.2
    cam.fov_y = 1
    cam.near_z = 0.2
    cam.far_z = 500
    p := [4]f32{4, 1, -12, 1}
    a := engine.r3d_camera_view_proj(&cam, 1.6, false) * p
    cam.jitter = {0.002, -0.003}
    b := engine.r3d_camera_view_proj(&cam, 1.6, false) * p
    na, nb := a.xyz / a.w, b.xyz / b.w
    testing.expect(t, abs(nb.x - na.x - 0.002) < 1e-5 && abs(nb.y - na.y + 0.003) < 1e-5)
    testing.expect(t, abs(nb.z - na.z) < 1e-6)
}

@(test)
test_look_texture_tier_pick :: proc(t: ^testing.T) {
    lo := engine.r3d_quality_settings(.Low)
    md := engine.r3d_quality_settings(.Medium)
    hi := engine.r3d_quality_settings(.High)
    testing.expect(t, lo.texture_res == 1024 && md.texture_res == 1024 && hi.texture_res == 2048)
    // 2k tier fetched: high takes it, medium and low keep 1k (2k cost 6 % on medium rides)
    testing.expect_value(t, engine.r3d_pick_texture_res(hi.texture_res, 16384, {1024, 2048}), 2048)
    testing.expect_value(t, engine.r3d_pick_texture_res(md.texture_res, 16384, {1024, 2048}), 1024)
    testing.expect_value(t, engine.r3d_pick_texture_res(lo.texture_res, 16384, {1024, 2048}), 1024)
    // 2k tier missing (0 = not available): fall back to 1k
    testing.expect_value(t, engine.r3d_pick_texture_res(hi.texture_res, 16384, {1024, 0}), 1024)
    // GL limit below 2k: 1k
    testing.expect_value(t, engine.r3d_pick_texture_res(4096, 1024, {1024, 2048, 4096}), 1024)
    // nothing fits: smallest available; nothing available: 0
    testing.expect_value(t, engine.r3d_pick_texture_res(512, 16384, {2048, 1024}), 1024)
    testing.expect_value(t, engine.r3d_pick_texture_res(2048, 16384, {}), 0)
}

// SSAO runs as its own pass: half resolution on medium (bilaterally blurred
// and upsampled), full resolution on high, off on low.
@(test)
test_look_quality_ssao_resolution :: proc(t: ^testing.T) {
    lo := engine.r3d_quality_settings(.Low)
    md := engine.r3d_quality_settings(.Medium)
    hi := engine.r3d_quality_settings(.High)
    testing.expect(t, lo.ssao_samples == 0)
    testing.expect(t, md.ssao_samples > 0 && md.ssao_half)
    testing.expect(t, hi.ssao_samples >= md.ssao_samples && !hi.ssao_half)
}

// PCSS (contact-hardening sun shadows) is a high-tier feature only.
@(test)
test_look_quality_pcss_high_only :: proc(t: ^testing.T) {
    testing.expect(t, engine.r3d_quality_settings(.Low).shadow_pcss == 0)
    testing.expect(t, engine.r3d_quality_settings(.Medium).shadow_pcss == 0)
    hi := engine.r3d_quality_settings(.High).shadow_pcss
    testing.expect(t, hi > 0.004 && hi < 0.05) // between the real sun (0.0047) and a very soft sky light
}

// The universal presets: neutral daylight for any genre (true colours, the
// default) and the sci-fi neon night (cyan and magenta over matte black).
@(test)
test_look_universal_presets :: proc(t: ^testing.T) {
    day, ok := engine.r3d_look_by_name(engine.R3D_LOOK_DEFAULT)
    testing.expect(t, ok)
    testing.expect_value(t, day.name, "neutral_day")
    testing.expect(t, near3(engine.r3d_grade_apply(day.grade, {0.3, 0.5, 0.7}), {0.3, 0.5, 0.7}))
    testing.expect_value(t, day.saturation, f32(1))
    elev := math.to_degrees(math.asin(-day.sun_direction.y))
    testing.expectf(t, elev > 35 && elev < 55, "neutral sun elevation %.1f", elev)
    testing.expect(t, day.sun_color.r / day.sun_color.b < 1.15) // near-white sun
    testing.expect_value(t, day.accent_light, f32(0))

    neon, okn := engine.r3d_look_by_name("neon_night")
    testing.expect(t, okn)
    z := neon.env.sky_zenith
    testing.expect(t, z.r + z.g + z.b < 0.02) // matte black sky
    h := neon.env.sky_horizon
    testing.expect(t, h.r > h.g * 3 && h.b > h.g * 3) // magenta glow at the horizon
    cyan, magenta := neon.accent[0], neon.accent[1]
    testing.expect(t, cyan.b > 0.8 && cyan.g > 0.6 && cyan.r < 0.05)
    testing.expect(t, magenta.r > 0.8 && magenta.b > 0.5 && magenta.g < 0.05)
    testing.expect(t, neon.accent_light > 0 && neon.bloom_mix > day.bloom_mix)
    lo := engine.r3d_grade_apply(neon.grade, {0.05, 0.05, 0.05})
    hi := engine.r3d_grade_apply(neon.grade, {0.9, 0.9, 0.9})
    testing.expect(t, lo.g / lo.r > hi.g / hi.r) // teal shadows, magenta highlights
    testing.expect(t, neon.env.ssr > 0 && neon.env.wetness > 0)

    // unknown names fall back to the default look
    nope, okx := engine.r3d_look_by_name("no_such_look")
    testing.expect(t, !okx)
    testing.expect_value(t, nope.name, engine.R3D_LOOK_DEFAULT)
}

// Games add their own looks by name.
@(test)
test_look_register :: proc(t: ^testing.T) {
    cave := engine.r3d_look_neutral_day()
    cave.name = "test_cave"
    cave.sun_color = {0, 0, 0}
    testing.expect(t, engine.r3d_look_register(cave))
    got, ok := engine.r3d_look_by_name("test_cave")
    testing.expect(t, ok)
    testing.expect_value(t, got.sun_color, [3]f32{0, 0, 0})
    found := false
    for n in engine.r3d_look_names() { if n == "test_cave" { found = true } }
    testing.expect(t, found)
    cave.exposure = 3
    testing.expect(t, engine.r3d_look_register(cave)) // same name: replaced
    got, _ = engine.r3d_look_by_name("test_cave")
    testing.expect_value(t, got.exposure, f32(3))
    unnamed := cave
    unnamed.name = ""
    testing.expect(t, !engine.r3d_look_register(unnamed))
}
