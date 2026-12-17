package voidengine

// ============================================================================
// wetness3d — deterministic rain wetting and drying for outdoor surfaces.
//
// Surface water and standing water are separate accumulators. Rain fills the
// surface first, then forms puddles above a surface-specific threshold. With
// no rain, puddles drain first; only the time left after they vanish dries the
// surface. Both transitions use their exact crossing time, so one large step
// and many small steps produce the same state (apart from float rounding).
// The renderer-independent state can be applied to R3D_Env_Settings; looks
// which never apply a simulation keep their authored static wetness.
// ============================================================================

import "core:math"

// The shader response and simulation rates associated with a material.
// Default is the original wet-surface look. Pavement also suits sealed stone;
// Dirt is porous earth which darkens into mud and retains water.
R3D_Wet_Surface :: enum u8 {
    Default,
    Pavement,
    Dirt,
}

R3D_Wetness_State :: struct {
    wetness: f32, // surface film: darkening and gloss, 0..1
    puddles: f32, // standing water, 0..rates.puddle_capacity
}

// Rates are state units per second at full rain (wet rates) or while drying.
R3D_Wetness_Rates :: struct {
    wet_up:          f32,
    dry:             f32,
    puddle_wet_up:   f32,
    puddle_dry:      f32,
    puddle_start:    f32, // surface wetness at which rain starts pooling
    puddle_capacity: f32,
}

R3D_Wetness :: struct {
    surfaces:       [R3D_Wet_Surface]R3D_Wetness_State,
    rates:          [R3D_Wet_Surface]R3D_Wetness_Rates,
    rain_intensity: f32, // clamped input from the most recent step, 0..1
}

r3d_wetness_make :: proc "contextless" () -> (w: R3D_Wetness) {
    w.rates[.Default] = {wet_up = 0.16, dry = 0.035, puddle_wet_up = 0.24, puddle_dry = 0.65, puddle_start = 0.30, puddle_capacity = 1}
    w.rates[.Pavement] = {wet_up = 0.20, dry = 0.045, puddle_wet_up = 0.35, puddle_dry = 0.50, puddle_start = 0.18, puddle_capacity = 1}
    // Earth absorbs quickly, but its retained film dries slowly. Its small,
    // short-lived pools never become the broad mirrors formed on pavement.
    w.rates[.Dirt] = {wet_up = 0.22, dry = 0.016, puddle_wet_up = 0.03, puddle_dry = 0.90, puddle_start = 0.68, puddle_capacity = 0.16}
    return
}

// Advance one surface. A zero rain intensity selects drying; any positive
// intensity wets, scaled by intensity. Non-positive dt leaves the state alone.
r3d_wetness_step_surface :: proc "contextless" (s: ^R3D_Wetness_State, rates: R3D_Wetness_Rates, dt, rain_intensity: f32) {
    if dt <= 0 { return }
    rain := math.clamp(rain_intensity, 0, 1)
    capacity := math.clamp(rates.puddle_capacity, 0, 1)
    s.wetness = math.clamp(s.wetness, 0, 1)
    s.puddles = math.clamp(s.puddles, 0, capacity)

    if rain > 0 {
        wet_rate := max(rates.wet_up, 0) * rain
        start := math.clamp(rates.puddle_start, 0, 1)
        // If this step crosses the pooling threshold, only its remainder adds
        // standing water. This avoids dt-dependent early or late puddles.
        wait := f32(0)
        if s.wetness < start {
            if wet_rate <= 0 { return }
            wait = (start - s.wetness) / wet_rate
        }
        pool_dt := max(dt - wait, 0)
        if wet_rate > 0 { s.wetness = min(s.wetness + wet_rate * dt, 1) }
        // A custom surface may hold its film fixed while still collecting rain.
        if pool_dt > 0 && s.wetness >= start {
            s.puddles = min(s.puddles + max(rates.puddle_wet_up, 0) * rain * pool_dt, capacity)
        }
        return
    }

    left := dt
    if s.puddles > 0 {
        puddle_rate := max(rates.puddle_dry, 0)
        if puddle_rate <= 0 { return } // configured standing water never drains
        until_empty := s.puddles / puddle_rate
        used := min(left, until_empty)
        s.puddles = max(s.puddles - puddle_rate * left, 0)
        left -= used
    }
    if left > 0 {
        s.wetness = max(s.wetness - max(rates.dry, 0) * left, 0)
    }
}

// Advance all surface kinds with the same rain input and elapsed seconds.
r3d_wetness_step :: proc "contextless" (w: ^R3D_Wetness, dt, rain_intensity: f32) {
    w.rain_intensity = math.clamp(rain_intensity, 0, 1)
    if dt <= 0 { return }
    for kind in R3D_Wet_Surface {
        r3d_wetness_step_surface(&w.surfaces[kind], w.rates[kind], dt, w.rain_intensity)
    }
}

// Opt a look's environment into simulated wetness. Static presets remain the
// default: games which do not call this keep their fixed wetness and puddles.
r3d_wetness_apply :: proc "contextless" (settings: ^R3D_Env_Settings, w: ^R3D_Wetness) {
    settings.wetness = w.surfaces[.Default].wetness
    settings.puddles = w.surfaces[.Default].puddles
    settings.wetness_surfaces = w.surfaces
    settings.wetness_simulated = true
}
