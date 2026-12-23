## Exploring Emberwild

An open-world action starter on the engine's open-world stack (docs/OPEN-WORLD.md). The island, about
2 km across, streams in 128 m cells round the hero (`src/core/world_stream.odin`): terrain with LOD,
trees and rocks full near and as impostors far (`gl3d_world.odin`), the sea with waves you can swim in
(`water3d.odin`, `gl3d_water.odin`). The floating origin moves under you as you travel. Raiders hold three
beacon hills; clear each hill and light its beacon. A horse waits at the camp: ride it between the hills
and step off to fight.

**Loop:** Title -> Play -> explore, fight, light the beacons -> result screen (beacons, raiders, time, metres
ridden) -> Play again, Title or Quit.
**Win:** all three beacons lit. **Lose:** your health runs out, or 720 s pass.

Raiders notice you within 20 m, chase you up to 45 m from their hill and swing when close. Health comes back
when no raider is near. A beacon lights after holding interact beside it for 1.5 s, once no raider of its
hill is within 22 m. The quest tracker (top right) follows the beacons (`src/core/quest.odin`).

The hero and the raiders are Quaternius' King without his crown (CC0, `assets/character.glb`; in the engine
tree the sample reads templar3d's copy, see its ASSETS.md) on the engine's `ve.r3d_character_*`: idle, walk, run,
the sword strike and the saddle (`people.odin`). Put your own rigged model in its place, with its bone and
clip names in `person_init`.

| Action | Keyboard | Pad |
|---|---|---|
| Move | W A S D | left stick |
| Turn the camera | Q / E, arrows | right stick, shoulders |
| Sprint (gallop when riding) | Left Shift | left stick press |
| Strike (turns to the nearest raider in reach) | Space, left mouse | X |
| Light a beacon (hold) | F | A |
| Ride / dismount (next to the horse) | R | Y |
| Pause | Esc | Start |

Every action and axis can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./wilds                          play in a window
    ./wilds --seed N                 headless: the good pilot clears and lights the three beacons (must win,
                                     ride the horse and rebase the floating origin), the bad pilot walks into
                                     the raiders (must lose), invariants every step, every run twice for
                                     identical hashes; then the scripted input check
    ./wilds --input-check [--seed N] only the scripted input check: Title -> Play -> win -> Play again ->
                                     lose -> Title, all through the game's own bindings
    ./wilds --shot F.ppm [--size WxH] [--at SECONDS] [--menu title|pause|settings|controls] [--result win|lose]
                                     one frame offscreen (SDL_VIDEODRIVER=offscreen)

The island is the same for every seed (`data/wilds.vworld.json`: the height function, the prop kinds and
the flattened camp and beacon hills); the seed places the raiders round each hill. The simulation only looks
150 m round the hero and keeps those cells loaded (it loads them at once if streaming falls behind, and counts
it), so the worker threads' timing never changes a run.

Gaps: one weapon and one raider kind, no ranged combat, blocking or dodging; the horse has no animation
(boxes) and the hero rides it at a fixed seat; trees push you out but are not in the physics world; no
save mid-round; art is boxes; GL renderer only.
