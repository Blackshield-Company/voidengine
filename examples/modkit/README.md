## Wisp Keep

A mod kit starter: a small wave game built to be modded with the engine's runtime mods (`src/core/mod.odin`,
`src/core/script.odin`, docs/MODDING.md). Its numbers live in `data/game.json`. Mods change them with JSON
merge patches and add rules with scripts that run on the engine's sandboxed script VM, under an instruction and
memory budget per tick. The game ships with one example mod, `mods/ember_rules`, which you can copy to start
your own.

**Loop:** Title -> Play -> hold the keep wave after wave -> result screen -> Play again, Title or Quit.
**Win:** every wave held (four as shipped, five with the example mod).
**Lose:** overrun (health gone) or out of time (4:00).

Waves of wisps and brutes drift in from the rim. A strike sweeps everything within reach, and your staff then
needs a moment to recover. Anything that reaches you hurts. Once the waves start, the night cold also takes
half a point of health a second, so a long fight wears you down.

| Action | Keyboard | Pad |
|---|---|---|
| Move | W A S D, arrows | left stick |
| Strike (hold to keep striking) | Space, J | A |
| Mods panel | F2 | Back |
| Pause | Esc | Start |

Every action and axis can be rebound on the Controls page (saved in this game's per-user data folder).

### The example mod

`mods/ember_rules/mod.json` names the mod and lists what it brings:

- `data/game.json` is a merge patch over the game's `data/game.json`. It makes the wisps faster and the colour
  of embers, gives the strike a longer reach and adds a fifth wave. Objects merge key by key, `null` deletes a
  key, and anything else (arrays too) replaces it.
- `scripts/rules.vsc` adds a rule. Every fifth kill in a row heals 10 (a hit breaks the streak), and every
  second wave an ember brute joins in from a random side.

What scripts get from this game:

| | |
|---|---|
| Events | `start()`, `wave(n)`, `kill(kind)`, `hurt(amount)`, `clear(n)` |
| Functions | `spawn(kind, degrees)` puts an enemy on the rim and returns false when the keep is full. `count(kind)` returns how many are alive (all kinds with no argument). |
| Variables | `$hp` (scripts may change it). Read-only: `$hp_max`, `$wave`, `$waves`, `$kills`, `$alive` |
| Engine | `say`, `log`, `emit`, `timer`, `every`, `cancel`, `time`, `rand`, `randi`, `min`, `max`, `clamp`, `str`, `num` and the rest of the script library (docs/MODDING.md) |

A script that fails to compile breaks only its own mod, and a script that runs past its budget is stopped. In
both cases the mods panel (F2) and the log say why, and the game goes on. While a round runs, the window reloads
a mod when you save one of its files: scripts at once, data from the next round.

Command line:

    ./modkit                          play in a window (mods from mods/ beside the sources)
    ./modkit --mods DIR               another mods folder
    ./modkit --no-mods                the game as shipped
    ./modkit --seed N                 headless: the good pilot (keeps to the middle, strikes what is in reach,
                                      backs away from a crowd) must hold the keep and the bad pilot (walks to
                                      the rim and never strikes) must be overrun, with the example mod and
                                      without mods; every run twice for identical hashes; the mod check (the
                                      example mod found and active, its patch changed exactly what it names,
                                      its script compiled, healed and spawned); then the scripted input check
    ./modkit --input-check [--seed N] only the scripted input check: Title -> Play -> held -> Play again ->
                                      overrun -> Title -> Play -> pause -> Title, through the game's own bindings
    ./modkit --shot F.ppm [--size WxH] [--at SECONDS] [--view mods] [--menu title|pause|settings|controls] [--result win|lose]
                                      one frame offscreen (SDL_VIDEODRIVER=offscreen); --view mods: the mods
                                      panel the moment the example mod's brute joins the second wave

Where to change things: `data/game.json` holds the numbers. In `game.odin`, `sim_init` gives scripts their
functions and variables, `sim_step` fires the events, and the pilots live there too. `render.odin` holds the
camera, the HUD and the mods panel.
