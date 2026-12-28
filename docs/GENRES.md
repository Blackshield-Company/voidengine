# Genre coverage: gap analysis and build plan

What Void Engine needs for each common game genre, what exists today (with file paths), and what is missing.
Then an ordered build plan (G1, G2, ...), genre-agnostic foundations first.

**Status words.** A genre is only called **proven** when a sample or a test in this repo exercises the systems
that genre relies on (path given). **Partial** means real building blocks exist and are tested, but a game of
that genre would still need the listed gaps. **Not yet** means the defining systems are missing.

Written Dec 11, 2026 (Phase A, `feat/3d-core`); genre Phase 0, Phase 1 (game kit, `feat/genre-phase1`) and
Phase 2 (local play and feel, `feat/genre-phase2`), Dec 14, 2026, sections below; genre Phase 6 (scale) is the last section of the phases. Update the status column when a sample or test lands.

## Summary

| Genre | Status | Proof / main gaps |
|---|---|---|
| Platformer (2D) | **proven** | tests/test_platformer.odin, tests/test_tilemap.odin; vertical slices examples/ashen_keep and examples/neon_relay (fight, climb, pickup, save/load, packaged); Into the Fray builds on it. Gap: UI, save/load glue |
| Shoot 'em up / arcade (2D) | **proven** | examples/shmup, starter `--kind shmup` ("Starfall Run": five waves and a boss, lives, bombs, weapon levels; title -> play -> win / game over -> play again; seeded autopilot + scripted input check); Phase 6: `--hell`, a bullet-hell boss of four seeded phases (spiral, fan, aimed and ring emitters into a pooled bullet store, grazes, a bomb gauge, a look-ahead autopilot; tests/starter_menus/test_shmup_hell.odin). Gap: one stage, shapes instead of sprites |
| Puzzle / casual | **proven** | examples/puzzle (match-3); tweens (tween.odin) and Unicode text (text.odin) since Phase 1; touch play (tap, swipe, drag, long-press hint) since Phase 2. Gap: other puzzle kinds |
| Match-3 | **proven** | examples/puzzle, starter `--kind puzzle`: seeded deals and refills, cascades, reshuffle of dead boards; played by mouse or by touch (Phase 2: `TOUCH` check plays 12 moves with synthetic fingers and ends identical to the autopilot). Gap: special gems, level goals, the tween library not used for the falls |
| Rhythm | **proven** | starter `--kind rhythm` (examples/rhythm, four lanes, a generated song with a JSON chart, combo, accuracy, grade, results, tap-along latency calibration in Settings); rhythm.odin (audio clock from the mixer's sample position, tempo maps, judgement, scoring, calibration) on audio_stream.odin; `RHYTHM` check: a perfect run, runs off by 50 / -90 ms, a miss run, a calibrated 45 ms offset. Gap: touch lanes, a chart editor, recorded songs (the PCM path exists) |
| Split screen | **proven** | racer3d (examples/kart_racer) with 2-4 players: a join screen, each player's own device, bindings, chase / bumper view, HUD and pad rumble; split_screen.odin layouts, gl3d_split.odin views, per-view auto quality; `LOCAL` check (two players join, race, pause from the pad, survive an unplugged pad, rerun identical). Gap: split frames skip TAA / SSAO / volumetrics / DOF; no 2D starter uses it |
| Local co-op | **proven** (Phase 7) | Phase 2 local players (input_players.odin: 2-4 players on pads, the whole keyboard or its halves, join / leave, hot-plug, saved bindings per player), split views and a shared 2D camera that frames everyone (camera2d_frame_points); Phase 7: starter `--kind coop` (examples/coop, "Lantern Watch") with `--couch`: you and a second local player on the keypad on one team against ten waves (a bot client in the third seat), still through the local server. Gap: one shared screen and keyboard in the co-op starter (no split screen or pads per player there) |
| Online co-op | **proven** (Phase 7) | starter `--kind coop` (examples/coop, "Lantern Watch"): three players on one team hold the lantern against ten waves through their gates; downs, revives by standing near, bleed-out, the fallen back at the next wave; always online: a listen server and three sealed clients over Net_Cs on 127.0.0.1, own movement and dash predicted and reconciled, teammates and creatures interpolated from 20 Hz snapshots ([ONLINE](ONLINE.md)); an idle player leaves a gate open and costs the match; starter-menu tests play whole matches with three headless clients. Gap: fixed seats (no drop-in), one player kind, no friendly fire |
| Party | partial | 2-4 local players with a join screen and per-player rumble (Phase 2); round flow and result screens (game_flow.odin). Gap: no minigame collection or party starter, no shared-screen 2D party game |
| Beat 'em up | partial | topdown2d (mover, melee box, knockback), fight.odin frame data (cancels, hit stun, juggles), local players and the shared 2D camera (Phase 2), on-screen stick and buttons for touch. Gap: no beat 'em up sample; no lane depth, grabs or throws; no co-op wiring in a 2D starter |
| Idle / incremental | partial | tap input and rumble (Phase 2), tweens, Unicode text, save slots, menus. Gap: no idle sample; no offline progress, big-number formatting or upgrade-tree helpers |
| Educational | partial | touch (tap, drag, long press) and the mouse as a finger (Phase 2), Unicode text in four languages, menus, audio. Gap: no educational sample; no drag-and-drop matching widgets, text to speech or progress tracking |
| Action-adventure / third person (3D) | **proven** (movement, riding, camera; open world, Phase 8) | examples/templar_valley + `--fixture all` (8 routes), tests/test_onfoot_*.odin, test_ride*.odin; vertical slice examples/dusk_chapel (melee foe, relic, save/load, packaged); Phase 8: starter `--kind openworld` (examples/wilds, "Emberwild"): a third-person hero on a streamed 2 km island ([OPEN-WORLD](OPEN-WORLD.md)), swimming, a horse to ride, raiders with the melee brain on three beacon hills, a quest log; rerun identical across rebases. Gap: one weapon and one foe kind, no ranged combat, blocking or dodging, box art |
| Action RPG (ARPG) | partial | templar_valley character stack; Phase 1 game kit: stats / effects / abilities from JSON (abilities.odin), inventory grid with equip slots, quest log with journal and tracker, minimap (GUI), all saved, wired into the 2D starter `--kind topdown` with a scripted input check. Gap: a 3D ARPG combat layer (hit reactions, animation), loot tables, AI packs; Phase 6: the horde starter (`--kind horde`, 3D) shows the ARPG crowd side: 420 instanced foes, auto weapons through a spatial grid, XP, loot and level-up picks |
| FPS / TPS | proven | starter `--kind fps` (examples/fps_arena, "Crossfire Yard": the player in first person against three behaviour-tree bots, first to 10 frags, 4:00 clock; scripted input check); sample examples/fps_arena (four KCC bots, behaviour tree + perception, hitscan stopped by cover, rerun hash-identical); tests/test_camera_rigs.odin (FPS rig, hitscan, lag rewind), tests/test_netcode.odin (prediction + reconciliation over a lossy link), tests/test_net_udp.odin (UDP transport), tests/test_projectile3d.odin (ballistic projectiles, aim solver). Phase 3 (CSH, RAG): a data-driven weapon rig (rifle, pistol, shotgun, launcher from a weapons file: fire modes, spread, recoil patterns, reload, ADS, switching, falloff, pickups), a first-person viewmodel pass, bots that fall as ragdolls; third person on the shoulder rig with cover, peek and vault in the stealth starter. Phase 7: online (`--kind fpsonline`, fps_arena `--online`): a listen server and two sealed clients over Net_Cs on 127.0.0.1, own movement and weapon predicted and reconciled, others interpolated from 30 Hz snapshots, lag compensation from the client's render time, the net overlay; exact prediction after a quiet phase, RTT x loss bench ([ONLINE](ONLINE.md)). Gap: procedural arms (no skinned arms or reload clips), bots keep a simple weapon, no dedicated server or delta snapshots |
| Stealth (3D) | **proven** | starter `--kind stealth` (examples/stealth_yard, "Lantern Yard", Phase 3): third person on the shoulder rig, cover / peek / vault from the collision alone, four guards with sight cones, hearing and a shared behaviour tree, bodies found raise the search, takedowns into ragdolls, a talking intro cutscene; `PATROL` / `INTRO` / `COVER` / `RAGDOLL` / `FACE` checks and a scripted input check (win and loss). Gap: the scripted careful pilot wins on seeds 1, 2, 7 and 9 only; one yard; no distractions, light / shadow visibility or disguises |
| Survival horror | partial | Phase 3: third-person shoulder camera with cover, perception (sight, hearing), behaviour trees, ragdolls, cutscenes on the audio clock, talking faces; Phase 1 inventory grid. Gap: no horror sample; no flashlight-limited visibility model, scarce-resource loop, door / key puzzles or scripted scares |
| JRPG | partial | Phase 3: dialogue scripts laid on cutscene timelines with subtitles, voices and talking faces (visemes from text), character clip / move tracks; Phase 1 stats, abilities, inventory, quests; 3D tactics turn scheduling. Gap: no JRPG sample; no party / turn-based battle menu, overworld, shops or encounter tables |
| Interactive film / narrative | partial | Phase 3: the cutscene sequencer with camera rails, cuts, dialogue lines, voice cues on the audio stream's clock, character tracks, camera blends to gameplay, offline export to `.vev`; blend-shape faces with lip-sync; dialogue branching (dialogue.odin) for choices between scenes. Gap: no branching-film sample; sequences do not branch inside (choices end a laid dialogue); no streamed or recorded voice lip-sync tap |
| RTS | proven | starter `--kind rts` (examples/rts_skirmish, "Riverline Skirmish": the player commands blue on the RTS rig with click / box select and right-click orders, fog of war, HQs, minimap; scripted input check through real picking); sample examples/rts_skirmish (two AI teams: flow fields + crowd avoidance + per-team fog + utility commanders, rerun hash-identical); tests/test_camera_rigs.odin (RTS rig, pick, box select, orders), tests/test_pathfind.odin (A*, flow fields), tests/test_crowd.odin (local avoidance: crossing columns, 12-agent antipodal circle, parked units), fog of war per team on the shadowcasting FOV (grid_fov.odin `Fog_Map`). Phase 7: online in lockstep (`--kind rtsonline`, rts_skirmish `--online`): only orders travel over UDP, 100 ms turns with two turns of delay, per-turn hashes with a desync detector (`--desync-at`), the lockstep panel ([ONLINE](ONLINE.md)). Gap: economy, control groups and queued orders, animated units, rejoin not exposed in the UI; Phase 6 scale: the crowd on a spatial grid (5,000 agents at 3.4 ms a step in parallel), formations (line, column, wedge, box, blob; crossing-free assignment) with `rts_skirmish --formations`, 40k instanced animated units in the scale lab (docs/SCALE.md) |
| MOBA | **proven** (2D, Phase 7) | starter `--kind moba` (examples/moba, "Ember Crossing"): 2v2 on three lanes with two towers a lane a side and a nexus, minion waves with lane AI, heroes on the abilities kit (data/abilities.json: Flare, Ward, Rush, Cinderfall), levels and respawns; always online and server-authoritative: a listen server and two sealed clients over Net_Cs, own hero predicted, heroes and minions interpolated from 20 Hz snapshots filtered by area of interest (aoi.odin); matchmaking by rating in the lobby (net_lobby.odin, [ONLINE](ONLINE.md)). Gap: one hero kind, no items, shop, jungle or fog of war; 2D only |
| Auto battler | **proven** (2D, Phase 7) | starter `--kind autobattler` (examples/autobattler, "Clockwork Brawl"): four players, a shop round (gold with interest, tiered offers, buy, bench, sell, reroll), paired battles on a 7 x 6 arena that resolve by themselves, three copies merge into the next star, two units of a trait turn its bonus on; always online, turn based over reliable messages; each client replays its battle from the boards and the seed and checks the hash against the server's. Gap: nine units and three traits, no items; two seats are server bots |
| MMORPG | partial | AOI grid (aoi.odin), UDP transport, quantised serialize, sample examples/mmo_server (20 Hz server, 1500 NPCs, AOI-filtered replication over lossy loopback UDP, replicas == server view, ~80x less than broadcast); Phase 7: sealed connections with connect tokens, snapshot interpolation and prediction (Net_Cs), lobbies and matchmaking, and the MOBA as a rendering client fed by the AOI filter ([ONLINE](ONLINE.md)). Gap: zone sharding, persistence, a dedicated server, an MMO client, scale tests beyond 1.5k |
| Racing | proven | starter `--kind racer3d` (examples/kart_racer, "Ridgeline Sprint": the player drives one car against five AI cars, chase / bumper camera, countdown, 3 laps, positions, lap times, back on track; top 3 wins; scripted input check; Phase 2: 2-4 player split screen, 3D engines with doppler, rumble); 2D starter `--kind racer`; sample examples/kart_racer (six AI cars, pure pursuit + grip-limited braking, overtaking lanes, hill, laps, rerun hash-identical, 0 ticks off track); tests/test_vehicle3d.odin (raycast vehicle: suspension rest height, acceleration, braking distance, turning radius, grip limit, ramp, turning on a slope). Phase 4 (VEH, docs/VEHICLES.md): a simulation model next to the arcade one (engine torque curve, gearbox auto / manual, differentials, traction control, our tyre curve with combined slip, load transfer, setup files); the racer3d starter drives the GT sim car (V on the title or `--car sim`) with a telemetry panel and a `SIM` check (the sim car must win). Gap: track spline tools, more than one track family, damage, ghosts, tyre temperature and wear, ABS |
| Fighting | proven | sample examples/fighter (jab -> lunge cancels for 2-hit combos; two CPU peers with rollback over a jittery fake link or real UDP with 25 % loss, state == offline replay); tests/test_sim_replay.odin + tests/test_rollback.odin (deterministic sim, rollback with prediction), tests/test_fight.odin (frame data: startup/active/recovery, hit/hurt boxes mirrored by facing, hit/block stun, chip, pushback, trades; frame advantage in the sim equals the standard formula), UDP transport (net_udp.odin), input buffer with numpad motion inputs (236 + P within a window, press buffering, consume), cancels on contact within a window + combo counter (a cancel combos where the same link does not). Gap: juggles and air states, keyboard play, frame-data authoring |
| Survival / sandbox | **proven** (Phase 8; voxel sandbox Phase 9) | terrain + LOD + floating origin + serialize; sphere, box and capsule rigid bodies (rigid3d.odin, rigid3d_shapes.odin), world edit log with save/load (world_edits.odin); inventory grid with stacks and equip slots (inventory_grid.odin, Phase 1); Phase 4: convex hulls, compounds, joints and triggers (P3D) for props and doors; Phase 5: day-night, seasons and weather (ENV, docs/ENVIRONMENT.md), biome maps into terrain heightfields and Poisson-disk scatter (PCG); Phase 8: the streamed world with per-cell edits saved (world_stream.odin), crafting (craft.odin), starter `--kind survival` (examples/castaway, "Castaway": gather from the island's props, craft, place a shelter and a fire, hunger and cold through nights and weather, last three nights; the island saved at dawn and continued from the title). Phase 9: voxel worlds (voxel.odin, gl3d_voxel.odin, docs/VOXELS.md) and starter `--kind voxel` (examples/beacon_isle, "Beacon Isle": dig for the block's hardness, place on the face under the crosshair, five block kinds and crystal, day-night with night cold, lamps, light the beacon at height 30 to win, magma burns; the island's edits saved and loaded). Gap: building pieces / snapping (kits are placed whole), no animals or thirst, one save slot; voxels have no smooth surfaces, block light or far LOD |
| Extraction (3D) | **proven** (Phase 8) | starter `--kind extraction` (examples/ashfall, "Ashfall"): salvage crates are props of the streamed island (opening one is an edit of its cell), a 12-item bag, husks on three ruins, two lift pads (hold with no husk near to extract), a storm that hurts from 180 s and closes the island at 300 s; a stash kept between raids and runs (save_write), a lost raid loses its bag. Gap: one weapon and one foe kind, no other raiders or trader, the storm is a timer, not a moving circle |
| Simulation / management | **proven** (Phase 6) | deterministic clock, Rng streams, serialize; immediate-mode UI with panels, lists, scrolling, Unicode text, tweens; Phase 5: a game clock with a calendar and seasons, seeded weather (ENV), the farm and 4X starters as simulation loops; Phase 6: the city builder (`--kind city`, 3D) and the colony sim (`--kind colony`, 2D), ECS archetypes and parallel chunks at scale (docs/SCALE.md). Gap: tables / graphs widgets, no traffic or services model |
| City builder (3D) | **proven** (Phase 6) | starter `--kind city` (examples/city, "Riverbend"): roads from a highway, homes, workshops, markets and parks on a 40 x 32 river valley; lots by a linked road grow three levels on demand, land value from parks and workshops, monthly taxes against upkeep; commuters walk paths over the road grid; the town drawn through the instancing path (about 2,600 instances in ten draws), quality Auto by default; 2,500 people in six years wins, bankruptcy loses; scripted input check with the cursor and number keys. Gap: no traffic, services, terrain height or zoning density beyond three levels |
| Colony sim (2D) | **proven** (Phase 6) | starter `--kind colony` (examples/colony, "Hollowmere"): five settlers in a valley from the biome map through a year of the environment clock and weather; orders to chop, mine, lay plots, beds and heaters; settlers choose work from food, rest and warmth needs; win at the second spring with three alive. Gap: no moods, relationships, raids, rooms or research |
| Tower defense | **proven** (2D, Phase 6) | starter `--kind towerdef` (examples/towerdef, "Ford of Ashes"): fifteen waves on a seeded road, bolt / cannon / frost / spire towers that find targets through the spatial grid, upgrades, selling, early waves for gold. Gap: one map, no mazing, 2D only |
| Horde survival / musou (3D) | **proven** (Phase 6) | starter `--kind horde` (examples/horde, "Lantern Tide"): hold until dawn against up to 420 foes, one crowd on the grid path drawn as instanced mannequins with baked pose palettes; bolts, orbiting blades and a nova through a spatial grid; embers, hearts, three upgrade offers a level, surges and the Warden; quality Auto by default. Gap: one hero and one map, upgrades are numbers, no melee combo layer for a musou |
| Bullet hell (2D) | **proven** (Phase 6) | `--kind shmup` with `--hell`: four seeded boss phases from spiral, fan, aimed and ring emitters, a pooled bullet store (slots and a free list), a hurtbox, grazes and a bomb gauge; `--hell-bench` measures the grid against a pass (the grid pays from about eight queries a step). Gap: one boss, no scoring chains or ranks |
| 4X / grand strategy | **proven** (2D, Phase 5) | starter `--kind fourx` (examples/fourx, "Shardlands"): three factions on a generated pointy-top hex map (biome generator, Poisson-disk resources), fog of war, settlers found cities, cities grow and build warriors, archers and knights, sieges strike the walls; win by taking every rival capital or the best score at turn 90; the rival AI also pilots the player through input frames; hex grids with A*, reach, line of sight and field of view (grid_hex.odin, docs/HEX-ISO.md); scripted input check. Gap: no diplomacy, tech tree, trade or naval units; one map size; 2D only (a 3D view of the hex map is not done) |
| Life sim / farming | **proven** (2D, Phase 5) | starter `--kind farm` (examples/farm, "Brightacre"): till, plant, water, harvest and ship through spring, summer and autumn of seven days; six crops with seasons and regrowth; the environment kit drives the clock, calendar and weather (rain waters the field, storms flash), the day-night tint and lamps (light2d), rain and snow over the view, rain and wind beds on the mixer; energy, passing out, sleeping saves; scripted input check. Gap: no villagers, relationships, animals, tool upgrades or winter season play; one field |
| Walking sim / exploration | partial | Phase 8: the streamed island with water, GI over streamed cells and time of day is the ground a walking sim needs (world_lab `--view`, the four open-world starters walk it); Phase 5: the environment kit (time of day, seasons, weather, stars and moon) laid over a 3D look, shown on the flight valley (`--daynight`, `--sky`, `--weather`); terrain, biome heightfields and Poisson scatter (PCG); Phase 3 cutscenes and dialogue for notes and endings. Gap: the optional `--kind walk` starter is not done (docs/KNOWN-GAPS.md); no snow on 3D ground, precipitation particles stay in world space |
| Roguelike / roguelite | **proven** (roguelite, Phase 5) | starter `--kind roguelike` (examples/roguelike, "Deepwell", Phase 5): five generated floors from sub-seeds of the run seed (rooms and corridors, BSP keep, cellular-automata caves, drunkard-walk tunnels, a BSP crypt with a stamped shrine; vaults on floors 2-4), stairs at the farthest cell, a spawn table with depth windows bought on a difficulty curve, weighted loot at Poisson-disk spots, every floor checked connected, meta unlocks between runs saved with save.odin, a run summary; the PCG kit (pcg_level.odin, pcg_wfc.odin, pcg_biome.odin, docs/PROCGEN.md); symmetric shadowcasting FOV, fog and the energy scheduler (grid_fov.odin); scripted input check. Gap: no inventory screen or ranged attacks, five fixed floor recipes, WFC not used for its floors |
| Sports (team sports) | proven | starter `--kind sports` (examples/futsal, "Boardside Five": the player controls the active Red with auto / manual switching, pass, charged shot, tackle, sprint; 4:00 match, kick-offs, win / lose / draw; scripted input check); sample examples/futsal (5-a-side: rigid3d ball in a boarded arena with goal nets, crowd-avoiding players, team AI with chaser / support shape / keeper, possession with tackles, pass / shoot / carry decisions and off-ball runs; ball never leaves the arena, rerun hash-identical); Gap: formations beyond one shape, set pieces and fouls, keeper control, animation, netcode on top of net_udp, local multiplayer (the Phase 2 players and split views are not wired into futsal) |
| Physics game (3D) | **proven** | starter `--kind physics` (examples/physics3d, "Topple": aim and charge a launcher ball to knock target blocks off three rigid-body levels, four shots a level; `--check` keeps the stacking invariants; scripted input check). Phase 4 (P3D, docs/PHYSICS3D.md): convex hulls and compounds, layers, materials, triggers, hinge / slider / weld / ball joints with limits and motors, continuous collision, body queries; the gate-yard level and `--lab hulls|joints|trigger|ccd`. Gap: three hand-built levels, no level editor, no soft bodies or fluids |
| Racing sim | **proven** (Phase 4) | VEH sim model (vehicle3d_sim.odin, docs/VEHICLES.md): torque curve, soft limiter, engine braking, launch clutch, auto / manual gearbox with shift times, open / locked / limited-slip differentials on RWD / FWD / AWD, traction control, our tyre curve with combined slip on a friction ellipse, load sensitivity and transfer, downforce, per-surface grip; `r3d_vehicle_predict_0_100` within 12 % of the simulated time; setup files with errors that name their place; wired into racer3d (the GT sim car, manual gears, telemetry, `--tyre-plot`). Gap: no tyre temperature, wear or pressure, no ABS, no clutch pedal or stalling, one car |
| Kart racing | **proven** | racer3d (examples/kart_racer) is a kart-weight arcade racer: six cars, bumps, countdown, laps, split screen; Phase 4 adds the sim car beside it on the same track. Gap: no items / power-ups, drift boost or kart-specific tracks |
| Physics puzzle (2D) | **proven** (Phase 4) | P2D world (physics2d.odin, docs/PHYSICS2D.md) and starter `--kind physpuzzle` (examples/physpuzzle, "Tumble Works": three levels, limited placeable planks, ramps, a bumper and a weight, Go, three tries a level; each level's reference solution must clear it and an empty build must fail it; scripted input check). Gap: three levels, no level editor, pieces are static except the weight |
| Flight / space | **proven** (Phase 4) | FLY (flight3d.odin, docs/FLIGHT.md): lift and drag from the angle of attack with a stall, control surfaces, thrust, gear with take-off and landing, arcade assist, autopilot, 6DOF space mode with flight assist, floating origin, chase and cockpit cameras (camera roll); starter `--kind flight` (examples/flight, "Skyline Rings": a valley ring course and an orbit gate course; crash or time limit loses); Phase 8: space sim starter `--kind space` (examples/starlane, "Starlane": a hauler in a system of three stations 300,000 km out, a cruise drive, docking by hand or by the docking computer (`fly_space_steer`, `fly_dock_check`), a market per station (trade.odin); pay off the ship). Gap: constant wind only (no turbulence or gusts), no helicopters, no orbital mechanics, one aircraft and one ship, no space combat |
| Individual sports | partial | Phase 4: rigid bodies with materials (restitution, friction, rolling), continuous collision for fast balls, triggers for holes and zones (P3D); ballistic aim (projectile3d). Gap: no golf, bowling or tennis sample (a golf mini starter was optional in Phase 4 and is not done: docs/KNOWN-GAPS.md) |
| Immersive sim | partial (systemic destruction proven, Phase 9) | Phase 4: physical props (hulls, compounds), doors and levers on hinge joints with limits and motors, sliders, triggers with enter / stay / exit, body ray casts and sphere casts (P3D); Phase 3 stealth (perception, cover), Phase 1 inventory and abilities; Phase 9: breakable structures with a support graph and pooled debris (fracture3d.odin, docs/DESTRUCTION.md, used by `--kind arena`), dig-anywhere voxel worlds (`--kind voxel`), runtime mods and scripts (`--kind modkit`). Gap: no immersive-sim sample; no carry / throw interaction, systemic fire / water, or physics-driven AI reactions |
| Vehicular combat / destruction | **proven** (Phase 9) | starter `--kind arena` (examples/wreckyard, "Wreckyard"): four cars on the raycast vehicle (vehicle3d.odin) in a walled yard of brick walls (Voronoi cells) and concrete pillars (plane cuts) from fracture3d.odin; hard hits break pieces loose, the support graph lets go of what loses its footing, debris are rigid hulls in a 64-piece pool the cars shove; side-on rams hurt more than the nose that hits, chips, dust, sparks, soot decals, smoke from wrecks; last car standing or the most health at the bell. Gap: no weapons (rams only), one yard, the scripted pilot wins on some seeds only (1, 2, 4 of 1-8), boxes are the only fracture shape |
| Modding (runtime mods) | **proven** (Phase 9) | script.odin (our own sandboxed language and VM: instruction, memory, string, stack and call-depth limits per tick, every fault stops only its call), mod.odin (folders or .vpak archives with a manifest, dependencies with versions, after / before / priority load order, JSON merge-patch data overrides with conflicts reported, scripts with events, timers, say, emit and the game's own functions and variables, reload on file change); starter `--kind modkit` (examples/modkit, "Wisp Keep") with the example mod mods/ember_rules, copied by new-game.sh (docs/MODDING.md). Gap: no tables or lists in scripts, no asset-carrying mods, no in-game switch page or mod browser, archives unsigned |
| Board / tabletop | partial | Phase 4: dice as convex hulls that tumble and settle deterministically (P3D; a seed gives the same roll), 2D pieces on P2D; Phase 1 cards (examples/card_battle). Gap: no board-game sample, no turn / rules framework beyond grid_tactics, no networked tabletop |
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
| Top-down action / RPG | **covered** | examples/topdown_rpg, starter `--kind topdown` (title / pause / settings / controls menus with rebinding and a Language row, generated sound and a drone; Phase 1: abilities from data/abilities.json with an ability bar, a bag with equip slots, two quests with a journal and tracker, damage numbers and tweened sprites / menus, scripted input check) | topdown2d (mover, dash, knockback, facing, melee box, seek), collision2d, gameplay, pathfind, light2d, post2d, particles, ui_menu, audio mixer, abilities, inventory_grid + ui_inventory, quest + ui_quest, tween, text | dialogue scripts in core (2D-G4) not used for the warden; one level; no loot tables |
| Twin-stick / shmup | **covered** | examples/twinstick, starter `--kind twinstick`; examples/shmup, starter `--kind shmup` (vertical scroller with a boss, genre Phase 0) | projectile2d (bullets, aim, lead, waves), topdown2d, particles, light2d, post2d | one shmup stage (bullet-hell patterns: Phase 6 `--hell`) |
| Tactics / strategy (turn grid) | **covered** | examples/tactics, starter `--kind tactics` | grid_tactics (reach, paths, ranges + line of sight, distance fields, phases; hex maps since Phase 5: `tactics_map_make_hex`), rng, save, post2d, ui | fog of war on the grid (grid_fov exists), unit animation, campaign layer; the tactics sample stays on squares; iso rendering (tilemap_iso.odin) is not used by a starter |
| Puzzle | **covered** | examples/puzzle (match-3), starter `--kind puzzle` | rng (seeded deals and refills), ui (score text), 2D draw, input_touch (tap, swipe, drag, long press; Phase 2) | the tween library (tween.odin) exists but the puzzle sample does not use it yet; other puzzle kinds (push / falling-block) have no sample |
| Rhythm | **covered** | examples/rhythm, starter `--kind rhythm` (Phase 2) | rhythm (audio clock, tempo map, judgement, scoring, calibration, charts), audio_stream (sample-exact voices), game_flow, ui | touch lanes, a chart editor, more than one generated song |
| Roguelike / roguelite | **covered** | examples/roguelike, starter `--kind roguelike` (Deepwell, Phase 5: five generated floors, stairs, meta unlocks, run summary) | pcg_level (BSP, caves, drunkard, prefabs, connectivity, distances, Poisson, loot / spawn tables, difficulty curves), grid_dungeon, grid_fov (FOV, fog, energy scheduler), pathfind, ui, serialize / save | an inventory screen (the widget exists since Phase 1, not wired here), ranged attacks, WFC floors |
| 4X / hex strategy | **covered** (Phase 5) | examples/fourx, starter `--kind fourx` (Shardlands) | grid_hex (axial / offset hexes, A*, reach, line of sight, FOV for the fog, picking), pcg_biome, pcg_level (Poisson), Game_Menu / Game_Flow, ui | diplomacy, tech tree, trade, naval units, a 3D view |
| Tower defense | **covered** (Phase 6) | examples/towerdef, starter `--kind towerdef` (Ford of Ashes) | spatial_grid (targets), Game_Menu / Game_Flow, ui, audio | one map, mazing, a 3D view |
| Colony sim | **covered** (Phase 6) | examples/colony, starter `--kind colony` (Hollowmere) | pcg_biome, env_time / env_weather, light2d, Game_Menu / Game_Flow, ui | moods, raids, rooms, research |
| Farming / life sim | **covered** (Phase 5) | examples/farm, starter `--kind farm` (Brightacre) | env_time / env_weather (clock, calendar, sky, weather, 2D precipitation, audio beds), light2d, save, Game_Menu / Game_Flow, audio mixer | villagers and relationships, animals, tool upgrades, a winter season |
| Visual novel | **covered** | examples/visual_novel, starter `--kind novel` | dialogue (script language: labels, lines, narration, conditional choices, variables, if / goto, stage bg + 3 portrait slots, cmds, {var} text; runner with typewriter, backlog, save / load), light2d, post2d, ui | image portraits from files (the sample draws them from shapes), voice / audio cues per line, auto / skip modes |
| Card (deck / hand / battler) | **covered** | examples/card_battle, starter `--kind cards` | cards (draw / hand / discard / exhaust piles, seeded shuffle, reshuffle on empty, hand limit, gain / remove, energy, save / hash), rng, light2d, post2d, particles, ui | card upgrades, a map between fights, drag-to-play, rules for trick-taking / solitaire (the piles fit; no sample) |
| Fighting (2D) | **covered** | examples/fighter, starter `--kind fighter` | fight (frame data, hit / block stun, cancels, motion inputs; air: jumps, launchers, juggle limit, no air block, knockdown), rollback, net_udp, ui | sprites / animation, throws, meter and supers, character select |
| Top-down racing | **covered** | examples/topdown_racer, starter `--kind racer`; examples/kart_racer (3D) | vehicle2d (bicycle car with a grip limit, slides and handbrake drifts, surfaces, bumps; Catmull-Rom track with projection, sampling and corner speeds; laps and positions from progress; AI driver with pure pursuit and corner braking), particles, post2d, ui | split-screen / local multiplayer, ghosts, track editor, weapons / pickups; Phase 4: the 3D tyre curve (VEH) and the 2D rigid bodies (P2D) are not wired into it: vehicle2d keeps its own grip model |
| Physics puzzle | **covered** (Phase 4) | examples/physpuzzle, starter `--kind physpuzzle` | physics2d (rigid bodies, joints, sensors, queries), ui, Game_Menu / Game_Flow, particles | three levels, no level editor; vehicle2d and the platformer keep their own collision |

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

## Genre Phase 0: six playable starters

Branch `feat/genre-phase0` (Dec 14, 2026). Six samples that were headless checks or a windowed demo became starters
a person plays: each opens on Title, plays a round with a clear win and lose rule, shows a result screen and plays
again or returns to Title. The round flow, the result screen and scripted input are engine code
(src/core/game_flow.odin: `Game_Flow`, `Game_Result`, `input_script_*`; tests/test_game_flow.odin); everything
else is game code in the starter. Menus are the shared `ve.Game_Menu` (Title / Pause / Settings / Controls,
rebinding, per-user settings).

Every one of them: `--seed N` runs the sample's AI invariants (rerun hash-identical and the rest) and a scripted
input check that drives the player through the game's own bindings (Title -> Play -> a win -> Play again -> a
loss -> Title, run twice and compared); `--shot FILE` renders gameplay offscreen, `--menu PAGE` a menu page and
`--result win|lose|draw` the result screen. `make samples` runs seeds 1 and 2 and a shot; `make templates-check`
makes each kind with `make new`, runs its `check smoke shot`, and shoots its title and both result screens.

| Kind | Sample (title) | Controls (keyboard / mouse; pad) | Loop and rule | Gaps left |
|---|---|---|---|---|
| `fps` | examples/fps_arena ("Crossfire Yard") | WASD move, mouse look, left click / F fire, R reload, Space jump; left stick, right stick, RT, X, A | Free for all against three behaviour-tree bots; first to 10 frags wins, a bot first loses; at 4:00 only a strict lead wins | one weapon, no pickups, capsule fighters without animation, bots do not use cover tactically |
| `racer3d` | examples/kart_racer ("Ridgeline Sprint") | W / S throttle and brake-then-reverse, A D steer, Space handbrake, R back on track, C camera; RT, LT, left stick, X, Y, RB | 3-2-1 countdown, 3 laps against five AI cars; 1st-3rd wins, 4th-6th or DNF (45 s after the winner) loses | one track family (seeded loop over a hill), box cars, no damage, no difficulty setting |
| `rts` | examples/rts_skirmish ("Riverline Skirmish") | left click / drag select, right click move or attack, Tab all, Shift add, WASD pan, Q / E turn, wheel zoom, H home; left stick pan, right stick cursor, A select, X order, Y all, triggers zoom | Blue (you) against the red utility commander; destroy the red HQ to win, lose yours to lose; at 10:00 HQ hit points + 10 per unit decide (equal: draw) | no economy (timed training), no control groups or queued orders, units on Move do not chase, blocky units |
| `sports` | examples/futsal ("Boardside Five") | WASD move, Space pass, J / left click hold-to-shoot, K / right click tackle, Q switch, Shift sprint; left stick, A, X, B, LB, RB | One 4:00 period of five-a-side; you control the active Red, the rest keep the team AI; win / lose / draw by the score at full time | one period, no fouls or set pieces, no keeper control, ground passes only, the netting above the boards is not drawn |
| `physics` | examples/physics3d ("Topple") | WASD / arrows aim (or hold right mouse), hold Space / left click to charge and release to launch, R restart level, Q / E orbit; sticks aim, hold RT / A, Y, shoulders | Three levels of crates, logs and target blocks; four shots a level; all targets down wins (after the last level), out of shots loses | three hand-built levels, no level select or saved progress, the camera cuts to a fixed view of the stand |
| `shmup` | examples/shmup ("Starfall Run") | WASD / arrows move, Space / J fire, Shift focus, B / K bomb; left stick, A / RT, X / LT, Y | Five waves and a two-phase boss; three lives, bombs, weapon levels; the boss down wins, the last life lost loses | one stage and boss, shapes instead of sprites, no continues or saved high score, tuned against the autopilot |

Esc / pad Start pauses in all six; the result screen takes the menu keys (Enter / pad A, Esc / pad B for Title).

## Genre Phase 1: the game kit

Branch `feat/genre-phase1` (Dec 14, 2026). Four engine-generic systems in src/core, each with unit tests, a doc
and at least one starter that shows it. They extend what was there (the one draw list, the HUD sans and its
atlas, `Game_Menu`, the `Inventory` counts, serialize), not a second UI.

| System | Status | Files | API in brief | Wired into | Rows it unlocks |
|---|---|---|---|---|---|
| **GUI** (docs/UI-KIT.md) | done | inventory_grid.odin, ui_inventory.odin, quest.odin, ui_quest.odin, ui_minimap.odin | `Item_Db`, `Inv_Grid` (`inv_grid_add / move / split / sort`, equip slots, sync with `Inventory`, save by id), `ui_inventory_step / draw`; `Quest_Log` (`quest_add / objective / start / notify / progress / fail / track`, save), `ui_quest_journal_step / draw`, `ui_quest_tracker`; `Minimap` (`minimap_fit / begin / grid / polyline / marker / arrow / objective / end`, rect or circle, north-up or heading-up, fog hook) | topdown (bag Tab, journal L, tracker); kart_racer and rts_skirmish minimaps (same pixels as before) | ARPG, roguelike, survival (inventory), RPG quests, racing / RTS / open-world maps |
| **ABL** (docs/ABILITIES.md) | done | abilities.odin, abilities_json.odin | `ability_db_parse` (JSON, errors with their place), `caster_make`, `stat_get`, `stat_mod_add`, `effect_apply / dispel_tag`, `ability_can_use` (reason), `ability_use / finish_cast`, `caster_step`, `caster_write / read`, `ability_db_reload` | topdown: Mend, Battle cry, Ember from data/abilities.json; equipment as modifiers | ARPG, MOBA, tactics / CRPG skills, any buff / debuff |
| **A2D** (docs/TWEEN.md) | done | tween.odin | `ease`, `tween_f32 / vec2 / vec4`, `tween_repeat` (yoyo), `tween_on_done`, `tween_after`, `tween_sequence` (+ `join`, `wait`), `tween_cancel`, `Tweens.timescale`, `tweens_step` | topdown: menu and panel slide / fade, cursor-row and ability-slot pulses, damage numbers, slime squash / stretch and hit flash, walk bob; `ui_cmds_fade` | every 2D genre (juice), puzzle, card games, menus |
| **TXT** (docs/TEXT.md) | done | text.odin, text_ttf.odin, text_compose.odin, game_text.odin, fonts/NotoSans-Subset.ttf + OFL.txt | `text_iter / width / wrap / fit`, `text_decode` (U+FFFD), `Ui_Font.Text`, `text_font_load / text_set_primary`; chain primary TTF -> bundled -> HUD sans -> box; `Game_Lang` + `game_text` | Game_Menu / Game_Result in every starter (no tofu; English unchanged); topdown Language row, `--lang`, `--panel text` | every genre with text: localisation into Latin-extended, Greek and Cyrillic |

What a starter does with it (topdown, "Cellar Key"): `--seed N` runs the autopilot (which now equips, casts and
drinks) and then a scripted input check through the game's own update and bindings: Tab opens the bag, the keys
swap the iron blade into the Weapon slot, the mouse drags the charm to its slot and right-drags half the
draughts into an empty slot, 2 casts Battle cry (stamina paid, cooldown running, Fury on, attack 3, gone five
seconds later), 3 casts Ember on a slime (mana paid, a charge used, the slime burns), the quest objectives tick,
L opens the journal, F5 / F9 restore the saved simulation. `make samples` and `make templates-check` run it.
Shots: `--panel inventory|journal|text`, `--tween-at S`, `--lang en|ru|el|cs`, `--at hit`.

Left for later (docs/KNOWN-GAPS.md): RTL and complex shaping, SDF text, the kit in the 3D starters (the
widgets draw through gl3d_ui already), loot tables, area abilities in a starter, a minimap in the topdown
starter.

## Genre Phase 2: local play and feel

Branch `feat/genre-phase2` (Dec 14, 2026). Six systems in priority order, each extending what was there: one
action map, one `Game_Menu`, one audio mixer (the new `Audio_Stream` mixes inside SDL_mixer's post-mix and uses
the mixer's buses), one UI draw list. All six are done, each with engine code in src/core, unit tests, a doc and
starter wiring with a scripted check that `make samples` / `make templates-check` run (settings rows where they have
options).

| System | Status | Files | API in brief | Wired into | Rows it moves |
|---|---|---|---|---|---|
| **SPL** split screen / local multiplayer (docs/SPLIT-SCREEN.md) | done | input_players.odin, split_screen.odin, gl3d_split.odin, quality_auto.odin | `InputState.pads[]` with hot-plug and virtual pads; `Input_Players` (`input_players_init / join_update / hotplug / view / count`, per-player bindings saved); `split_view_rects`, `camera2d_frame_points`, `sdl_view_begin / end`; `gl3d_view_begin / end` (one 3D view per rectangle), `r3d_quality_auto_set_views`; Settings rows Players / Split | racer3d: Local multiplayer from Title, a join screen, 2-4 players with their own views, HUD and rumble; `LOCAL` check | Split screen (proven), Local co-op, Party (partial) |
| **RHY** rhythm (docs/RHYTHM.md) | done | rhythm.odin, audio_stream.odin | `Audio_Stream` clock (`audio_stream_now`, virtual without a device); `Rhythm_Chart` (`rhythm_chart_parse` JSON, tempo map, `rhythm_beat_time / time_beat`); `rhythm_song_time` with the audio offset, `rhythm_draw_time` with the video offset; `Rhythm_Play` (`rhythm_press / release / update`, windows 35 / 70 / 110 / 150 ms), score, grade; `Rhythm_Calibration` (tap-along, stored as `audio_offset_ms` / `video_offset_ms` in settings); `Rhythm_Input_Log` (event timestamps) | starter `--kind rhythm` (examples/rhythm): four lanes, a generated song and chart, combo, accuracy, results, Calibrate in Settings; `RHYTHM` check | Rhythm (proven) |
| **MUS** adaptive music (docs/ADAPTIVE-MUSIC.md) | done | adaptive_music.odin | `adaptive_music_init / section / state / start`; `adaptive_music_goto` quantised to Now / Beat / Bar / Section on the sample clock; layers by intensity; `adaptive_music_set_param` (danger, hysteresis) picks states; `adaptive_music_stinger` (quantised, ducks the music bus); generated stems (`music_stem_samples`, `music_stinger_samples`); debug overlay | topdown: explore -> tense -> fight by danger on bar lines, a stinger on quest complete, paused under the menu; `MUSIC` check | every genre with music |
| **AUD** 3D audio and mixing (docs/AUDIO-3D.md) | done | audio_3d.odin, audio_stream.odin | `Audio_World` (`audio_world_listener / emit / move / set / update`), distance curves (inverse, linear, inverse square, log, custom), doppler, an occlusion raycast hook (gain + low-pass), reverb zones on a send bus (Room / Hall / Cave / Outdoor), voice limit with priority then quietest, snapshots (pause muffles), limiter; `audio_reverb_measure_rt60`; debug overlay | racer3d: every car's engine looped, pitched by speed, doppler on passes, `--audio-debug`; fps arena: bot gunfire placed and occluded by cover, a hall with room corners; `AUDIO3D` checks | FPS, racing, action (sound in space) |
| **TCH** touch and haptics (docs/TOUCH.md) | done | input_touch.odin, input_haptics.odin, input_players.odin | fingers from SDL touch, tap / swipe / drag / pinch / long press, the mouse as a finger, `input_mouse_is_touch`; `Touch_Controls` (`touch_controls_default / add_button / update / draw`) feeding actions and axes; `Haptics` (`haptics_from_settings / rumble`) with Settings rows Rumble and Rumble strength; `input_pad_sensors_enable` (gyro, accelerometer) | puzzle by tap / swipe / drag; topdown on-screen controls with a Touch controls row; rumble on hits in the fps arena and on bumps in racer3d; `TOUCH` checks | Match-3, Puzzle (touch), Idle, Educational, Beat 'em up (on-screen controls) |
| **VID** video (docs/VIDEO.md) | done | video.odin | our own `.vev` container and lossless codec (key frames + byte-run deltas, index, checksum); `Video_Encoder` (`video_encoder_init / frame / audio / finish`); `video_open`, `video_decode_frame`; `Video_Player` (`video_player_open / play / pause / seek / update`, `video_player_sdl_texture`) with the picture following the sound on the audio stream's clock, dropped frames counted. H.264 / VP9 / AV1 are a gap | rhythm: a skippable intro video before the title (encoded at start from drawn frames, `--video FILE`, `--make-video FILE`); `VIDEO` check | every genre with intros or cutscenes (own format only) |

Every Phase 2 check runs headless with synthetic input (virtual pads, scripted keys, synthetic SDL finger
events) and a virtual audio clock, never a device or a window. Tests: 609 -> 645 (tests/test_split_screen.odin,
test_rhythm.odin, test_adaptive_music.odin, test_audio_3d.odin, test_touch.odin, test_video.odin). Measured values (doppler ratios,
occlusion in dB, reverb decay times, music transitions in samples) are in docs/AUDIO-3D.md and
docs/ADAPTIVE-MUSIC.md.

## Genre Phase 3: characters and cinematics

Branch `feat/genre-phase3` (Dec 14, 2026). Four systems in priority order, each extending what was there: one
character controller and camera rig family, one rigid-body world, one sequencer, one skinned PBR path. All four are
done with engine code in src/core, unit tests, a doc, starter wiring with checks that `make samples` /
`make templates-check` run, and shots. Spring bones (the optional fifth) are not done (docs/KNOWN-GAPS.md).

| System | Status | Files | API in brief | Wired into | Rows it moves |
|---|---|---|---|---|---|
| **CSH** shooter controller (docs/SHOOTER.md) | done | shooter.odin, shooter_json.odin, shooter_view.odin, gl3d_viewmodel.odin, cover3d.odin | `Weapon_Db` from a weapons file (`weapon_db_parse`, validated with places); `Weapon_Rig` (`weapon_rig_make / give / update`: semi / auto / burst, spread with bloom and recovery, recoil patterns, reload, ADS, switching), `weapon_shot_dir`, `weapon_hitscan` with falloff, projectile helpers, pickups; `Viewmodel` (sway, bob, kick, aim, reload, switch) drawn in its own FOV pass; `R3D_Shoulder_Rig` and cover (`r3d_cover_probe`, `R3D_Cover`: take, slide, peek, vault) | fps starter: the player's rifle and pistol, shotgun and launcher pickups, ADS, recoil, the viewmodel, `WEAPONS` check; stealth starter: shoulder camera, cover, peek, vault, `COVER` check | FPS / TPS, Stealth |
| **CIN** cinematics (docs/CINEMATICS.md) | done | cine_seq_tracks.odin (on cine_seq.odin, cine_seq_json.odin) | rails at constant speed with look-at or a tracked target, dialogue lines (`r3d_seq_add_dialogue` from `.dlg` scripts, subtitles), clip and move-to tracks, camera blend in / out to the gameplay camera, the audio stream's clock (`r3d_seq_follow_clock / update_clock / cue_frame`), offline export (`r3d_seq_export` to `.vev`) | stealth starter: the talking intro (rail, cuts, push-in, five voiced lines, clips, moves, hand-off, blend out), `INTRO` check, `--cutscene` | Interactive film, JRPG, Stealth, Survival horror |
| **RAG** ragdolls (docs/RAGDOLL.md) | done | ragdoll3d.odin (on rigid3d.odin, rigid3d_shapes.odin) | angular joints (cone + twist, hinge), collision groups, disabled bodies; `R3D_Ragdoll` from bone defs on a skeleton (`r3d_ragdoll_init / activate / deactivate / apply / settled / joint_error`); the humanoid rig (`R3D_RAGDOLL_HUMANOID_DEFS`, `r3d_ragdoll_humanoid_skeleton / _pose`) | fps starter: bots fall as ragdolls (shot push, respawn), `RAGDOLL` line; stealth starter: takedowns, `RAGDOLL` check | FPS / TPS, Stealth, Survival horror |
| **FAC** blend shapes and lip-sync (docs/BLEND-SHAPES.md) | done | morph3d.odin, face3d.odin (glTF in r3d_model.odin, GPU in gl3d_pbr.odin) | glTF morph targets and weights channels; weights on the pose (`r3d_model_set_weight / sample_weights`); GPU morph before skinning (8 active targets, unit 26); `r3d_morph_apply` CPU reference; visemes from text, lip-sync from samples, blinks, expressions (`R3D_Face`: `r3d_face_say / say_audio / set_expression / eval / write`); `r3d_face_head_build` (a procedural head with eight shapes) | stealth starter: the handler and the agent talk in the intro (text visemes gated by the voice's loudness), blink, change expression; `FACE` check; `--view faces` | Interactive film, JRPG, Stealth |
| Spring bones | not done | - | - | - | (documented gap) |

New starter: `--kind stealth` (examples/stealth_yard, "Lantern Yard"). Tests: 645 -> 674
(tests/test_shooter.odin, test_cine_tracks.odin, test_ragdoll3d.odin, test_face3d.odin). Measured values (recoil
spread, ragdoll settle time and joint error, morph cost, export size) are in the system docs.

## Genre Phase 4: physics and vehicles

Branch `feat/genre-phase4` (Dec 14, 2026). Four systems in priority order, each extending what was there: one
rigid-body world in 3D (hulls, joints and the rest step inside `r3d_bodies_step`), the vehicle gains a second
model beside the arcade one, the 2D world is its own module next to collision2d with the same solver ideas, and
flight is a single-body model like the vehicle. All four are done with engine code in src/core, unit tests, a
doc, starter wiring with checks that `make samples` / `make templates-check` run, and shots. The optional fifth
(golf mini starter or soulslike groundwork) is not done (docs/KNOWN-GAPS.md).

| System | Status | Files | API in brief | Wired into | Rows it moves |
|---|---|---|---|---|---|
| **P3D** rigid bodies 3D (docs/PHYSICS3D.md) | done | rigid3d_hull.odin, rigid3d_joint.odin, rigid3d_query.odin (on rigid3d.odin, rigid3d_shapes.odin) | `r3d_hull_add` / `r3d_body_add_hull` (convex hulls with mass properties), compound bodies, layers and groups, materials (friction, restitution, combine rules), triggers with enter / stay / exit, `R3D_Body_Joint` hinge / slider / weld / ball with limits and motors, continuous collision (`ccd`), `r3d_bodies_raycast` / `r3d_bodies_sphere_cast` / `r3d_body_overlaps` | physics starter: the gate-yard level (hull rocks, a hinged gate, a trigger pit), `--lab hulls|joints|trigger|ccd` and `LAB` check | Physics game, Immersive sim, Board / tabletop, Individual sports, Survival |
| **VEH** vehicle sim (docs/VEHICLES.md) | done | vehicle3d_sim.odin (on vehicle3d.odin) | `R3D_Vehicle.model = .Sim` with `R3D_Vehicle_Sim` (engine, gearbox, tyre, drive, diff, traction control, load transfer, downforce, grip callback); `r3d_tyre_force`, `r3d_engine_torque`, `r3d_diff_split`, `r3d_vehicle_predict_0_100`; `r3d_vehicle_setup_parse / load` with errors naming the place | racer3d starter: the GT sim car (V / `--car sim`), manual gears, telemetry panel, `--tyre-plot`, engine pitch from the revs, `SIM` check | Racing (arcade / sim), Kart |
| **P2D** rigid bodies 2D (docs/PHYSICS2D.md) | done | physics2d.odin | `P2D_World`: circles, boxes, convex polygons, static segments (one-way), colliders from a `Collision_Grid`; sequential impulses with warm starting, friction, restitution, island sleeping; revolute / distance (rope, spring) / weld / prismatic joints with limits and motors; sensors; `p2d_raycast`, `p2d_query_point`, `p2d_overlaps`; clone and hash | new starter `--kind physpuzzle` ("Tumble Works"), `PHYSPUZZLE` check | Physics puzzle, Board / tabletop |
| **FLY** flight (docs/FLIGHT.md) | done | flight3d.odin, camera roll in r3d.odin | `Fly_Craft` with `Fly_Airframe` (lift with stall, drag, stability derivatives, surfaces, thrust, gear), `fly_step`, `fly_trim`, `fly_stall_speed`, `Fly_Assist` (arcade), `Fly_Autopilot`, space mode (6DOF, flight assist), `Fly_Origin` (floating origin), `fly_cockpit_camera`, `Fly_Chase`; `R3D_Camera.roll` | new starter `--kind flight` ("Skyline Rings"), `FLIGHT` check | Flight / space |
| Golf mini starter / soulslike groundwork | not done | - | - | - | (documented gap; TPS and cover exist in the stealth starter) |

New starters: `--kind physpuzzle` (2D) and `--kind flight` (3D). Tests: 674 -> 707 (tests/test_rigid3d_hull.odin,
test_vehicle_sim.odin, test_physics2d.odin, test_flight3d.odin). Measurements (hull stack settle time, CCD speed,
0-100 computed against simulated, 2D stack stability, stall angle, trim speed, step costs) are in the system docs.

## Genre Phase 5: procgen and environment

Branch `feat/genre-phase5` (Dec 14, 2026). Three systems in priority order, each extending what was there: the
procedural kit sits on the one Rng (sub-seeds and splitting), the `Dungeon` grid of grid_dungeon.odin and the
noise of noise_fnl.odin; hex and iso grids sit beside the square grids and grid_tactics learns hex maps; the
environment kit drives the existing look, atmosphere, clouds, particles, light2d and mixer instead of adding a
second sky. All three are done with engine code in src/core, unit tests, a doc, starter wiring with checks that
`make samples` / `make templates-check` run, a debug sample (examples/pcg_lab, compiled by `make check`) and shots. The
optional fourth (a walking-sim 3D starter or a 3D view of the 4X map) is not done (docs/KNOWN-GAPS.md).

| System | Status | Files | API in brief | Wired into | Rows it moves |
|---|---|---|---|---|---|
| **PCG** procedural generation (docs/PROCGEN.md) | done | pcg_level.odin, pcg_wfc.odin, pcg_biome.odin, rng.odin (sub-seeds) | `rng_seed_derive` / `rng_sub` / `rng_seed_chunk` / `rng_split`, `rng_pick_weighted`, `rng_shuffle`; `dungeon_generate_bsp` / `_caves` / `_drunkard`, `dungeon_stamp` (prefabs with markers), `dungeon_regions` / `_connected` / `_connect_regions` / `_distances` / `_farthest`, `pcg_lock_solve`, `pcg_poisson_disk`, `Loot_Table` / `loot_pick`, `spawn_fill_budget`, `Difficulty_Curve`; `Wfc` (`wfc_rules_from_edges`, `wfc_fix`, `wfc_restrict_border`, `wfc_solve` with backtracking, restarts and a contradiction report); `biome_map_generate`, `biome_map_to_tilemap` / `_to_heightfield` | roguelike starter becomes the roguelite Deepwell (five generated floors, stairs, meta unlocks); fourx map and resources; pcg_lab `--view wfc|dungeon|biomes`, `--bench` | Roguelike / roguelite, 4X, Survival (terrain) |
| **ISO** hex and iso grids (docs/HEX-ISO.md) | done | grid_hex.odin, tilemap_iso.odin, grid_tactics.odin (hex maps) | axial / cube hexes (pointy or flat, odd / even offsets): `hex_neighbor`, `hex_distance`, `hex_rotate`, `hex_round`, `hex_line`, `hex_ring`, `hex_range`, `hex_to_pixel` / `hex_from_pixel` (picking); `Hex_Grid`: `hex_path` (A*), `hex_reach` (cost-limited), `hex_line_clear`, `hex_fov`; `Iso_Proj` diamond or staggered: `iso_to_screen`, `iso_pick` / `iso_pick_heights`, `iso_draw_order`, `iso_draw_block`, `tilemap_render_iso`; `tactics_map_make_hex` | new starter `--kind fourx` (Shardlands, a hex 4X); pcg_lab `--view hex|iso` | 4X, Tactics (hex), Strategy |
| **ENV** time of day and weather (docs/ENVIRONMENT.md) | done | env_time.odin, env_weather.odin | `Env_Clock` (`env_clock_step` / `_advance` / `_sleep`, calendar, seasons), `env_sun_dir`, `env_moon_phase` / `_dir`, `env_sky`, `env_look_apply` (onto `R3D_Look`), `env_ambient_2d`, `env_stars`; `Env_Weather` (`env_weather_step`, `_force`, `_take_rain`, `_tick_fx`, `Weather_Mix`), `Env_Precip_2D` / `Env_Precip_3D`, `Env_Audio_Beds`; `Env_State` (`env_state_step` / `_advance`) | new starter `--kind farm` (Brightacre); flight valley `--daynight`, `--sky`, `--weather` | Life sim / farming, Simulation, Survival, Walking sim (partial) |
| Walking-sim starter / 3D view of the 4X map | not done | - | - | - | (documented gap) |

New starters: `--kind fourx` and `--kind farm` (2D); `--kind roguelike` is now a roguelite. Tests: 707 -> 729
(tests/test_pcg.odin, test_grid_hex.odin, test_env.odin; starter-menu tests 6 -> 10 with test_fourx.odin and
test_farm.odin). Vulkan: the three kits are backend-neutral data; the 3D environment look goes through
`R3D_Look`, so the Vulkan path draws what it already supports of the look (clouds and particles stay on GL).
Measurements (WFC 64x64 solve time and restarts, generation per floor, connectivity over 1000 seeds, hex A* on
256x256, the 4X AI turn, environment update per frame, farm step) are in docs/PROCGEN.md, docs/HEX-ISO.md and
docs/ENVIRONMENT.md.


## Genre Phase 6: scale

Branch `feat/genre-phase6` (Dec 14, 2026). Thousands of entities, units and bullets, each system extending what
was there: archetype tables inside the one `Ecs_World` (the old procs route by storage), instancing on the
existing PBR instanced path and GPU cull sphere test, the crowd's own step on a grid, the one quality governor
with more knobs. Engine code in src/core with unit tests, a doc ([SCALE.md](SCALE.md)), a debug lab
(examples/scale_lab, compiled by `make check`, `--bench` for the numbers), five starters with checks that
`make samples` / `make templates-check` run, and shots.

| System | Status | Files | API in brief | Wired into | Rows it moves |
|---|---|---|---|---|---|
| **ECS** archetypes, command buffer, parallel chunks | done | ecs_archetype.odin, ecs.odin, ecs_query.odin | `ecs_init_tables` / `ecs_table_register`; the old `ecs_add` / `_get` / `_has` / `_remove` / `_query` / `_each2` / `_each3` / `_parallel_each` route by storage; `ecs_chunks`, `ecs_chunk_column` / `ecs_column`, `ecs_parallel_chunks`; `Ecs_Commands` (`ecs_defer_create` / `_add` / `_remove` / `_destroy`, `ecs_flush`, `ecs_flush_all`) | scale lab `--view archetypes`, `--bench` (100k entities: 0.10 ms parallel, 0.55 ms serial) | Simulation, RTS, MMO scale |
| **INST** instancing at unit counts | done | inst_set.odin, inst_anim.odin, gl3d_inst.odin | `Inst_Set` (`inst_kind_from_model`, `inst_set_add`, `inst_set_build`: CPU cull, distance LOD, pose LOD, batches by kind and LOD), `r3d_anim_bake` (pose palettes), `r3d_mannequin_build`, `gl3d_anim_palette_upload`, `gl3d_inst_draw`, `Inst_Stats` and `inst_stats_overlay_draw` | scale lab `--view units` and `instancing`, horde, city | RTS, ARPG, city builder, horde |
| **CRD** spatial grid, crowd grid path, formations | done | spatial_grid.odin, crowd.odin, formation.odin | `spatial_grid_build` / `_query` (index order, optional sort) / `_nearest`; `Crowd.use_grid`, `max_neighbors`, `jobs`, `parked_yield`, `no_grid`; `formation_make` / `_place` / `_assign` (rank matching and 2-opt) | rts_skirmish `--formations`, towerdef, horde, shmup `--hell-bench`, scale lab `--view crowd` and `formations` | RTS, tower defense, horde, bullet hell |
| **QS** quality knobs for heavy scenes | done | quality_scale.odin, quality_auto.odin | `R3D_QUALITY_SCALE` per tier, `r3d_quality_scale`, `_apply_inst` / `_apply_crowd` / `_apply_particles`, `Crowd_Pacer` | horde and city in Auto by default, scale lab `--view quality` and `--bench` (docs/AUTO-QUALITY.md) | every heavy 3D scene |
| Starters | done | examples/towerdef, colony, shmup (hell.odin), horde, city | `--kind towerdef`, `colony` (2D), `--kind shmup --hell`, `--kind horde`, `city` (3D) | `make new`, templates-check, samples, starter-menu tests | Tower defense, Colony sim, Bullet hell, Horde, City builder |

New starters: `--kind towerdef` and `--kind colony` (2D), `--kind horde` and `--kind city` (3D); the shmup gains
`--hell`. Tests: 729 -> 746 (tests/test_ecs_archetype.odin, test_inst_scale.odin, test_crowd_scale.odin,
test_quality_scale.odin); starter-menu tests 10 -> 30 (test_towerdef, test_colony, test_shmup_hell, test_horde,
test_city). Vulkan: the data side is backend-neutral; the instanced draw with tints and pose palettes is GL only
(docs/SCALE.md). Measurements (ECS, crowd, grid, instance build, draw at 1k-40k units, the governor) are in
docs/SCALE.md.

## Genre Phase 7: online

Branch `feat/genre-phase7` (Dec 14, 2026). Online play on the engine's own UDP transport: each system extends what
was there (net_udp.odin gains sealing, a simulated link, a relay and punching; Net_Predict, Net_Link and the
input frames from netcode.odin and sim_replay.odin carry the client-server session; the AOI grid filters the
MOBA's snapshots; `R3D_Lag_Track` does the FPS lag compensation). Engine code in src/core with unit tests, a doc
([ONLINE.md](ONLINE.md)), a lab (examples/net_lab, compiled by `make check`, `--bench` for the lobby round trips),
five starters with checks that `make samples` / `make templates-check` run, and shots. Every multiplayer test runs
2-3 headless clients against a local server on 127.0.0.1.

| System | Status | Files | API in brief | Wired into | Rows it moves |
|---|---|---|---|---|---|
| **NCS** client-server netcode | done | net_udp.odin, net_secure.odin, net_snapshot.odin, net_session.odin, netcode.odin | `net_secure_server_make` / `_from_seed`, `net_token_issue` / `_verify`, `net_udp_connect_secure`, `net_udp_simulate`, `net_udp_stats`; `Net_Snap_Buffer`, `Net_Snap_Clock`, `net_snap_sample`; `net_cs_server_open` / `_poll` / `_inputs` / `_snapshot` / `_send_game` / `_end_tick`, `net_cs_client_open_secure` / `_poll` / `_reconcile` / `_input` / `_render_time`; `Net_Smooth`, `Net_Input_Queue`; `net_overlay_draw` | fps_arena `--online`, moba, autobattler, coop | FPS / TPS online, MOBA, online co-op, auto battler |
| **NLS** lockstep | done | lockstep.odin, lockstep_overlay.odin | `lockstep_host_init` / `_update` / `_receive` / `_drop`, `lockstep_peer_init` / `_command` / `_tick` / `_receive` / `_join` / `_catch_up`, `lockstep_*_flush_udp`, `lockstep_overlay_info` / `_draw` | rts_skirmish `--online` (`--desync-at`) | RTS online / lockstep |
| **ONL** lobby, matchmaking, NAT, relay, platform | done | net_lobby.odin, platform_online.odin | `lobby_server_open` / `_update`, `lobby_client_create` / `_list` / `_join` / `_leave` / `_ready` / `_start` / `_queue` / `_punch` / `_ping` / `_relay_bind`, `net_udp_punch`, `net_udp_connect_relayed_secure`; `Online_Backend` (`online_backend_local`, `online_backend_steam` / `_eos` stubs), `online_find_match`, `online_match`, `online_unlock_achievement`, `online_submit_score` | examples/net_lab (check, `--bench`, the lobby shot) | MOBA / auto battler matchmaking, MMORPG notes |
| Starters | done | fps_arena/online.odin, rts_skirmish/online.odin, examples/moba, autobattler, coop | `--kind fpsonline`, `rtsonline` (3D), `--kind moba`, `autobattler`, `coop` (2D) | `make new`, templates-check, samples, starter-menu tests | FPS / TPS online, RTS online, MOBA, Auto battler, Local and online co-op |

New starters: `--kind fpsonline` and `--kind rtsonline` (3D, the arena and the skirmish online), `--kind moba`,
`--kind autobattler` and `--kind coop` (2D, always online). Tests: 746 -> 761 (tests/test_net_secure.odin,
test_net_cs.odin, test_lockstep.odin, test_net_lobby.odin); starter-menu tests 30 -> 43 (test_moba, test_autobattler, test_coop). Measurements
(prediction error and corrections at 50 / 100 / 200 ms RTT and 0 / 5 / 20 % loss, interpolation delay, bandwidth
per client, lockstep turn time and input delay, lobby round trips, server step cost) are in docs/ONLINE.md.
Vulkan: the network layers are renderer-independent; the new 2D starters draw with the SDL renderer.

## Genre Phase 8: open worlds

Branch `feat/genre-phase8` (Dec 2026). The open world in one place, built on what was there: the Streamer and its
workers, `World_Origin`, `R3D_Terrain` chunks, the collision world's terrain tiles, prop scatter and impostors, the
world edit log, the probe grid and live reflection probes, rigid bodies and the KCC, the Inventory and the 6DOF
flight code. Engine code in src/core with unit tests, a doc ([OPEN-WORLD.md](OPEN-WORLD.md)), a lab
(examples/world_lab: `--seed` checks, `--bench`, `--gi-bench`, `--shot --view streaming|ground|water|underwater|gi`),
four starters with checks that `make samples` / `make templates-check` run, and shots.

| System | Status | Files | API in brief | Wired into | Rows it moves |
|---|---|---|---|---|---|
| **WLD** streaming | done | world_stream.odin, gl3d_world.odin, ui_world_map.odin | `World_Desc` / `world_desc_load` (`.vworld.json`), `world_stream_init` / `_update` / `_prime` / `_height` / `_props_near` / `_place` / `_remove` / `_edit_height` / `_save` / `_load` / `_cell_hash`; `gl3d_world_init` / `_kind_build` / `_sync` / `_prepare` / `_draw` / `_draw_shadow` / `_forget`; `ui_world_map` | world_lab, wilds, castaway, ashfall | Survival / sandbox, Action-adventure open world, Extraction |
| **WAT** water | done | water3d.odin, gl3d_water.odin | `water_add_ocean` / `_add_volume`, `water_sample` / `_height` / `_depth`, `water_origin_hook`, `Water_Buoy` / `water_buoy_apply`, `water_boat_make` / `_step` / `_steer_to`, `r3d_kcc_swim_step`; `gl3d_water_init` / `_draw` / `_underwater` | world_lab (water, underwater), wilds, castaway, ashfall | Survival / sandbox, Action-adventure open world |
| **GI** over streamed cells | done | world_gi.odin | `world_gi_init` / `_update` / `_bake` / `_set_prop_albedo`, `World_Refl` / `world_refl_update` | world_lab (`--view gi`, `--gi-bench`) | Walking sim / exploration (ground) |
| Crafting | done | craft.odin | `Craft_Recipe`, `craft_can` / `_missing` / `_make` / `_available` / `_find` | castaway | Survival / sandbox |
| Trading | done | trade.odin | `Trade_Market`, `trade_ask` / `_bid` / `_buy` / `_sell` / `_restock` / `_write` / `_read` | starlane | Flight / space (space sim) |
| Space steering, docking | done | flight3d.odin | `fly_space_steer`, `Fly_Dock_Port`, `fly_dock_check` | starlane | Flight / space (space sim) |
| Starters | done | examples/wilds, castaway, starlane, ashfall | `--kind openworld`, `survival`, `space`, `extraction` | `make new`, templates-check, samples, starter-menu tests | Action-adventure open world, Survival / sandbox, Flight / space, Extraction |

New starters (3D): `--kind openworld` ("Emberwild"), `--kind survival` ("Castaway"), `--kind space` ("Starlane"),
`--kind extraction` ("Ashfall"). Tests: 762 -> 776 (tests/test_world_stream.odin, test_water3d.odin,
test_world_gi.odin, test_craft.odin, test_trade.odin, the docking test in test_flight3d.odin); starter-menu tests
43 -> 58 (test_wilds, test_castaway, test_starlane, test_ashfall). Measurements (cell stream in / out, memory per
cell against the budget, frame time while travelling at 80 m/s, rebase, edit save / restore, the water step, GI
relight per cell, per-starter step and frame) are in docs/OPEN-WORLD.md. Vulkan: the CPU side is
renderer-independent; the world, water and probe drawing is GL only (documented gap).

## Genre Phase 9: frontier

Branch `feat/genre-phase9` (Dec 2026). Three frontier systems, each engine code in src/core with unit tests and a doc,
each proven by a new starter with the same bar as earlier phases (Game_Menu / Game_Flow, win / lose / restart,
`--seed` checks with a good and a bad pilot run twice for identical hashes, a scripted input check, `--shot` /
`--menu` / `--result` offscreen) that `make samples` / `make templates-check` run.

| System | Status | Files | API in brief | Wired into | Rows it moves |
|---|---|---|---|---|---|
| **VOX** voxel worlds | done | voxel.odin, gl3d_voxel.odin | `Vox_Desc` / `vox_desc_default`, `vox_world_init` / `_update` / `_prime` / `_remesh` / `_save` / `_load` / `_hash` / `_attach`, `vox_block_add` / `_find`, `vox_get` / `_set` / `_solid`, `vox_fill_box` / `_sphere`, `vox_raycast`; `gl3d_voxels_init` / `_sync` / `_draw` / `_draw_shadow` / `_forget` | beacon_isle | Survival / sandbox (voxel), Immersive sim (dig anywhere) |
| **DST** destruction | done | fracture3d.odin (+ rigid3d_hull.odin) | `Frac_Desc` / `frac_desc_default`, `frac_world_init` / `_destroy`, `frac_attach`, `frac_add_box_voronoi` / `_cuts`, `frac_damage`, `frac_step`, `frac_piece_matrix` / `_centre` / `_mesh`, `frac_structure_intact`, `frac_hash`, `frac_events_clear` | wreckyard | Vehicular combat / destruction, Immersive sim (systemic destruction) |
| **MOD** scripts and mods | done | script.odin, mod.odin, asset_pack.odin | `script_vm_init` / `_fire` / `_call`, `Script_Limits`; `mod_set_scan`, `mod_enable`, `mod_config_write` / `_read`, `mod_data`, `mod_runtime_init` / `_api_add` / `_load` / `_tick` / `_fire` / `_poll_reload`, `mod_var_set` / `_num`, `mod_runtime_user` | modkit (+ mods/ember_rules) | Modding (new row) |
| Starters | done | examples/beacon_isle, wreckyard, modkit | `--kind voxel`, `arena`, `modkit` | `make new`, templates-check, samples, starter-menu tests | Survival / sandbox, Vehicular combat / destruction, Modding |

New starters (3D): `--kind voxel` ("Beacon Isle"), `--kind arena` ("Wreckyard"), `--kind modkit` ("Wisp Keep").
new-game.sh copies a starter's `mods/` folder. Tests: 776 -> 795 (tests/test_voxel.odin, test_fracture3d.odin,
test_script.odin, test_mod.odin); starter-menu tests 58 -> 69 (test_beacon_isle, test_wreckyard, test_modkit).
Measurements (chunk mesh time and triangles, edit-to-remesh latency, voxel bytes per chunk, fracture time, the
debris step at the budget, the script budget check, mod load time, per-starter step and frame) are in
[VOXELS.md](VOXELS.md), [DESTRUCTION.md](DESTRUCTION.md) and [MODDING.md](MODDING.md). Vulkan: the CPU sides
(storage, meshing, collision, fracture, scripts, mods) are renderer-independent; the voxel, piece and starter
drawing is GL only (documented gap).

## What exists today (shared systems)

| System | Files | Notes |
|---|---|---|
| Main loop, fixed 60 Hz update, hot reload with state preservation | src/core/engine.odin | `fixed_timestep`, game API with optional state save/restore |
| Entities | src/core/entity.odin on the sparse-set ECS src/core/ecs.odin, ecs_query.odin | `Ent_World` is the one entity model for 2D and 3D (docs/ENTITIES.md); 50k entities in tests. The old `Entity.components` map in engine.odin remains for old code; Phase 6: archetype tables, command buffer and parallel chunks inside the same `Ecs_World` (ecs_archetype.odin, docs/SCALE.md) |
| Deterministic sim clock, input frames, replays with checkpoints | src/core/sim_replay.odin | G1 |
| Rollback session; client prediction + reconciliation; lossy link simulator | src/core/rollback.odin, src/core/netcode.odin, src/core/net_udp.odin | G2: UDP transport with reliable + unreliable channels |
| Seeded independent RNG streams | src/core/rng.odin | |
| Serialization: primitives, quantisation, checksummed container, snapshot delta | src/core/serialize.odin | G1; save files, replays and netcode share it |
| Input: action map, rebinding, remap capture flow, text save/load, frame packing | src/core/input_actions.odin | G1 adds `input_action_capture`, `input_frame_from_actions` |
| 2D: sprites, Sprite_Batch, tilemap (+culling), parallax, particles, camera2d, pixel-fit | sprite.odin, sprite_batch.odin, tilemap.odin, parallax.odin, particles.odin, camera2d.odin, pixelfit.odin | SDL_Renderer path |
| 2D physics: tile collision with sub-stepped sweeps, slopes, one-way; platformer feel layer | collision2d.odin, platformer.odin | |
| Rooms / doors graph (metroidvania) | rooms.odin | |
| 3D rendering (GL 3.3): PBR, skinning, CSM + PCSS, SSAO, TAA + motion vectors, god rays, terrain, LOD, detail maps | gl3d*.odin, csm3d.odin, look3d.odin, r3d_lod.odin, r3d_detail.odin | docs/RENDERING-LOOK.md |
| 3D rendering (Vulkan) | vk3d.odin, vk3d_caps.odin, vk3d_capture.odin, vk3d_ui.odin | milestones M0 to M5 done (docs/VULKAN-PORT.md): the realistic look with optional ray tracing, used by templar_valley, world_lab and void3d; gl3d stays the default renderer and the starters are GL-only |
| glTF models, skeletal animation, anim graph (states, 1D blends, transitions, layers, events, root motion) | gltf.odin, r3d_model.odin, skin3d.odin, anim3d.odin | |
| IK (two-bone, foot placement), cloth | ik3d.odin, cloth3d.odin | |
| 3D static collision (triangle world, raycast, sphere/capsule queries) | collide3d.odin, ray3d.odin | |
| 3D rigid bodies: spheres, boxes, capsules, distance joints, sleeping | rigid3d.odin, rigid3d_shapes.odin | G4; examples/physics3d (`--kind physics`), the futsal ball. No convex hulls, hinge or cone joints |
| Raycast vehicle, ballistic projectiles | vehicle3d.odin, projectile3d.odin | G4; examples/kart_racer (`--kind racer3d`) |
| Character controller, follow camera, occlusion readability, mount/ride | kcc3d.odin, follow3d.odin, occlusion3d.odin, horse3d.odin, ride3d.odin | |
| Cameras: free-fly, orbit, follow, FPS, RTS | camera3d.odin, follow3d.odin, camera_rigs.odin | G1 adds FPS / RTS |
| Hitscan + lag-compensation history | camera_rigs.odin | G1 |
| RTS picking, box select, order queues | camera_rigs.odin | G1 |
| Grid navigation: A*, smoothing, flow fields, bake from collision | pathfind.odin | G1 |
| Floating origin (f64 world, f32 local, snapped rebases with hooks) | floating_origin.odin | G1 |
| Heightfield terrain with chunked LOD | terrain3d.odin, gl3d_terrain.odin | |
| Audio: SDL_mixer, positional (attenuation, pan), synthesised one-shots and music, buses with ducking, level check | engine.odin, audio_spatial.odin, audio_synth.odin, audio_sfx_gen.odin, audio_mix.odin, game_sfx.odin, audio_check.odin | every starter's sounds pass `tools/audio-check.sh` |
| Audio stream: the engine's own mix in SDL_mixer's post-mix (sample clock, sample-exact voices, pitch, pan, low-pass, reverb send, voice limit, snapshots, limiter); 3D world (distance curves, doppler, occlusion hook, reverb zones); adaptive music (stems, sections on bar lines, states, stingers); rhythm (audio clock, charts, judgement, calibration) | audio_stream.odin, audio_3d.odin, adaptive_music.odin, rhythm.odin | Phase 2 (docs/AUDIO-3D.md, ADAPTIVE-MUSIC.md, RHYTHM.md) |
| Local players and split screen: pads by slot with hot-plug, 2-4 players with their own devices and bindings, join screen, split layouts, 3D views, shared 2D camera | input_players.odin, split_screen.odin, gl3d_split.odin | Phase 2 (docs/SPLIT-SCREEN.md) |
| Touch and haptics: fingers, gestures, the mouse as a finger, on-screen stick and buttons feeding the action map; pad rumble with settings; pad gyro / accelerometer | input_touch.odin, input_haptics.odin, input_players.odin | Phase 2 (docs/TOUCH.md) |
| Video: own container and lossless codec, encoder, player synced to the audio stream | video.odin | Phase 2 (docs/VIDEO.md); no standard codecs |
| UI: immediate-mode widgets, HUD text with the built-in vector font, images, text fields, menus | ui.odin, ui_hud.odin, ui_font.odin, ui_font_sans.odin, ui_image.odin, ui_menu.odin, gl3d_ui.odin, vk3d_ui.odin | G3; one draw list for the SDL 2D path, gl3d and vk3d |
| GUI game kit: inventory grid (slots, stacks, equip, drag and drop, keys / pad), quest log (journal, tracker), minimap | inventory_grid.odin, ui_inventory.odin, quest.odin, ui_quest.odin, ui_minimap.odin | Phase 1 (docs/UI-KIT.md); the topdown starter, the kart_racer and rts_skirmish minimaps |
| ABL: stats with ordered modifiers, derived stats, resources, effects (ticks, stacking, tags, dispel), abilities (costs, cooldowns, global cooldown, charges, cast time, targeting) from JSON | abilities.odin, abilities_json.odin | Phase 1 (docs/ABILITIES.md); deterministic, saved by name, hot reload of numbers |
| A2D: easing and tweens (f32 / vec2 / vec4, delay, repeat, yoyo, sequences, callbacks, timescale) | tween.odin | Phase 1 (docs/TWEEN.md); no allocation in steady state |
| TXT: UTF-8 everywhere, our own TrueType reader / rasterizer, bundled Noto Sans subset, kerning, precomposed marks, fallback chain, LRU glyph atlas | text.odin, text_ttf.odin, text_compose.odin, game_text.odin, fonts/ | Phase 1 (docs/TEXT.md); LTR only |
| Game shell: Title / Pause / Settings / Controls with rebinding, per-user settings, rounds and the result screen, scripted input | game_menu.odin, game_settings.odin, game_paths.odin, game_flow.odin | every starter; game_flow.odin since genre Phase 0 |
| Network transport | net_udp.odin, netcode.odin, rollback.odin | G2: UDP with reliable + unreliable channels; prediction / reconciliation; rollback |
| AI: navmesh, crowd avoidance, behaviour trees, utility, perception | navmesh.odin, crowd.odin, behavior.odin, perception.odin | G5 |
| Scale: instancing at unit counts (CPU cull, LOD, pose palettes), spatial grid, crowd grid path, formations, quality knobs | inst_set.odin, inst_anim.odin, gl3d_inst.odin, spatial_grid.odin, crowd.odin, formation.odin, quality_scale.odin | Phase 6, docs/SCALE.md |
| Jobs, task graph, streaming, world edits, save slots | jobs.odin, task_graph.odin, streamer.odin, world_edits.odin, save.odin | G6 / G7; save slots are atomic with a backup |
| Editor: undoable command layer, JSON protocol, plugin manifests, studio shell | editor_cmd.odin, editor_proto.odin, editor_plugin.odin, studio/ | docs/EDITOR-PROTOCOL.md |

Cross-cutting gaps (checked against the code, genre Phase 0): UI, rigid bodies, network transport, ECS + jobs,
save slots, navmesh + crowd avoidance and audio buses all exist (rows above); since Phase 1 also TrueType text,
the GUI game kit, abilities and tweens. Still missing: **SDF text and right-to-left / shaped scripts**,
**general convex hulls and hinge / cone joints**, **archetype entity storage**, **a lockstep
or server-authoritative session wired into a game** (the transport and prediction exist, no starter plays over
the network), **Vulkan as a shipping renderer**, **skeletal animation on the genre starters' figures**, **standard video codecs**
(H.264 / VP9 / AV1; the engine plays only its own lossless `.vev`, Phase 2).

## Per-genre analysis

### Platformer (2D) - proven
- Needs: tile/slope collision without tunnelling, feel layer (coyote time, jump buffer, variable jump), camera
  deadzone, rooms, input remapping, save/load, UI.
- Exists: collision2d.odin, platformer.odin, tilemap.odin, camera2d.odin, rooms.odin, input_actions.odin,
  serialize.odin. Tests: tests/test_platformer.odin, tests/test_tilemap.odin, tests/test_camera2d.odin.
- Gap: UI/menus/text, a standard save slot helper on top of `ser_container_pack`.

### Shoot 'em up / arcade - proven
- Needs: many sprites, bullets, particles, audio, scoring.
- Exists: examples/shmup, starter `--kind shmup` (genre Phase 0): a deterministic fixed-step simulation with five
  waves and a two-phase boss, lives, bombs, weapon levels, the HUD in the engine's UI font, generated sound, shots
  without a window.
- Landed (Phase 6, bullet hell): `--hell`, a boss of four seeded phases from spiral, fan, aimed and ring emitters
  into a pooled bullet store, a hurtbox, grazes, a bomb gauge and a look-ahead autopilot; `--hell-bench` measured
  the spatial grid against a pass over the pool (the pass wins at two queries a step, the grid from about eight).
- Gap: one stage, shapes instead of sprites, no high-score file.

### Puzzle / casual - proven
- Exists: examples/puzzle (match-3 on the 2D path), played by mouse or touch (tap, swipe, drag, long-press hint;
  Phase 2, docs/TOUCH.md), with the shared menus and a Touch controls row. Gap: other puzzle kinds, tweens in
  the sample.

### Action-adventure / third person - proven for traversal and the open world (Genre Phase 8)
- Needs: character controller, camera with occlusion handling, animation graph + IK, mounts, streaming terrain,
  audio, combat, AI.
- Exists: examples/templar_valley (kcc3d, follow3d, occlusion3d, anim3d, ik3d, horse3d/ride3d, terrain + LOD,
  positional audio), 8 deterministic fixture routes (`./templar_valley --fixture all`), tests/test_onfoot_*.odin,
  tests/test_ride*.odin, tests/test_horse3d.odin.
- Gap: melee/ranged combat, hit reactions and damage, NPC AI (perception, behaviour trees), quest/dialogue data.
- Landed (Phase 8): `--kind openworld` (examples/wilds, "Emberwild") on the streamed island: the KCC hero swims,
  rides the horse between three beacon hills and fights raiders with the melee brain; the quest log tracks the
  beacons ([OPEN-WORLD](OPEN-WORLD.md)).

### Action RPG - partial
- Needs: everything above plus stats, abilities with cooldowns, inventory/loot, enemy AI packs, isometric or
  follow camera, save/load, lots of UI.
- Exists: character stack (above), RTS rig usable as an isometric camera (camera_rigs.odin), nav (pathfind.odin),
  serialize.odin, Rng streams for loot tables.
- Gap: AI packs, loot, world save/load of a 3D level. Since Phase 1 the ability, stat / modifier, effect,
  inventory and quest systems exist (abilities.odin, inventory_grid.odin, quest.odin) with their UI, proven in
  the 2D topdown starter.
- Landed (Phase 6): the horde starter (`--kind horde`, "Lantern Tide") is the crowd side of a 3D ARPG or musou:
  420 foes as one crowd on the grid path drawn as instanced mannequins, weapons that find targets through a
  spatial grid, XP embers, hearts, level-up offers. A 3D ARPG with a melee combat layer, packs and loot tables is
  still not done.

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
  with prediction + lag compensation (all three exist, not wired together). The player-controlled mode landed
  in genre Phase 0 (`--kind fps`).
- Phase 3: the weapon rig, weapons file, viewmodel pass and ADS (docs/SHOOTER.md), ragdoll deaths
  (docs/RAGDOLL.md), and third person with cover in the stealth starter. Left: skinned arms and reload clips, bots on
  the weapon file, the arena over UDP.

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
- Genre Phase 0: player control (`--kind rts`): the RTS rig, ground picking, box select, right-click orders,
  fog of war drawn for the player, HQs with hit points, minimap, instanced tiles.
- Landed (Phase 6): the crowd's neighbour search on a spatial grid with nearest-k avoidance and a parallel
  velocity choice (5,000 agents in 3.4 ms a step), formations with a crossing-free assignment
  (`rts_skirmish --formations`), 40k animated units through the instancing path in the scale lab (docs/SCALE.md).
- Landed (Phase 7): the lockstep session (lockstep.odin) over UDP: `rts_skirmish --online` / `--kind rtsonline`,
  orders as commands, two turns of input delay, per-turn hashes and a desync detector, the lockstep panel.
- Gap: economy, control groups and queued orders.

### MOBA - proven (2D, Genre Phase 7)
- Needs: server-authoritative netcode with prediction, lane pathing, abilities and status effects, an
  isometric camera, matchmaking, replays, anti-cheat on the server side.
- Exists: rig, nav, replays, serialize (as above); the ability system since Phase 1 (abilities.odin).
- Landed (Phase 7): client-server netcode (net_session.odin, net_snapshot.odin, net_secure.odin), the lobby with
  matchmaking (net_lobby.odin), and `--kind moba` (examples/moba, "Ember Crossing"): three lanes, towers with
  protection rules, minion waves with lane AI, heroes on data/abilities.json, the AOI filter per client, a good
  pilot that wins and a bad one that loses on every swept seed, two headless clients in the tests.
- Gap: hero picks, items and shop, jungle, fog of war, a 3D isometric view, replays of a match.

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
- Landed (Phase 7): snapshot interpolation, prediction and reconciliation, sealed connections with tokens,
  lobbies and matchmaking ([ONLINE](ONLINE.md)); the MOBA is a rendering client fed by the AOI filter.
- Gap: zone sharding and handoff, persistence (database), a dedicated server and an MMO client, delta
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
- Genre Phase 0: the player drives (`--kind racer3d`): chase and bumper cameras, countdown, positions, lap
  times, minimap, wrong-way warning, back on the track after 3 s off it.
- Genre Phase 4 (VEH, docs/VEHICLES.md): a simulation model on the same `R3D_Vehicle` (`model = .Sim`): engine
  torque curve, gearbox (auto / manual), differentials, traction control, our tyre curve with combined slip, load
  transfer, downforce, setup files. racer3d drives the GT sim car (V on the title, `--car sim`) with a telemetry
  panel; the `SIM` check makes the sim car win the race. 0-100 computed against simulated: RWD 5.01 / 5.07 s.
- Gap: track spline tools, a true racing line (apex / late braking), ghosts, damage, tyre temperature and wear.

### Flight / space - proven (Genre Phase 4)
- Needs: an aerodynamic model with a stall, control surfaces, take-off and landing, an assist for arcade play, an
  autopilot, 6DOF space flight, large worlds, chase and cockpit cameras with roll.
- Landed: FLY (flight3d.odin, docs/FLIGHT.md) and the starter `--kind flight` (examples/flight, "Skyline Rings"):
  a valley ring course over a generated heightfield (take off from the runway, eight rings) and an orbit gate
  course 4,000 km out on the floating origin. The headless check flies both with the autopilot pilot, makes the bad
  pilot crash and reruns for identical hashes.
- Gap: turbulence and gusts (wind is a constant vector), damage, helicopters, orbital mechanics, more than one aircraft.
- Landed (Phase 8): the space sim starter `--kind space` (examples/starlane, "Starlane"): 6DOF with assist 300,000 km
  out on `Fly_Origin`, a cruise drive with mass lock, docking into station slots (`fly_dock_check`) or by the
  docking computer (`fly_space_steer`), hull damage, fuel, and a trade loop over three markets (trade.odin).

### Physics puzzle (2D) - proven (Genre Phase 4)
- Landed: P2D (physics2d.odin, docs/PHYSICS2D.md) and the starter `--kind physpuzzle` (examples/physpuzzle,
  "Tumble Works"): place a limited set of pieces, press Go, three tries a level. Each level's reference solution
  must clear it, an empty build and a one-piece build must fail it.
- Gap: three levels, no level editor.

### Vehicular combat / destruction - proven (Genre Phase 9)
- Needs: vehicles, collisions between them, damage, breakable cover, debris that stays physical and bounded.
- Exists: the raycast vehicle (vehicle3d.odin), rigid hull bodies (rigid3d_hull.odin), breakable structures with
  Voronoi and plane-cut pre-fracture, runtime splits, a support graph and a debris pool with a budget
  (fracture3d.odin, docs/DESTRUCTION.md), particles and decals for chips, dust and soot.
- Proof: `--kind arena` (examples/wreckyard, "Wreckyard"), tests/test_fracture3d.odin,
  tests/starter_menus/test_wreckyard.odin.
- Gap: weapons (rams only), fracture of shapes other than boxes, a stress model (support is connectivity only).

### Modding - proven (Genre Phase 9)
- Needs: a safe scripting language with budgets, a mod format with versions and dependencies, data overrides,
  load order and conflict reports, reload while running.
- Exists: script.odin and mod.odin (docs/MODDING.md); runtime mods are separate from editor plugins.
- Proof: `--kind modkit` (examples/modkit, "Wisp Keep") with mods/ember_rules, tests/test_script.odin,
  tests/test_mod.odin, tests/starter_menus/test_modkit.odin (a broken mod and a runaway script while the game
  plays on).
- Gap: tables / lists in the language, asset-carrying mods, an in-game switch page, signed archives.

### Individual sports, immersive sim, board / tabletop - partial (Genre Phase 4)
- P3D gives balls with materials and continuous collision, triggers for holes, hinged doors and levers, sliders,
  ray and sphere casts, dice as tumbling hulls. No sample uses them for these genres yet; a golf mini starter and
  soulslike groundwork were the optional fifth item of Phase 4 and are not done (docs/KNOWN-GAPS.md). Third person
  with cover already exists in the stealth starter (Phase 3).
- Phase 9 adds systemic destruction for an immersive sim (fracture3d.odin: break, fall when unsupported, debris),
  dig-anywhere voxel worlds and runtime mods. Still no immersive-sim sample.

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

### Survival / sandbox - proven (Genre Phase 8)
- Needs: large worlds, streaming, building/voxel or prop placement, rigid bodies, inventory/crafting, day-night,
  persistence of player edits.
- Exists: terrain + chunk LOD, floating origin, look presets (time of day lighting data), serialize.odin, editor
  command layer (undoable world edits).
- Gap: rigid bodies (G4), streaming + save of edits (G7), crafting. Inventory grid since Phase 1.
- Landed (Phase 5): day-night, seasons and weather (ENV); biome heightfields and Poisson scatter (PCG).
- Landed (Phase 8): streaming with per-cell edits kept and saved (world_stream.odin), crafting (craft.odin), water
  and swimming (water3d.odin), and `--kind survival` (examples/castaway, "Castaway"). Extraction: `--kind extraction`
  (examples/ashfall, "Ashfall"), loot from stream props, a timer and a threat, a persistent stash.
- Gap left: building pieces with snapping, animals, thirst and temperature beyond warm / cold.
- Landed (Phase 9): voxel worlds (voxel.odin: palette chunks streamed through the Streamer, greedy meshes on the job
  pool, edits that remesh only the touched chunks, collision for the KCC and bodies, save / load of edited chunks;
  gl3d_voxel.odin) and `--kind voxel` (examples/beacon_isle, "Beacon Isle"). docs/VOXELS.md.

### Simulation / management - partial
- Needs: deterministic tick, many agents, data-heavy UI (tables, graphs), save/load, time controls.
- Exists: Sim_Clock (with max-steps for fast-forward), Rng streams, serialize, grid nav.
- Gap: table / graph widgets.
- Landed (Phase 5): game clock with a calendar, seasons and seeded weather (docs/ENVIRONMENT.md); the farm starter
  (Brightacre) and the 4X starter (Shardlands) as proven loops.
- Landed (Phase 6): ECS archetype tables and parallel chunks (docs/SCALE.md); the city builder (`--kind city`,
  "Riverbend", 3D) and the colony sim (`--kind colony`, "Hollowmere", 2D).

### City builder - proven in 3D (Genre Phase 6)
- Starter `--kind city` (examples/city, "Riverbend"): roads from a highway across a river valley, homes,
  workshops, markets and parks; zoned lots by a linked road grow three levels on demand; land value from parks
  and workshops; monthly taxes against road, bridge and park upkeep; commuters walk paths over the road grid.
  The town goes through the instancing path (blocks, roofs and trees tinted per instance, mannequin commuters),
  with the quality governor in Auto by default. 2,500 people within six years wins, a treasury below -1,000 loses.
- Gap: no traffic, services (power, water, fire), terrain height, districts or policies; walkers are paths.

### Colony sim - proven in 2D (Genre Phase 6)
- Starter `--kind colony` (examples/colony, "Hollowmere"): five settlers in a valley from the biome map through a
  year of the environment clock and weather; orders to chop, mine, lay plots, beds and heaters; settlers choose
  work from their food, rest and warmth needs and walk the grid; heaters burn wood while someone is near.
- Gap: no moods, relationships, raids, rooms, research or 3D view.

### Tower defense - proven in 2D (Genre Phase 6)
- Starter `--kind towerdef` (examples/towerdef, "Ford of Ashes"): fifteen waves on a seeded road, four towers that
  find their targets through the spatial grid, upgrades, selling, early waves for gold.
- Gap: one map, no mazing, no 3D view.

### Horde survival / musou - proven in 3D (Genre Phase 6)
- Starter `--kind horde` (examples/horde, "Lantern Tide"): hold until dawn against up to 420 foes in one crowd on
  the grid path, drawn as instanced mannequins with baked pose palettes; bolts, orbiting blades and the nova find
  targets through a spatial grid; embers, hearts and level-up picks; surges and the Warden; quality Auto.
- Gap: one hero and one map, upgrades are numbers, no combo melee layer, no officers or capture points for a
  musou.

### 4X / hex strategy - proven in 2D (Genre Phase 5)
- Exists: hex grids (grid_hex.odin, docs/HEX-ISO.md), biome maps and Poisson scatter (PCG), the Shardlands starter
  (`--kind fourx`): exploration under fog, cities, production, three unit types and archers with line of sight,
  sieges, a rival AI, domination or score victory at turn 90.
- Gap: diplomacy, tech tree, trade, naval units, a 3D view of the hex map.

### Life sim / farming - proven in 2D (Genre Phase 5)
- Exists: the environment kit (clock, calendar, seasons, weather, day-night tint, rain and snow, audio beds) and the
  Brightacre starter (`--kind farm`): six crops with seasons and regrowth, watering by can or rain, energy, shipping,
  saves on sleep.
- Gap: villagers and relationships, animals, tools, a winter season to play.

### Walking sim / exploration - partial (Genre Phase 5)
- Exists: day-night and weather over a 3D look (the flight valley `--daynight`), terrain and biome heightfields,
  Poisson scatter, cutscenes and dialogue.
- Gap: the optional `--kind walk` starter was not built in Phase 5 (docs/KNOWN-GAPS.md).
- Phase 8: the streamed island (terrain LOD, impostors, water, GI over streamed cells, time of day) is walked by the
  four open-world starters and shown by world_lab `--view`; a walking-sim starter itself is still not done.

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
- Landed (Phase 5, roguelite): the PCG kit (docs/PROCGEN.md: sub-seeds, BSP, caves, drunkard walks, prefab stamps,
  regions and connectivity, distances and the farthest cell, a key-lock solver, Poisson-disk scatter, loot and spawn
  tables with depth windows, difficulty curves, WFC) and Deepwell: five generated floors with stairs, depth-scaled
  spawns, meta unlocks between runs on save.odin and a run summary. Left: inventory screen, ranged attacks.

### Sports - proven
- Needs: rigid-body ball physics, team AI and formations, animation matching, netcode.
- Exists: rigid3d ball in a boarded arena, crowd-avoiding players, team AI (examples/futsal); the player-controlled
  starter `--kind sports` (genre Phase 0): active-player switching, pass, charged shot, tackle, match clock,
  kick-offs.
- Gap: set pieces and fouls, keeper control, more than one shape, animation, netcode (G2 transport exists).

### VR - not yet (later)
- Needs: stereo rendering, OpenXR, low-latency late-latching, comfort locomotion.
- Gap: Vulkan parity for the 3D path first (ENGINE-AUDIT R7), then an OpenXR backend.

## Build plan (ordered; genre-agnostic foundations first)

| Phase | Content | Unlocks | Status |
|---|---|---|---|
| **G1** | Serialize layer; deterministic sim clock + input frames + replays; remap capture; grid nav (A*, smoothing, flow fields, collision bake); FPS / RTS rigs, hitscan, lag history, picking, box select, orders; floating origin | every genre (save/replay), RTS/FPS/roguelike prototypes, large worlds | **done** (Phase A) |
| **G2** | Netcode core: rollback session (rollback.odin), client prediction + server reconciliation and redundant input packets (netcode.odin `Net_Predict`, `net_input_pack`), lossy/jittery in-memory link (`Net_Link`), remote interpolation via `R3D_Lag_Track`, UDP transport (net_udp.odin: connect/accept handshake with per-connection tokens, reliable-ordered + unreliable channels, piggybacked acks, RTT-based resend, keepalive and timeout; tested over loopback with 1-in-3 loss): done in Phase A. Genre Phase 7: encryption and auth (net_secure.odin), snapshot interpolation (net_snapshot.odin), the client-server session (net_session.odin), lockstep (lockstep.odin), lobby / matchmaking / NAT punching / relay (net_lobby.odin), platform backends (platform_online.odin). Left: bandwidth budgets / congestion control, delta snapshots, real-NAT testing | fighting, FPS, co-op, RTS lockstep, MOBA | done (Phase 7) |
| **G3** | UI framework: font rasterisation (bitmap/SDF), text layout, immediate-mode widgets with retained layout, focus and gamepad navigation, theming; one implementation over the 2D batch and the GL path | every genre | partly: immediate-mode core (ui.odin: ids, hot/active/focus, label / button / checkbox / slider, vertical stack + rows, keyboard/gamepad focus navigation, theme, renderer-agnostic rect draw list, SDL adapter; zero-asset text via vendor:stb/easy_font; examples/ui_demo renders headless to a BMP); GL-path overlay (gl3d_ui.odin: `r.ui_cmds` drawn after the composite, so shots include it; templar_valley `--hud`) and the same overlay on Vulkan (vk3d_ui.odin); images and built-in icons in the draw list (ui_image.odin: shared atlas, tint, source regions, clipping); text fields and scrolling regions (exact CPU clipping of the rect list, wheel, scrollbar, no input through the clip); multi-line text area (ui_text_area: caret insert / delete, line breaks, backspace joins lines, arrows keep the column, the focused area owns the arrows and Tab leaves it, view follows the caret; optional anchor for Shift-selection across lines, copy / cut into Ui.clipboard, paste, typing replaces the selection). TrueType text from files with a bundled font and a fallback chain (Phase 1: text.odin, text_ttf.odin); inventory / quest / minimap widgets (Phase 1). SDF text, RTL and complex shaping left |
| **G4** | Physics: rigid bodies (evaluate binding Jolt vs a small in-house solver), triggers, joints; raycast vehicle model; projectiles | racing, sports, sandbox, FPS projectiles | partly: sphere rigid bodies (rigid3d.odin: sequential impulses, restitution, Coulomb friction that makes balls roll, body-body contacts, world push-out, sleeping; tests: bounce/rest/roll down a ramp, elastic swap + momentum, a 24-ball pile settling in a box); projectiles (projectile3d.odin: exact ballistic steps, linear drag, ray / sphere sweep vs world, target spheres, bounces with restitution + friction, low/high arc aim solver). raycast vehicle (vehicle3d.odin: four suspension rays with spring + damper, bicycle tyre model with grip saturation, Ackermann radius at low speed, grip-limited understeer at speed, pitch/roll over a ramp, suspension follows the chassis on slopes). Distance joints (rigid3d.odin: rods and ropes, body-body or to a world anchor; pendulum period within 2 % of theory, chains hold their link length, slack ropes do not pull). Boxes and capsules (rigid3d_shapes.odin: box-box SAT with clipping, capsules, all shapes vs world triangles, warm starting, island sleeping; stacks of 8 hold, examples/physics3d). General convex hulls, hinge / cone joints left |
| **G5** | AI: navmesh bake (Recast-style) and queries, crowd avoidance (ORCA), behaviour trees / utility AI, perception | RTS, MOBA, ARPG, action | partly: crowd local avoidance (crowd.odin: sampled reciprocal velocity obstacles, same-side passing bias, parked agents as walls, deterministic); behaviour trees (behavior.odin: shared tree + per-agent instance, memory sequence that re-checks its conditions, reactive selector that aborts lower branches, inverter/succeeder/repeat/cooldown) and utility curves with a hysteresis pick; perception (perception.odin: sight cone + range + line of sight, hearing through walls, awareness memory with decay and last known position). navmesh (navmesh.odin: Recast-style bake from level geometry, polygon A* + funnel, agents, cached by geometry hash, 2D grid bridge) |
| **G6** | Data-oriented entities (sparse-set or archetype storage behind the existing `entity_*` API), job system for parallel systems | MMO, RTS, sim scale | partly: sparse-set storage (ecs.odin: generational ids, one packed pool per component type, O(1) add/remove/get, two-component join over the smaller pool; 50k entities in tests) next to the unchanged `entity_*` API; job system (jobs.odin: persistent worker pool, blocking parallel_for over chunks, caller takes a chunk, deterministic for independent items); queries (ecs_query: any with / without set, type-erased, walks the smallest pool; ecs_each3; ecs_parallel_each over the job system, equal to serial; Ecs_Commands to defer destroys during iteration). task graph (task_graph.odin: systems as tasks with dependencies, levelled into waves, each wave parallel on the job system, cycles reported instead of deadlocking). Archetype storage landed in genre Phase 6: tables per component set inside the same `Ecs_World`, the old procs route by storage, a command buffer and parallel chunks (ecs_archetype.odin, docs/SCALE.md) |
| **G7** | World streaming (async cell load/unload; baked impostors landed in Phase A: gl3d_impostor.odin), floating origin wired into templar_valley, world save/load of edits on the serialize layer | survival, MMO, open-world action | partly: baked impostors (gl3d_impostor.odin); world edit log (world_edits.odin: place / move / remove by stable prop id, terrain height brushes, compaction, versioned checksummed save/load, deterministic replay on the regenerated heightfield). async cell streaming (streamer.odin: worker threads, nearest-first priority, cancel pending / in-flight with free-on-arrival, main-thread poll with a per-frame budget). Wiring both into templar_valley left |
| **G8** | Genre samples that move rows to "proven": fps_arena, rts_skirmish, kart racer, fighter, roguelike | proof | done: roguelike, fighter, rts_skirmish, kart_racer, fps_arena (examples/, headless, in make check); plus mmo_server for G9. Genre Phase 0 made fps_arena, kart_racer, rts_skirmish, futsal, physics3d and shmup playable starters |
| **G9** | MMO server: headless server runtime, AOI grid, zone sharding, persistence | MMORPG | started: AOI grid (aoi.odin: uniform cells, per-client radius with hysteresis, enter / leave events in a deterministic order; equal to a brute-force model over 2000 wandering entities and 8 moving clients, checking < 1/4 of all pairs). Headless server slice: examples/mmo_server (AOI-filtered replication over lossy UDP, replicas == server view). Sharding, persistence, a real client left |
| **G10** | Vulkan parity for the 3D path, then OpenXR | VR, portability | not started |

Compatibility rule for every phase: the public API stays backward compatible (games that build against
`src/core` keep compiling unchanged; renamed procs keep the old name as a wrapper; new struct fields go last).
