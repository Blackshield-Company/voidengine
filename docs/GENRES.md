# Genre coverage: gap analysis and build plan

What Void Engine needs for each common game genre, what exists today (with file paths), and what is missing.
Then an ordered build plan (G1, G2, ...), genre-agnostic foundations first.

**Status words.** A genre is only called **proven** when a sample or a test in this repo exercises the systems
that genre relies on (path given). **Partial** means real building blocks exist and are tested, but a game of
that genre would still need the listed gaps. **Not yet** means the defining systems are missing.

Written Dec 11, 2026 (Phase A, `feat/3d-core`). Update the status column when a sample or test lands.

## Summary

| Genre | Status | Proof / main gaps |
|---|---|---|
| Platformer (2D) | **proven** | tests/test_platformer.odin, tests/test_tilemap.odin; vertical slices examples/ashen_keep and examples/neon_relay (fight, climb, pickup, save/load, packaged); Into the Fray builds on it. Gap: UI, save/load glue |
| Shoot 'em up / arcade (2D) | **proven** | examples/shmup (sprites, particles, audio, Sprite_Batch) |
| Puzzle / casual | **proven** | examples/puzzle (match-3). Gap: UI widgets, text |
| Action-adventure / third person (3D) | **proven** (movement, riding, camera) | examples/templar_valley + `--fixture all` (8 routes), tests/test_onfoot_*.odin, test_ride*.odin; vertical slice examples/dusk_chapel (melee foe, relic, save/load, packaged). Gap: combat, hit reactions, AI |
| Action RPG (ARPG) | partial | templar_valley character stack; Gap: combat/abilities, stats/inventory, AI, UI, save/load of world state |
| FPS / TPS | proven | sample examples/fps_arena (four KCC bots, behaviour tree + perception, hitscan stopped by cover, rerun hash-identical); tests/test_camera_rigs.odin (FPS rig, hitscan, lag rewind), tests/test_netcode.odin (prediction + reconciliation over a lossy link), tests/test_net_udp.odin (UDP transport), tests/test_projectile3d.odin (ballistic projectiles, aim solver). Gap: weapon/animation layer, first-person arms pass, networked arena |
| RTS | proven | sample examples/rts_skirmish (two AI teams: flow fields + crowd avoidance + per-team fog + utility commanders, rerun hash-identical); tests/test_camera_rigs.odin (RTS rig, pick, box select, orders), tests/test_pathfind.odin (A*, flow fields), tests/test_crowd.odin (local avoidance: crossing columns, 12-agent antipodal circle, parked units), fog of war per team on the shadowcasting FOV (grid_fov.odin `Fog_Map`). Gap: lockstep session over a transport, 3D unit rendering at RTS counts, player control |
| MOBA | not yet | rig + nav + replay exist; Gap: server-authoritative netcode, abilities, lane AI, matchmaking |
| MMORPG | partial | AOI grid (aoi.odin), UDP transport, quantised serialize, sample examples/mmo_server (20 Hz server, 1500 NPCs, AOI-filtered replication over lossy loopback UDP, replicas == server view, ~80x less than broadcast); Gap: zone sharding, persistence, a real client, scale tests beyond 1.5k |
| Racing | proven | sample examples/kart_racer (six AI cars, pure pursuit + grip-limited braking, overtaking lanes, hill, laps, rerun hash-identical, 0 ticks off track); tests/test_vehicle3d.odin (raycast vehicle: suspension rest height, acceleration, braking distance, turning radius, grip limit, ramp, turning on a slope); Gap: track spline tools, chase-cam 3D presentation |
| Fighting | proven | sample examples/fighter (jab -> lunge cancels for 2-hit combos; two CPU peers with rollback over a jittery fake link or real UDP with 25 % loss, state == offline replay); tests/test_sim_replay.odin + tests/test_rollback.odin (deterministic sim, rollback with prediction), tests/test_fight.odin (frame data: startup/active/recovery, hit/hurt boxes mirrored by facing, hit/block stun, chip, pushback, trades; frame advantage in the sim equals the standard formula), UDP transport (net_udp.odin), input buffer with numpad motion inputs (236 + P within a window, press buffering, consume), cancels on contact within a window + combo counter (a cancel combos where the same link does not). Gap: juggles and air states, keyboard play, frame-data authoring |
| Survival / sandbox | partial | terrain + LOD + floating origin + serialize; sphere, box and capsule rigid bodies (rigid3d.odin, rigid3d_shapes.odin), world edit log with save/load (world_edits.odin); Gap: general convex hulls, building pieces / snapping, inventory, async streaming |
| Simulation / management | partial | deterministic clock, Rng streams, serialize; Gap: UI (critical), ECS scale |
| Roguelike | proven | seeded room-and-corridor dungeons (grid_dungeon.odin), symmetric shadowcasting FOV + fog of war + energy turn scheduler (grid_fov.odin), A* chasers, immediate-mode UI log; sample examples/roguelike (headless, checks its invariants; keyboard play, potions and a blade, save/load with a replay check since 2D-G9); Gap: floors / stairs |
| Sports | partial | sample examples/futsal (5-a-side: rigid3d ball in a boarded arena with goal nets, crowd-avoiding players, team AI with chaser / support shape / keeper, possession with tackles, pass / shoot / carry decisions and off-ball runs; ball never leaves the arena, rerun hash-identical); Gap: formations beyond one shape, set pieces, animation matching, netcode on top of net_udp |
| VR | not yet (later) | Gap: Vulkan parity first (ENGINE-AUDIT R7), then OpenXR |

