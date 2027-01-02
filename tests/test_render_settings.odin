package voidengine_test

// Render settings (src/core/render_settings.odin): the defaults are the
// editor schema's and leave a game's look as it ships, a kind scene edited in
// the editor comes back through render_settings_load, the command line
// overrides it, and Scene_Gfx caps and bakes a static probe grid on the CPU.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(private = "file")
rs_node :: proc(e: ^engine.Ed_Editor, name: string) -> engine.Ed_Id {
    for n, i in e.nodes {
        if n.name == name { return engine.Ed_Id(i + 1) }
    }
    return 0
}

@(test)
test_render_settings_defaults :: proc(t: ^testing.T) {
    rs := engine.render_settings_default()
    testing.expect(t, !rs.from_scene)
    testing.expect_value(t, rs.quality, engine.R3D_Quality_Mode.Auto)
    testing.expect_value(t, rs.tier, engine.R3D_Quality_Tier.High)
    testing.expect_value(t, rs.tier_min, engine.R3D_Quality_Tier.Performance)
    testing.expect_value(t, rs.tier_max, engine.R3D_Quality_Tier.Ultra)
    testing.expect(t, rs.gi && rs.reflections && rs.shadows && rs.cinematic && rs.instancing && rs.gpu_cull && !rs.stats)
    testing.expect_value(t, rs.look, "")
    testing.expect_value(t, rs.tonemap, -1)
    testing.expect_value(t, rs.auto_exposure, -1)
    testing.expect_value(t, rs.sun, 0)
    // High renders the Medium look at native size (what the starters shipped
    // with), Ultra the epic path when cinematic is on
    testing.expect_value(t, engine.render_settings_look_quality(rs, .High), engine.R3D_Quality.Medium)
    testing.expect_value(t, engine.render_settings_look_quality(rs, .Ultra), engine.R3D_Quality.Epic)
    testing.expect_value(t, engine.render_settings_shadow_res(rs), engine.r3d_quality_settings(.Medium).shadow_res)
    // the defaults leave every look as it is
    for name in ([]string{"clear_day", "neon_night", "templar_dusk", "neutral_day"}) {
        base, ok := engine.r3d_look_by_name(name)
        testing.expect(t, ok)
        l := engine.render_settings_look(rs, base)
        testing.expectf(t, l.exposure == base.exposure && l.bloom_strength == base.bloom_strength && l.tonemap == base.tonemap &&
            l.ssao_strength == base.ssao_strength && l.saturation == base.saturation && l.vignette == base.vignette &&
            l.env.fog_density == base.env.fog_density && l.sun_direction == base.sun_direction && l.env.cloud_coverage == base.env.cloud_coverage,
            "default settings changed look %s", name)
    }
    // a missing file is the defaults
    missing, ok, err := engine.render_settings_load("no/such/scene.vscene.json")
    testing.expect(t, !ok && len(err) > 0)
    testing.expect_value(t, missing.tier, rs.tier)
}

