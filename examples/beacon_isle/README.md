## Beacon Isle

A voxel sandbox starter on the engine's block worlds (docs/VOXELS.md). The island is made of blocks:
grass, dirt, stone, sand, trees, crystal clusters a few blocks under the ground and magma deep under some
of it. It is generated from the seed on the streamer's worker threads, in columns of 16 x 48 x 16 blocks
round the player (`src/core/voxel.odin`), and drawn as greedy meshes with corner occlusion, one per chunk
(`src/core/gl3d_voxel.odin`). The sea is `gl3d_water`, the sky follows the game clock (`env_time`): a game
hour lasts 10 s and night falls at 20:00.

**Loop:** Title -> Play -> dig crystal, build up, light the beacon -> result screen -> Play again, Title or
Quit.
**Win:** place a crystal at block height 30 or above: the beacon lights.
**Lose:** your health runs out. Standing on magma burns (40 a second). At night (20:00 to 05:00) the cold
takes 2 a second unless a lamp is within 6 blocks.

Digging takes as long as the block's hardness (leaves 0.15 s, dirt 0.35 s, stone 0.8 s, crystal 1 s;
magma and bedrock cannot be dug). A dug block goes into the bag (grass gives dirt). Placing puts the selected
block on the face under the crosshair. A placed crystal is a **lamp**, and one at height 30 or above is the
**beacon**. The hotbar holds dirt, stone, wood, sand and crystal; you start with 4 dirt. To get up there,
pillar: look down, jump and place a block under your feet.

| Action | Keyboard / mouse | Pad |
|---|---|---|
| Move | W A S D | left stick |
| Look | Q / E, arrows | right stick, shoulders |
| Sprint | Left Shift | left stick press |
| Jump | Space | A |
| Dig (hold) | F, left mouse | right trigger |
| Place | R, right mouse | X |
| Next block / pick one | X / 1-5 | Y |
| Pause | Esc | Start |

Every action and axis can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./beacon_isle                          play in a window
    ./beacon_isle --seed N                 headless: the good pilot digs two crystals, stocks blocks, pillars up
                                           and lights the beacon (must win), the bad pilot digs down into magma
                                           (must lose), invariants every step, every run twice for identical
                                           hashes; the world check (the island mid-run saved to a temp folder
                                           and loaded into a fresh one, block for block; the edits stream out
                                           150 m away and come back); then the scripted input check
    ./beacon_isle --input-check [--seed N] only the scripted input check: Title -> Play -> lit -> Play again ->
                                           burned -> Title -> Play -> pause -> Title, through the game's own bindings
    ./beacon_isle --shot F.ppm [--size WxH] [--at SECONDS] [--view edit] [--menu title|pause|settings|controls] [--result win|lose]
                                           one frame offscreen (SDL_VIDEODRIVER=offscreen); by default the good
                                           pilot digging its way to crystal; --view edit: the pillar it built
                                           and the pit it dug, from outside

The seed shapes the whole island. The simulation streams and primes the columns round the hero every step
(`vox_world_prime`), so the worker threads' timing never changes a run. The renderer remeshes dirty chunks
on a job pool and uploads up to a few changed chunks a frame.

Where to change things: `game.odin` holds the block table (`BLOCKS`: colour, hardness, surface texture,
glow), the generator (`gen_height`, `gen_cluster`, `gen_block`), the rule (`sim_step`) and the pilots;
`render.odin` holds the camera, the lights and the HUD.
