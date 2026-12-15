# Modding

Runtime mods change a running game: they override the JSON data it reads and add rules with scripts. The scripts
run on the engine's own small, sandboxed language under hard budgets. Engine code: `src/core/script.odin` (the
language and the VM) and `src/core/mod.odin` (mods, load order, data patches, the runtime). Tests:
`tests/test_script.odin`, `tests/test_mod.odin`. Starter: `--kind modkit` (examples/modkit, "Wisp Keep", with the
example mod `mods/ember_rules`).

Runtime mods are separate from editor plugins ([EDITOR-PLUGINS.md](EDITOR-PLUGINS.md)). Plugins extend the
editor; mods change a game while it runs, and ship to players.

## A mod

A mod is a folder, or a `.vpak` archive (`tools/vpak`, `asset_pack.odin`), with a `mod.json` at its root:

```json
{
    "format": 1,
    "id": "ember_rules",
    "name": "Ember rules",
    "version": "1.0.0",
    "description": "Hotter, faster wisps and a fifth wave ...",
    "depends": ["base_rules>=1.0"],
    "after": ["other_mod"],
    "before": ["late_mod"],
    "priority": 0,
    "data": {"game.json": "data/game.json"},
    "scripts": ["scripts/rules.vsc"]
}
```

| Field | Meaning |
|---|---|
| `format` | 1 |
| `id` | 1-64 lower-case letters, digits, `_`, `-`, `.`. Unique among the mods. |
| `version` | `major.minor.patch` (fewer parts are fine). |
| `depends` | `"id"` or `"id>=1.2"`. A missing, switched off or too old dependency turns this mod off (reported). |
| `after` / `before` | Load after / before these mods when they are active. |
| `priority` | Among mods free to go in any order, lower loads first, then by id. |
| `data` | Game data name -> a JSON file in the mod: a merge patch over that file of the game. |
| `scripts` | Script files run in this order. |

### Data patches

`mod_data(set, "game.json", base)` applies every active mod's file for that name over the game's own JSON, in load
order, as a JSON merge patch:
- objects merge key by key;
- `null` deletes a key;
- anything else (numbers, strings, arrays) replaces the value.

When two mods set the same key to different values, that is a conflict: the later mod wins and `Mod_Set.conflicts`
names both. A mod file that is not valid JSON is skipped and reported, and the mod is marked broken.

### Discovery, switches, order

- `mod_set_scan(&set, dir)` reads every sub-folder of `dir` with a `mod.json` and every `*.vpak` that holds one.
  A bad manifest marks that mod broken, with the reasons, and the rest load.
