# Baked lighting in scenes

Sky visibility, bounce light (irradiance volumes) and reflection probes are
placed in a level's scene document like any other node and baked offline. The
game only loads the results. The engine code is in `src/core/bake_scene.odin`.
The bakes themselves are `r3d_skyvis.odin`, `r3d_irradiance.odin` and
`r3d_refprobe.odin`, described in RENDERING-LOOK.md.

## Place

In Studio, use **Edit > Create bake volume / reflection probe / bake
lighting / bake light**. You can also add nodes with these `kind` props by
hand. SceneView draws the `bounds` box. Move, turn and scale the node to fit
the box.

| kind | props (defaults) |
|---|---|
| `bake_volume` | `bounds` half extents (1,1,1), `voxel` m (0.5), `skyvis` (true), `irradiance` (true), `rays` (128), `bounces` (2) |
| `reflection_probe` | traced at the node. `bounds` is the parallax box (half extents), centred `box_offset` from the node. `size` (64), `samples` (2) |
| `bake_lighting` | one per scene. `look` (a look preset's sun and sky), `sun_azimuth_deg`, or `sun_dir` / `sun_color` / `amb_up` / `amb_down` outright. `ground_y` adds a ground plane so terrain occludes the lower sky |
| `bake_light` | point light. `color` (linear), `intensity` (1), `radius` m (4) |

Geometry is every node whose `model` prop names a `.glb` / `.gltf` file. Its
static primitives are used at the node's transform. To leave a node out, set
`bake` to false. Albedo per material is the base colour factor times the mean
texel of its base colour texture.

## Bake

```sh
odin build tools/bake -out:bake -o:speed
./bake scenes/level.vscene.json [--root DIR] [--out DIR] [--force] [--check] [--serial]
```

The scene path and model paths are relative to `--root` (the game's folder).
Results go to `ROOT/assets/generated/bake/<node>-{skyvis,irr,probe}.bin`.
Each file is keyed by a hash of the geometry, materials, lighting and settings.

- A plain run bakes only what is missing or stale.
- `--force` bakes everything.
- `--check` bakes nothing and exits 1 when anything is stale. Use it in CI.

Dusk Chapel bakes with `make bake`, which `make assets` runs. The gate runs
`make bake` followed by `--check`. On the chapel (3 k triangles, a 32×24×60
volume) the bake takes about 2 s on 16 threads.

## Load

```odin
doc, _ := ve.scene_doc_load(LEVEL_FILE)
plan := ve.bake_scene_plan(&doc)
data, ok := ve.bake_scene_build(&plan, "", "assets/generated/bake", .Load_Only)
ve.bake_scene_apply(r, &env, &data)   // after gl3d_env_init / look apply
ve.bake_scene_data_destroy(&data)     // the renderer keeps its own copies
```

When `ok` is false, a file is missing or stale; `data.reports` says which.
The level still renders on the sky light alone. `GL3D_Env` holds one sky
visibility volume, one irradiance volume and two probes, and `bake_scene_apply`
uses the first of each.

The bake ambient is the look's analytic sky (`bake_look_ambient`). A scene lit
by an HDRI gets the same sun but a slightly different sky term in the bake.
