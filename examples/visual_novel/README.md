## Playing The Last Lamp

A short branching story with portraits, a typewriter line, choices and a backlog. The whole story is the script
text in `story.odin`: change it there.

- **Loop:** Title -> Play -> read and choose -> one of three endings.
- The endings depend on what your choices add up to: enough trust, else enough skill, else neither. There is no
  losing, only a different ending. Advancing past "The End" closes the game.

| Action | Keyboard and mouse | Pad |
|---|---|---|
| Next line (first press: show the whole line) | Space / Enter / left mouse button | A |
| Move between choices | Up / Down | d-pad / left stick |
| Take the marked choice | Space / Enter | A |
| Take a choice directly | 1-4, or click it | |
| Backlog | L | Back |
| Save / load | F5 / F9 | |
| Pause | Esc | Start |
| Menus | arrows / WASD, Enter, Esc | d-pad, A, B |

The play keys can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./visual_novel                   play in a window
    ./visual_novel --seed N          headless: walks every path through the script, checks each ending and save/load
    ./visual_novel --shot F.bmp [--at LINES] [--choice] [--menu title|pause|settings|controls]
                                     one frame without a window (software renderer)
    ./visual_novel --post LOOK|off   the 2D post look

Gaps: one save slot, no skip or auto-advance, no voice; portraits are drawn shapes, not art.
