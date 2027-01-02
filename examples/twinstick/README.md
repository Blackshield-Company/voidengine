## Playing Neon Arena

A twin-stick arena shooter in one walled room. Chasers run at you, shooters keep their distance and fire.

- **Loop:** Title -> Play -> four waves (6 chasers; 4 shooters; 12 of both; 8 more within 25 seconds) ->
  "Arena clear".
- **Score:** 100 for a chaser (2 hits), 250 for a shooter (3 hits).
- You have 8 health. The dash is a short burst with a 0.8 second cooldown: use it to get through a crowd.

| Action | Keyboard and mouse | Pad |
|---|---|---|
| Move | WASD / arrows | left stick / d-pad |
| Aim | mouse | right stick |
| Fire (hold) | left mouse button / J | right trigger, or push the right stick well past halfway |
| Dash | Space | A / left shoulder |
| Post effects on / off | F7 | |
| Lights on / off | F8 | |
| Pause | Esc | Start |
| Menus | arrows / WASD, Enter, Esc | d-pad, A, B |

The actions and axes can be rebound on the Controls page (saved in this game's per-user data folder). Pause and
the menu keys are fixed.

Command line:

    ./twinstick                      play in a window
    ./twinstick --seed N [--steps N] headless: an autopilot plays, invariants every step, a rerun is hash-identical
    ./twinstick --shot F.bmp [--at wave1|wave3] [--menu title|pause|settings|controls]
                                     one frame without a window (software renderer)
    ./twinstick --post LOOK|off      the 2D post look; --lights on|off

Gaps: there is no losing (at 0 health the arena goes on), no result screen and no restart key: after "Arena clear"
quit and start again. One arena, one weapon, two foe kinds. These are good first things to add.
