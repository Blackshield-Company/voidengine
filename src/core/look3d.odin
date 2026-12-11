package voidengine

// Look presets: every artist-facing lighting, atmosphere, tonemap and grade
// parameter of a 3D scene as ONE data value (R3D_Look), so a game picks a
// look by name (--look templar_dusk) instead of scattering constants through
// setup code and shaders. A look is applied with gl3d_look_apply.
//
// Grade model (display-referred, after the tonemap, before the 2.2 gamma):
//   split toning   c *= mix(shadow_tint, highlight_tint, smoothstep(0, 1, lum + split_balance))
//   lift/gain      c  = gain * (c + lift * (1 - c))
//   gamma          c  = c ^ (1 / gamma)
// The neutral grade (tints 1, lift 0, gain 1, gamma 1) is the identity, so
// renderers that never set a look are unchanged. r3d_grade_apply is the CPU
// mirror of the GLSL in GL3D_COMPOSITE_FRAG (keep them in sync; tested).
//
// Quality tiers trade cost for look: shadow map size, PCF spacing, bloom,
// grain, FXAA (on at every tier: one full-screen pass of 9 taps) and the SSAO
// tap count (off on low). clear_day keeps SSAO off: it is the Godot-matched
// reference look. Presets never encode quality, so every look runs at every tier.

import "core:math"
import "core:math/linalg"

R3D_Grade :: struct {
    lift:           [3]f32, // added to the blacks (0 = none)
    gamma:          [3]f32, // > 1 brightens the mids
    gain:           [3]f32, // multiplies the whites
    shadow_tint:    [3]f32, // multiplicative tint in the shadows (1 = none)
    highlight_tint: [3]f32, // ... and in the highlights
    split_balance:  f32,    // shifts the shadow/highlight crossover (-0.5..0.5)
}

R3D_Look :: struct {
    name:            string,
    sun_direction:   [3]f32, // direction light travels (sun -> scene)
    sun_color:       [3]f32, // linear HDR
    ambient:         [3]f32, // flat ambient floor (sprites, unlit fallbacks)
    env:             R3D_Env_Settings,
    exposure:        f32,    // fixed exposure; with auto_exposure on, a compensation multiplier (1 = none)
    tonemap:         i32,    // 0: 1 - exp(-x), 1: ACES fit, 2: AgX, 3: AgX punchy
    bloom_threshold: f32,
    bloom_strength:  f32,
    vignette:        f32,
    saturation:      f32,
    grain:           f32,
    ssao_strength:   f32, // 0 = no ambient occlusion for this look
    ssao_radius:     f32, // world metres
    contact_strength: f32, // screen-space contact shadows toward the sun (0 = off)
    contact_length:   f32, // ray length in world metres
    grade:           R3D_Grade,
    bloom_mix:       f32,               // > 0: six-level energy-conserving bloom mixed in at this fraction (replaces the threshold bloom)
    auto_exposure:   R3D_Auto_Exposure, // histogram auto exposure (gl3d_post.odin); zero = fixed exposure
}

R3D_Quality :: enum { Low, Medium, High, Epic } // Epic: High plus screen-space GI (roadmap epic tier)

R3D_Quality_Settings :: struct {
    shadow_res:  int,  // cascade map size (GL3D_Env init)
    shadow_pcf:  f32,  // PCF tap spacing in texels (0 = hard)
    shadow_pcss: f32,  // contact-hardening shadows: tan(sun radius) for the penumbra (0 = plain PCF)
    bloom:       bool,
    grain:       bool,
    fxaa:        bool,
    ssao_samples: i32, // 0 = SSAO off
    ssao_half:    bool, // AO pass at half resolution (bilateral blur + upsample either way)
    volumetric:  bool, // god rays (8 cascade taps per lit pixel)
    contact_steps: i32, // contact-shadow ray steps (0 = off)
    detail_normal: f32, // terrain close-range detail normal strength (0 = off)
    taa:           bool, // temporal AA (replaces FXAA; two full-size HDR history targets)
    ssgi:          bool, // screen-space diffuse GI (gl3d_ssgi.odin; epic)
    texture_res:   int,  // largest texture tier to load (1024 low/medium; 2048 high when the 2k tier is fetched: +6 % frame on medium rides, measured Phase A)
}

// Pick the texture tier to load: the largest available size that fits both
// the quality tier's cap and the GL limit (GL_MAX_TEXTURE_SIZE). Falls back
// to the smallest available tier when nothing fits; 0 when none is available.
r3d_pick_texture_res :: proc "contextless" (want, gl_max: int, available: []int) -> int {
    best, smallest := 0, 0
    for a in available {
        if a <= 0 { continue }
        if smallest == 0 || a < smallest { smallest = a }
        if a <= want && a <= gl_max && a > best { best = a }
    }
    return best > 0 ? best : smallest
}

