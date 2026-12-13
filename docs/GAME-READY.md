# Game-ready checklist

What a team needs to build and ship a game on Void Engine, and where the engine stands. "Game-ready" means:

1. A new game repo can be created from a template and consumes the engine from outside this repo.
2. A playable **3D vertical slice** runs from a packaged build: walk, fight one enemy, pick up an item, save/load,
   HUD, sound (Templar Valley style: chapel and meadow, templar_dusk realistic look per RENDERING-LOOK.md).
3. The same for **2D**.

Void Engine is a realistic, universal engine for any genre: the medieval look of Templar Valley and Dusk Chapel is
one look preset among several (docs/RENDERING-LOOK.md), not the engine's identity.

Status is from reading the code and running things on branch feat/engine-game-ready (from main 86268f2), not from
the README. **done** = usable by a game today with tests; **partial** = the pieces exist but a game would still
have to write or wire a real part itself; **missing** = nothing usable.

## Summary

| Status | Count |
|---|---|
| done | 62 |
| partial | 0 |
| missing | 0 |
| **total** | **62** |

Audit baseline (2026-12-11): `make check` clean, 443 tests, templar_valley `--fixture all` 8/8, `make samples`
(7 genre samples, 2 seeds each) OK. Void Mercs (a separate repo importing `../voidengine/src/core`) builds
against this branch unchanged (`odin build .` against a checkout of 86268f2).

### Vertical slices

| Slice | Status | Evidence |
|---|---|---|
| 3D: **Dusk Chapel** (`examples/dusk_chapel`, a sample in this repo) | done | Made with `tools/new-game.sh`, consumes the engine as the `voidengine` collection. Templar crosses a meadow at dusk (templar_dusk look: cascaded shadows, sky, fog, IBL, candle lights; Poly Haven ground layers packed at load; generated grass; Poly Haven firs, boulders, ferns), fights the chapel's guardian (`Foe_Brain`, `Attack_State`, `melee_arc_hits`, `Health`), takes the relic from the altar (once trigger into the `Inventory`), F5/F9 save slots, HUD (objective, health bars with damage trail, boss bar, notices), generated sound and music through mixer buses (positional swings and hits, music ducking). Chapel collision from its own geometry (`r3d_model_static_tris`). `make smoke`: an autopilot plays the whole slice headless (foe down at 5.4 s, relic at 19.6 s) and checks a mid-run save/load replay; `make package` builds an 82 MB tarball and reruns that smoke from the unpacked archive (cwd `/`). Gate runs `make check smoke package` in `examples/dusk_chapel`. Its fetched and generated assets stay out of git (gitignored): `make assets` fetches the Poly Haven CC0 files by sha256 from `assets.lock` (the largest, `fir_sapling_medium.bin`, is 74 MB, so it is never committed) and builds `church.glb` (9 MB) in Blender from `tools/gen_chapel.py`. Shots: `shots/game-ready/9-dusk-chapel-*.png` (rendered by the packaged build). |
| 2D: **Ashen Keep** (`examples/ashen_keep`, a sample in this repo) | done | Made with `tools/new-game.sh --kind 2d`, consumes the engine as the `voidengine` collection. A templar crosses a moonlit approach into a torch-lit keep (480x270 pixel view scaled 3x; sprites as pixel rows through `pixel_sprite_texture`, all art and audio made in code, no third-party files), fights the keep's guard (`Foe_Brain` on the x axis, `Attack_State`, `melee_rect2d` hit boxes with knockback, `Health`, respawn at the gate), climbs the dais stairs (slopes, one-way ledges) and takes the relic (once `Trigger2D` into the `Inventory`), F5/F9 save slots, HUD (objective, relic count, health bar with damage trail, boss bar, notices), generated footsteps, combat sounds and music through mixer buses. `make smoke`: an autopilot plays the slice headless (foe down at 7.2 s, relic at 11.2 s) and checks a mid-run save/load replay; `make package` builds a 236 KB tarball and reruns that smoke from the unpacked archive (cwd `/`). Gate runs `make check smoke package` in `examples/ashen_keep`. Shots: `shots/game-ready/10-ashen-keep-*.png` (rendered by the packaged build). |
| 2D sci-fi: **Neon Relay** (`examples/neon_relay`, a sample in this repo) | done | The same definition in the engine's neon look, to show range: made with `tools/new-game.sh --kind 2d`; a merc crosses a rain-soaked rooftop into a server hall (city backdrop, neon trim and tubes, holo signs; cyan and magenta over matte black, all art and audio made in code), trades blaster fire with a security droid (`Attack_State` whose active phase fires a saved bolt, `Foe_Brain` that stops at range and fires, `Health`, knockback, respawn), climbs to the plinth and takes the data core (`Trigger2D` into the `Inventory`), F5/F9 save slots, HUD in the engine font with cyan / magenta bars, generated `.Shot` / `.Explosion` / `.Power_Up` / `.Beep` sounds and `Synth_Pulse` music. `make smoke`: autopilot (droid down at 7.9 s, core at 12.9 s) plus save/load replay; `make package` 248 KB, smoke rerun from the unpacked archive. In the gate. Shots: `shots/game-ready/14-neon-relay-*.png`. |

### Genre neutrality (audit, step 13)