- `mod_enable(&set, id, on)` is the player's switch. `mod_config_write` / `_read` keep the switches in a small JSON
  file (put it in the game's data folder).
- Load order: dependencies and after / before first, then priority, then id. Missing dependencies, duplicate ids
  and cycles turn the mods involved off. Every problem goes to `Mod_Set.report` and to the mod's own `problems`.
- `mod_find(&set, id)`, `Mod.state` (`Ok`, `Disabled`, `Broken`, `Missing_Dependency`, `Duplicate`, `Cycle`).

## Scripts

```
# a comment
let waves = 0                     # a script global
fn bonus(n) { return n * 10 }     # a function
on wave(n) {                      # an event handler: the game (or emit) fires it
    waves = waves + 1
    $score = $score + bonus(n)    # $name: a game variable
    if n % 5 == 0 { say("Boss wave " + str(n), 3) } elif n > 20 { log("late") } else { }
    let i = 0
    while i < 3 { i = i + 1  if i == 2 { continue } }
}
every("tick", 0.5)                # top-level code runs once when the mod loads
on tick() { $ticks = $ticks + 1 }
```

- Values: `nil`, `true` / `false`, numbers (64-bit floats), strings.
- Operators: `+ - * / %` (`+` joins strings when either side is one), `== != < <= > >=`, `and or not`.
- Statements: `let`, assignment, `if` / `elif` / `else`, `while`, `break`, `continue`, `return`, calls.
- `fn name(args) { }` declares a function. `on event(args) { }` declares a handler. Several mods may handle the same
  event, and each mod's handlers run in load order.
- `$name` reads and writes the game's variables. An unset one reads 0, and the game can lock one read-only.
- Host functions are bound when the script compiles: calling a function the game does not offer is a compile error
  with its line, not a run-time surprise.

### What every game gives scripts

| Function | |
|---|---|
| `say(text, seconds = 3)` | Text on the game's screen. At most 8 at once, 200 bytes each, from 0.5 to 30 s. |
| `log(x)` | A line in the mod log (`Mod_Runtime.errors`, shown with the mod's id). |
| `emit(name, arg)` | Fires event `name` to every script on the next tick, and to the game (`Mod_Runtime.emitted`). At most 64 a tick. |
| `timer(name, seconds)` / `every(name, seconds)` | Fires event `name` once / repeatedly (at least 0.05 s; at most 16 timers per script). |
| `cancel(name)` | Stops a timer. |
| `time()` | Seconds since the mods loaded. |
| `abs floor sqrt min max clamp` | Numbers. |
| `str(x)`, `num(x)`, `len(s)` | Conversions and string length. |
| `rand(lo, hi)`, `randi(lo, hi)` | From the script's own generator, seeded from the game's seed and the mod: the same seed gives the same rolls. |

The game adds its own with `mod_runtime_api_add(&rt, "spawn", fn, min_args, max_args, doc)` before
`mod_runtime_load`. Inside the function, `mod_runtime_user(vm)` gives back the game state passed to
`mod_runtime_init`. A function returns `(value, "")`, or `({}, "message")` for an error that stops only that call.
The narrow API Wisp Keep gives (see examples/modkit/README.md):
- events `start`, `wave(n)`, `kill(kind)`, `hurt(amount)`, `clear(n)`;
- functions `spawn(kind, degrees)` and `count(kind)`;
- variables `$hp` (writable), and read-only `$hp_max`, `$wave`, `$waves`, `$kills`, `$alive`.

### Limits

`Script_Limits` (`script_limits_default`):

| Limit | Default | Past it |
|---|---|---|
| `instructions` per tick | 20 000 | The call stops ("instruction budget"). |
| `memory` | 64 KB of strings made per tick, and held in globals at once | The call stops. |
| `string_max` | 4096 bytes | The call stops. |
| stack / call depth | 256 values / 48 frames | The call stops. |
| `max_errors` | 8 | The VM is faulted and runs nothing more (reported "stopped after N errors"). |

Every fault (a type error, division by zero, a budget, a bad host call, a write to a
read-only variable) stops only the call that hit it. It is recorded with `file:line` and the mod's id; the host and
the other mods go on. A script that fails to compile breaks only its own mod.

## The runtime in a game

```odin
set: ve.Mod_Set
ve.mod_set_scan(&set, mods_dir)
ve.mod_config_read(&set, config_path)               // the player's switches
text, _ := ve.mod_data(&set, "game.json", BASE_JSON) // the data with every patch applied
rt: ve.Mod_Runtime
ve.mod_runtime_init(&rt, &set, &game, seed = seed)
ve.mod_runtime_api_add(&rt, "spawn", api_spawn, 1, 2, "spawn(kind, degrees)")
ve.mod_var_set(&rt, "hp", ve.script_num(100))
ve.mod_var_set(&rt, "wave", ve.script_num(0), locked = true)
ve.mod_runtime_load(&rt)

// each fixed step
ve.mod_runtime_tick(&rt, dt)                         // budgets refill, timers fire, emitted events arrive, messages age
ve.mod_runtime_fire(&rt, "kill", ve.script_str("wisp"))
hp := ve.mod_var_num(&rt, "hp")                       // read back what scripts may change
for m in rt.messages { /* draw m.text, tagged m.mod */ }
ve.mod_runtime_events_clear(&rt)

// in a window, once a frame: reload mods edited on disk
if ve.mod_runtime_poll_reload(&rt) { /* read the data again on the next round */ }
```

`mod_runtime_poll_reload` watches the mods' file times, the same way the engine's code hot reload watches its
library. When a manifest, data file or script changes, or a mod folder appears, it scans the set again (keeping
the player's switches), recompiles the scripts and keeps the game variables. The game reads the data again through
`mod_data`; Wisp Keep does that at the next round.

Stats: `rt.stats` (ticks, instructions this tick, the peak tick, calls stopped, VMs faulted, load and tick time),
`set.load_us`.

## Writing a mod for Wisp Keep

1. Copy `mods/ember_rules` to `mods/my_mod` and change `id` and `name` in `mod.json`.
2. Change numbers in `data/game.json`. Name only the keys you change, because the patch merges over the game's file.
   To change a whole wave list, give the whole array.
3. Write rules in `scripts/*.vsc`, on the game's events, with its functions and variables.
4. Run `./modkit` and press F2. The panel shows your mod, its state, what it patches and runs, any problems with
   their lines, and the script budget in use. Saving a script while a round runs reloads it.
5. Test it headless: `./modkit --mods mods --seed 1` plays the pilots with every mod in the folder. A test like
   `tests/starter_menus/test_modkit.odin` can copy the mod into a temp folder (`testutil.test_tmpdir`), break it on
   purpose and check what is reported.

To ship a mod as one file: `vpak` builds an archive of the folder (`tools/vpak`), and the game finds `*.vpak` in its
mods folder.

## Measured

On a Ryzen 7 9800X3D with an `-o:speed` build:
- the VM runs 3.05 ns an instruction with the budget check and 1.86 ns without it, so the default budget is at most
  about 61 us of script per VM per tick;
- Wisp Keep's example mod uses at most 57 instructions in a step;
- loading one mod (scan, manifest, data patch, compile) takes 48 us (p50).

## Gaps

- The language has no tables, lists or objects: scripts keep numbers and strings, and the game owns the
  structured state (spawn, count). No closures or modules.
- The budget check costs about 64 % on tight arithmetic loops (one compare per instruction). A batched check would
  be cheaper; real handlers are short, so it has not mattered yet.
- No sandboxed file or network access by design. Mods cannot carry new assets (meshes, textures, sounds) into the
  starters yet: data and scripts only.
- No mod browser or download: mods are folders and archives the player puts in place. Wisp Keep has no in-game
  switch page; the switches exist in the engine (`mod_enable`, `mod_config_*`), and the game's `--no-mods` plays
  without mods.
- Signing and trust: archives are not signed. The sandbox (no file, network or process access, the budgets) is the
  protection.
