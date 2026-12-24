package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(private = "file")
near :: proc(a, b, eps: f32) -> bool { return abs(a - b) <= eps }

@(test)
test_env_sun_angles :: proc(t: ^testing.T) {
    p := engine.ENV_SKY_DEFAULT // latitude 40, tilt 23.44
    // equinox noon: 90 - latitude, due south (+z)
    noon := engine.env_sun_dir(12, 0, p)
    testing.expectf(t, near(engine.env_elevation(noon), 50, 0.05), "equinox noon %v", engine.env_elevation(noon))
    testing.expect(t, noon.z > 0 && abs(noon.x) < 1e-4)
    // equinox 06:00 rises due east, 18:00 sets due west, midnight is -50
    rise := engine.env_sun_dir(6, 0, p)
    testing.expect(t, near(engine.env_elevation(rise), 0, 0.05) && rise.x > 0.99)
    set := engine.env_sun_dir(18, 0, p)
    testing.expect(t, near(engine.env_elevation(set), 0, 0.05) && set.x < -0.99)
    testing.expect(t, near(engine.env_elevation(engine.env_sun_dir(0, 0, p)), -50, 0.05))
    // solstices: 90 - lat +- tilt
    testing.expect(t, near(engine.env_elevation(engine.env_sun_dir(12, 0.25, p)), 73.44, 0.05))
    testing.expect(t, near(engine.env_elevation(engine.env_sun_dir(12, 0.75, p)), 26.56, 0.05))
    // morning and afternoon mirror each other
    a, b := engine.env_sun_dir(9, 0.1, p), engine.env_sun_dir(15, 0.1, p)
    testing.expect(t, near(a.y, b.y, 1e-4) && near(a.x, -b.x, 1e-4))
    // unit length all day
    for h in 0 ..< 24 {
        d := engine.env_sun_dir(f32(h), 0.3, p)
        testing.expect(t, near(d.x * d.x + d.y * d.y + d.z * d.z, 1, 1e-4))
    }
    // moon: full on the first night, new about 14.75 days later; full moon opposite the sun
    testing.expect(t, near(engine.env_moon_phase(0, 0), 0.5, 1e-4))
    testing.expect(t, near(engine.env_moon_phase(14, 18), 0.0, 0.01) || near(engine.env_moon_phase(14, 18), 1.0, 0.01))
    m := engine.env_moon_dir(0, 0, 0, p)
    testing.expect(t, engine.env_elevation(m) > 40)
}

@(test)
test_env_calendar_rollover :: proc(t: ^testing.T) {
    c := engine.env_clock_make(hour = 23.5, days_per_season = 28, day = 27)
    d := engine.env_date(c)
    testing.expect(t, d.season == .Spring && d.day_of_season == 27 && d.hour == 23 && d.minute == 30)
    rolled := engine.env_clock_advance(&c, 1)
    testing.expect_value(t, rolled, 1)
    d = engine.env_date(c)
    testing.expect(t, d.season == .Summer && d.day_of_season == 0 && d.day_of_year == 28)
    testing.expect(t, near(c.hour, 0.5, 1e-4))
    // a year is four seasons; winter's last day rolls into spring of year 1
    engine.env_clock_set(&c, 111, 23)
    testing.expect(t, engine.env_date(c).season == .Winter)
    engine.env_clock_advance(&c, 2)
    d = engine.env_date(c)
    testing.expect(t, d.year == 1 && d.season == .Spring && d.day_of_season == 0)
    // several days at once
    testing.expect_value(t, engine.env_clock_advance(&c, 24 * 3 + 5), 3)
    // sleep: to the morning, today or tomorrow
    c = engine.env_clock_make(hour = 22)
    testing.expect_value(t, engine.env_clock_sleep(&c, 6), 1)
    testing.expect(t, near(c.hour, 6, 1e-4) && c.day == 1)
    c = engine.env_clock_make(hour = 2)
    testing.expect_value(t, engine.env_clock_sleep(&c, 6), 0)
    testing.expect(t, near(c.hour, 6, 1e-4) && c.day == 0)
    // time scale and pause
    c = engine.env_clock_make(hour = 8, scale = 0.5)
    engine.env_clock_step(&c, 4)
    testing.expect(t, near(c.hour, 10, 1e-4))
    c.paused = true
    testing.expect_value(t, engine.env_clock_step(&c, 100), 0)
    testing.expect(t, near(c.hour, 10, 1e-4))
    // short seasons
    c = engine.env_clock_make(days_per_season = 7, day = 15)
    testing.expect(t, engine.env_date(c).season == .Autumn && engine.env_date(c).day_of_season == 1)
    testing.expect_value(t, engine.env_date_string(c), "Autumn 2 · 08:00")
}

