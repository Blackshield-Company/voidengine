# Scale: many entities, units and bullets

Genre Phase 6 (branch `feat/genre-phase6`, Dec 14, 2026). The systems a game needs when it has thousands of
things: archetype storage and a command buffer in the one ECS, instanced drawing of animated units, a uniform
grid for neighbour queries, the crowd on that grid, formations, and quality knobs the auto quality governor sets
for heavy scenes. Every one extends what was there; none is a second ECS, job system, crowd, culler or quality
system. Five starters and a debug lab use them.

| System | Files | What it is |
|---|---|---|
| ECS archetypes | `src/core/ecs_archetype.odin` (with `ecs.odin`, `ecs_query.odin`) | table storage per component set inside `Ecs_World`, command buffer, chunks on the job system |
| Instancing at unit counts | `src/core/inst_set.odin`, `inst_anim.odin`, `gl3d_inst.odin` | per-frame items culled, LOD'd and batched on the CPU; baked pose palettes; the engine mannequin |
| Spatial grid | `src/core/spatial_grid.odin` | counting-sort grid over points, deterministic queries |
| Crowd grid path | `src/core/crowd.odin` | the crowd's neighbour search on the grid, nearest-k avoidance, parallel velocity choice |
| Formations | `src/core/formation.odin` | line / column / wedge / box / blob slots, a crossing-free assignment |
| Quality knobs | `src/core/quality_scale.odin` (with `quality_auto.odin`) | per tier: instance LOD distances, pose rate, shadow LODs, crowd rate and neighbours, particles, cascades |

Where it is used:

- `examples/scale_lab` (compiled by `make check`): debug views and a bench.
- `examples/rts_skirmish --formations`: group moves in formation.
- Starters `--kind towerdef` (targets through the grid) and `--kind colony` (the biome map and the environment
  clock at colony size).
- `--kind shmup --hell`: a bullet pool, and the grid against a plain pass.
- `--kind horde`: a crowd of 420 instanced, animated foes.
- `--kind city`: about 2,600 instances, commuters, quality Auto.

## ECS archetypes

`Ecs_World` keeps its sparse-set pools (what `Ent_World` and every older game use). A component type can
instead live in **tables**: entities with the same set of table components share an archetype, and the
archetype stores one contiguous, 64-byte-aligned column per component plus the entity of every row. Adding or
removing a component moves the row along a cached edge, and removing a row swaps the last row into the hole.

```odin
w: ve.Ecs_World
ve.ecs_init_tables(&w)                    // every new component type goes to tables
// or: ve.ecs_init(&w); ve.ecs_table_register(&w, Pos) for single types
e := ve.ecs_create(&w)
ve.ecs_add(&w, e, Pos{})                  // same procs as before: add / get / has / remove / query / each
chunks: [dynamic]ve.Ecs_Chunk
ve.ecs_chunks(&w, &chunks, {Pos, Vel}, nil, 1024)
for c in chunks {
    pos := ve.ecs_chunk_column(&w, c, Pos)
    vel := ve.ecs_chunk_column(&w, c, Vel)
    for i in 0 ..< len(pos) { pos[i] += vel[i] * dt }
}
ve.ecs_parallel_chunks(&w, &js, {Pos, Vel}, nil, 1024, &ctx, integrate_chunk) // the same on the job system
cmd: ve.Ecs_Commands                      // structural changes from inside a walk
ve.ecs_defer_destroy(&cmd, e); n := ve.ecs_defer_create(&cmd); ve.ecs_defer_add(&cmd, n, Pos{})
ve.ecs_flush(&w, &cmd)                    // at a sync point, in record order
```

- `ecs_add`, `ecs_get`, `ecs_has`, `ecs_remove`, `ecs_count`, `ecs_destroy_entity`, `ecs_query`,
  `ecs_each2` / `_each3` and `ecs_parallel_each` route by the type's storage, so code written for the pools
  runs unchanged on tables.
