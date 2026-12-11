# AGENTS.md: a game built on Void Engine

Copy this file into your game's repository root and fill in the blanks.

## Layout
- `main.odin` (package main): `ve.engine_init`, your scenes, the frame loop. Import the engine as
  `import ve "../voidengine/src/core"` (or your vendored path).
- `assets/`: your assets; third-party ones listed with URL, author, licence and sha256 (never commit what a fetch
  script can download).
- `scenes/*.vscene.json`: editor documents (docs/EDITOR-PROTOCOL.md in the engine).

## How to work here
- Engine API: the engine's `docs/ai/API.md`; conventions: `docs/ai/CONVENTIONS.md`.
- Build: `odin build . -out:game` (add `-o:speed` for benches). Check: `odin check . -no-entry-point`.
- Tests: `odin test tests/` if the project has them; keep simulation deterministic (fixed step, seeded rng).
- Editor and agents: serve your document with the engine's `edserver --root .`, or add a live link
  (`ve.ed_link_open` + `ve.ed_link_poll` once per frame, bind your nodes through `Ed_Proto.on_change`, publish live
  state with `ve.ed_mirror_set_transform`). Then the engine's MCP server can `link_attach` to your game and edit it
  with undo.

## Project facts (fill in)
- Genre / camera:
- Target FPS and resolution:
- Commands to run before committing:
