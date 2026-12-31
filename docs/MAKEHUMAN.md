# MakeHuman people

Rigged, textured, clothed people for games, free to use: MakeHuman bodies built by
[MPFB](https://extensions.blender.org/add-ons/mpfb/) (MakeHuman's Blender add-on) and exported as `.glb`. The files are
CC0; the sources and licences are in [examples/art_lab/ASSETS.md](../examples/art_lab/ASSETS.md).

```sh
tools/makehuman-people.sh                      # all six, into examples/art_lab/assets/people
tools/makehuman-people.sh --out DIR man_slim   # one, elsewhere
```

Needs Blender 4.2 or newer (`BLENDER=` picks it; tested with 5.3.1), curl, unzip and python3. The first run downloads
330 MB and takes 760 MB in `~/.cache/voidengine-makehuman` (`VE_MAKEHUMAN_CACHE`). The add-on goes into a Blender
profile in that folder, so your own Blender is not touched. The built files are not committed.

## What you get

| | |
|---|---|
| people | `man_slim`, `man_strong`, `man_heavy`, `woman_slim`, `woman_strong`, `woman_heavy` |
| size | 1.67 to 1.86 m, metres, feet on the ground at the origin |
| mesh | 25,000 to 38,000 triangles; skin under the clothes is removed |
| rig | MPFB's `game_engine`: 53 joints, 4 weights a vertex (the renderer takes 128 and 4) |
| materials | `Skin`, `Eyes`, `Brows`, `Lashes`, `Hair`, `Outfit`, `Shoes`; brows, lashes and hair are alpha cutouts |
| textures | embedded; skin 2048 pixels, the rest 1024 or 512 |
| file | about 4 MB each |

The script runs `tools/person_check.py` on each file, which fails on too many joints or weights, a wrong height, feet
off the ground, missing textures or a bone the retarget table does not know.

## Make your own

Add an entry to `tools/blender/people.json`. The sliders run from 0 to 1 (`gender` 0 is a woman, 1 a man; `age` 0.5 is
25 years); the asset names are the folders of the pack, in `~/.cache/voidengine-makehuman/pack`. If you add an asset
from MakeHuman's community pages, check its licence first: only the system pack is CC0 as a whole.

`tools/blender/makehuman_person.py` does the building. For a body shaped by hand in MPFB, choose the `game_engine` rig
(the `default` one has 163 bones, more than the renderer takes), export it as glTF yourself and run
`python3 tools/person_check.py` on it.

## In a game

```odin
person, ok := ve.r3d_model_load("man_slim.glb")
clip := ve.r3d_retarget_clip(&source.skeleton, &source.clips[i], &person.skeleton,
    ve.r3d_retarget_mixamo_pairs(&person.skeleton), aim = ve.R3D_RETARGET_MIXAMO_AIM[:])
append(&person.clips, clip)
```

The files carry no clips. Any clip on Mixamo's bone names drives them ([MIXAMO.md](MIXAMO.md)). The loader leaves skin
shading to you: set `wrap` and `subsurface` on the `Skin` material, as `examples/art_lab` does.

```sh
odin build examples/art_lab -collection:voidengine=src
SDL_VIDEODRIVER=offscreen ./art_lab --shot people.ppm --view people
```

## Limits

- Hair is a set of alpha-cutout cards, with hard edges up close.
- Faces do not move: the rig has no jaw or eye bones, and the build exports no blend shapes for `face3d.odin`.
- One level of detail.
