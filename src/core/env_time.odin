package voidengine

// ============================================================================
// env_time: time of day, calendar and the sky they give (genre Phase 5, ENV).
//
//   clock    Env_Clock: absolute day and hour, a time scale (game hours per
//            real second) and pause. env_clock_step advances it and reports
//            the days that rolled over; env_clock_set / env_clock_sleep jump.
//   calendar env_date: year, season (Spring, Summer, Autumn, Winter), day of
//            the season, day of the year, hour and minute. Seasons have
//            days_per_season days; the year starts on the spring equinox.
//   sun/moon env_sun_dir: the direction to the sun from the hour, the day of
//            the year, the latitude and the axial tilt (declination and hour
//            angle; world +x east, -z north, +y up). The moon runs a 29.5 day
//            cycle behind the sun; its phase sets its light.
//   sky      env_sky: one Env_Sky from the clock: sun and moon directions and
//            elevations, daylight 0..1, the dominant light's direction and
//            colour, sky zenith / horizon / ground colours, ambient, star
//            fade, a 2D ambient tint; all from curves keyed on the sun's
//            elevation (ENV_SKY_KEYS, night through twilight to noon).
//   drive    env_look_apply: a base R3D_Look (clear_day, neutral_day, a
//            game's own) with the sky and a weather mix (env_weather.odin)
//            laid over it: sun direction and colour, sky colours, the
//            physically based sky faded out at night, sun disc, ambient,
//            exposure, cloud cover, fog, wind, wet surfaces. Backend-neutral
//            data: gl3d_look_apply takes the result.
//            env_ambient_2d: the light2d ambient / post2d tint for a 2D game.
// Pure functions of the clock and the weather state, so a seeded game is
// deterministic. docs/ENVIRONMENT.md.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"

Season :: enum u8 { Spring, Summer, Autumn, Winter }
SEASON_NAMES := [Season]string{.Spring = "Spring", .Summer = "Summer", .Autumn = "Autumn", .Winter = "Winter"}

ENV_MOON_DAYS :: f32(29.5)

Env_Clock :: struct {
    day:             int, // absolute day, 0 = the first day of the first spring
    hour:            f32, // 0 <= hour < 24
    scale:           f32, // game hours per real second (1/60: an hour a minute)
    paused:          bool,
    days_per_season: int, // 0 -> 28
}

Env_Date :: struct {
    year:          int, // from 0
    season:        Season,
    day_of_season: int, // from 0
    day_of_year:   int, // from 0
    hour, minute:  int,
}

env_clock_make :: proc "contextless" (hour: f32 = 8, scale: f32 = 1.0 / 60, days_per_season := 28, day := 0) -> Env_Clock {
    return {day = day, hour = hour, scale = scale, days_per_season = days_per_season}
}

env_days_per_season :: proc "contextless" (c: Env_Clock) -> int { return c.days_per_season > 0 ? c.days_per_season : 28 }
env_days_per_year :: proc "contextless" (c: Env_Clock) -> int { return env_days_per_season(c) * 4 }

// Advance by dt real seconds (times the scale; nothing while paused).
// Returns the days that rolled over.
env_clock_step :: proc "contextless" (c: ^Env_Clock, dt: f32) -> int {
    if c.paused { return 0 }
    return env_clock_advance(c, dt * c.scale)
}

// Advance by game hours (ignores pause and scale). Returns days rolled.
env_clock_advance :: proc "contextless" (c: ^Env_Clock, hours: f32) -> int {
    if hours <= 0 { return 0 }
    h := c.hour + hours
    days := int(math.floor(h / 24))
    c.hour = h - f32(days) * 24
    if c.hour >= 24 { c.hour = 0; days += 1 } // float edge
    c.day += days
    return days
}

