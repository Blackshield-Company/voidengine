# Void Engine audit (3D-5, feat/3d-core)

Prioritised work list from a read of `src/core`, `examples/templar_valley`, `studio/`, the 3D roadmap and the
3D-5 live playtest notes. Severity: **H** = visible bug or blocker, **M** = clear feel/quality gap, **L** = polish.
Effort: S (< 1 h), M (half day), L (days). Baseline at audit time: `make check` clean, 230 tests, `--fixture all`
FIXTURE PASS (8 routes).

## Status after this run

Done: I2 (pad X), I3 (live-play zoom), I4 (input combine), I5 (debug keys on foot), R1 (look presets, grade, tiers),
R2 (SSAO), R3 (split-sum sky IBL), R4 (FXAA), E2 (command layer), E3 (plugin manifest), 2D5 (hot reload state), 2D3 core (input action map).
I1 checked (no sim or pose bug; see I1). C1 is not a gap: `kcc3d.odin` already has 0.1 s coyote time and a 0.1 s jump buffer. Open: R6, R7 (starters only), A1 (seated legs only). Closed in Phase A: E4 (`make studio-check`); 2D4 (positional footsteps and hooves, fca2e47); I7, D1, 2D1; 2D6 (sprite batch, tilemap and particle tests existed; tests/test_parallax.odin adds parallax layers + repeat and particle cap / gravity); R5 (`env_volumetric`: shadowed single-scattering shafts through the cascades, medium and up, RENDERING-LOOK.md); P1 (riding bench CPU submit 24.4 -> 0.65 ms at 2560x1440 high after the mantle settle fix, ring-buffered joint palettes and instances, far-cascade stagger: notes bench/final-*); E1 (studio editor MVP over the edserver JSON protocol, live link, EDITOR-ROADMAP.md E-1/E-2).

## Interactive `--onfoot` vs the deterministic routes

The interactive path is `main.odin` frame -> `onfoot_interactive` (onfoot_play.odin) -> fixed 60 Hz accumulator ->
`onfoot.step_with_ride` (onfoot/ride.odin) -> `onfoot_pose`. Differences from the scripted routes:

| # | Finding | Sev | Effort | Refs |
|---|---|---|---|---|
| I1 | **"World rotates while A is held / parked horse moves" (playtest 3D-5, build 1812829, Xbox 360 pad connected).** Checked headless: `tests/test_onfoot_interactive.odin` drives `step_with_ride` exactly as the interactive frame does (keyboard A through the radial deadzone, run held for half, 10 s) on the fixture course with a parked horse 2 m away: follow-camera yaw stays bit-identical, the rider never leaves `On_Foot`, the horse does not move and its anim key never reaches gallop. `background()` (snap/zoom cycling) is only called from scripted Go/Ride ops, never from `step_with_ride`, so it was not the cause even before c8ca806. Comparing live shots b00 and b02 (A held 4.5 s) the camera yaw is unchanged (trees, shadows and the house keep their orientation); the view translates as the knight strafes left, and at 55 deg pitch the parallax of tall trees and the house reads as a rotation. The camera yaw can only change on Q/C, LB/RB or a right-stick flick past 0.65, so a drifting pad stick is the one remaining live cause (one 45 deg snap per flick). **Horse pose:** in b00 the parked horse looked like it was mid-gallop. The sim keeps it on the idle key (test above), the horse pose path (`onfoot_horse_pose`) is unchanged since the playtest build, and the Job 1 close-up `playtest-3d5/legs-after/stand-34.png` (same spawn, same interactive horse) shows the Idle clip standing normally; from 55 deg above at 14 m the idle stance's spread legs and lowered neck foreshorten into a stretched shape. Not a bug; the closer live-play zoom (I3) makes the pose readable. | H | done (test + check) | onfoot_play.odin:491-571, onfoot/ride.odin:172, follow3d.odin |
| I2 | Gamepad X = run AND gait-up AND mount when near a horse: running past the horse with X held mounts by accident. Fix: X only mounts from a standstill (stick idle); Y / E stay the interact buttons. | H | S | onfoot_play.odin:604 |
| I3 | Default on-foot camera (55 deg, zoom 14, min 8) makes the knight ~25 px tall at 1100x734; zoom-out to 20 makes him near invisible. Needs a closer on-foot default/min zoom (Godot parity constants live in follow3d.odin and are fixture-checked, so this changes route thresholds deliberately). | H | M | follow3d.odin R3D_FOLLOW_ZOOM_*, onfoot_play.odin:437 |
| I4 | Keyboard + pad are summed before the deadzone; `r3d_radial_deadzone` clamps length to 1 first, so W+D is unit length (OK) but kb+stick can cancel. Prefer "largest wins" over sum. | L | S | onfoot_play.odin:576-581, kcc3d.odin:64 |
| I5 | The global debug keys (F fly, 1/2/3 legacy gait, Z/X orbit zoom) still run in `--onfoot`; `1/2/3` writes `g.gait` that `onfoot_pose` overwrites, `F` sets `use_fly` with no effect until on-foot ends. Gate them off when `g.of.active`. | M | S | main.odin:770-790 |
| I6 | Checked: an interact press away from the horse runs `r3d_ride_step` (which records the refusal reason) and then the normal on-foot step in the same tick, so the knight does not freeze (`test_onfoot_refused_interact_preserves_on_foot_step`, plus `test_onfoot_interact_away_from_horse_keeps_moving`). Not a bug. | - | - | onfoot/ride.odin:176 |
| I7 | Rows are cleared every 4096 steps in play to bound memory; telemetry still runs every tick in play (CPU cost, no consumer). Add a "no telemetry" flag for play. **Done (Phase A):** `Run.no_telemetry`, set by live play. | L | S | onfoot_play.odin:653 |

