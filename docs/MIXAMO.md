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

The engine reads glTF/GLB only. Use Blender 4.x (free): File > Import > FBX (defaults; Automatic Bone Orientation
**off**), then File > Export > glTF 2.0 (.glb) with Animation on, "Always Sample Animations" on, and Skinning on.
A batch run:

```sh
for f in ~/work/mixamo/*.fbx; do
  blender -b --python-expr "import bpy,sys; bpy.ops.wm.read_factory_settings(use_empty=True); \
bpy.ops.import_scene.fbx(filepath='$f'); bpy.ops.export_scene.gltf(filepath='${f%.fbx}.glb', export_animations=True)"
done
```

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