// Jump to an hour: later today, or tomorrow when it has passed (sleeping
// to the morning). Returns days rolled (0 or 1).
env_clock_sleep :: proc "contextless" (c: ^Env_Clock, wake_hour: f32) -> int {
    d := wake_hour - c.hour
    if d <= 0 { d += 24 }
    return env_clock_advance(c, d)
}

env_clock_set :: proc "contextless" (c: ^Env_Clock, day: int, hour: f32) {
    c.day = max(day, 0)
    c.hour = math.clamp(hour, 0, 23.999)
}

env_date :: proc "contextless" (c: Env_Clock) -> (d: Env_Date) {
    dps := env_days_per_season(c)
    dpy := dps * 4
    day := max(c.day, 0)
    d.year = day / dpy
    d.day_of_year = day % dpy
    d.season = Season(d.day_of_year / dps)
    d.day_of_season = d.day_of_year % dps
    d.hour = int(c.hour)
    d.minute = int((c.hour - f32(d.hour)) * 60)
    return
}

// "Spring 3 · 06:30" (day of the season from 1); temp allocator.
env_date_string :: proc(c: Env_Clock) -> string {
    d := env_date(c)
    return fmt.tprintf("%s %d · %02d:%02d", SEASON_NAMES[d.season], d.day_of_season + 1, d.hour, d.minute)
}

// Where the sun is. latitude and tilt in degrees; year_t = day of the year /
// days per year (0 = spring equinox).
Env_Sky_Params :: struct {
    latitude:   f32, // degrees north
    axial_tilt: f32, // degrees
    moon:       bool, // moonlight at night (else a fixed dim night light)
}

ENV_SKY_DEFAULT :: Env_Sky_Params{latitude = 40, axial_tilt = 23.44, moon = true}

// Unit direction to a body with declination dec and hour angle ha (radians)
// seen from latitude lat (radians); x east, y up, -z north.
@(private = "file")
env_body_dir :: proc "contextless" (lat, dec, ha: f32) -> [3]f32 {
    east := -math.cos(dec) * math.sin(ha)
    north := math.cos(lat) * math.sin(dec) - math.sin(lat) * math.cos(dec) * math.cos(ha)
    up := math.sin(lat) * math.sin(dec) + math.cos(lat) * math.cos(dec) * math.cos(ha)
    return linalg.normalize([3]f32{east, up, -north})
}

// Direction to the sun (unit, y up) at an hour of a day of the year.
env_sun_dir :: proc "contextless" (hour: f32, year_t: f32, p := ENV_SKY_DEFAULT) -> [3]f32 {
    dec := math.to_radians(p.axial_tilt) * math.sin(2 * math.PI * year_t)
    ha := (hour - 12) * (math.PI / 12)
    return env_body_dir(math.to_radians(p.latitude), dec, ha)
}

// Elevation above the horizon in degrees of a direction.
env_elevation :: proc "contextless" (dir: [3]f32) -> f32 {
    return math.to_degrees(math.asin(math.clamp(dir.y, -1, 1)))
}

// Moon phase 0..1 (0 new, 0.5 full) on an absolute day and hour.
env_moon_phase :: proc "contextless" (day: int, hour: f32) -> f32 {
    t := (f32(day) + hour / 24) / ENV_MOON_DAYS + 0.5 // the first night is a full moon
    return t - math.floor(t)
}

env_moon_dir :: proc "contextless" (day: int, hour: f32, year_t: f32, p := ENV_SKY_DEFAULT) -> [3]f32 {
    phase := env_moon_phase(day, hour)
    dec := -0.8 * math.to_radians(p.axial_tilt) * math.sin(2 * math.PI * year_t) // high in winter nights
    ha := (hour - 12) * (math.PI / 12) - phase * 2 * math.PI
    return env_body_dir(math.to_radians(p.latitude), dec, ha)
}