## 3D

| # | Area | Finding | Sev | Impact | Effort | Refs |
|---|---|---|---|---|---|---|
| R1 | Rendering | Look constants scattered in `setup_lighting`; no presets, no grade beyond saturation/vignette/grain, no quality switch. (Done this pass: `look3d.odin`.) | H | Art direction | M | main.odin setup_lighting, gl3d.odin composite |
| R2 | Rendering | No SSAO/GTAO; ambient is hemisphere-only, so contact areas (feet, wall bases, under eaves) float. | M | Realism | M | gl3d_env.odin, gl3d_pbr.odin |
| R3 | Rendering | No IBL: specular ambient is a sky-tinted constant; no prefiltered env/irradiance from the analytic sky. | M | Realism (metal armour) | M | gl3d_env.odin:182-213 |
| R4 | Rendering | No anti-aliasing except `--ssaa` for shots; foliage and thin geometry shimmer. FXAA in the composite is cheap. | M | Look | S | gl3d.odin composite |
| R5 | Rendering | Fog in-scatter is the only "god ray"; no volumetric shafts / shadowed in-scatter. | L | Look | L | gl3d_env.odin env_apply_fog |
| R6 | Rendering | Bloom is single-level threshold + blur; fine for now. | L | | S | gl3d.odin |
| R7 | Rendering | Closed for Templar Valley, which runs on Vulkan too. Open: `Scene_Gfx` and the starters are GL-only. | M | Portability | L | vk3d.odin |
| A1 | Animation | Landing half closed (8654eb6, before Phase A): ground IK runs through the landing squash; tests test_king3d_ground_ik_landing_squash_flat / _slope_25. Still open: seated leg angles are hand-tuned (Job 1 open gaps). | L | | S | king3d.odin, main.odin seat_pose |
| C1 | Controller | No coyote time / jump buffer audit in the interactive path (pending_jump is consumed next tick only). | M | Feel | S | kcc3d.odin, onfoot_play.odin |
| C2 | Camera | Zoom range 8-20 m tuned for Godot parity, too far for a 1080p window (see I3). | H | Readability | M | follow3d.odin |
| D1 | Riding | Gait-down on pad B is also handled outside `r3d_ride_step` (applied directly to the horse in onfoot_interactive) -> two code paths for gait. **Done (Phase A):** `gait_down` on `R3D_Horse_Input` / `R3D_Ride_Input` (last field, backward compatible), applied at the top of `r3d_horse_step_fixed`. | L | API | S | onfoot_play.odin:631 |
| P1 | Perf | Telemetry rows, per-frame `context.temp_allocator` use and 34 879 props gathered per frame on the CPU; measure with `--bench-onfoot` on synthesis. | M | FPS | M | main.odin draw_world |
| T1 | Tests | Interactive path had no test (added I1 test). Renderer GL code is untested (only CPU mirrors). | M | | S | tests/ |

