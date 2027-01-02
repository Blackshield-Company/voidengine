# __TITLE__

A game on [Void Engine](https://github.com/Blackshield-Company/voidengine) (Odin + SDL2, 2D), made with the engine's
`tools/new-game.sh`.

Take the five coins, then leave by the door. There is no way to lose yet: that is a good first thing to add (the
engine's `docs/TUTORIAL.md` does it).

| Action | Keyboard | Pad |
|---|---|---|
| Move | A D / Left Right | left stick / d-pad |
| Jump (hold for higher) | Space / W / Up | A |
| Drop through a plank | S + jump / Down + jump | d-pad down + A |
| Play again (after the end) | Enter | A |
| Save / load | F5 / F9 | |
| Menu | Esc | Start |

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

- `game.odin`: the level (`LEVEL`, a picture in text) and the simulation (fixed 60 Hz step, no window).
- `main.odin`: arguments, key bindings and the smoke run (`SMOKE_ROUTE`: a walk through the level; lead it anew after
  you change the level).
- `render.odin`: window, input (action map in `CONTROLS`), sound, drawing and the HUD.
- `art.odin`: the pictures: sprites as rows of letters, tiles as rectangles; no image files.
- `assets/`: files loaded at run time; list third-party ones in `ASSETS.md` (CC0 or self-made).

Engine docs: `docs/GETTING-STARTED.md`, `docs/ai/API.md`, `docs/ai/CONVENTIONS.md` in the engine.
