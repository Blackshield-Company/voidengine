## Playing Dust Loop

A top-down race on a closed desert loop: three laps against three computer drivers. You drive the red car.

- **Loop:** Title -> Play -> countdown -> three laps -> your place on screen -> R for a new race.
- **Win:** cross the line first after three laps. Finishing lower is the only way to lose.
- Tarmac grips and sand slides and slows you. The handbrake breaks the rear loose for tight corners.
- The HUD shows lap, place, time, best lap, speed and a small map. The starting grid changes with every race.

| Action | Keyboard | Pad |
|---|---|---|
| Throttle | W / Up | A / right trigger |
| Brake, then reverse | S / Down | B / left trigger |
| Steer | A D / Left Right | left stick / d-pad |
| Handbrake | Space | X |
| New race | R | Y |
| Pause | Esc | Start |
| Menus | arrows / WASD, Enter, Esc | d-pad, A, B |

The driving keys can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./topdown_racer                  play in a window
    ./topdown_racer --seed N         headless: four computer drivers race to the end, invariants every step, a
                                     rerun is hash-identical
    ./topdown_racer --shot F.bmp [--at SECONDS] [--menu title|pause|settings|controls]
                                     one frame without a window (software renderer)
    ./topdown_racer --post LOOK|off  the 2D post look

Gaps: one track, no split screen, no result screen; the stick and the triggers steer and brake fully or not at all.
