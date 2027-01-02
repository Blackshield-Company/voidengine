# Open worlds: streaming, water, GI over streamed cells, and the starters on them

Genre Phase 8. One open world built from parts that already existed: the Streamer and its worker threads, the
floating origin, the terrain chunk grid with geomipmap LOD, the collision world's terrain tiles, prop scatter,
impostors, the world edit log, the probe grid and the live reflection probes. Each new file extends those; none
replaces them. All of it is our own design.

| Piece | File(s) | What it is |
|---|---|---|
| **WLD** streaming | world_stream.odin, gl3d_world.odin, ui_world_map.odin | a world declared once (`World_Desc`, code or `.vworld.json`), square cells streamed round a focus on worker threads, a memory budget, the floating origin, per-cell edits kept while a cell is away and saved; the GL view (terrain LOD, props full and as impostors) and a debug map |
| **WAT** water | water3d.odin, gl3d_water.odin | an ocean of up to four sine waves, lakes and rivers with a current; an exact CPU height query; buoyancy columns on rigid bodies, a boat, swimming on the KCC; the GL water (refraction, depth tint, foam, Fresnel over the env light) and the underwater pass |
| **GI** over streamed cells | world_gi.odin | one probe grid that follows the camera, traced against the loaded cells under it; cells that stream in, out or change relight, the rest keep their light; a sun or sky change relights the grid; two live reflection probes leapfrog the camera |
| Crafting | craft.odin | recipes over the Inventory, an optional station, all or nothing |
| Trading | trade.odin | a market over the Inventory: prices from stock against a target, ask / bid spread, buy / sell against credits and a hold capacity, restock |
| Space steering and docking | flight3d.odin | `fly_space_steer` (a direction, a velocity and an up into assisted 6DOF controls), `Fly_Dock_Port` / `fly_dock_check` |

Starters: `--kind openworld` (examples/wilds, "Emberwild"), `--kind survival` (examples/castaway, "Castaway"),
`--kind space` (examples/starlane, "Starlane"), `--kind extraction` (examples/ashfall, "Ashfall").
examples/world_lab is the lab: checks, benches and the debug views (compiled by `make check`, run by
`make samples`).

## Streaming (world_stream.odin)

A `World_Desc` holds the seed, the cell size (metres) and resolution, the chunk size, the load / unload / full /
prop radii, the budget in MB, the worker count, how many finished cells the main thread may integrate a frame, the
water level, the floating origin's threshold and snap, the height function (base, amplitude, frequency, octaves,
ridges, an island falloff), the prop kinds (per cell, height and slope limits, scale, spacing, radius) and points
of interest (flattened if asked). `world_desc_load` reads it from a `.vworld.json` (the starters `#load` theirs).