- Pointers from `ecs_add` / `ecs_get` stay valid until the next structural change.
- The chunk list is built serially in archetype creation order. A system whose result depends only on its
  chunk gives the same result with or without workers; the bench checks this (`parallel_equals_serial`).
- Command buffers can be one per worker, flushed in worker order (`ecs_flush_all`).
- Zero-size tags (`Selected :: struct {}`) work through the command buffer.
- Measured (scale lab `--bench`, release build): updating Pos += Vel over 100k entities takes 0.55 ms serial
  and 0.10 ms in parallel chunks. The sparse-set join on the same data takes 0.70 ms. An add-and-remove move
  costs about 30 ns, a command-buffer op about 25 ns.

Tests: `tests/test_ecs_archetype.odin`.

## Instancing at unit counts

A frame's things are items in an `Inst_Set`. Each item has a kind (one model), a transform and a tint; animated
kinds also have a clip and a time. `inst_set_build` then does the following:

- culls each item against the view, with the same sphere test as the GPU cull pass (`r3d_cull_instance`);
- picks a LOD by distance (`Inst_Lod_Settings.dist`, scaled by `lod_scale`);
- picks the pose palette row (a coarser pose step further out, scaled by `pose_scale`);
- bins the items by (kind, LOD) with a counting sort, so each batch is one contiguous run of matrices and
  `Inst_Ext` records (tint, palette row).

The per-item pass runs in chunks on the job system. The binning is serial and keeps submission order, so the
result is the same with or without workers.

```odin
ve.inst_set_init(&set)                                        // or with Inst_Lod_Settings for your scale
k := ve.inst_kind_from_model(&set, "unit", &model, &bake)     // once; rigid kinds pass no bake
ve.inst_set_clear(&set)                                       // each frame
ve.inst_set_add(&set, k, xform, tint, int(clip), time)
ve.inst_set_build(&set, cam.position, &frustum, &js)
ve.gl3d_inst_draw(r, &pbr, &set, models, palettes)            // and with shadow = true per cascade
```

- **Pose palettes** (`inst_anim.odin`): `r3d_anim_bake` samples every clip of a model's skin into one flat
  palette of skinning matrices. `gl3d_anim_palette_upload` puts it in a texture buffer, and the vertex shader
  reads an instance's four joints from it (`u_instanced = 2`). Thousands of units share one skeleton and one
  upload. Per instance only the clip, the time and the tint change. `once = true` holds the last frame (a
  death clip).
- **The mannequin**: `r3d_mannequin_build` makes a skinned figure with idle, walk, run, attack and die clips and
  two mesh LODs. A crowd needs no imported asset.
- **Rigid kinds** (the city's blocks, roofs and trees; the horde's embers and bolts) use the same path without a
  palette, tinted per instance.
- **Stats**: `Inst_Stats` holds submitted, visible, culled by frustum / distance, batches, draws, triangles,
  per-LOD counts and build ms. `inst_stats_overlay_draw` draws them as a panel.
- Measured (scale lab, AMD Ryzen 7 9800X3D integrated graphics, radeonsi, Mesa 26.3.2, GL 4.6 core, offscreen,
  release build):
  - The build takes 0.20 ms for 100k items in parallel (0.61 ms serial).
  - Two armies of formed mannequins, four shadow cascades, glFinish:

| Units | Visible | Instanced draws | Triangles | Frame (ms) |
|---|---|---|---|---|
| 1,000 | 1,000 | 8 | 104k | 15.3 |
| 4,000 | 2,905 | 12 | 373k | 22.5 |
| 10,000 | 4,856 | 12 | 560k | 27.1 |
| 20,000 | 7,455 | 16 | 798k | 31.9 |
| 40,000 | 11,888 | 16 | 1.05M | 40.0 |

The CPU submit is under 1.5 ms at every count; the rest is the GPU.

Tests: `tests/test_inst_scale.odin` (the mannequin bake, frames, batching and culling).

## Spatial grid

