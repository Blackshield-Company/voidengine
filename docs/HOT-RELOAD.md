# Hot reload of game code

A game can run its code from a shared library and swap in a rebuilt one while it runs, keeping its state: the
simulation, entities, camera, GPU resources, menus and sounds carry on from the same frame. Linux only (the
engine loads `.so` files); release builds and packages are unchanged and do not use it.

Two 3D games use it: the 3D template (`templates/game`, so every 3D game made with `tools/new-game.sh`) and the
Dusk Chapel sample (`examples/dusk_chapel`).

## Use it

```
make hot          # builds the game and game.so, starts the game with --hot
# edit game.odin / render.odin, then in another terminal:
make game.so      # the running game picks up the new code on its next frame ("Code reloaded (N)")
```

`make reload-check` and `make hot-check` prove it without a person at the keyboard (both run in the engine gate:
the template's in `make templates-check`, Dusk Chapel's from the gate script):

- `reload-check` builds the code twice (`-define:HOT_CODE_VERSION=1` and `=2`), runs the simulation on build 1,
  swaps to build 2 halfway and checks it ends exactly where a straight run of the same input ends. No window.
- `hot-check` does the same in the real game loop: the window opens (offscreen through `SDL_VIDEODRIVER=offscreen`
  unless you set another driver), scripted input plays on build 1, the game asks the engine to load build 2
  mid-run (`Engine.hot_reload_request`), and the frame after the swap is saved to a PPM with the reload notice.

## How it works

- `EngineConfig.enable_hot_reload` + `game_so_path`: each frame the engine checks the library's modification time
  (or takes `Engine.hot_reload_request`), copies it to a temp path, loads it, and only then retires the old one
  (a half-written or broken library leaves the running code in place).
- The library exports `game_init`, `game_update`, `game_render`, `game_shutdown`, `game_handle_event`, and for
  state that survives, `game_memory_size` and `game_hot_reloaded`. When both builds report the same
  `game_memory_size`, the engine keeps `Engine.user_data` and calls `game_hot_reloaded` on the new code. When the
  size changed (a field was added to `Game`), the old code's `game_shutdown` frees its state and the new code's
  `game_init` starts fresh.
- `EngineConfig.hot_reload_keep_old`: replaced libraries stay mapped (a few MB each, development only), so strings,
  constant tables and procs that the state still points at stay valid until the new code has re-bound them.
- The library carries its own copy of the engine package. `engine_game_module_attach(e)`, called first in
  `game_init` and `game_hot_reloaded`, loads the OpenGL entry points into that copy. Allocations go through the
  host's context, so memory moves freely between builds.
- Odin runs a library's `main` when it is loaded; the game's `main` starts with
  `when ODIN_BUILD_MODE == .Dynamic { return }` so loading `game.so` does not start a second game.

## What a game must do

Keep state in `Game` (and the simulation struct inside it), not in package variables. After a reload, redo what
points into the code: the template's `game_rebind` / `sim_rebind`. Entity behaviours are the common case: entities
hold behaviour names, the registry holds procs, so `sim_rebind` calls `ent_behaviour_registry_clear` and registers
again (Dusk Chapel does this for the relic's `spin` and `bob`).

Not shared with the library's engine copy: mounted asset packs (hot reload is for development with loose files),
custom looks registered at run time (`r3d_look_register`), `gl3d_tex_compression` / `gl3d_tex_cache_dir`. Set them
again in `game_hot_reloaded` if the game uses them.