// One key of the sky curves, at a sun elevation (degrees).
Env_Sky_Key :: struct {
    elev:    f32,
    zenith:  [3]f32,
    horizon: [3]f32,
    ground:  [3]f32,
    sun:     [3]f32, // sun light (scene units, like a look's sun_color)
    ambient: [3]f32, // flat ambient floor
    tint2d:  [3]f32, // 2D ambient tint 0..1
}

ENV_SKY_KEYS := [?]Env_Sky_Key{
    {elev = -18, zenith = {0.004, 0.006, 0.016}, horizon = {0.010, 0.014, 0.030}, ground = {0.004, 0.004, 0.006}, sun = {0, 0, 0}, ambient = {0.002, 0.003, 0.006}, tint2d = {0.22, 0.27, 0.45}},
    {elev = -8, zenith = {0.020, 0.030, 0.080}, horizon = {0.090, 0.070, 0.110}, ground = {0.010, 0.010, 0.014}, sun = {0, 0, 0}, ambient = {0.004, 0.005, 0.010}, tint2d = {0.32, 0.33, 0.52}},
    {elev = -3, zenith = {0.060, 0.090, 0.200}, horizon = {0.420, 0.250, 0.220}, ground = {0.040, 0.035, 0.035}, sun = {0.05, 0.02, 0.01}, ambient = {0.008, 0.008, 0.012}, tint2d = {0.62, 0.48, 0.55}},
    {elev = 1, zenith = {0.110, 0.190, 0.400}, horizon = {0.900, 0.480, 0.260}, ground = {0.140, 0.110, 0.090}, sun = {1.30, 0.55, 0.24}, ambient = {0.012, 0.011, 0.014}, tint2d = {0.98, 0.70, 0.55}},
    {elev = 7, zenith = {0.140, 0.270, 0.560}, horizon = {0.860, 0.640, 0.480}, ground = {0.220, 0.200, 0.170}, sun = {2.00, 1.30, 0.80}, ambient = {0.016, 0.016, 0.018}, tint2d = {1.00, 0.86, 0.72}},
    {elev = 20, zenith = {0.150, 0.300, 0.600}, horizon = {0.620, 0.680, 0.760}, ground = {0.280, 0.280, 0.240}, sun = {2.05, 1.90, 1.68}, ambient = {0.020, 0.021, 0.025}, tint2d = {1.00, 0.97, 0.92}},
    {elev = 60, zenith = {0.130, 0.270, 0.560}, horizon = {0.620, 0.700, 0.790}, ground = {0.300, 0.300, 0.240}, sun = {2.15, 2.05, 1.90}, ambient = {0.022, 0.023, 0.027}, tint2d = {1.00, 1.00, 1.00}},
}

Env_Sky :: struct {
    sun_dir, moon_dir:   [3]f32, // unit, towards the body
    sun_elev, moon_elev: f32,    // degrees
    moon_phase:          f32,    // 0 new .. 0.5 full .. 1
    daylight:            f32,    // 0 night .. 1 day (sun from -6 to +6 degrees)
    light_dir:           [3]f32, // direction the dominant light travels (sun, else moon), for R3D_Look.sun_direction
    light_color:         [3]f32, // its colour and strength (scene units)
    zenith, horizon, ground: [3]f32,
    ambient:             [3]f32,
    star_alpha:          f32,    // 0 by day .. 1 in full night
    tint2d:              [3]f32, // 2D ambient tint 0..1
}

