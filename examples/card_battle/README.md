## Playing Kiln Road

A deck-building card battle: three fights down the road, with a new card after each win.

- **Loop:** Title -> Play -> two Slimes -> pick a card -> a Cultist and a Slime -> pick a card -> the Kiln Brute.
- **Win:** the Kiln Brute is down. **Lose:** your 64 health is gone. Either way, confirm starts a new run.
- Each turn you draw five cards and have three energy. Block lasts until your next turn, burn hurts a little less
  every turn, weak lowers damage by a quarter. The enemies show what they are about to do.
- You start with ten cards: five Strikes, four Guards and an Ember.

| Action | Keyboard and mouse | Pad |
|---|---|---|
| Pick a card | 1-9, or click it | |
| Next target | Tab, or click the enemy | X |
| Play the picked card on the target | Enter, or click the enemy | A |
| End the turn | E, or the End button | Y |
| Reward: take a card | 1-3, or click it | |
| Reward: skip | S, or the Skip button | B |
| New run (after the end) | Enter, or click | A |
| Save / load | F5 / F9 | |
| Pause | Esc | Start |
| Menus | arrows / WASD, Enter, Esc | d-pad, A, B |

The play keys can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./card_battle                    play in a window
    ./card_battle --seed N           headless: an autopilot plays a run, invariants every action, save/load, a
                                     rerun is hash-identical
    ./card_battle --shot F.bmp [--at ACTIONS | --reward] [--menu title|pause|settings|controls]
                                     one frame without a window (software renderer)
    ./card_battle --post LOOK|off    the 2D post look

Gaps: a pad cannot pick cards yet (no binding for it), so play needs a mouse or a keyboard; three fixed fights, no
map, shop or relics.