@(test)
test_env_sky_curves :: proc(t: ^testing.T) {
    noon := engine.env_sky(engine.env_clock_make(hour = 12))
    night := engine.env_sky(engine.env_clock_make(hour = 0))
    dusk := engine.env_sky(engine.env_clock_make(hour = 18.2))
    testing.expect(t, noon.daylight > 0.99 && noon.star_alpha < 0.01)
    testing.expect(t, night.daylight < 0.01 && night.star_alpha > 0.99)
    testing.expect(t, dusk.daylight > 0.05 && dusk.daylight < 0.95)
    // dusk horizon is warmer than noon's
    testing.expect(t, dusk.horizon.r / dusk.horizon.b > noon.horizon.r / noon.horizon.b)
    // the light never comes from below, and is never black
    for h in 0 ..< 96 {
        s := engine.env_sky(engine.env_clock_make(hour = f32(h) / 4, day = h % 30))
        testing.expectf(t, s.light_dir.y < 0, "light from below at %v", f32(h) / 4)
        testing.expect(t, s.light_color.r + s.light_color.g + s.light_color.b > 0.05)
    }
    // 2D tint and look: noon brighter than night; overcast dims the sun disc
    n2 := engine.env_ambient_2d(noon)
    m2 := engine.env_ambient_2d(night)
    testing.expect(t, int(n2.r) + int(n2.g) > int(m2.r) + int(m2.g) + 100)
    base := engine.R3D_Look{}
    base.env.sun_disc_power = 1
    base.exposure = 1
    clear := engine.env_look_apply(base, noon)
    grey := engine.env_look_apply(base, noon, engine.Weather_Mix{cloud = 1, dim = 0.5, weight = 1})
    testing.expect(t, grey.env.sun_disc_power < 0.01 && clear.env.sun_disc_power > 0.9)
    testing.expect(t, grey.sun_color.r < clear.sun_color.r * 0.3)
    testing.expect(t, grey.env.cloud_coverage >= 0.99)
    dark := engine.env_look_apply(base, night)
    testing.expect(t, dark.exposure < clear.exposure && dark.sun_color.r < clear.sun_color.r)
    // stars: out on a clear night, gone by day, under cloud and in fog
    testing.expect(t, dark.env.stars > 0.9 && clear.env.stars == 0)
    testing.expect(t, engine.env_look_apply(base, night, engine.Weather_Mix{cloud = 1, weight = 1}).env.stars == 0)
    testing.expect(t, engine.env_look_apply(base, night, engine.Weather_Mix{fog = 1, weight = 1}).env.stars == 0)
}

@(private = "file")
weather_trace :: proc(seed: u64, step_h: f32, hours: f32, season: engine.Season) -> (w: engine.Env_Weather, changes: int) {
    w = engine.env_weather_make(seed)
    prev := w.next
    for h := f32(0); h < hours; h += step_h {
        engine.env_weather_step(&w, step_h, season)
        if w.next != prev { changes += 1; prev = w.next }
    }
    return
}

@(test)
test_env_weather_determinism :: proc(t: ^testing.T) {
    a, ca := weather_trace(7, 1, 24 * 40, .Spring)
    b, cb := weather_trace(7, 1, 24 * 40, .Spring)
    testing.expect_value(t, ca, cb)
    testing.expect(t, a.cur == b.cur && a.next == b.next && a.mix == b.mix && a.wetness == b.wetness)
    testing.expect(t, ca > 10) // it does change over 40 days
    // step size does not change the path (quarter-hour inner steps)
    q, _ := weather_trace(7, 0.25, 24 * 40, .Spring)
    testing.expect(t, q.cur == a.cur && q.next == a.next && near(q.mix.cloud, a.mix.cloud, 1e-4) && near(q.wetness, a.wetness, 1e-3))
    // other seeds give other weather
    differ := 0
    for s in u64(1) ..< 9 {
        o, _ := weather_trace(s * 101, 1, 24 * 40, .Spring)
        if o.cur != a.cur || o.mix.cloud != a.mix.cloud { differ += 1 }
    }
    testing.expect(t, differ >= 5)
    // snow only in winter; rain and storms never set in during winter
    for s in u64(1) ..< 6 {
        w := engine.env_weather_make(s)
        for _ in 0 ..< 24 * 60 {
            engine.env_weather_step(&w, 1, .Summer)
            testing.expect(t, w.cur != .Snow && w.next != .Snow)
        }
        snowed := false
        for _ in 0 ..< 24 * 60 {
            engine.env_weather_step(&w, 1, .Winter)
            testing.expect(t, w.next != .Rain && w.next != .Storm)
            if w.cur == .Snow { snowed = true }
        }
        testing.expect(t, snowed)
    }
}

