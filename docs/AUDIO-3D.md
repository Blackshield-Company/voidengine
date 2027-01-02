# Audio mixing and 3D sound

Sound placed in a world: distance, direction, motion (doppler), walls
between (occlusion), the room it is in (reverb), and which sounds survive
when too many play. All of it runs in the engine's own software mix stream
(`Audio_Stream`, `src/core/audio_stream.odin`), mixed into SDL_mixer's output
in its post-mix hook, so the `Audio_Mixer` buses, volumes and ducks
(`audio_mix.odin`) and every SDL_mixer sound keep working beside it.

Files: `src/core/audio_stream.odin` (voices, filters, reverb, snapshots,
limiter), `src/core/audio_3d.odin` (the world: emitters, curves, doppler,
occlusion, zones), with the listener and falloff of `audio_spatial.odin`.
Wired into racer3d (`examples/kart_racer/audio3d.odin`), the fps arena
(`examples/fps_arena/audio3d.odin`), and the pause snapshot in topdown
(`examples/topdown_rpg/music.odin`).

## The stream

| | |
|---|---|
| Sources | mono PCM (`audio_stream_add_source(&st, name, pcm_i16, rate)` / `_f32`); with a device the PCM is also registered as a sound, so the audio check measures it |
| Voices | `audio_stream_play(&st, src, {bus, gain, pan, pitch, loop, at, offset, priority, lowpass, send})`: sample-exact start (`at`) and stop, fractional playback rate (pitch, doppler) with linear interpolation, equal-power pan, gain ramps (`audio_stream_voice_gain(.., ramp_s)`), a one-pole low-pass per voice, a reverb send |
| Buses | each voice is on an `Audio_Bus`; `audio_stream_sync_mixer(&st, &mixer)` each frame takes the mixer's master, bus, mute and duck gains |
| Voice limit | `st.max_voices` (32 at most): a play over the limit steals the lowest priority voice, among equals the quietest, then the oldest; a play below every playing priority is refused (`st.stolen`, `st.rejected`) |
| Reverb | a send bus: four damped comb filters into two all-passes per channel with a stereo spread and a pre-delay; presets `Room`, `Hall`, `Cave`, `Outdoor` (`audio_stream_reverb(&st, preset)`), the comb feedback set from the preset's RT60 |
| Snapshots | per-bus gain and low-pass plus the reverb return, blended over time (`audio_stream_snapshot(&st, AUDIO_SNAPSHOT_PAUSED, 0.25)`); low-pass blends in log frequency. `AUDIO_SNAPSHOT_PAUSED` lowers and muffles the world and music and leaves the UI alone; `AUDIO_SNAPSHOT_MUFFLED` is for under water or a stun |
| Limiter | instant attack, ~80 ms release, ceiling -0.5 dBFS: nothing the stream adds goes past it (`st.peak`; `st.over` counts samples that would have) |

## The world

```odin
w: ve.Audio_World
ve.audio_world_init(&w, &stream)
w.occlusion, w.occlusion_user = my_raycast, &level  // proc(user, from, to) -> 0..1
ve.audio_world_zone(&w, lo, hi, .Hall, send = 0.4)  // reverb zones (the last added wins inside)
e := ve.audio_world_emit(&w, engine_src, pos, {loop = true, falloff = FALLOFF, priority = 5, occludes = true}, vel)
// every frame
ve.audio_world_listener(&w, ve.audio_listener_from_camera(&cam), cam_velocity)
ve.audio_world_move(&w, e, pos, vel)
ve.audio_world_set(&w, e, gain = throttle_level, pitch = revs)
ve.audio_world_update(&w, dt)
```

- **Distance curves** (`Audio_Falloff3D{base, curve, points}`): `Inverse` (as
  `audio_spatial`: min / (min + rolloff (d - min))), `Linear`, `Inverse_Square`,
  `Log` (even steps per doubling of distance), `Custom` (a table of up to 8
  distance / gain points). All are 1 inside `min_distance`, 0 at
  `max_distance`, with the last 10 % faded so sources do not pop at the edge.
  `audio_curve_gain(d, falloff)`.
- **Doppler**: `audio_doppler_ratio(listener_pos, listener_vel, source_pos,
  source_vel)` = (c - v_l . u) / (c - v_s . u), u the unit vector from source
  to listener, c = 343 m/s; velocities along u are clamped to half of c.
  `w.doppler_scale` and the emitter's `doppler` scale it (0 turns it off).
  The ratio multiplies the emitter's own pitch.
