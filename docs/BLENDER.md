# Blender round trip

Models reach the engine as glTF (`.glb`). To change one (recolour a material,
fix a mesh, add or trim an animation), take it into Blender, edit, and export it
back with the settings the engine expects. Everything runs headless, so the same
steps work in a build script. FBX sources (Mixamo) have their own converter:
[MIXAMO.md](MIXAMO.md).

Needs Blender 4.x or newer on `PATH` (or `BLENDER=/path/to/blender`). Tested with 5.3.

## Edit by hand

```sh
tools/gltf-roundtrip.sh to-blend examples/templar3d/assets/quaternius_king.glb king.blend
blender king.blend                  # edit, save
tools/gltf-roundtrip.sh to-gltf king.blend king.glb
```

`to-blend` imports meshes, materials, skins and every animation, and keeps each
animation as an action (fake user set, so an action nothing plays is not dropped
when you save). Bones keep the file's orientation (`bone_heuristic`
TEMPERANCE), so joints stay where the file put them.

`to-gltf` writes every action as a clip under its own name (ACTIONS mode,
sampled every frame, clips start at 0 s), with skins, Y up, and nothing
applied. Rename an action in Blender to rename the clip. Clear the armature's
active action before saving, or the exporter also writes it into the rest pose
(the script does this for you).

## Scripted edits

```sh
GLTF_EDIT_MATERIAL=Blue GLTF_EDIT_COLOR=0.30,0.03,0.03 \
  tools/gltf-roundtrip.sh roundtrip quaternius_king.glb king_red.glb \
  --edit tools/blender/edits/tint_material.py [--blend keep.blend]
```

`roundtrip` imports, runs each `--edit` script, and exports. `--edit` also
works with `to-blend` and `to-gltf`. An edit script is plain Blender Python. It
gets `bpy` and `scene` and runs between import and export. Two examples:

- `tools/blender/edits/tint_material.py` sets a material's base colour.
- `tools/blender/edits/raise_mesh.py` lifts every mesh. `make blender-check`
  uses it to prove the check catches geometry changes.

## Check the result

```sh
odin build tools/gltfcheck -out:gltfcheck
./gltfcheck original.glb edited.glb [--material Blue=0.30,0.03,0.03]
```

`gltfcheck` loads both files with the engine's loader and matches them by
name, because Blender may reorder nodes or express bone rotations differently.
It checks:

- material colours, metallic and roughness, except materials declared as
  edited with `--material`;
- triangles per material;
- clip names, and durations to within a frame;
- the world positions of every joint at 8 times in every clip;
- the posed mesh's bounds per material, skinned on the CPU as the renderer
  does;
- static parts in the rest pose.

The rest pose of skinned parts is not compared. A file's node pose need not be
its bind pose, and Blender writes the bind pose as the rest. Clips set the
pose in game either way.

Sample output:

```
GLTFCHECK king_red.glb materials=9 edited=1 tris=11110 clips=24 joints=62 worst_joint=0.0000 m worst_bounds=0.0000 m OK
```

`make blender-check` runs three cases, and the gate runs it:

- the King through a `.blend` with a tint;
- the KayKit Knight (76 clips) straight through;
- a lifted King, which must fail.

To see an edited King in game, run
`templar3d --king king_red.glb` (shots: `--shots DIR`).

Keep fetched models and anything converted from them out of the repository
(see each sample's `ASSETS.md`, e.g. `examples/templar3d/ASSETS.md`).