@(test)
test_env_weather_blending :: proc(t: ^testing.T) {
    w := engine.env_weather_make(3, .Clear)
    testing.expect(t, w.mix.rain == 0)
    engine.env_weather_force(&w, .Rain, fade_h = 2, hold_h = 20)
    prev := w.mix.rain
    for _ in 0 ..< 8 { // quarter hours: rises smoothly and monotonically
        engine.env_weather_step(&w, 0.25, .Spring)
        testing.expect(t, w.mix.rain >= prev)
        testing.expect(t, w.mix.rain - prev < 0.3)
        prev = w.mix.rain
    }
    testing.expect(t, near(w.mix.rain, engine.WEATHER_LOOKS[.Rain].rain, 1e-4) && w.cur == .Rain)
    // half way: between the two looks
    w2 := engine.env_weather_make(3, .Clear)
    engine.env_weather_force(&w2, .Storm, fade_h = 2, hold_h = 20)
    engine.env_weather_step(&w2, 1, .Summer)
    testing.expect(t, w2.mix.cloud > 0.2 && w2.mix.cloud < 0.95 && near(w2.mix.wind, (0.15 + 0.95) / 2, 0.01))
    // rain wets the ground and feeds env_weather_take_rain; sun dries it
    engine.env_weather_step(&w, 6, .Spring)
    testing.expect(t, w.wetness > 0.9)
    testing.expect(t, engine.env_weather_take_rain(&w) > 5)
    testing.expect_value(t, engine.env_weather_take_rain(&w), 0)
    engine.env_weather_force(&w, .Clear, fade_h = 0, hold_h = 40)
    engine.env_weather_step(&w, 24, .Summer)
    testing.expect(t, w.wetness < 0.1)
    // a force at once
    engine.env_weather_force(&w, .Fog, fade_h = 0)
    testing.expect(t, w.mix.fog == 1 && engine.env_weather_now(&w) == .Fog)
    // lightning only in storms, and deterministic
    s1 := engine.env_weather_make(5, .Storm)
    s2 := engine.env_weather_make(5, .Storm)
    flashes := 0
    for _ in 0 ..< 600 {
        engine.env_weather_tick_fx(&s1, 1.0 / 30)
        engine.env_weather_tick_fx(&s2, 1.0 / 30)
        testing.expect(t, s1.flash == s2.flash)
        if s1.flash == 1 { flashes += 1 }
    }
    testing.expect(t, flashes >= 2)
    c := engine.env_weather_make(5, .Clear)
    for _ in 0 ..< 600 { engine.env_weather_tick_fx(&c, 1.0 / 30) }
    testing.expect(t, c.flash == 0)
    // audio beds follow the mix
    r0, w0 := engine.env_audio_bed_levels(engine.Weather_Mix{})
    r1, w1 := engine.env_audio_bed_levels(s1.mix)
    testing.expect(t, r1 > r0 + 0.5 && w1 > w0 + 0.4)
    ri, _ := engine.env_audio_bed_levels(s1.mix, indoors = 1)
    testing.expect(t, ri < r1 * 0.5)
    pcm := engine.env_bed_samples(false, 9, 1, 0.35, context.temp_allocator)
    peak := 0
    for v in pcm { peak = max(peak, abs(int(v))) }
    testing.expect(t, len(pcm) == engine.ENV_BED_RATE && peak <= 11800 && peak > 10000)
}

@(test)
test_env_state_and_precip :: proc(t: ^testing.T) {
    e := engine.env_state_make(11, hour = 23, scale = 1)
    days := 0
    for _ in 0 ..< 14 { days += engine.env_state_step(&e, 0.5) }
    testing.expect_value(t, days, 1)
    testing.expect(t, e.clock.day == 1 && near(e.clock.hour, 6, 1e-3))
    testing.expect(t, e.sky.sun_elev > -10 && e.sky.sun_elev < 5)
    f := engine.env_state_make(11, hour = 23, scale = 1)
    engine.env_state_advance(&f, 7)
    testing.expect(t, f.weather.cur == e.weather.cur && near(f.weather.mix.cloud, e.weather.mix.cloud, 1e-4))
    // 2D precipitation: as many drops as the mix asks for, all near the view
    p := engine.env_precip_2d_make(4, 400, context.temp_allocator)
    m := engine.Weather_Mix{rain = 0.5, wind = 0.3}
    for _ in 0 ..< 30 { engine.env_precip_2d_step(&p, m, 640, 360, 1.0 / 30) }
    testing.expect_value(t, len(p.drops), 200)
    for d in p.drops { testing.expect(t, d.pos.y <= 380 && d.pos.x > -200 && d.pos.x < 840) }
    engine.env_precip_2d_step(&p, {}, 640, 360, 1.0 / 30)
    testing.expect_value(t, len(p.drops), 0)
    _ = math.PI
}
