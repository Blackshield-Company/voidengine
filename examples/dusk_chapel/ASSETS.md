# Assets

Every third-party file is CC0 1.0, except the realistic knight (`knight_k2.glb`, CC-BY 4.0, credit below), and is fetched, not committed: `python3 tools/fetch_assets.py` downloads them into
`assets/fetched/` and checks each against `assets.lock` (sha256, one line per file; the lock is the full list).
They are the same files, at the same hashes, as the engine's `examples/templar_valley` demo.

| Files (under assets/fetched/) | Use | Author | Source | Licence |
|---|---|---|---|---|
| `knight_k2.glb` | both knights when present (realistic armour, CMU mocap clips; falls back to `king.glb`) | INKXO, modified (motion: CMU mocap.cs.cmu.edu) | engine's `examples/templar3d/assets/knight_k2.glb`; credits in that folder's ASSETS.md | CC-BY 4.0 |
| `king.glb` | both knights (rig, body, clips Idle_Sword, Walk, Run, Sword_Slash, HitRecieve, Death) | Quaternius (Ultimate Modular Men) | https://quaternius.com/ via the CC0 mirror https://github.com/Papyszoo/CC0-Public-Domain-Models (packs/quaternius-ultimatemodularcharacters/models/king) | CC0 1.0 |
| `forrest_ground_01_*_1k.jpg` | ground layer 0, forest floor | Rob Tuytel | https://polyhaven.com/a/forrest_ground_01 | CC0 1.0 |
| `rock_face_03_*_1k.jpg` | ground layer 1, rock on slopes | Dario Barresi, Rico Cilliers | https://polyhaven.com/a/rock_face_03 | CC0 1.0 |
| `sparse_grass_*_1k.jpg` | ground layer 2, meadow (tinted green in game) | Amal Kumar | https://polyhaven.com/a/sparse_grass | CC0 1.0 |
| `rocky_trail_*_1k.jpg` | ground layer 3, path and chapel yard | Amal Kumar | https://polyhaven.com/a/rocky_trail | CC0 1.0 |
| `church/castle_brick_07_*_1k.jpg` | chapel walls | Rob Tuytel | https://polyhaven.com/a/castle_brick_07 | CC0 1.0 |
| `church/large_floor_tiles_02_*_1k.jpg` | chapel floor | Rob Tuytel | https://polyhaven.com/a/large_floor_tiles_02 | CC0 1.0 |
| `church/dark_wooden_planks_*_1k.jpg` | pews, beams, altar | Amal Kumar | https://polyhaven.com/a/dark_wooden_planks | CC0 1.0 |
| `church/grey_roof_tiles_*_1k.jpg` | chapel roof | Rob Tuytel | https://polyhaven.com/a/grey_roof_tiles | CC0 1.0 |
| `hdri/spruit_sunrise_1k.hdr` | image-based lighting | Greg Zaal | https://polyhaven.com/a/spruit_sunrise | CC0 1.0 |
| `real/fir_sapling_medium/` | firs | Rob Tuytel, Rico Cilliers | https://polyhaven.com/a/fir_sapling_medium | CC0 1.0 |
| `real/boulder_01/` | boulders | Rico Cilliers | https://polyhaven.com/a/boulder_01 | CC0 1.0 |
| `real/tree_stump_01/` | stump | Rob Tuytel | https://polyhaven.com/a/tree_stump_01 | CC0 1.0 |
| `real/fern_02/` | ferns | Rob Tuytel, Rico Cilliers | https://polyhaven.com/a/fern_02 | CC0 1.0 |

Credit (required by CC-BY 4.0, wherever the game, screenshots or footage are shared):
This work is based on "Medieval Knight Armor (Low-poly / Rigged)" (https://sketchfab.com/3d-models/medieval-knight-armor-low-poly-rigged-428913948904425e8daec81eea9aa287) by INKXO (https://sketchfab.com/Inkxo) licensed under CC-BY-4.0 (http://creativecommons.org/licenses/by/4.0/)

## Made here

| What | How | Licence |
|---|---|---|
| `assets/generated/church.glb`, `church_lights.txt` | `tools/gen_chapel.py` in Blender, headless (`make assets`), from the Poly Haven chapel textures above | ours |
| Templar kit, swords, reliquary, grass tufts | generated in code (`knight_gear.odin`, `render.odin`) | ours |
| Every sound and the music | synthesised at start by the engine (`audio_synth.odin`, `audio_sfx_gen.odin`) | ours |
