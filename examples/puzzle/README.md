## Playing the match-3 board

Swap neighbouring gems on an 8 x 8 board to line up three or more of a colour.

- **Loop:** Title -> Play -> swap -> matches clear, gems fall, new ones drop in -> chains raise the combo.
- **Score:** ten points a gem, times the combo of the chain. A swap that matches nothing goes back.
- The board is endless: no win, no lose. When no move is left it shuffles itself.

| Action | Mouse | Touch |
|---|---|---|
| Pick a gem | left click | tap |
| Swap | click a neighbour | tap a neighbour, or swipe / drag the gem |
| Drop the pick | click the gem again | tap it again |
| Hint: show the best swap | | press and hold |
| Pause | Esc (pad: Start) | |
| Menus | arrows / WASD, Enter, Esc (pad: d-pad, A, B) | |

Settings > Touch controls: On makes the mouse act as a finger, to try the touch controls on a desktop. The pick
button can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./puzzle                         play in a window
    ./puzzle --seed N                headless: plays moves on that board, invariants every step, a rerun is identical
    ./puzzle --shot F.bmp [--moves N] [--touch] [--menu title|pause|settings|controls]
                                     one frame without a window (software renderer)

Gaps: no goal, move limit or timer; no special gems; a pad works in the menus only.
