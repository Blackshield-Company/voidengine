# Changelog

## Unreleased — tester build

This is an outside-developer tester build, not a new release tag. Begin with [QUICKSTART](docs/QUICKSTART.md), use
[TESTING](TESTING.md) for the test matrix and bug-report template, and check [KNOWN-GAPS](docs/KNOWN-GAPS.md) for
current limitations.

### What the engine offers

- Odin + SDL2 with deterministic fixed-step simulation, seeded replays, action-mapped keyboard/mouse/gamepad input,
  generated and file-based audio, save slots and per-game settings.
- A 2D renderer and a realistic OpenGL 3.3 3D renderer with PBR, shadows, sky, fog, exposure and named look presets;
  Vulkan backend work continues.
- External game creation with `make new`: base 2D/3D/tutorial games, twenty 2D genre starters and twenty-one 3D
  genre starters, all importable through the `voidengine` collection.
- Three packaged vertical slices (Dusk Chapel, Ashen Keep and Neon Relay), a large engine test suite, seeded sample
  invariants, hot reload, Linux/Windows packaging and Studio scene editing.
- Title/Pause/Settings/Controls menus across the templates and genre starters, with persistent volume/fullscreen
  settings and gameplay/menu rebinding. Headless sample and autopilot routes remain menu-free.

### Vulkan port, milestone 1 (device and frame)

