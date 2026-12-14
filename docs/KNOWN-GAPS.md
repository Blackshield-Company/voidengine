# Known gaps

What is known to be missing or rough today. Please check here before filing a bug; if a gap here blocks you, a
feature request saying what you are making helps us order the work. How to report everything else:
[QUICKSTART.md](QUICKSTART.md#7-report-a-bug).

## 2D genre kit

- **Metroidvania:** rooms are single screens, and there are no enemies.
- **Roguelike:** one floor only.
- **Fighter:** block figures, no throws and no meter.
- **Racer:** no split-screen.

## 3D tactics and CRPG

- **Figures:** capsule figures with no animation, and no fog of war.
- **Campaign:** battles are watched, not commanded (the company's battles are fought by the AI on both sides).
  The autopilot loses nobody to unpaid wages or desertion on seeds 1-60 (`campaign3d --sweep 1 60`, run by
  `make samples`), but its full seed check still fails on three of them for reasons of the map: seed 32 (two towns
  and no contract between them; it never hires), seed 36 (it never has the gold to hire) and seed 54 (every route
  is safe, so no ambush is fought). The autopilot judges ambushes by trial fights, so it is slower than the player's
  own decisions (about 0.2 s per 60-day run).
- **CRPG:** no inventory and no character sheets.
- **Balance:** AI-vs-AI battles in tactics3d are even (the side that moves first wins about half of seeds 1-100), but
  only because the opening side gets 1 AP (`Squad_Battle.opening_ap`); with full AP the opener is still favoured.

## Cinematics and auto quality

- **Sequencer:** sequences are authored as JSON or in code. There is no timeline editor in Studio, no curve editor,
  and no preview scrubbing outside the game. Camera roll is in the sample, but `R3D_Camera` has no roll, so nothing
  applies it yet. Transform tracks name targets that the game resolves itself; nothing binds them to Studio scene
  nodes or entities automatically. Cue positions are passed to the game, but tactics3d plays its cues without 3D
  placement. There is no blending between two sequences and no per-track looping. Events past 64 in one update are
  dropped and counted.
- **Auto quality:** frame time is the CPU frame time, so with vsync on it pins at the refresh and the governor steps
  down when frames are late but rarely finds the headroom to step back up (the GPU time helps only when timer
  queries are available). It changes the look tier and render scale only. The cascade shadow-map size is fixed when
  the game sets up its environment, and texture tiers and draw distance do not change. Only tactics3d uses it so far.
  The thresholds are tuned on synthetic streams and one desktop GPU, not across hardware.

## Probe GI and reflection probes

See [PROBE-GI](PROBE-GI.md).

- **Vulkan:** the port pass translates the env shader, with the grid and the four reflection slots in its sampler
  table, but `vk3d` neither uploads a probe grid nor captures live probes. Probe GI and live reflections are GL
  only for now.
- **Probe tracing:** probes are traced on the CPU against the static triangles the game passes in. Moving
  characters receive GI but neither cast nor block it. A changed scene needs the game to rebuild its
  `R3D_Tri_Mesh` and mark the region dirty. A sun change marks nothing; it converges through the rotating slice in
  about a grid's worth of frames.
- **Update cost:** the update runs on the job workers, but the main thread waits for them (1.4 ms on High and
  3.6 ms on Ultra on a Ryzen 7 9800X3D). It is not yet overlapped with rendering.
- **Filtered mode** (Performance, Low and Medium) has no visibility test, so light leaks through walls thinner
  than the probe spacing.
- **CPU mirror:** `r3d_probegrid_eval` mirrors the visibility path only, not the filtered texture.
- **Grid shape:** one grid per env, axis-aligned, with uniform spacing. There are no cascades and no
  per-room volumes. The bounce volume and the sky take over outside the grid.
- **Live reflection probes:**
  - Captures leave out the clustered local lights, SSR and SSGI. Lamps light the probe only through the bake.
  - The boxes are world-axis aligned and cannot be rotated; slots are fixed.
  - Box projection is the only parallax proxy, so reflections of things far outside the box are misplaced.
  - Four slots in all, needing 26 texture units (`GL3D_ENV_UNITS_NEEDED`); below that, slots 2 and 3 and the grid
    refuse to bind.
  - tactics3d places one live probe.
- **Bench:** only tactics3d is measured (the RX 9070 XT and a Radeon 610M iGPU); templar_valley does not use the
  grid yet.
- **Memory:** found while testing runtime tier changes. tactics3d's resident memory grows about 90 MB per 600
  frames with GI and reflections off as well, and the engine loop never frees `context.temp_allocator`. The probe
  code releases its own scratch; the engine-wide growth is not fixed here.

## Menus

- **Controls page:** a long list scrolls with the cursor (keys, pad, or a click on the "more" line); there is no
  mouse-wheel scrolling. Up to 120 gameplay actions are listed.
- **Menu sounds:** only the 2D template and the topdown starter click on menu input; the other starters' menus are
  silent (the volume sliders still drive their sound).
- **Pause → Title:** Play on that Title page resumes the current run; no starter resets to a new game there.

## Platforms and sound

- **Windows:** built and smoke-tested only by cross-compiling and running under Wine, and in CI (native headless
  smoke plus the `windows-packages` zips). Nobody has played it on a real Windows machine yet.
- **Sound:** every game's sounds are checked by numbers only (`tools/audio-check.sh`: they load, peak below 0 dBFS,
  not silent). How they actually sound has not been reviewed by ear.

Details of each genre's coverage: [GENRES.md](GENRES.md).
