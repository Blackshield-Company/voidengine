## Playing The Ember Company

Lead a mercenary company over a small overworld: march between towns, keep everyone fed and paid, and survive the
ambushes.

- **Loop:** Title -> Play -> march, trade, hire -> pass the days -> ambushes on dangerous roads -> day 60.
- **Goal:** still have a company on day 60. **Lose:** nobody is left (fallen, or gone because the pay did not come).
- You start with four hands, 160 gold and 16 food. Everyone eats one food a day and is paid every seventh day.
  Hungry or unpaid people lose morale and leave when it runs out. The company holds eight.
- Battles are fought by the computer for both sides while you watch. A company that is losing badly runs; a lost
  battle costs a third of the purse.

| Action | Keyboard and mouse | Pad |
|---|---|---|
| March to a place | click it | |
| Next day | Space | |
| Buy 5 food (in a town) | F | |
| Sell all hides (in a town) | H | |
| Hire a recruit (in a town) | 1-3 | |
| Autopilot on / off | P | |
| Watch the last ambush / back to the map | V | |
| Move the camera | WASD | left stick |
| Turn the camera | Q / E | |
| Zoom | mouse wheel | |
| Pause | Esc | Start |
| Menus | arrows / WASD, Enter, Esc | d-pad, A, B |

The play keys and camera axes can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./campaign3d                     play in a window (--seed N --play: another world)
    ./campaign3d --seed N            headless: the autopilot leads the company for 60 days, invariants every day, a
                                     rerun is hash-identical
    ./campaign3d --sweep FIRST LAST  many seeds: nobody may leave unpaid, every company must reach day 60
    ./campaign3d --shot F.ppm [--at map|town|battle] [--day N] [--size WxH] [--look NAME]
                 [--menu title|pause|settings|controls]
                                     one frame offscreen (SDL_VIDEODRIVER=offscreen)
    ./campaign3d --quality auto|TIER start at that quality (also --gi on|off, --refl on|off)

Gaps: contracts are only taken by the autopilot (P), not by a key of your own; you cannot give orders in a battle;
nothing marks the end on day 60 except that the days stop; no saving from the window; a pad moves the camera and
works in the menus only.
