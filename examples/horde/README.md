## Holding Lantern Tide

A horde survival starter (genre Phase 6, docs/SCALE.md). A lantern-keeper in a ring of standing stones holds
out until dawn against hundreds of hollow men. The horde comes on its own: up to 420 foes at once, one engine
crowd (`src/core/crowd.odin`, grid path), drawn as instanced, animated mannequins (`src/core/inst_set.odin`,
baked pose palettes, one draw per LOD). Your weapons fire on their own: bolts at the nearest foe and, once
you take the upgrade, embers that orbit you. You move, dash through gaps and set off the nova when they
close in. Kills drop embers (XP) and now and then a heart. Each level offers three upgrades: quicker,
heavier, split or piercing bolts, a wider nova, another orbiting blade, vigor, speed or a longer pickup
reach. Rings of foes step out of the stones at 60 s and 125 s, and the Warden walks in at 100 s.

**Loop:** Title -> Play -> hold until dawn (level-up picks pause the round) -> result screen (time held, foes
felled, most at once, level, the Warden) -> Play again, Title or Quit.
**Win:** still standing at dawn (150 s). **Lose:** health at 0.

| Action | Keyboard | Pad |
|---|---|---|
| Move | W A S D, arrows | left stick |
| Dash (a short burst, no damage taken) | Space, Left Shift | A |
| Nova (damage and knock back round you, 7 s) | E, Q | X |
| Pick upgrade 1 / 2 / 3 | 1 / 2 / 3 | d-pad left / up / right |
| Pause | Esc | Start |

Every action and axis can be rebound on the Controls page (saved in this game's per-user data folder). The
Settings page has the Quality row: Auto (the default) lets the engine's quality governor
(`src/core/quality_auto.odin`) pick a tier from the frame times; the tier sets the instance LOD distances,
the pose rate, which LODs cast shadows and how many shadow cascades are redrawn
(`src/core/quality_scale.odin`, docs/AUTO-QUALITY.md). A fixed tier or Off locks it. The HUD shows the
mode, the tier and the instancing stats (units, visible, draws, LODs).

The weapons find their targets through one spatial grid built from the foes each step
(`src/core/spatial_grid.odin`): the nearest foe for a volley, the foes a bolt or a blade touches, the foes
in the nova and the ones touching you. The crowd is steered every other step (15 Hz) and moves on its
velocity in between; that rate is part of the simulation and does not follow the quality tier, so a seed
plays the same on every machine.

Command line:

    ./horde                          play in a window
    ./horde --seed N                 headless: the good pilot must hold until dawn, the bad pilot must fall,
                                     invariants every step, every run twice for identical hashes; then the
                                     scripted input check
    ./horde --input-check [--seed N] only the scripted input check: Title -> Play -> dawn (level-up picks
                                     through the pick bindings) -> Play again -> a fall -> Title
    ./horde --sweep A B              the good and bad pilots on seeds A..B
    ./horde --shot F.ppm [--size WxH] [--at SECONDS] [--menu title|pause|settings|controls] [--result win|lose]
                                     one frame offscreen (SDL_VIDEODRIVER=offscreen); shots hold the High tier
    ./horde --bench [--at SECONDS]   offscreen: the good pilot plays on, one step a frame, with the governor
                                     in Auto on the measured frame times; prints the tier steps and frame times

The good pilot looks half a second ahead along 16 headings and takes the least dangerous one, with a pull
toward embers and away from the stones; it sets off the nova in a crowd and dashes out when pressed in. It
holds until dawn on seeds 1-60. The bad pilot walks at the nearest foe and falls in about ten seconds.

Gaps: one hero and one map; the Warden is a big foe, not a scripted boss; upgrades are numbers, not new
weapons with their own art; art is the engine mannequin and boxes; no navmesh (the ring is open ground);
GL renderer only (Vulkan: see docs/SCALE.md).
