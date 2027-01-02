## Cellar Key (top-down action / RPG starter)

A hero in a torch-lit keep cellar talks to the warden, clears the slimes,
takes the key the last one drops, opens the iron door and leaves by the
stairs. The warden hands over an iron blade and a second quest.

**Controls** (all rebindable on the Controls page): WASD / arrows / left
stick move, J attack, Space dash, E talk, 1 2 3 abilities (Mend, Battle cry,
Ember), R drink a healing draught, Tab the bag, L the quest journal, F5 save,
F9 load, Esc pause. In the bag: arrows and Enter pick up and place, Shift
picks up half, the mouse drags (right button: half), Esc closes.

**Touch:** on a touch screen a floating stick (left) moves the hero, and
Attack, Dash, Talk, Drink and a pause button sit on the right and top
(Settings > Touch controls: Auto shows them once the screen is touched, On
always, with the mouse as a finger; Off never). See docs/TOUCH.md.

**Win / lose:** out by the stairs with the key's door open; the run fails if
the hero dies.

**Data:** `data/abilities.json` holds the stats, effects and abilities
(docs/ABILITIES.md in the engine). It is compiled in, and a window run
reloads it when the file changes (tuning numbers; renames need a restart).

**Checks:** `make smoke` runs the autopilot on two seeds (nobody in walls,
rerun and save / load identical, both quests done) and then the scripted
input check: the bag by keys and mouse, the battle cry and Ember (costs,
cooldowns, the buff applied and expired), quest objectives, the journal and
an F5 / F9 round trip, all through the game's own update and bindings;
then the music check and the touch check (the on-screen stick, Attack,
Dash and pause by synthetic fingers) and the playtest check (ten seconds of
play with a drag in the bag become a clip, which is restored in a new game and
in the running one and replayed with every tick's state hash the same).

**Playtest checkpoints:** the game always holds its last ten seconds
(`playtest.odin`; docs/AI-PLAYTEST-PARTNER.md section 9 in the engine). New
simulation state goes into `sim_save` / `sim_read`; a panel that changes the
simulation must end up in `bag_look`, or be sent as its own command.
