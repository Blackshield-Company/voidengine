## Castaway

A survival crafting starter on the engine's open-world stack (docs/OPEN-WORLD.md). You wash up on an
island about 1.1 km across that streams in round you (`src/core/world_stream.odin`, drawn by
`gl3d_world.odin`, the sea by `gl3d_water.odin`). The island has its own clock and weather
(`env_time.odin`, `env_weather.odin`: an hour every ten seconds, rain, storms, fog). Fell trees, break
boulders and pick berry bushes, craft from the bag (`src/core/craft.odin` on the Inventory), build a
shelter and a campfire, and last three nights.

**Loop:** Title -> Play -> gather, craft, build, eat, sit the nights out -> result screen (nights, what you
gathered and crafted, the camp) -> Play again, Title or Quit.
**Win:** three nights survived with a shelter standing. **Lose:** your health runs out.

Food drains slowly; berries give a little, a berry stew (cooked at the campfire) a lot. With no food left
your health drains. Nights, rain, storms, snow and swimming are cold: away from the shelter (3.5 m) or the
fire (5 m) your health drains, faster at night. Warm and fed, health comes back. A tree gives one wood, or
three with the stone axe; a boulder two stone; a bush three berries. A gathered prop is gone for good: it is
an edit of its cell, kept when the cell unloads and in the save.

| Recipe (key) | Needs | Where |
|---|---|---|
| Stone axe (1) | 3 wood, 2 stone | anywhere |
| Shelter kit (2) | 8 wood, 3 stone | anywhere; B puts it down 3 m ahead |
| Campfire kit (3) | 4 wood, 3 stone | anywhere; B puts it down 2 m ahead |
| Berry stew (4) | 3 berries | within 5 m of your campfire |

| Action | Keyboard | Pad |
|---|---|---|
| Move | W A S D | left stick |
| Turn the camera | Q / E, arrows | right stick, shoulders |
| Sprint | Left Shift | left stick press |
| Gather (hold, next to a tree, boulder or bush) | F | A |
| Craft | 1 2 3 4 | d-pad |
| Build a kit | B | Y |
| Eat (stew first, else berries) | X | X |
| New island / continue the saved one (title) | C | Back |
| Pause | Esc | Start |

Every action and axis can be rebound on the Controls page (saved in this game's per-user data folder).

The island is saved at every dawn (in the per-user data folder: `save_write`, one slot). On the title the
continue action switches between a new island and the saved one: the felled trees, the camp, the bag, the
body, the clock and where you stood come back.

Command line:

    ./castaway                          play in a window
    ./castaway --seed N                 headless: the good pilot crafts an axe, a shelter and a fire and
                                        lasts three nights (must win), the bad pilot stays on the beach
                                        (must lose), invariants every step, every run twice for identical
                                        hashes; the island check (save, load into a fresh island, compare;
                                        walk away past the unload radius and the floating origin's rebase,
                                        come back, compare); then the scripted input check
    ./castaway --input-check [--seed N] only the scripted input check: Title -> Play -> rescued -> Play
                                        again -> lost -> Title -> continue -> Play (the saved island) ->
                                        pause -> Title, all through the game's own bindings
    ./castaway --shot F.ppm [--size WxH] [--at SECONDS] [--hour H] [--weather W]
               [--menu title|pause|settings|controls] [--result win|lose]
                                        one frame offscreen (SDL_VIDEODRIVER=offscreen); by default the
                                        good pilot's first dusk at the finished camp

The island is the same for every seed (`data/castaway.vworld.json`); the seed moves the landing spot a
little and picks the first weather. The simulation only looks 140 m round the player and keeps those cells
loaded, so the worker threads' timing never changes a run.

Gaps: no tools beyond the axe, no animals, no thirst or temperature model beyond warm or cold; kits are
placed, not built piece by piece; the shelter does not keep out rain visually; one save slot; art is boxes;
GL renderer only.