`spatial_grid_build(&g, points, cell)` is a counting sort (two passes, no maps, no per-cell allocations). Inside
a cell the points keep their index order, so `spatial_grid_query` returns the same ascending list a brute-force
scan does. Other procs:

- `spatial_grid_nearest`: the nearest point within a radius;
- `spatial_grid_span` / `spatial_grid_cell_items`: walk the cells yourself;
- `spatial_grid_build_bounds`: a fixed box;
- `sorted = false` skips the final sort when the caller does not need index order.

Measured: building over 20k points takes 0.10 ms. 2,000 queries take 1.6 ms on the grid against 16.8 ms brute
force, with equal results.

Where the grid pays depends on queries per step. The bullet-hell bench (`shmup --hell-bench`) found:

- at 16k bullets: 32 queries 93 µs on the grid against 271 µs for a pass; 8 queries 69 against 77 µs;
- with 2 queries a step the pass wins (66 against 28 µs).

So the shmup's hell mode, with one player, uses the pass. The horde and towerdef, with many queries, use the
grid.

## Crowd grid path

`crowd_step` keeps its original brute-force step below `CROWD_GRID_AUTO` (256) agents. From there on, or with
`use_grid`, the step works like this:

- The neighbour search goes through the grid. Each agent avoids its nearest `max_neighbors` (ties by index).
- The velocity choice runs in chunks on `jobs`. Each agent writes only its own velocity, so the result is the
  same with or without workers.
- The separation pass walks grid pairs.
- `parked_yield` makes walkers shoulder through parked agents, and the parked step aside (formations, hordes).
- `no_grid` forces the old step for comparisons.

Measured crowd step:

| Agents | Grid (ms) | Grid, parallel (ms) | Brute force (ms) |
|---|---|---|---|
| 100 | 0.41 | 0.41 | 1.14 |
| 500 | 2.55 | 1.35 | 18.1 |
| 1,000 | 5.36 | 1.60 | 59.7 |
| 2,000 | 10.3 | 1.97 | 202 |
| 5,000 | 24.4 | 3.38 | skipped |

## Formations

```odin
f: ve.Formation
ve.formation_make(&f, .Wedge, n, spacing = 1.2)   // .Line, .Column, .Wedge, .Box, .Blob
ve.formation_place(&f, centre, facing)           // world slots
ve.formation_assign(&f, unit_positions, &assign) // unit i -> slot assign[i]
```

The slots are crowd goals, so a formation keeps its shape through a crowd and reforms after an obstacle on its
own. The assignment works in three steps:

1. Rank units and slots by depth along the facing and cut them into the slots' rank sizes.
2. Match them in rank-and-file order.
3. Improve by swaps while a swap shortens the summed path (2-opt).

A minimal-total assignment of straight paths has no crossing pair.

- Up to `FORMATION_FULL_2OPT` (2,048) units every pair is tried.
- Above that, only pairs within a window of about two ranks are tried, so a few far crossings can remain.
- Units already standing in their slots keep them, through a grid pass.

`rts_skirmish --formations` shows a group move. The scale lab's `formations` view shows all five shapes.

Tests: `tests/test_crowd_scale.odin` (grid equals brute force, crowd determinism and overlap, formation slots, stability, a march, 6,000 units with jitter 0 and 0.3), `tests/test_quality_scale.odin` (the knobs).

## Quality knobs for heavy scenes

The governor's tier (`quality_auto.odin`) also picks a row of `R3D_QUALITY_SCALE`:

- instance LOD distances, pose rate and shadow-casting LODs;
- crowd steering rate (`Crowd_Pacer`) and neighbours;
- particles per emitter;
- shadow cascades redrawn for heavy instanced casters.