@(test)
test_render_settings_scene_round_trip :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "render_settings")
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, dir))
    defer engine.ed_proto_destroy(&p)
    r := engine.ed_proto_handle(&p, `{"id":1,"op":"kind_scene","kind":"openworld"}`)
    testing.expect(t, len(r) > 0)
    rn, en := rs_node(&p.ed, "Render"), rs_node(&p.ed, "Environment")
    testing.expect(t, rn != 0 && en != 0)
    // the kind scene as built: the defaults
    path0 := test_tmpfile(dir, "kind.vscene.json")
    engine.ed_proto_handle(&p, fmt.tprintf(`{{"id":2,"op":"save","path":"%s"}}`, "kind.vscene.json"))
    rs0, ok0, err0 := engine.render_settings_load(path0)
    testing.expectf(t, ok0, "load: %s", err0)
    testing.expect(t, rs0.from_scene)
    testing.expect_value(t, rs0.tier, engine.R3D_Quality_Tier.High)
    testing.expect_value(t, rs0.look, "")
    // edits as the Render tab makes them
    edits := [?]struct{ id: engine.Ed_Id, comp, field: string, v: engine.Ed_Value }{
        {rn, "render", "quality", "low"},
        {rn, "render", "gi", false},
        {rn, "render", "shadows", "off"},
        {rn, "render", "exposure", f64(2)},
        {rn, "render", "tonemap", "aces"},
        {rn, "render", "bloom", f64(0.5)},
        {rn, "render", "stats", true},
        {en, "sky", "look", "neon_night"},
        {en, "sky", "sun", "custom"},
        {en, "sky", "sun_elevation_deg", f64(30)},
        {en, "sky", "sun_azimuth_deg", f64(90)},
        {en, "sky", "fog", f64(3)},
        {en, "sky", "clouds", false},
        {en, "env_clock", "hour", f64(17)},
        {en, "env_weather", "start", "rain"},
    }
    for ed in edits {
        msg := engine.ed_component_set(&p.ed, ed.id, ed.comp, ed.field, ed.v)
        testing.expectf(t, len(msg) == 0, "set %s.%s: %s", ed.comp, ed.field, msg)
    }
    engine.ed_proto_handle(&p, `{"id":3,"op":"save","path":"edited.vscene.json"}`)
    rs, ok, err := engine.render_settings_load(test_tmpfile(dir, "edited.vscene.json"))
    testing.expectf(t, ok, "load: %s", err)
    testing.expect_value(t, rs.quality, engine.R3D_Quality_Mode.Fixed)
    testing.expect_value(t, rs.tier, engine.R3D_Quality_Tier.Low)
    testing.expect(t, !rs.gi && rs.reflections && !rs.shadows && rs.stats)
    testing.expect_value(t, rs.exposure, 2)
    testing.expect_value(t, rs.tonemap, 1)
    testing.expect_value(t, rs.look, "neon_night")
    testing.expect_value(t, rs.sun, 1)
    testing.expect_value(t, rs.hour, 17)
    testing.expect_value(t, rs.weather, "rain")
    // onto a game's look
    base, _ := engine.r3d_look_by_name("clear_day")
    night, _ := engine.r3d_look_by_name("neon_night")
    l := engine.render_settings_look(rs, base)
    testing.expect_value(t, l.exposure, night.exposure * 2)
    testing.expect_value(t, l.tonemap, 1)
    testing.expect_value(t, l.bloom_strength, night.bloom_strength * 0.5)
    testing.expect_value(t, l.env.fog_density, night.env.fog_density * 3)
    testing.expect_value(t, l.env.cloud_coverage, 0)
    want := engine.render_settings_sun_dir(30, 90)
    testing.expect(t, abs(l.sun_direction.x - want.x) < 1e-5 && abs(l.sun_direction.y - want.y) < 1e-5)
    testing.expect(t, l.sun_direction.y < 0, "the sun shines down")
    testing.expect(t, abs(-l.sun_direction.y - math.sin(f32(30) * math.RAD_PER_DEG)) < 1e-4)
    // the command line over the scene
    engine.render_settings_args(&rs, {"game", "--gi", "on", "--refl", "off", "--quality", "ultra", "--seed", "3"})
    testing.expect(t, rs.gi && !rs.reflections)
    testing.expect_value(t, rs.tier, engine.R3D_Quality_Tier.Ultra)
    testing.expect_value(t, rs.quality, engine.R3D_Quality_Mode.Fixed)
    engine.render_settings_args(&rs, {"--quality", "auto"})
    testing.expect_value(t, rs.quality, engine.R3D_Quality_Mode.Auto)
    // --scene picks the file
    rs2 := engine.render_settings_load_args({"game", "--scene", test_tmpfile(dir, "edited.vscene.json"), "--gi", "on"})
    testing.expect(t, rs2.gi && rs2.from_scene)
    testing.expect_value(t, rs2.look, "neon_night")
}

@(test)
test_render_settings_scene_gfx_static :: proc(t: ^testing.T) {
    rs := engine.render_settings_default()
    rs.reflections = false // the live probe needs a GL context
    sg: engine.Scene_Gfx
    // a large box: the spacing grows until the grid fits the cap
    engine.scene_gfx_init(&sg, rs, nil, {-200, 0, -200}, {200, 20, 200}, shot = true)
    testing.expect(t, sg.spacing > 2)
    n := engine.r3d_probegrid_count(&sg.grid)
    testing.expectf(t, n > 0 && n <= engine.SCENE_GFX_MAX_PROBES * 2, "probes %d", n)
    testing.expect_value(t, sg.quality.mode, engine.R3D_Quality_Mode.Fixed) // shots hold the tier
    testing.expect_value(t, engine.scene_gfx_tier(&sg), engine.R3D_Quality_Tier.High)
    engine.scene_gfx_destroy(&sg)

    // a floor and a wall: the bake lights the probes
    engine.scene_gfx_init(&sg, rs, nil, {-4, 0, -4}, {4, 3, 4}, shot = true)
    defer engine.scene_gfx_destroy(&sg)
    tris := make([dynamic]engine.R3D_Tri)
    quad :: proc(tris: ^[dynamic]engine.R3D_Tri, a, b, c, d: [3]f32) {
        n := linalg.normalize(linalg.cross(b - a, c - a))
        append(tris, engine.R3D_Tri{a = a, b = b, c = c, n = n}, engine.R3D_Tri{a = a, b = c, c = d, n = n})
    }
    quad(&tris, {-4, 0, 4}, {4, 0, 4}, {4, 0, -4}, {-4, 0, -4})
    quad(&tris, {-4, 0, 2}, {4, 0, 2}, {4, 3, 2}, {-4, 3, 2})
    append(&sg.albedo, [3]f32{0.6, 0.6, 0.6}) // material 0
    sg.tris = tris
    engine.scene_gfx_build(&sg)
    testing.expect(t, len(sg.mesh.tris) == 4)
    sg.bake.sun_dir, sg.bake.sun_color = {0.3, -0.8, 0.2}, {3, 3, 3}
    sg.bake.amb_up, sg.bake.amb_down = {0.3, 0.35, 0.4}, {0.1, 0.1, 0.1}
    engine.r3d_probegrid_bake(&sg.jobs, &sg.grid, &sg.mesh, &sg.bake, 1)
    lit := 0
    for p in sg.grid.probes { if p.sh[0].x > 0 { lit += 1 } }
    testing.expectf(t, lit > 0, "no probe lit (of %d)", len(sg.grid.probes))
    line := engine.scene_gfx_readout(&sg)
    testing.expect(t, len(line) > 0)
}
