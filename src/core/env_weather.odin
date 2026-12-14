package voidengine

// ============================================================================
// env_weather: a weather state machine (genre Phase 5, ENV).
//
//   states   Clear, Cloudy, Rain, Storm, Snow, Fog. Each has a look
//            (WEATHER_LOOKS: cloud cover, fog, rain, snow, wind, dimming,
//            lightning) and a typical length.
//   machine  Env_Weather advances in game hours (env_weather_step): when a
//            state's time is up the next is drawn from season-weighted
//            transitions (ENV_WEATHER_ODDS; snow only in winter, rain turns
//            to snow in winter and back after), then blended over fade hours
//            with a smoothstep. The blended Weather_Mix drives the sky
//            (env_look_apply), 2D tints (env_ambient_2d), precipitation and
//            the audio beds. Ground wetness rises in rain and dries in sun;
//            snow cover builds in snow and melts above freezing.
//            Deterministic per seed: the same seed and steps give the same
//            weather (lightning flashes use their own stream).
//   precip   Env_Precip_2D: rain streaks and snowflakes over a 2D view with
//            wind, plus the lightning flash. Env_Precip_3D: the engine's
//            rain and snow particle emitters (r3d_particles.odin) kept round
//            the camera at the weather's strength.
//   audio    Env_Audio_Beds: generated rain and wind loops on the Ambience
//            bus of an Audio_Mixer whose volumes follow the mix.
// docs/ENVIRONMENT.md.
// ============================================================================

import "core:math"
import "core:math/linalg"
import SDL "vendor:sdl2"

Weather :: enum u8 { Clear, Cloudy, Rain, Storm, Snow, Fog }
WEATHER_NAMES := [Weather]string{.Clear = "Clear", .Cloudy = "Cloudy", .Rain = "Rain", .Storm = "Storm", .Snow = "Snow", .Fog = "Fog"}

// What a weather looks like (all 0..1), and how long it tends to last.
Weather_Look :: struct {
    cloud, fog, rain, snow, wind, dim, lightning: f32,
    hours: [2]f32, // how long it holds, game hours
}

WEATHER_LOOKS := [Weather]Weather_Look{
    .Clear  = {cloud = 0.12, wind = 0.15, hours = {10, 30}},
    .Cloudy = {cloud = 0.7, wind = 0.35, dim = 0.15, hours = {6, 18}},
    .Rain   = {cloud = 0.92, fog = 0.15, rain = 0.75, wind = 0.45, dim = 0.35, hours = {3, 10}},
    .Storm  = {cloud = 1, fog = 0.2, rain = 1, wind = 0.95, dim = 0.55, lightning = 1, hours = {2, 5}},
    .Snow   = {cloud = 0.88, fog = 0.25, snow = 0.85, wind = 0.3, dim = 0.25, hours = {4, 14}},
    .Fog    = {cloud = 0.5, fog = 1, wind = 0.05, dim = 0.2, hours = {3, 8}},
}

