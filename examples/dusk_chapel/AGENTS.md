# AGENTS.md: a game built on Void Engine

Created by the engine's `tools/new-game.sh`; fill in the project facts at the bottom.

## Layout
- `main.odin` (package `dusk_chapel`): arguments, `ve.game_enter_dir("assets")`, `--smoke` (headless simulation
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
- Genre / camera: third-person melee action slice, orbit camera behind the player.
- Target: 60 FPS at 1080p on the Medium quality tier (OpenGL), templar_dusk look.
- Assets: `make assets` (fetch + Blender chapel) before the first build; never commit `assets/fetched` or `assets/generated`.
- Commands to run before committing: `make check && make smoke` (the smoke must print OK).