[VULKAN-PORT](docs/VULKAN-PORT.md#m1-as-built) has the details.

- The Vulkan renderer runs on a Vulkan 1.3 base: dynamic rendering, synchronization2, a timeline semaphore per
  frame, cached samplers, a per-frame uniform ring. `vk3d_init` returns nil on a device that lacks a required
  feature. The void3d Vulkan path went from 30 validation errors to none.
- gl3d programs run on Vulkan through `vk3d_program`: ported, compiled to SPIR-V into a cache keyed by the source,
  uniforms and textures set by name. Needs `glslc` on a development machine; a shipped game carries the SPIR-V.
- First shared frame: `templar_valley --empty-frame PATH --backend gl|vk` draws the sky and the composite on
  either backend. The two agree within 1/255 (`make vk-parity`).
- Validation layers: on in debug builds when installed, `VE_VK_VALIDATION=1` forces them.

### Level tab: block out and sculpt levels in Studio

[LEVEL-TOOLS](docs/LEVEL-TOOLS.md) has the details, with a table of what a level does in each starter.

- Studio has a **Level** tab beside Scene: draw boxes, walls, floors, ramps and stairs to size on a grid, move and resize
  them, build on top of them, and raise, lower, smooth or flatten terrain with a brush. Commands of a project's plugins
  show up there too.
- "Start blocking" reads a typed request ("two rooms 10x12 joined by a corridor, with stairs up to a platform and 4
  crates") and shows the layout as a preview to apply or discard. It is a phrase reader in the engine: no language model.
- Components `blockout` and `terrain`; protocol ops `apply_batch` (several commands as one undo step, all or nothing),
  `level_stage` and `terrain_stroke` ([EDITOR-PROTOCOL](docs/EDITOR-PROTOCOL.md)).
- Games build the level at start-up: `ve.scene_level_load_args` reads the pieces and terrain of the scene file (`--scene`),
  `ve.scene_level_collide` makes them solid and `ve.scene_level_draw` draws them. The `3d` template and all nineteen 3D
  samples do; a scene without such pieces plays as before. A running game does not pick up edits: restart it.
- The Level Builder's "2 m" box is 2 m; it was 1.6 m.

### Undo survives closing the editor

- Undo and redo come back when a project is opened again, with the labels and the issuer of every step
  ([EDITOR-PROTOCOL](docs/EDITOR-PROTOCOL.md#undo-history)). `save` keeps the history in `.voidengine/history/`, which
  git ignores in new and in older projects. A scene or prefab changed outside the editor opens without the old steps,
  and so does a damaged history file; the scene itself always opens as its file says.
- `Ed_Editor.issuer` and `Ed_Entry.issuer`: the command layer records who made each step (`ed_undo_issuer`,
  `ed_redo_issuer`); before, only edserver did.

### Import settings of assets

- An asset of a scene can carry import settings: typed values like a node's properties (`Ed_Asset.settings`, the edit
  `Asset_Prop`, on the wire `asset_prop`). They are undoable, saved with the scene and kept in the undo history. Such a
  scene has version 3; a scene without settings is written as before, and older undo history files still open.
- A plugin manifest describes the settings of its importer (`asset_types[].settings`: type, default, range, choices).
  The protocol ops `asset_settings` and `asset_set` list them for an asset and change one, checked.
- Reimport on change: `asset_import` runs the importer as one undo step and remembers the file, `asset_sources` tells
  which files or settings changed since, `asset_reimport` imports one again with the same settings. A missing, half-written or damaged
  file is reported and refused, and the document keeps the last good import. Files outside the project are refused, also
  through links and glTF references. The studio does not use these ops yet.
- The example plugin `templar_tools` has an import setting (`scale`) and updates its nodes on a reimport.

### Fixed: creating a node with the id of a deleted one

- `create_node` and `asset_add` that name the id of a deleted node or asset are refused. They used to write over its
  name, parent and transform, so undo brought back the wrong node and the saved undo history was dropped on reopening.

### Several nodes in one undo step

- `ve.ed_set_transforms` and the protocol op `set_transforms` move, turn or scale a multiple selection as one undo step,
  and a whole drag with one `merge_key` stays one step. The studio does not use it yet.
- `ve.ed_transform_about` and the protocol op `transform_about` turn and scale a selection around a shared point (given,
  or the middle of the nodes), below turned and scaled parents too, as one step.

### Fixed: unusual and damaged model files

- glTF animations: a channel with one key no longer crashes, a file whose accessors point past its buffer is refused
  (it read outside the buffer), cubic-spline channels use their keys instead of their tangents, `STEP` channels hold
  (`R3D_Gltf_Anim_Channel.step`), and rotations blend the short way round.
- glTF and OBJ meshes without normals: faces that look down get the right normal, and faces without area no longer
  put NaN into the mesh.
- glTF: normals stay square to their faces under a node with uneven scale (or shear from its parents); they leaned with
  the stretch, which lit such models wrongly. One scale on all axes gives the same normals as before.
- OBJ: relative (negative) indices work, and files with more than a million of an attribute keep their corners apart.

### Fixed: saved controls and settings

- `input_action_capture` with `replace = false` on an action whose four slots are taken returns the new
  `Input_Capture_Result.Full` and changes nothing. It said `Bound`, bound nothing and took the key from the other action.
- A key SDL has no name for (media and vendor keys) is saved as `KEY_<number>`. It was written as a word that could not
  be read back, which cost the player every saved binding.
- `ve.input_players_save` writes each file beside the old one and renames it, so an interrupted write keeps the old
  bindings.
- `nan` in `settings.cfg` or as an axis scale is refused; it used to pass the range check.

### Fixed: damaged campaign saves and navigation meshes

- `ve.campaign_load` reads the whole save before it changes the campaign. A damaged save left it half loaded, and a
  route over nodes that no road joins crashed on a later day; both are refused now.
- `ve.nav_mesh_load` refuses files whose sizes or link ranges overflow (they crashed the loader or a later path search).

### Fixed: lockstep messages with impossible turns

- A `Turn` or `Log` message naming a turn far in the future made the peer allocate up to it, and a negative one crashed
  it. Peer and host now refuse turn numbers that no honest sender writes (`ve.LOCKSTEP_MAX_AHEAD`), hashes of turns that
  are not bundled yet, and desync reports about players who are not in the game.

### Fixed: lobby server with many players

- The lobby list holds as many lobbies as fit in one message. With about 25 open lobbies (fewer with long names) it
  outgrew the message and nobody got a list at all.
- Player and lobby names are cut to 64 bytes and longer modes are refused (`ve.LOBBY_MAX_TEXT`); long names kept a
  lobby's members from hearing about each other.
- A player who opens or joins a lobby leaves the matchmaking queue. They could be matched into a second lobby.
- Client ids after the sixteenth go up in steps of 16, so a client's relay id is never another client's bound socket.
- The server forgets clients that disconnect; its table only grew.

### Fixed: asset packs with a false file count

- A `.vpak` (also a mod archive) whose header claims more files than its index holds is refused. It made the engine ask
  for up to 200 GB and stop.

### Fixed: damaged dialogue and squad battle saves

- `ve.dialogue_load` and `ve.squad_battle_load` check the whole save before they change anything: a refused save leaves
  the conversation or battle as it was. Damaged ones crashed them (a statement or tile that does not exist) or made
  them fill memory with empty lines.

### Fixed: JSON nested without end

- A JSON file or message made of thousands of open brackets ran the stack out and ended the program: a mod's
  `mod.json`, a scene, a line sent to a running game's editor link. The engine refuses text nested deeper than
  `ve.JSON_MAX_DEPTH` (200) before it parses it (`ve.json_depth_ok`, also in voidmcp).

### MakeHuman people

- `tools/makehuman-people.sh` builds six rigged, textured, clothed people (CC0) as `.glb` with MakeHuman's Blender
  add-on; `tools/blender/people.json` holds their bodies and clothes ([MAKEHUMAN](docs/MAKEHUMAN.md)). The files are
  built, not committed. `tools/person_check.py` checks a character file against the renderer's limits.
- `examples/art_lab`: a textured courtyard with a torch to judge materials, people and light in (`--shot`, `--bench`).
  A second lamp stands in front of the people, so faces read at night.

### Parallax on models

- Model materials take parallax from a height map (`R3D_Material.height_tex` and `parallax`, metres) or from their
  detail map, on GL and Vulkan. On at High and Epic; `GL3D_Pbr.parallax = 0` turns it off (`templar_valley
  --no-model-pom`). Alpha-cutout materials are left out.
- `r3d_surface_height_image` writes a generated surface's height map; `r3d_model_add_surface` takes `relief`.

### Fixed: black corners in close views

- Ambient occlusion turned doorways, necks and anything else within a few metres of the camera black: its circle is
  capped at 120 pixels, but the strength was still worked out for the full radius. Views where the cap is not reached
  are unchanged.

### Fixed: dots in soft shadow edges

- High and epic drew a dot pattern where a shadow's edge is soft, seen up close on faces and clothes: within 4 m of the
  camera the search for the shadow's caster looks again where it found none, and contact shadows take four rays instead
  of one.

### Brighter default daylight

- `neutral_day`, the default 3D look, is exposed at 1.45 instead of 1.1: shaded walls and faces were too dark. 3D games
  on this look get brighter; set `exposure = 1.1` on the look for the old picture. 2D games are unchanged.

### Templar Valley's horse

- The coat no longer shines like copper: the scan's own metal map calls it 72 % metal, so the sample sets it to none.

### Painted height maps

- A streamed world takes a 16-bit greyscale PNG as its ground, with its size and heights in metres, and an RGBA splat
  map for the ground layers (`heightmap` and `splat_res` in a `.vworld.json`; [OPEN-WORLD](docs/OPEN-WORLD.md)).
  `r3d_heightmap_load` and `r3d_heightfield_from_map` do the same for a single terrain. `world_lab --heightmap` shows a
  map, `tools/gen_heightmap.py` makes a demo one.

### Mixamo clips on MakeHuman people, and a retarget that respects both skeletons

- `R3D_RETARGET_MIXAMO_MAKEHUMAN` maps Mixamo's bones to MPFB's `game_engine` rig ([MIXAMO](docs/MIXAMO.md)).
- Fixed: `r3d_retarget_clip` copied each bone's turn relative to its parent, which is only right when both skeletons
  are built alike. On the King, Mixamo's hips went to a bone that does not carry his legs, and his feet stayed behind
  when his legs moved. Turns are now taken in model space.
- New arguments: `aim` lines up two different rest poses first (`R3D_RETARGET_MIXAMO_AIM`), `src_ref` and `dst_ref` give
  the pose to measure from when a file rests in another one (`r3d_model_bind_pose`). `templar_valley --mixamo` uses both.

### Fixed: sounds past the 24th

- `ve.Game_Sfx` holds as many sounds as a game adds. It held 24 and dropped the rest without a word, so they never
  played. `GAME_SFX_MAX` and the field `n` are gone (`len(sfx.defs)`); `game_sfx_destroy` is new and optional.

### Added for playtest checkpoints

- The last ten seconds of a game as one restorable, replayable clip ([AI-PLAYTEST-PARTNER](docs/AI-PLAYTEST-PARTNER.md),
  section 9): `state_snapshot.odin` (state by type, 3D and 2D physics worlds), `playtest_run.odin` (record, checkpoint,
  restore, replay with per-tick hashes) and `playtest_trace.odin` (events with on-screen and within-earshot flags) on
  the existing recorder. Clip files are version 2; version 1 files still load.
- The topdown starter records itself and checks a restore and replay in `--seed N`.
### Fixed for first-time users

- **Memory no longer grows every frame.** `engine_run` frees `context.temp_allocator` at the end of each frame. A
  game from `make new KIND=3d` grew about 7 MB a second on its title screen before (89 MB in 12 s); now it stays
  flat. A game that keeps temp-allocated data across frames sets `EngineConfig.keep_frame_temp`.
- **Dark bands on flat ground and walls** (half-resolution ambient occlusion, visible at 1920x1080 and 960x540 but
  not at 1280x720): the AO pass read the depth buffer exactly between four texels, so the texel it got changed
  every few rows. It now reads one texel's centre.
### Animated characters in the starters

- `character3d.odin`: `R3D_Character`, an animated figure on a capsule controller in two calls
  (`r3d_character_init`, `r3d_character_step`): idle / walk / run without foot skating, jump, strafe, ground IK, an
  upper-body hold and a hand reach for a weapon, a joint matrix for props, and posing by a ragdoll (`r3d_character_fall`).
- The `3d` template's hero, the `fps` / `fpsonline` fighters, everyone in `stealth` (crouch, takedown, torches,
  ragdolls) and the hero and raiders of `openworld` (sword strike, riding) are a skinned character instead of a box
  and capsules (Quaternius' King, CC0). `tools/new-game.sh` copies the model to `assets/character.glb`; its source and
  licence are in the new game's `ASSETS.md`. The template's `--shot FILE --at SECONDS` shoots the smoke route
  at that second.
- `r3d_character_hold` takes a time and a weight, so a held pose can also play a strike once, and keeps to its own
  animation layer.
- The `3d` template's HUD scales with the window height (reference 720p), as the genre starters' already did.
- The `stealth` hero carries a soft fill and rim light: readable in the dark yard.
- Characters stand still while the simulation is stopped (title, result screen) instead of running on the spot.
- `fps` online: the others are seen in the air when they jump or fall (a grounded bit in the snapshot).
- `fps`, `stealth` and `openworld` start from a package made with `--pack` and from any working directory.
- `tools/new-game.sh` checks for the character model before it creates anything.

### Vulkan port, milestone 2 so far (lit meshes)

[VULKAN-PORT](docs/VULKAN-PORT.md#m2-so-far-the-first-lit-meshes) has the details and what is still missing.

- Models draw on Vulkan with the same lit shader as OpenGL: `vk3d_model_upload`, `vk3d_pbr_draw_model`,
  `vk3d_world_draw_model`. Static and skinned primitives, materials, mipmapped textures, a depth buffer, and
  the sun's cascaded shadows.
- `templar_valley --mesh-frame PATH --backend gl|vk` is the second parity scene and `--skin-frame` the third
  (with a rigged, textured figure); `make vk-parity` runs all three. About 30 of 921600 pixels differ by more
  than 2/255 (silhouette and texture-filter rounding).
- Instanced draws: `vk3d_world_draw_model_instanced`.
- Image-based lighting: `vk3d_world_load_hdri`, `vk3d_world_set_hdri`; on GL, `gl3d_env_set_hdri` takes an image in memory.
- Local lights: `vk3d_world_light_add`, `vk3d_world_lights_clear`; compute programs through `vk3d_program_dispatch`.
- Shadows from local lights (`cast_shadows`): cube shadow maps for the nearest four.
- The physical sky (Hillaire LUTs) when the look asks for it.
- Terrain: `vk3d_terrain_init`, `vk3d_terrain_set_layers`, `vk3d_terrain_set_splat`, `vk3d_world_draw_terrain`;
  `--terrain-frame` is the fourth parity scene.
- Baked light volumes: `vk3d_world_set_sky_vis`, `vk3d_world_set_irradiance`.
- Reflection probes: baked (`vk3d_world_set_reflection_probe`) and live (`vk3d_world_live_probe_add`,
  `vk3d_world_live_probes_set_quality`).
- The probe grid: `vk3d_world_set_probe_grid`.
- Blend shapes on models; alpha-blended materials; far-cascade staggering (`world.stagger.on`); the depth pre-pass (`world.depth_prepass`).
- Descriptor sets are reused within a frame when draws share their inputs.
- GPU instance culling with indirect draws (`world.gpu_cull`, `vk3d_cull_*`, `vk3d_pbr_draw_culled`): frustum only.
- The world's draw queue keeps each draw's LOD and takes per-pass draws: `vk3d_world_prepare`, `vk3d_world_draw_main`,
  `vk3d_world_draw_caster`, `vk3d_world_cascade_due`, `vk3d_world_point_shadow_face`.
- `templar_valley --scene-frame NAME PATH --backend gl|vk` and `make vk-scenes`: the game's own frame on both backends.
  The three acceptance scenes differ in 0.1 to 0.3 % of their pixels (edges, texture filtering).
- Acceptance scenes: the remaining 0.1 to 0.25 % of pixels traced to the two drivers' rasterisers (grass and leaf
  edges, mostly through the shadow map); measurements in docs/VULKAN-PORT.md.
- Hemi-octahedral impostors on Vulkan: `vk3d_octimp_bake`, `vk3d_world_draw_octimp`, `vk3d_octimp_destroy` (the CPU
  half is shared: `r3d_octimp_atlases`). Pipelines can be triangle strips and instance-only (`VK3D_Pipeline_State.strip`,
  the `.Instances` vertex layout).
- The impostor bake on Vulkan: `vk3d_impostor_bake` (the CPU half is shared: `r3d_impostor_bounds`,
  `r3d_impostor_append`). `templar_valley --tree-impostors` bakes one for the stand-in trees too.
- Projected decals on Vulkan: `vk3d_world_decals_submit`, and `vk3d_world_draw_main(..., after_decals = true)` for
  what they must not touch (characters).
- Authored detail maps on Vulkan: `vk3d_pbr_detail_maps_init`.
- The shaders' noise hash is exact (`precise`) on GL 4.3+ and Vulkan, so weathering moss and other world-space noise
  fall in the same place on both backends and across drivers. On OpenGL this moves the finest noise detail slightly.
- Fixed: the Vulkan PBR path's default wind direction differed from OpenGL's.
- The streamed world on Vulkan (`vk3d_stream.odin`): `vk3d_stream_init`, `_sync`, `_queue`, `_set_kind`, `_kind_build`,
  `_forget`, `_destroy`; `vk3d_terrain_init_grid` and `vk3d_world_draw_terrain_cell` for cells drawn through one grid.
  `world_lab --stream-frame` draws it on either backend; `make vk-parity` compares them (63 pixels over 2/255).
- M3, first part: the post passes on Vulkan (`vk3d_post.odin`): auto exposure (`vk3d_world_exposure_reset` for cuts),
  bloom (the level chain and the threshold one), SSAO, contact shadows and FXAA, set by `vk3d_world_look_apply`.
  `templar_valley --frame-post` turns them on in the parity frames; `make vk-parity` compares those too.
- M3, second part: TAA on Vulkan (`vk3d_taa.odin`, on by the quality in `vk3d_world_look_apply`; `vk3d_world_taa_reset`
  for cuts) with motion vectors for moving models and swaying foliage (`vk3d_world_motion`, `vk3d_world_motion_foliage`).
  `templar_valley --frame-taa` moves the parity frames; `make vk-parity` compares those too.
- M3, third part: the cinematic pass on Vulkan (`vk3d_cine.odin`, `vk3d_world_set_cinematic`): depth of field, motion
  blur, lens flare and chromatic aberration. `templar_valley --frame-cine`; `make vk-parity` compares it with TAA and
  every post pass on.
- M3, fourth part: upscaling on Vulkan (`vk3d_upscale.odin`, `vk3d_world_set_upscale`): Lanczos-2 with RCAS, and
  temporal upscaling in the TAA resolve. `templar_valley --frame-upscale spatial|temporal`, compared by `make vk-parity`.
- `templar_valley --scene-post`: the valley scenes with TAA and the post passes on; `make vk-scenes` compares those too.
- M4, first part: storage images in Vulkan compute programs (`vk3d_program_image`) and the depth pyramid
  (`vk3d_hiz.odin`, `world.hiz.enabled`): the GPU cull drops instances hidden behind last frame's depth.
- M4, second part: meshlets in the Vulkan GPU cull (`vk3d_model_build_meshlets`, `vk3d_model_attach_cluster_lod`,
  `world.cull.meshlets`), drawn with a count the GPU wrote. The device feature drawIndirectFirstInstance is now required.
- M4, third part: froxel volumetric fog on Vulkan (`vk3d_froxel.odin`), on when the look has `vol_density`.
- M4, fourth part: volumetric clouds and their shadows on Vulkan (`vk3d_clouds.odin`), on when the look has
  `cloud_coverage`. `vk3d_image_upload` builds mips for 3D images too.
- M4, fifth part: screen-space reflections and GI on Vulkan (`vk3d_ssgi.odin`), at high and epic quality with TAA.
- Fixed: Vulkan kept static geometry in system memory and read it over the bus every frame. It is in video memory now
  (`vk3d_static_buffer`), about 0.9 ms a frame less on the valley scenes. `make bench-valley` compares the backends.
- M5: bounce light traced each frame on Vulkan, in a probe grid that follows the camera (`World.ddgi.on`, off by default;
  `--rt-gi`, and `--rt-gi-check` against the CPU tracer in templar_valley). `vk3d_ddgi_read` reads the grid back.
- M5: ray-traced reflections on Vulkan where the screen-space ones miss (`Renderer.rt_reflections`, off by default;
  `--rt-reflections` and `--wet` in templar_valley).
- M5: ray-traced sun shadows on Vulkan for solid, terrain and posed casters (`Renderer.rt_shadows`, off by default;
  `--rt-shadows` in templar_valley). Leaves and plants keep the shadow maps. Posed structures are refitted, not rebuilt.
- M5, first part: acceleration structures for ray queries on Vulkan (`vk3d_rt.odin`, `World.rt.on`): solid, cut-out and
  wind-blown meshes at rest, terrain, and skinned and morphed meshes as posed. `--rt-check` in templar_valley traces a camera ray per pixel against the depth.
- Vulkan's lit pass skips depth writes the pre-pass already made: 4 to 7% off the GPU frame on the valley scenes, same
  pictures. Vulkan is now faster than GL on all of them.
- `vk3d_gputime.odin`: GPU time per pass on Vulkan (`World.gputime.on`; `--scene-bench N --gpu-time` in templar_valley).
- Fixed: volumetric clouds differed slightly from run to run (OpenGL too): the march read mipmapped textures in
  divergent flow, where the mip level is undefined. It now passes its own gradients; clouds change by up to 8/255.
- Fixed: `vk3d_world_look_apply` ignored the quality tier for shadow filtering, fog, clouds, reflections and GI; both
  backends now use `r3d_look_env`.

### Added in the handoff pass (editor and graphics defaults)

Start at [HANDOFF](docs/HANDOFF.md): building, `make new` with every kind, the editor workflow, which starter per
genre, testing, packaging and the gaps that matter.

- **Editor components** ([EDITOR-PROTOCOL](docs/EDITOR-PROTOCOL.md#components-and-project-kinds)):
  `src/core/editor_components.odin` has typed schemas for 42 engine systems in 15 categories (game flow, gameplay
  kit, AI and navigation, 2D / 3D bodies and joints, vehicles and flight, characters, animation and cinematics,
  cameras, time of day, weather, sky, lights, procgen, render settings, instancing, crowds, formations, net
  sessions and lobbies, world streaming, cells and water, voxels, destruction, mods and scripts, sound, sprites and
  tilemaps). A component is properties on a node (`@id` marker plus `id.field`), so undo, merge keys, save / load
  and prefabs work unchanged. Protocol ops `components`, `component_add` (target 0 places a node),
  `component_set` (type, range and choice checked), `component_remove`, `kinds` and `kind_scene`.
- **Every kind opens in the editor:** `templates/scenes/<kind>.vscene.json` for all 44 kinds (`make kind-scenes`),
  copied by `tools/new-game.sh` to `scenes/main.vscene.json`; the starters' Makefiles have `make edserver`.
  `make editor-check` (run by `templates-check`) makes every kind, opens it as Studio does, places / edits / undoes
  / redoes a node of every component, checks refusals, saves and reloads.
- **Studio:** component boxes in the Inspector (add by category, remove, scrub as one undo step), Edit > Place
  component node, File > New project listing every kind (created with `tools/new-game.sh` and opened), a Render tab
  over the scene's Render and Environment nodes, game folders as projects (Play runs `make build` and the game,
  hot reload watches the game sources, Engine frame renders one frame offscreen), `--panel
  inspector|render|new_project`, and `tools/studio-web.py`, which serves Studio to a browser (headless captures
  with chromium) with the same commands over HTTP on 127.0.0.1.
- **Graphics on by default** (`src/core/render_settings.odin`): `Render_Settings` reads the scene's render, sky,
  time-of-day and weather components (schema defaults without a scene; `--gi`, `--refl`, `--quality`, `--scene`
  override). The look fields multiply the game's own look, so an unedited scene renders as before. `Scene_Gfx`
  runs probe GI over the static level (or `world_gi` over streamed cells), a live reflection probe and the
  auto-quality governor (High to start, Performance to Ultra, Ultra on the epic path with `cinematic`). Shots
  hold the start tier. It is wired into every 3D starter and the `3d` template; tactics3d keeps its own GI module
  with defaults from the settings, horde and city drive Scene_Gfx from their existing governor, and starlane runs
  the look and governor only (GI off in open space).
- **Vulkan:** no change. Instanced mesh batches and GPU culling need the model and compute milestones first
  ([KNOWN-GAPS](docs/KNOWN-GAPS.md#editor-components-and-render-settings-handoff-pass)).
- 8 new engine tests (795 -> 803): tests/test_editor_components.odin (kinds equal the Makefile, schemas valid,
  committed kind scenes current, every component round trip, groups and refusals) and
  tests/test_render_settings.odin (defaults leave every look unchanged, a kind scene edited and read back, the
  command-line overrides, the static probe grid cap and bake).

### Added in genre Phase 9 (frontier: voxels, destruction, mods)

- **Voxel worlds** ([VOXELS](docs/VOXELS.md)):
  - `voxel.odin`: 16^3 chunks with a palette and 0-8 bits per voxel (a chunk of one block stores nothing); columns
    streamed through the Streamer from a generator on its workers; greedy meshing with corner AO on the job pool,
    nearest first; `vox_set` / `vox_fill_box` / `vox_fill_sphere` mark only the touched chunk (and a neighbour when
    the shared face changes); `vox_raycast`; a triangle source for the collision world (KCC, bodies, rays);
    `vox_world_save` / `_load` of every edited chunk, edited chunks kept while streamed out.
  - `gl3d_voxel.odin`: a GL3D_Model per chunk on the PBR path, block kinds as shared PBR materials (with generated
    textures), re-upload on a new mesh version.
- **Destruction** ([DESTRUCTION](docs/DESTRUCTION.md)): `fracture3d.odin` with Voronoi and plane-cut pre-fracture of
  boxes into rigid3d hulls, health from volume, a support graph with anchored base pieces, `frac_damage` breaking
  pieces loose as hull bodies, runtime Voronoi splits of loose pieces, a debris pool with a budget and a lifetime
  (evict the oldest, expire, reuse body and hull slots), slivers under `min_thickness` crumbling to dust, events for
  effects. rigid3d: a hull corner deeper than the hull's inner radius still counts against a world triangle while the
  hull's centre is in front of it (thin pieces falling fast no longer drop through a floor).
- **Scripts and mods** ([MODDING](docs/MODDING.md)):
  - `script.odin`: our own language (let, fn, on handlers, if / elif / else, while, break, continue, return; nil,
    booleans, numbers, strings; `$name` game variables) compiled to bytecode with host functions bound at compile
    time. The VM has instruction and string-memory budgets per tick and stack and call-depth caps; every fault stops
    only its call, with `file:line`, and a VM faults after `max_errors`.
  - `mod.odin`: mods as folders or `.vpak` archives with `mod.json` (id, version, depends with minimum versions,
    after / before, priority, data, scripts); discovery, switches kept in a config file, load order with missing
    dependencies, duplicates and cycles reported; `mod_data` JSON merge patches with conflicts reported;
    `Mod_Runtime` with say / log / emit / timer / every / cancel / time, the game's functions and variables
    (read-only ones too), and reload on file change. `asset_pack_open` / `_read_file` / `_close` read one archive
    without mounting it.
- **Starters** (3D), each with Title / Pause / Settings / Controls, a result screen, `--seed` (good pilot wins, bad
  pilot loses, rerun identical, the scripted input check) and `--shot` with `--menu` / `--result`:
  - `--kind voxel` (examples/beacon_isle, "Beacon Isle"): dig, place, a hotbar, day-night and the night cold, lamps,
    light the beacon at height 30; magma burns. The check also saves the island to a temp folder and loads it back,
    and streams edits out and back. `--view edit`.
  - `--kind arena` (examples/wreckyard, "Wreckyard"): four cars on the raycast vehicle among breakable walls and
    pillars; rams, debris, chips, dust, sparks, soot decals, smoke; last car standing. The break check knocks out a
    wall's base twice for the same pieces. `--view fracture`.
  - `--kind modkit` (examples/modkit, "Wisp Keep"): a wave game whose data and rules mods change, with the example
    mod `mods/ember_rules` (a data patch and a scripted rule), a mods panel, reload while playing; `--mods DIR`,
    `--no-mods`, `--view mods`. new-game.sh copies a starter's `mods/` folder.
- 19 new engine tests (776 -> 795): tests/test_voxel.odin, test_fracture3d.odin, test_script.odin, test_mod.odin.
  Starter-menu tests 58 -> 69: test_beacon_isle, test_wreckyard, test_modkit.

### Added in genre Phase 8 (open worlds)

- **World streaming** ([OPEN-WORLD](docs/OPEN-WORLD.md)):
  - `world_stream.odin`: `World_Desc` in code or a `.vworld.json` (seed, cells, height function with ridges and
    an island falloff, prop kinds, points of interest flattened into the ground, radii, a budget); cells generated
    on the Streamer's workers nearest first, integrated a few a frame (edit log replayed, terrain chunk grid,
    collision tile), unloaded past the radius or over the budget; the floating origin moves cells, props and
    tiles; per-cell edits (place, remove, height brushes) kept while a cell is away, `world_stream_save` /
    `_load`, `world_stream_cell_hash`.
  - `gl3d_world.odin`: every cell on one terrain grid with its own height and splat textures, chunk LOD and
    culling, props full near and as baked impostors far, instanced; shadows; `gl3d_world_forget` for a new round.
  - `ui_world_map.odin`: the cells by LOD ring, the radii and the budget.
- **Water** (`water3d.odin`, `gl3d_water.odin`): an ocean of up to four sine waves, lakes, rivers with a current,
  an exact height query in world-true phases that survive rebases; buoyancy columns on rigid bodies, a boat
  (propeller, rudder, keel), swimming on the KCC; the GL water (refraction, Beer-Lambert depth tint, foam,
  Fresnel over the env light) and an underwater pass.
- **Probe GI over streamed cells** (`world_gi.odin`): a probe grid that follows the camera, traced against the
  loaded cells under it; a cell that streams in, out or changes relights only its probes; a sun or sky-ambient
  change relights the whole grid; a rebase moves the grid without relighting; `World_Refl`, two live reflection
  probes that leapfrog the camera and crossfade.
- **Crafting** (`craft.odin`): recipes over the Inventory, an optional station, all or nothing.
- **Trading** (`trade.odin`): a market over the Inventory, prices from the stock, ask / bid with a spread, buy and
  sell against credits and a hold, restock, save.
- **Flight**: `fly_space_steer` (assisted 6DOF controls toward a direction, velocity and up, for AI pilots and
  docking computers), `Fly_Dock_Port` / `fly_dock_check`.
- **Starters** (3D):
  - `--kind openworld` (examples/wilds, "Emberwild"): a hero who swims and rides across a streamed island,
    raiders on three beacon hills, a quest log.
  - `--kind survival` (examples/castaway, "Castaway"): gather from the island's props, craft, place a shelter
    and a fire, hunger and cold through nights and weather, three nights to win; the island saved at dawn.
  - `--kind space` (examples/starlane, "Starlane"): a hauler between three stations 300,000 km out, a cruise
    drive, docking by hand or by computer, three markets; pay off the ship.
  - `--kind extraction` (examples/ashfall, "Ashfall"): loot crates that are stream props, husks, two lift pads,
    a storm timer, a stash kept between raids and runs.

  Each has Title / Pause / Settings / Controls, a result screen, `--seed` (good pilot wins, bad pilot loses,
  rerun identical, the scripted input check; Castaway's island save / reload and Ashfall's stash checks) and
  `--shot` with `--menu` / `--result`.
- examples/world_lab: the 23 km trip check, `--bench`, `--gi-bench` and `--shot --view
  streaming|ground|water|underwater|gi` (compiled by `make check`, run by `make samples`).
- Fixes: streamed collision no longer depends on the order cells loaded in (`r3d_world_add_heightfield` keeps
  tiles sorted); `gl3d_world_draw_shadow` rebinds the PBR shadow program after the terrain pass.
- 14 new engine tests (762 -> 776): tests/test_world_stream.odin, test_water3d.odin, test_world_gi.odin,
  test_craft.odin, test_trade.odin, the docking test in test_flight3d.odin. Starter-menu tests 43 -> 58:
  test_wilds, test_castaway, test_starlane, test_ashfall.

### Added in genre Phase 7 (online)

- **Client-server netcode** ([ONLINE](docs/ONLINE.md)):
  - `net_secure.odin`: X25519 handshake to a pinned server key, HKDF-SHA256 session keys, connect tokens
    (`net_token_issue` / `_verify`), ChaCha20-Poly1305 on every packet with a 64-packet replay window; rejected
    packets counted. Debug builds of the pinned compiler use the 128-bit ChaCha20 path (the 256-bit one is
    wrong there past 48 bytes).
  - `net_udp.odin`: secure connect, a simulated link per host (`net_udp_simulate`: latency, jitter, loss), the
    relay (`relay_on`, `net_udp_connect_relayed[_secure]`), hole punching (`net_udp_punch`), simulated cone /
    symmetric NATs, `net_udp_stats`, `net_udp_flush`; `net_udp_close` leaves the host reusable.
  - `net_snapshot.odin`: the snapshot ring, `Net_Snap_Clock` (adaptive delay from lateness, never backwards),
    `net_snap_sample` with capped extrapolation, quantised entities.
  - `net_session.odin`: `Net_Cs_Server` / `Net_Cs_Client` (slots, input queues, snapshots with own state and
    extras, reliable game messages, reconcile, render time) and the network overlay; `Net_Smooth` and
    `Net_Input_Queue` in netcode.odin.
- **Lockstep** (`lockstep.odin`, `lockstep_overlay.odin`): host-bundled turns, input delay, late commands into the
  next open turn, per-turn hashes with a majority desync report, rejoin with the turn log and catch-up, the panel.
- **Lobby and platform** (`net_lobby.odin`, `platform_online.odin`): lobbies (create, list, join, leave, ready,
  start with match credentials, host migration), matchmaking by rating with a widening window, punch
  coordination, the relay, ping; `Online_Backend` with a local backend (achievements and scores saved) and Steam /
  EOS stubs that answer `.Unavailable`.
- **Starters**:
  - `--kind fpsonline`: fps_arena `--online`, a listen server and two sealed clients, prediction, interpolation,
    lag compensation; the online input check.
  - `--kind rtsonline`: rts_skirmish `--online`, the skirmish in lockstep over UDP, `--desync-at`.
  - `--kind moba` (examples/moba, "Ember Crossing"): 2v2, three lanes, towers, minion waves, abilities from JSON,
    AOI-filtered snapshots.
  - `--kind autobattler` (examples/autobattler, "Clockwork Brawl"): four players, shop rounds and battles that the
    clients replay from a seed and check by hash.
  - `--kind coop` (examples/coop, "Lantern Watch"): three players on one team against ten waves, downs and
    revives; `--couch` for a second local player.

  Each has Title / Pause / Settings / Controls, a result screen, `--seed` (good pilot wins, rerun identical, bad
  pilot loses, prediction exact after a quiet phase, the scripted input check), `--sweep`, `--bench` (RTT x loss)
  and `--shot` with `--net-stats`.
- examples/net_lab: the lobby flow check, `--bench` (loopback round trips), the lobby screen shot (compiled by
  `make check`).
- Fix: fps_arena online read its tracer count in a loop bound (re-evaluated every iteration).
- 15 new engine tests (746 -> 761): tests/test_net_secure.odin, test_net_cs.odin, test_lockstep.odin,
  test_net_lobby.odin. Starter-menu tests 30 -> 43: test_moba, test_autobattler, test_coop.

### Added in genre Phase 6 (scale)

- **ECS** ([SCALE](docs/SCALE.md)): `ecs_archetype.odin`: table storage per component set inside the one
  `Ecs_World`, enabled with `ecs_init_tables` or `ecs_table_register`. Columns are 64-byte aligned, edges are
  cached and rows are removed by swap. `ecs_add` / `_get` / `_has` / `_remove` / `_query` / `_each2` / `_each3` /
  `_parallel_each` route by storage. Also: `ecs_chunks`, `ecs_chunk_column`, `ecs_parallel_chunks`, and a command
  buffer (`ecs_defer_create` / `_add` / `_remove` / `_destroy`, `ecs_flush`, `ecs_flush_all`) that works with
  zero-size tags.
- **Instancing at unit counts**:
  - `inst_set.odin`: per-frame items, CPU culling with the GPU cull's sphere test, distance LOD, pose LOD,
    counting-sort batches, `Inst_Stats` and an overlay.
  - `inst_anim.odin`: baked pose palettes for every clip, and the engine mannequin with idle, walk, run, attack
    and die clips and two LODs.
  - `gl3d_inst.odin`: palette texture buffers, the `Inst_Ext` ring (tint and palette row), `u_instanced = 2`, and
    shadow casters on the same path.
- **Crowd scale**:
  - `spatial_grid.odin`: a counting-sort grid with index-ordered queries, nearest, spans and an optional sort.
  - `crowd.odin` grid path: nearest-k avoidance, a parallel velocity choice equal to serial, grid separation,
    `parked_yield` and `no_grid`.
  - `formation.odin`: line, column, wedge, box and blob slots. The assignment matches by rank sizes, runs a full
    2-opt up to 2,048 units and a windowed one above, and keeps units already in their slots.
  - `rts_skirmish`: group moves form a line or ranks; `--formations` shoots it.
- **Quality knobs** (`quality_scale.odin`, [AUTO-QUALITY](docs/AUTO-QUALITY.md)): per tier, the instance LOD
  distances, pose rate, shadow LODs, crowd rate (`Crowd_Pacer`) and neighbours, particles per emitter and heavy
  shadow cascades, under the governor's hysteresis.
- **Starters**:
  - `--kind towerdef` (examples/towerdef, "Ford of Ashes"): fifteen waves, four towers that find targets through
    the grid.
  - `--kind colony` (examples/colony, "Hollowmere"): five settlers through a year of the environment clock.
  - `--kind shmup --hell`: four seeded boss phases from spiral, fan, aimed and ring emitters into a pooled bullet
    store, grazes and a bomb gauge; `--hell-bench`.
  - `--kind horde` (examples/horde, "Lantern Tide"): hold until dawn against 420 instanced foes, quality Auto.
  - `--kind city` (examples/city, "Riverbend"): a river valley town with homes, workshops, markets, parks and
    commuters, quality Auto.

  Each has Title / Pause / Settings / Controls, a result screen, a scripted input check, `--sweep` and `--shot`.
- examples/scale_lab: debug views (units, instancing, crowd, formations, quality, archetypes) and `--bench`
  (compiled by `make check`).
- 17 new engine tests (729 -> 746): tests/test_ecs_archetype.odin, test_inst_scale.odin, test_crowd_scale.odin,
  test_quality_scale.odin. Starter-menu tests 10 -> 30: test_towerdef, test_colony, test_shmup_hell, test_horde,
  test_city.

### Added in genre Phase 5 (procgen and environment)

- **PCG** ([PROCGEN](docs/PROCGEN.md)): `rng.odin` gains sub-seeds and splitting (`rng_seed_derive`, `rng_sub`,
  `rng_seed_chunk`, `rng_split`, `rng_pick_weighted`, `rng_shuffle`); `pcg_level.odin`: BSP, cellular-automata
  caves and drunkard walks on the `Dungeon` grid, prefab stamps with markers, regions / connect / distances /
  farthest, a key-lock solver, Poisson-disk scatter, loot and spawn tables with depth windows and budgets,
  difficulty curves; `pcg_wfc.odin`: wave function collapse (tiled model, weights, edge labels, fixed cells and
  borders, trail backtracking, a restart budget, a contradiction report); `pcg_biome.odin`: biome maps from height,
  moisture and temperature noise into tilemaps and terrain heightfields.
- **ISO** ([HEX-ISO](docs/HEX-ISO.md)): `grid_hex.odin`: axial / cube hexes (pointy or flat, odd or even offsets),
  neighbours, distance, rotation, rounding, lines, rings, ranges, offset and pixel conversion with picking;
  `Hex_Grid` with A*, cost-limited reach, line of sight and field of view; `tilemap_iso.odin`: diamond and
  staggered projection, picking with heights, draw order, blocks, `tilemap_render_iso`; grid_tactics on hex maps
  (`tactics_map_make_hex`; square maps unchanged).
- **ENV** ([ENVIRONMENT](docs/ENVIRONMENT.md)): `env_time.odin`: `Env_Clock` with a calendar and seasons, sun and
  moon directions, sky curves, `env_look_apply` onto an `R3D_Look`, `env_ambient_2d`, stars; `env_weather.odin`: a
  seeded weather machine with season odds and blends, wetness and snow cover, rain hours, lightning, 2D and 3D
  precipitation, rain and wind beds on the Ambience bus, `Env_State`. Flight: `--daynight`, `--sky`, `--weather`.
- **Starters**: `--kind roguelike` becomes the roguelite Deepwell (five generated floors, stairs at the farthest
  cell, depth-scaled spawns, loot at Poisson spots, meta unlocks saved between runs, a run summary); new
  `--kind fourx` (examples/fourx, "Shardlands": three factions on a generated hex map, cities, units, sieges, fog;
  domination or score at turn 90) and `--kind farm` (examples/farm, "Brightacre": six crops through three
  seasons with weather; 6000 gold before winter). All with Title / Pause / Settings / Controls, a result screen, a
  scripted input check, `--sweep` and `--shot`. examples/pcg_lab: debug views and `--bench` (compiled by `make check`).
- 22 new engine tests (707 -> 729): tests/test_pcg.odin, test_grid_hex.odin, test_env.odin; starter-menu tests
  6 -> 10 (test_fourx.odin, test_farm.odin). The optional walking-sim starter is not done (KNOWN-GAPS).

### Added in genre Phase 4 (physics and vehicles)

- **P3D** ([PHYSICS3D](docs/PHYSICS3D.md)): `rigid3d_hull.odin`: convex hulls (built from points, mass properties,
  support mapping and contact clipping against boxes, spheres, capsules, hulls and the ground) and compound bodies;
  layers and masks, materials with combine rules, triggers with enter / stay / exit; `rigid3d_joint.odin`: hinge,
  slider, weld and ball joints between bodies with limits and motors; continuous collision (`ccd` swept against
  the world and bodies); `rigid3d_query.odin`: body ray casts, sphere casts and overlaps. The physics starter's
  gate-yard level, `--lab hulls|joints|trigger|ccd`, the `LAB` check.
- **VEH** ([VEHICLES](docs/VEHICLES.md)): `vehicle3d_sim.odin`: `R3D_Vehicle.model = .Sim` with an engine torque
  curve, soft limiter, engine braking, launch clutch, auto / manual gearbox with shift times, open / locked /
  limited-slip differentials (RWD / FWD / AWD), traction control, our tyre curve with combined slip on a friction
  ellipse and load sensitivity, load transfer, downforce, per-surface grip, `r3d_vehicle_predict_0_100`, setup
  files (`r3d_vehicle_setup_parse / load`). racer3d: the GT sim car (V on the title, `--car sim`), manual gears,
  telemetry, `--tyre-plot`, the `SIM` check. The arcade model is unchanged (`model` defaults to `.Arcade`).
- **P2D** ([PHYSICS2D](docs/PHYSICS2D.md)): `physics2d.odin`: a 2D rigid-body world (circles, boxes, convex
  polygons, static and one-way segments, colliders from a `Collision_Grid`; sequential impulses with warm starting,
  island sleeping; revolute, distance, rope, spring, weld and prismatic joints with limits and motors; sensors;
  ray casts, point and overlap queries; clone and hash).
- **FLY** ([FLIGHT](docs/FLIGHT.md)): `flight3d.odin`: lift and drag from the angle of attack with a stall blend,
  induced drag, flaps, stability derivatives, control surfaces on servos, thrust falling with speed, density by
  altitude, landing gear (spring-dampers, brakes, steering, crash points), `fly_trim`, `fly_stall_speed`, arcade
  assist, autopilot, 6DOF space mode with flight assist, floating origin, chase and cockpit cameras.
  `R3D_Camera` gets a trailing `roll` field (0 keeps the old view).
- **New starters** `--kind physpuzzle` (examples/physpuzzle, "Tumble Works": place planks, ramps, a bumper and a
  weight, press Go, three tries a level; `PHYSPUZZLE` check) and `--kind flight` (examples/flight, "Skyline
  Rings": a valley ring course and an orbit gate course; `FLIGHT` check); both with Title / Pause / Settings /
  Controls, a result screen, a scripted input check and `--shot` / `--menu` / `--result`.
- 33 new engine tests (674 -> 707): tests/test_rigid3d_hull.odin, test_vehicle_sim.odin, test_physics2d.odin,
  test_flight3d.odin. The optional golf mini starter and soulslike groundwork are not done (KNOWN-GAPS).

### Added in genre Phase 3 (characters and cinematics)

- **CSH** ([SHOOTER](docs/SHOOTER.md)): `shooter.odin` / `shooter_json.odin`: a weapons file (`format: "weapons"`,
  validated with places) and the `Weapon_Rig` (semi / auto / burst, spread with movement, air and bloom, recoil
  patterns, reload, aim down sights, switching, damage falloff, pickups, hitscan and projectile helpers);
  `shooter_view.odin` `Viewmodel` (sway, bob, kick, aim, reload, switch) and `gl3d_viewmodel.odin` (its own FOV
  pass, depth cleared); `cover3d.odin` (`R3D_Shoulder_Rig`, `r3d_cover_probe`, `R3D_Cover`: take, slide, peek,
  vault). The fps starter: rifle and pistol, shotgun and launcher pickups, ADS, recoil, the viewmodel, `WEAPONS`.
- **CIN** ([CINEMATICS](docs/CINEMATICS.md)): `cine_seq_tracks.odin`: rails at constant speed, dialogue lines
  (`r3d_seq_add_dialogue` from `.dlg` scripts, subtitles), clip and move-to tracks, camera blend in / out, the audio
  stream's clock (`r3d_seq_follow_clock / update_clock / cue_frame`), offline export to `.vev`
  (`r3d_seq_export`); the file format reads and writes them.
- **RAG** ([RAGDOLL](docs/RAGDOLL.md)): `ragdoll3d.odin`: angular joints (cone and twist, hinge), collision
  groups and disabled bodies in `rigid3d`, `R3D_Ragdoll` from bone definitions on a skeleton (activate with a
  velocity and a push, apply back to a pose, settled, joint error), a humanoid rig. Fixed on the way: joint
  projection runs after the world push-out; the fps and stealth box meshes had inward side faces.
- **FAC** ([BLEND-SHAPES](docs/BLEND-SHAPES.md)): `morph3d.odin`: glTF morph targets (position and normal deltas,
  names, default weights) and `weights` animation channels, weights on the pose, a by-name API, the CPU reference;
  GPU morphing before skinning in the PBR and shadow passes (a texture buffer on unit 26, 8 active targets);
  `face3d.odin`: visemes from text, lip-sync from voice samples, blinks, expressions, the face controller and a
  procedural head with eight shapes.
- **New starter** `--kind stealth` (examples/stealth_yard, "Lantern Yard"): third person on the shoulder rig,
  cover / peek / vault, four guards with sight, hearing and a behaviour tree, takedowns into ragdolls, a talking
  intro cutscene on the audio clock; `PATROL`, `INTRO`, `COVER`, `RAGDOLL`, `FACE` and a scripted input check;
  `--view intro|talk|cover|faces`, `--cutscene FILE.vev`.
- 29 new engine tests (645 -> 674): tests/test_shooter.odin, test_cine_tracks.odin, test_ragdoll3d.odin,
  test_face3d.odin. Spring bones are not done (KNOWN-GAPS).

### Added in genre Phase 2 (local play and feel)

- **SPL** ([SPLIT-SCREEN](docs/SPLIT-SCREEN.md)): pads by slot with hot-plug (`InputState.pads[]`, virtual pads for
  scripts); 2-4 local players (`input_players.odin`: a pad, the whole keyboard or one half each, join / leave,
  per-player bindings saved, per-player input views); split layouts (`split_view_rects`), one 3D view per
  rectangle (`gl3d_view_begin / end`), a shared 2D camera that frames every player, the join screen widget,
  auto quality across views. Settings rows Players and Split. racer3d: Local multiplayer from Title, 2-4 players
  with their own camera, HUD and rumble; `--players N`, `--join`; the `LOCAL` check.
- **RHY** ([RHYTHM](docs/RHYTHM.md)): `audio_stream.odin`, the engine's own mix in SDL_mixer's post-mix with a
  sample clock (virtual without a device) and sample-exact voices; `rhythm.odin`: JSON charts with tempo maps,
  song time from the audio clock with the audio offset, judgement windows, scoring and grades, tap-along latency
  calibration (audio and video offsets stored in settings), timestamped input. New starter `--kind rhythm`
  (examples/rhythm): four lanes, a generated song with a chart, combo, accuracy, results, Calibrate in Settings;
  the `RHYTHM` check (perfect, late 50 ms, early 90 ms, miss, calibrated 45 ms runs).
- **MUS** ([ADAPTIVE-MUSIC](docs/ADAPTIVE-MUSIC.md)): `adaptive_music.odin`: stems in layers by intensity,
  sections changed on the next beat / bar / section line to the sample, states picked by a parameter with
  hysteresis, quantised stingers that duck the music bus, generated stems and stingers, a debug overlay. topdown's
  music is now adaptive (calm, tense, fight by danger; a stinger on a completed quest); `--music-debug`; the
  `MUSIC` check.
- **AUD** ([AUDIO-3D](docs/AUDIO-3D.md)): `audio_3d.odin`: an `Audio_World` on the stream with distance curves,
  doppler, an occlusion raycast hook (gain and low-pass), reverb zones on a send bus (Room, Hall, Cave, Outdoor),
  voice stealing by priority then the quietest, snapshot mixes (the pause menu muffles), a limiter and a debug
  overlay; `audio_reverb_measure_rt60`. racer3d: looped engines pitched by speed with doppler, `--audio-debug`;
  fps arena: bot gunfire placed and occluded by cover, a hall with room corners, a hum. The `AUDIO3D` checks.
- **TCH** ([TOUCH](docs/TOUCH.md)): fingers from SDL touch events, gestures (tap, swipe, drag, pinch, long press),
  the mouse as a finger, `input_mouse_is_touch`, on-screen stick and buttons feeding the action map
  (`touch_controls_*`), rumble scaled by Settings (Rumble, Rumble strength), pad gyro / accelerometer. The puzzle
  plays by tap, swipe and drag (long press for a hint); topdown has on-screen controls and a Touch controls row;
  the fps arena rumbles on hits, racer3d on bumps. The `TOUCH` checks (the puzzle by synthetic fingers ends
  identical to the autopilot; topdown's stick, buttons and pause).
- Fixed: a pinch's second finger no longer swipes when it lifts; the default on-screen button arc stays on screen.
- **VID** ([VIDEO](docs/VIDEO.md)): `video.odin`: our own `.vev` container (header, frame index, a mono PCM
  track, a checksum) and lossless codec (key frames and byte-run deltas), an encoder from RGBA frames, and a
  player whose picture follows its sound on the audio stream's clock (pause, resume, seek, dropped frames
  counted, SDL texture upload). The rhythm starter plays a skippable intro video before the title (encoded at
  start from drawn frames; `--no-intro`, `--video FILE`, `--make-video FILE`, `--view intro`) and prints the
  `VIDEO` check. H.264 / VP9 / AV1 are not supported (KNOWN-GAPS).
- 36 new engine tests (609 -> 645): tests/test_split_screen.odin, test_rhythm.odin, test_adaptive_music.odin,
  test_audio_3d.odin, test_touch.odin, test_video.odin.

### Added in genre Phase 1 (game kit)

- **GUI** ([UI-KIT](docs/UI-KIT.md)): an inventory grid (`inventory_grid.odin`: `Item_Db`, `Inv_Grid` with stacks,
  max stacks, move / split / merge / swap, equip slots by kind, sort, sync with `Inventory`, save by id;
  `ui_inventory.odin`: keys / pad cursor with pick, half and cancel, mouse drag and drop with a right-button half,
  tooltips); a quest log (`quest.odin`: objectives with counters, named events such as `kill:slime`, optional
  objectives, complete / fail, tracking, save by id; `ui_quest.odin`: a journal with a list and a clipped,
  scrolling detail, and an on-HUD tracker); a minimap (`ui_minimap.odin`: world <-> map transform, north-up or
  heading-up, zoom, fit, rect or circle clip, tile grid, markers, player arrow, polylines, objectives pinned to
  the edge, a fog hook). kart_racer and rts_skirmish draw their minimaps with it (same pixels as before).
- **ABL** ([ABILITIES](docs/ABILITIES.md)): stats with modifiers in a defined order (flat, percent add, multiply,
  override, clamp), derived stats and resources with regeneration; effects with duration, ticks, stacking
  (refresh, stack with a max, independent), tags, dispel and source tracking; abilities with costs, cooldowns,
  a global cooldown, charges, cast time, targeting and `ability_can_use` with reasons. Data from JSON with errors
  that name their place, hot reload of tuning numbers; deterministic and saved by name.
- **A2D** ([TWEEN](docs/TWEEN.md)): 31 easing curves; tweens on f32 / vec2 / vec4 with delay, repeat, yoyo,
  callbacks, cancel (with snap), sequences with parallel steps and waits, a pool timescale; fixed step,
  deterministic, no allocation in steady state. `ui_cmds_fade` fades and moves a drawn panel.
- **TXT** ([TEXT](docs/TEXT.md)): UTF-8 decoding wherever text is drawn (U+FFFD for bad bytes), measuring and
  wrapping by codepoint, kerning, combining marks by precomposition; our own TrueType reader and rasterizer into
  the shared glyph atlas (now LRU) on the 2D path, gl3d_ui and vk3d_ui; a bundled Noto Sans subset (Latin-1,
  Latin Extended-A, Greek, Cyrillic; SIL OFL 1.1 in `src/core/fonts/OFL.txt`); the fallback chain primary TTF ->
  bundled -> HUD sans -> box. Game_Menu and Game_Result are translated (English, Russian, Greek, Czech) with an
  opt-in Language row and text sample in Settings (`settings.cfg` `language`); English looks as before.
- **topdown starter** (`--kind topdown`, "Cellar Key"): abilities from `data/abilities.json` (Mend, Battle cry,
  Ember) with an ability bar, resource bars and buff icons; a bag with Weapon and Charm slots (Tab) whose
  equipment becomes stat modifiers; draughts (R) and gel drops; two quests with a journal (L) and a tracker;
  damage numbers, squash / stretch, hit flashes, a walk bob and sliding menus (tweens); a Language row. `--seed N`
  adds a scripted input check (bag by keys and mouse, abilities with cost / cooldown / buff expiry, quest
  objectives, the journal, an F5 / F9 round trip). Shots: `--panel inventory|journal|text`, `--tween-at S`,
  `--lang en|ru|el|cs`, `--at hit`. Save version 2. `make new` copies a starter's `data/` folder.
- 28 new engine tests (581 -> 609): tests/test_text.odin, test_tween.odin, test_abilities.odin, test_ui_kit.odin.

### Added in genre Phase 0

- Six playable starters made from existing samples, each a full round (Title -> play -> win or lose -> result
  screen -> Play again or Title) with the shared menus, rebindable keyboard and pad controls, generated sound and a
  README section with controls and rule: `--kind fps` (examples/fps_arena, "Crossfire Yard", first person against
  three bots), `--kind racer3d` (examples/kart_racer, "Ridgeline Sprint", chase camera, 3 laps against five AI cars),
  `--kind rts` (examples/rts_skirmish, "Riverline Skirmish", command blue against the AI commander, fog of war),
  `--kind sports` (examples/futsal, "Boardside Five", control the active player), `--kind physics`
  (examples/physics3d, "Topple", launcher against rigid-body stacks) and `--kind shmup` (examples/shmup,
  "Starfall Run", five waves and a boss; now `package shmup`, deterministic, and shot without a window).
- `src/core/game_flow.odin`: `Game_Flow` (title, countdown, play, result, play again; counters), `Game_Result`
  (win / lose / draw screen with stat lines and Play again / Title / Quit on the rebindable menu actions) and
  `input_script_*` (scripted input frames through a game's action map). Tests: tests/test_game_flow.odin.
- Each of the six: `--seed N` runs the sample's AI invariants plus a scripted input check (win, Play again, loss,
  Title, run twice, same hash); `--shot FILE` with `--menu PAGE` or `--result win|lose|draw`; the old top-down
  debug pictures of the 3D samples stay as `--map FILE.bmp`. The five 3D ones moved into `SAMPLES3D` /
  `STARTERS3D`, the shmup into `SAMPLES2D` / `STARTERS2D`; `make templates-check` also shoots their title and
  result screens. `tools/new-game.sh` appends a sample's README.md (controls, rule) to the starter's README with
  the new name and title.
- Fixed in futsal, found by the scripted check: a hard high shot could clear the boards (netting above them in the
  collision world) and players could be pushed behind the end boards outside the goal mouth.
- docs/GENRES.md: the shared-systems table and cross-cutting gaps match the code again; Summary rows and a Genre
  Phase 0 section for the six starters.

### Added in the cinematics and auto quality pass

- Cinematic sequencer (`src/core/cine_seq.odin`, `cine_seq_json.odin`): camera keys on a centripetal Catmull-Rom
  spline with per-key easing, transform tracks, events and audio cues fired once in time order (across long steps
  and loop wraps), fades and a letterbox. Skip fires only `must_fire` events; there are also seek and pause, shot
  framing and move helpers, and `*.vseq.json` load and save with validation. [CINEMATICS](docs/CINEMATICS.md).
- Auto quality (`src/core/quality_auto.odin`): a frame-time governor over six tiers (look tier + render scale)
  using p95 over a rolling window, a cooldown, confirmations and anti-ping-pong. It pauses while hidden or after a
  hitch and keeps a reason for every step. `settings.cfg` gains `quality`, `quality_tier`, `quality_min`,
  `quality_max` and `target_fps`, older files read as Auto. `game_menu_enable_quality` adds an opt-in Quality row,
  and `gl3d_quality_apply` puts a tier on the GL renderer. [AUTO-QUALITY](docs/AUTO-QUALITY.md).
- tactics3d (and the `--kind tactics3d` starter) opens with a skippable intro (`scenes/intro.vseq.json`) and runs auto
  quality by default (Settings Quality row, F3 readout). `--intro-check`, and every `--seed` run, plays the intro
  through and skipped. `--shot F --intro SECONDS` and `--quality-readout` render offscreen frames. Picking and menus
  follow the render scale. `make new` copies a sample's `scenes/` folder.
- 15 new engine tests (`tests/test_cine_seq.odin`, `tests/test_quality_auto.odin`).

### Added in the probe GI pass

- Probe GI (`src/core/r3d_probegrid.odin`, `gl3d_probegrid.odin`):
  - a dynamic irradiance probe grid: L1 SH per channel and six-lobe distance moments for a Chebyshev
    visibility test
  - traced on the job workers against the bake BVH with the bounce-bake lighting (now with emissive materials
    and `r3d_bake_radiance_indirect`)
  - a multi-bounce full bake at load, then a budgeted incremental update (dirty, then near the camera, then a
    rotating slice) with hysteresis and deterministic hashed ray rotations
  - follow and resize; `env_probegrid` in the env shader (8 probes, or a filtered 3D texture on the cheap tiers)
  - [PROBE-GI](docs/PROBE-GI.md)
- Live reflection probes (`gl3d_refprobe_live_*`):
  - GPU capture time-sliced one face per due frame through the game's draw
  - the GGX prefilter, cached and shared with baked probes
  - four slots blended by influence, and the sky through openings and outside the boxes
  - `r3d_refprobe_schedule_next`, `r3d_refprobe_blend` and `r3d_refprobe_select`
- Tiers: `R3D_PROBE_TIER_SETTINGS` for the six auto-quality tiers, `r3d_probe_settings` for the look tiers, and
  `r3d_probegrid_apply_settings`. A runtime change resizes without a rebake (0.05 ms) and frees what the old tier
  used.
- tactics3d:
  - GI over the yard, and broken cover relights
  - a polished steel deck with a live probe
  - `--gi on|off`, `--refl on|off`, `--tier low|medium|high`, `--view deck`
  - `--bench N` (uncapped, no vsync) and `--tier-cycle N`
- 9 new engine tests (`tests/test_probegrid.odin`, plus two in `tests/test_refprobe.odin`) and an updated Env
  block layout test.

### Added in this menu/tester pass

- `Game_Menu` in `src/core/game_menu.odin`: a shared page stack, settings/controls persistence, gameplay and menu
  rebinding, page-name parsing and an update result that consumes open, close and release frames. New tests cover
  page contents, navigation, repeated fixed updates, capture/reset and file round trips.
- The 3D template now uses action-mapped menu navigation and supports
  `--shot FILE --menu title|pause|settings|controls`; bare `--menu` and `--controls` remain compatible. Its
  simulation no longer steps on a menu-closing frame.
- The 2D template and topdown starter now use the same shared menu flow, with full Title/Pause pages, live volume
  changes, gameplay and menu rebinding, binding-derived hints and named offscreen pages. Legacy menu flags remain
  compatible and seeded/smoke results are unchanged.
- `make starter-menu-test`: four integration tests import the actual 2D template and topdown starter, covering live
  mixer settings, keyboard/mouse/pad and menu rebinding, restart persistence, live hints and pinned pre-port
  headless hashes. The shared portable test temp-dir helper is reusable by that separate suite.
- Title/Pause/Settings/Controls menus, per-game saved settings and real action-map rebinding for twinstick, tactics,
  visual novel, card battle, topdown racer, metroidvania, puzzle, roguelike, fighter, tactics3d, crpg3d and
  campaign3d. Every one accepts named offscreen menu shots without changing ordinary seeded checks.
- A 29-image offscreen evidence set covering Title and Pause for those starters, topdown and the 3D template, plus
  the template's gameplay frame.
- Eight more inspected offscreen images cover Title / Pause / Settings / Controls for the 2D template and topdown.
- [TESTING](TESTING.md): first-pass commands, all 16 `KIND` values, menu/rebinding checks, Studio and Windows
  coverage, known limitations and a complete bug-report template.

### Recent engine and tooling changes

- Strict pinned-Odin checks before engine, generated-game, slice and package builds, with the found compiler, pin,
  release link and an explicit unsupported override (`04bc1b2`, `7cbb131`).
- `make new` and generated-game screenshots, plus template checks that exercise every starter kind (`07b5433`).
- Topdown title/pause/settings/controls, generated sound and music, rebindable menu navigation and named menu shots
  (`8197201`, `86bd3df`).
- Starter-specific titles, app IDs, data directories and correct relative/absolute engine paths (`5f8dc55`).
- Crash/bug reports with engine and compiler versions, OS, GPU, arguments and recent logs; issue forms and
  KNOWN-GAPS (`fc026bf`, `b130e12`).
- Portable test temporary directories and required Windows engine tests; a Wine reproduction path for the Windows
  test suite (`021f39c`).
- Studio's Tauri/gtk-rs dependency stack moved to the current compatible versions, with Rust 1.92 as the declared
  minimum (`068ed55`).
- Light2D edge clipping and high-intensity lighting, eight-way topdown melee boxes, and API-reference signature
  generation fixes (`881350d`, `f3a18e7`, `e5ae5ed`).
- Documentation for the sdl2-compat software-renderer caveat and for starter packaging boundaries (`e241bd3`,
  `7dc502d`).

### Added in this engine/tooling pass

- `make new NAME= KIND=` for all 16 kinds from outside the engine; `make templates-check` creates every kind that way
  and runs each game's own `check smoke shot` (`1e0a937`).
- Studio finds its own engine (`$VOIDENGINE`, the working folder or the executable's parents) before scanning
  `~/Projects`; release build (deb + rpm) checked (`9b8e3bb`).
- Windows CI: a native headless smoke of every genre sample and both new-game starters (`tools/windows/smoke.sh`,
  artifact `windows-smoke`) and a `windows-package` job that uploads Windows x64 zips of Neon Relay and a generated 2D
  game (artifact `windows-packages`) (`f60b2cd`).
- `tools/crash-sweep.sh`: every sample, kind and classic example headless on seeds 1-5 and 5 s in a real window loop
  on SDL's offscreen driver (`8509877`).
- Sound check: `VOIDENGINE_AUDIO_CHECK=1` makes any game decode every registered sound and music track offline and
  report peak / RMS dBFS, clipping, silence and files that failed to load; `tools/audio-check.sh` runs it over every
  kind, sample and slice and writes a levels table. `ve.Game_Sfx` (generated effects with variants, per-sound gaps,
  mixer, music). Shmup's missing wav files replaced by generated sounds (`b28399a`).
- Sound for the twelve genre starters that had none: generated effects for every main action and event and a music
  loop, in a separate `audio.odin` per starter (`6e28e72`); the Settings volume sliders drive it (`32e413d`).
- Campaign: every town is reachable from the start on safe roads (the generator caps danger along those routes), so
  seed 7 and others are no longer lost on the map (`4735135`).
- Menus: a page too long for the view shrinks to half its text size at most, then scrolls. The rows around the
  cursor are drawn with "↑ / ↓ n more" lines, so the selection is always in view, and a click on a "more" line moves
  into the hidden rows. The Controls page lists up to 120 gameplay actions (it cut them past 24); every existing
  game's Controls page keeps its layout.
- Campaign autopilot: plans two legs ahead by gold per day (contracts, marches, short hunts for raiders, or
  waiting for next week's postings), judges ambushes by trial fights of its own roster, keeps the wages due back
  when it buys food and hires with two weeks of costs in hand. No company of seeds 1-60 loses a hand to unpaid
  wages or desertion any more (53 deserters and 7 lost companies before). `campaign3d --sweep 1 60` checks
  this in `make samples`. The `--kind campaign` starter's seeded results change with it.
- Squad tactics: `Squad_Battle.opening_ap` (default unchanged) limits the opening side's first move, and the AI takes
  poorer shots after a long standoff so battles end; tactics3d AI-vs-AI is now even (first mover 48 / 100 seeds,
  was about 87 %) with no undecided battle in seeds 1-100 (`93c9ac7`).
- 2D polish (post2d grade and bloom, light2d, particles) for the roguelike, puzzle and fighter starters, which were
  the last 2D starters without it (`e94fb30`).

### Fixed after review

- Rebinding takes a key only from actions of its own context: binding a gameplay action to Up, Space or Enter no
  longer removes it from menu navigation (`0edd87d`).
- The genre starters' volume sliders were not connected to any sound (`32e413d`); `--shot` runs no longer create the
  player's data folder (`32e413d`).
- On-screen key hints in the starters follow rebinding (`ve.input_action_key_text`) instead of naming the default
  keys (`317f03f`).
- Studio: a second Ctrl+S on a scene saved once with a plain save no longer loses its path. The document server freed
  the current path while it still read it, so the title fell back to "untitled" and the next save was refused.
- Studio rebuilds a game project's document server (`make edserver`) when the engine's editor sources are newer:
  it now checks the engine the project builds from (`$VOIDENGINE`, else the Makefile's `VOIDENGINE ?=`), not only the
  project folder, which a game project has no editor sources in.
- `make templates-check` (part of the full gate) now runs `make starter-menu-test` first and also shoots the generated
  2D game's four menu pages; before, the starter menu tests ran only when called by hand.
- The tutorial and 3D templates' key hints and "No save yet" notice follow rebinding like the 2D template's; the
  tutorial's HUD no longer draws under an open menu.
- `Game_Menu_Result.click` (new field) tells a game when a menu press did something; the 2D template and topdown play
  their UI click on it, which the move to `Game_Menu` had dropped.
- Key hints call the Return key "Enter", as the docs do (SDL names it "Return"). A `Game_Menu` without an action map
  draws its Title hint with the default keys instead of crashing.

### Validation for this tester build

The full gate on the merged branch reports: clean package checks, **581 engine tests**, **8/8 Templar Valley
routes**, all 2D/3D samples (including the campaign autopilot sweep of seeds 1-60), all 22 kinds made with `make new`
(check, smoke and shot each), the **4 starter menu tests** (2D template and topdown, run by `make templates-check`),
all three vertical slices, 3D hot reload, FBX and Blender round trips, bake and plugin checks, Neon Relay Windows
packaging with Wine smoke, Studio type-check/lint, the sound check (46 games, 952 sounds) and a clean secret scan.
Studio's editor was also driven by hand in a nested desktop session: open a scene, edit a node, add a property, two
saves in a row, relaunch and reopen. Its Rust unit tests (`cargo test --lib edserver`) pass but are not part of the gate.
Offscreen Title/Pause/Settings/Controls renders were also exercised for every new starter (and the win / lose result screens of the six genre Phase 0 starters), and legacy 3D template
menu flags were checked. See TESTING for what still needs native hardware coverage.

### Known boundaries

This changelog does not mark the items in [KNOWN-GAPS](docs/KNOWN-GAPS.md) as complete. In particular, real Windows
GPU/driver validation remains a separate tester task; Wine and CI results are not native-Windows proof. Genre-depth
limitations, the campaign seeds whose map leaves the autopilot without a contract, hire or ambush and the documented
rendering/toolchain caveats remain visible rather than being hidden
behind the tester-build label.