## 2D coverage

Every genre on the SDL 2D path (branch `feat/2d-genre-kit`, Dec 13, 2026). A genre is **covered** in 2D when a
sample or starter in this repo builds headless, checks its own invariants, renders a `--shot` offscreen and runs
in the gate (`make samples` or `make templates-check`). Not a 2D rewrite: existing samples are filled in and
made into starters; new genres get small engine-generic systems plus one sample each.

Every starter uses `ve.Game_Menu`, starts on Title, pauses on Esc / pad Start, saves settings and rebound controls
in its own data folder, and renders Title / Pause / Settings / Controls with `--shot FILE --menu PAGE`. Seeded
autopilot and ordinary gameplay shots skip menus.

| Genre | 2D status | Sample / starter | Engine systems | Gaps left |
|---|---|---|---|---|
| Platformer / metroidvania | **covered** | platformer: templates/game2d (`--kind 2d`), templates/tutorial2d, examples/ashen_keep, examples/neon_relay; metroidvania: examples/metroidvania, starter `--kind metroidvania` | collision2d, platformer, metroidvania (dash, air jumps, wall slide / jump; progression check over ability-gated links; room map), rooms (doors, fades), camera2d, parallax, light2d, post2d, particles | scrolling multi-screen rooms in the metroidvania sample (rooms are one screen), enemies and bosses there (ashen_keep has a melee foe), save rooms |
| Top-down action / RPG | **covered** | examples/topdown_rpg, starter `--kind topdown` (title / pause / settings / controls menus with rebinding, generated sound and a drone) | topdown2d (mover, dash, knockback, facing, melee box, seek), collision2d, gameplay, pathfind, light2d, post2d, particles, ui_menu, audio mixer | dialogue scripts now in core (2D-G4) for NPC talk; inventory UI |
| Twin-stick / shmup | **covered** | examples/twinstick, starter `--kind twinstick`; examples/shmup (vertical scroller, windowed) | projectile2d (bullets, aim, lead, waves), topdown2d, particles, light2d, post2d | bullet-hell patterns beyond fans; examples/shmup is still windowed only |
| Tactics / strategy (turn grid) | **covered** | examples/tactics, starter `--kind tactics` | grid_tactics (reach, paths, ranges + line of sight, distance fields, phases), rng, save, post2d, ui | fog of war on the grid (grid_fov exists), unit animation, campaign layer |
| Puzzle | **covered** | examples/puzzle (match-3), starter `--kind puzzle` | rng (seeded deals and refills), ui (score text), 2D draw | tweening library, touch input, other puzzle kinds (push / falling-block) have no sample |
| Roguelike | **covered** | examples/roguelike, starter `--kind roguelike` | grid_dungeon, grid_fov (FOV, fog, energy scheduler), pathfind, ui, serialize / save | multiple floors and stairs, an inventory screen, ranged attacks |
| Visual novel | **covered** | examples/visual_novel, starter `--kind novel` | dialogue (script language: labels, lines, narration, conditional choices, variables, if / goto, stage bg + 3 portrait slots, cmds, {var} text; runner with typewriter, backlog, save / load), light2d, post2d, ui | image portraits from files (the sample draws them from shapes), voice / audio cues per line, auto / skip modes |
| Card (deck / hand / battler) | **covered** | examples/card_battle, starter `--kind cards` | cards (draw / hand / discard / exhaust piles, seeded shuffle, reshuffle on empty, hand limit, gain / remove, energy, save / hash), rng, light2d, post2d, particles, ui | card upgrades, a map between fights, drag-to-play, rules for trick-taking / solitaire (the piles fit; no sample) |
| Fighting (2D) | **covered** | examples/fighter, starter `--kind fighter` | fight (frame data, hit / block stun, cancels, motion inputs; air: jumps, launchers, juggle limit, no air block, knockdown), rollback, net_udp, ui | sprites / animation, throws, meter and supers, character select |
| Top-down racing | **covered** | examples/topdown_racer, starter `--kind racer`; examples/kart_racer (3D) | vehicle2d (bicycle car with a grip limit, slides and handbrake drifts, surfaces, bumps; Catmull-Rom track with projection, sampling and corner speeds; laps and positions from progress; AI driver with pure pursuit and corner braking), particles, post2d, ui | split-screen / local multiplayer, ghosts, track editor, weapons / pickups |

