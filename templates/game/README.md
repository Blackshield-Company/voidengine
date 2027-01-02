# __TITLE__

A game on [Void Engine](https://github.com/Blackshield-Company/voidengine) (Odin + SDL2), made with the engine's
`tools/new-game.sh`.

```sh
make smoke      # build, then run the simulation headless (no window) and check invariants
make shot       # one frame from the renderer offscreen to shot.ppm (no window)
                # (./__NAME__ --shot FILE.ppm --at SECONDS: that moment of the smoke route)
make run        # play
make package    # dist/__NAME__-<version>-linux-x86_64.tar.gz, checked by running it from another directory
make package-windows   # dist/__NAME__-<version>-windows-x86_64.zip, cross-built on Linux (docs/PACKAGING.md in the engine)
```

`VOIDENGINE` in the Makefile points at the engine checkout (override: `make VOIDENGINE=/path/to/voidengine`). The
engine is imported as a collection: `import ve "voidengine:core"`.

- `game.odin`: the simulation (fixed 60 Hz step, no window), what `--smoke` runs.
- `render.odin`: window, input (action map in `CONTROLS`), drawing and the HUD.
- `assets/`: files loaded at run time; list third-party ones in `ASSETS.md` (CC0 or self-made).
  `assets/character.glb` is the hero: Quaternius' King, CC0, 24 clips (idle, walk, run, punch, roll, ...). Put
  your own rigged glTF there (or change `HERO_FILE`); `ve.r3d_character_init` in `render.odin` takes a rig when its
  bones or clips have other names.

Engine docs: `docs/GETTING-STARTED.md`, `docs/ai/API.md`, `docs/ai/CONVENTIONS.md` in the engine.
