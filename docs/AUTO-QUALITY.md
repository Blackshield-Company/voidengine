# Auto quality

`src/core/quality_auto.odin` is a frame-time governor: it watches frame times and steps the render quality down
when frames run long and back up when there is room to spare. The decision logic (`r3d_quality_auto_frame`) is pure
and allocation free, so it is tested on synthetic frame streams without a GPU. `gl3d_quality_apply` puts the
resulting tier on the GL renderer.

## Tiers

Six tiers combine the look tiers (`look3d.odin`: shadows filtering, SSAO, TAA, volumetrics) with the render scale
(`gl3d_upscale.odin`: Lanczos-2 + RCAS upscaling to the window):

| Tier | Look tier | Render scale |
| --- | --- | --- |
| Ultra | high | 1.00 |
| Very high | high | 0.77 |
| High | medium | 1.00 |
| Medium | medium | 0.67 |
| Low | low | 0.59 |
| Performance | low | 0.50 |

`R3D_QUALITY_TIERS` holds the table; `R3D_QUALITY_TIER_NAMES` holds the names players see.

Probe GI and live reflection probes have their own row per tier (`R3D_PROBE_TIER_SETTINGS`: spacing, rays, budget,
visibility, reflection face size and interval). A game applies it with `r3d_probegrid_apply_settings` and
`gl3d_refprobe_live_set_quality` when the tier changes, without a rebake. See [PROBE-GI](PROBE-GI.md#tiers).

## How it decides

- **Input:** each frame, the CPU frame time and (when the GL context has timer queries) the GPU frame time.
  `r3d_quality_profiler_sample()` reads both from the profiler that `engine_run` and `gl3d` already feed.
- **Window:** the last 120 frames in a fixed array. Every quarter window (30 frames) a check takes p50 and p95 of the
  CPU frame time and p95 of the GPU time.
- **Budget:** `1000 / target_fps`. The target is the settings' `target_fps`, else the display refresh, else 60.
- **Step down:** p95 > budget x 1.15 with the window full, confirmed by 2 checks in a row.
- **Step up:** p95 < budget x 0.75, the GPU p95 (when known) under budget x 0.8, confirmed by 4 checks in a row,
  and no sooner than two cooldowns after the last step down (no ping-pong).
- **After a step:** the window clears and a 4 s cooldown starts. Each step moves one tier and stays inside
  `min_tier ..= max_tier`.
- **Pauses:** `r3d_quality_auto_set_hidden(q, true)` while the window is minimised or hidden. `r3d_quality_hitch(seconds)`
  (or `r3d_quality_auto_hitch(q, seconds)`) drops the window and ignores the next seconds; call it around a level load,
  streaming burst or shader build.
- **Reason:** every step records one, for example `p95 26.0 ms > 19.2 ms budget, GPU-bound: down to Very high`.
  "GPU-bound" means the GPU p95 is at least 85 % of the frame p95; otherwise the reason says "CPU-bound" or "GPU time
  unknown". `gl3d_quality_apply` logs it once (`quality: Very high (...)`), and the readout shows it.

All the numbers above are fields on `R3D_Quality_Auto` (`window`, `cooldown`, `down_ratio`, `up_ratio`,
`gpu_headroom`, `confirm_down`, `confirm_up`) and can be changed after `r3d_quality_auto_init`.

## Settings

`Game_Settings` (`settings.cfg`, `game_settings.odin`) holds:

```
quality auto            # auto | fixed | off
quality_tier high       # the tier for fixed
quality_min performance # Auto never goes below ...
quality_max ultra       # ... or above
target_fps 0            # 0 = the display refresh (60 when unknown)
```

- **Auto:** the governor runs, clamped to `quality_min ..= quality_max`.
- **Fixed:** holds `quality_tier`; the governor is off.
- **Off:** the governor and `gl3d_quality_apply` leave the quality alone (native size); the game's own look tier
  stands, and the game re-applies it.

Older settings files without these lines read as Auto, Ultra max, target 0. `game_menu_enable_quality(&menu)` adds a
**Quality** row to the shared Settings page with the choices Auto, Ultra, Very high, High, Medium, Low, Performance
and Off. A change sets `Game_Menu_Result.quality`, and the game then calls `r3d_quality_auto_configure`.

## Hooking a game

```odin
// init, once the window and the renderer are up and the menu has loaded settings
ve.r3d_quality_auto_init(&g.quality, .Ultra)                 // start where the game's look is
ve.r3d_quality_auto_configure(&g.quality, g.menu.settings, refresh_hz)
ve.gl3d_quality_apply(g.r, &g.env, g.look, &g.quality, out_w, out_h)

// each frame
cpu, gpu := ve.r3d_quality_profiler_sample()
if ve.r3d_quality_auto_frame(&g.quality, cpu, gpu, dt) || g.quality.changed {
    ve.gl3d_quality_apply(g.r, &g.env, g.look, &g.quality, out_w, out_h)
}

// window events: resized -> apply again with the new size; minimised / restored -> set_hidden
// the Settings page: if res.quality { r3d_quality_auto_configure(...); gl3d_quality_apply(...) }
// a debug key: ve.r3d_quality_draw_readout(&ui, &g.quality, x, y, scale)
```

Under a render scale below 1 the frame (`r.width` x `r.height`) is smaller than the window (`gl3d_output_size`). Mouse
picking must scale window pixels to frame pixels, menus need the matching `view_scale`, and screenshots read
`gl3d_read_output`. tactics3d (`examples/tactics3d/intro.odin`, `window_to_frame`) shows all three. The readout line is
`Quality Auto: Very high  scale 0.77  p50 25.6  p95 26.0 / 16.7 ms  GPU p95 25.3`, followed by the last reason. In
tactics3d, F3 toggles it and `--shot F.ppm --quality-readout` renders it offscreen.

## Scale knobs (heavy scenes)

Scenes with thousands of units (genre Phase 6, [SCALE.md](SCALE.md)) cost more than the render tier alone covers. The
same governor, with the same window, confirmations, cooldowns and no-ping-pong rule, also sets these knobs from its tier
(`src/core/quality_scale.odin`, table `R3D_QUALITY_SCALE`):

| Tier | Instance LOD distances | Pose rate | Shadow casting LODs | Crowd steered every | Crowd neighbours | Particles per emitter | Heavy shadow cascades |
|---|---|---|---|---|---|---|---|
| Performance | x0.45 | 1/4 | 1 | 3 frames | 5 | 64 | 1 |
| Low | x0.6 | 1/2 | 1 | 2 frames | 6 | 128 | 2 |
| Medium | x0.8 | 1/2 | 2 | 2 frames | 8 | 192 | 2 |
| High | x1.0 | full | 2 | every frame | 10 | 256 | 3 |
| Very high | x1.25 | full | 3 | every frame | 12 | 384 | 4 |
| Ultra | x1.5 | full | 4 | every frame | 16 | 512 | 4 |

- Instance LOD distances scale `Inst_Set.lod_scale`: units drop to the reduced mesh, the coarser pose step and the
  rigid box closer to the camera.
- Pose rate is `Inst_Set.pose_scale`: baked pose frames on multiples of 2 or 4, so distant units animate in coarser
  steps.
- Shadow casting LODs is `Inst_Set.shadow_lods`: `gl3d_inst_draw(..., shadow = true)` skips the far LODs.
- Crowd steered every N frames: `crowd_pacer_due(&pacer, k.crowd_every, dt)` says when to call `crowd_step`, with the
  skipped frames' time summed (capped at 0.1 s).
- Crowd neighbours is `Crowd.max_neighbors` on the grid path.
- Particles per emitter is `ParticleEmitter.max_particles`.
- Heavy shadow cascades is how many CSM cascades a scene with instanced crowds redraws per frame (the scale lab and
  the horde and city starters use it).

```odin
k := ve.r3d_quality_scale(&g.quality)          // the knobs of the current tier (Off: the High row)
ve.r3d_quality_scale_apply_inst(k, &g.inst)
ve.r3d_quality_scale_apply_crowd(k, &g.crowd)
if dt_step, due := ve.crowd_pacer_due(&g.pacer, k.crowd_every, dt); due { ve.crowd_step(&g.crowd, dt_step) }
```

The heavy-scene starters (`--kind city`, `--kind horde`) and the scale lab run the governor in Auto by default. The
Settings page locks it: Fixed holds one tier and its knobs, Off leaves the game's own quality (the knobs use the High
row). The quality overlay in the scale lab (`--view quality`) shows the tier, p50 / p95 against the budget, the last
reason and the knob values.