2D polish (opt-in, engine-generic, SDL 2D path): 2D-P1 bloom + grade from the same look presets as 3D
(post2d.odin), 2D-P2 point / ambient lights with optional tile occlusion (light2d.odin), 2D-P3 spark and dust
particle presets (particles.odin). Ashen Keep and Neon Relay use them (F7 / F8, `--post`, `--lights`, `--fx` to
compare), and so do the new samples topdown_rpg, twinstick, tactics, visual_novel, card_battle, topdown_racer and metroidvania (each takes `--post LOOK|off`); puzzle, roguelike and fighter keep their flat look. Audit notes:
voidengine-q-notes/2d-genre-audit.md.

## 3D tactics and CRPG

Three turn-based genres in 3D (branch `feat/3d-tactics-crpg`, Dec 13, 2026), on the realistic gl3d look (PBR,
cascaded shadows, sky, fog, grade), not a stylised one. Same bar as the 2D coverage: a genre is **covered** when a 3D
sample builds headless, checks its own invariants, renders a `--shot` offscreen with that lighting, has a
`tools/new-game.sh --kind` starter, and runs in the gate. Systems are engine-generic files with unit tests; the samples
stay thin. Audit notes: voidengine-q-notes/3d-tactics-audit.md.

All three starters use `ve.Game_Menu`: Title / Pause / Settings / Controls with rebindable gameplay and menu
actions, saved per user in the starter's own data folder. Esc / pad Start pauses instead of quitting. An explicit
`--shot FILE --menu PAGE` overlays that page offscreen; headless checks and ordinary shots do not open menus.

