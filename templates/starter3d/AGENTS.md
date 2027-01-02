# AGENTS.md: a game built on Void Engine

Created by the engine's `tools/new-game.sh --kind __KIND__` (a 3D genre starter); fill in the project facts at the
bottom.

## Layout
- The `.odin` files (package `__NAME__`) are the engine sample this starter was copied from, renamed:
  `main.odin` reads the arguments (`--seed N` runs the headless autopilot check, `--shot FILE` renders one frame
  offscreen) and opens the window otherwise; most starters keep the simulation (fixed step, deterministic from the
  seed, save/load) in `game.odin` and the window, input, drawing and HUD in `render.odin`. See README.md.
- The engine is the `voidengine` collection: `import ve "voidengine:core"`, with `VOIDENGINE` in the Makefile
  pointing at the engine checkout.
- Art and sound are generated in code; files you add go in `assets/`, third-party ones listed in `ASSETS.md` with
  URL, author, licence and sha256 (CC0 or self-made).

## How to work here
- Engine API: the engine's `docs/ai/API.md`; conventions: `docs/ai/CONVENTIONS.md`; walkthrough:
  `docs/GETTING-STARTED.md`; what each genre starter shows: `docs/GENRES.md`.
- `make check` (type check), `make smoke` (build + headless autopilot on two seeds, exit 1 if an invariant breaks),
  `make shot` (one frame rendered offscreen by the 3D renderer to shot.ppm (SDL_VIDEODRIVER=offscreen)), `make run`.
- Packaging: a starter has no `make package` yet. The engine's `tools/package.sh` wants an `assets/` folder and a
  `--smoke N` run; add those, then copy the `package` / `package-windows` targets from the engine's
  `templates/game2d/Makefile` (docs/PACKAGING.md).
- Keep the simulation deterministic (fixed step, seeded `ve.rng_*`) so the seeded runs, replays and tests stay exact.

## Project facts (fill in)
- Genre / camera:
- Target FPS and resolution:
- Commands to run before committing: `make check && make smoke`
