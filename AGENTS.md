# AGENTS.md: working on Void Engine

Void Engine is an Odin + SDL2 engine (2D and a 3D renderer on OpenGL 3.3 with a Vulkan backend in progress). It is
realistic and universal: any genre, with the mood of a game set by look presets (docs/RENDERING-LOOK.md), so keep
engine code and names genre neutral and game-specific content in examples, samples and game repos.
Read this first, then [docs/ai/CONVENTIONS.md](docs/ai/CONVENTIONS.md) and the generated API reference
[docs/ai/API.md](docs/ai/API.md).

## Map
- `src/core/`: the engine (package `voidengine`). Editor document and protocol: `editor_cmd.odin`,
  `editor_proto.odin`, `editor_link.odin` (live link), `editor_mirror.odin` (scene mirror). Editor components and
  project kinds: `editor_components.odin` (typed schemas, `ED_KINDS`, `ed_kind_scene`; `make kind-scenes` rewrites
  `templates/scenes/`, a test fails when they are stale). Render settings and the 3D starters' graphics set-up
  (probe GI, live reflections, auto quality from the scene's Render node): `render_settings.odin`. New developers
  start at docs/HANDOFF.md.
- `examples/templar_valley/`: the 3D reference game (riding, on-foot, realistic tier, live link). `examples/dusk_chapel`,
  `ashen_keep`, `neon_relay`: vertical slices with their own Makefiles (`make smoke package`). Other examples are
  2D demos and genre samples (`make samples`); most are also `tools/new-game.sh --kind` starters (kinds: the
  Makefile's `STARTERS2D` / `STARTERS3D`). Round flow, result screen and scripted input for starters:
  `src/core/game_flow.odin`. Game kit (genre Phase 1): inventory grid, quests and minimap
  (`inventory_grid.odin`, `ui_inventory.odin`, `quest.odin`, `ui_quest.odin`, `ui_minimap.odin`), abilities
  (`abilities.odin`, `abilities_json.odin`), tweens (`tween.odin`), Unicode text (`text.odin`, `text_ttf.odin`,
  `game_text.odin`, the bundled font in `src/core/fonts/` with its OFL licence); the topdown starter uses all four.
  Local play and feel (genre Phase 2): local players and split screen (`input_players.odin`, `split_screen.odin`,
  `gl3d_split.odin`), the audio stream and 3D audio (`audio_stream.odin`, `audio_3d.odin`), adaptive music
  (`adaptive_music.odin`), rhythm (`rhythm.odin`), touch and rumble (`input_touch.odin`, `input_haptics.odin`), video
  (`video.odin`: the engine's own `.vev` format, encoder and a player timed by the audio stream).
  Sound that needs sample timing, filters or 3D goes on the `Audio_Stream`, not a second mixer; touch and on-screen
  controls feed the action map, not a second input path.
  Characters and cinematics (genre Phase 3): weapons and cover (`shooter.odin`, `shooter_json.odin`,
  `shooter_view.odin`, `gl3d_viewmodel.odin`, `cover3d.odin`), sequencer tracks for rails, dialogue lines, clips,
  moves, blends, the audio clock and export (`cine_seq_tracks.odin`), ragdolls on the rigid-body world
  (`ragdoll3d.odin`), blend shapes and faces (`morph3d.odin`, `face3d.odin`; the GPU morph lives in the PBR skin
  block of `gl3d_pbr.odin`). Morphs extend the skinned PBR path and its pose; do not add a second mesh path.
  `character3d.odin` is the one-call animated figure on a capsule controller (humanoid3d + pose + ground IK); the
  3D starters draw their people with it, from the CC0 model `tools/new-game.sh` copies to `assets/character.glb`.
  Physics and vehicles (genre Phase 4): hulls, compounds, materials and triggers (`rigid3d_hull.odin`,
  `rigid3d_query.odin`), body joints (`rigid3d_joint.odin`), all inside the one `R3D_Body_World`; the vehicle sim
  model (`vehicle3d_sim.odin`, `R3D_Vehicle.model = .Sim` on the same vehicle); the 2D rigid-body world
  (`physics2d.odin`, its own module next to collision2d); flight (`flight3d.odin`, `R3D_Camera.roll`). Extend these
  rather than adding a second rigid-body, vehicle or camera system.
  Procgen and environment (genre Phase 5): sub-seeds on the one Rng (`rng.odin`), level generators, prefabs,
  Poisson scatter, loot / spawn tables and difficulty curves on the `Dungeon` grid (`pcg_level.odin`), wave
  function collapse (`pcg_wfc.odin`), biome maps on noise_fnl (`pcg_biome.odin`); hex grids (`grid_hex.odin`,
  grid_tactics hex maps) and iso projection (`tilemap_iso.odin`); time of day, calendar and sky
  (`env_time.odin`) and weather, precipitation and audio beds (`env_weather.odin`), which drive the existing
  `R3D_Look`, particles, light2d and mixer. Extend these rather than adding a second RNG, grid or sky system.
  Scale (genre Phase 6, [docs/SCALE.md](docs/SCALE.md)):
  - archetype tables, chunks and a command buffer inside the one `Ecs_World` (`ecs_archetype.odin`; the `ecs_*`
    procs route by storage);
  - instancing at unit counts (`inst_set.odin`, baked pose palettes and the mannequin in `inst_anim.odin`, the GL
    draw in `gl3d_inst.odin` on the PBR instanced path);
  - the spatial grid (`spatial_grid.odin`) under the crowd's grid path (`crowd.odin`) and formations
    (`formation.odin`);
  - the governor's scale knobs (`quality_scale.odin`).

  Extend these rather than adding a second ECS, instancing path, crowd, culler or quality system.
  Online (genre Phase 7, [docs/ONLINE.md](docs/ONLINE.md)):
  - the one transport `net_udp.odin` (sealing via `net_secure.odin`, simulated link, relay, punching);
  - snapshots (`net_snapshot.odin`) and the client-server session (`net_session.odin`) on `Net_Predict`,
    `Net_Smooth` and `Net_Input_Queue` (`netcode.odin`);
  - lockstep (`lockstep.odin`, panel in `lockstep_overlay.odin`) next to rollback (`rollback.odin`);
  - lobby, matchmaking and relay (`net_lobby.odin`) and the platform interface (`platform_online.odin`).

  Extend these rather than adding a second transport, prediction, rollback, serialize or AOI system. Tests run
  clients and servers on 127.0.0.1 only.
  Open worlds (genre Phase 8, [docs/OPEN-WORLD.md](docs/OPEN-WORLD.md)):
  - the one streamed world `world_stream.odin` (on the Streamer, `World_Origin`, `R3D_Terrain`, the collision
    world's terrain tiles, the edit log) and its GL view `gl3d_world.odin`;
  - water, buoyancy, the boat and swimming (`water3d.odin`) and the GL water (`gl3d_water.odin`);
  - probe GI and live reflections over streamed cells (`world_gi.odin` on `r3d_probegrid.odin` and
    `gl3d_refprobe.odin`);
  - crafting (`craft.odin`) and markets (`trade.odin`) on the Inventory; `fly_space_steer` and docking in
    `flight3d.odin`.

  Extend these rather than adding a second streamer, world format, water or GI path. Starter simulations look
  only a fixed radius round the player and prime the cells they need, so worker timing never changes a run.
  Frontier (genre Phase 9):
  - voxel worlds `voxel.odin` (columns are keys of the same Streamer) and their GL view `gl3d_voxel.odin`
    ([docs/VOXELS.md](docs/VOXELS.md));
  - destruction `fracture3d.odin` on rigid3d hulls ([docs/DESTRUCTION.md](docs/DESTRUCTION.md));
  - the script language `script.odin` and runtime mods `mod.odin` ([docs/MODDING.md](docs/MODDING.md)). These are
    separate from editor plugins (`editor_plugin.odin`); do not merge the two.

  Extend these rather than adding a second voxel store, fracture path, script VM or mod loader.
- `tools/edserver` (editor document server, stdio), `tools/voidmcp` (MCP server), `studio/` (Tauri editor).
- Level tab ([docs/LEVEL-TOOLS.md](docs/LEVEL-TOOLS.md)): pieces, terrain brushes and typed layouts in the editor
  (`editor_level.odin`, `editor_terrain.odin`, `editor_layout.odin`), the same level in a running game
  (`scene_level.odin`). Saved undo history: `editor_history.odin`.
- People and materials: `tools/makehuman-people.sh` builds the CC0 people ([docs/MAKEHUMAN.md](docs/MAKEHUMAN.md)),
  `examples/art_lab` shows them with parallax materials. Painted height maps: `heightmap3d.odin`.
- Entities: `Ent_World` (`entity.odin` on the sparse-set ECS `ecs.odin`) is the one entity model for 2D and 3D
  games; scenes spawn into it ([docs/ENTITIES.md](docs/ENTITIES.md)). Large worlds put their hot components in
  archetype tables of the same `Ecs_World` (`ecs_archetype.odin`).
- Crash / bug reports: `src/core/report.odin` (`voidengine-report-*.txt` on a crash, `--dump-report`,
  `VOIDENGINE_REPORT=1`); every template and starter calls `report_start` first in `main`.
- Playtest checkpoints (docs/AI-PLAYTEST-PARTNER.md section 9): `state_snapshot.odin` (plain state by type, both
  physics worlds), `playtest_rec.odin` (rings and clips), `playtest_run.odin` (record a game's step, checkpoint,
  restore, replay), `playtest_trace.odin` (events with on-screen / within-earshot flags). Extend these rather than
  adding a second recorder, trace or state writer.
- `tests/`: `make test`. `docs/`: design docs (ENTITIES, SCALE, GAME-READY, EDITOR-PROTOCOL, EDITOR-ROADMAP, RENDERING-LOOK, RENDERING-ROADMAP,
  GENRES, TOOLCHAIN, CINEMATICS, AUTO-QUALITY, PROBE-GI, UI-KIT, ABILITIES, TWEEN, TEXT, SPLIT-SCREEN, RHYTHM,
  ADAPTIVE-MUSIC, AUDIO-3D, TOUCH, VIDEO, SHOOTER, RAGDOLL, BLEND-SHAPES,
  PHYSICS3D, VEHICLES, PHYSICS2D, FLIGHT, PROCGEN, HEX-ISO, ENVIRONMENT, ONLINE, OPEN-WORLD, LEVEL-TOOLS, MAKEHUMAN).

## Driving the engine as an agent
Use the MCP server ([docs/ai/MCP.md](docs/ai/MCP.md)): `make voidmcp && ./voidmcp --root .` (Windows:
`bash tools/windows/build-voidmcp.sh`, then `./voidmcp.exe --root .`). Start with
`scene_summary`; `play` templar_valley to edit the running game; prove changes with `screenshot` + `image_check`,
`run_tests`, `replay_check` and `gate_check` before reporting success. Every edit you make is one undo step.

## Commands
```sh
make check            # odin check every package
make test             # engine tests
make templar_valley && ./templar_valley --fixture all   # 8 headless routes must PASS
make samples          # genre samples, two seeds each
make studio-check     # studio TypeScript + lint (after npm ci in studio/)
make editor-check     # every make new kind opened, edited, undone, saved and reloaded as Studio does
python3 tools/gen_api_ref.py   # regenerate docs/ai/API.md after API changes
```

## Rules
- Keep the public API backward compatible; see CONVENTIONS.md.
- Never commit secrets or third-party binaries; API keys come from environment variables only. (The bundled
  font in `src/core/fonts/` is an OFL-licensed subset with its licence next to it; keep the two together.)
- Text drawn to the screen is UTF-8; draw it through `ui_text_scaled` / `ui_font_text` so it gets the fallback
  chain (docs/TEXT.md). New player-facing strings of the shared menus go into `game_text.odin` for every language.
- GPU windows open real windows: do not run games or `--help` in automation unless the environment allows windows.
- Audio in automation: route it to a null sink and never to speakers; the `--seed` checks need no device (the
  audio stream runs on a virtual clock).