| Genre | 3D status | Sample / starter | Engine systems | Gaps left |
|---|---|---|---|---|
| Squad tactics (cover shooter, XCOM-like) | **covered** | examples/tactics3d ("Ashfall Yard"), starter `--kind tactics3d` | grid_tactics (reach, paths, LOS, phases), squad_tactics (cover + flanks, hit chance from cover / range / height, AP, overwatch and reaction fire, destructible cover: misses chip it, grenades blow it away; AI, save / load), camera_rigs (squad camera on the RTS rig: glide, quarter turns, floor follow, over-the-shoulder action view; `r3d_hitscan` confirms every hit against the level), r3d_texgen (procedural PBR surfaces), gl3d look, cine_seq (skippable opening cinematic), quality_auto (auto quality, Settings row) | unit animation (static figures), abilities beyond a grenade, fog of war; AI vs AI is even only with the 1-AP opening (`opening_ap`) |
| Party CRPG (BG-like) | **covered** | examples/crpg3d ("Millbrook Road"), starter `--kind crpg` | party_rules (dice, d20 checks with advantage / disadvantage, initiative, navmesh movement budget, party + formation, pause-and-turn), navmesh (baked from the village), perception (bandit sight cones start the fight), dialogue (interactables run scripts with skill-check commands), r3d_texgen, gl3d look | spells and abilities beyond attack / heal, inventory UI, character sheets, levelling, more than one fight / area |
| Mercenary campaign (Wartales-like) | **covered** | examples/campaign3d ("The Ember Company"), starter `--kind campaign` | campaign (overworld, routes in days, encounters by danger, food upkeep, wages and desertion, weekly recruits, markets priced by stock, rewards, battle results, save / hash), squad_tactics (every road ambush is a squad battle fought by the company's own members; hp, deaths, xp and loot carry back), camera_rigs (squad camera as the map camera), r3d_texgen, gl3d look | the player's battles are watched, not commanded (autoresolved by the squad AI); no camp / skills / professions, one contract kind; on a few seeds the autopilot never hires, takes a contract or meets an ambush (none of seeds 1-60 loses hands to wages or desertion) |

## What exists today (shared systems)

| System | Files | Notes |
|---|---|---|
| Main loop, fixed 60 Hz update, hot reload with state preservation | src/core/engine.odin | `fixed_timestep`, game API with optional state save/restore |
| Entities | src/core/engine.odin (`Entity.components: map[typeid]rawptr`) | per-entity hash map; fine for hundreds, not tens of thousands |
| Deterministic sim clock, input frames, replays with checkpoints | src/core/sim_replay.odin | G1 |
| Rollback session; client prediction + reconciliation; lossy link simulator | src/core/rollback.odin, src/core/netcode.odin, src/core/net_udp.odin | G2: UDP transport with reliable + unreliable channels |
| Seeded independent RNG streams | src/core/rng.odin | |
| Serialization: primitives, quantisation, checksummed container, snapshot delta | src/core/serialize.odin | G1; save files, replays and netcode share it |
| Input: action map, rebinding, remap capture flow, text save/load, frame packing | src/core/input_actions.odin | G1 adds `input_action_capture`, `input_frame_from_actions` |
| 2D: sprites, Sprite_Batch, tilemap (+culling), parallax, particles, camera2d, pixel-fit | sprite.odin, sprite_batch.odin, tilemap.odin, parallax.odin, particles.odin, camera2d.odin, pixelfit.odin | SDL_Renderer path |
| 2D physics: tile collision with sub-stepped sweeps, slopes, one-way; platformer feel layer | collision2d.odin, platformer.odin | |
| Rooms / doors graph (metroidvania) | rooms.odin | |
| 3D rendering (GL 3.3): PBR, skinning, CSM + PCSS, SSAO, TAA + motion vectors, god rays, terrain, LOD, detail maps | gl3d*.odin, csm3d.odin, look3d.odin, r3d_lod.odin, r3d_detail.odin | docs/RENDERING-LOOK.md |
| 3D rendering (Vulkan) | vk3d.odin | sprite showcase only (void3d); Templar Valley is GL-only (R7) |
| glTF models, skeletal animation, anim graph (states, 1D blends, transitions, layers, events, root motion) | gltf.odin, r3d_model.odin, skin3d.odin, anim3d.odin | |
| IK (two-bone, foot placement), cloth | ik3d.odin, cloth3d.odin | |
| 3D static collision (triangle world, raycast, sphere/capsule queries) | collide3d.odin, ray3d.odin | no rigid bodies |
| Character controller, follow camera, occlusion readability, mount/ride | kcc3d.odin, follow3d.odin, occlusion3d.odin, horse3d.odin, ride3d.odin | |
| Cameras: free-fly, orbit, follow, FPS, RTS | camera3d.odin, follow3d.odin, camera_rigs.odin | G1 adds FPS / RTS |
| Hitscan + lag-compensation history | camera_rigs.odin | G1 |
| RTS picking, box select, order queues | camera_rigs.odin | G1 |
| Grid navigation: A*, smoothing, flow fields, bake from collision | pathfind.odin | G1 |
| Floating origin (f64 world, f32 local, snapped rebases with hooks) | floating_origin.odin | G1 |
| Heightfield terrain with chunked LOD | terrain3d.odin, gl3d_terrain.odin | |
| Audio: SDL_mixer, positional (attenuation, pan), synthesised one-shots | engine.odin, audio_spatial.odin, audio_synth.odin | |
| Editor: undoable command layer, JSON protocol, plugin manifests, studio shell | editor_cmd.odin, editor_proto.odin, editor_plugin.odin, studio/ | docs/EDITOR-PROTOCOL.md |

Cross-cutting gaps (needed by most genres): **UI framework and text rendering** (none in core), **rigid-body
physics**, **network transport**, **data-oriented entity storage + job system**, **world save/load glue**,
**navmesh + crowd avoidance**, **audio mixing buses**.

## Per-genre analysis

### Platformer (2D) - proven
- Needs: tile/slope collision without tunnelling, feel layer (coyote time, jump buffer, variable jump), camera
  deadzone, rooms, input remapping, save/load, UI.
- Exists: collision2d.odin, platformer.odin, tilemap.odin, camera2d.odin, rooms.odin, input_actions.odin,
  serialize.odin. Tests: tests/test_platformer.odin, tests/test_tilemap.odin, tests/test_camera2d.odin.
- Gap: UI/menus/text, a standard save slot helper on top of `ser_container_pack`.

### Shoot 'em up / arcade - proven
- Needs: many sprites, bullets, particles, audio, scoring.
- Exists: examples/shmup (Sprite_Batch for bullets and the enemy sheet, particles, synthesised audio).
- Gap: text/UI (the sample draws its HUD with rects).

### Puzzle / casual - proven
- Exists: examples/puzzle (match-3 on the 2D path). Gap: UI widgets, text, tweening library, touch input.

### Action-adventure / third person - proven for traversal
- Needs: character controller, camera with occlusion handling, animation graph + IK, mounts, streaming terrain,
  audio, combat, AI.
- Exists: examples/templar_valley (kcc3d, follow3d, occlusion3d, anim3d, ik3d, horse3d/ride3d, terrain + LOD,
  positional audio), 8 deterministic fixture routes (`./templar_valley --fixture all`), tests/test_onfoot_*.odin,
  tests/test_ride*.odin, tests/test_horse3d.odin.
- Gap: melee/ranged combat, hit reactions and damage, NPC AI (perception, behaviour trees), quest/dialogue data.

### Action RPG - partial
- Needs: everything above plus stats, abilities with cooldowns, inventory/loot, enemy AI packs, isometric or
  follow camera, save/load, lots of UI.
- Exists: character stack (above), RTS rig usable as an isometric camera (camera_rigs.odin), nav (pathfind.odin),
  serialize.odin, Rng streams for loot tables.
- Gap: ability system, stat/modifier system, inventory, AI, UI, world save/load.

### FPS / TPS - proven
- Needs: FPS camera, weapon handling, hitscan and projectiles, lag compensation, client prediction and server
  reconciliation, interpolation of remote players, hit registration, audio occlusion.
- Exists: `R3D_Fps_Rig` (look, pitch clamp, yaw-relative movement), `r3d_hitscan` (world vs target spheres,
  nearest wins), `R3D_Lag_Track` (rewind targets to the shooter's time), kcc3d for movement, deterministic input
  frames and snapshots (sim_replay.odin, serialize.odin). Tests: tests/test_camera_rigs.odin,
  tests/test_sim_replay.odin, tests/test_serialize.odin.
- Exists too: `Net_Predict` client prediction with server reconciliation, redundant input packets and a lossy link
  simulator (netcode.odin, tests/test_netcode.odin: client never drifts from the server at 15 % loss).
- Landed (Phase A): UDP transport (net_udp.odin), ballistic projectiles (projectile3d.odin), perception
  (perception.odin), behaviour trees (behavior.odin), and examples/fps_arena: four bots in a seeded, mirrored arena
  of crates and cover walls; capsule controllers on A* paths; one shared tree (engage what is seen / investigate
  the last known or heard position / patrol); sight cone with line of sight, footsteps and gunshots heard through
  walls, getting shot reveals the shooter; hitscan with movement-dependent spread, the first wall stops the ray
  (shots that would have hit through cover are counted); respawn at the farthest spawn. Each 2-minute match is
  simulated twice and must be hash-identical; no bot may end in a crate or outside (seeds 1-4 pass, ~0.35 s for
  both passes, 50-56 % accuracy, 34-52 frags).
- Gap: weapon/animation layer, first-person arms rendering (separate FOV pass), the arena over the real UDP link
  with prediction + lag compensation (all three exist, not wired together), a player-controlled windowed mode.

### RTS - proven
- Needs: top-down camera (pan, zoom, rotate, edge scroll), picking, box select, control groups, order queues,
  pathfinding for many units, flow fields, local avoidance, fog of war, deterministic lockstep, minimap, UI.
- Exists: `R3D_Rts_Rig`, `r3d_pick_ground`, `r3d_select_in_rect`, `R3D_Order_Queue` (camera_rigs.odin); A*,
  smoothing and flow fields with a collision bake (pathfind.odin); deterministic clock + input replay
  (sim_replay.odin). Tests: tests/test_camera_rigs.odin, tests/test_pathfind.odin.
- Landed (Phase A): crowd avoidance (crowd.odin), per-team fog of war (grid_fov.odin), utility AI (behavior.odin),
  immediate-mode UI (ui.odin), and examples/rts_skirmish: a mirrored seeded map (rock fields, river, two bridges),
  bases training soldiers and archers up to 24 per team, one flow field per team order, units steering to a
  flow-field carrot with crowd avoidance and wall sliding, engagements only on enemies the team sees at the moment
  of the hit, commanders picking Attack / Defend / Regroup with hysteresis. Each run is simulated twice and must be
  hash-identical (lockstep-ready); no unit may end in rock or water. 5 simulated minutes take ~0.7 s per pass.
- Gap: a lockstep session over a transport (G2), 3D instanced unit rendering at RTS counts, player control
  (the rig, picking and order queues exist), minimap, spatial grid for the crowd above a few hundred units.

### MOBA - not yet
- Needs: server-authoritative netcode with prediction, lane pathing, abilities and status effects, an
  isometric camera, matchmaking, replays, anti-cheat on the server side.
- Exists: rig, nav, replays, serialize (as above).
- Gap: everything networked (G2, G8), ability system, minion AI.

### MMORPG - partial
- Needs: dedicated server process, interest management (area-of-interest grid), sharding / zone servers,
  persistence (database), large-world streaming, floating origin, chat/UI, thousands of entities.
- Exists: floating_origin.odin, terrain chunks + LOD, serialize.odin (snapshot delta for replication).
- Landed (Phase A): UDP transport (net_udp.odin), AOI grid with hysteresis (aoi.odin), ECS + job system + task
  graph (G6), async streaming + world edit log (G7), UI (G3), and examples/mmo_server: a headless 20 Hz
  authoritative server, 1500 wandering NPCs + one avatar per client, each client sent only its area of interest
  over real loopback UDP with 1 in 5 packets dropped: spawns / despawns on the reliable channel, quantised moves
  on the unreliable one tagged with the tick (clients drop stale or premature moves), a final keyframe repeated
  until it lands; at the end every client's replica equals the server's view exactly (seeds 1-9; a client that
  ignores despawns fails it), at ~80x less traffic than broadcasting the world. `make samples` runs it.
- Gap: zone sharding and handoff, persistence (database), a rendering client with interpolation, delta
  compression against acked baselines, scale tests at 10k+ entities.

### Racing - proven
- Needs: rigid-body physics, raycast or tyre-model vehicles, track spline tools, chase camera, replays, ghosts.
- Exists: follow-camera code, replays (sim_replay.odin), terrain.
- Landed (Phase A): raycast vehicle with spring/damper suspension and a bicycle tyre model (vehicle3d.odin; the
  suspension follows the chassis pitch and roll, so the car keeps its grip and steers on slopes), sphere rigid
  bodies (rigid3d.odin), and examples/kart_racer: six AI cars on a seeded closed track over a 3.5 m hill; pure
  pursuit steering, braking for the slowest corner within reach from the grip limit, per-driver skill, recovery
  when wide or turned round, car-to-car bumps, lap counting from centre-line progress, cool-down laps. Each race is
  run twice and must be hash-identical; every car must finish with 0 ticks off the tarmac (seeds 1/4/8/11 pass).
  Building it found the slope bug: with a level chassis the downhill axle hung unloaded and the car could not
  turn downhill (fixed, test_vehicle_turns_on_slope).
- Overtaking: a car with a slower one in its lane within 14 m ahead moves to the other side (3 m off the centre
  line) and back after: 14-29 overtakes per 3-lap race, contact ticks down 2-5x (seed 8: 25254 -> 4489).
- Gap: track spline tools, a true racing line (apex / late braking), chase camera + 3D presentation, ghosts.

### Fighting - proven
- Needs: bit-exact deterministic simulation at a fixed tick, input buffering with motion inputs, rollback
  netcode (predict remote input, resimulate on correction), frame data, hit/hurt boxes, replays.
- Exists: Sim_Clock + Input_Frame with edge detection (sim_replay.odin); Rng streams; state hashing; rollback
  session with input prediction and resimulation (rollback.odin, G2 slice). Tests: tests/test_sim_replay.odin,
  tests/test_rollback.odin (two peers over a simulated delayed link converge to identical state hashes).
- Landed (Phase A): frame data + hit resolution, input buffer with motion inputs (fight.odin), UDP transport
  (net_udp.odin), and examples/fighter: two CPU peers, each with its own rollback session and a brain that reads its
  own predicted state, exchange inputs over a fake link (6-9 frames latency with reordering, input delay 2); jab,
  heavy, sweep (2K), 236P lunge, stand / crouch block, chip, pushback, rounds. The run ends by checking that both
  peers hold the same confirmed state and that it equals an offline replay of the logged inputs (seeds 1-3, latency
  0 / 6 / 10: all match, ~2300 rollbacks per minute); a broken state load makes it fail (exit 1).
- `--udp`: the same match with the inputs carried by real loopback UDP sockets (net_udp.odin handshake, unreliable
  channel, each packet repeating the last 8 inputs, 1 in 4 packets dropped both ways: ~1800 of ~7200 lost per
  minute) and still peers == offline replay (seeds 1-3); `make samples` runs it.
- Gap: combos and cancels, a windowed keyboard play loop between two machines, frame-data authoring.

### Survival / sandbox - partial
- Needs: large worlds, streaming, building/voxel or prop placement, rigid bodies, inventory/crafting, day-night,
  persistence of player edits.
- Exists: terrain + chunk LOD, floating origin, look presets (time of day lighting data), serialize.odin, editor
  command layer (undoable world edits).
- Gap: rigid bodies (G4), streaming + save of edits (G7), inventory/crafting, UI.

### Simulation / management - partial
- Needs: deterministic tick, many agents, data-heavy UI (tables, graphs), save/load, time controls.
- Exists: Sim_Clock (with max-steps for fast-forward), Rng streams, serialize, grid nav.
- Gap: UI framework (critical), data-oriented entities + jobs (G6).

### Roguelike - proven
- Needs: grid maps, procedural generation with seeds, turn scheduler, FOV/line of sight, pathfinding, save/load.
- Exists: tilemap.odin, rooms.odin, rng.odin (streams), pathfind.odin (A*, `nav_line_clear` for LOS),
  serialize.odin.
- Landed (Phase A): symmetric shadowcasting FOV with exact integer slopes (A sees B iff B sees A, checked on a
  random map) and an energy-based turn scheduler with deterministic tie-breaks (grid_fov.odin).
- Landed (Phase A): seeded dungeon generator (rooms, L corridors, extra loops, always connected, solid border;
  grid_dungeon.odin) and examples/roguelike: a hero that explores on its own, rats / goblins / zombies at three
  speeds on the turn scheduler, monsters that see the hero (symmetric FOV), chase with A* and remember the last
  known position, melee, fog of war, and a UI side panel + message log, rendered headless to a BMP. Each run checks
  that nobody stands in a wall or on another actor and that fog agrees with sight.
- Gap: a windowed keyboard play loop, wiring save/load, items.

### Sports - not yet
- Needs: rigid-body ball physics, team AI and formations, animation matching, netcode.
- Gap: physics (G4), AI (G5), netcode (G2).

### VR - not yet (later)
- Needs: stereo rendering, OpenXR, low-latency late-latching, comfort locomotion.
- Gap: Vulkan parity for the 3D path first (ENGINE-AUDIT R7), then an OpenXR backend.

## Build plan (ordered; genre-agnostic foundations first)

| Phase | Content | Unlocks | Status |
|---|---|---|---|
| **G1** | Serialize layer; deterministic sim clock + input frames + replays; remap capture; grid nav (A*, smoothing, flow fields, collision bake); FPS / RTS rigs, hitscan, lag history, picking, box select, orders; floating origin | every genre (save/replay), RTS/FPS/roguelike prototypes, large worlds | **done** (Phase A) |
| **G2** | Netcode core: rollback session (rollback.odin), client prediction + server reconciliation and redundant input packets (netcode.odin `Net_Predict`, `net_input_pack`), lossy/jittery in-memory link (`Net_Link`), remote interpolation via `R3D_Lag_Track`, UDP transport (net_udp.odin: connect/accept handshake with per-connection tokens, reliable-ordered + unreliable channels, piggybacked acks, RTT-based resend, keepalive and timeout; tested over loopback with 1-in-3 loss): done in Phase A. Left: bandwidth budgets / congestion control, NAT traversal, encryption | fighting, FPS, co-op, RTS lockstep, MOBA | mostly done |
| **G3** | UI framework: font rasterisation (bitmap/SDF), text layout, immediate-mode widgets with retained layout, focus and gamepad navigation, theming; one implementation over the 2D batch and the GL path | every genre | partly: immediate-mode core (ui.odin: ids, hot/active/focus, label / button / checkbox / slider, vertical stack + rows, keyboard/gamepad focus navigation, theme, renderer-agnostic rect draw list, SDL adapter; zero-asset text via vendor:stb/easy_font; examples/ui_demo renders headless to a BMP); GL-path overlay (gl3d_ui.odin: `r.ui_cmds` drawn after the composite, so shots include it; templar_valley `--hud`) and the same overlay on Vulkan (vk3d_ui.odin); images and built-in icons in the draw list (ui_image.odin: shared atlas, tint, source regions, clipping); text fields and scrolling regions (exact CPU clipping of the rect list, wheel, scrollbar, no input through the clip); multi-line text area (ui_text_area: caret insert / delete, line breaks, backspace joins lines, arrows keep the column, the focused area owns the arrows and Tab leaves it, view follows the caret; optional anchor for Shift-selection across lines, copy / cut into Ui.clipboard, paste, typing replaces the selection). TTF/SDF text left |
| **G4** | Physics: rigid bodies (evaluate binding Jolt vs a small in-house solver), triggers, joints; raycast vehicle model; projectiles | racing, sports, sandbox, FPS projectiles | partly: sphere rigid bodies (rigid3d.odin: sequential impulses, restitution, Coulomb friction that makes balls roll, body-body contacts, world push-out, sleeping; tests: bounce/rest/roll down a ramp, elastic swap + momentum, a 24-ball pile settling in a box); projectiles (projectile3d.odin: exact ballistic steps, linear drag, ray / sphere sweep vs world, target spheres, bounces with restitution + friction, low/high arc aim solver). raycast vehicle (vehicle3d.odin: four suspension rays with spring + damper, bicycle tyre model with grip saturation, Ackermann radius at low speed, grip-limited understeer at speed, pitch/roll over a ramp, suspension follows the chassis on slopes). Distance joints (rigid3d.odin: rods and ropes, body-body or to a world anchor; pendulum period within 2 % of theory, chains hold their link length, slack ropes do not pull). Boxes and capsules (rigid3d_shapes.odin: box-box SAT with clipping, capsules, all shapes vs world triangles, warm starting, island sleeping; stacks of 8 hold, examples/physics3d). General convex hulls, hinge / cone joints left |
| **G5** | AI: navmesh bake (Recast-style) and queries, crowd avoidance (ORCA), behaviour trees / utility AI, perception | RTS, MOBA, ARPG, action | partly: crowd local avoidance (crowd.odin: sampled reciprocal velocity obstacles, same-side passing bias, parked agents as walls, deterministic); behaviour trees (behavior.odin: shared tree + per-agent instance, memory sequence that re-checks its conditions, reactive selector that aborts lower branches, inverter/succeeder/repeat/cooldown) and utility curves with a hysteresis pick; perception (perception.odin: sight cone + range + line of sight, hearing through walls, awareness memory with decay and last known position). navmesh (navmesh.odin: Recast-style bake from level geometry, polygon A* + funnel, agents, cached by geometry hash, 2D grid bridge) |
| **G6** | Data-oriented entities (sparse-set or archetype storage behind the existing `entity_*` API), job system for parallel systems | MMO, RTS, sim scale | partly: sparse-set storage (ecs.odin: generational ids, one packed pool per component type, O(1) add/remove/get, two-component join over the smaller pool; 50k entities in tests) next to the unchanged `entity_*` API; job system (jobs.odin: persistent worker pool, blocking parallel_for over chunks, caller takes a chunk, deterministic for independent items); queries (ecs_query: any with / without set, type-erased, walks the smallest pool; ecs_each3; ecs_parallel_each over the job system, equal to serial; Ecs_Commands to defer destroys during iteration). task graph (task_graph.odin: systems as tasks with dependencies, levelled into waves, each wave parallel on the job system, cycles reported instead of deadlocking). Archetype storage (for many-component cache locality) left |
| **G7** | World streaming (async cell load/unload; baked impostors landed in Phase A: gl3d_impostor.odin), floating origin wired into templar_valley, world save/load of edits on the serialize layer | survival, MMO, open-world action | partly: baked impostors (gl3d_impostor.odin); world edit log (world_edits.odin: place / move / remove by stable prop id, terrain height brushes, compaction, versioned checksummed save/load, deterministic replay on the regenerated heightfield). async cell streaming (streamer.odin: worker threads, nearest-first priority, cancel pending / in-flight with free-on-arrival, main-thread poll with a per-frame budget). Wiring both into templar_valley left |
| **G8** | Genre samples that move rows to "proven": fps_arena, rts_skirmish, kart racer, fighter, roguelike | proof | done: roguelike, fighter, rts_skirmish, kart_racer, fps_arena (examples/, headless, in make check); plus mmo_server for G9 |
| **G9** | MMO server: headless server runtime, AOI grid, zone sharding, persistence | MMORPG | started: AOI grid (aoi.odin: uniform cells, per-client radius with hysteresis, enter / leave events in a deterministic order; equal to a brute-force model over 2000 wandering entities and 8 moving clients, checking < 1/4 of all pairs). Headless server slice: examples/mmo_server (AOI-filtered replication over lossy UDP, replicas == server view). Sharding, persistence, a real client left |
| **G10** | Vulkan parity for the 3D path, then OpenXR | VR, portability | not started |

Compatibility rule for every phase: the public API stays backward compatible (games that build against
`src/core` keep compiling unchanged; renamed procs keep the old name as a wrapper; new struct fields go last).