How the starters use the knobs:

- The horde and city feed the governor their frame time (no GPU timer: `gpu_ms = -1`) only while a round is being
  played, not on menus.
- They apply the instance knobs and the heavy cascades every frame. The HUD shows the mode, the tier and the
  instancing stats.
- The horde steers its crowd at a fixed 15 Hz inside the simulation instead of through `Crowd_Pacer`, so a seed
  plays the same at every tier; only the drawing follows the tier.
- Shots lock the tier at High (Fixed) so a seed gives the same picture.
- `--bench` runs the governor on measured frames (glFinish) while the good pilot plays. On integrated graphics the
  horde steps from High to Performance as the foes reach 420, and the city steps up to Very high while small and back
  to High near 2,400 instances (numbers in [SCALE.md](SCALE.md)).

## Checks

`tests/test_quality_auto.odin` covers the following, all on synthetic streams:

- Sustained slow frames step down once per cooldown and never below the floor.
- Fast frames step up only after the confirmations, and not at all with a busy GPU.
- A noisy stream on the threshold, and a lower tier fast enough to want back up, do not oscillate.
- Fixed and Off never move.
- Hidden and a hitch pause the governor.
- The settings fields and the menu's choice row round-trip.
- The scale knobs (`tests/test_quality_scale.odin`): every tier is at least as expensive as the one below. A synthetic
  heavy scene of 4000 units starts over budget at Ultra, steps down to a tier that fits within the first minute and
  then holds for two minutes of noisy frames: no step up and no oscillation. When the army shrinks, the governor
  climbs back. Fixed locks the knobs, and the crowd pacer sums and caps its time.
