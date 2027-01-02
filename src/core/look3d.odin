package voidengine

// Look presets: every artist-facing lighting, atmosphere, tonemap and grade
// parameter of a 3D scene as ONE data value (R3D_Look), so a game picks a
// look by name (--look neon_night) instead of scattering constants through
// setup code and shaders. A look is applied with gl3d_look_apply. The engine
// ships looks for any genre (neutral_day is the default; neon_night for
// sci-fi; templar_dusk / templar_night / templar_rain for medieval scenes;
// clear_day is the measured reference) and a game adds its own with
// r3d_look_register. Each look also names two accent colours and a practical
// light strength (lamps, signs, torches) so scene content can follow it.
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
    accent:          [2][3]f32,         // the look's two accent colours, linear (practical lights, emissives, UI tints)
    accent_light:    f32,               // suggested practical-light strength for scene lamps (0 = lamps off in this look)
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
    parallax:      f32, // parallax occlusion on models (GL3D_Pbr.parallax, 0 = off)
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
    case .High:   return {shadow_res = 4096, shadow_pcf = 1.5, shadow_pcss = R3D_PCSS_SUN_TAN, bloom = true, grain = true, fxaa = false, taa = true, ssao_samples = 16, volumetric = true, contact_steps = 12, detail_normal = 0.6, texture_res = 2048, parallax = 1}
    case .Epic:   return {shadow_res = 4096, shadow_pcf = 1.5, shadow_pcss = R3D_PCSS_SUN_TAN, bloom = true, grain = true, fxaa = false, taa = true, ssao_samples = 16, volumetric = true, contact_steps = 12, detail_normal = 0.6, ssgi = true, texture_res = 2048, parallax = 1}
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

// Void Mercs palette (sRGB): neon cyan and magenta over matte black.
R3D_NEON_CYAN    :: 0x00E5FF
R3D_NEON_MAGENTA :: 0xFF2BD6
R3D_NEON_BLACK   :: 0x0B0B10

// The default look when a game names none (and the fallback of r3d_look_by_name).
R3D_LOOK_DEFAULT :: "neutral_day"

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
        accent = {{1.0, 0.86, 0.66}, {0.62, 0.74, 1.0}},
    }
}

// Neutral daylight for any genre: a 45 deg sun of near-white light, a clean
// blue sky with light cloud, true colours (neutral grade, no saturation push),
// soft ambient occlusion and contact shadows, a light vignette.
r3d_look_neutral_day :: proc "contextless" () -> R3D_Look {
    l := r3d_look_clear_day()
    l.name = "neutral_day"
    l.sun_direction = linalg.normalize([3]f32{0.38, -0.71, -0.59})
    l.sun_color = {2.1, 2.03, 1.92}
    l.ambient = {0.02, 0.021, 0.024}
    e := &l.env
    e.sky_zenith = {0.15, 0.29, 0.56}
    e.sky_horizon = {0.64, 0.70, 0.77}
    e.sky_ground = {0.28, 0.28, 0.26}
    e.fog_density = 0.0016
    e.fog_start = 45
    e.fog_sun_scatter = 0.2
    e.cloud_coverage = 0.35
    e.cloud_shadow = 0.4
    l.exposure = 1.45 // 1.1 left shaded walls and faces too dark (examples/art_lab)
    l.tonemap = 3 // AgX punchy: true colours with contrast (AgX base reads flat on plain materials)
    l.saturation = 1.0
    l.vignette = 0.1
    l.ssao_strength = 0.8
    l.ssao_radius = 1.0
    l.contact_strength = 0.4
    l.contact_length = 0.5
    l.grade = r3d_grade_neutral()
    l.accent = {{1.0, 0.9, 0.75}, {0.7, 0.8, 1.0}}
    l.accent_light = 0
    return l
}

