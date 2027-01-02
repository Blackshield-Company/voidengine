## Building Riverbend

A city-builder starter (genre Phase 6, docs/SCALE.md). A river valley of 40 x 32 tiles (4 m each) with a
highway coming in from the west. Lay roads, zone homes, workshops and markets, and set parks. A zoned lot by
a road that reaches the highway grows three levels while its demand holds. Homes want jobs, workshops want
workers and markets want shoppers; the demand bars in the panel show all three. Parks within a few tiles
raise the land value homes need for the third level, and workshops next door lower it. Each month the
people and trade pay in, and roads, bridges and parks cost upkeep. Building over woods costs extra, and a
road over the river is a bridge. Citizens walk from home to work along the roads, each with a path over the
road grid.

The town is drawn through the engine's instancing path (`src/core/inst_set.odin`, `src/core/gl3d_inst.odin`):
buildings, roofs, roads, water and trees are rigid instances of three meshes, tinted per instance, and the
commuters are animated mannequins with baked pose palettes. A grown town runs to about 2,600 instances in
around ten draws. The auto quality governor runs in Auto by default (Settings: Quality). Its tier sets the
instance LOD distances, the pose rate, which LODs cast shadows and how many shadow cascades are redrawn
(`src/core/quality_scale.odin`, docs/AUTO-QUALITY.md).

**Loop:** Title -> Play -> build -> result screen (people, year, treasury, buildings, walkers) -> Play again,
Title or Quit.
**Win:** 2,500 people within six years (72 months of six seconds). **Lose:** the treasury below -1,000, or
six years without the goal.

| Action | Keyboard | Pad |
|---|---|---|
| Move the cursor (repeats while held) | W A S D, arrows | d-pad |
| Place the tool (hold and move to paint) | Space, E | A |
| Next tool | Tab | right shoulder |
| Road / Homes / Workshops / Market / Park / Clear | 1 - 6 | |
| Fast (three times the clock) | F | Y |
| Zoom in / out | Z / X | left shoulder / Back |
| Pause | Esc | Start |

Every action can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./city                          play in a window
    ./city --seed N                 headless: the good pilot must reach 2,500 people, the bad pilot must go
                                    bankrupt, invariants every step, every run twice for identical hashes; then
                                    the scripted input check
    ./city --input-check [--seed N] only the scripted input check: Title -> Play -> the good pilot builds
                                    through the cursor, the number keys and place -> win -> Play again -> fast
                                    -> the bad pilot goes bankrupt -> Title
    ./city --sweep A B              the good and bad pilots on seeds A..B
    ./city --shot F.ppm [--size WxH] [--month N] [--menu title|pause|settings|controls] [--result win|lose]
                                    one frame offscreen (SDL_VIDEODRIVER=offscreen); shots hold the High tier
    ./city --bench [--month N]      offscreen: the good pilot builds, one step a frame, with the governor in
                                    Auto on the measured frame times; prints the tier steps and frame times

The good pilot builds a planned town: streets every third row and every sixth column out from the highway,
a market row along the main street, a workshop block in every five, parks among the homes. It zones what
the demand asks for, nearest the highway first, and lays the next street when no lot is free. It reaches
2,500 people around month 32 on seeds 1-60. The bad pilot lays road after road and zones only workshops.
Nobody moves in, and the upkeep sinks it in about a year.

Gaps: no traffic (no cars, and no congestion on the roads); no services (power, water, fire, police); no
terrain height; the river and the woods are the only map features; the citizens are walkers, not
simulated people with homes and jobs of their own; art is boxes, roofs and spheres; GL renderer only
(Vulkan: see docs/SCALE.md).
