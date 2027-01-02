## Playing Deepwell

A roguelite on the engine's procedural generation kit (`src/core/pcg_level.odin`, docs/PROCGEN.md),
grid field of view and fog, the energy turn scheduler and A*. Five floors, each generated from its own
sub-seed of the run seed with a different layout: rooms and corridors (The Cellars), a BSP keep (The
Old Keep), cellular-automata caves (The Weeping Caves), drunkard-walk tunnels (The Wormways) and a BSP
crypt with the amulet's shrine stamped in (The Crypt of the Deep). Every floor is checked connected;
the stairs down are the floor cell farthest from where you come in.

- **Loop:** Title -> Play -> a run: explore, fight, pick up loot, take the stairs -> result screen
  (how the run ended, turns, kills, gold, potions, attack and max hp, runs / wins / best floor, new
  unlocks) -> Play again (a new run: run N of the seed has its own dungeon), Title or Quit.
- **Win:** take the Amulet of the Deep (`"`) on floor 5; the warden (`Ω`) guards it.
  **Lose:** the hero dies.
- Monsters come from a spawn table with depth windows (rats `r`, goblins `g`, zombies `z`, wraiths
  `W`, ogres `O`), bought with a budget that grows with depth (a difficulty curve). Loot comes from a
  weighted table at evenly spread spots: potions `!` (heal 14), gold `$`, blades `/` (+2 attack), mail
  `[` (+6 max hp). Floors 2-4 hold a small vault.
- You heal 1 hp every 4 turns while no foe is in sight.
- **Meta unlocks** carry over between runs (saved in this game's per-user data folder): reach floor 2
  once -> Satchel (start with a potion), reach floor 4 -> Vigor (+8 max hp), win once -> Whetstone
  (+1 attack). The result screen shows what a run unlocked; the side panel what this run started with.

| Action | Keyboard | Pad |
|---|---|---|
| Move / attack (bump) | arrows, numpad, h j k l y u b n (diagonals) | d-pad |
| Wait a turn | . / numpad 5 | X |
| Drink a potion | Q | Y |
| Take the stairs (`>`) | G / numpad + | A |
| Quick save / load the run | F5 / F9 | |
| Pause | Esc | Start |
| Menus | arrows, Enter, Esc | d-pad, Start, B |

Every action and the menu keys can be rebound on the Controls page (saved with the Settings). F7
toggles the colour grade, F8 the torch light.

Checks: `--seed N` checks every floor of the first run (connected, stairs and amulet reachable), plays a
run with the built-in pilot (a rerun must match, a save taken at turn 150 must load and replay to the
same end), round-trips the meta save and runs the scripted input check (runs until a win, Play again,
a loss, Title). `--sweep A B` runs the floor checks and both pilots over seeds A..B.
