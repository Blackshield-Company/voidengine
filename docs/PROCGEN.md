# Procedural generation (genre Phase 5, PCG)

The procedural kit extends what the engine already had: the `Rng` streams (`rng.odin`), the noise
(`noise_fnl.odin`) and the dungeon grid (`grid_dungeon.odin`). There is no second RNG, noise or grid: every
generator here fills a `Dungeon` (wall `[]bool` plus rooms), a `Wfc` grid of tile ids or a `Biome_Map`, so field of
view, fog, the nav grid, tilemaps and terrain take the results unchanged. Everything is deterministic for its seed.

| File | What |
|---|---|
| `rng.odin` | sub-seeds and splitting: `rng_seed_derive`, `rng_sub`, `rng_seed_chunk`, `rng_split`; `rng_pick_weighted`, `rng_shuffle` |
| `pcg_level.odin` | layouts (BSP, cellular-automata caves, drunkard walks, beside the rooms-and-corridors generator), prefab stamps, regions / connect / distances / farthest, key-lock order, Poisson-disk scatter, loot and spawn tables with depth windows, difficulty curves |
| `pcg_wfc.odin` | wave function collapse, tiled model: weights, adjacency rules or edge labels, fixed cells and borders, backtracking on a trail, restart budget, a contradiction report |
| `pcg_biome.odin` | height, moisture and temperature noise into biomes; into tilemaps and terrain3d heightfields |

## Seeds: one tree per run

A run seed fans out into a tree: one child per floor, chunk or system. `rng_seed_derive(seed, id)` is a pure
function, so floor 3 is the same whatever happened on floors 1 and 2, and drawing more loot never moves a layout.

```odin
floor_seed := rng_seed_derive(run_seed, u64(depth))
layout := rng_sub(floor_seed, 1)               // the stream for the layout
loot   := rng_sub(floor_seed, 2)               // and one for the loot
chunk  := rng_make(rng_seed_chunk(world, cx, cy))  // per 2D chunk, negative coordinates too
child  := rng_split(&live)                     // a child drawn from a live stream (advances it)
i := rng_pick_weighted(&r, weights[:])         // -1 when every weight <= 0
rng_shuffle(&r, items[:])
```

## Level toolkit (`pcg_level.odin`)

- **Layouts.** `dungeon_generate` (rooms and L corridors, as before), `dungeon_generate_bsp` (binary space
  partition, one room per leaf, siblings joined bottom-up: connected by construction; `Bsp_Params`),
  `dungeon_generate_caves` (cellular automata with birth / survive counts, small pockets filled, regions joined;
  `Cave_Params`), `dungeon_generate_drunkard` (walkers until a floor coverage; `Drunkard_Params`).
- **Prefabs.** `Pcg_Prefab` is a room template as text rows (`#` wall, `.` floor, space keeps what is there, any
  other character is floor with a marker that comes back as a `Pcg_Marker`); `dungeon_stamp`,
  `dungeon_find_prefab_spot` (a place where it fits over solid rock next to existing floor).
- **Validation.** `dungeon_regions` (flood fill labels), `dungeon_connected`, `dungeon_keep_largest`,
  `dungeon_connect_regions` (carves corridors between regions), `dungeon_distances` (BFS steps),
  `dungeon_farthest` (stairs go there), `dungeon_random_floor`.
- **Key-lock order.** `pcg_lock_solve(d, start, goal, locks)`: each `Pcg_Lock` is a door cell and its key cell;
  the solver returns an order to open them in, or not ok when a key sits behind its own door (or a cycle).
- **Scatter.** `pcg_poisson_disk` (Bridson, min distance holds), `dungeon_scatter` (Poisson spots on floor cells).
- **Tables.** `Loot_Table` of `Loot_Entry {id, weight, min_depth, max_depth, cost}`; `loot_pick`, `loot_odds`,
  `spawn_fill_budget` (buy spawns with a budget); `Difficulty_Curve` / `difficulty_at` (base plus per depth, times
  growth per depth, capped).

## Wave function collapse (`pcg_wfc.odin`)

