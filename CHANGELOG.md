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
- External game creation with `make new`: base 2D/3D/tutorial games, ten 2D genre starters and three 3D genre
  starters, all importable through the `voidengine` collection.
- Three packaged vertical slices (Dusk Chapel, Ashen Keep and Neon Relay), a large engine test suite, seeded sample
  invariants, hot reload, Linux/Windows packaging and Studio scene editing.
- Title/Pause/Settings/Controls menus across the templates and genre starters, with persistent volume/fullscreen
  settings and gameplay/menu rebinding. Headless sample and autopilot routes remain menu-free.

### Added in this menu/tester pass

- `Game_Menu` in `src/core/game_menu.odin`: a shared page stack, settings/controls persistence, gameplay and menu
  rebinding, page-name parsing and an update result that consumes open, close and release frames. New tests cover
  page contents, navigation, repeated fixed updates, capture/reset and file round trips.
- The 3D template now uses action-mapped menu navigation and supports
  `--shot FILE --menu title|pause|settings|controls`; bare `--menu` and `--controls` remain compatible. Its
  simulation no longer steps on a menu-closing frame.
- Title/Pause/Settings/Controls menus, per-game saved settings and real action-map rebinding for twinstick, tactics,
  visual novel, card battle, topdown racer, metroidvania, puzzle, roguelike, fighter, tactics3d, crpg3d and
  campaign3d. Every one accepts named offscreen menu shots without changing ordinary seeded checks.
- A 29-image offscreen evidence set covering Title and Pause for those starters, topdown and the 3D template, plus
  the template's gameplay frame.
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

### Core-engine run: append here

<!-- The parallel core-engine run can append its summary below this line without rewriting the menu/tester entries. -->

### Validation for this tester build

The current full worktree gate reports: clean package checks, **546 tests**, **8/8 Templar Valley routes**, all 2D/3D
samples and generated starters, all three vertical slices, 3D hot reload, FBX and Blender round trips, bake and
plugin checks, Neon Relay Windows packaging with Wine smoke, Studio type-check/lint and a clean secret scan.
Offscreen Title/Pause/Settings/Controls renders were also exercised for every new starter, and legacy 3D template
menu flags were checked. See TESTING for what still needs native hardware coverage.

### Known boundaries

This changelog does not mark the items in [KNOWN-GAPS](docs/KNOWN-GAPS.md) as complete. In particular, real Windows
GPU/driver validation remains a separate tester task; Wine and CI results are not native-Windows proof. Genre-depth
limitations, campaign seed 7 and the documented rendering/toolchain caveats remain visible rather than being hidden
behind the tester-build label.
