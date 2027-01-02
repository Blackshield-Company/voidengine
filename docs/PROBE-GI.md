# Probe GI and live reflection probes

Two systems extend the env lighting (`env_light` in `src/core/gl3d_env.odin`):

- **Probe GI**: a dynamic irradiance probe grid (`r3d_probegrid.odin`, `gl3d_probegrid.odin`). Light bounces off
  the scene's static geometry, updates when the scene changes, and inside the grid replaces the flat sky ambient
  and the baked bounce volume.
- **Live reflection probes**: box probes captured on the GPU a cube face at a time (`gl3d_refprobe.odin`) into the
  same slots as the baked reflection probes. There are now four slots, blended by influence, with the sky shown
  through openings and outside every box.

Both have per-tier settings that the auto-quality governor ([AUTO-QUALITY](AUTO-QUALITY.md)) switches at runtime.
`examples/tactics3d` uses both (`gi.odin`).

## How the probe grid works

A grid is a world-space lattice of probes (`R3D_Probe_Grid`, set up by `r3d_probegrid_init(&g, bmin, bmax,
spacing)`). Each probe (`R3D_Probe`) stores:

- **Irradiance** as first-order spherical harmonics per colour channel (L0 plus L1 along x, y and z: 12 floats).
  Irradiance over π in direction n is `0.282095·c0 + (2/3)·0.488603·dot(c1, n)` (`r3d_sh1_irradiance`).
- **Visibility** in six axis lobes (+x, −x, +y, −y, +z, −z): the mean hit distance and the mean squared hit
  distance of the rays in that lobe, weighted by cos⁴ to the axis and clamped at `max_dist` (default 2 × spacing).

**Tracing** (CPU, on the job workers through `Job_System`): each probe shoots `rays` directions from a Fibonacci
sphere against an `R3D_Tri_Mesh` (the BVH the bounce bake uses).

- A ray that hits a front face returns that surface's outgoing radiance (`r3d_bake_radiance_indirect`):
  - the albedo times the sun with its shadow ray
  - the bake's local lights with their visibility
  - emissive materials (`R3D_Bake_Env.emissive`)
  - the grid's own current irradiance at the hit, which adds bounces
- A ray that misses sees the sky ambient, `a + b·d.y`, where `a` and `b` come from the live hemisphere colours
  (`r3d_probe_sky`). An open probe therefore reproduces the plain sky ambient, and a probe under a roof loses it.
- A probe with more than a quarter of its rays on back faces is inside geometry. It is flagged and excluded, so it
  never darkens a wall.

**Full update** (`r3d_probegrid_bake(&jobs, &g, &mesh, &bake_env, bounces = 2)`) traces every probe once per bounce.
Each pass reads the previous pass's result, so two passes give two bounces. It runs at load time; the tactics3d
yard takes 7 ms (Low), 71 ms (High) or 105 ms (Ultra).

**Incremental update** (`r3d_probegrid_update(&jobs, &g, &mesh, &bake_env, camera_pos) -> traced`) retraces at most
`budget` probes per frame, picked by `r3d_probegrid_schedule` in this order:

1. probes marked dirty, up to half the budget. Mark them with `r3d_probegrid_mark_dirty(&g, center, radius)`; the
   probes around a bake light that is added, moved, recoloured or removed are marked automatically. A sun change
   marks nothing here and converges through the rotating slice; over a streamed world, `world_gi_update` marks the
   whole grid when the sun or the sky ambient changes (see below).
2. stale probes within `near_radius` of the camera, up to a quarter
3. a rotating cursor through the rest, so every probe is revisited

New values blend over the old with `hysteresis` (0.8 keeps 80 % of the old value per retrace). A sun move, a moved
light or a destroyed wall converges over a few dozen frames instead of in one hitch.

With `rotate` on, each trace turns its ray set by a rotation hashed from `(seed, frame, probe)`. Noise averages out
over frames, and runs stay deterministic: the update reads the grid read-only inside the `parallel_for` and writes
after it, and serial and threaded runs are byte-identical (`test_probegrid_incremental`).

**Moving and resizing**:

- `r3d_probegrid_follow(&g, center)` re-centres the lattice in whole cells and keeps the probes that are still
  inside.
- `r3d_probegrid_resize(&g, spacing, rays)` rebuilds the lattice over the same extent. Each new probe is seeded
  from the nearest old one, so the light holds while the new probes are traced.

### Shading

`env_probegrid` in GLSL and `r3d_probegrid_eval` on the CPU (the same arithmetic) blend the eight probes of the
cell around the shading point. The point is first offset by `normal_bias` (0.25 × spacing) along the normal. Each
probe's weight is:

```
trilinear × (wrap(dot(dir_to_probe, N))² + 0.2) × visibility
```