// Odds of the next weather from the current one, per season (rows sum to
// anything; zero = never). Snow appears in winter only.
ENV_WEATHER_ODDS := [Season][Weather][Weather]f32{
    .Spring = {
        .Clear = #partial [Weather]f32{.Clear = 2, .Cloudy = 4, .Fog = 1}, .Cloudy = #partial [Weather]f32{.Clear = 3, .Rain = 4, .Storm = 0.5},
        .Rain = #partial [Weather]f32{.Cloudy = 3, .Clear = 2, .Storm = 0.5}, .Storm = #partial [Weather]f32{.Rain = 3, .Cloudy = 2},
        .Snow = #partial [Weather]f32{.Cloudy = 1}, .Fog = #partial [Weather]f32{.Clear = 3, .Cloudy = 1},
    },
    .Summer = {
        .Clear = #partial [Weather]f32{.Clear = 4, .Cloudy = 3}, .Cloudy = #partial [Weather]f32{.Clear = 4, .Rain = 2, .Storm = 1.5},
        .Rain = #partial [Weather]f32{.Clear = 3, .Cloudy = 2}, .Storm = #partial [Weather]f32{.Clear = 2, .Cloudy = 2, .Rain = 1},
        .Snow = #partial [Weather]f32{.Cloudy = 1}, .Fog = #partial [Weather]f32{.Clear = 1},
    },
    .Autumn = {
        .Clear = #partial [Weather]f32{.Clear = 1, .Cloudy = 4, .Fog = 2}, .Cloudy = #partial [Weather]f32{.Clear = 2, .Rain = 4, .Fog = 1, .Storm = 0.8},
        .Rain = #partial [Weather]f32{.Cloudy = 3, .Rain = 1, .Storm = 0.8}, .Storm = #partial [Weather]f32{.Rain = 3, .Cloudy = 2},
        .Snow = #partial [Weather]f32{.Cloudy = 1}, .Fog = #partial [Weather]f32{.Clear = 2, .Cloudy = 2},
    },
    .Winter = {
        .Clear = #partial [Weather]f32{.Clear = 2, .Cloudy = 4, .Fog = 1}, .Cloudy = #partial [Weather]f32{.Clear = 2, .Snow = 4, .Rain = 0.5},
        .Rain = #partial [Weather]f32{.Cloudy = 3, .Snow = 1}, .Storm = #partial [Weather]f32{.Cloudy = 3},
        .Snow = #partial [Weather]f32{.Cloudy = 3, .Snow = 1, .Clear = 1}, .Fog = #partial [Weather]f32{.Clear = 2, .Cloudy = 2},
    },
}

// The blended state that drives everything (0..1 unless noted).
Weather_Mix :: struct {
    cloud, fog, rain, snow, wind, dim, lightning: f32,
    wind_dir: f32, // radians on the ground plane (x, z)
    wetness:  f32, // ground wetness (env_look_apply's wet surfaces)
    snow_cover: f32,
    flash:    f32, // lightning flash now
    weight:   f32, // how much the weather overrides a base look's own clouds (1 once stepped)
}

Env_Weather :: struct {
    rng:      Rng, // the machine's draws (deterministic per seed)
    fx:       Rng, // lightning timing (visual only)
    cur, next: Weather,
    blend:    f32, // 0 -> 1: from cur to next (1 = settled on cur)
    fade_h:   f32, // hours a change takes
    hold_h:   f32, // hours left in cur
    wind_dir: f32,
    wetness, snow_cover: f32,
    flash, flash_wait: f32,
    rain_h:   f32, // hours of rain since env_weather_take_rain
    mix:      Weather_Mix,
}

env_weather_make :: proc "contextless" (seed: u64, start := Weather.Clear) -> (w: Env_Weather) {
    w.rng = rng_sub(seed, 0x57EA)
    w.fx = rng_sub(seed, 0xF1A5)
    w.cur, w.next = start, start
    w.blend = 1
    w.fade_h = 1.5
    look := WEATHER_LOOKS[start]
    w.hold_h = rng_range_f(&w.rng, look.hours[0], look.hours[1])
    w.wind_dir = rng_range_f(&w.rng, 0, 2 * math.PI)
    w.flash_wait = 2
    env_weather_mix_update(&w)
    return
}

// Change to a weather over fade hours (0 = at once), holding it for hold
// hours (0 = its usual length).
env_weather_force :: proc "contextless" (w: ^Env_Weather, to: Weather, fade_h: f32 = 1.5, hold_h: f32 = 0) {
    if fade_h <= 0 {
        w.cur, w.next, w.blend = to, to, 1
    } else {
        if w.blend < 1 { w.cur = w.blend < 0.5 ? w.cur : w.next } // a change under way: settle it
        w.next, w.blend, w.fade_h = to, 0, fade_h
    }
    look := WEATHER_LOOKS[to]
    w.hold_h = hold_h > 0 ? hold_h : rng_range_f(&w.rng, look.hours[0], look.hours[1])
    env_weather_mix_update(w)
}

