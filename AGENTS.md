# AGENTS.md: working on Void Engine

Void Engine is an Odin + SDL2 engine (2D and a 3D renderer on OpenGL 3.3 with a Vulkan backend in progress). It is
realistic and universal: any genre, with the mood of a game set by look presets (docs/RENDERING-LOOK.md), so keep
engine code and names genre neutral and game-specific content in examples, samples and game repos.
Read this first, then [docs/ai/CONVENTIONS.md](docs/ai/CONVENTIONS.md) and the generated API reference
[docs/ai/API.md](docs/ai/API.md).

## Map
- `src/core/`: the engine (package `voidengine`). Editor document and protocol: `editor_cmd.odin`,
  `editor_proto.odin`, `editor_link.odin` (live link), `editor_mirror.odin` (scene mirror).
- `examples/templar_valley/`: the 3D reference game (riding, on-foot, realistic tier, live link). `examples/dusk_chapel`,
  `ashen_keep`, `neon_relay`: vertical slices with their own Makefiles (`make smoke package`). Other examples are
  2D demos and genre samples (`make samples`); most are also `tools/new-game.sh --kind` starters (kinds: the
  Makefile's `STARTERS2D` / `STARTERS3D`). Round flow, result screen and scripted input for starters:
  `src/core/game_flow.odin`.
- `tools/edserver` (editor document server, stdio), `tools/voidmcp` (MCP server), `studio/` (Tauri editor).
- Entities: `Ent_World` (`entity.odin` on the sparse-set ECS `ecs.odin`) is the one entity model for 2D and 3D
  games; scenes spawn into it ([docs/ENTITIES.md](docs/ENTITIES.md)).
- Crash / bug reports: `src/core/report.odin` (`voidengine-report-*.txt` on a crash, `--dump-report`,
  `VOIDENGINE_REPORT=1`); every template and starter calls `report_start` first in `main`.
- `tests/`: `make test`. `docs/`: design docs (ENTITIES, GAME-READY, EDITOR-PROTOCOL, EDITOR-ROADMAP, RENDERING-LOOK, RENDERING-ROADMAP,
  GENRES, TOOLCHAIN, CINEMATICS, AUTO-QUALITY, PROBE-GI).

## Driving the engine as an agent
Use the MCP server ([docs/ai/MCP.md](docs/ai/MCP.md)): `make voidmcp && ./voidmcp --root .`. Start with
`scene_summary`; `play` templar_valley to edit the running game; prove changes with `screenshot` + `image_check`,
`run_tests`, `replay_check` and `gate_check` before reporting success. Every edit you make is one undo step.

## Commands
```sh
make check            # odin check every package
make test             # engine tests
make templar_valley && ./templar_valley --fixture all   # 8 headless routes must PASS
make samples          # genre samples, two seeds each
make studio-check     # studio TypeScript + lint (after npm ci in studio/)
python3 tools/gen_api_ref.py   # regenerate docs/ai/API.md after API changes
```

## Rules
- Keep the public API backward compatible; see CONVENTIONS.md.
- Never commit secrets or third-party binaries; API keys come from environment variables only.
- GPU windows open real windows: do not run games or `--help` in automation unless the environment allows windows.
