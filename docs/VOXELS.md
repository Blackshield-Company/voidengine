# Voxel worlds

Block worlds of 16^3 chunks that you can dig and build in, streamed round the player, drawn on the PBR path and
solid to the capsule controller and rigid bodies. Engine code: `src/core/voxel.odin` (storage, streaming, meshing,
edits, collision, save) and `src/core/gl3d_voxel.odin` (the GL view). Tests: `tests/test_voxel.odin`. Starter:
`--kind voxel` (examples/beacon_isle, "Beacon Isle").

## The pieces

| Part | How |
|---|---|
| Storage | `Vox_Chunk`: a palette of the block ids the chunk uses and 0, 1, 2, 4 or 8 bits per voxel into it. A chunk of one block (all air, all stone) stores no voxel data. `vox_chunk_get` / `_set` re-pack when the palette grows. |
| Blocks | `Vox_Block` (name, linear colour, roughness, metallic, emissive, solid, hardness, surface). `vox_block_add` returns the id (0 is air); `vox_block_find` finds one by name. |
| Generation | `Vox_Gen_Proc(user, key, out)` fills one chunk. It runs on the streamer's worker threads, so it must only read `user` and must give the same blocks for the same key. |
| Streaming | Columns of chunks (x, z) are keys of the engine's `Streamer` (the same one under `world_stream`; there is no second streamer). They load nearest first inside `load_radius`, a few are integrated a frame on the main thread (`integrate_per_frame`), and they drop past `unload_radius`. An edited chunk that streams out keeps its blocks (serialized, palette-compressed) and comes back with them. |
| Meshing | Greedy meshing per chunk: faces of the same block with the same corner occlusion merge into rectangles, and the corner AO goes in the vertex colour. A chunk is meshed from a padded copy (its neighbours' border voxels) taken on the main thread. `vox_world_remesh(&vw, &jobs)` meshes the dirty chunks on the job pool (`jobs.odin`), nearest first, at most `remesh_per_frame`. |
| Edits | `vox_set`, `vox_fill_box`, `vox_fill_sphere(only_solid)`. Only the touched chunk is marked dirty, plus a neighbour when the edit is on their shared face and the face visibility there changed. `vox_raycast` (DDA) gives the block and face under a ray. |
| Collision | `vox_world_attach(&vw, &collision)` adds the world as a triangle source of an `R3D_Collision_World`. Queries get the exposed faces of the solid blocks in the box, so the KCC (`kcc3d`), rigid bodies (`rigid3d`) and ray casts work with no extra code. |
| Save / load | `vox_world_save` writes every edited chunk (loaded or not) and `vox_world_load` restores them. Generated chunks are not saved: the generator makes them again. |
| Drawing | `GL3D_Voxels`: each loaded chunk's mesh is one `GL3D_Model` on the PBR path, with one primitive per block kind. It is re-uploaded when the chunk's mesh version changes and freed when the chunk streams out. Block kinds are PBR materials made once (colour, roughness, metallic, emission; `surface > 0` adds a generated tileable texture set, one tile per voxel) and shared by every chunk. |

## Using it

```odin
vw: ve.Vox_World
d := ve.vox_desc_default()          // 1 m voxels, 4 chunks high, load 96 m, unload 128 m
d.extent = {8, 8}                   // columns in [-8, 8): an island of 256 x 256 m (0 = unbounded)
ve.vox_world_init(&vw, d, my_gen, &my_gen_state)
grass := ve.vox_block_add(&vw, {name = "grass", color = {0.3, 0.6, 0.2}, roughness = 0.8, solid = true, hardness = 0.4})
ve.vox_world_attach(&vw, &collision)
ve.vox_world_prime(&vw, spawn)     // block until the columns round the spawn are in (a loading screen)

// each frame
ve.vox_world_update(&vw, player_pos)
ve.vox_world_remesh(&vw, &jobs)
ve.gl3d_voxels_sync(&gv, &vw)
ve.gl3d_voxels_draw(r, &gv, &vw, &pbr, &cam, aspect)

// dig what the crosshair is on
if h := ve.vox_raycast(&vw, eye, dir, 6); h.hit { ve.vox_set(&vw, h.voxel, ve.VOX_AIR) }
```

`Vox_World.stats` holds the loaded columns and chunks, voxel and mesh bytes, triangles, the chunks the last remesh
touched (`remeshed_last`), mesh times, generator time and the edit count. `vox_world_hash` hashes the loaded blocks.

## How Beacon Isle uses it

The island is generated from the seed on the streamer workers: grass, dirt and stone, sand by the sea, trees,
crystal clusters under the ground and magma deep under some of it. The hero stands on the blocks with the capsule
controller. Digging takes the block's hardness, placing puts a block on the face under the crosshair, and a hotbar
picks the block. Placed crystal makes lamps (point lights), the sea is `gl3d_water`, and the sky follows the game
clock. `--view edit` plays the good pilot to the lit beacon and orbits the pillar it built. The `--seed` check saves
the world to a temp folder, loads it back block for block, and streams edits out and back.

## Tests

`tests/test_voxel.odin`:
- palette packing at every bit width;
- watertight meshing (one voxel, a sphere, a hollow box with a tunnel, noise, a full chunk): the area-weighted normals sum
  to zero, the enclosed volume equals the solid voxel count, the area equals the exposed face count, and every
  triangle winds the way its normal points;
- edits remesh only the touched chunks (an interior edit is one chunk, an edit on a face is two, a corner is three,
  a solid-to-solid change on a face stays one);
- streaming plus save / load round trip (edits survive streaming out and back, a save to a temp file loads into a
  fresh world before or after it streams in, and a damaged save is refused);
- collision: the capsule stands on the blocks, a pillar stops it, it falls to the floor of a dug pit, a ball and a box
  rest on the grass, and ray casts hit the right block and face.

## Measured

On a Ryzen 7 9800X3D with an `-o:speed` build (shots/phase9/measurements.txt in the notes):
- one chunk meshes in 135 us on average (278 us at worst) with 1600 triangles on average;
- 204 chunks mesh in 7 ms on 8 job workers;
- voxel data is 1.3 KB per chunk on average (4 KB dense);
- an edit is remeshed 140 us after the `vox_set` (p50).

## Gaps

- One meshing method: greedy blocks. There is no smooth or marching-cubes surface, no slopes, and no transparent
  blocks sorted back to front (water in Beacon Isle is the separate `gl3d_water` ocean).
- No block light propagation (sky light, torch light through tunnels). Lamps are engine point lights, and AO is
  per corner only.
- No LOD for distant chunks; the load radius bounds the draw.
- CPU meshes are kept per chunk (about 116 KB each on average) to re-upload after a GL context loss.
- Vulkan: the CPU side (storage, meshing, collision, save) is renderer-independent; `gl3d_voxel` is GL only.