// The sky at a clock time.
env_sky :: proc "contextless" (c: Env_Clock, p := ENV_SKY_DEFAULT) -> (s: Env_Sky) {
    year_t := (f32(env_date(c).day_of_year) + c.hour / 24) / f32(env_days_per_year(c))
    s.sun_dir = env_sun_dir(c.hour, year_t, p)
    s.moon_dir = env_moon_dir(c.day, c.hour, year_t, p)
    s.sun_elev = env_elevation(s.sun_dir)
    s.moon_elev = env_elevation(s.moon_dir)
    s.moon_phase = env_moon_phase(c.day, c.hour)
    s.daylight = math.smoothstep(f32(-6), f32(6), s.sun_elev)
    s.star_alpha = 1 - math.smoothstep(f32(-14), f32(-2), s.sun_elev)
    // the curves
    keys := ENV_SKY_KEYS[:]
    e := math.clamp(s.sun_elev, keys[0].elev, keys[len(keys) - 1].elev)
    k := 0
    for k + 2 < len(keys) && e > keys[k + 1].elev { k += 1 }
    a, b := keys[k], keys[k + 1]
    t := math.clamp((e - a.elev) / (b.elev - a.elev), 0, 1)
    s.zenith = linalg.lerp(a.zenith, b.zenith, t)
    s.horizon = linalg.lerp(a.horizon, b.horizon, t)
    s.ground = linalg.lerp(a.ground, b.ground, t)
    s.ambient = linalg.lerp(a.ambient, b.ambient, t)
    s.tint2d = linalg.lerp(a.tint2d, b.tint2d, t)
    sun := linalg.lerp(a.sun, b.sun, t)
    // the dominant light: the sun while it is up (and through twilight's
    // fade), else the moon by its phase, else a faint sky light from above
    moon_lit := p.moon ? (0.5 - 0.5 * math.cos(2 * math.PI * s.moon_phase)) * math.smoothstep(f32(-2), f32(10), s.moon_elev) : 0
    moon_col := [3]f32{0.10, 0.13, 0.20} * (0.25 + 0.75 * moon_lit)
    if s.sun_elev > -2 {
        s.light_dir = -s.sun_dir
        s.light_color = sun
        if s.sun_elev < 2 { s.light_dir = -linalg.normalize([3]f32{s.sun_dir.x, max(s.sun_dir.y, 0.03), s.sun_dir.z}) } // grazing, never from below
    } else if moon_lit > 0.02 {
        s.light_dir = -s.moon_dir
        s.light_color = moon_col
    } else {
        s.light_dir = linalg.normalize([3]f32{0.2, -1, 0.3})
        s.light_color = [3]f32{0.06, 0.08, 0.13}
    }
    if s.sun_elev > -2 && s.sun_elev < 0 { // twilight hand-over: never a black frame
        f := (s.sun_elev + 2) / 2
        s.light_color = linalg.lerp(moon_col, sun, f)
    }
    return
}

