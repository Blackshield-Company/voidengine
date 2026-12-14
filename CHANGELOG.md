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
- External game creation with `make new`: base 2D/3D/tutorial games, eleven 2D genre starters and eight 3D genre
  starters, all importable through the `voidengine` collection.
- Three packaged vertical slices (Dusk Chapel, Ashen Keep and Neon Relay), a large engine test suite, seeded sample
  invariants, hot reload, Linux/Windows packaging and Studio scene editing.
- Title/Pause/Settings/Controls menus across the templates and genre starters, with persistent volume/fullscreen
  settings and gameplay/menu rebinding. Headless sample and autopilot routes remain menu-free.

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
