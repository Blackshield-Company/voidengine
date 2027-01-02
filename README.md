![voidengine](.github/preview.png)

# VoidEngine 🎮🌆

![Version](https://img.shields.io/badge/version-v0.6.0-blue)
![License](https://img.shields.io/badge/license-Apache--2.0-green)
![Engine](https://img.shields.io/badge/engine-Odin%20%2B%20SDL2-orange)

A lightweight game engine with hot-reload, ECS, physics, audio — and now a
3D sprite renderer with **OpenGL 3.3** and **Vulkan** backends. Built with
**Odin** + **SDL2**.

> **Version:** v0.6.0  
> **Status:** playable demos, test suite passing, ship-ready

**Making a game on the engine? Read [docs/HANDOFF.md](docs/HANDOFF.md) first**: building, `make new` with every
kind, the editor workflow (components, render settings, play), which starter to start from, testing, packaging and
the gaps that matter.

**New here? Start with [docs/QUICKSTART.md](docs/QUICKSTART.md)**: clone, install the pinned Odin and system
libraries (Linux and Windows), build, run a sample, create your own game, run the tests and report a bug.
Outside testers: [TESTING.md](TESTING.md) has the test matrix and bug-report template; [CHANGELOG.md](CHANGELOG.md)
summarizes this tester build. What is known to be missing: [docs/KNOWN-GAPS.md](docs/KNOWN-GAPS.md). Crashes write a `voidengine-report-*.txt`
to attach to the [issue](https://github.com/Blackshield-Company/voidengine/issues/new/choose) (`--dump-report` makes
one on demand).

---

## Features

- **Hot Reload** — reload game logic as a shared library without restarting the engine
- **Entity-Component-System (ECS)** — scene-based entities with components and helpers
- **2D Physics & Collision** — velocity-based movement, AABB collision, layer/mask filtering
- **Audio System** — SDL_mixer integration for WAV sound effects and music
- **Scene Management** — switch scenes with init/update/render/shutdown lifecycle
- **Textures & Sprites** — PNG/JPG texture loading with caching, color modulation, flip/rotation
- **Animation** — sprite-sheet frame animation with looping and one-shot modes
- **Tilemaps** — grid maps with CSV loading, solid-tile collision, tileset rendering
- **Particles** — emitter component with bursts, rate emission, gravity, color/size lerp
- **Fixed Timestep** — deterministic 60 Hz update loop
- **Input Handling** — keyboard, mouse, and gamepad support
- **Math Helpers** — `vec2`, `vec3`, `color`, `lerp`, `clamp`, `rand_range`

### 2D platformer core (feat/platformer-core)

- **Swept tile collision** (`collision2d.odin`) — sub-stepped AABB movement against a tile grid with solid tiles, **one-way platforms** (jump up through, drop down through) and **45° slopes**; ground snapping for walking down slopes
- **Platformer controller** (`platformer.odin`) — acceleration, **coyote time**, **jump buffer**, **variable jump height**, heavier fall gravity
- **2D camera** (`camera2d.odin`) — dead-zone follow, look-ahead, room bounds, seeded trauma shake, whole-pixel snapping
- **Rooms and doors** (`rooms.odin`) — room graph, door triggers, fade-out → swap → fade-in transitions that don't bounce you back
- **Parallax layers** (`parallax.odin`) — scroll factors, horizontal repeat, world- or screen-space
- **Seeded RNG streams** (`rng.odin`) — xoshiro256** streams split from one seed (randomizers, dailies), seed codes from text
- **Pixel-perfect lit 2D** — orthographic `R3D_Camera` (`ortho_height`), crisp `pixel_art` textures, and `gl3d_set_present` to render at a fixed internal resolution (e.g. 640×360) and scale it to the window by whole numbers with letterboxing (`pixel_fit`)

### 3D sprite rendering (v0.5.0 — gl3d / vk3d)

Two interchangeable backends behind the same API (`src/core/r3d.odin` shared
core, `gl3d.odin` OpenGL 3.3 core, `vk3d.odin` Vulkan):

- **3D billboards** — spherical, cylindrical (Y-locked), and flat floor/wall quads
- **Normal-mapped sprites** — 2D art lit like 3D geometry (Blinn-Phong, TBN)
- **HDR point lights** — up to 16 per frame, distance-attenuated, HDR intensities
- **Post-processing** — bright pass → separable gaussian blur → bloom, filmic
  tonemap, vignette, gamma correction
- **Instanced batching** — one draw call per texture batch
- **Specular + emissive** per sprite; emissive feeds the bloom chain
- **3D meshes (v0.6.0)** — lit/textured meshes in the same HDR pipeline:
  procedural builders (cube, crystal, plane), Wavefront OBJ loader
  (v/vn/vt/f, fan triangulation, normal synthesis, corner dedup),
  mipmaps + 8x anisotropic filtering on both backends

### Outdoor 3D look (GL, 3D-5)

- **Look presets as data** (`look3d.odin`): sun, sky, Mie glow, height fog with sun in-scatter, hemisphere ambient,
  exposure/tonemap, bloom, a parametric grade (split toning, lift/gamma/gain) and accent colours for scene lights.
  A realistic, universal engine for any genre: `neutral_day` (default), `neon_night` (sci-fi), `templar_dusk` /
  `templar_night` / `templar_rain` (medieval), `clear_day` (reference), plus a game's own
  (`r3d_look_register`); `gl3d_look_apply` applies one.
- **Quality tiers** low / medium / high: cascade map size, PCF, bloom, grain, SSAO taps.
- GGX sun with cascaded soft shadows, split-sum sky IBL, SSAO and FXAA in the composite.
- Parallax on model materials, from a height map or their detail map (high and epic).
- **MakeHuman people**: a script builds six rigged, clothed CC0 people ([docs/MAKEHUMAN.md](docs/MAKEHUMAN.md));
  `examples/art_lab` is a courtyard to judge people, materials and light in.
- Spec, parameters and captures: [docs/RENDERING-LOOK.md](docs/RENDERING-LOOK.md).

### Cinematics and auto quality (3D)

- **Cinematic sequencer** (`cine_seq.odin`): authored timelines over a live scene. The camera follows a centripetal
  Catmull-Rom spline (no overshoot, no cusps) with per-key easing; there are named transform tracks (slerped
  rotations), events fired once in time order (also across a long step or a loop wrap), audio cues, fades and a
  letterbox. Sequences skip (only `must_fire` state events still fire), seek and pause. Shot helpers frame a subject
  (establishing to extreme close) and turn a shot into dolly, orbit and crane keys. `*.vseq.json` files are
  validated with readable errors and round-trip exactly. Guide: [docs/CINEMATICS.md](docs/CINEMATICS.md).
- **Auto quality** (`quality_auto.odin`): a frame-time governor over six tiers (look tier + render scale, Ultra down
  to Performance). It takes p95 over a 120-frame window against the frame budget and uses a cooldown,
  confirmations and anti-ping-pong. It pauses while hidden or after a loading hitch, and gives a reason for every
  step. Auto / Fixed / Off and tier clamps are saved in the player's settings, with an optional Quality row on the
  Settings page and a debug readout. Guide: [docs/AUTO-QUALITY.md](docs/AUTO-QUALITY.md).
- **Probe GI and live reflection probes** (`r3d_probegrid.odin`, `gl3d_refprobe.odin`): a dynamic irradiance
  probe grid with SH, Chebyshev visibility, a load-time bake and a budgeted incremental update, so broken cover
  relights. Box reflection probes are captured on the GPU a face at a time, in four blended slots. Both have tier
  settings that auto quality switches at runtime. tactics3d uses both (`--gi`, `--refl`, `--tier`). Guide:
  [docs/PROBE-GI.md](docs/PROBE-GI.md).
- Both run in `examples/tactics3d` and the `--kind tactics3d` starter. An opening cinematic flies over the yard (Esc,
  pad B or Start skips it), auto quality is on by default, and F3 shows the readout.

### Game kit (genre Phase 1)

- **UI kit** ([docs/UI-KIT.md](docs/UI-KIT.md)): an inventory grid (stacks, equip slots, keys / pad and mouse drag
  and drop, splits, tooltips), a quest log with a journal and an on-HUD tracker, and a minimap widget (rect or
  circle, north-up or heading-up, tiles, markers, a player arrow, objectives pinned to the edge, fog hook). One draw
  list, so they draw on the 2D path, gl3d and vk3d.
- **Abilities** ([docs/ABILITIES.md](docs/ABILITIES.md)): stats with ordered modifiers and derived values,
  resources, effects (ticks, stacking, tags, dispel) and abilities (costs, cooldowns, a global cooldown, charges,
  cast time, targeting, `ability_can_use` with reasons) from JSON with readable errors and hot reload.
- **Tweens** ([docs/TWEEN.md](docs/TWEEN.md)): 31 easing curves; f32 / vec2 / vec4 tweens with delay, repeat, yoyo,
  sequences, callbacks and timescale; deterministic, no steady-state allocation.
- **Unicode text** ([docs/TEXT.md](docs/TEXT.md)): UTF-8 everywhere, our own TrueType reader into the shared glyph
  atlas, kerning, combining marks, a bundled Noto Sans subset (Latin-extended, Greek, Cyrillic; SIL OFL 1.1) and a
  fallback chain; the shared menus in English, Russian, Greek and Czech. Left to right only.
- All four run in the `--kind topdown` starter ("Cellar Key"): abilities from `data/abilities.json`, a bag, two
  quests, damage numbers and tweened sprites and menus, with a scripted input check.

### Local play and feel (genre Phase 2)

- **Split screen / local multiplayer** ([docs/SPLIT-SCREEN.md](docs/SPLIT-SCREEN.md)): 2-4 players on pads or
  keyboard halves with a join screen, hot-plug and per-player bindings; split layouts, one 3D view per player, a
  shared 2D camera. racer3d plays it.
- **Rhythm** ([docs/RHYTHM.md](docs/RHYTHM.md)): an audio clock from the mix's sample position, JSON charts with
  tempo maps, judgement and scoring, tap-along latency calibration; the new `--kind rhythm` starter.
- **Adaptive music** ([docs/ADAPTIVE-MUSIC.md](docs/ADAPTIVE-MUSIC.md)): layered stems, section changes and
  stingers on beat / bar lines to the sample, states by danger with ducking; the topdown starter's music.
- **3D audio and mixing** ([docs/AUDIO-3D.md](docs/AUDIO-3D.md)): distance curves, doppler, occlusion through a
  raycast hook, reverb zones, voice limits with priority, snapshot mixes (pause muffles), a limiter; racer3d's
  engines and the fps arena's gunfire.
- **Touch and rumble** ([docs/TOUCH.md](docs/TOUCH.md)): gestures, the mouse as a finger, on-screen stick and
  buttons feeding the action map, pad rumble with a strength setting, pad gyro; the puzzle plays by touch,
  topdown has on-screen controls.
- **Video** ([docs/VIDEO.md](docs/VIDEO.md)): the engine's own lossless video format with an encoder and a
  player timed by the audio clock (seek, pause, skip); the rhythm starter's intro. No H.264 / VP9 / AV1.

### Characters and cinematics (genre Phase 3)

- **Shooter controller** ([docs/SHOOTER.md](docs/SHOOTER.md)): a weapons file and a deterministic weapon rig (fire
  modes, spread, recoil patterns, reload, aim down sights, switching, falloff, pickups), a first-person viewmodel
  pass in its own FOV, the over-the-shoulder rig and cover (take, slide, peek, vault); the fps starter's weapons.
- **Cinematics** ([docs/CINEMATICS.md](docs/CINEMATICS.md)): camera rails at constant speed, dialogue lines from
  `.dlg` scripts as subtitles with voices, character clip and move tracks, blends to and from the gameplay camera,
  the audio stream's clock, offline export to `.vev`.
- **Ragdolls** ([docs/RAGDOLL.md](docs/RAGDOLL.md)): skeleton ragdolls on the rigid-body world with cone, twist and
  hinge limits, collision groups and a humanoid rig; fps bots and stealth guards fall as ragdolls.
- **Blend shapes and lip-sync** ([docs/BLEND-SHAPES.md](docs/BLEND-SHAPES.md)): glTF morph targets and weight
  animation, GPU morphing before skinning, visemes from text, lip-sync from voice samples, blinks, expressions and a
  procedural head; the stealth intro's characters talk.
- **New starter** `--kind stealth` ("Lantern Yard"): third-person stealth with cover, guards with sight and
  hearing, takedowns and a talking intro cutscene.

### Physics and vehicles (genre Phase 4)

- **Rigid bodies 3D** ([docs/PHYSICS3D.md](docs/PHYSICS3D.md)): convex hulls and compound bodies, layers,
  materials, triggers, hinge / slider / weld / ball joints with limits and motors, continuous collision for fast
  bodies, ray / sphere casts and overlaps, all in the one `rigid3d` world; the physics starter's gate-yard level.
- **Vehicle sim** ([docs/VEHICLES.md](docs/VEHICLES.md)): a simulation model beside the arcade one: engine torque
  curve, gearbox, differentials, traction control, our tyre curve with combined slip, load transfer, setup files;
  racer3d's GT sim car with a telemetry panel.
- **Rigid bodies 2D** ([docs/PHYSICS2D.md](docs/PHYSICS2D.md)): circles, boxes, polygons, segments and tile
  colliders, sleeping, joints with limits and motors, sensors and queries.
- **Flight** ([docs/FLIGHT.md](docs/FLIGHT.md)): lift, drag and stall, control surfaces, landing gear, trim,
  arcade assist, autopilot, 6DOF space mode, floating origin, chase and cockpit cameras with roll.
- **New starters** `--kind physpuzzle` ("Tumble Works", 2D) and `--kind flight` ("Skyline Rings", 3D).

### Procgen and environment (genre Phase 5)

- **Procedural generation** ([docs/PROCGEN.md](docs/PROCGEN.md)): sub-seeds on the one Rng, BSP, cellular-automata
  caves, drunkard walks, prefab stamps, connectivity and distance tools, a key-lock solver, Poisson-disk scatter,
  loot and spawn tables with depth windows, difficulty curves, wave function collapse with backtracking and a
  contradiction report, biome maps into tilemaps and terrain heightfields.
- **Hex and iso grids** ([docs/HEX-ISO.md](docs/HEX-ISO.md)): axial hexes (pointy / flat, offset rows or
  columns) with lines, rings, ranges, picking, A*, cost-limited reach, line of sight and field of view;
  isometric diamond and staggered projection with picking (heights too) and draw order; grid_tactics on hexes.
- **Time of day and weather** ([docs/ENVIRONMENT.md](docs/ENVIRONMENT.md)): a clock with a calendar and seasons,
  sun and moon from latitude and the day of the year, sky curves laid onto the 3D look, a 2D ambient, a seeded
  weather machine (clear, cloudy, rain, storm, snow, fog) with rain and snow in 2D and 3D, lightning and rain /
  wind beds on the mixer; the flight valley runs it with `--daynight`.
- **Starters**: `--kind roguelike` becomes the roguelite "Deepwell" (five generated floors, stairs, meta unlocks),
  new `--kind fourx` ("Shardlands", a hex 4X) and `--kind farm` ("Brightacre", farming through three seasons).
  examples/pcg_lab shows the kits as debug views and times them (`--bench`).

### Scale (genre Phase 6)

All of it is in [docs/SCALE.md](docs/SCALE.md).

- **ECS archetypes**: table storage per component set inside the one `Ecs_World`. The old procs route by
  storage. A command buffer, and chunks on the job system: 100k entities update in 0.10 ms.
- **Instancing at unit counts**: CPU culling, distance and pose LODs, batches by kind and LOD, baked pose
  palettes for animated units, and an engine mannequin. 40k animated units draw in 16 instanced draws.
- **Spatial grid and the crowd on it**: 5,000 agents step in 3.4 ms in parallel. Formations (line, column,
  wedge, box, blob) get a crossing-free assignment; `rts_skirmish` groups move in formation.
- **Quality knobs**: the auto quality governor's tier also sets instance LOD distances, pose rate, shadow LODs,
  crowd rate, particles and cascades.
- **Starters**:
  - `--kind towerdef` ("Ford of Ashes", 2D);
  - `--kind colony` ("Hollowmere", 2D);
  - `--kind shmup --hell` (a bullet-hell boss);
  - `--kind horde` ("Lantern Tide", 3D, 420 instanced foes);
  - `--kind city` ("Riverbend", 3D city builder, about 2,600 instances).

  examples/scale_lab shows the systems as debug views and measures them (`--bench`).

### Online (genre Phase 7)

All of it is in [docs/ONLINE.md](docs/ONLINE.md), on the engine's own UDP transport.

- **Client-server netcode**: sealed connections (every packet ChaCha20-Poly1305 after an X25519 handshake to a pinned
  server key, connect tokens, a replay window), snapshots with the client's own state, an adaptive
  interpolation clock, prediction and reconciliation with smoothing, the network overlay (F3).
- **Lockstep**: host-bundled turns of commands with input delay, late commands, per-turn hashes and a desync
  report, rejoin with catch-up, the lockstep panel.
- **Lobby, matchmaking and relay**: lobbies with ready and start (the start hands out the game server's key, a
  connect token each and a seed), host migration, matchmaking by rating, hole punching and a sealed relay
  fallback; a platform backend interface with a working local backend and Steam / EOS stubs.
- **Starters**:
  - `--kind fpsonline` (the arena client-server) and `--kind rtsonline` (the skirmish in lockstep), 3D;
  - `--kind moba` ("Ember Crossing", 2v2 on three lanes, AOI-filtered snapshots);
  - `--kind autobattler` ("Clockwork Brawl", shop rounds and battles replayed on the clients);
  - `--kind coop` ("Lantern Watch", three players against ten waves, `--couch` for a second local player).

  Every one runs its server and 2-3 clients on 127.0.0.1; examples/net_lab drives the lobby side and measures
  its round trips (`--bench`).

### Open worlds (genre Phase 8)

All of it is in [docs/OPEN-WORLD.md](docs/OPEN-WORLD.md).

- **Streaming** (`world_stream.odin`, `gl3d_world.odin`): a world declared once in a `.vworld.json` (seed, cells,
  height function or a painted 16-bit height map, prop kinds, points of interest), cells streamed round the player on worker threads under a
  memory budget, the floating origin, per-cell edits kept while a cell is away and saved; terrain LOD and props
  full near and as impostors far.
- **Water** (`water3d.odin`, `gl3d_water.odin`): an ocean of sine waves, lakes and rivers with a current, an exact
  height query, buoyancy on rigid bodies, a boat, swimming; refraction, depth tint, foam and an underwater pass.
- **GI over streamed cells** (`world_gi.odin`): a probe grid that follows the camera and relights only the cells
  that came in, went or changed, a full relight on a new hour or weather, reflection probes that follow the camera.
- **Crafting** (`craft.odin`), **trading** (`trade.odin`), and space steering and docking in `flight3d.odin`.
- **Starters** (3D):
  - `--kind openworld` ("Emberwild": ride and fight across an island to light three beacons);
  - `--kind survival` ("Castaway": gather, craft, build a camp and last three nights; the island saved);
  - `--kind space` ("Starlane": trade between three stations 300,000 km out and dock);
  - `--kind extraction` ("Ashfall": loot crates, extract before the storm, a stash kept between raids).

  examples/world_lab checks and measures the systems (`--seed`, `--bench`, `--gi-bench`) and shows them
  (`--shot --view streaming|ground|water|underwater|gi`).

### Frontier: voxels, destruction, mods (genre Phase 9)

- **Voxel worlds** ([docs/VOXELS.md](docs/VOXELS.md), `voxel.odin`, `gl3d_voxel.odin`): palette-compressed 16^3
  chunks streamed through the Streamer, greedy meshes with corner AO built on the job pool, dig and place edits that
  remesh only the touched chunks, collision for the capsule controller and rigid bodies, save / load of edited
  chunks, block kinds as PBR materials.
- **Destruction** ([docs/DESTRUCTION.md](docs/DESTRUCTION.md), `fracture3d.odin`): boxes pre-fractured into Voronoi
  cells or cut into slabs, health per piece, a support graph that drops what loses its footing, runtime splits of
  loose pieces, debris as rigid hulls in a pool with a budget, events for chips, dust and decals.
- **Runtime mods** ([docs/MODDING.md](docs/MODDING.md), `script.odin`, `mod.odin`): our own sandboxed script
  language with instruction and memory budgets per tick (a fault stops only its call), mods as folders or `.vpak`
  archives with a manifest (versions, dependencies, load order), JSON merge-patch data overrides with conflicts
  reported, events, timers, on-screen text and game variables, reload when a file changes. Separate from editor
  plugins.
- **Starters** (3D):
  - `--kind voxel` ("Beacon Isle": dig, build and light the beacon before the night cold takes you);
  - `--kind arena` ("Wreckyard": four cars, breakable walls and pillars, last car standing);
  - `--kind modkit` ("Wisp Keep": a wave game built to be modded, with an example mod in `mods/`).

### Editor foundation (3D-5)

- **Command layer with undo** (`editor_cmd.odin`): every edit is a command (create/delete/reparent/rename,
  transforms, typed properties, assets) with undo/redo, drag merging, groups, JSON logging and replay.
- **Plugin manifests** (`editor_plugin.odin`, `*.plugin.json`): commands, tools, asset types and panels, validated
  with readable errors; their code (a shared library on `src/plugin_sdk`) runs in the document server, one undo step
  per command ([docs/EDITOR-PLUGINS.md](docs/EDITOR-PLUGINS.md)). Example: `examples/plugins/templar_tools`.
- **Input action map** (`input_actions.odin`): named actions bound to keys and pad buttons, rebinding, a text form,
  and conflict listing.
- **Level pieces and terrain in games** (`scene_level.odin`): the 3D template and the 3D starters build what the Level
  tab drew when they start ([docs/LEVEL-TOOLS.md](docs/LEVEL-TOOLS.md)).
- Plan and milestones: [docs/EDITOR-ROADMAP.md](docs/EDITOR-ROADMAP.md).

---

## Dependencies

- **Odin, the pinned release `dev-2026-10`** ([`.odin-version`](.odin-version)), with its cgltf library built once:
  `bash "$(odin root)/vendor/cgltf/src/build_cgltf.sh"` (the Linux release ships without it and every build
  links it). Install steps: [docs/QUICKSTART.md](docs/QUICKSTART.md), details: [docs/TOOLCHAIN.md](docs/TOOLCHAIN.md).
- **SDL2, SDL2_image, SDL2_mixer** development packages and **clang** (Odin links with it):

```bash
sudo pacman -S sdl2 sdl2_image sdl2_mixer clang                                 # Arch
sudo apt install libsdl2-dev libsdl2-image-dev libsdl2-mixer-dev clang          # Debian / Ubuntu
```

On Windows the Odin release already has SDL2 and cgltf; you need the Visual Studio Build Tools (see QUICKSTART).

---

## Building

```bash
# Clone / cd into the project
cd voidengine

# Build all examples
make

# Or build individually
make shmup
make demo
make puzzle
make templar_valley  # needs its assets fetched before it runs, see below
make void3d          # 3D sprite showcase (compiles SPIR-V shaders too)

# Build the engine as a shared library (for hot-reload games)
make shared

# Type-check everything without compiling
make check

# Run the test suite
make test

# Build and run the genre samples headless (2D and 3D, two seeds each); each fails
# on a broken invariant, shots in /tmp/voidengine-samples
make samples

# Clean build artifacts
make clean
```

`templar_valley` compiles without its assets but does not start without them: they are CC0 downloads that are never
committed. Fetch them once (checked against `assets.lock`), from the engine root:

```bash
python3 examples/templar_valley/tools/fetch_assets.py
python3 examples/templar_valley/tools/pack_ground.py      # needs Pillow
make run-templar_valley
```

### Your own game

```bash
make new NAME=mygame KIND=2d     # or KIND=3d; creates ../mygame, outside the engine, building against it
cd ../mygame && make smoke && make run
```

Genre starters and what goes where: [docs/GETTING-STARTED.md](docs/GETTING-STARTED.md) (`make new` wraps
`tools/new-game.sh`). Kinds: `3d`, `2d`, `tutorial2d`; 2D starters `topdown`, `twinstick`, `tactics`, `novel`,
`cards`, `racer`, `metroidvania`, `puzzle`, `roguelike`, `fighter`, `shmup`, `rhythm`, `physpuzzle`, `fourx`, `farm`,
`towerdef`, `colony`, `moba`, `autobattler`, `coop`; 3D starters `tactics3d`, `crpg`, `campaign`, `fps`, `racer3d`,
`rts`, `sports`, `physics`, `stealth`, `flight`, `horde`, `city`, `fpsonline`, `rtsonline`, `openworld`,
`survival`, `space`, `extraction`, `voxel`, `arena`, `modkit`. The six newest (`fps`, `racer3d`, `rts`, `sports`,
`physics`, `shmup`) play a full round with a win / lose result screen ([docs/GENRES.md](docs/GENRES.md), Genre
Phase 0); `topdown` carries the Phase 1 game kit (abilities, a bag, quests, tweens, Unicode menus); `rhythm` and
the Phase 2 wiring (local split screen in `racer3d`, adaptive music and touch controls in `topdown`, touch play
in `puzzle`, 3D sound in `racer3d` and `fps`) are genre Phase 2; `roguelike` (now a roguelite), `fourx` and `farm`
are genre Phase 5; `towerdef`, `colony`, `horde`, `city` and the shmup's `--hell` mode are genre Phase 6;
`fpsonline`, `rtsonline`, `moba`, `autobattler` and `coop` are genre Phase 7 (online on 127.0.0.1);
`openworld`, `survival`, `space` and `extraction` are genre Phase 8 (open worlds); `voxel`, `arena` and `modkit`
are genre Phase 9 (voxels, destruction, mods).

### Running Examples

```bash
make run          # Starfall Run, the vertical shooter (also the `--kind shmup` starter)
make run-demo     # simple demo
make run-puzzle   # match-3 puzzle
```

---

## Project Layout

```
voidengine/
├── src/
│   └── core/
│       └── engine.odin      # engine loop, scenes, audio, hot reload (plus the rest: 2D, 3D, ECS, UI, ...)
├── tests/                   # engine tests (make test)
├── templates/               # new-game templates and genre starters (tools/new-game.sh)
├── examples/
│   ├── demo/                # Basic input + shooting demo
│   ├── shmup/               # Starfall Run: vertical shooter, the --kind shmup starter
│   ├── puzzle/              # Match-3 puzzle with mouse input
│   ├── dusk_chapel/         # 3D vertical slice (own Makefile, consumes the engine like an outside game)
│   ├── ashen_keep/          # 2D vertical slice, pixel art made in code
│   └── neon_relay/          # 2D vertical slice in the neon look
├── tools/                   # new-game.sh, packaging, edserver (editor document server), voidmcp, windows/
├── studio/                  # VoidEngine Studio (Tauri GUI)
│   ├── src-tauri/           # Rust backend
│   ├── src/                 # React frontend
│   └── README.md
├── assets/                  # Sound effects (not included)
├── Makefile
└── README.md
```

---

## VoidEngine Studio

Want a GUI instead of the terminal? Use **VoidEngine Studio** — a Tauri + React desktop editor for your games. Requires Node.js + Rust
(and on Linux the Tauri system libraries, listed in [docs/QUICKSTART.md](docs/QUICKSTART.md)).

```bash
make edserver        # optional: the studio builds it on first use
cd studio
npm ci
npm run tauri:dev
```

The studio edits scenes (`*.vscene.json`) through the engine's own command layer: a small headless
Odin process, `edserver`, holds the document and the undo history, and the UI only sends commands and
renders snapshots ([`docs/EDITOR-PROTOCOL.md`](docs/EDITOR-PROTOCOL.md)). Panels: hierarchy, inspector,
scene view, engine frame, assets, console with clickable `file(line:col)`, plugins, and a command palette.
The **Level** tab blocks out a level with snapped pieces, sculpts terrain and lays out a level from a typed request
([`docs/LEVEL-TOOLS.md`](docs/LEVEL-TOOLS.md)). Undo survives closing the editor.
Play-in-editor builds and runs an example (F5 / Shift+F5), and hot reload rebuilds and restarts it when
sources change. The old launcher actions (`make check / test / all / shared / clean`) are in the toolbar
and the Build menu. See [`studio/README.md`](studio/README.md) and the plan in
[`docs/EDITOR-ROADMAP.md`](docs/EDITOR-ROADMAP.md).

**Requirements:**
- Odin compiler on PATH, pinned to the release **`dev-2026-10`** in [`.odin-version`](.odin-version) (builds reject
  any other version unless `ODIN_STRICT=0` is explicitly set; newer compilers are kept building through small shims,
  see [`docs/TOOLCHAIN.md`](docs/TOOLCHAIN.md))
- Clang (Odin's linker on Linux; Visual Studio Build Tools on Windows)
- Node.js 22+ + Rust for the Studio GUI
- Optional: `glslc` on PATH to rebuild the Vulkan SPIR-V after editing shaders (`pacman -S shaderc`); without it
  the committed `.spv` files are used
- Mesa/Vulkan drivers loaded (`vulkaninfo --summary` should succeed)

**Vulkan troubleshooting:** If `make vk-shaders` fails, install `glslc` from `shaderc` and confirm `vulkaninfo` output. If `void3d-vk` crashes on launch, check `dmesg | tail` for GPU resets or missing extensions.
---

## Quick Start

Save this as `mygame/main.odin` in the engine folder and run `odin run mygame`: a square you move with the arrow keys.

```odin
package main

import SDL "vendor:sdl2"
import engine "../src/core"

SPEED :: 300 // pixels per second

main :: proc() {
    e := engine.engine_init(engine.EngineConfig{
        title = "My Game",
        width = 1280,
        height = 720,
        target_fps = 60.0,
        asset_path = "assets",
    })
    defer engine.engine_shutdown(e)

    // Create a scene
    scene := engine.scene_create(e, "gameplay")
    engine.scene_switch(e, scene)

    // Create an entity: where it is and what it looks like
    player := engine.entity_create(scene)
    transform := new(engine.Transform)
    transform^ = engine.make_transform(600, 320)
    engine.entity_add_component(player, engine.Transform, transform)
    sprite := new(engine.Sprite)
    sprite^ = engine.make_sprite(64, 64, {255, 90, 160, 255})
    engine.entity_add_component(player, engine.Sprite, sprite)
    e.user_data = player

    e.game_api = engine.GameAPI{update = update, render = render}
    engine.engine_run(e) // until the window closes
}

// Move with the arrow keys.
update :: proc(e: ^engine.Engine, dt: f64) {
    player := cast(^engine.Entity)e.user_data
    t := engine.entity_get_component(player, engine.Transform)
    if engine.input_is_key_held(&e.input, .LEFT)  { t.position.x -= SPEED * f32(dt) }
    if engine.input_is_key_held(&e.input, .RIGHT) { t.position.x += SPEED * f32(dt) }
    if engine.input_is_key_held(&e.input, .UP)    { t.position.y -= SPEED * f32(dt) }
    if engine.input_is_key_held(&e.input, .DOWN)  { t.position.y += SPEED * f32(dt) }
}

// The engine clears the window; the game draws its entities.
render :: proc(e: ^engine.Engine, renderer: ^SDL.Renderer) {
    player := cast(^engine.Entity)e.user_data
    t := engine.entity_get_component(player, engine.Transform)
    s := engine.entity_get_component(player, engine.Sprite)
    engine.draw_rect(renderer, i32(t.position.x), i32(t.position.y), s.width, s.height, s.color)
}
```

### Hot Reload

Build your game as a shared library with exported symbols:

```odin
@(export)
game_init :: proc(e: ^engine.Engine) { }

@(export)
game_update :: proc(e: ^engine.Engine, dt: f64) { }

@(export)
game_render :: proc(e: ^engine.Engine, renderer: ^SDL.Renderer) { }

@(export)
game_shutdown :: proc(e: ^engine.Engine) { }
```

Set `enable_hot_reload = true` and `game_so_path = "path/to/game.so"`. The engine will watch the file and reload it on change.

To keep the running state across reloads, keep all game state in one struct stored in `engine.user_data` and also
export:

```odin
@(export)
game_memory_size :: proc() -> int { return size_of(Game) }

@(export)
game_hot_reloaded :: proc(e: ^engine.Engine) { } // re-bind callbacks into the new code
```

When both the old and new library export these and the size is unchanged, the engine skips `shutdown` + `init` and
calls `game_hot_reloaded` instead; otherwise it restarts the game code as before. The 3D template and Dusk Chapel
are set up for it (`make hot`, `make reload-check`, `make hot-check`); details and rules in
[`docs/HOT-RELOAD.md`](docs/HOT-RELOAD.md).

---

## Examples

| Example | What it Shows | Controls |
|---------|-------------|----------|
| **demo** | Basic movement, shooting, collision | WASD / Arrows + Space |
| **shmup** | Full game with waves, particles, screen shake | WASD / Arrows + Space + R |
| **puzzle** | Match-3 with mouse, swapping, cascades | Mouse click + Space |
| **void3d** | 3D sprite showcase: lit billboards, normal maps, bloom | Arrows + B (bloom) + +/- (exposure) |
| **dusk_chapel** | 3D vertical slice: meadow at dusk, melee foe, relic, save/load, packaged build | WASD, Shift run, F or J attack, Q/E camera, F5/F9 |
| **ashen_keep** | 2D vertical slice: keep at night, melee guard, climb, relic, save/load | A/D or arrows, Space jump, J attack, F5/F9 |
| **neon_relay** | 2D vertical slice in the neon look: blaster droid, data core, save/load | A/D or arrows, Space jump, J fire, F5/F9 |

### Vertical slices

`examples/dusk_chapel`, `examples/ashen_keep` and `examples/neon_relay` are small complete games made with
`tools/new-game.sh`. Each has its own Makefile and consumes the engine as the `voidengine` collection
(`VOIDENGINE ?= ../..`), the way a game in its own repo would. In each: `make smoke` (an autopilot plays the slice
headless and checks a save/load replay), `make package` (tarball, smoke rerun from the unpacked archive),
`make package-windows` (cross-built zip, see docs/TOOLCHAIN.md). Dusk Chapel needs `make assets` first: it fetches
its CC0 files by sha256 from `assets.lock` and builds the chapel model in Blender; fetched and generated files are
never committed.

### void3d

```bash
make run-void3d        # OpenGL backend
make run-void3d-vk     # Vulkan backend
make bench-void3d      # 600-frame benchmark on both backends
./void3d --backend gl --shot /tmp/shot.ppm   # one screenshot (or --backend vk), then exits
```

Assets (sprites + normal maps) are procedurally generated:
`python3 examples/void3d/tools/gen_assets.py` (requires Pillow).
Vulkan shaders live in `src/core/shaders/` and compile to SPIR-V via
`make vk-shaders`. With `glslc` from the glslang/shaderc toolchain, every shader is rebuilt into the git-ignored
`examples/void3d/assets/shaders/built/`, which void3d uses when it is complete. Without `glslc`, or when a shader does
not compile, `built/` is removed and void3d uses the committed `.spv` files one folder up (without `glslc` the build
fails if one of those is missing). After editing shader source, refresh the committed files too:
`make vk-shaders VK_SPV_OUT=examples/void3d/assets/shaders`. Source hashes and modification times are not compared
(checkouts do not preserve modification times).

---

## Architecture

### ECS

Entities live in scenes. Components are plain structs (e.g., `Transform`, `Sprite`, `Velocity`, `Collider`). Use `entity_add_component` and `entity_get_component` to attach and retrieve data.

### Physics

`physics_update(scene, dt)` applies velocity to transforms. `entities_collide(a, b)` does AABB checks with layer/mask filtering.

### Audio

```odin
engine.audio_load_sound(&e.audio, "shoot", "assets/shoot.wav")
engine.audio_play_sound(&e.audio, "shoot")
engine.audio_play_music(&e.audio, "bgm")
engine.audio_set_master_volume(&e.audio, 0.8)
```

---

## Testing

```bash
make test
```

The engine suite (`make test` prints the count) covers the core, 2D and 3D systems, the game shell, the Phase 1
game kit (text,
tweens, abilities, inventory, quests, minimap), Phase 2 (split screen, rhythm, adaptive music, 3D audio, touch,
video), Phase 3 (weapons, cinematics tracks, ragdolls, blend shapes and faces) and Phase 4 (3D hulls and joints,
the vehicle sim, 2D rigid bodies, flight), Phase 5 (procedural generation, hex grids, time of day and
weather), Phase 6 (ECS archetypes, instancing at scale, the crowd grid, formations, quality knobs) and
Phase 7 (sealed transport, snapshots, the client-server session, lockstep, lobby, matchmaking and relay) and
Phase 8 (world streaming and edits, water and buoyancy, GI over streamed cells, crafting, trading, docking) and
Phase 9 (voxel worlds, fracture and debris, the script language, mods);
[TESTING.md](TESTING.md) has the
full matrix.

---

## Roadmap

Genre coverage (what each genre needs, what exists, the G1..G10 build plan): [docs/GENRES.md](docs/GENRES.md).

- [x] Core engine + game loop
- [x] ECS + components
- [x] 2D physics + collision
- [x] Audio system (SDL_mixer)
- [x] Hot reload on Linux
- [x] Working examples (demo, shmup, puzzle)
- [x] Unit tests
- [x] Texture / sprite batch rendering
- [x] Tilemap / level loader
- [x] Gamepad support
- [x] 3D sprite renderer: OpenGL 3.3 backend (gl3d)
- [x] 3D sprite renderer: Vulkan backend (vk3d)
- [x] 3D mesh rendering + OBJ loader (gl3d/vk3d)
- [ ] Windows / macOS hot reload
- [x] Shadow-casting lights (OpenGL: the sun in cascades and the nearest `cast_shadows` point lights)

---

*Built on the neon grid. The tape never stops rolling.* ⚫🦞

---

## ☕ Support the Developer

If this project saved you time, solved a problem, or just made your day a little more neon, you can fuel the next one:

[![Buy Me A Coffee](https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png)](https://buymeacoffee.com/synthalorian)

## License

[Apache-2.0](LICENSE)
