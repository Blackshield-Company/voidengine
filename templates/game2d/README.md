# __TITLE__

A game on [Void Engine](https://github.com/Blackshield-Company/voidengine) (Odin + SDL2, 2D), made with the engine's
`tools/new-game.sh`.

```sh
make smoke      # build, then run the simulation headless (no window) and check invariants
make shot       # one frame to shot.bmp without a window
make run        # play
make package    # dist/__NAME__-<version>-linux-x86_64.tar.gz, checked by running it from another directory
make package-windows   # dist/__NAME__-<version>-windows-x86_64.zip, cross-built on Linux (docs/PACKAGING.md in the engine)
```

Render a menu with `./__NAME__ --shot title.bmp --menu title` (or `pause`, `settings`, `controls`). Bare `--menu`
still selects Pause and `--controls` selects Controls.

`VOIDENGINE` in the Makefile points at the engine checkout (override: `make VOIDENGINE=/path/to/voidengine`). The
engine is imported as a collection: `import ve "voidengine:core"`.

- `game.odin`: the simulation (fixed 60 Hz step, no window), what `--smoke` runs.
- `render.odin`: window, input (action map in `CONTROLS`), drawing and the HUD.
- `assets/`: files loaded at run time; list third-party ones in `ASSETS.md` (CC0 or self-made).

Engine docs: `docs/GETTING-STARTED.md`, `docs/ai/API.md`, `docs/ai/CONVENTIONS.md` in the engine.
