# __TITLE__

A 2D __KIND__ starter on Void Engine, made with `tools/new-game.sh --kind __KIND__`.

    make run      play in a window
    make smoke    headless autopilot on two seeds; checks the game's invariants (exit 1 if one breaks)
    make shot     one frame rendered offscreen to shot.bmp

`main.odin` reads the command line and runs the headless check, `game.odin` is the simulation (fixed step,
deterministic from the seed, save/load), `render.odin` is the window, drawing, lights, particles and HUD.
The engine is imported as the `voidengine` collection (`VOIDENGINE ?=` in the Makefile).