// Apparent sun radius used for the PCSS penumbra on high: ~0.8 deg (the real
// sun is 0.27 deg; a little wider reads better through the dusk haze).
R3D_PCSS_SUN_TAN :: f32(0.014)

r3d_quality_settings :: proc "contextless" (q: R3D_Quality) -> R3D_Quality_Settings {
    switch q {
    case .Low:    return {shadow_res = 1024, shadow_pcf = 0.0, bloom = false, grain = false, fxaa = true, ssao_samples = 0, volumetric = false, contact_steps = 0, detail_normal = 0, texture_res = 1024}
    case .Medium: return {shadow_res = 2048, shadow_pcf = 1.0, bloom = true, grain = true, fxaa = true, ssao_samples = 10, ssao_half = true, volumetric = true, contact_steps = 8, detail_normal = 0.5, texture_res = 1024}
    case .High:   return {shadow_res = 4096, shadow_pcf = 1.5, shadow_pcss = R3D_PCSS_SUN_TAN, bloom = true, grain = true, fxaa = false, taa = true, ssao_samples = 16, volumetric = true, contact_steps = 12, detail_normal = 0.6, texture_res = 2048}
    case .Epic:   return {shadow_res = 4096, shadow_pcf = 1.5, shadow_pcss = R3D_PCSS_SUN_TAN, bloom = true, grain = true, fxaa = false, taa = true, ssao_samples = 16, volumetric = true, contact_steps = 12, detail_normal = 0.6, ssgi = true, texture_res = 2048}
    }
    return {shadow_res = 2048, shadow_pcf = 1.0, bloom = true, grain = true, fxaa = true, ssao_samples = 10, ssao_half = true, volumetric = true, contact_steps = 8, detail_normal = 0.5, texture_res = 1024}
}

r3d_quality_from_name :: proc(name: string) -> (R3D_Quality, bool) {
    switch name {
    case "low": return .Low, true
    case "medium": return .Medium, true
    case "high": return .High, true
    case "epic": return .Epic, true
    }
    return .Medium, false
}

r3d_grade_neutral :: proc "contextless" () -> R3D_Grade {
    return {gamma = {1, 1, 1}, gain = {1, 1, 1}, shadow_tint = {1, 1, 1}, highlight_tint = {1, 1, 1}}
}

// CPU mirror of the composite grade (display-referred linear in, out).
r3d_grade_apply :: proc "contextless" (g: R3D_Grade, rgb: [3]f32) -> [3]f32 {
    c := rgb
    lum := c.r * 0.299 + c.g * 0.587 + c.b * 0.114
    t := math.clamp(lum + g.split_balance, 0, 1)
    t = t * t * (3 - 2 * t)
    c *= linalg.lerp(g.shadow_tint, g.highlight_tint, [3]f32{t, t, t})
    c = g.gain * (c + g.lift * (1 - c))
    for i in 0 ..< 3 { c[i] = math.pow(max(c[i], 0), 1 / max(g.gamma[i], 1e-3)) }
    return c
}

// Hex sRGB brand colour -> linear (for tints and accents authored as #RRGGBB).
r3d_srgb_hex_to_linear :: proc "contextless" (hex: u32) -> [3]f32 {
    to_lin :: proc "contextless" (v: u32) -> f32 {
        s := f32(v) / 255
        return s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4)
    }
    return {to_lin((hex >> 16) & 0xff), to_lin((hex >> 8) & 0xff), to_lin(hex & 0xff)}
}

// Templar brand palette (sRGB): steel, blood, bone, black.
R3D_TEMPLAR_STEEL :: 0x8F959C
R3D_TEMPLAR_BLOOD :: 0xC1121F
R3D_TEMPLAR_BONE  :: 0xD8D3C8
R3D_TEMPLAR_BLACK :: 0x101014