The same hysteresis applies. The table and the apply procs are in [AUTO-QUALITY](AUTO-QUALITY.md) ("Scale
knobs").

The horde and city starters run the governor in Auto by default. Measured on the hardware above (`--bench`,
the good pilot playing one step a frame, glFinish):

- **horde**: from High, three steps down (at 67 s, 84 s and 100 s, as the foes reach 420) to Performance.
  Frame p50 16.4 ms, p95 19.1 ms.
- **city**: one step up to Very high while the town is small (month 6), back to High at month 31 with 2,400
  instances. Frame p50 13.4 ms, p95 19.1 ms.
- **scale lab** at 40k units: Ultra to Performance in five steps. Frame p50 from 41.8 ms to 24.9 ms (the scene
  is heavier than the budget at every tier on this GPU).

## Debug lab

```
scale_lab --shot F.ppm --view units|instancing|crowd|formations|quality|archetypes [--seed N] [--units N]
scale_lab --bench [--seed N]
```

The views:

- **units**: two armies of animated, instanced mannequins.
- **instancing**: the same, tinted by LOD, with the stats panel.
- **crowd**: the grid from above, cell occupancy, one agent's neighbour search.
- **formations**: the five shapes forming up.
- **quality**: the governor on a scripted heavy-scene trace, with its knobs.
- **archetypes**: an ECS world's archetypes, rows, chunks and a command-buffer flush.

`--bench` prints the SCALE lines quoted above. It exits 1 if parallel results differ from serial or the grid
differs from brute force.

## Starters

| Kind | Game | Uses |
|---|---|---|
| `towerdef` (2D) | Ford of Ashes: 15 waves on a seeded road | towers find targets through the spatial grid |
| `colony` (2D) | Hollowmere: five settlers through a year | biome map, environment clock and weather, needs-driven work |
| `shmup --hell` (2D) | four seeded boss phases | pooled bullets (slots and a free list), grazes, the grid against a pass |
| `horde` (3D) | Lantern Tide: hold until dawn against 420 foes | crowd grid path, instanced mannequins, weapons through the grid, quality Auto |
| `city` (3D) | Riverbend: 2,500 people within six years | instanced town (rigid kinds tinted per instance), commuter paths, quality Auto |

Each has Title / Pause / Settings / Controls, a result screen with Play again, `--shot` with `--menu` and
`--result`, a seeded headless check with a good and a bad pilot run twice for identical hashes, a scripted
input check through its own bindings, starter-menu tests, and `make new` / `make templates-check` wiring.

## Determinism

- ECS chunks, the instance build and the crowd's parallel velocity choice give the same results with or
  without workers.
- The grid's queries return index order.
- The horde steers its crowd at a fixed 15 Hz inside the simulation, so the quality tier does not change the
  game. The governor only changes how it is drawn.
- Shots fix the tier at High so a seed gives the same picture.

## Vulkan

The data side is backend-neutral: tables, chunks, the grid, the crowd, formations, the instance build, the
bakes and the knobs. The draw side (`gl3d_inst.odin`: the `Inst_Ext` ring, palette texture buffers,
`u_instanced = 2`) is GL only. The Vulkan path (`vk3d*.odin`, docs/VULKAN-PORT.md) has no instanced-extension
draw yet, so the horde, the city and the scale lab are GL-only like every game today.

## Gaps

- **CPU culling.** Instanced batches with tints or poses are culled on the CPU in `inst_set_build`. The GPU
  cull / Hi-Z pass (`gl3d_cull.odin`) compacts matrices only and does not carry `Inst_Ext` records.
- **No GPU-driven animation.** Poses are baked frames (no blending between clips, no per-instance IK).
- **Four joints per vertex.** The palette is read for four joints per vertex.
- **The ECS has no** change detection, relations or queries cached across frames. `Ent_World` (names, scenes,
  hierarchy) stays on the sparse-set pools.
- **Formations** above 2,048 units can keep a few far crossings (the windowed 2-opt).
- **The crowd** is local avoidance only: goals come from flow fields or formations, and there is no global
  congestion model.
- **The horde governor** cannot get under budget at 420 foes on this integrated GPU at any tier: it settles at
  Performance, p95 about 19 ms.
- **The city** has no traffic, no services and no terrain height. Its walkers are paths, not simulated people.
- **Vulkan**: see above.