// Rain falls in winter as snow and snow in the other seasons as rain.
env_weather_for_season :: proc "contextless" (x: Weather, s: Season) -> Weather {
    if s == .Winter && x == .Rain { return .Snow }
    if s == .Winter && x == .Storm { return .Snow }
    if s != .Winter && x == .Snow { return .Rain }
    return x
}

// Advance by game hours in a season.
env_weather_step :: proc "contextless" (w: ^Env_Weather, hours: f32, season: Season) {
    if hours <= 0 { return }
    left := hours
    for left > 0 {
        h := min(left, 0.25) // quarter-hour steps: wetness and blends see the same path for any step size
        left -= h
        if w.blend < 1 {
            w.blend = min(w.blend + h / max(w.fade_h, 0.01), 1)
            if w.blend >= 1 { w.cur = w.next }
        } else {
            w.hold_h -= h
            if w.hold_h <= 0 {
                odds := ENV_WEATHER_ODDS[season][w.cur]
                weights: [len(Weather)]f32
                for x in Weather { weights[int(x)] = odds[x] }
                nx := Weather(rng_pick_weighted(&w.rng, weights[:]))
                nx = env_weather_for_season(nx, season)
                w.fade_h = rng_range_f(&w.rng, 0.75, 2.5)
                look := WEATHER_LOOKS[nx]
                w.hold_h = rng_range_f(&w.rng, look.hours[0], look.hours[1])
                w.wind_dir += rng_range_f(&w.rng, -0.6, 0.6)
                if nx != w.cur { w.next, w.blend = nx, 0 } else { w.next = nx }
            }
        }
        // the cur state in winter: rain that set in in autumn turns to snow
        if w.blend >= 1 && env_weather_for_season(w.cur, season) != w.cur {
            w.next, w.blend, w.fade_h = env_weather_for_season(w.cur, season), 0, 1
        }
        env_weather_mix_update(w)
        m := w.mix
        w.wetness = math.clamp(w.wetness + h * (0.9 * m.rain - 0.06 * (1 - 0.7 * m.cloud) - 0.01), 0, 1)
        freezing := season == .Winter
        w.snow_cover = math.clamp(w.snow_cover + h * (0.25 * m.snow - (freezing ? 0.01 : 0.12) - 0.1 * m.rain), 0, 1)
        if m.rain > 0.3 { w.rain_h += h }
        env_weather_mix_update(w)
    }
}

// Hours of rain since the last call (a farm waters its crops from this).
env_weather_take_rain :: proc "contextless" (w: ^Env_Weather) -> f32 {
    r := w.rain_h
    w.rain_h = 0
    return r
}

// Lightning flashes, in real seconds (visual only; its own random stream).
env_weather_tick_fx :: proc "contextless" (w: ^Env_Weather, dt: f32) {
    w.flash = max(w.flash - dt * 3.5, 0)
    if w.mix.lightning > 0.5 {
        w.flash_wait -= dt
        if w.flash_wait <= 0 {
            w.flash = 1
            w.flash_wait = rng_range_f(&w.fx, 1.5, 7) / w.mix.lightning
        }
    }
    w.mix.flash = w.flash
}

env_weather_mix_update :: proc "contextless" (w: ^Env_Weather) {
    a, b := WEATHER_LOOKS[w.cur], WEATHER_LOOKS[w.next]
    t := math.smoothstep(f32(0), f32(1), w.blend)
    if w.blend >= 1 { b = a; t = 0 }
    m := &w.mix
    m.cloud = math.lerp(a.cloud, b.cloud, t)
    m.fog = math.lerp(a.fog, b.fog, t)
    m.rain = math.lerp(a.rain, b.rain, t)
    m.snow = math.lerp(a.snow, b.snow, t)
    m.wind = math.lerp(a.wind, b.wind, t)
    m.dim = math.lerp(a.dim, b.dim, t)
    m.lightning = math.lerp(a.lightning, b.lightning, t)
    m.wind_dir = w.wind_dir
    m.wetness = w.wetness
    m.snow_cover = w.snow_cover
    m.flash = w.flash
    m.weight = 1
}

