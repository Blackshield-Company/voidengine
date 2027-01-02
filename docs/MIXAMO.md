# Mixamo clips on the King and on MakeHuman people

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
`mixamorig:*` names to the Quaternius rig: Body, Abdomen, Torso, Chest, arms, fingers 1-3, legs and feet; toes
have no counterpart). At every key, each bone's turn from its rest pose is taken in model space and given to its
partner, so the two hierarchies may differ. They do: the King's legs hang from `Body`, which is his pelvis (`Hips` is a
still bone inside it), and his feet from `Root`, so they are moved along with the shins.

The rest poses differ too. Mixamo's is a T-pose. A MakeHuman body's upper arms rest 48 degrees below level; adding a
clip's change to those would lower the arms twice, into the body. `R3D_RETARGET_MIXAMO_AIM` (the `aim` argument)
therefore first turns the target's arms, fingers and legs to the directions they have in the source's rest pose. Feet
keep their own, since both rigs stand flat. The King was made in a T-pose, but his file rests in the first frame of
Idle: pass `r3d_model_bind_pose(&king)` as `dst_ref` (or `src_ref` when he is the source) to measure from the pose he
was made in.

MakeHuman people use `R3D_RETARGET_MIXAMO_MAKEHUMAN`, for the 53-bone `game_engine` rig of MPFB (MakeHuman's Blender
add-on), toes included. MPFB's `default` rig has 163 bones, more than the renderer's 128. `r3d_retarget_mixamo_pairs`
picks the table that fits a skeleton.

`python3 tools/person_check.py PERSON.glb` checks a body against that table and the renderer's limits.

The root (Hips) keeps its translation, scaled by the ratio of the two hip heights. Other translations
and all scales are dropped, so bone lengths stay the target's. Tests: `tests/test_retarget.odin`. They cover the King's
Idle, Walk and Run on a skeleton with the `game_engine` names and rest positions (limbs within 1.5 degrees of his, hips,
chest and feet turned as his are), a T-pose clip on the same skeleton, a leg lift on the King (his feet follow his
shins), and round trips of his own clips. No real Mixamo file has been through either table yet.

Until real Mixamo clips are on disk, the CC0 Quaternius King (`examples/templar3d/assets/quaternius_king.glb`)
is the test clip: `--mixamo` on it replaces all 24 King clips with retargeted copies, and the poses match.

To edit a converted (or any) glTF in Blender and export it again, see [BLENDER.md](BLENDER.md).