- **Occlusion**: the hook returns 0 (clear) .. 1 (fully blocked) for the
  line from the listener to the source; it is smoothed (`occlusion_rate`, 8
  per second) and applied as gain (down to `AUDIO_OCCLUDED_GAIN` = -12 dB) and
  a low-pass (log-interpolated down to 700 Hz). `audio_box_occlusion` with
  `Audio_Box_Occluders` is a ready hook for levels made of boxes; a game with
  a collision world answers with its own raycast.
- **Reverb zones**: boxes with a preset and a send amount; the listener's
  zone sets the stream's reverb; each emitter sends more the farther it is.
  Outside every zone the world uses `w.outdoor` with a small send.
- **Debug**: `audio_world_debug_lines` / `audio_world_debug_draw`: the reverb,
  the voices in use and stolen, and per emitter its distance, level in dB,
  pan, doppler ratio, occlusion and low-pass.

Generated loops: `audio_engine_loop_samples(base_hz, seconds)` (a seamless
engine to pitch for revs) and `audio_tone_loop_samples(hz, seconds, gain)`
(hum, machinery).

## racer3d

Every car loops the generated engine, pitched by its speed (0.55 at idle to
about 1.6 at full speed, a little more under throttle) and levelled by its
throttle, placed in the world around the camera, which moves with its own
velocity. A car closing from behind is heard above its pitch, pans across
as it passes and drops as it pulls away (`doppler_scale` 1.4: karts are
slow, so a pass is made a little more audible than physical). The pause menu
muffles the engines. `--audio-debug` shows the readout (window and shots).
In a split-screen race the listener is player 1's camera.

The `--seed` check (`AUDIO3D` line) races the AI and listens from car 1's
seat: a pass is another car coming within 25 m and leaving again with the
ratio above 1.01 while closing and below 0.99 while going away; at least one
pass, the seat's engine revving over 0.6 of pitch, the voice limit, the
limiter's ceiling, and a rerun measuring the same.

```
AUDIO3D seed=1 passes=7 doppler_closing=1.0445 doppler_leaving=0.9303 engine_pitch=0.65..1.55 peak=0.574 voices_max=6 OK
```

## fps arena

The bots' gunfire is placed where each bot stands (the player's own gun
stays in the head, through `game_sfx`), a generator hums on the floor in the
middle, and both are occluded by a ray through the arena's collision world
(0.85 behind a wall or crate). The arena is a `Hall` zone and the four corner
spawns are `Room` zones. The pause menu muffles it all.

The `--seed` check (`AUDIO3D` line) measures the hum across the tallest
piece of cover against a clear spot at the same distance (the occlusion in
dB), walks the listener from the middle into a corner (Hall, then Room),
measures both presets' decay, and listens to a 40 s bot match from bot 1's
eyes (shots heard, some behind cover, nothing past the limiter).

```
AUDIO3D seed=1 occlusion=-8.9dB (at 3.8m vs 3.8m) zones=hall:true,room:true rt60_hall=1.60s rt60_room=0.47s shots=265 behind_cover=75 peak=0.486 OK
```

## Tests

`tests/test_audio_3d.odin`: the low-pass response at 250 Hz / 1 kHz / 4 kHz
against the filter's formula (about -3 dB at the cut-off), each reverb
preset's measured RT60 within 40 % of its setting and the tail dying away,
doppler ratios for every case and heard (zero crossings of a 440 Hz tone on
a closing source), occlusion in dB against gain and filter, the distance
curves, stealing the quietest voice, the pause snapshot.
`tests/test_rhythm.odin` covers the stream's clock, sample-exact scheduling,
the limiter and priority stealing. `audio_reverb_measure_rt60(preset)`
measures a preset's decay (an impulse, Schroeder backward integration, T30
doubled).

## Gaps

- No HRTF or height cues: direction is stereo pan only; sources behind
  sound like sources in front.
- Occlusion is one value per source from one ray; no diffraction around
  corners, no transmission per material.
- The reverb is a small comb / all-pass design: convincing for rooms and
  halls, not a convolution of measured spaces; early reflections are not
  modelled from geometry.
- Doppler is computed per frame (pitch steps at the frame rate, smoothed by
  the interpolating resampler), not per sample.
- Sounds played through SDL_mixer directly (`game_sfx`, `audio_mixer_play`)
  are not placed, filtered or snapshotted; move a sound to the stream to get
  those.