// Reference daylight: the Godot-matched Templar Valley look (55 deg sun).
r3d_look_clear_day :: proc "contextless" () -> R3D_Look {
    env := r3d_env_default()
    env.sky_zenith = {0.13, 0.27, 0.56}
    env.sky_horizon = {0.62, 0.70, 0.79}
    env.sky_ground = {0.30, 0.30, 0.24}
    env.sky_curve = 0.45
    env.ambient_sky = 0.8
    env.ambient_ground = 0.45
    env.fog_density = 0.0021
    env.fog_falloff = 0.010
    env.fog_base_height = 0
    env.fog_start = 40
    env.fog_max = 0.9
    env.fog_sun_scatter = 0.25
    env.ibl_blend = 0.75
    env.atmo_blend = 1
    env.atmo_intensity = 10
    env.atmo_altitude_km = 0.3
    env.cloud_coverage = 0.5
    env.cloud_density = 1
    env.cloud_base = 900
    env.cloud_thickness = 1000
    env.cloud_wind = {6, 2}
    env.cloud_shadow = 0.55
    env.gi = 1.5
    return {
        name = "clear_day",
        sun_direction = linalg.normalize([3]f32{0.2868, -0.8192, -0.4967}),
        sun_color = {2.05, 1.95, 1.78},
        ambient = {0.02, 0.022, 0.026},
        env = env,
        exposure = 1.4, tonemap = 2, bloom_threshold = 1.6, bloom_strength = 0.12,
        vignette = 0.18, saturation = 1.08, grain = 0,
        grade = r3d_grade_neutral(),
        bloom_mix = 0.04,
        auto_exposure = {enabled = true, key = 0.18, ev_min = 8, ev_max = 17, center = 0.6},
    }
}

// Signature look: low amber sun through cold mist, deep blacks with lifted
// blue shadows, steel highlights, restrained saturation so the crimson and
// bone accents carry the colour.
r3d_look_templar_dusk :: proc "contextless" () -> R3D_Look {
    l := r3d_look_clear_day()
    l.name = "templar_dusk"
    // same azimuth as the reference sun, 21 deg elevation
    l.sun_direction = linalg.normalize([3]f32{0.464, -0.375, -0.803})
    l.sun_color = {2.35, 1.72, 1.20}
    l.ambient = {0.012, 0.014, 0.02}
    e := &l.env
    e.sky_zenith = {0.04, 0.068, 0.14}
    e.sky_horizon = {0.56, 0.50, 0.46}
    e.sky_ground = {0.12, 0.12, 0.13}
    e.sky_curve = 0.55
    e.sun_disc_power = 60
    e.mie_strength = 0.35
    e.mie_g = 0.82
    e.ambient_sky = 0.62
    e.ambient_ground = 0.28
    e.fog_density = 0.0032
    e.fog_falloff = 0.014
    e.fog_start = 22
    e.fog_max = 0.93
    e.fog_sun_scatter = 0.45
    e.fog_sun_power = 7
    e.vol_density = 0.007
    e.atmo_blend = 0.7 // physical gradient under the warm art haze
    e.atmo_intensity = 12
    e.cloud_coverage = 0.4 // fewer, softer cloud shadows: keep the low sun on the valley
    e.cloud_shadow = 0.35
    l.exposure = 1.45 // compensation (auto exposure): about +0.5 EV over middle grey
    l.tonemap = 3    // AgX punchy
    l.bloom_mix = 0.05
    l.auto_exposure = {enabled = true, key = 0.18, ev_min = 7, ev_max = 16, center = 0.6}
    l.bloom_threshold = 1.3
    l.bloom_strength = 0.16
    l.vignette = 0.28
    l.saturation = 0.94
    l.grain = 0.012
    l.ssao_strength = 1.0
    l.ssao_radius = 1.2
    l.contact_strength = 0.55
    l.contact_length = 0.6
    l.grade = {
        lift = {0.004, 0.009, 0.022},
        gamma = {0.98, 1.0, 1.03},
        gain = {1.02, 1.0, 0.98},
        shadow_tint = {0.90, 0.97, 1.10},
        highlight_tint = {1.05, 1.0, 0.93},
        split_balance = -0.05,
    }
    return l
}

// Night: a cold, high moon instead of the sun, a deep blue sky, low ambient;
// meant for torch- and lamp-lit scenes (clustered lights, GL 4.3+).
r3d_look_templar_night :: proc "contextless" () -> R3D_Look {
    l := r3d_look_templar_dusk()
    l.name = "templar_night"
    l.sun_direction = linalg.normalize([3]f32{-0.35, -0.72, 0.6})
    l.sun_color = {0.055, 0.07, 0.11}
    l.ambient = {0.002, 0.0025, 0.004}
    e := &l.env
    e.sky_zenith = {0.002, 0.004, 0.011}
    e.sky_horizon = {0.010, 0.014, 0.026}
    e.sky_ground = {0.003, 0.003, 0.004}
    e.sun_disc_power = 30
    e.mie_strength = 0.08
    e.ambient_sky = 0.6
    e.ambient_ground = 0.2
    e.fog_density = 0.0045
    e.fog_sun_scatter = 0.05
    e.vol_density = 0.006
    e.vol_light = 3
    e.atmo_blend = 0 // moonlit: the art sky (the atmosphere LUTs model the sun)
    e.cloud_coverage = 0
    l.exposure = 1.0
    l.auto_exposure = {enabled = true, key = 0.1, ev_min = 5.5, ev_max = 12, center = 0.7}
    l.bloom_mix = 0.07
    l.grade.shadow_tint = {0.86, 0.95, 1.16}
    l.grade.highlight_tint = {1.06, 1.0, 0.9}
    return l
}

