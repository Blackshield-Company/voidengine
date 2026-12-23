## Playing Bellwater

An exploration platformer in five connected rooms (Hall, Gallery, Cistern, Shaft, Belfry). New moves open the way on.

- **Loop:** Title -> Play -> explore -> find the two shrines -> reach the Belfry.
- **Win:** ring the bell in the Belfry. There are no enemies and no way to lose.
- The way, if you are stuck: the dash shrine is in the Gallery, east of the Hall. The dash breaks the cracked wall
  west of the Hall, into the Cistern, where the second shrine gives a double jump. With that, climb out of the
  Gallery into the Shaft and on to the Belfry.

| Action | Keyboard | Pad |
|---|---|---|
| Move | A D / Left Right | left stick / d-pad |
| Jump (hold for higher; again in the air once found) | Space / Z / W / Up | A |
| Dash (once found) | X / Shift | X / left shoulder |
| Map | M / Tab | Back |
| Save / load | F5 / F9 | |
| Pause | Esc | Start |
| Menus | arrows / WASD, Enter, Esc | d-pad, A, B |

The play keys can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./metroidvania                   play in a window
    ./metroidvania --seed N          headless: a scripted route finds both moves and rings the bell, with save/load
                                     on the way; a rerun is hash-identical
    ./metroidvania --shot F.bmp [--at SECONDS] [--menu title|pause|settings|controls]
                                     one frame without a window (software renderer)
    ./metroidvania --post LOOK|off   the 2D post look

Gaps: every room is one screen, no enemies or hazards, nothing happens after the bell. The engine also has a wall
jump that no shrine gives yet.