// The dominant weather now (the target once a change is past half way).
env_weather_now :: proc "contextless" (w: ^Env_Weather) -> Weather {
    return w.blend < 0.5 ? w.cur : w.next
}

// ---------------------------------------------------------------- 2D precipitation

Env_Drop :: struct { pos, vel: [2]f32, size: f32 }

Env_Precip_2D :: struct {
    drops: [dynamic]Env_Drop,
    rng:   Rng,
    max:   int,
    w, h:  f32,
}

env_precip_2d_make :: proc(seed: u64, max_drops := 900, allocator := context.allocator) -> Env_Precip_2D {
    return {drops = make([dynamic]Env_Drop, 0, max_drops, allocator), rng = rng_sub(seed, 0x2D2D), max = max_drops}
}

env_precip_2d_destroy :: proc(p: ^Env_Precip_2D) { delete(p.drops); p.drops = nil }

// Keep the drops over a w x h view (screen pixels) at the mix's strength.
env_precip_2d_step :: proc(p: ^Env_Precip_2D, m: Weather_Mix, w, h: f32, dt: f32) {
    p.w, p.h = w, h
    amount := max(m.rain, m.snow)
    snow := m.snow > m.rain
    want := int(f32(p.max) * math.clamp(amount, 0, 1))
    wind := math.cos(m.wind_dir) * (30 + 220 * m.wind)
    spawn :: proc(p: ^Env_Precip_2D, snow: bool, wind: f32, anywhere: bool) -> Env_Drop {
        d: Env_Drop
        d.pos = {rng_range_f(&p.rng, -0.2 * p.w, 1.2 * p.w), anywhere ? rng_range_f(&p.rng, 0, p.h) : rng_range_f(&p.rng, -40, -4)}
        if snow {
            d.vel = {wind * 0.4 + rng_range_f(&p.rng, -20, 20), rng_range_f(&p.rng, 40, 90)}
            d.size = rng_range_f(&p.rng, 1.5, 3.5)
        } else {
            d.vel = {wind, rng_range_f(&p.rng, 700, 950)}
            d.size = rng_range_f(&p.rng, 0.6, 1)
        }
        return d
    }
    // too many: drop the extra; too few: fill (anywhere when starting from none)
    for len(p.drops) > want { pop(&p.drops) }
    fresh := len(p.drops) == 0
    for len(p.drops) < want { append(&p.drops, spawn(p, snow, wind, fresh)) }
    t := f32(0)
    for &d in p.drops {
        if snow { d.pos.x += math.sin(d.pos.y * 0.03 + t) * 0.6 }
        d.pos += d.vel * dt
        t += 0.7
        if d.pos.y > p.h + 10 || d.pos.x < -0.3 * p.w || d.pos.x > 1.3 * p.w { d = spawn(p, snow, wind, false) }
    }
}

// Draw the drops (rain streaks, snowflakes) and the lightning flash.
env_precip_2d_draw :: proc(p: ^Env_Precip_2D, ren: ^SDL.Renderer, m: Weather_Mix) {
    SDL.SetRenderDrawBlendMode(ren, .BLEND)
    snow := m.snow > m.rain
    if snow {
        for d in p.drops {
            SDL.SetRenderDrawColor(ren, 245, 248, 255, u8(150 + 60 * (d.size - 1.5) / 2))
            r := SDL.FRect{d.pos.x - d.size / 2, d.pos.y - d.size / 2, d.size, d.size}
            SDL.RenderFillRectF(ren, &r)
        }
    } else {
        SDL.SetRenderDrawColor(ren, 170, 190, 225, 120)
        for d in p.drops {
            tail := d.vel * (0.018 * d.size)
            SDL.RenderDrawLineF(ren, d.pos.x, d.pos.y, d.pos.x - tail.x, d.pos.y - tail.y)
        }
    }
    if m.flash > 0.01 {
        SDL.SetRenderDrawColor(ren, 235, 240, 255, u8(math.clamp(m.flash, 0, 1) * 150))
        SDL.RenderFillRect(ren, nil)
    }
}

