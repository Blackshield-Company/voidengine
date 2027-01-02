## Ashfall

An extraction starter on the engine's open-world stack (docs/OPEN-WORLD.md). The island, about 1.3 km
across, streams in round you (`src/core/world_stream.odin`, drawn by `gl3d_world.odin`, the sea by
`gl3d_water.odin`) under a floating origin. Salvage crates lie across it: they are props of the stream like
the dead trees and the rubble, so opening one is an edit of its cell. Husks hold three ruins. Two lift pads
take you out. A storm closes the island at 300 s.

**Loop:** Title -> Play (a raid) -> loot, fight, reach a lift pad -> result screen (what you banked or lost,
the stash) -> Play again, Title or Quit.
**Win:** extract (hold interact on a lift pad for 3 s with no husk within 14 m). **Lose:** your health runs
out (the husks, or the storm, which hurts from 180 s on), or the storm closes the island at 300 s.

The bag holds 12 items: scrap (10), circuits (35), medkits (25) and relics (120); what a crate holds is fixed
per crate and seed. Extracting adds the bag to the **stash**, which is kept between raids and between runs of
the game (`save_write` in the per-user data folder, one slot). Falling, the storm or leaving the raid from the
pause menu loses the bag. Each raid takes up to two medkits from the stash; they are lost with the bag too.
The title shows the stash.

| Action | Keyboard | Pad |
|---|---|---|
| Move | W A S D | left stick |
| Turn the camera | Q / E, arrows | right stick, shoulders |
| Sprint | Left Shift | left stick press |
| Strike (turns to the nearest husk in reach) | Space, left mouse | X |
| Open a crate / call the lift (hold) | F | A |
| Use a medkit | H | Y |
| Pause | Esc | Start |

Every action and axis can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./ashfall                          play in a window
    ./ashfall --seed N                 headless: the good pilot loots and extracts (must win with loot and
                                       rebase the floating origin), the bad pilot walks into the husks
                                       (must lose), invariants every step, every run twice for identical
                                       hashes; the stash check (a raid banks its bag, the stash saves and
                                       loads from a temp folder, a lost raid loses its bag and its medkits
                                       and nothing else); then the scripted input check
    ./ashfall --input-check [--seed N] only the scripted input check: Title -> Play -> extracted -> Play
                                       again -> fallen (the stash keeps what was banked) -> Title -> Play ->
                                       pause -> Title (the raid abandoned), all through the game's own bindings
    ./ashfall --shot F.ppm [--size WxH] [--at SECONDS] [--menu title|pause|settings|controls] [--result win|lose]
                                       one frame offscreen (SDL_VIDEODRIVER=offscreen); by default the good
                                       pilot opening its third crate

The island is the same for every seed (`data/ashfall.vworld.json`); the seed moves the drop spot, places
the husks round each ruin and fills the crates. The simulation only looks 150 m round the player (crates are
looked for within 100 m) and keeps those cells loaded, so the worker threads' timing never changes a run.

Gaps: one weapon and one enemy kind, no ranged threat; the stash only stores (no trader, no upgrades, no
kit choice beyond medkits); no other raiders; the storm is a timer with a health drain, not a moving
circle; art is boxes; GL renderer only.
