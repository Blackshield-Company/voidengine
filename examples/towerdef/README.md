## Playing Ford of Ashes

A tower defense game. Raiders walk one road from the west edge of a seeded valley to the keep in the
east. Build towers on the grass beside the road; each finds its target through the engine's uniform
grid (`src/core/spatial_grid.odin`), rebuilt over the raiders every step, so a tower only looks at
the cells its range covers.

- **Loop:** Title -> Play -> a valley: fifteen waves; between waves a countdown (call the next wave
  early for gold) -> result screen (raiders stopped and through, towers, gold earned and spent, the
  best tower) -> Play again (a new valley: game N of the seed has its own road and rocks), Title or Quit.
- **Win:** the keep still has lives when the fifteenth wave is cleared. **Lose:** the keep's 20 lives
  run out (a grunt or runner costs 1, a brute 2, a warlord 6).
- Raiders: grunts, fast runners, armoured brutes (armour takes 4 off each hit) and a warlord every
  fifth wave. Hit points grow 14 % a wave. Each raider stopped pays its bounty.

| Tower | Cost | Range (tiles) | Damage | Reload (s) | Does |
|---|---|---|---|---|---|
| Bolt | 50 | 3.2 | 9 | 0.45 | fast single shots at the raider furthest along |
| Cannon | 90 | 2.6 | 22 | 1.4 | a shell that hits every raider within 1.1 tiles |
| Frost | 70 | 2.4 | 3 | 0.9 | chills: half speed for 1.6 s (prefers raiders not yet chilled) |
| Spire | 140 | 5.5 | 64 | 2.2 | long range, picks the raider with the most hit points |

Upgrades (to level 3) cost 4/5 of the price times the next level, multiply damage by 1.6 and add 0.4
tiles of range. Selling returns 60 % of what the tower cost with its upgrades.

| Action | Keyboard | Pad |
|---|---|---|
| Move the cursor (held: repeats) | arrows / W A S D | d-pad |
| Build the selected tower, or upgrade the tower under the cursor | Space / E | A |
| Sell the tower under the cursor | X / Delete | X |
| Next tower | Tab / Q | Y |
| Call the next wave now | N / Enter | right shoulder |
| Pause | Esc | Start |
| Menus | arrows, Enter, Esc | d-pad, Start, B |

Every action can be rebound on the Controls page (saved with the Settings).

Checks: `--seed N` plays a valley with the built-in pilot (through the same input frames a player
gives; every invariant is checked each frame; a rerun must match), lets the bad pilot (one bolt by
the gate) lose one, then runs the scripted input check (valleys until a win, Play again, a loss,
Title). `--sweep A B` plays both pilots over seeds A..B. `--shot out.bmp` renders one frame without
a window: `--wave W` (the pilot plays until wave W is on the road), `--menu title|pause|settings|controls`,
`--result win|lose`.
