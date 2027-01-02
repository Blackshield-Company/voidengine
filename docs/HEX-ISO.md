# Hex and isometric grids (genre Phase 5, ISO)

Two grid shapes beside the square ones, extending the tilemap and the tactics grid rather than forking them:
hex coordinates and a hex map type with paths and sight (`grid_hex.odin`), an isometric projection for any tile
grid (`tilemap_iso.odin`), and `grid_tactics.odin` working on hex maps through the same procs. Square grids keep
their own code (`pathfind.odin`, `grid_fov.odin`, `tilemap.odin`) unchanged.

## Hex coordinates (`grid_hex.odin`)

`Hex :: [2]int` is axial (q, r); cube coordinates (q, r, s = -q - r) are used for rounding and distance. Storage
is the game's own `w x h` array in offset coordinates (col, row): pointy-top hexes with shoved rows or flat-top
hexes with shoved columns, odd or even (`HEX_POINTY_ODD`, `HEX_POINTY_EVEN`, `HEX_FLAT_ODD`, `HEX_FLAT_EVEN`).
Everything is integer and deterministic except the pixel layer.

```odin
h := hex_from_offset({col, row}, HEX_POINTY_ODD)    // and hex_to_offset
n := hex_neighbor(h, 2); d := hex_distance(a, b); r := hex_rotate(h, 1)
line := hex_line(a, b)          // both ends included, distance + 1 hexes
ring := hex_ring(c, 3); area := hex_range(c, 2)
nearest := hex_round(fq, fr)    // cube rounding of fractional axial
layout := Hex_Layout{grid = HEX_POINTY_ODD, size = {20, 20}, origin = {40, 40}}
p := hex_to_pixel(layout, h); picked := hex_from_pixel(layout, mouse); corners := hex_corners(layout, h)
```

`Hex_Grid {w, h, kind, cost, opaque}`: move cost per hex (`HEX_BLOCKED` = 0 is impassable, 1..255 the cost to
enter) and optional opaque cells, slices the game owns. `hex_grid_in`, `hex_grid_index`, `hex_grid_hex`.

- `hex_path(&g, start, goal, max_expand)`: A* with the hex distance as heuristic (admissible with costs >= 1);
  returns the path, its total cost and ok.
- `hex_reach(&g, start, max_cost)`: Dijkstra costs to every hex within a budget (movement ranges).
- `hex_line_clear(&g, a, b)`: symmetric line of sight (both edge-nudged lines are tried; clear when either is, so a sees b exactly when b sees a).
- `hex_fov(&g, center, radius, visible)`: every hex in range with a clear line.

## Isometric (`tilemap_iso.odin`)

```odin
proj := Iso_Proj{kind = .Diamond, tile = {64, 32}, origin = {640, 80}, level_px = 16}
c := iso_to_screen(proj, {x, y}, level)                  // top-face centre at a height level
t, ok := iso_pick(proj, mouse, w, h)                     // flat maps
t, ok := iso_pick_heights(proj, mouse, w, h, heights)   // raised tiles: the frontmost top face under the point
for t in iso_draw_order(proj, w, h) { ... }              // back to front; iso_depth for sprites on tiles
q := iso_diamond(proj, t, level); iso_fill_quad(ren, q, col); iso_draw_block(ren, proj, t, level, col)
tilemap_render_iso(ren, tm, proj, colors, heights)       // a Tilemap as filled diamonds with sides
```

`.Diamond` lays the map as a rotated diamond (2:1 tiles); `.Staggered` shifts every other row by half a tile for
a rectangular footprint. Heights are levels raised by `level_px`; picking with heights looks at top faces only (a
point on a block's side picks nothing or the tile behind it, by design: it is what the player sees as "the tile").
`sdl_fill_convex` fills any convex polygon on the SDL renderer (hexes, diamonds).

## Tactics on hex maps (`grid_tactics.odin`)

`Tactics_Map` gains `shape` (`.Square` or `.Hex`, new fields last) and `hex` (the offset layout).
`tactics_map_make_hex(w, h, kind)` makes a hex map; `tactics_neighbors` (4 or 6) and `tactics_distance`
(Manhattan or hex) are used by the reach, path, range and line-of-sight procs, so every existing tactics proc
works on both shapes. Square maps behave exactly as before (the old tests pass unchanged).

## Where it is wired

- **Shardlands** (`--kind fourx`, examples/fourx): a 32 x 22 pointy-top map from the biome generator; units move
  with `hex_path` and `hex_reach` over biome move costs, the fog of war is `hex_fov` per faction, archers need
  `hex_line_clear`, the mouse picks with `hex_from_pixel`; the rival AI plans with the same calls.
- **pcg_lab** (examples/pcg_lab): `--view hex` (range, ring, field of view, A*, picking) and `--view iso` (a raised
  diamond map with height picking, staggered rows); `--bench` times A* on a large map.

## Tests

tests/test_grid_hex.odin: offset / axial / pixel round trips for all four layouts and picking at hex centres and
near corners; distance, ring sizes (6 r), range sizes (3 r (r + 1) + 1), line length and adjacency; A* optimal
against a Dijkstra reference on random cost maps and the blocked case; FOV symmetry; tactics reach and paths on a
hex map; iso pick round trips (diamond and staggered, with heights). tests/starter_menus/test_fourx.odin: a seeded
4X turn sequence identical on a rerun, the win and loss rules.

## Measurements

| What | Result |
|---|---|
| Hex A* corner to corner on 256 x 256 (12 % blocked, 23 % cost 2) | 7.6 ms mean over 10 runs, a 383-hex path (`pcg_lab --bench`, built without `-debug`) |
| Shardlands rival AI and round (two rivals, 32 x 22) | 0.65 ms per turn over a whole game (`fourx --seed 1`, `turn_ms`) |

## Gaps

- No hex tilemap renderer with textures (hexes are filled polygons); no hex-aware `Tilemap` storage type: games
  keep their own arrays, as the square tilemap does.
- Iso: no sprite sorting helper beyond `iso_depth`, no wall occlusion fading, no Vulkan / GL 3D iso camera
  preset (the 3D renderer can do an orthographic view, but nothing sets it up as iso).
- Hex A* has no hierarchical or cached path search for very large maps.
