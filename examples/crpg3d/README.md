## Playing Millbrook Road

A party role-playing scene: explore in real time, talk with skill checks, fight in turns. Your party is Aldric
(fighter), Sera (rogue), Brother Osk (cleric) and Wren (ranger).

- **Loop:** Title -> Play -> talk to Ilse in the village -> the shrine chest (pick the lock or force it) ->
  Brannoc's bandit camp -> the Mill road gate.
- **Win:** the bandits are beaten and you go through the gate. **Lose:** the whole party is down.
- Walking into the camp starts the fight: everyone rolls for the order. On a turn a hero walks up to 9 metres and
  acts once.

| Action | Keyboard and mouse | Pad |
|---|---|---|
| Walk there / use it / attack that enemy | left mouse button | |
| Choose the leader | 1-4 | |
| Pause and go on while exploring | Space | |
| Next line of a talk | Space, or click | |
| Answer in a talk | 1-4 | |
| End this hero's turn | Enter | |
| Let the computer play this turn | T | |
| Move the camera | WASD | left stick |
| Turn the camera | Q / E | |
| Zoom | mouse wheel | |
| Pause menu | Esc | Start |
| Menus | arrows / WASD, Enter, Esc | d-pad, A, B |

The play keys and camera axes can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./crpg3d                         play in a window (--seed N --play: other dice)
    ./crpg3d --seed N                headless: an autopilot plays the quest, invariants every step, a save in the
                                     middle of the fight, a rerun is hash-identical
    ./crpg3d --shot F.ppm [--at explore|talk|fight] [--size WxH] [--look NAME] [--menu title|pause|settings|controls]
                                     one frame offscreen (SDL_VIDEODRIVER=offscreen)
    ./crpg3d --quality auto|TIER     start at that quality (also --gi on|off, --refl on|off)

Gaps: Brother Osk's three heals are only used when the computer plays his turn (T); no inventory or levels; no
result screen, and no saving from the window; a pad moves the camera and works in the menus only.
