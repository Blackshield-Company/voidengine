## Playing Ford Skirmish

A turn-based skirmish on a 16 x 11 tile map with a river ford. Your blue four (Knight, Archer, Mage, Lancer) meet
six reds played by the computer (two Brutes, two Bandits, a Crossbow, a Shaman).

- **Loop:** Title -> Play -> your phase: each unit moves and attacks once -> the red phase -> and so on.
- **Win:** every red unit is down. **Lose:** every blue unit is down.
- Forest costs 2 to enter and gives +2 cover, hills cost 3 and give +3; water and walls block. A defender that can
  reach the attacker strikes back. Shots and magic need a clear line; magic halves the defence.

Give an order with the mouse: click a blue unit, then a blue tile to move it there (the white path shows the way;
you can still pick another tile), then a red unit in reach to attack it. Click the unit or the chosen tile again to
move without attacking.

| Action | Keyboard and mouse | Pad |
|---|---|---|
| Pick a unit, a tile, a target | left mouse button | |
| End your phase | E | |
| Pause | Esc | Start |
| Menus | arrows / WASD, Enter, Esc | d-pad, A, B |

Picking and ending the phase can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./tactics                        play in a window
    ./tactics --seed N               headless: the computer plays both sides, invariants every action, a save/load
                                     round trip, a rerun is hash-identical
    ./tactics --shot F.bmp [--at ACTIONS] [--menu title|pause|settings|controls]
                                     one frame without a window (software renderer)
    ./tactics --post LOOK|off        the 2D post look

Gaps: the pad works in the menus only; no undo and no way to put a picked unit back except waiting; no new battle
after the end (start the game again); saving works in the simulation but has no key yet; one map.