## 2D

| # | Area | Finding | Sev | Effort | Refs |
|---|---|---|---|---|---|
| 2D1 | Renderer | 2D path is SDL_Renderer based; SDL merges consecutive same-texture copies, which interleaved textures and per-sprite colour mods break, and `tilemap_render` drew every tile of the map each frame. Done: `sprite_batch.odin` (opt-in: view culling incl. rotated sprites, stable (layer, texture) sort so each layer issues one run per texture or one per atlas, redundant colour/alpha mod calls skipped, stats: submitted/culled/drawn/runs/mod_calls) and `tilemap_visible_range` + `tilemap_render(..., view_w, view_h)` culling to the screen. Tests in tests/test_sprite_batch.odin. **Done (Phase A):** `sprite_render` goes through a keep-order batch (viewport + 64 px margin, submission order kept), `sprite_render_batched(scene, batch, layer)` for explicit layers, counting sort over (layer, texture) keys (10k sprites: 0.73 -> 0.062 ms), shmup on the batch (bullets layer 1, enemies layer 2). | L | M | sprite_batch.odin, tilemap.odin |
| 2D2 | Physics | Checked: `body_move` sub-steps every move at a quarter tile, so fast bodies do not tunnel; slopes, one-way and snap-down are covered by tests. No change needed. | - | - | collision2d.odin:334 |
| 2D3 | Input | No action map / rebinding: games hard-code keys and pad buttons (the pad X conflict in I2 came from that). Done: `input_actions.odin` (named actions, key + pad bindings, rebinding, text save/load, conflict listing). Next: move templar_valley and the 2D examples onto it. | M | M | input_actions.odin |
| 2D4 | Audio | Correction: an `AudioEngine` exists in engine.odin (initialised at startup). Done: positional audio in `audio_spatial.odin`: listener (default or from an `R3D_Camera`), inverse-distance-clamped attenuation with a faded earshot edge, equal-power pan by listener orientation, `audible` = the "within earshot" flag the playtest trace needs; `audio_play_sound_at` / `audio_update_channel_at` apply it through SDL_mixer volume + panning. Tests in tests/test_audio_spatial.odin. Closed (Phase A, fca2e47): templar_valley plays footsteps, landings and hoof beats at the feet / hooves through it, from sounds synthesised at load (audio_synth.odin; nothing fetched). | M | L | audio_spatial.odin |
| 2D5 | Hot reload | `engine_reload_game_code` calls the old `shutdown` and the new `init`, so all game state is lost on reload; no state-preservation contract. | H (editor) | S | engine.odin:529-608 |
| 2D6 | Tests | No tests for sprite/tilemap/particles/parallax. | L | S | tests/ |

## Editor (studio/)

| # | Finding | Sev | Effort | Refs |
|---|---|---|---|---|
| E1 | Studio is a 200-line launcher: pick project, choose example, run make targets, show output. No scene view, inspector, asset browser, undo, or engine connection. | H | L | studio/src/App.tsx, src-tauri/src/commands.rs |
| E2 | No command/undo layer anywhere (engine or studio). Prerequisite for every editor feature and for scripted/AI edits. | H | M | - |
| E3 | No plugin/tool manifest. | M | S | - |
| E4 | Closed (Phase A): `node_modules` comes from `npm ci` on the pinned lockfile (no new deps); `make studio-check` type-checks both tsconfigs offline (18 source files; a planted type error is caught) and runs oxlint: clean. | L | - | studio/ |

## Order of work (this run)

1. Rendering: look presets + grade + quality tiers (R1), then AA/AO/IBL as time allows (R4, R2, R3).
2. Editor: command layer with undo in src/core (E2), hot reload state contract (2D5), plugin manifest (E3), roadmap.
3. Interactive fixes: I2, I5, I3, then controller/camera/riding/collision passes, then 2D passes.