Visibility is a Chebyshev test in the lobe facing the shading point. With the distance d to the point, and the
stored mean μ and variance σ² = mean² − μ² in that lobe:

```
p = d <= μ ? 1 : σ² / (σ² + (d − μ)²)
```

This is done per lobe and cubed (to sharpen it), then blended across the six lobes by weights a⁴, where a is the
direction's component along each axis.

Blending moments across lobes before the test would invent variance. That is what let light through walls in an
earlier version, and `test_probegrid_weights_wall` now guards against it.

The weights are normalised; probes without data or inside geometry get weight 0. In `env_light` the grid's
irradiance (times AO) replaces the sky ambient and the bounce volume's diffuse:

```
ind = mix(sky_ambient·occlusion + bounce·ao, grid·ao, coverage)
```

`coverage` fades to 0 over `edge_fade` metres at the grid's border (default: one spacing). Specular is unchanged: the reflection probes,
SSR and the sky still provide it.

### On the GPU

`gl3d_env_set_probe_grid(&env, &g, strength = 1, edge_fade = 0)` uploads when `g.version` or the size changed.
There are two modes, picked from `g.no_visibility`:

| Mode | Texture | Fetches per pixel | Tiers |
| --- | --- | --- | --- |
| Visibility | `u_pgrid` (unit 22): RGBA16F 2D, 6 texels per probe (3 SH texels, 3 for the 6 lobes' moments) | up to 8 × (3 + 3); invalid probes skipped with a flag in texel 0 | High, Very high, Ultra |
| Filtered | `u_pgrid3` (unit 25): RGBA16F 3D, `res.x × res.y × 3·res.z`, one SH slab per channel, hardware trilinear | 3 | Performance, Low, Medium |

The filtered pack (`r3d_probegrid_pack_filtered`) fills invalid probes from valid neighbours (up to 4 dilation
passes), so hardware filtering never blends in black. It has no visibility test, so light can leak through walls
thinner than the spacing. That is the price of the cheap tiers.

Switching mode frees the other texture. The Env block gains `pg_origin`, `pg_res` and `pg_p`. `pg_p` holds the
normal bias, the strength, the edge fade (default: one spacing) and the mode (1 visibility, 0 filtered).

## Live reflection probes

Live probes are captured on the GPU, time-sliced over frames:

```odin
live: ve.GL3D_Refprobe_Live
ve.gl3d_refprobe_live_add(&live, slot, center, box_min, box_max, fade)   // a world-space box, unrotated
ve.gl3d_refprobe_live_set_quality(&live, face_size, interval, &env)      // per tier; size 0 stops and clears the slots
// each frame, after the shadow passes and before gl3d_begin_frame:
if ve.gl3d_refprobe_live_begin(r, &env, &live) {
    draw_scene()   // the game's opaque geometry, no sky, no UI
    ve.gl3d_refprobe_live_end(r, &env, &live)
}
ve.gl3d_refprobe_live_destroy(&live)
```

- `r3d_refprobe_schedule_next` decides which face, if any, is due. With `interval` 1 one face is drawn per frame,
  so a full cube takes 6 frames; with 4, one face every 4 frames.
- `gl3d_refprobe_face_camera` gives the face camera: a little wider than 90° (fov 2·atan(1.06)).
- The face renders into an RGBA16F 2D target with alpha cleared to 0. The forward pass writes alpha 1, so
  uncovered texels (openings, the sky) keep coverage 0. A resolve shader then maps every cube texel back through
  the face camera into the capture cube.
- During the face, the Env block has SSR, SSGI, the clustered lights and Hi-Z turned off: no last-frame
  screen-space data from the wrong view. The block is restored afterwards.
- After face 5, the capture cube gets its mips and goes through the GGX prefilter the baked probes use (cached
  program, storage reused while the size holds) into env slot `slot`.
- A new size restarts the cube, and the slot keeps the old one until the new one is in.
- `gl3d_refprobe_live_capture_now` captures a whole cube at once, for loading screens.

**Selection and blending**: `env_light` evaluates the four slots (units 19, 20, 23 and 24):

- Each slot's weight is 1 inside its box, falling to 0 over `fade` metres outside.
- Each lookup is box-projected (parallax-corrected).
- The sum `Σ rgb·w / Σ w` replaces the sky reflection with `min(Σ w, 1)`, so overlapping probes normalise past 1.
  Where the probes' coverage is below 1, the sky shows through.
- SSR still wins on hits.

On the CPU, `r3d_refprobe_blend(p, boxes, weights) -> sky` mirrors the weights, and
`r3d_refprobe_select(boxes, p, out)` lists the slots that touch a point, nearest first.

Slots 2 and 3 need 26 texture units (`GL3D_ENV_UNITS_NEEDED`). Below that, `gl3d_env_units_ok()` is false and
those slots, and the probe grid, refuse to bind.

## Tiers

`R3D_PROBE_TIER_SETTINGS` maps each auto-quality tier to a `R3D_Probe_Settings`. `r3d_probe_settings(look_tier)`
maps the look tiers: low → Low, medium → Medium, high → High and epic → Ultra.

| Tier | Spacing × base | Rays | Budget / frame | Hysteresis | Shading | Live refl. face / interval |
| --- | --- | --- | --- | --- | --- | --- |
| Performance | 2 | 24 | 8 | 0.85 | filtered | off |
| Low | 2 | 32 | 16 | 0.85 | filtered | off |
| Medium | 1.5 | 48 | 24 | 0.8 | filtered | 64² / every 4th frame |
| High | 1 | 64 | 32 | 0.8 | visibility | 64² / every 2nd frame |
| Very high | 1 | 64 | 48 | 0.8 | visibility | 128² / every frame |
| Ultra | 1 | 96 | 64 | 0.8 | visibility | 128² / every frame |

`r3d_probegrid_apply_settings(&g, s, base_spacing)` applies a tier at runtime:

- It resizes the grid, seeding the new probes from the old, and sets the budget, hysteresis and shading mode.
- Nothing is rebaked; the new lattice converges through the incremental updates.
- The next `gl3d_env_set_probe_grid` reallocates the texture and frees the old mode's.
- `gl3d_refprobe_live_set_quality` frees the capture targets on a size change; at size 0, given the env, it also
  clears the slots.

Checked with `tactics3d --tier high --bench 600 --tier-cycle 20 --size 2560x1440` on the RX 9070 XT. The run switches
Low → Medium → Ultra every 20 frames, 30 switches in all.

- A switch costs at most 0.05 ms on the CPU.
- The worst frame stays within the scene's own jitter. Without cycling, the worst frame is 8.2 ms against a
  4.0 ms average with GI and reflections, and 5.7 ms against 2.4 ms with both off.
- Resident memory grows by the same amount with GI and reflections on as with both off (+89 MB over 600 frames;
  see KNOWN-GAPS). The probe update, bake and upload release their per-frame temp scratch.

## Cost

Measured with tactics3d, offscreen, seed 1, `--bench 300`: the mean over 300 frames after a 60-frame warm-up, with
the frame cap and vsync off.

- Update is the CPU time of the probe update plus the upload, per frame.
- Capture is the CPU side of a live face.
- The grid covers the 32 m yard plus margins (37 × 4 × 37 m, base spacing 2 m). There is one live probe over the
  steel deck.

Use `SDL_HINT_EGL_DEVICE=1` to put the offscreen context on the discrete GPU. The default device is the CPU's iGPU.

**RX 9070 XT, 2560×1440** (the roadmap's reference):

| Tier | Off | GI | GI + live refl. | Probes | Load bake | Update | Capture |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Low | 1.69 ms | 2.04 ms (+0.35) | 2.04 ms (+0.35) | 242 | 7.5 ms | 0.56 ms | — |
| Medium | 1.98 ms | 2.64 ms (+0.66) | 2.80 ms (+0.82) | 588 | 23 ms | 0.90 ms | 0.06 ms |
| High | 2.70 ms | 4.44 ms (+1.74) | 4.34 ms (+1.64) | 1200 | 71 ms | 1.43 ms | 0.12 ms |

**Radeon 610M iGPU, 1100×620** (a weak GPU):

| Tier | Off | GI | GI + live refl. | Update |
| --- | --- | --- | --- | --- |
| Low | 10.27 ms | 10.86 ms (+0.59) | 10.86 ms (+0.59) | 0.63 ms |
| Medium | 14.12 ms | 14.74 ms (+0.62) | 15.00 ms (+0.88) | 0.98 ms |
| High | 27.55 ms | 33.63 ms (+6.1) | 33.90 ms (+6.4) | 1.51 ms |

On the discrete GPU most of the cost is the CPU update: the main thread waits while the workers trace the frame's
probes. The GPU side is a few tenths of a millisecond. High stays inside the roadmap's GI budget (≤ 2.5 ms).

On the iGPU the High row's 8-probe visibility shading is the cost (+4.5 ms of GPU). That is why the filtered mode
exists, and why auto quality moves a weak GPU to it.

Ultra (96 rays, 64 probes a frame), which the epic look tier uses, costs about 3.6 ms of CPU update on the same
machine.

## Hooking a game

```odin
// load: the static triangles (instances included) and the bake lighting
tris := make([dynamic]ve.R3D_Tri); albedo := make([dynamic][3]f32)
ve.r3d_bake_add_model(&tris, &albedo, &level_model, linalg.MATRIX4F32_IDENTITY)
mesh := ve.r3d_tri_mesh_build(tris)
bake := ve.R3D_Bake_Env{albedo = albedo[:]}
ve.jobs_init(&jobs)
s := ve.r3d_probe_settings(look_tier)
ve.r3d_probegrid_init(&grid, bmin, bmax, BASE_SPACING * s.grid_scale, s.rays)
grid.budget, grid.hysteresis, grid.no_visibility = s.budget, s.hysteresis, !s.visibility

// each frame, after gl3d_env_update
bake.sun_dir, bake.sun_color = r.sun.direction, r.sun.color
bake.amb_up = ve.gl3d_env_ambient(r, &env, {0, 1, 0})
bake.amb_down = ve.gl3d_env_ambient(r, &env, {0, -1, 0})
if !baked { ve.r3d_probegrid_bake(&jobs, &grid, &mesh, &bake); baked = true }
else      { ve.r3d_probegrid_update(&jobs, &grid, &mesh, &bake, cam.position) }
ve.gl3d_env_set_probe_grid(&env, &grid)
ve.gl3d_env_upload_uniforms(&env)

// when the scene changes (a wall breaks): rebuild the mesh, then
ve.r3d_probegrid_mark_dirty(&grid, where, radius)

// on a quality change
ve.r3d_probegrid_apply_settings(&grid, ve.r3d_probe_settings_for_tier(tier), BASE_SPACING)
ve.gl3d_refprobe_live_set_quality(&live, s.refl_size, s.refl_interval, &env)
```

Guidelines:

- Keep the grid tight around the playable space. Its cost is the probe count, and the shading only applies
  inside it.
- Base spacing: about the size of the smallest wall you do not want light to leak through (2 m in tactics3d).
- Moving characters stay out of the mesh. They receive GI but do not cast it.
- Put a live probe where a reflective surface would otherwise show only the sky, and make its box the room or
  patch around it (the parallax proxy). A box much larger than the space puts reflections in the wrong place.

tactics3d:

- `--gi on|off`, `--refl on|off` and `--tier low|medium|high` select what runs; `--view deck` is a low camera
  across the steel deck.
- `--bench N` prints frame, GPU, update and capture times; `--tier-cycle N` (with `--bench`) checks runtime tier
  changes.
- A shot prints a `TACTICS3D gi=...` line with the grid and capture stats.

## Streamed worlds (world_gi.odin)

Genre Phase 8 ([OPEN-WORLD](OPEN-WORLD.md)) puts the grid over a `World_Stream`. `world_gi_init(&gi, &ws, &jobs,
spacing, size)` makes one grid that follows the camera; `world_gi_update(&gi, &ws, cam, sun_dir, sun_color,
amb_up, amb_down)` each frame:

- builds the tracing mesh from the loaded cells under the grid (terrain at a coarser step with albedo from the
  splat, a box per prop) and rebuilds it when a cell under the grid streams in, streams out or changes (an edit
  bumps the cell's version); only that cell's probes are marked dirty;
- marks the whole grid when the sun direction, sun colour or sky ambient moves past a small threshold, so a new
  hour or a new weather relights in about a grid's worth of budget;
- follows the floating origin: a rebase shifts the grid and the mesh without relighting.

`World_Refl` / `world_refl_update` keep two live reflection slots leapfrogging the camera, re-centring the older
one when the camera is `move` metres from the newest capture; the env blends the two boxes, so reflections
crossfade. `world_lab --view gi --hour H` shows it and `world_lab --gi-bench` measures it: on a Ryzen 7 9800X3D
with a 33 x 9 x 33 grid at 4 m and a budget of 128, the update is 0.9 ms at p50 while travelling at 80 m/s, a
relit cell costs about 28 ms of tracing spread over frames on 4 workers, an edit relights in about 135 frames and
a new hour in about 154. Tests: `tests/test_world_gi.odin`.

## Tests

`tests/test_probegrid.odin`:

- **SH projection and evaluation**: a constant sky, a directional lobe.
- **Wall leak**: a probe behind a wall gets almost no weight.
- **Incremental convergence**: under 3 % from the full bake within 400 frames, and a dirty probe moves in one
  frame. Serial and threaded rotated runs are byte-identical.
- **Schedule**: dirty first, near-camera, the cursor.
- **Tiers**: the table, the look mapping, light kept across a resize.
- **Follow**, plus the **texel packing of both modes**.

Other files:

- `tests/test_refprobe.odin`: the live schedule, and blend and select.
- `tests/test_irradiance.odin`: the Env block's std140 layout.

## Limits

See [KNOWN-GAPS](KNOWN-GAPS.md#probe-gi-and-reflection-probes). In short:

- **Vulkan**: shader port only. It neither uploads the grid nor captures live probes.
- **Live captures**: no clustered lights, SSR or SSGI in them.
- **Filtered mode**: no visibility test.
- **Probes**: CPU-traced against static triangles; probe boxes are axis-aligned.
