## Playing Ashfall Yard

Squad combat in a freight yard, in turns. Your four Wardens (Ines, Bram, Oda, Kel) against four Reavers.

- **Loop:** Title -> Play -> a short intro -> your phase, then theirs, until one side is gone.
- **Win:** every Reaver is down. **Lose:** every Warden is down.
- Each unit has two action points (one in the very first phase). A move costs one, a long dash two. Shooting,
  overwatch and the grenade use what is left and end that unit's turn.
- Stand behind cover: half cover helps, full cover helps more. Half cover breaks under fire and grenades. A target
  caught from its open side is flanked: no cover, and many more critical hits.
- Point at an enemy to see the hit chance and every number that makes it up.

| Action | Keyboard and mouse | Pad |
|---|---|---|
| Pick a Warden, move to a tile, shoot an enemy | left mouse button | |
| Next Warden | Tab | |
| Overwatch (fire at the first enemy that moves) | O | |
| Grenade (then click a tile; again to cancel; one each) | G | |
| End your phase | Enter | |
| Move the camera | WASD | left stick |
| Turn the camera | Q / E | |
| Zoom | mouse wheel | |
| Skip the intro | Esc | B / Start |
| Quality readout | F3 | |
| Pause | Esc | Start |
| Menus | arrows / WASD, Enter, Esc | d-pad, A, B |

The play keys and camera axes can be rebound on the Controls page (saved in this game's per-user data folder).
Settings has the Quality row: Auto picks a tier from the frame times, or fix one.

Command line:

    ./tactics3d                      play in a window (--seed N --play: another battle)
    ./tactics3d --seed N             headless: the computer plays both sides, invariants every action, a rerun is
                                     hash-identical
    ./tactics3d --intro-check        headless: the intro runs, skips and hands over cleanly
    ./tactics3d --shot F.ppm [--phase N] [--view overview|action|deck] [--size WxH] [--look NAME] [--intro SECONDS]
                [--menu title|pause|settings|controls]
                                     one frame offscreen (SDL_VIDEODRIVER=offscreen)
    ./tactics3d --quality auto|TIER  start at that quality (also --gi on|off, --refl on|off)

Gaps: a pad moves the camera and works in the menus, but cannot give orders; no result screen or new battle after
the end (the status line names the winner; start the game again); one map, no saving from the window.
