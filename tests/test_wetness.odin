package voidengine_test

import "core:testing"
import engine "../src/core"

@(private = "file")
wet_near :: proc(a, b, eps: f32) -> bool { return abs(a - b) <= eps }

@(test)
test_wetness_build_up :: proc(t: ^testing.T) {
    w := engine.r3d_wetness_make()
    engine.r3d_wetness_step(&w, 1, 0.5)
    testing.expect(t, wet_near(w.surfaces[.Default].wetness, 0.08, 1e-5))
    testing.expect(t, w.surfaces[.Default].wetness > 0 && w.surfaces[.Default].wetness < 0.1)
    testing.expect(t, w.surfaces[.Pavement].wetness > w.surfaces[.Default].wetness)
    testing.expect(t, w.surfaces[.Dirt].wetness > w.surfaces[.Pavement].wetness)
    testing.expect_value(t, w.surfaces[.Default].puddles, f32(0))
    testing.expect_value(t, w.rain_intensity, f32(0.5))

    engine.r3d_wetness_step(&w, 20, 2) // intensity is clamped to one
    testing.expect_value(t, w.rain_intensity, f32(1))
    for kind in engine.R3D_Wet_Surface {
        s := w.surfaces[kind]
        testing.expect(t, s.wetness == 1 && s.puddles > 0)
        testing.expect(t, s.puddles <= w.rates[kind].puddle_capacity)
    }
    before := w.surfaces[.Default]
    engine.r3d_wetness_step(&w, 0, 0)
    testing.expect(t, w.surfaces[.Default] == before)
}

@(test)
test_wetness_fixed_film_can_collect_puddles :: proc(t: ^testing.T) {
    rates := engine.R3D_Wetness_Rates{wet_up = 0, puddle_wet_up = 0.5, puddle_start = 0.4, puddle_capacity = 1}
    s := engine.R3D_Wetness_State{wetness = 0.4}
    engine.r3d_wetness_step_surface(&s, rates, 1, 1)
    testing.expect(t, s.wetness == 0.4 && wet_near(s.puddles, 0.5, 1e-5))
    below := engine.R3D_Wetness_State{wetness = 0.2}
    engine.r3d_wetness_step_surface(&below, rates, 1, 1)
    testing.expect(t, below.wetness == 0.2 && below.puddles == 0)
}

@(test)
test_wetness_puddles_dry_before_surface :: proc(t: ^testing.T) {
    rates := engine.R3D_Wetness_Rates{wet_up = 1, dry = 0.1, puddle_wet_up = 1, puddle_dry = 0.2, puddle_start = 0.25, puddle_capacity = 1}
    s := engine.R3D_Wetness_State{wetness = 1, puddles = 0.4}
    engine.r3d_wetness_step_surface(&s, rates, 1, 0)
    testing.expect(t, wet_near(s.puddles, 0.2, 1e-5) && s.wetness == 1)
    engine.r3d_wetness_step_surface(&s, rates, 1, 0)
    testing.expect(t, s.puddles == 0 && s.wetness == 1)
    engine.r3d_wetness_step_surface(&s, rates, 1, 0)
    testing.expect(t, s.puddles == 0 && wet_near(s.wetness, 0.9, 1e-5))
    engine.r3d_wetness_step_surface(&s, rates, 20, 0)
    testing.expect(t, s.puddles == 0 && s.wetness == 0)

    // A single step which crosses pool exhaustion spends only the remainder
    // on the surface film, rather than losing or double-counting time.
    s = {wetness = 1, puddles = 0.4}
    engine.r3d_wetness_step_surface(&s, rates, 3, 0)
    testing.expect(t, s.puddles == 0 && wet_near(s.wetness, 0.9, 1e-5))
}

@(test)
test_wetness_frame_rate_independence :: proc(t: ^testing.T) {
    a, b := engine.r3d_wetness_make(), engine.r3d_wetness_make()
    engine.r3d_wetness_step(&a, 7.3, 0.8)
    for _ in 0 ..< 73 { engine.r3d_wetness_step(&b, 0.1, 0.8) }
    for kind in engine.R3D_Wet_Surface {
        sa, sb := a.surfaces[kind], b.surfaces[kind]
        testing.expectf(t, wet_near(sa.wetness, sb.wetness, 3e-4), "%v wetness %v != %v", kind, sa.wetness, sb.wetness)
        testing.expectf(t, wet_near(sa.puddles, sb.puddles, 3e-4), "%v puddles %v != %v", kind, sa.puddles, sb.puddles)
    }

    engine.r3d_wetness_step(&a, 31.7, 0)
    for _ in 0 ..< 317 { engine.r3d_wetness_step(&b, 0.1, 0) }
    for kind in engine.R3D_Wet_Surface {
        sa, sb := a.surfaces[kind], b.surfaces[kind]
        testing.expectf(t, wet_near(sa.wetness, sb.wetness, 3e-4), "dry %v wetness %v != %v", kind, sa.wetness, sb.wetness)
        testing.expectf(t, wet_near(sa.puddles, sb.puddles, 3e-4), "dry %v puddles %v != %v", kind, sa.puddles, sb.puddles)
    }
}

@(test)
test_wetness_surface_rates :: proc(t: ^testing.T) {
    w := engine.r3d_wetness_make()
    engine.r3d_wetness_step(&w, 12, 1)
    testing.expect(t, w.surfaces[.Pavement].puddles > w.surfaces[.Dirt].puddles * 5)
    testing.expect(t, w.surfaces[.Dirt].wetness == 1 && w.surfaces[.Pavement].wetness == 1)
    engine.r3d_wetness_step(&w, 20, 0)
    testing.expect(t, w.surfaces[.Default].puddles == 0 && w.surfaces[.Pavement].puddles == 0 && w.surfaces[.Dirt].puddles == 0)
    testing.expect(t, w.surfaces[.Dirt].wetness > w.surfaces[.Default].wetness)
    testing.expect(t, w.surfaces[.Default].wetness > w.surfaces[.Pavement].wetness)
    testing.expect(t, w.rates[.Dirt].dry < w.rates[.Default].dry)
}

@(test)
test_wetness_static_presets_unchanged :: proc(t: ^testing.T) {
    rain := engine.r3d_look_templar_rain()
    dusk := engine.r3d_look_templar_dusk()
    day := engine.r3d_look_clear_day()
    testing.expect(t, rain.env.wetness == 0.85 && rain.env.puddles == 0.7)
    testing.expect(t, dusk.env.wetness == 0 && dusk.env.puddles == 0)
    testing.expect(t, day.env.wetness == 0 && day.env.puddles == 0)
    testing.expect(t, !rain.env.wetness_simulated && !dusk.env.wetness_simulated && !day.env.wetness_simulated)
    testing.expect_value(t, engine.r3d_default_material().wet_surface, engine.R3D_Wet_Surface.Default)

    original := rain.env
    w := engine.r3d_wetness_make()
    engine.r3d_wetness_step(&w, 12, 1)
    engine.r3d_wetness_apply(&rain.env, &w)
    testing.expect(t, rain.env.wetness_simulated)
    testing.expect(t, rain.env.wetness == w.surfaces[.Default].wetness && rain.env.puddles == w.surfaces[.Default].puddles)
    testing.expect(t, rain.env.wetness_surfaces == w.surfaces)
    testing.expect(t, original.wetness == 0.85 && original.puddles == 0.7 && !original.wetness_simulated)
}
