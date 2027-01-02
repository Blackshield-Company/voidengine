# Dusk Chapel

A 3D vertical slice on [Void Engine](https://github.com/Blackshield-Company/voidengine) (Odin + SDL2), made with the
engine's `tools/new-game.sh`; it lives in the engine repo as a sample (`examples/dusk_chapel`) and still consumes the
engine the way an outside game does.

A templar crosses a meadow at dusk, fights the chapel's guardian, and takes the relic from the altar. In under ten
minutes of code reading you can see every engine layer a game needs: a Studio scene (`scenes/level.vscene.json`,
spawned into entities, docs/ENTITIES.md) built from placed prefabs (`prefabs/`: fir, boulder and fern instances, the boulders with `collide` overrides),
the KCC and collision (heightfield, the chapel's own geometry), melee attacks, health, a foe brain, a once-trigger
pickup into an inventory, a navmesh the guardian paths on (built from the level's collision, cached in the
data dir by a geometry hash), save slots, the templar_dusk look (cascaded shadows, sky, fog, IBL, candles), skinned
animation, generated sound and music through mixer buses, and HUD bars and notices.

```sh
make assets     # fetch the CC0 assets (verified by sha256) and build the chapel in Blender (headless)
make bake       # bake the lighting the level places (chapel volume, nave probe; docs/BAKING.md), part of make assets
make smoke      # build, then let an autopilot play the slice headless and check it (a save/load replay, and a
                # nav trial: the guardian paths around a boulder to the player, twice, identically)
make run        # play
make shots      # one frame per moment of the slice into shots/
make package    # dist/dusk_chapel-<version>-linux-x86_64.tar.gz, checked by running its smoke from another directory
make package-windows   # dist/dusk_chapel-<version>-windows-x86_64.zip, cross-built here; smoke under Wine when installed
```

Controls: WASD / left stick move, Shift run, Space jump, Q/E turn the camera. Blows: F or J / pad B a forehand cut (from the
right), G or K a backhand (from the left), T or I an overhead, V or L a thrust. R / pad Y guard (held): with W the guard goes high,
with A to the shield side, with D to the sword side, otherwise centre (the shield across the body). A guard raised just before a
blow lands parries it and opens a riposte; a held guard only blocks, and blocks cost stamina (the green bar under health) until it
breaks. F5 save, F9
load, F3 navmesh overlay (also `--nav`; `--shot FILE --at nav|overview` frames it), F4 entity labels (`--ents`), Esc quit. `--no-bake` leaves out the baked lighting.

`VOIDENGINE` in the Makefile points at the engine (default `../..`, the repo this sample lives in; a copy outside
the repo sets `make VOIDENGINE=/path/to/voidengine`). The
engine is imported as a collection: `import ve "voidengine:core"`.

- `game.odin`: the simulation (fixed 60 Hz step, no window), what `--smoke` runs.
- `main.odin`: arguments, the smoke autopilot, shot moments.
- `render.odin`: window, input (action map in `CONTROLS`), terrain, models, animation, sound, HUD.
- `ragdoll.odin`: the knights' ragdolls (drawing only, outside the simulation and its saves): the struck limb
  reacts and springs back, a death falls with its animated velocities. `showcase.odin`: `--showcase DIR`, the fight
  played by a scripted player with the play camera and HUD, every frame saved, with a `RAGDOLL` check line.
- `knight_gear.odin`: the templar kit on the King rig (from the engine's templar_valley demo).
- `assets/`: fetched and generated files (not committed); `ASSETS.md` lists sources and licences.
- `tools/fetch_assets.py`, `tools/gen_chapel.py`: asset fetch and the chapel generator.

Engine docs: `docs/GETTING-STARTED.md`, `docs/GAME-READY.md`, `docs/ai/API.md` in the engine.
