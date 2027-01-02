## Playing Hollowmere

A colony sim. Five settlers make camp in a seeded valley drawn from the engine's biome map
(`src/core/pcg_biome.odin`: water, forest, hills, grassland, snow on the heights). The environment
kit (`src/core/env_time.odin`, `src/core/env_weather.odin`, docs/ENVIRONMENT.md) runs a year on it:
an hour passes every three seconds, each season lasts four days, the day-night tint and the glow of
the camp fire and heaters follow the sun, rain and snow fall over the view, rain and wind beds play
through the mixer. You do not steer the settlers: you give orders, and each settler chooses what to
do from their needs and the open orders, walks there over the grid and carries what they make to
the camp.

- **Loop:** Title -> Play -> a colony: order trees chopped and rock mined, lay out farm plots, beds
  and heaters; the settlers pick berries on their own -> result screen (wood, stone and food
  gathered, meals, beds and heaters, who died of what) -> Play again (a new valley: game N of the
  seed has its own land and weather), Title or Quit.
- **Win:** the first morning of the second spring (day 16) with at least three settlers alive.
  **Lose:** fewer than three settlers alive.
- Needs: food falls through the day (a meal from the camp store restores it), rest falls while
  awake (a bed restores it faster than the ground), warmth falls in the cold: winter, snow and
  rain, and autumn nights. A lit heater warms everyone within 3.5 tiles and burns one wood from the
  store every two hours while someone is by it. A settler with no food, no warmth or no rest loses
  health; at none they die.
- Settlers choose, in order: carry what they hold to the camp, eat when hungry, warm up when cold
  and a heater burns, sleep at night (a free bed, else by the fire), the nearest open order, pick
  ripe berries, or wait by the fire.

| Order | On | Gives |
|---|---|---|
| Chop | a tree | 5 wood |
| Mine | rock | 3 stone |
| Farm plot | open ground | a plot: sown in spring and summer, ripe after 40 hours, 4 food |
| Bed | open ground | a bed (8 wood) |
| Heater | open ground | a heater (6 stone), burns wood when cold |
| Clear | an ordered tile | takes the order off |

Berry bushes give 2 food and fruit again 30 hours later (not in winter).

| Action | Keyboard | Pad |
|---|---|---|
| Move the cursor (held: repeats) | arrows / W A S D | d-pad |
| Give the order on the cursor tile (held while moving: paints it) | Space / E | A |
| Next / previous order | Tab / Q, Left Shift | Y, X |
| Speed (x3) on / off | F | right shoulder |
| Pause | Esc | Start |
| Menus | arrows, Enter, Esc | d-pad, Start, B |

Every action can be rebound on the Controls page (saved with the Settings).

Checks: `--seed N` plays a colony with the built-in pilot (through the same input frames a player
gives; every invariant is checked each frame; a rerun must match), lets the bad pilot (gives no
orders: no heaters for the winter) lose one, then runs the scripted input check (colonies until a
win, Play again, a loss, Title). `--sweep A B` plays both pilots over seeds A..B. `--shot out.bmp`
renders one frame without a window: `--day D --hour H` (the pilot plays to then), `--weather
clear|cloudy|rain|storm|snow|fog`, `--menu title|pause|settings|controls`, `--result win|lose`.
