# AGENTS.md: a game built on Void Engine

Created by the engine's `tools/new-game.sh`; project facts at the bottom.

## Layout
- `main.odin` (package `neon_relay`): arguments, `ve.game_enter_dir("assets")`, `--smoke` (headless simulation
  check), then the window. The engine is the `voidengine` collection: `import ve "voidengine:core"`, with
  `VOIDENGINE` in the Makefile pointing at the engine checkout.
- `game.odin`: the simulation, fixed 60 Hz step, no window or GPU; `render.odin`: window, input, drawing, HUD.
- `assets/`: run-time files; third-party ones listed in `ASSETS.md` with URL, author, licence and sha256 (CC0 or
  self-made; never commit what a fetch script can download).
- `scenes/*.vscene.json` (when used): Studio documents (the engine's docs/EDITOR-PROTOCOL.md).

## How to work here
- Engine API: the engine's `docs/ai/API.md`; conventions: `docs/ai/CONVENTIONS.md`; walkthrough:
  `docs/GETTING-STARTED.md`.
- `make check` (type check), `make smoke` (build + headless simulation check), `make run`, `make package`
  (Linux tarball, verified by running it from another directory).
- Keep the simulation deterministic (fixed step, seeded `ve.rng_*`) so `--smoke`, replays and tests stay exact.
- Editor and agents: serve a document with the engine's `edserver --root .`, or add a live link
  (`ve.ed_link_open` + `ve.ed_link_poll` once per frame); the engine's MCP server can then `link_attach`.

## Project facts
- Genre / camera: 2D side-on sci-fi action platformer (one ranged fight, one pickup); Camera2D following the
  player, bounded to the level, with trauma shake on hits.
- Target FPS and resolution: 60 Hz simulation, 480x270 logical view scaled 3x (1440x810 window).
- Commands to run before committing: `make check && make smoke && make package`.
- Look: the engine's neon palette (cyan #00E5FF, magenta #FF2BD6, matte black). Art and audio are generated in
  code (`art.odin`, `render.odin`); no third-party files.
