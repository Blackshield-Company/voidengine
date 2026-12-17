# Environment: time of day, seasons and weather (genre Phase 5, ENV)

A clock with a calendar, the sky it gives, and a weather state machine, driving what the engine already draws:
the 3D look (`R3D_Look`: sun, the physically based atmosphere of `gl3d_atmo`, the volumetric clouds of
`gl3d_clouds`, fog, wet surfaces, exposure), the particle emitters (`r3d_particles.odin` / `gl3d_particles.odin`),
the 2D light map (`light2d.odin`) and the audio mixer (`audio_mix.odin`). There is no second sky system: the
environment kit computes data, the existing renderers draw it. Pure functions of the clock and a seeded state,
so a game is deterministic for its seed.

| File | What |
|---|---|
| `env_time.odin` | `Env_Clock` (day, hour, time scale, pause), calendar and seasons, sun and moon directions, `Env_Sky` curves, `env_look_apply` (3D), `env_ambient_2d` (2D), `env_stars` |
| `env_weather.odin` | `Env_Weather` state machine and `Weather_Mix`, rain for crops, lightning; `Env_Precip_2D` (rain and snow over a 2D view), `Env_Precip_3D` (the rain and snow emitters round the camera); `Env_Audio_Beds` (rain and wind loops on the Ambience bus); `Env_State` (clock, weather and sky in one step) |

## Clock and calendar

```odin
c := env_clock_make(hour = 8, scale = 1.0 / 60, days_per_season = 28)   // an hour a minute
days := env_clock_step(&c, dt)          // real seconds times the scale; nothing while c.paused; days rolled over
env_clock_advance(&c, 3.5)              // game hours (ignores pause and scale)
env_clock_sleep(&c, 6)                  // to 06:00 today or tomorrow
d := env_date(c)                        // year, season, day_of_season, day_of_year, hour, minute
s := env_date_string(c)                 // "Spring 3 · 06:30"
```

Four seasons (Spring, Summer, Autumn, Winter) of `days_per_season` days; the year starts on the spring equinox.

## Sun, moon and sky

`env_sun_dir(hour, year_t, params)` is the direction to the sun from the declination (axial tilt times the sine
of the year) and the hour angle at a latitude (`Env_Sky_Params{latitude, axial_tilt, moon}`, default 40 N,
23.44); world +x east, -z north, +y up. At the equinox the sun rises due east at 06:00, sets due west at 18:00
and stands 90 - latitude high at noon; the solstices add and take the tilt. `env_moon_phase` runs a 29.5-day
cycle (full on the first night); `env_moon_dir` keeps the moon opposite the sun when full.

`env_sky(clock, params) -> Env_Sky`: sun and moon directions and elevations, `daylight` (0 at night to 1 by day,
sun from -6 to +6 degrees), `star_alpha`, the dominant light (`light_dir`, `light_color`: the sun while it is up,
a grazing sun at the horizon so light never comes from below, else the moon by its phase, else a faint sky
light), and sky zenith / horizon / ground, ambient and a 2D tint, interpolated from `ENV_SKY_KEYS` keyed on the
sun's elevation (night, astronomical and civil twilight, golden hour, day).

## Weather

```odin
w := env_weather_make(seed, .Clear)
env_weather_step(&w, game_hours, season)     // quarter-hour inner steps: any step size gives the same path
env_weather_tick_fx(&w, dt)                  // lightning flashes (visual; its own stream)
env_weather_force(&w, .Rain, fade_h = 1.5)   // scripted change
m := w.mix                                    // cloud, fog, rain, snow, wind, dim, lightning, wind_dir, wetness, snow_cover, flash
r := env_weather_take_rain(&w)               // hours of rain since the last call (crops)
now := env_weather_now(&w)
```

The legacy `wetness` scalar above keeps its existing game-hour trajectory and direct-write behavior. For
puddle-first drying and per-surface rates, use the renderer-independent `R3D_Wetness` in `wetness3d.odin`, stepped
in real seconds with `m.rain` (or any game-owned rain intensity) and applied through `r3d_wetness_apply`. It is an
explicit opt-in, not a second weather machine; see docs/RENDERING-LOOK.md for material and terrain-layer kinds.

Six states (Clear, Cloudy, Rain, Storm, Snow, Fog), each with a look (`WEATHER_LOOKS`) and a typical length. When a
state's time is up the next one is drawn from season-weighted odds (`ENV_WEATHER_ODDS`; snow only in winter, rain
and storms turn to snow in winter and snow to rain after) and blended over a fade with a smoothstep. Ground
wetness rises in rain and dries under clear sky; snow cover builds in snow and melts above freezing.

