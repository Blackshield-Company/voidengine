# UI kit: inventory grid, quest log, minimap (GUI)

Genre Phase 1. Three game widgets on the engine's one immediate-mode draw list (ui.odin), so they draw on the SDL
2D path, through `gl3d_ui` and through `vk3d_ui` alike. Each has a data model with no rendering, unit tested on
its own, and a draw / input layer on top. Texts go through the Unicode text path (docs/TEXT.md).

| Part | Files | Tests |
|---|---|---|
| Inventory grid | src/core/inventory_grid.odin (data), src/core/ui_inventory.odin (widget) | tests/test_ui_kit.odin |
| Quest log | src/core/quest.odin (data), src/core/ui_quest.odin (journal, tracker) | tests/test_ui_kit.odin |
| Minimap | src/core/ui_minimap.odin | tests/test_ui_kit.odin |

## Inventory grid

**Data.** `Item_Db` holds `Item_Def` rows: id, name, description, a stats line, `max_stack`, an icon (a built-in
`Ui_Icon` tinted by the item colour, or the item's own `Ui_Image`) and an equip kind (0: not equippable).
`Inv_Grid` is cols x rows bag slots plus equip slots (`inv_grid_add_equip(&g, kind, "Weapon")`) that hold one
item of their kind. The engine's `Inventory` (gameplay.odin) stays the "how many of each" view;
`inv_grid_from_inventory` / `inv_grid_to_inventory` sync the two.

| Call | What it does |
|---|---|
| `inv_grid_add(&g, &db, item, n)` | fills matching stacks up to `max_stack`, then empty slots; returns what did not fit |
| `inv_grid_remove(&g, item, n)` | takes from the last stacks first; false (and nothing taken) when short |
| `inv_grid_move(&g, &db, from, to, count = 0)` | all or part of a stack: into an empty slot (part: a split), onto the same item (merged up to the max stack, the rest stays), onto another item (whole stacks swap; a part cannot), into an equip slot only if the kind matches. Returns `Inv_Move` (Moved, Split, Merged, Swapped, None) and the count moved |
| `inv_grid_split(&g, &db, from, to = -1)` | half a stack into a free slot |
| `inv_grid_sort` | merges and sorts the bag; equip slots stay |
| `inv_grid_write / read` | saves by item id (a save survives a reordered item table); refuses another grid shape |
| `inv_item_tooltip` | name, description and stats as one string |

**Widget.** `Inv_Ui` (cursor, held stack, hover) and an `Inv_Layout` (position, cell, gaps, text scale).
`ui_inventory_nav(&input, &controls, "inv_half")` fills an `Inv_Nav` from the menu actions (arrows, confirm,
back), an action for halves and the mouse; `ui_inventory_step` turns it into grid moves and returns an event
(Picked, Placed with the `Inv_Move`, Cancelled, Refused) for the game's sound and notices;
`ui_inventory_draw` draws the panel, the slots with icons and counts, the equip column with its labels, the held
stack at the pointer and a tooltip.

- Keyboard / pad: arrows move the cursor (right from the last column enters the equip column), confirm picks up a
  whole stack or places what is held, the half action picks up half or places one, back puts the stack back.
- Mouse: press on a stack and drag it (the right button takes half), release over a slot to place it, anywhere
  else to put it back; hovering shows the tooltip.
- A held stack never leaves its slot until it is placed, so closing the panel loses nothing.

```odin
ev := ve.ui_inventory_step(&inv_ui, &grid, &items, ve.ui_inventory_nav(&input, &controls, "inv_half"), layout)
ve.ui_inventory_draw(&ui, &inv_ui, &grid, &items, layout, "Bag")
```

## Quest log

`Quest_Log` holds quests (id, title, description, state Hidden / Active / Complete / Failed) with up to eight
objectives each (text, counter and need, optional, an event name). Gameplay advances objectives without knowing
which quest cares: `quest_notify(&log, "kill:slime")` adds one to every active objective listening for that
event. A quest completes when every required objective is done. One quest is tracked; starting the first one
tracks it, and when the tracked quest ends the newest active quest is tracked. Events (Started, Progress,
Objective_Done, Completed, Failed, Tracked) queue up for notices and sounds. `quest_log_write / read` save states
and counters by id.

```odin
q := ve.quest_add(&log, "cellar", "The cellar key", "The warden wants the slimes gone.")
ve.quest_objective(&log, q, "slimes", "Clear the slimes", need = 4, event = "kill:slime")
ve.quest_objective(&log, q, "gel", "Collect slime gel", need = 4, event = "loot:gel", optional = true)
ve.quest_start(&log, "cellar")
ve.quest_notify(&log, "kill:slime")
ve.quest_progress(&log, "cellar", "door")      // one objective by id
for e in ve.quest_events(&log) { ... }          // then quest_events_clear
```

**Journal** (`ui_quest_journal_step` / `ui_quest_journal_draw`): a list of started quests (active, then complete,
then failed, newest first in each; state colours), selected with up / down or a click, and the selected quest's
detail (title, state, wrapped description, objectives with checkboxes and counters) in a clipped region that
scrolls with the wheel or left / right, with a scrollbar; confirm tracks the selected quest. **Tracker** (`ui_quest_tracker`): the tracked quest's title and
its required objectives (optional ones once done) on a translucent box anchored to a screen corner.

## Minimap

`Minimap` holds the transform: the world point at the map's centre, the zoom (map pixels per world unit) and a
rotation (0: north-up; `minimap_heading_up(&m, heading)` turns the map so the player's heading points up), a rect
or circle shape, background and border colours, and a fog hook (`fog(user, p) -> bool`: false hides markers in
unseen places). 3D games pass x, z as the 2D point.

| Call | What it does |
|---|---|
| `minimap_make(rect, shape)`, `minimap_fit(&m, lo, hi, pad)` | a map; fit a world box north-up |
| `minimap_to_map / to_world / inside` | the transform both ways (a click on the map to the world) and the shape test |
| `minimap_begin / end` | border, background, clipping to the map (circles clip per row) |
| `minimap_grid(&ui, &m, w, h, cell, origin, colour_at, user)` | a tile grid; the colour callback is where fog of war belongs (alpha 0: not drawn); north-up rect maps draw runs of equal colour per row |
| `minimap_polyline(pts, color, dot, every, step_px, closed)` | a track or path as dots |
| `minimap_marker(p, .Square / .Dot / .Diamond / .Cross / .Ring, color, size)` | units, items; hidden outside the map or in fog |
| `minimap_arrow(p, heading, color, size)` | the player |
| `minimap_objective(p, color)` | on the map, or pinned to the edge in its direction when outside |

The draw list is axis-aligned rects, so circles, arrows and a rotated map's tiles are rows of rects.

**Wired in:** examples/kart_racer (track fitted north-up, the centre line as dots, start line, cars with the
player outlined) and examples/rts_skirmish (the tile grid in team 0's fog colours, known HQs, the units team 0
sees, the camera focus as a cross) replace their own minimaps with it; both render the same pixels as before.

## In the topdown starter

examples/topdown_rpg ("Cellar Key", `--kind topdown`): Tab opens the bag (4 x 3 slots, Weapon and Charm equip
slots; equipped items become stat modifiers, docs/ABILITIES.md), L the journal; the tracker sits top right. Both
panels pause the game and slide in (docs/TWEEN.md). The scripted input check (`--seed N`) drives them through the
game's own bindings. Shots: `--panel inventory` (a stack mid-drag over the Charm slot), `--panel journal`.

## Gaps

- No drag between two grids (a chest and the bag), no item rotation or multi-cell items, no item images in the
  starter (built-in icons).
- The journal has no categories or quest-giver portraits; quest data is built in code (no JSON format yet).
- The minimap draws rects only (no textured map image), and the topdown starter has no minimap.