// Lay the sky and a weather mix over a base look. The base's own sky
// colours and sun are replaced; its grading, exposure style and quality
// settings stay.
env_look_apply :: proc "contextless" (base: R3D_Look, sky: Env_Sky, w: Weather_Mix = {}) -> R3D_Look {
    l := base
    e := &l.env
    grey :: proc "contextless" (c: [3]f32, amount, dim: f32) -> [3]f32 {
        y := c.r * 0.3 + c.g * 0.55 + c.b * 0.15
        return linalg.lerp(c, [3]f32{y, y, y * 1.05} * dim, amount)
    }
    overcast := math.clamp(w.cloud, 0, 1)
    dim := 1 - 0.75 * w.dim
    l.sun_direction = sky.light_dir
    l.sun_color = sky.light_color * (1 - 0.85 * overcast * overcast) * dim
    l.ambient = sky.ambient * (0.6 + 0.4 * dim)
    e.sky_zenith = grey(sky.zenith, overcast * 0.85, 0.8 * dim)
    e.sky_horizon = grey(sky.horizon, overcast * 0.85, 0.85 * dim)
    e.sky_ground = grey(sky.ground, overcast * 0.5, dim)
    e.sun_disc_power = base.env.sun_disc_power * sky.daylight * (1 - overcast)
    e.mie_strength = base.env.mie_strength * (1 - 0.8 * overcast)
    e.stars = sky.star_alpha * (1 - overcast) * (1 - math.clamp(w.fog, 0, 1))
    // the physically based sky follows the sun by itself; at night the
    // art-directed colours take over (it has no moon; the stars are e.stars)
    e.atmo_blend = base.env.atmo_blend * math.smoothstep(f32(-6), f32(3), sky.sun_elev) * (1 - 0.8 * overcast)
    // fog: the base's haze, more in rain, a lot in fog weather; dim at night
    e.fog_density = base.env.fog_density * (1 + 1.5 * w.rain + 1.5 * w.snow) + 0.012 * w.fog
    e.fog_start = base.env.fog_start * (1 - 0.8 * w.fog)
    e.fog_falloff = base.env.fog_falloff * (1 - 0.7 * w.fog)
    e.fog_sun_scatter = base.env.fog_sun_scatter * sky.daylight * (1 - overcast)
    e.vol_density = base.env.vol_density * sky.daylight
    e.ambient_sky = base.env.ambient_sky
    // clouds: the weather's cover over the base's settings (defaults when the base had none)
    if w.cloud > 0 || base.env.cloud_coverage > 0 {
        e.cloud_coverage = max(base.env.cloud_coverage * (1 - w.weight), w.cloud)
        if e.cloud_density <= 0 { e.cloud_density = 1 }
        if e.cloud_base <= 0 { e.cloud_base = 900 }
        if e.cloud_thickness <= 0 { e.cloud_thickness = 1000 }
        e.cloud_density *= 1 + 0.6 * w.rain + 0.4 * w.snow
        e.cloud_sun = math.max(sky.daylight, 0.05)
        e.cloud_shadow = base.env.cloud_shadow > 0 ? base.env.cloud_shadow : 0.5
    }
    if w.wind > 0 { e.cloud_wind = {math.cos(w.wind_dir), math.sin(w.wind_dir)} * (4 + 16 * w.wind) }
    e.wetness = max(base.env.wetness, w.wetness)
    e.puddles = max(base.env.puddles, 0.45 * w.wetness)
    // night: a slightly lower exposure so it reads as night under auto exposure
    night := 1 - sky.daylight
    l.exposure = base.exposure * (1 - 0.35 * night)
    if l.auto_exposure.enabled { l.auto_exposure.ev_min = base.auto_exposure.ev_min - 5 * night }
    l.bloom_strength = base.bloom_strength
    return l
}

// The ambient for light2d_begin / a post2d tint in a 2D game: the sky's
// tint, greyer and darker under cloud, flashing in lightning.
env_ambient_2d :: proc "contextless" (sky: Env_Sky, w: Weather_Mix = {}) -> [3]u8 {
    t := sky.tint2d
    y := t.r * 0.3 + t.g * 0.55 + t.b * 0.15
    t = linalg.lerp(t, [3]f32{y, y, y * 1.04}, 0.6 * w.cloud) * (1 - 0.2 * w.cloud - 0.4 * w.dim)
    t = linalg.lerp(t, [3]f32{1, 1, 1}, math.clamp(w.flash, 0, 1) * 0.7)
    return {u8(math.clamp(t.r, 0, 1) * 255), u8(math.clamp(t.g, 0, 1) * 255), u8(math.clamp(t.b, 0, 1) * 255)}
}

// Deterministic star directions (upper hemisphere and a little below) with a
// brightness each, for a game to draw at star_alpha.
env_stars :: proc(seed: u64, n: int, allocator := context.allocator) -> (dirs: [][3]f32, bright: []f32) {
    r := rng_make(seed)
    dirs = make([][3]f32, n, allocator)
    bright = make([]f32, n, allocator)
    for i in 0 ..< n {
        y := rng_range_f(&r, -0.1, 1)
        a := rng_range_f(&r, 0, 2 * math.PI)
        rr := math.sqrt(max(0, 1 - y * y))
        dirs[i] = {rr * math.cos(a), y, rr * math.sin(a)}
        b := rng_f32(&r)
        bright[i] = 0.25 + 0.75 * b * b * b
    }
    return
}