## Driving the renderers

- **3D look.** `env_look_apply(base, sky, mix) -> R3D_Look`: the base look's grading, exposure style and quality
  settings stay; the sun direction and colour, sky colours, ambient, sun disc and the atmosphere blend follow the
  sky (the physically based sky fades out below the horizon, where the art-directed night colours take over),
  overcast greys the sky and dims the sun, fog thickens in rain, snow and fog, cloud coverage / density / wind
  follow the mix, `wetness` and `puddles` follow the ground, exposure drops a little at night. Then
  `gl3d_look_apply(r, &env, look, quality)` as for any look (cheap: it sets fields; call it each frame).
- **Precipitation 3D.** `Env_Precip_3D` holds the engine's rain and snow emitters; `env_precip_3d_update` keeps
  them above the camera at the mix's rate, slanted by the wind, ending at the ground height; submit with
  `gl3d_particles_submit`.
- **Stars.** `env_stars(seed, n)` gives fixed directions and brightness; draw them at `sky.star_alpha`.
- **2D.** `env_ambient_2d(sky, mix)` is the ambient for `light2d_begin` (or a tint): warm at dusk, blue at night,
  greyer and darker under cloud, flashing with lightning. `Env_Precip_2D` (`env_precip_2d_make / _step / _draw`)
  draws rain streaks or snowflakes over the view with the wind, and the lightning flash.
- **Audio.** `env_audio_beds_start(audio, mixer, seed)` registers two generated seamless loops (rain, wind) and
  starts them silent on the Ambience bus; `env_audio_beds_update(&beds, mixer, mix, dt, indoors)` fades them to
  `env_audio_bed_levels(mix)` (quieter indoors); the mixer's bus volumes and ducking apply as usual.
- **All in one.** `Env_State` / `env_state_make` / `env_state_step(&e, dt)` (clock by its scale, weather by the
  same game hours in the current season, lightning, sky) / `env_state_advance(&e, hours)` (a sleep or a cut).

## Where it is wired

- **Brightacre** (`--kind farm`, examples/farm): an hour every six seconds, three seasons of seven days; rain waters
  the field (`env_weather_take_rain`), the day-night tint and lamps through light2d, rain and snow over the view,
  lightning, rain and wind beds through the mixer; sleeping advances the clock and the weather through the night.
- **Skyline Rings** (`--kind flight`, examples/flight, `sky.odin`): the valley under a running clock and weather
  (`--daynight`), or a still frame with `--sky dawn|noon|dusk|night|HOUR --weather W`: the look laid over
  clear_day each frame, stars and the moon on a shell, rain and snow round the camera.

## Tests

tests/test_env.odin: sun elevation and azimuth at the equinox (rise east, set west, noon 90 - latitude, midnight),
the solstices, morning / afternoon symmetry, unit directions, moon phase and the full moon opposite the sun;
calendar rollover (season, year, several days at once), sleep, time scale and pause, short seasons, the date
string; sky curves (noon, night, dusk warmer, light never from below and never black), the 2D tint and the 3D look
under overcast and at night; weather determinism per seed, step-size independence, different seeds differ, no snow
out of winter and no rain in it; blending (monotone, half way between two looks), wetness and rain hours, forced
changes, lightning only in storms and deterministic; audio bed levels; the generated bed peaks; `Env_State`
stepping and advancing agree; 2D precipitation counts and bounds. tests/starter_menus/test_farm.odin: crop growth,
rain watering, seasons withering crops, regrowth, passing out, the goal and the winter deadline, save round trip.

## Measurements

| What | Result |
|---|---|
| `env_state_step` (clock, weather, sky) per frame | 0.27 µs (`pcg_lab --bench`, built without `-debug`) |
| `env_look_apply` per frame | 0.07-0.09 µs |
| Brightacre sim step (farm, weather, crops, pilot frame excluded) | 0.63 µs per frame (`farm --seed 1`, `step_us`) |

## Gaps

- The sky curves are hand-set keys, not a scattering model at night; the moon has no texture or phase shading in
  the flight sample (a lit disc sized by its phase), stars are emissive points.
- Snow cover and wetness drive the 3D look's wet surfaces only; there is no snow accumulation on 3D materials
  (`snow_cover` is drawn in the farm's 2D view only).
- 3D rain and snow emitters follow the camera but particles stay in world space: at flight speed the air behind
  you thins out.
- Vulkan: the environment kit is data for `R3D_Look`; the Vulkan path draws what it already supports of the look
  (docs/VULKAN-PORT.md); the clouds, rain and snow particles are on the GL path.
- No interiors / weather occlusion volumes (`indoors` is a number the game sets), no wind on vegetation.
