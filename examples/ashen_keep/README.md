# Ashen Keep

A 2D vertical slice on [Void Engine](https://github.com/Blackshield-Company/voidengine) (Odin + SDL2): a templar
walks to a keep at night, fights its guard in the torch-lit hall, climbs to the dais and takes the relic. Created
with the engine's `tools/new-game.sh ashen_keep --kind 2d`; it lives in the engine repo as a sample
(`examples/ashen_keep`) and still consumes the engine the way an outside game does.

```sh
make smoke      # build, then an autopilot plays the slice headless (fight, climb, relic, save/load replay)
make run        # play
make shots      # shots/{start,fight,relic}.bmp, rendered without a window
make package    # dist/ashen_keep-<version>-linux-x86_64.tar.gz, checked by running it from another directory
make package-windows   # dist/ashen_keep-<version>-windows-x86_64.zip, cross-built here; smoke under Wine when installed
```

Controls: A/D or arrows move, Space jump, J (or F, K, pad B) attack, F5 save, F9 load, Esc quit.

`VOIDENGINE` in the Makefile points at the engine (default `../..`, the repo this sample lives in; a copy outside
the repo sets `make VOIDENGINE=/path/to/voidengine`). The
engine is imported as a collection: `import ve "voidengine:core"`.

- `game.odin`: the simulation (level grid, fighters, guard brain, relic trigger, inventory, save format); fixed
  60 Hz step, no window. This is what `--smoke` runs.
- `main.odin`: arguments, the smoke autopilot and the windowless shot renderer.
- `render.odin`: window, input, sounds and music, drawing, HUD, quick save/load.
- `art.odin`: the pixel sprites.

Engine features used: `platformer_update` and the collision grid, `Camera2D`, `Attack_State` with
`melee_rect2d`, `Health`, `Foe_Brain`, `Trigger2D`, `Inventory`, `save_write` / `save_read`, `audio_mixer_*` with
generated sounds and music, the `ui_*` HUD helpers and `pixel_sprite_*`.

All art and audio are made in code (see `ASSETS.md`). Engine docs: `docs/GETTING-STARTED.md`, `docs/ai/API.md`.
