## Playing Brightacre

A farming / life sim through three seasons. Time, the calendar and the weather are the engine's
environment kit (`src/core/env_time.odin`, `src/core/env_weather.odin`, docs/ENVIRONMENT.md): an
hour passes every six seconds, each season lasts seven days, the sun sets the day-night tint (light2d
ambient from `env_ambient_2d`, lamps at the house, the bin, the well and the stall, and the farmer's
lantern after dusk), and a seeded weather machine brings clouds, rain, storms (lightning) and fog. Rain
falls over the view and waters every crop; rain and wind beds play through the mixer.

- **Loop:** Title -> Play -> a farm: buy seeds at the stall, till the field, plant, water from the can
  (fill it at the well or the pond), harvest, put the harvest in the shipping bin (sold overnight),
  sleep -> result screen (gold, crops harvested and shipped, best crop, rainy days, nights passed out)
  -> Play again (a new farm: game N of the seed has its own field and weather), Title or Quit.
- **Win:** reach 6000 gold by a morning. **Lose:** the first morning of winter (day 21) comes first.
- Crops grow one day for each night after a day they were watered (by you or by at least half an
  hour of rain). Three dry days in a row kill a crop; a crop out of its season withers when the season
  turns. Tomato and corn regrow after a harvest. The stall sells only seeds in season.

| Crop | Seasons | Seed | Days | Sells | Regrows |
|---|---|---|---|---|---|
| Turnip | Spring, Autumn | 20 | 3 | 55 | |
| Potato | Spring | 45 | 5 | 150 | |
| Tomato | Summer | 40 | 4 | 70 | every 2 days |
| Melon | Summer | 90 | 5 | 300 | |
| Corn | Summer, Autumn | 50 | 6 | 95 | every 3 days |
| Pumpkin | Autumn | 110 | 5 | 380 | |

- Energy: tilling costs 2, planting, watering, harvesting and clearing 1. Sleep restores it. Staying up
  past 02:00 makes you pass out: you lose a tenth of your gold and wake with half your energy.
- Sleeping saves the farm (the save slot in the game's data folder); the first Play of a session
  continues a saved farm that has not ended.

| Action | Keyboard | Pad |
|---|---|---|
| Walk (facing a building turns you to it) | arrows / W A S D | d-pad |
| Use: the building faced (house: sleep, bin: ship, well / pond: fill the can, stall: buy the seed), else the tile you stand on (till, plant, water, harvest, clear) | Space / E | A |
| Next seed | Tab / Q | Y |
| Pause | Esc | Start |
| Menus | arrows, Enter, Esc | d-pad, Start, B |

Every action can be rebound on the Controls page (saved with the Settings).

Checks: `--seed N` plays a farm with the built-in pilot (through the same input frames a player gives;
every invariant is checked each frame; a rerun must match; a save taken on day 5 must load and play
on to the same end), lets the bad pilot (sleeps every day away) lose one, then runs the scripted
input check (farms until a win, Play again, a loss, Title). `--sweep A B` plays both pilots over
seeds A..B. `--shot out.bmp` renders one frame offscreen: `--day D --hour H` (the pilot plays to
then; an evening hour gives the night), `--weather clear|cloudy|rain|storm|snow|fog`,
`--menu title|pause|settings|controls`, `--result win|lose`.
