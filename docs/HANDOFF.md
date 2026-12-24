# Handoff: starting a game on Void Engine

This page is for a developer picking up the engine to make a game. It covers building from a clean clone, making a
game of any kind, the editor (Studio) workflow, which starter to begin from, testing and packaging, and the gaps
that matter. Everything linked here is in the repository.

## 1. Build from a clean clone

**Linux** (x86_64). Install SDL2, SDL2_image, SDL2_mixer, clang, make and git, then the pinned Odin release named in
[`.odin-version`](../.odin-version). Every `make` checks the Odin version first and prints the download link when it
differs. The exact commands per distribution, with the checksum, are in [QUICKSTART](QUICKSTART.md#2-install-the-pinned-odin-and-the-system-libraries).

```sh
git clone https://github.com/Blackshield-Company/voidengine
cd voidengine
make odin-version   # the pinned toolchain, or the link to it
make check          # odin check every package
make test           # engine tests, headless
make samples        # every genre sample, headless on two seeds, plus one offscreen 3D frame each
```

The sample runs need no desktop window, but the offscreen 3D captures still need working OpenGL drivers.

**Windows** (x64). Install Git for Windows (Git Bash runs the scripts), the Visual Studio Build Tools ("Desktop
development with C++") and the pinned Odin Windows zip, which already has SDL2 and cgltf. There is no `make`; from
Git Bash:

```sh
bash tools/windows/ci-build.sh   # check every package, build the examples, samples and tools into build-win/
odin test tests/                 # engine tests
```

Windows packages of a game are cross-built from Linux (`make package-windows`, below). The toolchain pin and the
Windows inputs are described in [TOOLCHAIN](TOOLCHAIN.md).

## 2. Make a game

```sh
make new NAME=mygame KIND=openworld            # ../mygame, its own git repository
make new NAME=mygame KIND=fps DIR=~/games/mygame TITLE="My Game" NOGIT=1
tools/new-game.sh mygame --kind voxel --title "My Game"   # what make new wraps
```

Every kind in the Makefile's `KINDS` works (44 today): the `3d`, `2d` and `tutorial2d` templates, 20 2D genre
starters and 21 3D genre starters. A starter is a working game copied from its sample under `examples/`, with its
autopilot and invariant checks. It gets your name, title, window app id and save folder. Every new game also gets
`scenes/main.vscene.json`, the editor scene of its kind (section 3), and `make edserver` (the document server Studio
starts).

In the game folder:

```sh
make build && ./mygame          # play (title menu first; Esc pauses)
make smoke                      # headless run on two seeds: prints SMOKE ... OK
make shot                       # one offscreen frame to shot.ppm (3D) or shot.bmp (2D)
make check                      # type check only (odin check)
```

Where the code goes (`game.odin` for the simulation, `render.odin` for drawing and the HUD, `menus.odin`,
`main.odin`) is in [GETTING-STARTED](GETTING-STARTED.md#3-where-things-go).

## 3. The editor

Studio (`studio/`) is a desktop app (Tauri). It also runs in a browser against the same engine through
`tools/studio-web.py`. Build it once:

```sh
cd studio && npm ci && npm run build && cd ..
make studio-check                                   # type-check and lint
cd studio && npm run tauri:dev                      # the desktop editor
env -u LD_LIBRARY_PATH python3 tools/studio-web.py --project ../mygame   # or http://127.0.0.1:47900/
```

- **Open.** Open the game folder (or pass `--project DIR`). Studio starts the game's document server and loads
  `scenes/main.vscene.json`. File > New project lists every kind and creates the game with `tools/new-game.sh`,
  then opens it.
- **Place.** `+ Node`, or Edit > Place component node, which places a node with one component. The scene view
  selects, drags with snap and frames. Every edit is one undo step (Ctrl+Z / Ctrl+Shift+Z).
- **Inspect.** The Inspector shows the node's transform, then one box per component with typed fields: bool,
  number (drag to scrub; one scrub is one undo step), choice, text, vec3. You can add a component by category and
  remove one. There are 42 components for the engine's systems: game flow, health, abilities, inventory,
  crafting, dialogue, AI, perception, navigation, 2D / 3D bodies and joints, vehicles, flight, characters,
  animation, cinematics, cameras, time of day, weather, sky, lights, procgen, render settings, instancing,
  crowds, formations, net sessions, lobbies, world streaming, cells, water, voxels, destruction, mods, scripts,
  sound and 2D sprites / tilemaps ([EDITOR-PROTOCOL](EDITOR-PROTOCOL.md#components-and-project-kinds)).
  A component is typed data on the node, saved with the scene. Your game reads it with `ve.scene_doc_load` and
  `ve.scene_doc_*` on the `"<component>.<field>"` keys.
- **Render settings.** The Render tab edits the scene's Render node and Environment node:
  - quality: auto, with a start / min / max tier, or a fixed tier;
  - probe GI and reflections;
  - shadows;
  - exposure, auto exposure, bloom, tone map, AO, saturation and vignette, all relative to the game's look;
  - the cinematic path, instancing and GPU cull;
  - the sky look, the sun (the look's, custom angles or the clock), fog, atmosphere, clouds, time of day and
    weather.

  When a game is attached, the tab also shows the live stats. The edits are undoable and saved with the scene;
  every 3D starter reads them at start (section 4).
- **Play.** Play builds the game (`make build`) and runs it. Rebuild + restart, and Hot reload (it watches the
  game's sources) rebuild and restart on save. The 3D template also reloads its code in place from a terminal
  (`make hot`, then `make game.so` after an edit; [HOT-RELOAD](HOT-RELOAD.md)).
  The Engine frame tab renders one frame of the game offscreen with the current settings.
- **Plugins.** `*.plugin.json` in the project adds palette commands that run in the document server, each one an
  undo step ([EDITOR-PLUGINS](EDITOR-PLUGINS.md)); `make plugin-check` runs the example `templar_tools`.
- **Scripting the editor.** Studio accepts `--project DIR --scene FILE --select NAME --tab TAB
  --panel inspector|render|new_project`, the same flags in the browser mode. The document server speaks a JSON line
  protocol on stdin / stdout that any script can drive ([EDITOR-PROTOCOL](EDITOR-PROTOCOL.md)).

## 4. Graphics defaults

Every 3D starter renders through `ve.Scene_Gfx` (`src/core/render_settings.odin`):

- **Probe GI:** over the static level. Streamed worlds use `world_gi`, a grid that follows the camera over the
  loaded cells.
- **A live reflection probe:** captured a face at a time.
- **The auto quality governor:** it picks a tier from the frame time, starting at High and moving between
  Performance and Ultra; each tier sets the look quality and the probe and reflection settings. Ultra takes the
  epic path (screen-space GI) when `cinematic` is on.
- **The R3D look:** the game's own, with the scene's multipliers on top.

Shots hold the start tier, so a shot is the same on every run. From the command line, `--gi off`, `--refl off`,
`--quality low` (or `auto`) and `--scene FILE` override the scene. tactics3d keeps its own GI module (the
reference integration, [PROBE-GI](PROBE-GI.md)); its defaults come from the same settings. The tiers and the
governor are described in [AUTO-QUALITY](AUTO-QUALITY.md) and the looks in [RENDERING-LOOK](RENDERING-LOOK.md).

## 5. Which starter to start from

| You are making | Kind | Sample it copies | Online |
|---|---|---|---|
| A third-person 3D game from a blank level (blocks in the editor), with an animated character | `3d` | templates/game | |
| A 2D platformer | `2d` (`tutorial2d`: the tutorial's finished game) | templates/game2d | |
| Top-down action RPG with abilities, bag and quests | `topdown` | topdown_rpg | |
| Twin-stick shooter | `twinstick` | twinstick | |
| Turn-based tactics (2D) | `tactics` | tactics | |
| Visual novel | `novel` | visual_novel | |
| Card battler | `cards` | card_battle | |
| Top-down racing | `racer` | topdown_racer | |
| Metroidvania | `metroidvania` | metroidvania | |
| Match-3 puzzle | `puzzle` | puzzle | |
| Roguelite | `roguelike` | roguelike | |
| Fighting game with rollback | `fighter` | fighter | rollback netcode |
| Vertical shooter / bullet hell | `shmup` | shmup | |
| Rhythm game | `rhythm` | rhythm | |
| 2D physics puzzle | `physpuzzle` | physpuzzle | |
| 4X on a hex map | `fourx` | fourx | |
| Farming / life sim with seasons and weather | `farm` | farm | |
| Tower defense | `towerdef` | towerdef | |
| Colony sim | `colony` | colony | |
| MOBA | `moba` | moba | yes (listen server) |
| Auto battler | `autobattler` | autobattler | yes (listen server) |
| Co-op wave survival | `coop` | coop | yes (listen server) |
| Squad tactics with cover (3D) | `tactics3d` | tactics3d | |
| Party RPG with dialogue | `crpg` | crpg3d | |
| Mercenary campaign on an overworld | `campaign` | campaign3d | |
| Arena shooter | `fps` | fps_arena | |
| Arena shooter, client-server | `fpsonline` | fps_arena | yes |
| 3D lap racing | `racer3d` | kart_racer | |
| RTS skirmish | `rts` | rts_skirmish | |
| RTS in lockstep | `rtsonline` | rts_skirmish | yes |
| Sports (five-a-side football) | `sports` | futsal | |
| Rigid-body physics game | `physics` | physics3d | |
| Third-person stealth | `stealth` | stealth_yard | |
| Flight / space course | `flight` | flight | |
| Hundreds of instanced enemies | `horde` | horde | |
| City builder | `city` | city | |
| Open-world action on a streamed island | `openworld` | wilds | |
| Survival crafting | `survival` | castaway | |
| Space trading at planetary scale | `space` | starlane | |
| Loot and extract | `extraction` | ashfall | |
| Block sandbox (dig and build) | `voxel` | beacon_isle | |
| Vehicle combat with destructible walls | `arena` | wreckyard | |
| A game built to be modded | `modkit` | modkit | |

[GENRES](GENRES.md) says what each starter shows and which engine systems it uses. The systems have their own
docs: [ABILITIES](ABILITIES.md), [PHYSICS3D](PHYSICS3D.md), [VEHICLES](VEHICLES.md), [ONLINE](ONLINE.md),
[OPEN-WORLD](OPEN-WORLD.md), [VOXELS](VOXELS.md), [DESTRUCTION](DESTRUCTION.md), [MODDING](MODDING.md) and the
rest of `docs/`.

## 6. Testing and packaging

In a game folder, `make check` runs `odin check`, `make smoke` plays headless and tests the game's invariants, and
`make shot` renders one frame; `make check smoke shot` runs all three. A starter's `--seed N` also runs a scripted
input check that wins, restarts and loses through the
game's own bindings.

In the engine folder:

| Command | What it checks |
|---|---|
| `make check` | `odin check` of the engine, tools and every example |
| `make test` | the engine tests (headless) |
| `make samples` | every genre sample on two seeds, plus an offscreen frame for the 3D ones |
| `make templates-check` | `make new` for every kind, then `check smoke shot` in each, plus `make editor-check` |
| `make editor-check` | every kind made and opened as Studio does: load its scene, place / edit / undo / redo a node of every component, refusals, save, reload |
| `make plugin-check` | the example editor plugin end to end |
| `make studio-check` | the Studio type-check and lint |

[TESTING](../TESTING.md) is the full tester matrix, with the issue template.

Packaging ([PACKAGING](PACKAGING.md)): the `3d` and `2d` templates have `make package`, which builds
`dist/NAME-VERSION-linux-x86_64.tar.gz`, and `make package-windows`, which cross-builds a Windows x64 zip.
`PACK=1` puts the assets in one data file. The genre starters have no package target yet: copy the two
targets from `templates/game/Makefile` (3D) or `templates/game2d/Makefile` (2D).

## 7. Gaps that matter

The full list is [KNOWN-GAPS](KNOWN-GAPS.md). The ones you will meet first:

- **Components are data.** The starters build their actors and systems in code; of the scene's components they
  read the render and environment ones only. Moving the Player node in `scenes/main.vscene.json` does not move
  the spawn, except in the `3d` template, whose `scenes/level.vscene.json` is the level. Read your own
  components with `ve.scene_doc_*`.
- **Render edits apply on the next run.** The Render tab saves to the scene; the game reads it at start. An
  attached game only streams stats.
- **Probe GI is static per level.** Moving actors receive GI but do not cast it.
- **Vulkan** has neither the realistic look nor instanced mesh batches nor GPU culling. Everything above is
  OpenGL ([VULKAN-PORT](VULKAN-PORT.md)).
- **Starters have no packaging targets**, and their art is in code (no `assets/` folder).
- **Studio's scene view** shows the document as boxes and labels, not the game's renderer. The Engine frame tab
  renders a real frame on demand.
