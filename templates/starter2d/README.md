# __TITLE__

A 2D __KIND__ starter on Void Engine, made with `tools/new-game.sh --kind __KIND__`.

    make run      play in a window
    make smoke    headless autopilot on two seeds; checks the game's invariants (exit 1 if one breaks)
    make shot     one frame rendered offscreen to shot.bmp

There is no `make package` yet: `tools/package.sh` in the engine wants an `assets/` folder and a `--smoke N`
run (see AGENTS.md).

The `.odin` files are the engine sample this starter was copied from (`examples/<sample>`, see
`tools/new-game.sh`). `main.odin` reads the command line and runs the headless check; most starters keep the
simulation (fixed step, deterministic from the seed, save/load) in `game.odin` and the window, drawing, lights,
particles and HUD in `render.odin` (the puzzle is one file; the roguelike and the fighter add `window.odin`;
the visual novel keeps its script in `story.odin`).
The engine is imported as the `voidengine` collection (`VOIDENGINE ?=` in the Makefile).
