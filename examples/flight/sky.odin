package flight

// Day-night and weather over the valley (genre Phase 5, the engine's
// environment kit: env_time.odin, env_weather.odin). The valley's own look
// (clear_day) is the base; every frame env_look_apply lays the sky of the
// clock and the weather mix over it (sun or moon direction and colour, the
// physically based sky faded out at night, sky colours, ambient, exposure,
// cloud cover, fog, wind, wet ground) and scene_gfx_look hands it to the
// renderer. Rain and snow are the engine's particle emitters kept round the
// camera (Env_Precip_3D); stars fade in after dusk and the moon shows its
// phase as a disc.
//
//   flight --daynight [--sky H] [--weather W]   in a window: the clock runs (an hour every
//                                               ten seconds) and the weather machine with it
//   flight --shot out.ppm --sky dawn|noon|dusk|night|HOUR [--weather clear|cloudy|rain|storm|snow|fog]
//                                               one frame at that hour (weather clear unless given)
// The orbit course keeps its own night look.

import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

SKY_HOURS := [?]struct { name: string, hour: f32 }{{"dawn", 6.3}, {"noon", 12.5}, {"dusk", 17.75}, {"night", 23}}
SKY_DAY :: 0 // the spring equinox: sunrise 06:00, sunset 18:00, a full moon high at midnight
SKY_STARS :: 420

Sky :: struct {
    on:      bool,
    running: bool, // the clock runs (a window with --daynight); shots hold the hour
    env:     ve.Env_State,
    precip:  ve.Env_Precip_3D,
    base:    ve.R3D_Look,
    stars:   [][3]f32,
    bright:  []f32,
}

sky_init :: proc(g: ^Game, hour: f32, weather: int, running: bool) {
    s := &g.sky
    s.on, s.running = true, running
    s.env = ve.env_state_make(ve.rng_seed_derive(g.seed, 0x5C1), hour = hour, scale = 0.1, days_per_season = 28)
    ve.env_clock_set(&s.env.clock, SKY_DAY, hour)
    if weather >= 0 || !running {
        w := weather >= 0 ? ve.Weather(weather) : ve.Weather.Clear
        ve.env_weather_force(&s.env.weather, w, 0, running ? 0 : 1000)
        if w == .Rain || w == .Storm { s.env.weather.wetness = 0.85 }
        if w == .Snow { s.env.weather.snow_cover = 0.6 }
        ve.env_weather_mix_update(&s.env.weather)
    }
    s.env.sky = ve.env_sky(s.env.clock, s.env.params)
    s.precip = ve.env_precip_3d_make(g.seed)
    s.base = g.look[.Valley]
    s.stars, s.bright = ve.env_stars(ve.rng_seed_derive(g.seed, 0x57A), SKY_STARS)
}

sky_destroy :: proc(g: ^Game) {
    s := &g.sky
    if !s.on { return }
    ve.env_precip_3d_destroy(&s.precip)
    delete(s.stars)
    delete(s.bright)
    s^ = {}
}

// Advance (when running), lay the sky over the look, keep the rain and snow
// round the camera. prewarm: seconds of precipitation to fill the air first.
sky_update :: proc(g: ^Game, dt: f32, prewarm: f32 = 0) {
    s := &g.sky
    if s.running { ve.env_state_step(&s.env, dt) } else { ve.env_weather_tick_fx(&s.env.weather, dt) }
    look := ve.env_look_apply(s.base, s.env.sky, s.env.weather.mix)
    ve.scene_gfx_look(&g.gfx, g.r, &g.env, look) // the render settings over it (render.odin gfx_setup)
    cam := g.cam.position
    ground := ve.r3d_hf_height(&g.play.sim.hf, cam.x, cam.z)
    for t := f32(0); t < prewarm; t += 1.0 / 30 { ve.env_precip_3d_update(&s.precip, s.env.weather.mix, cam, ground, 1.0 / 30) }
    ve.env_precip_3d_update(&s.precip, s.env.weather.mix, cam, ground, dt)
}

// The shot's camera for a sky frame: the chase camera's place, looking a
// little up the valley so the sky fills the upper half.
sky_shot_camera :: proc(g: ^Game) {
    _, _, fwd := ve.r3d_camera_basis(&g.cam)
    f := linalg.normalize([3]f32{fwd.x, 0, fwd.z} + {0, 0.0001, 0})
    look_at(&g.cam, g.cam.position, g.cam.position + f * 100 + {0, 16, 0})
    g.cam.roll = 0
}

// Stars and the moon on a shell round the camera (main pass only).
sky_draw :: proc(g: ^Game) {
    s := &g.sky
    cp := g.cam.position
    sk := s.env.sky
    clear := 1 - s.env.weather.mix.cloud
    a := sk.star_alpha * clear * clear
    if a > 0.02 {
        for d, i in s.stars {
            sc := 5 + 9 * s.bright[i] * a
            if s.bright[i] * a < 0.15 { continue }
            draw(g, .Star, linalg.matrix4_translate_f32(cp + d * 7000) * linalg.matrix4_scale_f32({sc, sc, sc}), false)
        }
    }
    if sk.moon_elev > -2 && 1 - sk.daylight > 0.2 && clear > 0.25 {
        lit := 0.5 - 0.5 * math.cos(2 * math.PI * sk.moon_phase) // 0 new .. 1 full
        r := 60 + 60 * lit
        draw(g, .Star, linalg.matrix4_translate_f32(cp + sk.moon_dir * 7000) * linalg.matrix4_scale_f32({r, r, r}), false)
    }
}

// The rain and snow, queued for the frame's particle pass.
sky_submit :: proc(g: ^Game) {
    s := &g.sky
    if s.precip.rain.on || len(s.precip.rain.particles) > 0 { ve.gl3d_particles_submit(g.r, &s.precip.rain) }
    if s.precip.snow.on || len(s.precip.snow.particles) > 0 { ve.gl3d_particles_submit(g.r, &s.precip.snow) }
}

sky_hour_from_string :: proc(sv: string) -> (hour: f32, ok: bool) {
    for h in SKY_HOURS { if h.name == sv { return h.hour, true } }
    return
}
