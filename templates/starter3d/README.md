# __TITLE__

A 3D __KIND__ starter on Void Engine, made with `tools/new-game.sh --kind __KIND__`.

    make run      play in a window
    make smoke    headless: the AI plays on two seeds; checks the game's invariants (exit 1 if one breaks)
    make shot     one frame rendered offscreen by the 3D renderer (PBR, cascaded shadows, sky, grade) to shot.ppm

The `.odin` files are the engine sample this starter was copied from (`examples/<sample>`, see
`tools/new-game.sh`): `main.odin` reads the command line and runs the headless check, `game.odin` holds the
simulation (deterministic from the seed, save/load) and `render.odin` the window, camera, drawing and HUD.
Surfaces are generated in code (`ve.r3d_model_add_surface`); swap in glTF models and texture files as the game
grows. The engine is imported as the `voidengine` collection (`VOIDENGINE ?=` in the Makefile).
