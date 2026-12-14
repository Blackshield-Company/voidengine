## Playing Shardlands

A 4X on a generated hex map. The map is the engine's biome generator (`src/core/pcg_biome.odin`,
docs/PROCGEN.md: height, moisture and temperature noise into ocean, coast, grassland, forest, desert,
tundra, hills, mountains and more) laid on a pointy-top hex grid (`src/core/grid_hex.odin`,
docs/HEX-ISO.md); resources (grain, ore, gems) sit at Poisson-disk spots. Three factions start far
apart on the largest landmass: you (the Azure League) and two rivals that play by the same rules
with the AI in `ai.odin`.

- **Loop:** Title -> Play -> a game: explore under the fog of war, found cities with settlers, grow
  them, build units, fight -> result screen (how it ended, every faction's score and cities, your
  population, gold and victories) -> Play again (a new map: game N of the seed has its own world),
  Title or Quit.
- **Win:** take every rival capital (domination), or have the best score when turn 90 ends.
  **Lose:** your capital falls (your faction goes with it), or a rival out-scores you at turn 90.
- Cities work the hexes around them: food grows the population, production builds the city's
  current order, gold adds to your treasury. Score: cities, population, claimed land, gold and victories.
- Units: Settler (founds a city at least 3 hexes from any other), Warrior, Archer (shoots 2 hexes, needs a
  clear line), Knight (3 moves). Hills and forest cost 2 moves; water and mountains are impassable.
- Attacking a city strikes its walls (its garrison adds its defence); walls struck this round do not
  mend. Walls at zero fall to a melee unit, which takes the city. Units that rest heal.

| Action | Keyboard / mouse | Pad |
|---|---|---|
| Move the cursor | arrows / W A S D, or point with the mouse | d-pad |
| Select a unit or city / order the selected unit to the cursor | Space / left click | A |
| Deselect | X / right click | |
| Next unit with moves left | Tab | Y |
| Found a city (settler) | F | X |
| City builds: warrior, archer, knight, settler | 1 2 3 4 | |
| End the turn | E / Enter | right shoulder |
| Pause | Esc | Start |
| Menus | arrows, Enter, Esc | d-pad, Start, B |

Every action can be rebound on the Controls page (saved with the Settings).

Checks: `--seed N` plays a game with the built-in pilot (the rivals' AI playing your side through the
same input frames a player gives; every invariant is checked each frame and a rerun must match), lets
the bad pilot (ends every turn) lose one, then runs the scripted input check (games until a win, Play
again, a loss, Title). `--sweep A B` plays both pilots over seeds A..B. `--shot out.bmp` renders one
frame offscreen (`--turn T`, `--menu title|pause|settings|controls`, `--result win|lose`).
