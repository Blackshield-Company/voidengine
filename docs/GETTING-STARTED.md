# Getting started: a new game on Void Engine

The one-page overview for a new developer (building, every kind, the editor, which starter, testing, gaps) is
[HANDOFF](HANDOFF.md); this page goes deeper on `make new` and the game folder.

This walks from nothing to a packaged game. It assumes Linux with the pinned Odin (docs/TOOLCHAIN.md; install
steps for Linux and Windows in docs/QUICKSTART.md), SDL2, SDL2_mixer and SDL2_image installed, and this engine
checked out (say in `~/work/voidengine`).

The short form, from the engine folder: `make new NAME=mygame KIND=2d` (or `KIND=3d`, or any kind below) creates
`../mygame`; the rest of this page is what `tools/new-game.sh`, which it wraps, can do.

## 1. Create the game

```sh
cd ~/work
voidengine/tools/new-game.sh mygame --title "My Game"            # 3D (OpenGL)
voidengine/tools/new-game.sh myplatformer --kind 2d              # 2D (SDL renderer)
voidengine/tools/new-game.sh mytactics --kind tactics            # a 2D genre starter (see below)
```

2D genre starters copy a working sample with its autopilot and invariant checks: `topdown` (action / RPG),
`twinstick`, `tactics`, `novel` (visual novel), `cards` (card battler), `racer` (top-down racing),
`metroidvania`, `puzzle` (match-3), `roguelike` (a roguelite on five generated floors with meta unlocks, genre
Phase 5), `fighter`, `shmup` (vertical shooter with a boss), `rhythm`,
`physpuzzle` (place pieces, press Go: a 2D rigid-body puzzle, genre Phase 4), `fourx` (a hex 4X against two rival
factions) and `farm` (farming through three seasons with day-night and weather; both genre Phase 5),
`towerdef` (tower defense over fifteen waves) and `colony` (five settlers through a year; both genre Phase 6),
`moba` (2v2 on three lanes), `autobattler` (shop rounds and auto battles) and `coop` (three players on one team
against waves; all three genre Phase 7 and always online: a listen server and its clients on 127.0.0.1,
docs/ONLINE.md). Each has `make run`, `make smoke` (headless on two
seeds) and `make shot`; docs/GENRES.md lists what each one shows. A starter gets the new game's name, title
(`--title`), window app id and its own per-user save folder in place of the sample's. Starters have no
`make package` yet (they keep their art in code and have no `assets/`); section 5 needs the `2d` / `3d` templates
or the package targets copied from `templates/game2d/Makefile`. `topdown` also brings the Phase 1 game kit: its
`data/abilities.json` (copied with the sources; docs/ABILITIES.md), a bag, quests, tweens and translated menus
(docs/UI-KIT.md, docs/TWEEN.md, docs/TEXT.md).

3D genre starters do the same on the realistic gl3d look: `tactics3d` (squad tactics with cover, flanks and
overwatch), `crpg` (party RPG with dice checks, dialogue and turn-based fights on a navmesh) and `campaign`
(mercenary company on an overworld: travel, upkeep, wages, recruits, markets, battles on the tactics layer),
`fps` (first-person arena against bots), `racer3d` (lap racing against AI cars), `rts` (command an army against
an AI commander), `sports` (five-a-side football, you control the active player) and `physics` (knock targets
off rigid-body stacks with a launcher), `stealth` (third-person stealth with cover) and `flight` (fly a plane
through valley rings or a craft through orbit gates, genre Phase 4), `horde` (hold until dawn against hundreds
of instanced foes) and `city` (a city builder on a river valley; both genre Phase 6, with the quality governor in
Auto), `fpsonline` (the arena client-server with prediction and lag compensation) and `rtsonline` (the skirmish in
lockstep over UDP; both genre Phase 7), and on the streamed open world (genre Phase 8, docs/OPEN-WORLD.md)
`openworld` (ride and fight across an island to light three beacons), `survival` (gather, craft, build and last
three nights; the island saved), `space` (trade between stations 300,000 km out and dock) and `extraction` (loot,
extract before the storm, a stash kept between raids). These four copy their `data/` (the `.vworld.json` world)
with the sources. Genre Phase 9 adds `voxel` (dig and build in a block world and light the beacon; docs/VOXELS.md),
`arena` (four cars ram each other among walls that break; docs/DESTRUCTION.md) and `modkit` (a wave game built to be
modded; docs/MODDING.md). `modkit` also copies its `mods/` folder with the example mod: copy `mods/ember_rules` to
start your own. `make shot` renders offscreen (`SDL_VIDEODRIVER=offscreen`).