```odin
rules: Wfc_Rules
water := wfc_rules_add_tile(&rules, 3)          // weight 3
sand  := wfc_rules_add_tile(&rules, 1)
wfc_rules_allow_all(&rules, water, sand)        // or wfc_rules_allow(&rules, a, .Right, b)
wfc_rules_from_edges(&rules, tiles[:])          // Wfc_Tile{edges = {right, down, left, up}, weight}
w := wfc_make(64, 64, &rules, seed)
wfc_restrict_border(&w, 1 << u64(water))        // constraints: borders, single cells, masks
wfc_fix(&w, 32, 32, rock)
res := wfc_solve(&w)                            // Wfc_Options{max_restarts, max_backtracks}
if !res.ok { fmt.println(res.why, res.contradiction) }
t := wfc_tile(&w, x, y)
wfc_destroy(&w)
```

The cell with the least entropy is collapsed by weight, then the rules are propagated. On a contradiction the
solver backtracks through a trail of changed cells (no grid copies), bans the choice and goes on; past the
backtrack budget it restarts from the constraints; past the restart budget it reports the failure with the
cell found empty and a reason. Constraints that contradict each other are reported without search. Up to
`WFC_MAX_TILES` (64) tiles: a cell's options are a `u64`.

## Biomes (`pcg_biome.odin`)

`biome_map_generate(w, h, BIOME_PARAMS_DEFAULT, seed)` makes height, moisture and temperature fields (each with
its own sub-seed; `Biome_Params` sets the frequencies, sea level, bands, island falloff, temperature lapse with
height and a north-south latitude gradient) and classifies
every cell: ocean, coast, beach, desert, savanna, grassland, forest, rainforest, swamp, taiga, tundra, snow, hills,
mountain. `biome_at`, `BIOME_NAMES`, `BIOME_COLORS`, `biome_histogram`; `biome_map_to_tilemap` (an id per
biome) and `biome_map_to_heightfield` (fills an `R3D_Heightfield` for terrain3d).

## Where it is wired

- **Deepwell** (`--kind roguelike`, examples/roguelike): five floors from the layouts (rooms, BSP keep, caves,
  drunkard tunnels, a BSP crypt with a stamped shrine), vault prefabs on floors 2-4, stairs at the farthest cell,
  spawns bought on a difficulty curve with depth windows, loot at Poisson-disk spots; every floor checked
  connected; meta unlocks saved between runs.
- **Shardlands** (`--kind fourx`, examples/fourx): the hex map is a biome map; resources at Poisson-disk spots.
- **pcg_lab** (examples/pcg_lab): debug views (`--view wfc|dungeon|biomes`) and the timings below (`--bench`).

## Tests

tests/test_pcg.odin (10 tests): sub-seed purity and independence, chunk seeds, splitting; every layout connected
and identical per seed; regions and farthest; key-lock order and the unsolvable case; prefab stamps and markers;
Poisson min distance; loot distribution within 1 % of the computed odds, depth windows, spawn budgets; WFC solves
a known rule set with a water border and a fixed cell, is deterministic and valid; contradictions reported; biome
determinism, the tilemap and heightfield outputs. Starter checks: Deepwell and Shardlands (`--seed N`).

## Measurements

`pcg_lab --bench --seed 1` (`odin build` without `-debug`, one core of the dev machine, Dec 14 2026):

| What | Result |
|---|---|
| WFC 64 x 64, terrain chain (5 tiles, water border, fixed rock) | 66.5 ms mean, 66.8 ms worst over 50 seeds; 0 restarts, 0 failures |
| WFC 64 x 64, roads from edge labels (12 tiles, closed border, fixed crossing) | 71.8 ms mean, 76.0 ms worst; 0 restarts, 0 backtracks, 0 failures |
| Rooms and corridors 80 x 50 | 0.008 ms per floor; connected 1000 / 1000 seeds |
| BSP 80 x 50 | 0.011 ms per floor; connected 1000 / 1000 |
| Cellular caves 80 x 50 | 1.25 ms per floor; connected 1000 / 1000 |
| Drunkard walks 80 x 50 | 0.05 ms per floor; connected 1000 / 1000 |
| Biome map 256 x 256 | 25 ms |

## Gaps

- WFC is the tiled model only: no overlapping model (learning patterns from a sample image), no symmetry
  expansion of tiles, 64 tiles at most; the rule sets in the tests and the lab never need a restart, so the
  restart path is covered by contradiction tests rather than by a hard rule set.
- No rooms-with-themes or lock-and-key generator that places keys itself (the solver checks an order you give).
- Biomes have no rivers, erosion or plate tectonics.
