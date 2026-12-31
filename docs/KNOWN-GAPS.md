# Known gaps

What is known to be missing or rough today. Please check here before filing a bug; if a gap here blocks you, a
feature request saying what you are making helps us order the work. How to report everything else:
[QUICKSTART.md](QUICKSTART.md#7-report-a-bug).

## Editor components and render settings (handoff pass)

See [HANDOFF](HANDOFF.md), [EDITOR-PROTOCOL](EDITOR-PROTOCOL.md#components-and-project-kinds) and
`src/core/render_settings.odin`.

- **Components are data, not live systems.** A component on a node (`@health`, `health.max`, ...) is typed,
  validated, undoable and saved, and the game reads it with `ve.scene_doc_*`. The starters read the Render and
  Sky / Time of day / Weather components (`ve.render_settings_load`). They do not yet build their actors,
  abilities, AI, bodies, vehicles or net sessions from the other components; those still come from code in each
  starter (`game.odin`). Treat the components as a typed place to keep tuning values and read them in your game.
- **Kind scenes are a map of the starter, not its level.** `scenes/main.vscene.json` in a new game places one
  node per system the starter uses (Game, Environment, Render, Sun, Camera, Player, Opponent, Systems). The
  starters build their levels in code (or from `data/*.vworld.json`), so moving the Player node does not move
  the spawn. The `3d` template's `scenes/level.vscene.json` is the exception: its blocks and spawn are the level.
- **The Render tab edits the scene; the game reads it at start.** An edit is saved with the scene and takes
  effect on the next Play or Engine frame. When a game is attached over the live link, only `stats` is live.
- **Probe GI is static per level.** Scene_Gfx traces the static triangles a starter passes in (or the streamed
  cells, through `world_gi`). Moving actors receive GI but do not cast it. Destruction in `arena` does not
  relight the probes unless the starter marks them dirty (see the starter's notes in docs/GENRES.md).
- **Auto quality** in Scene_Gfx picks the look tier and the probe / reflection settings. It does not change the
  render scale (`gl3d_quality_apply` with the output size does that; tactics3d, horde and city use it). Shots
  hold the start tier, so a shot is the same on every run.
- **Vulkan:** Scene_Gfx and the render settings are GL only, so every 3D starter draws with OpenGL. The Vulkan
  renderer itself draws the realistic look (models, instancing, GPU culling, probe GI, live reflections, the post
  passes and optional ray tracing: [VULKAN-PORT](VULKAN-PORT.md)), but only `templar_valley`, `world_lab` and
  `void3d` use it. It has been run on one AMD card (RADV) only.

## 2D genre kit

- **Metroidvania:** rooms are single screens, and there are no enemies.
- **Roguelike:** five fixed floors (see Deepwell below).
- **Fighter:** block figures, no throws and no meter.
- **Racer:** no split-screen.

## Genre Phase 0 starters

All but fps (animated characters since the tester build): figures are capsules or boxes with no animation; the scripted input checks prove the win, loss and
restart paths, not that a round is well tuned for a person (each autopilot or scripted pilot is what the rules were
balanced against). Error messages in a scaffolded game still begin with the sample's name, and each summary tag
(`ARENA`, `RACE`, `RTS`, `FUTSAL`, `PHYSICS3D`, `SHMUP`) stays as it was, as in the older starters.

- **fps:** one weapon, no pickups; bots do not use cover tactically or jump. The scripted pilot wins its 3-frag
  check round on 59 of seeds 1-60 (it loses a close one on seed 23; CI runs seeds 1 and 2).
- **racer3d:** one track family (a seeded loop over a hill), no barriers or scenery collisions, no damage, no
  difficulty setting or rubber-banding; the handbrake is plain full braking. The check races one lap, the game
  three. A car close behind can fill the bottom of the chase view.
- **rts:** no economy (HQs train on a timer), no control groups, queued orders, edge scrolling or minimap clicks
  (group moves form a line or ranks since genre Phase 6, but there is no formation picker); units on a Move order shoot what comes in range but do not chase. Select all is Tab / pad Y (the
  action map has no key chords). The pad uses a free cursor with no snapping.
- **sports:** one 4:00 period; no fouls, free kicks, kick-ins or corners; no keeper control and ground passes only.
  The netting above the boards exists in the collision world but is not drawn. The check plays 90 s matches with
  one side at 0.55 pace so both outcomes are certain (`CHECK_WEAK`); the game plays both teams at full pace, and
  the `--result` shots come from those check matches (the win shot's possession figures look odd for a 4-0).
  There is no difficulty row in Settings.
- **physics:** three hand-built levels, no level select or saved progress; the camera cuts to a fixed view of the
  stand instead of following the ball.
- **shmup:** one stage and one boss, no continues and no saved high score; shapes, not sprites (the old sprite
  sheets in examples/shmup/assets and tools/gen_sprites.py are no longer used). The difficulty is set against the
  autopilot, which never needs a bomb, so a first-time player will find it harder.
- **Pause -> Title:** as in the other starters, Title's Play after a pause starts a fresh round in these six.

## Genre Phase 1 game kit

- **Text:** left to right only: no right-to-left (Arabic, Hebrew) and no shaping (Indic, Thai); CJK is not in the
  bundled font. No SDF text; no hinting, so small text on the 2D starters' 480 x 270 view (scaled up) can space
  glyphs unevenly by a pixel. Marks with no precomposed letter are centred, not placed by GPOS mark attachment.
  Cubic (CFF / OTF) and colour fonts are not read. The menus are translated into four languages (English,
  Russian, Greek, Czech); the starters' own HUD strings are English only.
- **Inventory:** one grid at a time (no drag from a chest to the bag), no multi-cell or rotated items; the topdown
  starter uses the built-in icons. Items cannot be dropped or used from the bag (draughts are drunk with R).
- **Quests:** built in code; no JSON quest format, no quest givers or branching; the journal has no categories.
- **Abilities:** no starter uses area or point targeting yet; no immunities, absorb shields or diminishing
  returns; the topdown autopilot plays a lot better with abilities (the run is about 8 s instead of 11 s) and the
  slimes do not use abilities.
- **Minimap:** rects only (no map image); no minimap clicks in rts_skirmish; the topdown starter has none.
- **Tweens:** f32 / vec2 / vec4 only (no paths or bezier curves), one timescale per pool. The puzzle, card and
  other 2D starters do not use them yet; only the topdown starter does.
- **3D starters:** the kit draws through gl3d_ui (the menus' Unicode text does), but no 3D starter has a bag,
  quests or abilities yet.

## Genre Phase 2 local play and feel

Every Phase 2 check runs on synthetic input (virtual pads, scripted keys, synthetic SDL finger events) and a
virtual audio clock: no real touch screen, pad, rumble motor or sound device was used to test it.

- **Split screen** ([SPLIT-SCREEN](SPLIT-SCREEN.md)): only racer3d uses it, and its local play is versus (no co-op
  starter, no 2D starter with local players). Split frames skip TAA, SSAO, volumetrics, clouds, depth of field and
  motion blur; shadows are redrawn per view. No online play here (the netcode is separate).
- **Rhythm** ([RHYTHM](RHYTHM.md)): with a device the clock is as precise as one callback block (about 23 ms)
  smoothed by wall time; the device's own output latency is what the calibration removes. One generated song, no
  chart editor, no touch lanes in the starter, and it does not use the adaptive music.
- **Adaptive music** ([ADAPTIVE-MUSIC](ADAPTIVE-MUSIC.md)): sections change by a cut on the boundary (no
  transition segments or crossfades), one tempo and meter per instance, layer fades start up to a frame after
  their beat, set up in code (no authoring format). Only topdown uses it.
- **3D audio** ([AUDIO-3D](AUDIO-3D.md)): stereo pan only (no HRTF, front and back sound alike); occlusion is one
  ray per source (no diffraction or materials); a small comb / all-pass reverb (its tails measure 14-22 % shorter
  than the presets' settings), no convolution or early reflections from geometry; doppler is per frame. Sounds
  played through SDL_mixer directly (`game_sfx`, its music loop, menu clicks) are not placed, filtered or muffled by
  the pause snapshot; only stream voices are. In split screen the listener is player 1. The fps arena has no
  `--audio-debug` overlay (racer3d does).
- **Touch and haptics** ([TOUCH](TOUCH.md)): rumble reaches game controllers only (no phone vibration); menus take
  touches as the single-finger clicks SDL makes from them (no touch scrolling); no rotation gesture or double tap;
  the on-screen controls have one stick (no twin-stick aim) and cannot be moved or resized; gyro and
  accelerometer are read but no starter uses them.
- **Video** ([VIDEO](VIDEO.md)): only the engine's own `.vev` plays. H.264, VP9 and AV1 (MP4, WebM, MKV) are not
  supported: no decoder is in the toolchain or bundled, so outside video has to be turned into frames and
  encoded. The codec is lossless (no motion compensation), so filmed footage or moving cameras make big files;
  the sound track is mono; a player's sound stays registered on the stream (sources are not removed); decoding is
  on the main thread; no subtitles. Only the rhythm starter's intro uses it; no 3D starter plays video and the
  cinematics sequencer does not export to it yet.

## Genre Phase 3 characters and cinematics

- **Spring bones are not done** (the optional fifth system): hair, tails and cloth strips do not swing on their
  own; nothing in the engine simulates secondary motion on a skeleton.
- **Shooter** ([SHOOTER](SHOOTER.md)): arms are procedural blocks (no skinned first-person arms or reload clips);
  the viewmodel pass is GL only; no attachments or networked weapons; cover follows one wall (no corners, no
  cover-to-cover move); the fps bots keep their own simple weapon and use no cover.
- **Cinematics** ([CINEMATICS](CINEMATICS.md)): a sequence does not branch inside (a laid dialogue ends at a
  choice); `.vev` exports are large (the stealth intro: 448 frames, 921.5 MB at 1280x720) because the codec is
  lossless; the stealth starter's export carries no soundtrack (`r3d_seq_export` takes one, the starter does not
  mix it offline).
- **Ragdolls** ([RAGDOLL](RAGDOLL.md)): no hit reactions on the living, no get-up blend, no powered joints; limits
  are projected (a fast impact can overshoot for a frame); knees and elbows stay straight on the starters'
  seven-bone humanoid.
- **Blend shapes and faces** ([BLEND-SHAPES](BLEND-SHAPES.md)): the starters draw them with GL only (the Vulkan
  model path has them too); 8 active targets per draw; instanced draws and the motion-vector passes ignore morphs;
  tangents are not morphed; lip-sync analyses clips ahead of time (no live tap on the mix) and the text visemes are
  spelling based, not phonemes. The procedural head is stylised; no scanned or authored face ships.
- **Lantern Yard** (`--kind stealth`): the scripted careful pilot is a wait-and-sneak script, not a planner: it
  wins on seeds 1, 2, 7 and 9; on seeds 3-6, 8 and 10 a guard's starting phase catches it and `--seed N` reports
  `FAIL the careful pilot was caught` (the game itself plays on any seed). One yard; no distractions, light-based
  visibility or disguises; crouching is the walk with lowered hips (the model has no crouch clip).

## Genre Phase 9 frontier

See [VOXELS](VOXELS.md), [DESTRUCTION](DESTRUCTION.md) and [MODDING](MODDING.md).

- **Voxels:**
  - One meshing method (greedy blocks): no smooth or marching-cubes surfaces, no slopes, no transparent blocks
    sorted back to front.
  - No block light propagation: lamps are engine point lights, and AO is per corner.
  - No LOD for far chunks: the load radius bounds the view.
  - CPU meshes are kept per chunk (about 116 KB on average) for re-upload; nothing compacts them.
  - Generated chunks are not saved, only edited ones: changing the generator changes an old save's unedited ground.
- **Destruction:**
  - Pre-fracture takes boxes only (Voronoi cells or plane cuts). There is no fracture of arbitrary meshes and no
    authoring of fracture patterns.
  - Support is connectivity to an anchor, not stress: a one-piece bridge holds any weight.
  - Debris are convex hulls on the engine's own solver. Piles jitter, and 128 live pieces cost about 1.6 ms a step.
  - Slivers thinner than 5 cm crumble to dust instead of becoming bodies (on purpose, because the solver cannot
    hold them).
  - `test_hull_thin_plate_lands` passes with or without the `hull_tri` fix it was written for: it does not reproduce
    the original fall-through. The fix was checked by the Wreckyard runs (no debris below the floor).
- **Scripts and mods:**
  - The language has numbers, strings, booleans and nil only: no tables, lists, closures or modules.
  - The instruction budget check costs about 64 % on tight arithmetic loops (one compare per instruction).
  - Mods carry data and scripts only, not meshes, textures or sounds.
  - No mod browser or downloads, and archives are not signed: the sandbox (no file, network or process access,
    the budgets) is the protection.
  - Reload swaps scripts at once and keeps the game variables, but script globals start over. Data changes reach
    Wisp Keep on the next round.
- **Starters** (box art, GL only):
  - **Beacon Isle** (`--kind voxel`): five block kinds and crystal, no crafting, animals or enemies. The scripted
    pilot tunnels and pillars up; it is a script, not a planner.
  - **Wreckyard** (`--kind arena`): rams only (no weapons), one yard, three AI drivers. The scripted good pilot wins
    on seeds 1, 2 and 4 of 1-8 (the checks use those); a four-car brawl is chaotic, and on other seeds it is
    wrecked.
  - **Wisp Keep** (`--kind modkit`): two enemy kinds and one strike. There is no in-game page to switch mods on or
    off (`--no-mods` plays without them; the engine has `mod_enable` and `mod_config_*`). The mods panel is
    read-only.
- **Vulkan:** voxel storage, meshing, collision, fracture, scripts and mods are renderer-independent, but `vk3d` has
  no voxel chunk pass and the three starters draw with GL only.

## Genre Phase 8 open worlds

See [OPEN-WORLD](OPEN-WORLD.md).

- **Streaming:**
  - One world per stream, square cells on a flat grid; no caves, overhangs or voxel edits (heights and props only).
  - Authored ground is a height map (`heightmap`, one per world, PNG only; no brush or editor view for it: the
    Level tab sculpts a terrain node of its own), then paths and mounds (`shapes`). A path's bed is straight between
    its points, and paint is as coarse as the splat (`splat_res` texels a cell, 32 by default). The whole map stays
    in memory: 2 bytes a pixel, 4 for the splat.
  - Height brushes and prop edits are kept per cell for ever: the save grows with every edit and has no compaction.
  - Generation is CPU only, on the Streamer's workers.
  - The budget counts each cell (its CPU data and the GPU textures gl3d_world_sync reports), not the prop models,
    impostors, water or the GI grid.
- **Drawing:**
  - Props are one model per kind, full or impostor, with no crossfade between them.
  - There is no far-terrain proxy beyond the load radius: the horizon is fog and sky.
  - The offscreen drawn trip runs at about 30 ms a frame at p50 on the CPU side; it has not been profiled or tuned,
    and the first frame builds the first cells (about 380 ms).
- **Water:**
  - Sine waves only (no FFT ocean, no wakes or splashes, no interaction ripples).
  - Lakes and rivers are axis-aligned rectangles at one level; there are no waterfalls or slopes.
  - Buoyancy is per column with no hydrodynamic lift. The boat is in world_lab only; no starter drives one.
- **GI over streamed cells:**
  - Props trace as boxes, not their meshes.
  - One grid round the camera; distant cells get the sky and the bounce volume only.
  - Tracing a cell costs about 28 ms of worker time, so cells that come in at speed light up a few frames late.
- **Determinism:** the starters keep runs identical by looking only within a fixed radius and priming cells they
  need. A game that reads farther, or reads what the renderer has loaded, can differ between runs.
- **Starters** (all box art, GL only, no save mid-round except Castaway's dawn save):
  - **Emberwild** (`--kind openworld`): one weapon and one raider kind, no ranged combat, blocking or dodging;
    the hero and the raiders are animated characters (a raider who falls just disappears), the horse is boxes at a
    fixed seat.
  - **Castaway** (`--kind survival`): kits are placed whole (no building pieces or snapping); no animals or thirst;
    one save slot.
  - **Starlane** (`--kind space`): one ship, no combat, pirates or upgrades; stations do not orbit or spin; the
    cruise drive is a speed rule; markets are independent.
  - **Ashfall** (`--kind extraction`): one weapon and one enemy kind, no other raiders or trader; the storm is a
    timer with a health drain, not a moving circle; the stash only stores.
- **Vulkan:** `vk3d` draws streamed terrain cells, their props and the probe grid (`vk3d_stream.odin`, used by
  `world_lab`), but it has no water pass. The open-world starters draw with GL only.

## Genre Phase 7 online

- **Listen servers only** ([ONLINE](ONLINE.md)). The starters run their server inside the player's process; there
  is no dedicated-server binary. The lobby server runs inside net_lab and the tests.
- **Full snapshots.** No delta compression against acknowledged baselines and no per-client bandwidth budget or
  congestion control beyond the AOI cap and the MTU check.
- **Prediction is own movement only.** Shots, hits and abilities wait for the server.
- **NAT traversal** is tested against simulated cone and symmetric filters on loopback. No real NAT, no IPv6, and
  the relay is the lobby's own socket (no relay allocation or limits).
- **Matchmaking** is one rating with a widening window: no parties, regions, latency or roles. Lobby state is in
  memory only.
- **Steam and EOS are stubs** that answer `.Unavailable`; no SDK is linked and nothing is verified against one.
- **Fixed seats.** No drop-in / drop-out mid match in the client-server starters. The lockstep session supports
  rejoin; rts_skirmish does not expose it.
- **Crossfire Yard online** (`--kind fpsonline`): two client seats (you and a bot client) and two server bots;
  hitscan and rockets are not predicted on the client.
- **Riverline Skirmish online** (`--kind rtsonline`): two peers; plain UDP (the session works over the sealed
  transport, the starter does not open it secure); at 200 ms RTT the two-turn delay is too short and turns
  stretch to 158 ms.
- **Ember Crossing** (`--kind moba`): one hero kind, no items, shop, jungle or fog of war (the AOI filter only
  trims what is sent); abilities choose their own targets.
- **Clockwork Brawl** (`--kind autobattler`): nine units and three traits, no items or augments; the other two
  seats are server bots.
- **Lantern Watch** (`--kind coop`): one player kind, no friendly fire or aiming, three fixed seats; `--couch`
  shares one screen and one keyboard (no split screen).
- **MMO**: zone sharding, persistence and a rendering MMO client are still not done.
- **Vulkan**: the netcode, lockstep, lobby and platform layers are renderer-independent; the 2D starters and
  net_lab draw with the SDL renderer; fps_arena and rts_skirmish online keep their offline renderer (GL).

## Genre Phase 6 scale

- **Instanced batches are culled on the CPU** ([SCALE](SCALE.md)). `inst_set_build` uses the same sphere test as
  the GPU cull pass. The GPU cull / Hi-Z path (`gl3d_cull.odin`) compacts matrices only and does not carry the
  tint and pose records, so it is not used for these batches.
- **Animation at scale is baked frames.** There is no blending between clips, no per-instance IK and no
  attachments. Palettes hold four joints per vertex.
- **ECS tables** have no change detection, relations or queries cached across frames. `Ent_World` (names,
  scenes, hierarchy) stays on the sparse-set pools.
- **Formations** above 2,048 units use a windowed 2-opt, so a few far crossings can remain. `rts_skirmish` has no
  formation picker (lines up to eight, ranks above).
- **The crowd** is local avoidance only: goals come from flow fields or formations, with no congestion model. The
  scale lab's 40k-unit scene is over a 60 fps budget on integrated graphics at every tier: the governor ends at
  Performance, p50 about 25 ms.
- **Ford of Ashes** (`--kind towerdef`): one map, no mazing (towers stand beside the road), no 3D view.
- **Hollowmere** (`--kind colony`): no moods, relationships, raids, rooms or research; one valley size.
- **Bullet hell** (`--kind shmup --hell`): one boss of four phases; no scoring chains, rank or replays of a hell
  run. The game uses the pass over the pool (one player); the grid is measured in `--hell-bench`.
- **Lantern Tide** (`--kind horde`): one hero, one map. The Warden is a big foe, not a scripted boss. Upgrades are
  numbers (no new weapons with their own art). At 420 foes on integrated graphics the governor settles at
  Performance, p95 about 19 ms. The crowd is steered at 15 Hz and moves on its velocity between steps.
- **Riverbend** (`--kind city`): no traffic, services (power, water, fire), terrain height, districts or
  policies. Commuters are paths over the road grid, not simulated people. Seeds change only the river and the
  woods.
- **Vulkan**: the data side (tables, grid, crowd, formations, instance build, bakes, knobs) is backend-neutral.
  The instanced draw with tints and pose palettes (`gl3d_inst.odin`) is GL only; the Vulkan path
  draws instances by matrix, without per-instance tint or baked pose palettes.

## Genre Phase 5 procgen and environment

- **The walking-sim starter and the 3D view of the 4X map are not done** (the optional fourth item). The pieces
  exist (terrain and biome heightfields, Poisson scatter, the environment kit over a 3D look, cutscenes and
  dialogue for notes); no `--kind walk` starter uses them.
- **Procedural generation** ([PROCGEN](PROCGEN.md)): WFC is the tiled model only (no overlapping model learned from
  a sample, no symmetry expansion, at most 64 tiles); the rule sets in the tests and pcg_lab never need a restart,
  so the restart path is covered by contradiction tests rather than a hard rule set; the key-lock solver checks an
  order the game gives, it does not place keys; biomes have no rivers, erosion or plates.
- **Hex and iso grids** ([HEX-ISO](HEX-ISO.md)): hexes are filled polygons (no textured hex tilemap renderer, no
  hex `Tilemap` storage type); iso has no sprite sorting helper beyond `iso_depth`, no wall fading and no 3D iso
  camera preset; hex A* is not hierarchical. No starter renders an iso map (only pcg_lab `--view iso`); the tactics
  sample stays on squares.
- **Environment** ([ENVIRONMENT](ENVIRONMENT.md)): the sky is hand-set curves keyed on the sun's elevation; snow
  cover and wetness reach the 3D look's wet surfaces but no material gets snow on it (the farm draws snow in 2D);
  the 3D rain and snow emitters follow the camera but their particles stay in world space, so at flight speed the
  air behind the camera thins; `indoors` is a number the game sets (no occlusion volumes); no wind on vegetation;
  the flight sample's moon is a lit disc without phase shading.
- **Deepwell** (`--kind roguelike`): five fixed floor recipes (the layout kinds do not shuffle between floors); no
  inventory screen or ranged attacks; WFC is not used for its floors. The built-in pilot wins 29 of seeds 1-30 (the
  game plays on any seed; the check needs one win and one loss on the scripted input path).
- **Shardlands** (`--kind fourx`): no diplomacy, tech tree, trade, naval units or map sizes; the rival AI is a
  rule-based planner; the built-in pilot (the rival AI on your side) wins 21 of seeds 1-30, the rest it loses on
  score or the capital; 2D only.
- **Brightacre** (`--kind farm`): one field, no villagers, relationships, animals or tool upgrades; winter ends the
  game; one save slot that the first Play of a session continues.
- **Vulkan**: the three kits are CPU-side data. The environment look goes through `R3D_Look`, so the Vulkan path
  draws what it already supports of the look; clouds and the rain / snow particles are on the GL path, as are the
  new starters (SDL 2D) and the flight sample.

## Genre Phase 4 physics and vehicles

- **Golf mini starter and soulslike groundwork are not done** (the optional fifth item). P3D has what a golf
  starter needs (balls with materials, rolling friction, continuous collision, a trigger for the hole); no starter
  uses it. Third person with cover exists in the stealth starter (Phase 3); there is no lock-on, stamina or
  dodge-roll groundwork.
- **3D rigid bodies** ([PHYSICS3D](PHYSICS3D.md)): a many-sided hull turned on another many-sided hull wobbles for a
  few seconds before it sleeps; hull building is O(n^4) on up to 64 points and there is no convex decomposition
  (use compounds); continuous collision sweeps a sphere (inner radius for boxes and hulls) and drops the rest of
  the step after a hit; no box or capsule casts, no breakable joints.
- **Vehicle sim** ([VEHICLES](VEHICLES.md)): no bikes or boats; no clutch pedal or stalling; no tyre temperature,
  wear, pressure or camber, no suspension geometry; no ABS; load transfer lags one step; the AI karts never drive
  the sim model.
- **2D rigid bodies** ([PHYSICS2D](PHYSICS2D.md)): no continuous collision beyond the speculative margin (a bullet
  can tunnel through a thin static piece); convex shapes only, at most 8 vertices, no compound bodies; no mouse,
  gear or pulley joints; no debug-draw helper; the platformer starters keep collision2d.
- **Flight** ([FLIGHT](FLIGHT.md)): the craft is not in the rigid-body world (it meets the ground callback and the
  game's own shapes); one rigid body with no damage, fuel burn, propeller effects or ground effect; constant wind
  only; fixed gear; no Mach effects; no orbital mechanics; no rotor model; the floating origin rebases only what
  the game moves.
- **Tumble Works** (`--kind physpuzzle`): three levels, no level editor; the seed does not change the puzzles (it
  only names the run).
- **Skyline Rings** (`--kind flight`): one aircraft and one spacecraft; the rocks are spheres; the valley terrain is
  a generated heightfield with no trees or buildings.
- **Vulkan**: all four systems are CPU side; the camera roll goes through the shared `r3d_camera_view`, but the
  new starters draw through the GL 3D renderer and the SDL 2D renderer like the others.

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
  the game sets up its environment, and texture tiers and draw distance do not change. The `3d`
  template and most 3D starters get the tier through Scene_Gfx; tactics3d, horde and city run the governor
  themselves and change the render scale too.
  The thresholds are tuned on synthetic streams and one desktop GPU, not across hardware.

## Probe GI and reflection probes

See [PROBE-GI](PROBE-GI.md).

- **Vulkan:** `vk3d` has the probe grid and baked and live reflection probes (`vk3d_probegrid.odin`,
  `vk3d_refprobe.odin`, `vk3d_refprobe_live.odin`). Scene_Gfx does not use them yet, so in the starters both are
  GL only.
- **Probe tracing:** probes are traced on the CPU against the static triangles the game passes in. Moving
  characters receive GI but neither cast nor block it. A changed scene needs the game to rebuild its
  `R3D_Tri_Mesh` and mark the region dirty. A sun change marks nothing; it converges through the rotating slice in
  about a grid's worth of frames. Over a streamed world this is closed: `world_gi_update` (genre Phase 8) rebuilds
  the mesh from the loaded cells and marks the grid when the sun or the sky ambient changes, so only hand-built
  scenes (tactics3d) still wait for the slice.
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

## Level tab

See [LEVEL-TOOLS](LEVEL-TOOLS.md#limits).

- **Running games:** a game builds the level when it starts; edits show after a restart.
- **Starters:** each keeps its own ground, props and spawn points; in some, a level piece is only a wall.
- **Desktop build:** the tab was tested in a browser, not yet in the packaged Studio app.

## MakeHuman people

See [MAKEHUMAN](MAKEHUMAN.md).

- **Faces:** they do not move. The rig has no jaw or eye bones, and the build exports no blend shapes, which
  `face3d.odin` could play.
- **Hair:** alpha-cutout cards with hard edges.
- **Detail:** one level of detail, 25,000 to 38,000 triangles a person.
- **Clips:** checked with the CC0 King's clips under Mixamo bone names; no real Mixamo file has been tried.

## Menus

- **Controls page:** a long list scrolls with the cursor (keys, pad, or a click on the "more" line); there is no
  mouse-wheel scrolling. Up to 120 gameplay actions are listed.
- **Menu sounds:** only the 2D template and the topdown starter click on menu input; the other starters' menus are
  silent (the volume sliders still drive their sound).
- **Pause → Title:** in the older starters, Play on that Title page resumes the current run; only the six genre
  Phase 0 starters start a fresh round there.

## Platforms and sound

- **Windows:** built and smoke-tested only by cross-compiling and running under Wine, and in CI (native headless
  smoke plus the `windows-packages` zips). Nobody has played it on a real Windows machine yet.
- **Sound:** every game's sounds are checked by numbers only (`tools/audio-check.sh`: they load, peak below 0 dBFS,
  not silent). How they actually sound has not been reviewed by ear.

Details of each genre's coverage: [GENRES.md](GENRES.md).