The genre Phase 0 starters (`fps`, `racer3d`, `rts`, `sports`, `physics`, `shmup`) and the later `stealth`,
`physpuzzle`, `flight`, `roguelike`, `fourx`, `farm`, `towerdef`, `colony`, `horde`, `city`, `fpsonline`,
`rtsonline`, `moba`, `autobattler`, `coop`, `openworld`, `survival`, `space`, `extraction`, `voxel`, `arena` and
`modkit` are full rounds: Title, play,
a win or a loss with a result screen (`ve.Game_Result`), then Play again or Title (`ve.Game_Flow`). Their README
lists the controls and the rule; `--seed N` also runs a scripted input check (`ve.input_script_*`) that wins,
restarts and loses through the game's own bindings, and `--result win|lose` renders the result screen.

The game is its own git repository next to the engine. It imports the engine as a collection
(`import ve "voidengine:core"`); `VOIDENGINE` in its Makefile points at the engine checkout (a relative path when
the game sits in the engine's parent folder, e.g. `../voidengine`; the absolute path anywhere else), so the engine
can live anywhere (`make VOIDENGINE=/path/to/voidengine`).

## 2. Build, check, play

```sh
cd mygame
make smoke    # build and run 600 simulation steps headless: prints "SMOKE mygame ... OK"
make shot     # one frame to shot.ppm (3D, offscreen) or shot.bmp (2D), no window
make run      # play: title menu first, Esc pause menu (settings, controls, quit). 3D: WASD / left stick,
              # Shift run, Space jump, Q/E camera; 2D: A/D / stick, Space jump
```

The `3d` and `2d` templates and every genre starter use `ve.Game_Menu`, open on Title, pause on Esc / pad Start
and keep settings and rebound controls per user; quitting is a menu item (no key quits instantly). Title offers
Play / Settings / Controls / Quit and Pause offers Resume / Settings / Controls / Title / Quit. Menu keys go through
the action map (`menu_*` actions read by `ve.ui_menu_nav_actions`), and opening or closing a menu consumes that
frame's simulation input. The shared Controls page rebinds both gameplay and menu actions. Templates and genre
starters accept `--shot FILE --menu title|pause|settings|controls`; without `--menu`, a shot stays the usual
gameplay frame. Both templates also preserve bare `--menu` (pause) and `--controls`.

3D games can also run their code from `game.so` and pick up rebuilds while playing, keeping the state: `make hot`,
then `make game.so` after an edit (docs/HOT-RELOAD.md).

## 3. Where things go

| File | What it holds |
|---|---|
| `game.odin` | The simulation: level collision, the player controller, everything that decides what happens. Fixed 60 Hz step, no window, so `--smoke`, tests and replays run it headless. |
| `render.odin` | The window, input through the action map (`CONTROLS` in main.odin: actions bound to keys, pad buttons, mouse buttons and triggers, plus analog axes such as `axis move_side: -move_left +move_right PAD_LEFTX` read with `ve.input_axis_value` / `ve.input_axis_vector`; players rebind both on the Controls page through `ve.input_action_capture`), drawing and the HUD (`ve.ui_*`). |
| `art.odin` (2D) | The pictures: sprites as rows of letters with a palette, tiles as rectangles; no image files. |
| `scenes/level.vscene.json` (3D) | The level: nodes with `kind` = `block` (with `bounds`, half extents) or `spawn`. Open the game folder in Studio to move, add and save blocks; `ve.scene_doc_load` reads it at start. |
| `scenes/main.vscene.json` | The editor scene of the kind (every new game): a node per system the starter uses, each with its components (typed fields: `health.max`, `net_session.mode`, ...), and for 3D a Render node and an Environment node. Studio opens it with the game; the 3D starters read the render and environment components at start (`ve.render_settings_load_args`: probe GI, reflections, auto quality, look multipliers; `--gi`, `--refl`, `--quality`, `--scene` override it). Read your own components with `ve.scene_doc_*` ([HANDOFF](HANDOFF.md#3-the-editor)). |
| `menus.odin` | Title, pause, settings and controls pages through `ve.Game_Menu`; volumes and fullscreen are saved as `settings.cfg`, rebound keys as `controls.cfg`, next to the saves (`ve.game_settings_*`). The controls page rebinds gameplay and `menu_*` actions through `ve.input_action_capture`. In the `3d` and `2d` templates and every genre starter. |
| `main.odin` | Arguments, `ve.game_enter_dir("assets")` (assets are found next to the executable, wherever it is started from), the smoke script. |
| `assets/` | Run-time files. Third-party ones go in `ASSETS.md` (URL, author, licence, sha256); CC0 or self-made. |

Rule of thumb: game state changes only inside `sim_step(input)`. Rendering, audio and UI read it.

## 4. Grow it

For a guided first pass (pickups, a hazard, health, HUD, sound, mood, shipping) follow docs/TUTORIAL.md; the
finished result is `new-game.sh NAME --kind tutorial2d`.

- **Entities:** placed and repeated things (props, pickups, enemies, lights) are entities in a `ve.Ent_World`:
  `ve.ent_spawn_scene` turns every node of the level (prefab instances included) into one, game code adds its
  components with `ve.ecs_add` and walks them with `ve.ecs_each2`. Same model in 2D and 3D: docs/ENTITIES.md.
  Behaviours: register Odin procs by name (`ve.ent_behaviour_register`) and name them in a node's `behaviour`
  prop in Studio; they read their settings from the node's props.
- **Models and animation (3D):** `ve.r3d_model_load("assets/hero.glb")` loads meshes, PBR materials, skins and
  every animation; `ve.gl3d_model_upload` + `ve.gl3d_pbr_draw_model` draw it; `ve.r3d_anim_*` (crossfades) or
  `ve.r3d_anim3d_*` (state machine, blend spaces, layers, events) animate it. Mixamo clips: docs/MIXAMO.md.
  The quickest way to a walking figure is `ve.r3d_character_init` / `ve.r3d_character_step` (character3d.odin):
  idle, walk, run and jump from a capsule controller, feet on the ground. The 3D template's hero uses it on
  `assets/character.glb`; replace that file with your own rigged model.
- **Collision (3D):** add level triangles with `ve.r3d_world_add_mesh`; the capsule controller is `ve.r3d_kcc_*`;
  rays and sweeps: `ve.r3d_raycast`, `ve.r3d_sweep_capsule`.
- **2D:** tile collision `ve.body_move` (slopes, one-way platforms), platformer feel `ve.platformer_update`,
  camera `ve.camera2d_*`, rooms and doors `ve.room_*`, particles, parallax.
- **Particles (3D):** `ve.r3d_emitter_make(ve.r3d_particles_fire(), pos)` (also smoke, sparks, dust, rain,
  snow, glow, or your own `ve.R3D_Emitter_Def`), `ve.r3d_emitter_step` each frame, `ve.gl3d_particles_submit`
  before `ve.gl3d_end_frame`.
- **Sound:** `ve.audio_load_sound` / `ve.audio_play_sound_at` (positional), music with `ve.audio_play_music_fade`.
- **Sound check:** generated effects in a few lines with `ve.Game_Sfx` (`game_sfx_add` / `_play` / `_music`; each genre
  starter's `audio.odin` is an example). Run any game with `VOIDENGINE_AUDIO_CHECK=1 SDL_VIDEODRIVER=offscreen
  SDL_AUDIODRIVER=dummy` to list every registered sound with its peak and RMS level (fails on clipping, silence or
  a file that did not load); the engine's `tools/audio-check.sh` does that for every template, starter and sample.
- **AI:** `ve.nav_mesh_*` (navmesh from level geometry, `ve.Nav_Agent`), `ve.nav_*` (grid A*, flow fields), `ve.perception_*`, `ve.bt_*` (behaviour trees), `ve.crowd_step`.
- **Levels in Studio:** `make edserver` in the engine, then open the game folder in Studio (README "Studio").

The full API is docs/ai/API.md; the state of every system is docs/GAME-READY.md.

## 5. Ship it

```sh
make package           # dist/mygame-<version>-linux-x86_64.tar.gz + .sha256, then runs it unpacked from another directory
make package-windows   # dist/mygame-<version>-windows-x86_64.zip, cross-built on Linux (smoke under Wine if installed)
```

The archive holds the release executable, `assets/`, README/LICENSE/ASSETS and the engine licence. The Linux
executable uses the system SDL2 libraries; the Windows zip carries the SDL DLLs and their licences. Details,
pinned inputs and icons: docs/PACKAGING.md.