// Rain: overcast and wet. A soft high sun under thick cloud, grey sky, mist,
// darkened glossy ground with puddles and screen-space reflections (high).
r3d_look_templar_rain :: proc "contextless" () -> R3D_Look {
    l := r3d_look_clear_day()
    l.name = "templar_rain"
    l.sun_direction = linalg.normalize([3]f32{0.3, -0.85, -0.4})
    l.sun_color = {0.62, 0.64, 0.68}
    l.ambient = {0.03, 0.032, 0.036}
    e := &l.env
    e.sky_zenith = {0.34, 0.37, 0.41}
    e.sky_horizon = {0.52, 0.54, 0.56}
    e.sky_ground = {0.22, 0.22, 0.21}
    e.mie_strength = 0.08
    e.ambient_sky = 1.25
    e.ambient_ground = 0.5
    e.fog_density = 0.0045
    e.fog_start = 15
    e.fog_sun_scatter = 0.05
    e.atmo_blend = 0.25
    e.cloud_coverage = 0.88
    e.cloud_density = 1.3
    e.cloud_shadow = 0.25
    e.cloud_sun = 0.6
    e.cloud_wind = {9, 3}
    e.ibl_blend = 0.4
    e.ssr = 1
    e.wetness = 0.85
    e.puddles = 0.7
    l.exposure = 1.3
    l.saturation = 0.9
    l.bloom_mix = 0.03
    l.vignette = 0.22
    return l
}

R3D_LOOK_NAMES :: [?]string{"templar_dusk", "clear_day", "templar_night", "templar_rain"}

r3d_look_by_name :: proc(name: string) -> (R3D_Look, bool) {
    switch name {
    case "templar_dusk": return r3d_look_templar_dusk(), true
    case "clear_day": return r3d_look_clear_day(), true
    case "templar_night": return r3d_look_templar_night(), true
    case "templar_rain": return r3d_look_templar_rain(), true
    }
    return r3d_look_templar_dusk(), false
}

// Applies a look plus a quality tier to the renderer and (optionally) the
// outdoor environment. The cascade map size is fixed at gl3d_env_init: pass
// r3d_quality_settings(q).shadow_res there.
gl3d_look_apply :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, look: R3D_Look, quality := R3D_Quality.Medium) {
    q := r3d_quality_settings(quality)
    sun := r.sun
    sun.direction = linalg.normalize(look.sun_direction)
    sun.color = look.sun_color
    sun.enabled = true
    sun.cast_shadows = true
    gl3d_set_sun(r, sun)
    r.ambient = look.ambient
    r.exposure = look.exposure
    r.tonemap = look.tonemap
    r.bloom = q.bloom
    r.bloom_threshold = look.bloom_threshold
    r.bloom_strength = look.bloom_strength
    r.vignette = look.vignette
    r.saturation = look.saturation
    r.grain = q.grain ? look.grain : 0
    r.grade = look.grade
    r.post.bloom_mix = look.bloom_mix
    gl3d_set_auto_exposure(r, look.auto_exposure)
    r.fxaa = q.fxaa
    gl3d_set_taa(r, q.taa)
    r.ssao_strength = look.ssao_strength
    r.ssao_radius = look.ssao_radius
    r.ssao_samples = q.ssao_samples
    r.ssao_half = q.ssao_half
    r.contact_strength = look.contact_strength
    r.contact_length = look.contact_length
    r.contact_steps = q.contact_steps
    if env != nil {
        env.settings = look.env
        env.settings.shadow_pcf = q.shadow_pcf
        env.settings.shadow_pcss = q.shadow_pcss
        if !q.volumetric { env.settings.vol_density = 0; env.settings.cloud_coverage = 0 }
        if quality == .Low || quality == .Medium { env.settings.ssr = 0 } // traces last frame's TAA resolve
        if !q.ssgi { env.settings.gi = 0 }
    }
}
