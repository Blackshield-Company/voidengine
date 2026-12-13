# Mixamo clips on the King

Rendering roadmap Phase 7 (the Mixamo pipeline). Mixamo animations are free to use in a game but may not be
redistributed as files, so they are never committed: download them yourself into `~/work/mixamo/` (or
`~/Downloads/mixamo/`), convert them to glTF and pass them to templar_valley with `--mixamo FILE.glb`
(repeatable).

## Download (mixamo.com, signed in)

1. Character: **Y Bot**. Download it once **with skin** (`Y Bot.fbx`). It gives the rest pose and mesh for checks.
2. Every clip below: Format **FBX Binary (.fbx)**, Skin **Without Skin**, Frames per Second **30**, Keyframe
   Reduction **none**. For locomotion clips, tick **In Place** (the game moves the character; root motion is not used).

| Mixamo clip (search name) | In Place | Replaces King clip |
|---|---|---|
| Idle | n/a | Idle |
| Walking | yes | Walk |
| Running | yes | Run |
| Running Backward | yes | Run_Back |
| Left Strafe | yes | Run_Left |
| Right Strafe | yes | Run_Right |
| Sword And Shield Idle | n/a | Idle_Sword |
| Sword And Shield Slash | n/a | Sword_Slash |
| Hit Reaction | n/a | HitRecieve |
| Standing Death Forward 01 | n/a | Death |
| Waving | n/a | Wave |

Save each clip under the name in the first column (for example `Walking.fbx`). Mixamo names every take
`mixamo.com`, so the importer uses the file name instead.

## Convert FBX to glTF

The engine reads glTF/GLB only. `tools/fbx-to-gltf.sh` converts with Blender (4.x or newer, headless; `BLENDER=`
picks the binary):

```sh
tools/fbx-to-gltf.sh --in-place ~/work/mixamo/Walking.fbx ~/work/mixamo/Running.fbx   # locomotion
tools/fbx-to-gltf.sh ~/work/mixamo/                                                   # every FBX in a folder
tools/fbx-to-gltf.sh --out ~/work/mixamo/glb --fps 30 ~/work/mixamo/
```

Each file is imported with automatic bone orientation off (the file's rest pose is kept), its take is named after
the file (`Walking.fbx` gives clip `Walking`; Mixamo calls every take `mixamo.com`), and it is written as
`Walking.glb` with the armature, skin and every frame sampled. `--in-place` removes the root's horizontal travel
(keeps its height), for clips downloaded without Mixamo's In Place box; `--no-mesh` drops meshes from skinned
downloads. One line per file:

```
FBX2GLTF Walking.fbx -> Walking.glb bones=67 clips=1 frames=32 fps=30 in_place=yes (2 curves)
```

`make fbx-check` proves the chain without Mixamo's files: Blender turns the CC0 King's Walk into a Mixamo-shaped
FBX (`tools/blender/mixamo_like_fbx.py`: `mixamorig:` bone names, a `mixamo.com` take, leaf bones, centimetre
units, forward root travel), the converter brings it back with `--in-place`, and `tools/fbxcheck` retargets it onto
the King and compares it with the King's own Walk: `FBXCHECK clip=... worst_rot=... deg root_travel=0.000 m OK`.

## Use

```sh
./templar_valley --mixamo ~/work/mixamo/Walking.glb --mixamo ~/work/mixamo/Running.glb
```

The log prints one line per clip (`clip "Walking" -> King "Walk" (N tracks, replaced)`). Clips that are not in
the table are added under their file name.

## How the retarget works

`r3d_retarget_clip` (`src/core/retarget3d.odin`) pairs bones through `R3D_RETARGET_MIXAMO_QUATERNIUS` (Mixamo
`mixamorig:*` names to the Quaternius rig: Hips, Abdomen, Torso, Chest, arms, fingers 1-3, legs and feet; toes
have no counterpart). Each rotation key becomes a change from the source rest pose in world space, through the
parent's rest rotation, and is reapplied on the King's rest pose. A T-pose source therefore drives the King's own
rest pose. The root (Hips) keeps its translation, scaled by the ratio of the two hip heights. Other translations
and all scales are dropped, so bone lengths stay the King's. Tests: `tests/test_retarget.odin`. It covers a
synthetic T-pose to A-pose case and a round trip of the King's own Walk clip through Mixamo names, an exact match.

Until real Mixamo clips are on disk, the CC0 Quaternius King (`examples/templar3d/assets/quaternius_king.glb`)
is the test clip: `--mixamo` on it replaces all 24 King clips with retargeted copies, and the poses match.

To edit a converted (or any) glTF in Blender and export it again, see [BLENDER.md](BLENDER.md).