**Authored ground** (`shapes` in the description). The noise gives the land; shapes put the parts a game must
decide where it wants them. A `"path"` is a line of points with a flat bed `width` metres wide that blends back to
the ground over `falloff`: a road, a river bed, a ditch. With `follow` the bed keeps to the ground under each point
(a point's y is then an offset); without, y is the bed's height. `depth` lowers the bed under its line. A `"mound"`
is one point where the ground rises by `depth` (negative: a hollow), easing out past `width` / 2 over `falloff`.
`paint` 1 to 4 paints the bed with a ground layer, and `clear` keeps scattered props that far from a path's edge.
Order: noise, the painted height map, mounds, paths in the order given, then the flattened points of interest. `world_paint_at` and
`world_path_clears` answer the same questions for a game's own placing.

```
shapes: [
    {name: "mill road", kind: "path", points: [[0, 0, 0], [40, 0, -180], [10, 0, -400]], follow: true, width: 5, falloff: 6, paint: 3, clear: 1},
    {name: "the river", kind: "path", points: [[-600, 9, 80], [600, 7, 120]], width: 18, falloff: 14, depth: 2.5, paint: 2},
    {name: "gallows hill", kind: "mound", points: [[-500, 0, 520]], width: 30, falloff: 110, depth: 24},
]
```

**A painted height map** (`heightmap` in the description; heightmap3d.odin). A greyscale PNG becomes the ground, at a
real-world scale: `size` is the metres it covers in x and z (z 0: from x and the image's shape), `low` and `high`
the heights of black and white, `corner` the world position of its first pixel (north-west). Use 16 bits: over 400 m
of height an 8-bit image has steps of 1.6 m, a 16-bit one of 6 mm. `edge` blends the border into the noise over that
many metres. `splat` is an optional RGBA PNG painted over the same square, a ground layer per channel (grass, rock,
sand, snow); without it the layers follow height and slope as elsewhere. Black means grass, and an image without alpha
has no snow. `splat_res` sets the splat texels a cell side gets (a power of two up to 512; 32 if left out), since
painted detail needs more than the default.

```
heightmap: {file: "assets/valley_height.png", splat: "assets/valley_splat.png",
            corner: [-1024, -1024], size: [2048, 0], low: -4, high: 420, edge: 60},
splat_res: 128,
```

Any tool that writes a 16-bit greyscale PNG will do (up to 16385 pixels a side; RAW and EXR are not read). A world
whose map is missing or unreadable does not start: `world_stream_init` prints why and returns false. The ground is
sampled at the cell resolution (`cell_quads`), so a map finer than that loses detail. Outside the streamed world,
`r3d_heightmap_load` and `r3d_heightfield_from_map` make one `R3D_Heightfield` for `r3d_terrain_init`. To see a map:

```sh
python3 tools/gen_heightmap.py /tmp/map      # a demo valley, or bring your own
./world_lab --heightmap /tmp/map/height.png --splat /tmp/map/splat.png --map-size 2048 --map-low -4 --map-high 420 \
    --view map --shot map.ppm                # --view ground stands on it
```

```
ws: World_Stream
world_stream_init(&ws, desc, &collision)      // collision optional: each loaded cell is a terrain tile in it
world_stream_prime(&ws, focus)                // load what is round the focus now (title screens, tests)
each frame:
    world_stream_update(&ws, focus)           // may rebase: shift what you own by ws.shift
    focus -= ws.shift
height := world_stream_height(&ws, x, z)      // local space, edits included
world_stream_props_near(&ws, p, radius, &hits)
key, id := world_stream_place(&ws, kind, pos, yaw, scale)
world_stream_remove(&ws, key, id)             // an edit of that cell
world_stream_edit_height(&ws, x, z, radius, delta)
blob := world_stream_save(&ws); world_stream_load(&ws, blob)
```

- Cells are generated on the Streamer's workers, nearest first: heightfield, props, ground splat. The main thread
  integrates at most `integrate_per_frame` a frame: replays the cell's edit log, builds the `R3D_Terrain` chunk
  grid (skirts sized from the cell's own LOD error) and adds the heightfield to the collision world.
- Cells past `unload_radius` go; when the budget is full, the farthest go first. Their edits stay.
- Coordinates: world positions are f64, local ones f32 (world minus the origin offset). Props keep x, z relative
  to their cell corner, so they never drift. A rebase moves every cell, every prop and the collision tiles, and
  calls the origin hooks (water, GI, the game's own).
- Edits (placed, moved, removed props; height brushes) apply at once to loaded cells and replay when a cell
  streams back. The save holds every cell's edit log, not the generated data.
- `r3d_world_add_heightfield` keeps the collision tiles sorted by origin, so a query does not depend on the order
  in which cells loaded.

**The GL view** (gl3d_world.odin): one `GL3D_Terrain` grid and its ground layers draw every cell; each cell has its
own height and splat textures, uploaded when it streams in or changes and freed when it goes. Chunks pick their LOD
from the eye and are frustum culled. One model per prop kind (`gl3d_world_kind_build` bakes an impostor level):
full within `full_radius`, the far level out to `prop_radius`, all instanced through the PBR path. `gl3d_world_sync`
uploads and frees, `gl3d_world_prepare` culls and builds instance lists, `gl3d_world_draw` and
`gl3d_world_draw_shadow` draw. `gl3d_world_forget` starts over for a new stream of the same world (a new round).
`ui_world_map` draws the cells by LOD ring, the radii and the budget.

**Determinism.** Streaming runs on worker threads, so when a cell arrives depends on timing. The starters keep their
runs identical anyway: the simulation only looks `NEAR` metres round the player (150 m in Emberwild and Ashfall,
140 m in Castaway), samples the stream at nine points round the player every step and, if a cell it needs is not in
yet, loads it at once (`world_stream_prime`, counted as `primes=` in the check line). Prop searches stay inside that
radius, and the hashes digest the edit logs in an order that does not depend on load order. A drawn frame may lag
a cell behind; a simulated step never does.

## Water (water3d.odin, gl3d_water.odin)

```
ww: Water_World
water_add_ocean(&ww, level)                          // default swell, or up to four Water_Wave
water_add_volume(&ww, .Lake / .River, level, rect, flow)
world_origin_add_hook(&ws.origin, water_origin_hook, &ww)
each step: water_step(&ww, dt)
s := water_sample(&ww, x, z)                         // ok, body, height, normal, flow (the current)
boat := water_boat_make(&bodies, pos, yaw); water_boat_step(&ww, &bodies, &boat, dt)
water_buoy_apply(&ww, &bodies, body, &buoy, dt)      // any rigid body with buoyancy columns
r3d_kcc_swim_step(&kcc, &collision, &ww, wish, rise, dt)   // true while swimming
gl3d_water_draw(r, &gwt, &ww, &env); gl3d_water_underwater(r, &gwt, &ww, body, depth)
```

Waves are sums of sines with phases taken in world coordinates (f64) and wrapped, so the height is exact at any
distance from the origin and the GPU surface (the same sines, same base phases) is the one boats float on. Buoyancy
is per column: the submerged part of each gives rho·g·volume up, drag against the water's own velocity and
angular damping. An upright box settles at draft = mass / (rho · area) (tested). The boat is driven like
`R3D_Vehicle`: a propeller, a rudder proportional to the flow past it, a keel. Swimming wraps the on-foot
controller: chest deep it floats with the head out, shallow it walks again.

The GL water draws after the opaque scene from a copy of its colour and depth: refraction offset by the normal,
Beer-Lambert tint and fog over the body's clarity, shoreline foam, the env lighting (sky, IBL, local probes, the
sun's glint, shadows, fog) mixed by Fresnel. Under the surface the underwater pass tints and fogs the frame and
draws the surface from below.

## GI and reflections over streamed cells (world_gi.odin)

```
gi: World_Gi
world_gi_init(&gi, &ws, &jobs, spacing, size)       // registers its origin hook
world_gi_bake(&gi, &ws, cam, sun_dir, sun_color, amb_up, amb_down)   // optional: a full first light
each frame, after world_stream_update and gl3d_env_update:
    world_gi_update(&gi, &ws, cam, sun_dir, sun_color, amb_up, amb_down)
    gl3d_env_set_probe_grid(&env, &gi.grid)
refl: World_Refl; world_refl_update(&refl, &live, cam)   // before the live capture
```

- One `R3D_Probe_Grid` follows the camera (x / z in probe steps, whole cells up and down with the ground). Its
  tracing mesh is the loaded cells under it: terrain at a coarser step with albedo from the splat, and a box per
  prop (`world_gi_set_prop_albedo` per kind).
- A cell under the grid that streams in, streams out or changes (an edit bumps its version) rebuilds the mesh and
  marks only its probes dirty; they relight first within the grid's budget.
- A change of the sun or of the sky ambient (time of day, weather) past a small threshold marks the whole grid, so
  a new hour relights in a grid's worth of budget. This closes "a sun change marks nothing" for streamed worlds
  ([PROBE-GI](PROBE-GI.md)).
- A rebase moves the grid and the mesh without relighting.
- `World_Refl`: two live probe slots leapfrog the camera. When it is `move` metres from the newest capture the
  other slot is re-centred and captured, and the env blends the two boxes, so reflections crossfade instead of
  popping. A rebase shifts both boxes.

world_lab `--view gi --hour H` shows it with a chrome ball; `--gi-bench` measures it.

## Crafting and trading

`craft.odin`: `Craft_Recipe{id, name, inputs, output, station}`; `craft_can`, `craft_missing`, `craft_make` (all or
nothing), `craft_available` (which recipes can be made with the stations in reach), `craft_find`. Castaway's axe,
shelter kit, campfire kit and stew (at the fire) are four recipes.

`trade.odin`: `Trade_Market` of `Trade_Good{id, base, stock, target, elastic, restock, drift}`. The price is
`base · clamp(1 + elastic·(target − stock)/target, 0.35, 3)`; `trade_ask` adds half the spread, `trade_bid` prices
the next unit sold (stock + 1) less half the spread, so a round trip at one station always loses money.
`trade_buy` / `trade_sell` move one unit at a time against credits, the Inventory, the stock and a capacity;
`trade_restock` drifts stock back to target; `trade_write` / `trade_read` save it.

## Space steering and docking (flight3d.odin)

`fly_space_steer(c, want_dir, want_vel, want_up, gain)` turns a wanted facing, velocity and up into
`Fly_Controls` for a craft in space mode with flight assist: AI pilots and docking computers fly through the same
controls the player does. `Fly_Dock_Port{pos, normal, up, half, vel, max_speed, max_angle, max_roll}` is a slot;
`fly_dock_check` reports along / lateral / closing speed, the nose angle and roll, and whether the craft is inside,
aligned, slow and so docked. Large distances use the existing `Fly_Origin` (Starlane flies 300,000 km from the
world origin with hundreds of rebases a run).

## The starters

| Kind | Example | Rule | Controls (keyboard) |
|---|---|---|---|
| `openworld` | wilds, "Emberwild" | light the three beacons (clear each hill's raiders, hold interact 1.5 s); lose at 0 health or 720 s | WASD, Q/E camera, Shift sprint / gallop, Space strike, F light, R ride |
| `survival` | castaway, "Castaway" | last three nights with a shelter; lose at 0 health (hunger, cold) | WASD, F gather, 1-4 craft, B build, X eat, C continue the saved island |
| `space` | starlane, "Starlane" | reach 12,000 credits; lose when the hull breaks, the tank runs dry far out, or at 1,500 s | W/S thrust, A D R F strafe / lift, arrows pitch / yaw, Q/E roll, J cruise, G docking computer, T target, 1-3 / B / N / V / Space at a station |
| `extraction` | ashfall, "Ashfall" | extract from a lift pad (hold 3 s, no husk within 14 m); lose at 0 health or at 300 s; the bag goes to the stash only on extraction | WASD, Space strike, F open / call the lift, H medkit |

Each has Title / Pause / Settings / Controls, a result screen with Play again / Title / Quit, rebinding, and:

- `--seed N`: the good pilot must win, the bad pilot must lose, invariants every step, each run twice with
  identical hashes; Castaway also saves and loads the island and walks it past the unload radius and a rebase;
  Ashfall checks the stash through a temp folder; then the scripted input check through the game's own bindings.
- `--input-check`: only the scripted input check.
- `--shot F.ppm` with `--menu`, `--result`, `--at` (and `--hour` / `--weather` in Castaway): one offscreen frame;
  the shot line adds the CPU time of the shot frames.

`make new NAME=x KIND=openworld|survival|space|extraction` copies the starter and its `data/`; templates-check
builds, checks and smokes each.

## Measurements

Ryzen 7 9800X3D, release builds (`-o:speed`), offscreen, `nice -n 19`. Full numbers and commands in the Phase 8
measurements file kept with the shots; the headline:

| What | Number |
|---|---|
| world_lab trip, 23.4 km at 80 m/s, 20 rebases | ~1,450 cells in, ~1,400 out, none evicted, never a missing cell under the player |
| Stream update (main thread) | p50 0.009 ms, p95 0.07 ms, max 0.3 ms |
| Cell generation (worker) / integration (main) / unload | 0.17 ms avg (0.5 max) / 0.1 ms max / under 0.01 ms |
| Memory | 8.7 KB per loaded cell as the headless stream counts it, peak 0.66-0.67 MB against world_lab's 1.2 MB budget; drawn, 0.53 MB of GPU textures for 57 cells |
| Rebase | under 1 µs for the stream itself |
| Edit / save / restore | 46 µs a prop edit; save 4-5 µs (257-341 B); restore (load and replay) 4.6 ms |
| Drawn trip (offscreen GL) | frame p50 30 ms, p95 38-40 ms, max ~380 ms (the first frame); cell upload 0.8-2.2 ms max (three seeds) |
| Water step (buoyancy, boat, bodies) | 5.6 µs avg, 10 µs max (18 columns) |
| GI over streamed cells | update p50 0.9 ms, p95 1.1 ms; 28 ms of tracing per relit cell, spread over frames on 4 workers; an edit relights in ~135 frames, a new hour in ~154 |
| Starter sim step | Starlane 0.6 µs, Castaway 6 µs, Ashfall 7 µs, Emberwild 9 µs |
| Starter shot frame (CPU, offscreen) | Starlane 1.4 ms, Ashfall 21 ms, Castaway 26 ms, Emberwild 35 ms (p50) |

The offscreen frame times are CPU time of the frame through SDL's offscreen driver and are not a windowed GPU
benchmark.

## Vulkan

The CPU side is renderer-independent: streaming, the edit log and saves, the water queries, buoyancy and swimming,
the GI tracing, crafting, trading and the flight code. The drawing is GL only: `vk3d` has no streamed-world
terrain pass, no water pass and does not upload a probe grid or capture live probes (the probe GI gap in
[KNOWN-GAPS](KNOWN-GAPS.md)). The four starters and world_lab draw with GL.

## Gaps

See [KNOWN-GAPS](KNOWN-GAPS.md), "Genre Phase 8 open worlds".
