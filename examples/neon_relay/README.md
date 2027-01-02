# Neon Relay

A 2D vertical slice on [Void Engine](https://github.com/Blackshield-Company/voidengine) (Odin + SDL2) in the
engine's neon look (cyan and magenta over matte black): a merc crosses a rain-soaked rooftop into a server hall,
trades blaster fire with a security droid, climbs to the plinth and grabs the data core. Created with the
engine's `tools/new-game.sh neon_relay --kind 2d`; it lives in the engine repo as a sample (`examples/neon_relay`) and
still consumes the engine the way an outside game does.

```sh
make smoke      # build, then an autopilot plays the slice headless (fight, climb, data core, save/load replay)
make run        # play
make shots      # shots/{start,fight,core}.bmp, rendered without a window
make package    # dist/neon_relay-<version>-linux-x86_64.tar.gz, checked by running it from another directory
make package-windows   # dist/neon_relay-<version>-windows-x86_64.zip, cross-built here; smoke under Wine when installed
```

Controls: A/D or arrows move, Space jump, J (or F, K, pad B) fire, S+Space drop through gratings, F5 save, F9 load,
Esc quit.

`VOIDENGINE` in the Makefile points at the engine (default `../..`, the repo this sample lives in; a copy outside
the repo sets `make VOIDENGINE=/path/to/voidengine`). The
engine is imported as a collection: `import ve "voidengine:core"`.

- `game.odin`: the simulation (level grid, fighters, blaster bolts, droid brain, data core trigger, inventory, save
  format); fixed 60 Hz step, no window. This is what `--smoke` runs.
- `main.odin`: arguments, the smoke autopilot and the windowless shot renderer.
- `render.odin`: window, input, sounds and music, drawing, HUD, quick save/load.
- `art.odin`: the pixel sprites.

Engine features used: `platformer_update` and the collision grid, `Camera2D`, `Attack_State` (a blaster is an
attack whose active phase fires a bolt), `Health`, `Foe_Brain` (stops at range and fires), `Trigger2D`,
`Inventory`, `save_write` / `save_read`, `audio_mixer_*` with generated sounds (`.Shot`, `.Explosion`, `.Power_Up`,
`.Beep`) and `Synth_Pulse` music, the `ui_*` HUD helpers with the engine's font, `pixel_sprite_*`.

All art and audio are made in code (see `ASSETS.md`). Engine docs: `docs/GETTING-STARTED.md`, `docs/ai/API.md`.