Engine code was reviewed for genre assumptions. Generalized: the on-foot controller maps any rig
(`R3D_Humanoid_Rig`, neutral `r3d_humanoid3d_*` names), generated audio covers more than melee (shot, explosion,
beep, power-up, `Audio_Sfx_Recipe`, a `Synth_Pulse` music style), looks default to `neutral_day` with `neon_night`
beside the medieval presets, the HUD font and colours are neutral, and engine examples in comments use neutral
words. Kept on purpose, because they name what they are: `horse3d.odin` / `ride3d.odin` (a horse mount and its
rider), the `templar_*` looks and `R3D_TEMPLAR_*` palette (one genre's presets among several), the King rig as the
default humanoid rig. Game content (chapel, relics, knights, swords) lives in `examples/` (the three slices included).

### Prioritized gaps toward the definition

Ordered by what blocks the two vertical slices first.

1. ~~**Project template and new-game script** (P1, P2)~~: done in step 2 (`templates/game`, `templates/game2d`,
   `tools/new-game.sh`, `make templates-check`).
2. **Asset paths and packaging** (K1, K2 done in step 2, K3 in step 15; K4 left): games resolve assets relative to the
   executable (SDL base path), `make package` produces a Linux tarball and `make package-windows` a Windows zip
   cross-built on Linux (lifted from Void Mercs into `tools/windows/`); `PACK=1` ships one data pack (K4, step 19).
3. ~~**Game state save/load** (S2, S3)~~ (done in step 3): save slots in the per-user data dir, atomic writes, versioned containers
   (the byte layer exists; the file layer lives only in Void Mercs).
4. ~~**Gameplay layer for an action slice** (G1, G2, C3)~~ (done in step 4): health/damage, 3D melee hit volumes, trigger volumes for
   pickups and doors, an enemy brain (perception + behaviour tree + steering), so a slice does not reinvent them.
5. ~~**Scene documents at runtime** (E3)~~ (done in step 5): load a Studio `.vscene.json` into a game's world, so slice levels are
   authored and saved in Studio.
6. **HUD** (U2, U3): bars, anchors and notices done in step 6; the engine's own HUD font done in step 11 (U3);
   images and icons in the draw list remain.
7. ~~**Audio mixing** (A3, A4)~~ (done in step 7): music / SFX / UI / ambience / voice buses with ducking, generated
   combat and UI sounds and a generated music loop; both templates play music.
8. ~~**The two slices** and their headless checks in the gate~~ (3D done in step 9: Dusk Chapel; 2D done in step 10: Ashen Keep,
   sci-fi 2D Neon Relay in step 14), then the ~~**getting-started tutorial** (D2)~~ (done in step 16: docs/TUTORIAL.md).

Later (not needed for the slices): ~~prefabs (E4)~~ (done in steps 21-22), ~~navmesh (N2)~~ (done in steps 23-24), ~~an engine profiler overlay
(F2)~~ (done in step 33), ~~an FBX conversion script and Blender round trip (I4)~~ (done in steps 31 and 34), ~~artist-placed bake volumes (L2)~~ (done in step 35), box/capsule rigid bodies (C4), 2D blend
spaces (M4), analog axes in the action map (IN3), Vulkan for the 3D look (VULKAN-PORT.md).

## Checklist

### Project creation and game repos

| # | Item | Status | Evidence |
|---|---|---|---|
| P1 | Game template | done | `templates/game` (3D, OpenGL: KCC player on a box level, orbit camera, action map, HUD, lit by a named look through `GL3D_Env`: neutral_day by default, `LOOK` one-line switch or `--look NAME`, two lamp posts lit in the look's accent colours, cascaded shadows, sky, fog, auto exposure, grade) and `templates/game2d` (platformer on a tile level, camera2d, HUD, windowless `--shot`). Each splits a headless `game.odin` simulation from `render.odin`, has `--smoke N`, a Makefile (`build`, `check`, `smoke`, `run`, `package`), README, AGENTS.md and ASSETS.md. Checked by `make templates-check` (gate). |
| P2 | New-game command | done | `tools/new-game.sh NAME [--kind 3d\|2d\|tutorial2d] [--dir DIR] [--title T]` copies a template outside the engine, fills in names, points the Makefile at the engine, runs `git init`. |
| P3 | Separate repo consuming the engine | done | Generated games import the engine as the `voidengine` collection (`-collection:voidengine=$(VOIDENGINE)/src`, `import ve "voidengine:core"`); `make templates-check` builds two of them in /tmp. Void Mercs (older layout, `import engine "../voidengine/src/core"`) builds against this branch unchanged. |
| P4 | Engine API reference and compatibility rule | done | `docs/ai/API.md` (generated by `tools/gen_api_ref.py`), backward-compatibility rule in `docs/ai/CONVENTIONS.md`. |

### Scene and level authoring (Studio)

| # | Item | Status | Evidence |
|---|---|---|---|
| E1 | Scene document format | done | `void.scene` v1 JSON, `.vscene.json` (`editor_proto.odin:25`), nodes with transform + typed props, assets. Atomic save (`editor_proto.odin:240`). Tests `test_editor_proto_save_load_roundtrip`, `test_editor_proto_errors`. |
| E2 | Studio: open, edit, save a level with undo | done | `studio/src/useEditor.ts:184` (save/load/new), `App.tsx` "Open scene", `LevelBuilder.tsx` blockout, command layer with undo (`editor_cmd.odin`, `tests/test_editor_cmd.odin`). |
| E3 | Load a saved scene into a running game | done | `src/core/scene_doc.odin`: `scene_doc_load` / `scene_doc_parse` run the editor's own validation, then give nodes in parent-first order with world matrices (Studio's rotation convention), typed prop getters (`scene_doc_f32/int/bool/string/vec3`), `scene_doc_find`, `scene_doc_pos/yaw`, assets. `test_scene_doc_load_from_editor_save` saves through the editor protocol and loads in game. The 3D template builds its level from `scenes/level.vscene.json` (blocks and a spawn), which edserver/Studio open; packages carry `scenes/`. |
| E4 | Prefabs / reusable entity templates | done | `*.vprefab.json` (`void.prefab`, one root) with instances as scene nodes carrying a `prefab` prop; overrides as props (`hp`, `Flame/color`, through nesting), nested prefabs and variants, cycle and depth checks (`editor_prefab.odin`). Scene format version 2 only when instances exist (version 1 files unchanged and still written for plain scenes). Commands `ed_prefab_create` / `place` / `apply` / `revert` / `unpack`, one undo step each, prefab bodies part of the document (`Prefab_Set`, written on save). Protocol ops `prefab_*`, snapshot `instances` (expanded read-only views, merged root); MCP tool `scene_prefab`; `scene_doc_load` expands instances (`Scene_Doc_Node.instance`); packages ship `prefabs/` (loose or in the pack). Studio (step 22): *Prefab* from the selection, *Place* from Assets, `⧉` badge and greyed prefab nodes in the hierarchy, violet prefab nodes in the scene view, Inspector Prefab box (overrides with revert, apply, revert all, unpack), `--scene` scripted startup; game Makefiles get `make edserver` so a game folder opens as a Studio project. Dusk Chapel's level is built from placed prefabs (`examples/dusk_chapel/prefabs/`: 8 firs, 4 boulders with `collide` overrides, 12 ferns; smoke unchanged). Tests `test_prefab_*` (round trip, override merge / apply / revert, nesting / variants / cycles, unpack undo), MCP and Studio launch-flag tests. Shots: `shots/game-ready/22-prefabs-*.png`. |
| E5 | Live editing of a running game | done | `ed_link_open` / `ed_link_poll` (`editor_link.odin`), scene mirror (`editor_mirror.odin`), templar_valley `live_link.odin`, voidmcp `link_attach` (`docs/ai/MCP.md`). |
| E6 | Editor plugins | done | Plugin code runs: a manifest's `entry` is a shared library built against `src/plugin_sdk` (no engine link), loaded by edserver on first use (a temp copy, reloaded when the file changes) and called per command with a host that speaks the editor protocol (snapshot, query, apply, prefab_place, select). `plugin_run` (`editor_plugin_host.odin`): one undo step issued by `plugin`; a command that fails has its edits undone; undo / load / save / nested runs refused inside a run. Studio's palette runs plugin commands (asset importers ask for the file) and logs the plugin's lines. Example `examples/plugins/templar_tools` implements its manifest: scatter props around the selection, paint a road through it, set or cycle the bake look, import a glTF. Tests `test_editor_plugin_run` (built-in plugin: one step, undo/redo, failure rollback, refused ops, unknown plugin/command, bad args); `make plugin-check` (gate) drives the real library, including a reload. Plugin panels are not drawn yet. docs/EDITOR-PLUGINS.md. |

### Entities and gameplay code

| # | Item | Status | Evidence |
|---|---|---|---|
| SC1 | Gameplay language and hooks | done | Game code is Odin against `package voidengine`. `GameAPI` init/update/render/shutdown/handle_event (`engine.odin:80`), fixed-step `engine_run` (`engine.odin:372`); templar_valley uses it (`main.odin:649`). |
| SC2 | Hot reload of game code | done | The 3D template and Dusk Chapel run their code from `game.so` (`make hot`) and keep the whole `Game` across a rebuild (`game_memory_size` + `game_hot_reloaded`; `hot_reload_plan`, `test_hot_reload_plan`). Engine: `EngineConfig.hot_reload_keep_old` (replaced libraries stay mapped), `Engine.hot_reload_request`, `engine_game_module_attach` (GL entry points into the library's engine copy), `game_lib_load`; the game's `main` returns early in a library build. Behaviours re-register after a reload (`sim_rebind`). Proofs: `make reload-check` (two builds, swap halfway, same end state as a straight run; no window) and `make hot-check` (real loop offscreen, swap mid-run, shot); the template's in `make templates-check`, Dusk Chapel's in the gate. docs/HOT-RELOAD.md. Shots: `shots/game-ready/27-hot-reload-*.png`. |
| EC1 | Entity model | done | One recommended model for 2D and 3D: the sparse-set ECS (`ecs.odin`) with `Ent_World` on top (`entity.odin`, step 25): `Ent_Info` (name, parent, scene node id, prefab instance, typed props, depth) and `Ent_Transform` (Studio's local transform + composed world matrix) on every entity, lookup by name / node / kind, children, subtree destroy, recomposition, 2D views (`ent_pos2d`, `ent_angle2d`). `ent_spawn_scene` turns every node of a Studio scene (prefab instances expanded) into an entity with its own copies of names and props. Guide: docs/ENTITIES.md (the older `Entity`/`Scene` map stays for the shmup). Used by Dusk Chapel: the level is spawned into an `Ent_World` and built from the entities (props carry a `Prop` component the renderer draws); smoke unchanged. Tests `test_entity_spawn_scene`, `test_entity_transforms_and_lifetime`. |
| EC2 | Behaviour scripting | done | Odin is the gameplay language (no embedded script language, by design); behaviours are Odin procs registered by name (`entity_behaviour.odin`, step 26: `Ent_Behaviour_Registry`, `start` / `update` / `stop`), attached to entities from the scene prop `behaviour` (`ent_behaviours_attach_from_props`) or by code, configured by props (`ent_behaviour_f32` reads `"<name>.<key>"` then `"<key>"`, editable in Studio's Inspector), state in components, deterministic order, unknown names reported once. Hot-reload friendly: entities hold names, so `ent_behaviour_registry_clear` + register runs new code on the same state. Built-ins `spin` and `bob`. Code-built behaviour trees and utility AI (`behavior.odin`) remain for decisions. Used by Dusk Chapel (the relic's `spin bob` from the level, checked by the smoke). Tests `test_entity_behaviours_from_props`, `test_entity_behaviours_reload_and_lifecycle`. Shots: `shots/game-ready/26-behaviours-{relic-spin-bob,studio-relic-props}.png`. |

### Input

| # | Item | Status | Evidence |
|---|---|---|---|
| IN1 | Keyboard, mouse, gamepad | done | `engine.odin:468-549` (`input_pad_*`, `input_is_key_*`), SDL game controllers. |
| IN2 | Action map with rebinding and save | done | `input_actions.odin`: named actions, 4 keys + 4 pad buttons each, conflicts, text save/load, capture-to-rebind. Tests `test_input_actions_*`, `test_input_action_capture_and_frame`. Used by templar_valley on foot only. |
| IN3 | Analog axes, mouse buttons in the map; rebinding UI | done | Actions bind keys, pad buttons, mouse buttons and the wheel (`MOUSE_LEFT` ... `MOUSE_WHEEL_DOWN`) and pad axes as buttons (`PAD_TRIGGERRIGHT`, `PAD_LEFTX+`); named analog axes (`axis move_side: -move_left +move_right PAD_LEFTX`, `axis look: MOUSE_X*0.25`) from pad axes (deadzone, rescaled), mouse and wheel (unclamped on top) and actions as sides, so keys stay rebindable; `input_axis_value`, `input_axis_vector` (capped at 1); text round trip, merge of saved controls, conflicts and display text ("Pad RT", "Left Stick Y (inverted)") cover all of them (`input_actions.odin`). Rebinding: `input_action_capture` takes mouse buttons and triggers too, and on an axis the stick pushed or the mouse moved (`input_axis_capture`). `InputState` keeps every pad axis and the wheel; mouse motion now adds up over a frame. Templates: movement and turning through axes, right-drag mouse look, trigger run; the Controls page lists the axes; long pages fit the view (`ui_menu_draw`). Tests `test_input_actions_mouse_and_pad_axes`, `test_input_axes`, `test_input_capture_mouse_and_axes` (+ the earlier rebinding tests). Shots: `shots/game-ready/18-controls-*.png`, `28-controls-axes-*.png`. |

### Character controller, physics, collision

| # | Item | Status | Evidence |
|---|---|---|---|
| C1 | 3D character controller | done | Capsule KCC with step-up, coyote time, jump buffer, fixed step, state save (`kcc3d.odin`); `test_kcc3d*`, `test_playtest_kcc`. |
| C2 | 3D static collision and queries | done | Triangles, heightfields, instances vs capsule/sphere/ray: `r3d_sweep_capsule`, `r3d_raycast`, `r3d_sphere_overlaps` (`collide3d.odin`); `test_collide3d`, `test_r3d_ray`. A loaded model's static geometry as collision: `r3d_model_static_tris` (`scene_kit3d.odin`, `test_model_static_tris`). |
| C3 | Trigger volumes / overlap events | done | `src/core/gameplay.odin`: `Trigger` (box or sphere, `once`), `triggers_update` (enter/exit events per actor), `Trigger2D` + `triggers2d_update` for 2D rects, saved state (`trigger_state_write/read`); `test_triggers_enter_exit_once`. |
| C4 | 3D rigid bodies | done | Spheres, boxes and capsules in one world (`r3d_body_add`, `r3d_body_add_box`, `r3d_body_add_capsule`; `rigid3d.odin`, `rigid3d_shapes.odin`): oriented bodies with inertia, box-box SAT with face clipping and edge contacts, capsule-capsule, capsule-box, sphere-box, every shape against the static collision world's triangles (meshes, heightfields, instances). Sequential impulses with Coulomb friction, restitution, warm starting from a contact cache, speculative contacts (no tunnelling at 60 m/s), island sleeping with wake-up on contact. Joints and sphere behaviour unchanged. `r3d_body_matrix` for drawing, `r3d_mesh_capsule` mesh. Tests `test_rigid_box_rest_and_tumble`, `test_rigid_box_stacks` (8-crate tower drifts < 1 cm, 10-crate pyramid sleeps), `test_rigid_capsules`, `test_rigid_box_friction_slopes` (holds at 20°, slides at 40°), `test_rigid_shapes_impact_tunnel_determinism` (+ the earlier `test_rigid3d*`). Sample `examples/physics3d`: tower, pyramid, log pile and stones on a mesh floor, a thrown ball topples the tower; `--check` (in `make samples`) asserts stacks asleep, drift, toppling, nothing sinks, rerun hash-identical. Raycast vehicle separately (`vehicle3d.odin`). Shots: `shots/game-ready/29-rigid-bodies-*.png`. |
| C5 | 2D movement and collision | done | Swept AABB vs solid / one-way / slope tiles (`collision2d.odin`), platformer feel layer (`platformer.odin`), `test_platformer`, `test_tilemap`. No 2D rigid bodies (not needed for the slice). |

### Animation

| # | Item | Status | Evidence |
|---|---|---|---|
| M1 | Skeletal animation from glTF | done | `r3d_model_load` loads skins (4 weights) and every glTF animation as a clip (`r3d_model.odin:155`); `skin3d.odin` sampling and blending; `test_model_animation_skins_vertices`, `test_skin3d`. |
| M2 | State machine, blending, layers, events | done | `anim3d.odin`: clip and 1D blend states, conditioned transitions with phase sync, root motion, markers, masked override/additive layers; 20 tests (`test_anim3d`). Used through `king3d.odin` on foot. |
| M3 | Mixamo clips | done | Retarget by bone table (`retarget3d.odin`, `R3D_RETARGET_MIXAMO_QUATERNIUS`, `test_retarget_*`), `--mixamo FILE.glb` in templar_valley (`mixamo.odin`). FBX conversion is a script: `tools/fbx-to-gltf.sh` (Blender headless, `tools/blender/fbx_to_gltf.py`) converts files or folders, names each take after its file, starts clips at 0 s, `--in-place` removes root travel, `--no-mesh`, `--fps`. `make fbx-check` (in the gate) builds a Mixamo-shaped FBX from the CC0 King (`mixamorig:` names, `mixamo.com` take, leaf bones, cm units, root travel; `tools/blender/mixamo_like_fbx.py`), converts it and `tools/fbxcheck` retargets it onto the King: rotations within 0.11 deg of the clip exported straight to glTF, root travel 0.000 m in place and 1.4 m without. docs/MIXAMO.md. Shots: `shots/game-ready/31-mixamo-fbx-walk-*.png` (templar_valley `--leg-shots` with the converted clip). |
| M4 | 2D blend spaces, generic locomotion controller | done | The on-foot humanoid controller (`king3d.odin`, neutral names in `humanoid3d.odin`: `R3D_Humanoid3d`, `r3d_humanoid3d_*`) maps onto any skeleton through `R3D_Humanoid_Rig` (bone and clip names; `R3D_HUMANOID_RIG_DEFAULT`, `R3D_HUMANOID_RIG_MIXAMO`), `test_humanoid3d_rig_map`. 2D blend spaces in the animation graph (`anim3d.odin`): `r3d_anim3d_add_blend2d_state` / `_point` (clip, position, stride, phase offset), sampled at `r3d_anim3d_set_blend2d` with polar gradient band weights (`r3d_anim3d_blend2d_weights`: a diagonal mixes the two directions, not idle), shared phase with per-clip offsets, stride-matched rate, root motion and markers like the 1D space. The controller strafes (`r3d_humanoid3d_set_strafe(on, facing)`): a 2D space over local velocity of idle / walk / run and the rig's back / left / right clips, each placed at the velocity its planted foot implies (`r3d_humanoid3d_clip_ground_velocity`) and phase-aligned on the left foot's mid-stance. Tests `test_anim_blend2d_weights` (exact at points, sum 1, symmetric, diagonals), `test_humanoid3d_strafe` (clip placement, state switch, stance foot slides 16-26 % of travel on pure directions, ~35 % on diagonals vs 66-73 % for a naive blend). templar3d `--strafe`: the King circles a post facing it. Shots: `shots/game-ready/32-strafe-blend2d-*.png`. |
| M5 | 2D sprite animation | done | Sprite-sheet frame animation (`sprite.odin`), used by shmup and demo. Pixel sprites from code (`pixel_sprite.odin`: rows of palette characters to a nearest-filtered texture, flipped draw; `test_pixel_sprite_pixels`), used by Ashen Keep. |

### Asset pipeline

| # | Item | Status | Evidence |
|---|---|---|---|
| I1 | glTF models with PBR materials | done | `r3d_model.odin:236-259` (base colour, metal/rough, normal, occlusion, emissive, alpha modes); first UV set only, no morph targets. |
| I2 | Textures and compression | done | PNG/JPEG decode, own BC7/BC4/BC5 encoders with mip chains and a hash-keyed `.vetx` cache (`tex_compress.odin`, `test_tex_compress`). Poly Haven texture sets pack into terrain layers at load time, no Python step: `r3d_ground_layers_load` (`scene_kit3d.odin`, `test_ground_layer_pack`; within 1-7 levels of the PIL packer on `sparse_grass`). |
| I3 | Third-party asset provenance | done | `examples/templar_valley/tools/fetch_assets.py` + `assets.lock` (sha256) + `ASSETS.md`. |
| I4 | FBX / Blender round trip | done | FBX to glTF is a script (`tools/fbx-to-gltf.sh`, M3). Re-export workflow (`tools/gltf-roundtrip.sh`, `tools/blender/gltf_roundtrip.py`, docs/BLENDER.md): `to-blend` (meshes, materials, skins, every animation kept as an action, file's bone orientation), `to-gltf` (every action as a named clip, sampled, skins, Y up) and `roundtrip` with scripted `--edit` steps (`tools/blender/edits/`: material tint, mesh lift). `tools/gltfcheck` compares by name in the engine's loader: materials (bar declared edits), triangles per material, clips and durations, joint world positions at 8 times per clip, posed skinned bounds per material, static parts at rest. `make blender-check` (gate): the King through a `.blend` with a tint, the Knight's 76 clips straight through (both exact: 0.0000 m), and a lifted mesh that must fail. templar3d `--king FILE.glb` shows an edited King. Shots: `shots/game-ready/34-blender-roundtrip-*.png`. |
| I5 | Audio assets | done | WAV, and OGG/MP3 through SDL_mixer (`engine.odin:901,955`); in-memory WAV for generated sounds (`audio_synth.odin:92`). |

### Audio

| # | Item | Status | Evidence |
|---|---|---|---|
| A1 | Sound effects and music | done | `AudioEngine` over SDL_mixer: 16 channels, music fade in/out, loops, master/SFX/channel volume (`engine.odin:899-1080`). |
| A2 | 3D positional sound | done | Distance falloff + equal-power pan (`audio_spatial.odin`, `test_audio_spatial`); templar_valley footsteps and hooves (`sound.odin`). No occlusion, doppler or reverb. |
| A3 | Mixer buses and ducking | done | `Audio_Mixer` (`audio_mix.odin`): Music, Sfx, Ui, Ambience, Voice buses with volume and mute, ducking with attack/hold/release, tracked channels re-applied each frame (settings changes reach playing sounds), positional play through a bus, music loop on a reserved channel with fade in/out, volumes saved with `audio_mixer_write/read`. Tests `test_audio_mixer_bus_gain`, `test_audio_mixer_duck`. |
| A4 | Music in a game | done | Generated seamless music loops in styles (`Audio_Music_Style`: `Modal_Drone` drone + plucked arpeggio, `Synth_Pulse` saw bass, square arpeggio, kick and hats; click-free loop points) and game sounds `audio_sfx_samples` (swing, hit, hurt, pickup, click, death, shot, explosion, beep, power-up), with `Audio_Sfx_Recipe` so a game designs its own as data (`audio_sfx_register_recipe`); all deterministic (`audio_sfx_gen.odin`, `test_audio_sfx_and_music_gen`, `test_audio_recipe_and_music_styles`). Both templates start music and play jump and UI sounds through the mixer. |

### UI and HUD

| # | Item | Status | Evidence |
|---|---|---|---|
| U1 | Immediate-mode UI | done | `ui.odin`: label, button, checkbox, slider, scroll, text input/area, keyboard and pad focus; `test_ui`, `test_ui_text_area`. |
| U2 | HUD on the 2D and 3D paths | done | `ui_hud.odin`: screen anchors (`ui_anchor_rect`), scaled and shadowed text, bars with a recent-damage trail (`ui_bar`, `Ui_Bar_Ghost`, health and stamina styles), fading notices (`Ui_Notices`), `ui_hud_begin`. Images and icons in the draw list (`ui_image.odin`): one shared RGBA atlas with padded shelf packing, `ui_image_add` / `ui_image_load` (PNG), `ui_image` with tint, a source region (sprite sheet frames) and clipping, `ui_icon_label` counters, built-in icons drawn in code (`ui_icon(.Heart)`: heart, shield, coin, key, star, gem, potion, sword, skull, gear; white with a dark rim, made to tint). Drawn on every path: `ui_draw_sdl` (2D), `gl3d_ui` (GL 3D, one draw call for rects, glyphs and images), and the Vulkan overlay `vk3d_ui.odin` (`r.ui_cmds`, `vk_ui.vert/.frag`, composite pass) with `vk3d_capture_request` / `vk3d_capture_take` for frame read-back. HUD text in the engine's font (U3). Ashen Keep and Dusk Chapel show heart and relic icons; void3d draws a portrait cut from its ship sheet, counters and a hotbar on GL and Vulkan (`--shot` now works on both, `--size`). Tests `test_ui_anchor_rect`, `test_ui_bar_and_ghost`, `test_ui_notices`, `test_ui_images_and_icons`. Shots: `shots/game-ready/30-hud-images-*.png`. |
| U3 | Readable fonts | done | The engine draws its own HUD font (no third-party glyphs or font files): an original monoline sans authored as centreline paths in `ui_font_sans.odin` (printable ASCII 32-126 plus ° – — … ‘ ’ “ ” · • × ± and arrows; tabular digits). `ui_font.odin` bakes anti-aliased bitmaps from the stroke distance at the exact pixel size each renderer draws (SDL: times the logical-size scale), into one shared atlas; `ui_draw_sdl` and `gl3d_ui` draw them. Default for `ui_text_scaled`, `ui_text_size` and `ui_notices_draw` (`ui.hud_font = .Stroke` keeps the old stroke font; widgets still use it). Neutral `UI_HUD_INK` / `UI_HUD_SHADOW`. Both templates and both slices draw their HUD with it. Tests `test_ui_font_coverage`, `test_ui_font_metrics`, `test_ui_font_bake_deterministic` (golden hash), `test_ui_font_atlas`, `test_ui_font_hud_text`. Shots: `shots/game-ready/11-hud-font-*.png`. |
| U4 | Menus (title, pause, settings) | done | `ui_menu.odin`: `Ui_Menu` page stack with a cursor per page, items (action with a detail column, toggle, slider, choice, back; disabled items skipped), `ui_menu_step` (keyboard, gamepad and mouse through `ui_menu_nav_keys`; wrap, clamp, cycle; Activate / Change / Back events), `ui_menu_draw` (centred panel in the HUD font, auto width, `Ui_Menu_Style` to recolour) on both the SDL and GL UI paths. `game_settings.odin`: `Game_Settings` (master, music, effects, fullscreen) as a readable `settings.cfg` in the data dir (atomic writes, unknown keys ignored), optional `controls.cfg` from the action map, `game_settings_apply_audio` / `_window`. Both templates (and tutorial2d) start on a title page, Esc / pad Start pauses (Resume / Settings / Quit), settings apply at once and save on Back; the simulation does not step while a menu is open. Tests `test_ui_menu_navigation`, `test_ui_menu_values`, `test_ui_menu_pages_and_pointer`, `test_game_settings_text`, `test_game_settings_files`. Shots: `shots/game-ready/17-menu-*.png`. |

### Game state save/load

| # | Item | Status | Evidence |
|---|---|---|---|
| S1 | Binary serialization layer | done | `serialize.odin`: writer/reader with latched errors, quantisation, checksummed magic+version container, delta codec; `test_serialize`. KCC state save (`kcc3d.odin:294`). |
| S2 | Save slots, per-user data dir, atomic write | done | `src/core/save.odin`: `save_write` (temp file + rename, previous save kept as `.bak`, a damaged slot never replaces a good backup), `save_read` (falls back to the backup, reports `recovered`), `save_list` (load menus: summary, version, time), `save_delete`, slot-name validation; `game_data_dir` for the per-user directory. Tests `test_save_roundtrip_and_backup`, `test_save_list_and_delete`. Both templates quick-save on F5/F9, and `--smoke` saves mid-run, reloads and replays to the same end state. |
| S3 | Save versioning and migration | done | Container version per save; `save_migrate` chains `Save_Migration` steps (v to v+1) and refuses newer or unknown versions (`test_save_migrate`). |

### AI and navigation

| # | Item | Status | Evidence |
|---|---|---|---|
| N1 | Pathfinding | done | Grid A*, smoothing, flow fields (`pathfind.odin`), `nav_grid_bake` from the 3D collision world (`test_nav_bake_from_collision`); used by roguelike, rts_skirmish, fps_arena. |
| N2 | Navmesh | done | `navmesh.odin` (step 23): Recast-style build from level triangles or a collision world (multi-layer span voxelization, slope / step / headroom filters, 4-neighbour links within the step height, erosion by the agent radius, greedy merge into convex rectangles with portal runs, islands); A* over polygons with funnel string pulling (border corners inset 5 cm); `Nav_Agent` (corner following, arrival, periodic repath, separation with a right-hand side step, stays on the mesh); deterministic save / load (`VNAV`, refuses damaged data) and `nav_mesh_build_cached` keyed by a geometry + parameter hash; `nav_mesh_from_grid` for 2D grids; debug lines (`nav_mesh_debug_lines`, `gl3d_nav_mesh_debug`). Tests `test_navmesh_*` (open floor, obstacle carved + path vs a grid reference and the geometric bound, slope limit, layers and headroom, determinism / save / load / cache, two agents crossing, 2D grid gap). Used by Dusk Chapel (step 24): built from the level collision with `nav_mesh_build_cached` (465 polygons, cached in the data dir), the guardian steers along the next path corner while chasing or returning; `make smoke` runs a nav trial (guardian paths around Boulder 1 to the player: 6 corners, 8.1 m, striking range in 2.07 s, twice identically); F3 / `--nav` overlay. Shots: `shots/game-ready/24-navmesh-overlay-{guardian-path,overview}.png`. |
| N3 | Perception, decision making, avoidance | done | `perception.odin` (sight with line of sight, hearing, memory), `behavior.odin` (BT + utility), `crowd.odin` (TTC avoidance); tests for each; used by fps_arena and rts_skirmish. |
| G1 | Health, damage, melee hit detection (3D) | done | `gameplay.odin`: `Health` (damage with invulnerability time, heal, death, save), `Attack_Def` / `Attack_State` timeline (wind-up, active, recovery), `melee_arc_hits` (horizontal arc, reach, height band, one hit per swing), `Foe_Brain` (idle, chase, attack with cooldown, leash, return home). Tests `test_health_damage_invuln_death`, `test_attack_timeline`, `test_melee_arc_hits`, `test_foe_brain`. 2D melee: `fight.odin` frame data, and `melee_rect2d` / `melee_rect2d_hits` (a reach box in front of a body, one hit per target per swing; `test_melee_rect2d`), used by Ashen Keep. |
| G2 | Pickups and inventory | done | Pickups are `once` triggers (C3); `Inventory` with stacks, add/remove/count and save (`inventory_write/read`); `test_inventory`. |

### Particles and VFX

| # | Item | Status | Evidence |
|---|---|---|---|
| V1 | 2D particles | done | `particles.odin` (emitters, bursts, gravity, colour/size lerp), used by shmup; `test_parallax` covers the cap and gravity. |
| V2 | 3D particles (fire, dust, sparks, rain) | done | `r3d_particles.odin`: `R3D_Emitter_Def` as data (rate, life, speed cone, spawn box, gravity, drag, size and colour over life, alpha or additive, velocity streaks, floor), `R3D_Emitter` simulated on the CPU with its own seeded `Rng` (deterministic), `r3d_emitter_step` / `_burst` / `_prewarm`; presets `r3d_particles_fire` / `_smoke` / `_sparks` / `_dust` / `_rain` / `_snow` / `_glow`. `gl3d_particles.odin`: `gl3d_particles_submit` queues an emitter; `gl3d_end_frame` draws all queued particles after decals in one instanced, back-to-front sorted, premultiplied draw (alpha and additive together), with soft fades and occlusion from the scene depth. Particles are unlit (tint smoke per look). Dusk Chapel: a flame per candle and sconce plus dust motes. Tests `test_particles_deterministic`, `test_particles_rate_life_cap`, `test_particles_motion_and_look`. Shots: `shots/game-ready/20-particles-*.png`. GL path only (Vulkan later). |
| V3 | Decals | done | `gl3d_decals.odin` (mud, moss, damp, soot, blood; projected boxes), used by templar_valley. |

### Looks (rendering presets)

| # | Item | Status | Evidence |
|---|---|---|---|
| LK1 | Look presets for any genre | done | `look3d.odin`: `R3D_Look` as data (sun, sky, fog, exposure, tonemap, bloom, grade, accent colours, practical-light strength); built-ins `neutral_day` (default, `R3D_LOOK_DEFAULT`), `neon_night` (sci-fi: cyan and magenta over matte black), `templar_dusk` / `templar_night` / `templar_rain` (medieval), `clear_day` (reference); `r3d_look_register` / `r3d_look_names` for a game's own. Template defaults to neutral_day (`LOOK`, `--look`). Tests `test_look_universal_presets`, `test_look_register`, `test_look_presets_by_name`. Shots: `shots/game-ready/12-look-*.png`. |

### Lighting bake workflow

| # | Item | Status | Evidence |
|---|---|---|---|
| L1 | Baked lighting (sky visibility, irradiance, reflection probes) | done | `r3d_skyvis.odin`, `r3d_irradiance.odin`, `r3d_refprobe.odin`: job-system bakes, source-hash caches; `test_skyvis`, `test_irradiance`, `test_refprobe`. |
| L2 | Artist workflow (place volumes/probes, bake command) | done | Bake placement is scene data (`bake_scene.odin`, docs/BAKING.md): `bake_volume` (sky visibility + bounce light in a box), `reflection_probe` (capture point + parallax box), `bake_lighting` (a look's sun and sky, azimuth, ground plane) and `bake_light` nodes in a `.vscene.json`; geometry from the scene's glTF `model` nodes. Studio creates them (Edit menu, `bakeNodes.ts`) and draws their boxes. `tools/bake` CLI bakes what is missing or stale (hash of geometry, materials, lighting, settings), `--force`, `--check` for CI; games load with `bake_scene_build(.Load_Only)` + `bake_scene_apply`. Dusk Chapel places a chapel volume, a nave probe and its dusk lighting in its level and bakes with `make bake` (gate: bake + `--check`); `--no-bake` for comparison. Test `test_bake_scene_plan_and_build` (boxes under rotation and scale, probe offset, lighting, missing, baked, loaded, stale after a light moves). templar_valley still bakes from code. Shots: `shots/game-ready/35-bake-volumes-*.png`. |

### Performance

| # | Item | Status | Evidence |
|---|---|---|---|
| F1 | Budgets and benches | done | Budget rule (`docs/ai/CONVENTIONS.md`), `--bench` / `--bench-onfoot`, per-stage `--profile`, 1440p bench history per step. |
| F2 | Engine profiler | done | `profiler.odin`: named CPU scopes (`prof_scope` until the end of the block, or `prof_begin` / `prof_end`), nested, per-frame calls, EMA averages and decaying peaks, a 180-frame history; `prof_frame` once per frame. `engine_run` times events / update / render / present for every game; a game with its own loop calls `prof_frame` and adds scopes. GPU times on the GL 3D path from timestamp queries in a 4-frame ring (`gl3d_profile.odin`, never stalls): shadows, scene, post and UI per frame, and the GPU frame; `gl3d_prof_gpu_begin` / `_end` for a game's own passes. The overlay (frame and GPU ms, a frame-time graph with 16.7 / 33.3 ms lines, one row per scope with CPU average / peak and GPU ms) is a UI draw list, so it draws on the 2D (`engine_draw_profiler_sdl`), GL and Vulkan paths; F10 toggles it (`EngineConfig.profiler_key`), `VOID_PROFILE=1` starts it on and prints `PROFILE` lines at shutdown (`prof_summary`). Test `test_profiler_scopes` (nesting, calls, averages, GPU reports, overlay list, summary, reset). Vulkan has the overlay but no GPU timer rows yet. Shots: `shots/game-ready/33-profiler-*.png`. |

### Packaging and export

| # | Item | Status | Evidence |
|---|---|---|---|
| K1 | Assets found relative to the executable | done | `game_enter_dir`, `game_find_root`, `game_base_dir`, `game_data_dir` (`src/core/game_paths.odin`; `test_game_find_root`, `test_game_data_dir_override`); used by both templates. templar_valley itself still loads from the repo root (`main.odin:100`), the 3D slice will not. |
| K2 | Linux package | done | `tools/package.sh` (template `make package`): release build, `assets/`, README/LICENSE/ASSETS, reproducible `.tar.gz` + `.sha256`; `--check` runs the unpacked game from `/` with `--smoke`. Executable uses the system SDL2 libraries. |
| K3 | Windows build | done | `tools/windows/package-windows.sh` (template `make package-windows`, or `package.sh --windows`): cross-built on Linux, Odin `-target:windows_amd64` objects (ODIN_ROOT at Odin's Windows release of the same tag), cgltf compiled from its vendor source, zig/MinGW lld link against SDL's official `-VC` import libs, version resource (+ `windows/icon.ico` when present), timestamps zeroed, deterministic zip + `.sha256` with the SDL DLLs and license texts. Inputs pinned by sha256 in `tools/windows/deps.lock`, fetched once into `~/.cache/voidengine/win-deps` (never committed). `--check` reruns the game's smoke from the unpacked zip under Wine (cwd `/`): Neon Relay, Ashen Keep, Dusk Chapel and a fresh 3D template pass; the 3D template also renders under Wine (`shots/game-ready/15-windows-template-3d-wine.png`). Gate runs it for Neon Relay. Not yet run on a real Windows machine. Docs: docs/PACKAGING.md. |
| K4 | Data packing | done | `asset_pack.odin`: VPAK format (sorted index, FNV-1a hash per file, 16-byte aligned, uncompressed, byte-identical rebuilds), `asset_pack_build` / `_mount` / `_verify`, `asset_read` / `asset_exists` (mounted packs first, then disk); `game_enter_dir` mounts `assets/data.vpak` automatically. Engine loaders read through it: `r3d_model_load` and the glTF loaders (cgltf file callbacks, so external buffers too), `gl3d_load_texture`, sprites, `audio_load_sound` / `_music`, `scene_doc_load`, tile maps, HDR skies, ground layers, OBJ. `tools/vpak` (build / verify / list); `package.sh --pack` and `package-windows.sh --pack` (`make package PACK=1`). Dusk Chapel packed (57 files, 116 MB pack) passes its smoke and renders from the pack (`shots/game-ready/19-pack-dusk-chapel-altar.png`); `make templates-check` packages the 3D template with `--pack`. Tests `test_asset_pack_roundtrip` (determinism, verify, damaged packs, shadowing, disk fallback, a skinned model loaded from a pack), `test_asset_path_normalize`. |

### Docs

| # | Item | Status | Evidence |
|---|---|---|---|
| D1 | Reference docs | done | `README.md`, `docs/ai/{API,CONVENTIONS,MCP}.md`, design docs (EDITOR-PROTOCOL, RENDERING-LOOK, GENRES, MIXAMO, TOOLCHAIN, VULKAN-PORT). |
| D2 | Getting-started tutorial | done | `docs/GETTING-STARTED.md` (create, build, smoke, play, where things go, grow, package) and `docs/TUTORIAL.md`, a genre-neutral walkthrough on the 2D template: pickups (`Trigger2D` + `Inventory`), a hazard (`Foe_Brain` + `Health` with invulnerability and respawn), saving the new state (scratch-copy loads, the brain-config pitfall the replay check catches), HUD bar and counter in the engine font, generated sounds from sim events, a smoke assertion, mood (look presets, palettes, music styles) and both packages. The finished code is `templates/tutorial2d` (`new-game.sh NAME --kind tutorial2d`), built and smoke-tested by `make templates-check` so the doc stays in step with the engine. Shot: `shots/game-ready/16-tutorial-2d.png`. |

## 2D genre kit (branch feat/2d-genre-kit)

Every genre available in 2D, plus a light, opt-in 2D polish pass (docs/GENRES.md "2D coverage"). One row per step.

| Step | What | Evidence |
|---|---|---|
| 2D-P1 | Bloom + colour grade on the SDL 2D path | `src/core/post2d.odin` (`post2d_begin` / `post2d_end` around the world draw, HUD after; `post2d_from_look` maps the 3D look presets; CPU bright-pass + two-radius blur at quarter resolution, 64^3 grade LUT on `r3d_grade_apply`, vignette; works on the software renderer used for shots); `test_post2d_bloom_grade_vignette`; Ashen Keep (templar_night) and Neon Relay (neon_night) use it, `--post off` / F7 to compare |
| 2D-P2 | Point and ambient 2D lights, optional tile occlusion | `src/core/light2d.odin` (`light2d_begin` / `light2d_add` / `light2d_apply`: light map cleared to the ambient colour, smooth radial falloff per light added, multiplied over the frame, plus an additive glow core; occluders from a collision grid: each light reaches only the tiles its tile sees through `grid_fov_compute`); `test_light2d_map_occlusion_glow` (software renderer); Ashen Keep's torches (`--lights off` / F8) |
| 2D-P3 | Hit sparks and dust | `src/core/particles.odin`: `particle_preset_sparks` (additive streaks, gravity, drag, hot to orange) and `particle_preset_dust` (soft rising puffs that grow and fade), `particle_burst_dir` (cone bursts), `particle_emitter_seed` (deterministic spawns), Scene-free `particle_emitter_step` / `particle_emitter_draw` (camera origin); the Scene procs keep working; `test_particles_sparks_dust_presets`; Ashen Keep hits, jumps and landings (`--fx off` for the slice's old sparks) |
| 2D-G1 | Top-down action / RPG | `src/core/topdown2d.odin` (mover with accel / friction, normalised diagonals, dash + cooldown, decaying knockback, 4/8-way facing, melee box for any facing, nav grid from tiles, `topdown_seek` = straight line in sight else smoothed A*); `test_topdown2d_mover_melee_seek`; `examples/topdown_rpg` (talk, slimes with knockback, key drop, iron door, exit; torches with wall shadows, post, sparks and dust, hearts / key HUD, dialogue box, F5/F9) checks walls, objectives, rerun hash and a mid-fight save/load replay on two seeds in `make samples`; starter `tools/new-game.sh --kind topdown` (templates/starter2d) in `make templates-check` |
| 2D-G2 | Twin-stick / shmup | `src/core/projectile2d.odin` (bullet pool: sub-steps no longer than the radius so fast bullets never tunnel, wall impacts returned for effects, team filtering, once-per-target masks, pierce, spread fans; `aim2d` stick / mouse / last; `aim2d_lead` intercept; `Wave_Spawner`: counts, intervals, kinds, wait for a clear field or a timeout); `test_projectile2d_bullets_aim_waves`; `examples/twinstick` (neon arena, chasers on nav seek with separation, ring-keeping shooters, four waves, neon_night bloom, enemy and bullet lights, sparks, score / wave / health HUD; mouse or right-stick aim) checks pillars, bullets out of walls, survival, every wave cleared and the rerun hash on two seeds in `make samples`; starter `--kind twinstick` |
| 2D-G3 | Tactics / strategy (turn-based grid) | `src/core/grid_tactics.odin` (`Tactics_Map` costs / opaque / occupants, `tactics_reach` Dijkstra with move points: allies passable, enemies block, no stopping on occupied tiles; `tactics_path`, `tactics_in_range` Manhattan min..max with Bresenham line of sight, `tactics_distance_field`, `tactics_move`, `Tactics_Turn` team phases); `test_grid_tactics_reach_range_turns`; `examples/tactics` (blue vs red squads, terrain cost and cover, counters, magic halves defence, AI scoring damage / kills / counters / cover, advance by walking distance; mouse play for blue) checks every action is legal, occupancy, a winner, rerun hash and a mid-battle save/load replay on two seeds in `make samples`; starter `--kind tactics` |
| 2D-G4 | Visual novel | `src/core/dialogue.odin` (line-based script: `@label`, `Name: text`, `> narration`, `* choice -> label ? cond`, `set`, `if`, `goto`, `bg`, `show name slot expr`, `hide`, `cmd`, `end`, `{var}` interpolation; `dialogue_parse` reports bad lines and unknown labels; `Dialogue_Runner` with choices filtered by conditions, variables, stage, cmds, typewriter `dialogue_reveal`, backlog, `dialogue_save` / `dialogue_load` keyed to the script hash); `test_dialogue_script_choices_save`; `examples/visual_novel` ("The Last Lamp": three endings, portraits and backgrounds drawn from shapes, light2d + post2d, choices by keys or mouse, backlog L, F5 / F9) walks every choice path (all lines read, all three endings reached) and replays a mid-story save on two seeds in `make samples`; starter `--kind novel` |

## How this list is kept

Each game-ready step updates the rows it moves, with the evidence (file, test, command), and the counts at the top.