// Neon night for sci-fi and cities (the Void Mercs palette): a matte black
// sky with a magenta glow at the horizon, a faint cold key from above, dense
// low haze that scatters the scene's lights, wet reflective ground (SSR on
// high), strong bloom, teal shadows and magenta highlights. The light comes
// from the scene: lamps and signs in the accent colours (cyan, magenta).
r3d_look_neon_night :: proc "contextless" () -> R3D_Look {
    l := r3d_look_neutral_day()
    l.name = "neon_night"
    l.sun_direction = linalg.normalize([3]f32{0.25, -0.9, 0.35})
    l.sun_color = {0.05, 0.085, 0.12}
    l.ambient = {0.003, 0.003, 0.005}
    e := &l.env
    e.sky_zenith = {0.003, 0.002, 0.007}
    e.sky_horizon = {0.045, 0.010, 0.055}
    e.sky_ground = {0.004, 0.004, 0.006}
    e.sky_curve = 0.35
    e.sun_disc_power = 0
    e.mie_strength = 0.05
    e.ambient_sky = 0.35
    e.ambient_ground = 0.1
    e.fog_density = 0.005
    e.fog_falloff = 0.03
    e.fog_start = 8
    e.fog_max = 0.9
    e.fog_sun_scatter = 0.02
    e.vol_density = 0.006
    e.vol_light = 1.2
    e.atmo_blend = 0
    e.cloud_coverage = 0
    e.ibl_blend = 0.2
    e.ssr = 1
    e.wetness = 0.6
    e.puddles = 0.35
    e.gi = 1
    l.exposure = 0.9
    l.tonemap = 1 // ACES keeps the neon saturated where AgX would bleach it
    l.auto_exposure = {} // fixed: a night lit by signs must stay dark between them
    l.bloom_mix = 0.12
    l.bloom_threshold = 1.0
    l.bloom_strength = 0.22
    l.saturation = 1.12
    l.vignette = 0.3
    l.grain = 0.005
    l.ssao_strength = 1.0
    l.ssao_radius = 1.0
    l.contact_strength = 0.3
    l.grade = {
        lift = {0.0, 0.001, 0.003},
        gamma = {1, 1, 1},
        gain = {1, 1, 1},
        shadow_tint = {0.9, 1.0, 1.1},      // teal shadows
        highlight_tint = {1.1, 0.94, 1.06}, // magenta highlights
        split_balance = 0,
    }
    l.accent = {r3d_srgb_hex_to_linear(R3D_NEON_CYAN), r3d_srgb_hex_to_linear(R3D_NEON_MAGENTA)}
    l.accent_light = 9
    return l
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
    l.accent = {{1.0, 0.55, 0.2}, r3d_srgb_hex_to_linear(R3D_TEMPLAR_STEEL)} // candle amber, steel
    l.accent_light = 2.5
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
    l.accent_light = 4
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

// The looks the engine ships (r3d_look_names adds the registered ones).
R3D_LOOK_NAMES :: [?]string{"neutral_day", "neon_night", "templar_dusk", "templar_night", "templar_rain", "clear_day"}

// A look by name: registered looks first (a game can override a built-in),
// then the built-ins. Unknown names return the default look and false.
r3d_look_by_name :: proc(name: string) -> (R3D_Look, bool) {
    for i in 0 ..< r3d_look_registry.count {
        if r3d_look_registry.looks[i].name == name { return r3d_look_registry.looks[i], true }
    }
    switch name {
    case "templar_dusk": return r3d_look_templar_dusk(), true
    case "clear_day": return r3d_look_clear_day(), true
    case "templar_night": return r3d_look_templar_night(), true
    case "templar_rain": return r3d_look_templar_rain(), true
    case "neutral_day": return r3d_look_neutral_day(), true
    case "neon_night": return r3d_look_neon_night(), true
    }
    return r3d_look_neutral_day(), false
}

R3D_LOOK_MAX_REGISTERED :: 32

@(private="file")
r3d_look_registry: struct {
    looks: [R3D_LOOK_MAX_REGISTERED]R3D_Look,
    count: int,
}

// Adds a game's own look (or replaces one with the same name), so
// r3d_look_by_name and --look style switches find it. The name string must
// outlive the registration (a literal or a long-lived string). False when the
// name is empty or the registry is full.
r3d_look_register :: proc(look: R3D_Look) -> bool {
    if len(look.name) == 0 { return false }
    reg := &r3d_look_registry
    for i in 0 ..< reg.count {
        if reg.looks[i].name == look.name { reg.looks[i] = look; return true }
    }
    if reg.count >= R3D_LOOK_MAX_REGISTERED { return false }
    reg.looks[reg.count] = look
    reg.count += 1
    return true
}

// Removes every registered look (tests, tools).
r3d_look_registry_clear :: proc() { r3d_look_registry.count = 0 }

// Every look name: the built-ins, then registered ones not shadowing a built-in.
r3d_look_names :: proc(allocator := context.temp_allocator) -> []string {
    out := make([dynamic]string, 0, len(R3D_LOOK_NAMES) + r3d_look_registry.count, allocator)
    builtins := R3D_LOOK_NAMES
    for n in builtins { append(&out, n) }
    outer: for i in 0 ..< r3d_look_registry.count {
        n := r3d_look_registry.looks[i].name
        for b in builtins { if b == n { continue outer } }
        append(&out, n)
    }
    return out[:]
}

// The look's environment at a quality tier: what the tier cannot afford is off.
// Shared by gl3d_look_apply and vk3d_world_look_apply.
r3d_look_env :: proc(look: R3D_Look, quality: R3D_Quality) -> R3D_Env_Settings {
    q := r3d_quality_settings(quality)
    s := look.env
    s.shadow_pcf = q.shadow_pcf
    s.shadow_pcss = q.shadow_pcss
    if !q.volumetric { s.vol_density = 0; s.cloud_coverage = 0 }
    if quality == .Low || quality == .Medium { s.ssr = 0 } // traces last frame's TAA resolve
    if !q.ssgi { s.gi = 0 }
    return s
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
        env.settings = r3d_look_env(look, quality)
    }
}