// ---------------------------------------------------------------- 3D precipitation

Env_Precip_3D :: struct {
    rain, snow: R3D_Emitter,
}

env_precip_3d_make :: proc(seed: u64, allocator := context.allocator) -> Env_Precip_3D {
    return {
        rain = r3d_emitter_make(r3d_particles_rain(), {}, rng_seed_derive(seed, 0x3DA1), allocator),
        snow = r3d_emitter_make(r3d_particles_snow(), {}, rng_seed_derive(seed, 0x3D5E), allocator),
    }
}

env_precip_3d_destroy :: proc(p: ^Env_Precip_3D) {
    r3d_emitter_destroy(&p.rain)
    r3d_emitter_destroy(&p.snow)
}

// Keep the emitters above the camera at the mix's strength; ground_y ends
// the drops. Submit p.rain and p.snow to the renderer after (gl3d_particles_submit).
env_precip_3d_update :: proc(p: ^Env_Precip_3D, m: Weather_Mix, camera: [3]f32, ground_y: f32, dt: f32) {
    wind := [2]f32{math.cos(m.wind_dir), math.sin(m.wind_dir)} * m.wind
    base_r, base_s := r3d_particles_rain(), r3d_particles_snow()
    p.rain.def.rate = base_r.rate * m.rain
    p.rain.on = m.rain > 0.02
    p.rain.def.direction = linalg.normalize([3]f32{wind.x * 0.35, -1, wind.y * 0.35})
    p.rain.def.floor = ground_y
    p.rain.pos = camera + {0, 9, 0}
    p.snow.def.rate = base_s.rate * 2 * m.snow
    p.snow.on = m.snow > 0.02
    p.snow.def.direction = linalg.normalize([3]f32{wind.x * 0.6, -1, wind.y * 0.6})
    p.snow.def.floor = ground_y
    p.snow.pos = camera + {0, 6, 0}
    r3d_emitter_step(&p.rain, dt)
    r3d_emitter_step(&p.snow, dt)
}

// ---------------------------------------------------------------- audio beds

Env_Audio_Beds :: struct {
    rain, wind: i32, // mixer channels (-1: not playing)
    rain_gain, wind_gain: f32,
    ready: bool,
}

ENV_BED_RATE :: 22050

// A seamless noise loop: rain (bright crackle over hiss) or wind (low,
// slowly swelling rumble). Peaks near gain.
env_bed_samples :: proc(wind: bool, seed: u64, seconds: f32 = 3, gain: f32 = 0.35, allocator := context.allocator) -> []i16 {
    n := int(seconds * ENV_BED_RATE)
    fade := ENV_BED_RATE / 4
    raw := make([]f32, n + fade, context.temp_allocator)
    r := rng_make(seed)
    lp, lp2, prev := f32(0), f32(0), f32(0)
    for i in 0 ..< len(raw) {
        x := rng_range_f(&r, -1, 1)
        if wind {
            lp += (x - lp) * 0.02
            lp2 += (lp - lp2) * 0.05
            swell := 0.65 + 0.35 * math.sin(2 * math.PI * f32(i) / f32(n) * 2)
            raw[i] = lp2 * 9 * swell
        } else {
            hp := x - prev // brighter hiss
            prev = x
            v := hp * 0.25
            if rng_chance(&r, 0.004) { v += rng_range_f(&r, -1, 1) } // drops
            lp += (v - lp) * 0.5
            raw[i] = lp
        }
    }
    // crossfade the tail into the head so the loop has no seam
    for i in 0 ..< fade {
        t := f32(i) / f32(fade)
        raw[i] = raw[i] * t + raw[n + i] * (1 - t)
    }
    peak := f32(1e-6)
    for i in 0 ..< n { peak = max(peak, abs(raw[i])) }
    out := make([]i16, n, allocator)
    for i in 0 ..< n { out[i] = i16(math.clamp(raw[i] / peak * gain, -1, 1) * 32767) }
    return out
}

// Register the loops and start them silent on the Ambience bus.
env_audio_beds_start :: proc(audio: ^AudioEngine, m: ^Audio_Mixer, seed: u64 = 1) -> (b: Env_Audio_Beds) {
    b.rain, b.wind = -1, -1
    if audio == nil || !audio.initialized { return }
    rain := env_bed_samples(false, rng_seed_derive(seed, 1), allocator = context.temp_allocator)
    wind := env_bed_samples(true, rng_seed_derive(seed, 2), allocator = context.temp_allocator)
    if !audio_register_pcm(audio, "env_rain", rain, ENV_BED_RATE) || !audio_register_pcm(audio, "env_wind", wind, ENV_BED_RATE) { return }
    b.rain = audio_mixer_play(audio, m, "env_rain", .Ambience, 0, -1)
    b.wind = audio_mixer_play(audio, m, "env_wind", .Ambience, 0, -1)
    b.ready = true
    return
}

// The beds' levels for a mix (0..1): what env_audio_beds_update fades to.
env_audio_bed_levels :: proc "contextless" (m: Weather_Mix, indoors: f32 = 0) -> (rain, wind: f32) {
    rain = math.clamp(0.75 * m.rain + 0.15 * m.lightning, 0, 1) * (1 - 0.6 * indoors)
    wind = math.clamp(0.15 + 0.7 * m.wind, 0, 1) * (1 - 0.8 * indoors)
    return
}

// Fade the beds towards the mix's levels (call every frame, then audio_mixer_apply).
env_audio_beds_update :: proc(b: ^Env_Audio_Beds, m: ^Audio_Mixer, mix: Weather_Mix, dt: f32, indoors: f32 = 0) {
    rain, wind := env_audio_bed_levels(mix, indoors)
    k := math.clamp(dt * 1.5, 0, 1)
    b.rain_gain += (rain - b.rain_gain) * k
    b.wind_gain += (wind - b.wind_gain) * k
    if !b.ready { return }
    if b.rain >= 0 && int(b.rain) < len(m.channels) { m.channels[b.rain].gain = b.rain_gain }
    if b.wind >= 0 && int(b.wind) < len(m.channels) { m.channels[b.wind].gain = b.wind_gain }
}

// ---------------------------------------------------------------- one bundle

// The clock, the weather and the sky they make, stepped together.
Env_State :: struct {
    clock:   Env_Clock,
    weather: Env_Weather,
    params:  Env_Sky_Params,
    sky:     Env_Sky,
}

env_state_make :: proc "contextless" (seed: u64, hour: f32 = 8, scale: f32 = 1.0 / 60, days_per_season := 28, start := Weather.Clear, params := ENV_SKY_DEFAULT) -> (e: Env_State) {
    e.clock = env_clock_make(hour, scale, days_per_season)
    e.weather = env_weather_make(seed, start)
    e.params = params
    e.sky = env_sky(e.clock, params)
    return
}

// Advance by dt real seconds: the clock by its scale, the weather by the same
// game hours in the current season, lightning by dt. Returns days rolled.
env_state_step :: proc "contextless" (e: ^Env_State, dt: f32) -> int {
    before := e.clock.hour
    days := env_clock_step(&e.clock, dt)
    hours := f32(days) * 24 + e.clock.hour - before
    env_weather_step(&e.weather, hours, env_date(e.clock).season)
    env_weather_tick_fx(&e.weather, dt)
    e.sky = env_sky(e.clock, e.params)
    return days
}

// Jump by game hours (sleeping, a cut); the weather runs through them.
env_state_advance :: proc "contextless" (e: ^Env_State, hours: f32) -> int {
    days := env_clock_advance(&e.clock, hours)
    env_weather_step(&e.weather, hours, env_date(e.clock).season)
    e.sky = env_sky(e.clock, e.params)
    return days
}
