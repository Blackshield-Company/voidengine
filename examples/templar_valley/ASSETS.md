# templar_valley assets: sources and licences

Every third-party file this demo uses is CC0 1.0 (public domain dedication), except the realistic knight and
horse, which are CC-BY 4.0 and must be credited (below). Nothing was purchased and nothing from Bethesda is used.

## Realistic knight and horse (CC-BY 4.0)

The rider and mount are `examples/templar3d/assets/knight_k2.glb` and `horse_h1.glb`, committed with the engine
and loaded from there (the Quaternius King and horse below are the fallback: `--toy-rider`, headless fixtures and
tests). Full credits, changes, motion sources and licence texts: `examples/templar3d/ASSETS.md`. In short:

- Knight: This work is based on "Medieval Knight Armor (Low-poly / Rigged)" (https://sketchfab.com/3d-models/medieval-knight-armor-low-poly-rigged-428913948904425e8daec81eea9aa287) by INKXO (https://sketchfab.com/Inkxo) licensed under CC-BY-4.0 (http://creativecommons.org/licenses/by/4.0/)
- Horse: This work is based on "Akhal-Teke Stallion — Rigged & Animated 3D Model" (https://sketchfab.com/3d-models/akhal-teke-stallion-rigged-animated-3d-model-3d6e93ffd4154c308ee2e35cfde3bc42) by Animal Animator (https://sketchfab.com/animalanimator) licensed under CC-BY-4.0 (http://creativecommons.org/licenses/by/4.0/)
- Horse walk/canter motion: fdoss001 (BlendSwap #28627, CC0 1.0), probably derived from Tarnyloo (BlendSwap #17172, CC-BY 4.0).
- Knight motion: CMU Graphics Lab Motion Capture Database, mocap.cs.cmu.edu.

The binary assets are **not committed**. `tools/fetch_assets.py` downloads them into `assets/fetched/` and checks
each against `assets.lock` (sha256, listed below too); `tools/pack_ground.py` then writes the terrain layers into
`assets/generated/`. Both folders are git-ignored.

```
python3 examples/templar_valley/tools/fetch_assets.py          # add --hq for the 2k ground tier, --real for
                                                               # the realistic Poly Haven trees and clutter
python3 examples/templar_valley/tools/pack_ground.py
make templar_valley && ./templar_valley
```

## Models (Quaternius, CC0)

Author: Quaternius (https://quaternius.com/). Each pack's page states CC0 1.0. Downloaded 2026-11-23 from the
CC0 mirror https://github.com/Papyszoo/CC0-Public-Domain-Models (per-pack `pack.json` records licence CC0),
unmodified.

| file | what | source | licence | sha256 |
|---|---|---|---|---|
| `king.glb` | King (Ultimate Modular Men pack): realistic-proportion human, 62 joints, Idle/Walk/Run/sword clips; the rider | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-ultimatemodularcharacters/models/king | CC0-1.0 | c40d2a51983565a5614d7f280d1e591c73ff4a38d93a2fbf3c03f26186b7bccd |
| `horse.glb` | Horse (Ultimate Animated Animals): 50 joints, Walk/Gallop/Idle clips | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-ultimateanimatedanimals/models/horse | CC0-1.0 | c28783e739a97411fe597d0de8ef1d1260c622f39aea4f0912132d83a9d5aee5 |
| `pine_1.glb` | Pine 1 (Stylized Nature MegaKit): forest-floor trees | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-stylized-nature-megakit/models/pine_1 | CC0-1.0 | 88c5a8a1d1a3a2d5e6af38371b2339f171af59bc3a26e81366a41257e56d808b |
| `pine_2.glb` | Pine 2 (Stylized Nature MegaKit) | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-stylized-nature-megakit/models/pine_2 | CC0-1.0 | 570c34e6934d42ddddfc6e1b6a2cff263f2d468cd7351a3e0f96ade15061eae1 |
| `common_tree_1.glb` | Common Tree 1 (Stylized Nature MegaKit): meadow trees | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-stylized-nature-megakit/models/common_tree_1 | CC0-1.0 | beeef68853237a59aca0a702f0f16e6e70f9191ac20bc30f9b3c2583f79b54cb |
| `common_tree_2.glb` | Common Tree 2 (Stylized Nature MegaKit) | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-stylized-nature-megakit/models/common_tree_2 | CC0-1.0 | b53959ba126f622580c0a1bec1e3e165cdb6622e4b0d39eb5d04e0242767ca4f |
| `grass_common_short.glb` | Grass clump (Stylized Nature MegaKit), base colour tinted in code | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-stylized-nature-megakit/models/grass_common_short | CC0-1.0 | e189fe9503f139c9ce9182f46db574dc6e5582895d16bc0f915eef5c74c65f4c |
| `grass_wispy_short.glb` | Wispy grass clump (Stylized Nature MegaKit) | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-stylized-nature-megakit/models/grass_wispy_short | CC0-1.0 | e1cc83a4deef616a1b95626a0d282160a79d70bb8af48fc0354e03a04a8b4eb3 |
| `rock_medium_1.glb` | Rock (Stylized Nature MegaKit): clutter | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-stylized-nature-megakit/models/rock_medium_1 | CC0-1.0 | cc0780f873af90972916a0a0eb15546f2053ce73be1641cefab07f2d01b8a0ef |
| `house_1.glb` | House 1 (Medieval Village pack) | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-medievalvillage/models/house_1 | CC0-1.0 | 961305d83022fd76ba8c6f173743e7e92c6a84b86130b250ad35049a5d436f5b |
| `house_2.glb` | House 2 (Medieval Village pack) | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-medievalvillage/models/house_2 | CC0-1.0 | 576a28fe785fcafeb1544ecf996df2cad66b6cacebec4776f32185fb5dde3e78 |
| `house_3.glb` | House 3 (Medieval Village pack) | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-medievalvillage/models/house_3 | CC0-1.0 | f5d51c90bc3166133fc541430992d108875014d1a65ee61abf0c775ecf72fbe0 |
| `crate.glb` | Crate (Medieval Village pack): clutter | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-medievalvillage/models/crate | CC0-1.0 | 1752344e4b558ab1c0667947b44226005d8cc4e20845bf2c86aafbd768ddf69f |
| `barrel.glb` | Barrel (Medieval Village pack): clutter | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-medievalvillage/models/barrel | CC0-1.0 | c740f5f085dfb7e4a1712ec6106f7a28915c5b5d093f1085931e7ffead451223 |
| `hay.glb` | Hay bale (Medieval Village pack): clutter | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-medievalvillage/models/hay | CC0-1.0 | 7db43137767e8ebaffb5d947266b24beff8e98e1e72aaf3e1bd7162516eb5d00 |

## Ground textures (Poly Haven, CC0)

Templar Valley's four ground slots (same Poly Haven assets as Templar's `assets/terrain/SOURCES.md`), fetched at 1k
JPG from https://dl.polyhaven.org/file/ph-assets/Textures/jpg/1k/. Licence https://polyhaven.com/license (CC0 1.0).

| file | slot | author | page | sha256 |
|---|---|---|---|---|
| `forrest_ground_01_diff_1k.jpg` | slot 0 grass | Rob Tuytel | https://polyhaven.com/a/forrest_ground_01 | 3dd6875cb3908e022a3c45ebbffa5e84c670ff2691fbbb6dc9ea4bff88523800 |
| `forrest_ground_01_nor_gl_1k.jpg` | slot 0 grass | Rob Tuytel | https://polyhaven.com/a/forrest_ground_01 | 32528a7cdee962cc0b248ee4023a74d0df175737ea90e1eb425122351e0bdab4 |
| `forrest_ground_01_rough_1k.jpg` | slot 0 grass | Rob Tuytel | https://polyhaven.com/a/forrest_ground_01 | 30d8b56a03d7b12da16f58011b675662a40e58e1cdc768119a5f03968140058c |
| `forrest_ground_01_disp_1k.jpg` | slot 0 grass | Rob Tuytel | https://polyhaven.com/a/forrest_ground_01 | a1ce10a2426d20d7fec2e48efa255638055922c809ff3ea03067257c0a594953 |
| `rock_face_03_diff_1k.jpg` | slot 1 rock | Dario Barresi, Rico Cilliers | https://polyhaven.com/a/rock_face_03 | ea48e0e47ad42c8bd312476178b1248ec66f0eb19156a26a1c222f2a40caaf2d |
| `rock_face_03_nor_gl_1k.jpg` | slot 1 rock | Dario Barresi, Rico Cilliers | https://polyhaven.com/a/rock_face_03 | c6423169583f31715cf0636954bad524e806848a5f2861fcea6794275f726ff0 |
| `rock_face_03_rough_1k.jpg` | slot 1 rock | Dario Barresi, Rico Cilliers | https://polyhaven.com/a/rock_face_03 | 9e3d9a2fd75244892e7acb6bab2eaed1279299510a7970672c0ee27ff1c19fea |
| `rock_face_03_disp_1k.jpg` | slot 1 rock | Dario Barresi, Rico Cilliers | https://polyhaven.com/a/rock_face_03 | fb053bfd46cef976da9cfee67f045367469cddd69469dcacd67d3fca4bd41545 |
| `sparse_grass_diff_1k.jpg` | slot 2 forest floor | Amal Kumar | https://polyhaven.com/a/sparse_grass | ae94f2b34597b9108eefd88217f55eccaec6d6b382e858a478ee92df90e66617 |
| `sparse_grass_nor_gl_1k.jpg` | slot 2 forest floor | Amal Kumar | https://polyhaven.com/a/sparse_grass | 1c840a24807346ddaaf94a5057aee4078fcec3a4cd84bfe45da7d3b480ef460b |
| `sparse_grass_rough_1k.jpg` | slot 2 forest floor | Amal Kumar | https://polyhaven.com/a/sparse_grass | 9ebe6d03a9551c17d1802835c92c1442acb8f5d38d4874ee8c37770f11c4bed1 |
| `sparse_grass_disp_1k.jpg` | slot 2 forest floor | Amal Kumar | https://polyhaven.com/a/sparse_grass | b38a605af66737ebe078ef5fdffe79e59f17a5ee4ed9dd187caaef67e4f8ac2a |
| `rocky_trail_diff_1k.jpg` | slot 3 dirt | Amal Kumar | https://polyhaven.com/a/rocky_trail | 7f20d83cd4a67f9c38abf72f39f5a3749a962e90bdc156998be027b1227a5bd6 |
| `rocky_trail_nor_gl_1k.jpg` | slot 3 dirt | Amal Kumar | https://polyhaven.com/a/rocky_trail | 087b8912c8cf40a528965c4282a5b3e4be011da5790273ffcdb5bd2697bde7dd |
| `rocky_trail_rough_1k.jpg` | slot 3 dirt | Amal Kumar | https://polyhaven.com/a/rocky_trail | aa17fcfe3be8fa4d79316d1c7e7a3e32e8522849fb4811e7009aec7762275caa |
| `rocky_trail_disp_1k.jpg` | slot 3 dirt | Amal Kumar | https://polyhaven.com/a/rocky_trail | 0509ab95fe3b38c62711bdfa481ce9d7becb8ad8e25fdf2ff6d8ffc2a94fb744 |

## HDRI for image-based lighting (Poly Haven, CC0)

One sunrise HDRI at 1k (Radiance .hdr, 1.5 MB), in the default fetch set (`assets/fetched/hdri/`). The renderer
clamps its sun disc, yaws it to the look's sun azimuth and prefilters it at load (`src/core/gl3d_ibl.odin`); without
it the looks fall back to the analytic sky probe. Licence https://polyhaven.com/license (CC0 1.0).

| file | use | author | source | sha256 |
|---|---|---|---|---|
| `hdri/spruit_sunrise_1k.hdr` | IBL diffuse (SH9) + specular cube | Greg Zaal | https://dl.polyhaven.org/file/ph-assets/HDRIs/hdr/1k/spruit_sunrise_1k.hdr (page https://polyhaven.com/a/spruit_sunrise) | 38199a31e945906f6778431e989256a92d9d78b0cfc0f902accad9f5244bf50f |

## Ground textures, 2k tier (Poly Haven, CC0, optional)

The same four Poly Haven sets at 2k JPG (about 50 MB), fetched only with `fetch_assets.py --hq` (file list from
the Poly Haven API, https://api.polyhaven.com/files/<asset>, checked 2026-12-10). `pack_ground.py` packs them at
2048 into `assets/generated/hq/`; the demo loads them on the medium/high quality tiers when present and the GL limit
(`GL_MAX_TEXTURE_SIZE`) allows, otherwise the 1k layers above. Licence https://polyhaven.com/license (CC0 1.0).

| file | slot | author | source | sha256 |
|---|---|---|---|---|
| `forrest_ground_01_diff_2k.jpg` | slot 0 grass | Rob Tuytel | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/forrest_ground_01/forrest_ground_01_diff_2k.jpg (page https://polyhaven.com/a/forrest_ground_01) | e4d557ff61a0b42712a58e8a2e91c6010738977d4e172b7af47abd7d406ae735 |
| `forrest_ground_01_nor_gl_2k.jpg` | slot 0 grass | Rob Tuytel | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/forrest_ground_01/forrest_ground_01_nor_gl_2k.jpg (page https://polyhaven.com/a/forrest_ground_01) | aa23fa930c6303490f842f7c016c19d838263e8e4538d42508a9332e3fd76b69 |
| `forrest_ground_01_rough_2k.jpg` | slot 0 grass | Rob Tuytel | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/forrest_ground_01/forrest_ground_01_rough_2k.jpg (page https://polyhaven.com/a/forrest_ground_01) | e09258c7f055156a7607f1b21dccf38c7efd847e7d030271d5ffcc4a722df37d |
| `forrest_ground_01_disp_2k.jpg` | slot 0 grass | Rob Tuytel | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/forrest_ground_01/forrest_ground_01_disp_2k.jpg (page https://polyhaven.com/a/forrest_ground_01) | 1d5c63d39e67af44e96cc9d5752273982bc5c82c9855695dada4abc2fc20575d |
| `rock_face_03_diff_2k.jpg` | slot 1 rock | Dario Barresi, Rico Cilliers | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/rock_face_03/rock_face_03_diff_2k.jpg (page https://polyhaven.com/a/rock_face_03) | 644ee79df7ffbf5f6afc330b64dd3f33794bab8820915fe61ffe0c88ecfd7ece |
| `rock_face_03_nor_gl_2k.jpg` | slot 1 rock | Dario Barresi, Rico Cilliers | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/rock_face_03/rock_face_03_nor_gl_2k.jpg (page https://polyhaven.com/a/rock_face_03) | a498cef4ba6191f6959b6d03fb835263c77271948264a289af24497ab7111dec |
| `rock_face_03_rough_2k.jpg` | slot 1 rock | Dario Barresi, Rico Cilliers | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/rock_face_03/rock_face_03_rough_2k.jpg (page https://polyhaven.com/a/rock_face_03) | 9ca3e9e196685f702328f24d66f039b72f5330fc35cf2a2c265cfa50a7916301 |
| `rock_face_03_disp_2k.jpg` | slot 1 rock | Dario Barresi, Rico Cilliers | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/rock_face_03/rock_face_03_disp_2k.jpg (page https://polyhaven.com/a/rock_face_03) | 5d24ec5a7f4f7333bcf9c158f63d0059d9a3ba234eeff7570a5f6cf2f4522cd5 |
| `sparse_grass_diff_2k.jpg` | slot 2 forest floor | Amal Kumar | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/sparse_grass/sparse_grass_diff_2k.jpg (page https://polyhaven.com/a/sparse_grass) | 3b655de96161164bf2324e136b3409ad8417c9f94750bc008e9c93ee507c2fac |
| `sparse_grass_nor_gl_2k.jpg` | slot 2 forest floor | Amal Kumar | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/sparse_grass/sparse_grass_nor_gl_2k.jpg (page https://polyhaven.com/a/sparse_grass) | 5539a5913653a106a4e8a699a1d288f0b41907775b5fb36156ef5be2e937718b |
| `sparse_grass_rough_2k.jpg` | slot 2 forest floor | Amal Kumar | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/sparse_grass/sparse_grass_rough_2k.jpg (page https://polyhaven.com/a/sparse_grass) | b023f187999956449b5f25df19f4eaae1c891f474e0a599b23d986118fe706d7 |
| `sparse_grass_disp_2k.jpg` | slot 2 forest floor | Amal Kumar | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/sparse_grass/sparse_grass_disp_2k.jpg (page https://polyhaven.com/a/sparse_grass) | 84301f04bb98bb87a2101bd6923142d17d070a97227f01c55aa3a383ec823297 |
| `rocky_trail_diff_2k.jpg` | slot 3 dirt | Amal Kumar | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/rocky_trail/rocky_trail_diff_2k.jpg (page https://polyhaven.com/a/rocky_trail) | 5434c6377a0b74be356c6f1f0a13842a38111a3dcec9934bf74f7c6f6396c54b |
| `rocky_trail_nor_gl_2k.jpg` | slot 3 dirt | Amal Kumar | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/rocky_trail/rocky_trail_nor_gl_2k.jpg (page https://polyhaven.com/a/rocky_trail) | c8783873d83d7a14cb339332ddf59ee7ee31c68c4cd72770e2f673402755c93c |
| `rocky_trail_rough_2k.jpg` | slot 3 dirt | Amal Kumar | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/rocky_trail/rocky_trail_rough_2k.jpg (page https://polyhaven.com/a/rocky_trail) | e1907ab86a63296504213da70832aed0970098785b65c8763797772d39abbdfc |
| `rocky_trail_disp_2k.jpg` | slot 3 dirt | Amal Kumar | https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/rocky_trail/rocky_trail_disp_2k.jpg (page https://polyhaven.com/a/rocky_trail) | 965df3124aa534c25ea13d3e652e64c25897d13361e91914bddd845b0a768bcb |

## Realistic tier (Poly Haven models, CC0, optional; the default when fetched)

Fetched only with `fetch_assets.py --real` (about 140 MB at 1k textures) into `assets/fetched/real/<asset>/`, laid
out as Poly Haven ships them (`<asset>_1k.gltf`, `<asset>.bin`, `textures/`); the file list comes from
`https://api.polyhaven.com/files/<asset>` (checked 2026-12-11) and every file is pinned in `assets.lock`. Licence
https://polyhaven.com/license (CC0 1.0). The demo uses them whenever they are present; `--stylised` keeps the
Quaternius kit; the headless fixtures always use the kit they were tuned on.

How they are used (main.odin, `src/core/gl3d_impostor.odin`): each tree gets LOD 0 (the full scan) to about 30 m, one
fine clustered level (cell 0.02 of the diagonal) to about 60 m, and a **baked impostor** beyond: the scan rendered at
load time from 3 directions into a 1536x512 albedo atlas, drawn as 3 crossed alpha-tested quads with outward-leaning
normals, through the ordinary PBR paths (instanced, shadows, fog, wind). Foliage `BLEND` materials become alpha-tested
(`MASK` 0.5, double-sided, wrap lighting) so they sort-free and cast shadows. Wind sway is on the real foliage
(firs 0.10 m at 6 m, broadleaf 0.06 m at 3 m).

| asset | used as | authors | page | polycount (API) |
|---|---|---|---|---|
| `fir_sapling_medium` | conifers: variants a/b/c (8.7/7.7/5.8 m, 415k-675k tris each) as three tree assets | Rob Tuytel, Rico Cilliers | https://polyhaven.com/a/fir_sapling_medium | 2308249 |
| `island_tree_02` | broadleaf meadow tree (3.4 m, 1.07M tris) | Rob Tuytel, Rico Cilliers | https://polyhaven.com/a/island_tree_02 | 1762064 |
| `tree_stump_01` | clutter: stump | Rob Tuytel | https://polyhaven.com/a/tree_stump_01 | 41046 |
| `boulder_01` | clutter: boulder | Rico Cilliers | https://polyhaven.com/a/boulder_01 | 123976 |
| `rock_moss_set_01` | clutter: two of its six mossy rocks (rock01, rock04) | Kless Gyzen | https://polyhaven.com/a/rock_moss_set_01 | 63127 |
| `wine_barrel_01` | clutter: wooden barrel | James Ray Cock | https://polyhaven.com/a/wine_barrel_01 | 10820 |
| `fern_02` (nodes a-d) | forest-floor ferns, scattered with the near-camera grass where the forest splat is high | Rob Tuytel (scanning), Rico Cilliers (modeling) | https://polyhaven.com/a/fern_02 | 6232 (4 variants) |

Files and sha256 (download URLs: `https://dl.polyhaven.org/file/ph-assets/Models/...` as listed by the API for each
asset's `gltf/1k` entry):

| file | sha256 |
|---|---|
| `real/fir_sapling_medium/fir_sapling_medium_1k.gltf` | 2e80cd49d716c99bdead5a42aa6441e89443044d9a0edc31b56b5dbf87fc41de |
| `real/fir_sapling_medium/textures/fir_sapling_medium_branches_nor_gl_1k.jpg` | 6a570ab53ab2249ecdfa93e7d3b9a8a2cb1a8ad391400e5a64c708914779b2c3 |
| `real/fir_sapling_medium/textures/fir_sapling_medium_branches_diff_1k.jpg` | a5d25150ba1bee10008c039f98aa3c73b4477a404d6715c511ca9b5b0f4a9077 |
| `real/fir_sapling_medium/textures/fir_sapling_medium_branches_arm_1k.jpg` | 95d4e9e62cd309fbc38a175e2306379c76c062425b09c0fb72c5b7356a719123 |
| `real/fir_sapling_medium/textures/fir_sapling_medium_twigs_nor_gl_1k.jpg` | d470dc39b1d02bbeba06feb0ad818680ef3c24623b4db597270301a5fb8c9369 |
| `real/fir_sapling_medium/textures/fir_sapling_medium_twigs_diff_1k.jpg` | db1113d37d68d960b84eb14ce67a4022d02bf10d6f0c078d689063f6296eaa1d |
| `real/fir_sapling_medium/textures/fir_sapling_medium_twigs_arm_1k.jpg` | d66c81fc073ee7ea97a76b6da2399769f16944e50ef0e007f09c95619f597c79 |
| `real/fir_sapling_medium/fir_sapling_medium.bin` | e3f3fabcaa1bacfc8b1feca5e6500b13c63a0e45cd812e663d01d31b042d73b1 |
| `real/island_tree_02/island_tree_02_1k.gltf` | d8c5d9ead41cdbef91a648f40ff60470faa19eb3a7010e59e44cb1a01250f75d |
| `real/island_tree_02/textures/island_tree_02_nor_gl_1k.jpg` | 1580d5a42d02f4ede51bfb03972ab0aef3d8acafbd3692276879171007bb70ec |
| `real/island_tree_02/textures/island_tree_02_diff_1k.jpg` | 8fc20397ab5d514c119d7a025868414d78e436138d3867a4b7ba12334a72ec3a |
| `real/island_tree_02/textures/island_tree_02_arm_1k.jpg` | ada61dd4fad023e699b6314b8b76590017b301719bf74ffc9e20b95893ed62b6 |
| `real/island_tree_02/textures/island_tree_02_leaves_nor_gl_1k.jpg` | 07ba461c0c95da4e49a42981766bdb6191d4c3c4d815796c082266dcc3cecdb8 |
| `real/island_tree_02/textures/island_tree_02_leaves_diff_1k.jpg` | f56d762a1507754752abf164cc12acbc1e87ce87fa609ac44b98a1b0037c89d8 |
| `real/island_tree_02/textures/island_tree_02_leaves_arm_1k.jpg` | 90da3a072dbcb052715b1313b9dbc69a4aa8a09a31a4b3868411a2bb51d72037 |
| `real/island_tree_02/textures/island_tree_02_branches_nor_gl_1k.jpg` | 2d67393ba76a0f49cf965fa0c99d8c16268e71e87b1203d35539bfdb971a514e |
| `real/island_tree_02/textures/island_tree_02_branches_diff_1k.jpg` | bee5ec22196e9e31ad0c95a5a9b4636571cc0124d5bb27a92f1e307d289cc60d |
| `real/island_tree_02/textures/island_tree_02_branches_arm_1k.jpg` | 9e3f82263247ce4f619692cea4c4f6fe9936ff465a86623481849062642c7d05 |
| `real/island_tree_02/island_tree_02.bin` | 427d69ccc1ea12d1fb9c6af89691563b4a097f39a6f34c15be6e45ef5e5fd4ce |
| `real/tree_stump_01/tree_stump_01_1k.gltf` | 9c66ba87d693f35eb404acaa96e0eeff831c295b61a0a903795584cbcc3527c9 |
| `real/tree_stump_01/tree_stump_01.bin` | b4d9ca70b3c908c4a638fbd6a23ed96c84055bbbf14cf44b89e31ad59fa21e0a |
| `real/tree_stump_01/textures/tree_stump_01_diff_1k.jpg` | 781ebe420ac4d84f2e44b9e9937a596e3d5d90711d978a1392f8bf3771b5bf31 |
| `real/tree_stump_01/textures/tree_stump_01_nor_gl_1k.jpg` | 425117514b0386bb6df41cb64a61a624d2596472e05777483d4021b3285e3ceb |
| `real/tree_stump_01/textures/tree_stump_01_arm_1k.jpg` | d845cd6ab45288c546267d059ebe1f8a737e174330fe9375e5f99e753f2f95d8 |
| `real/boulder_01/boulder_01_1k.gltf` | 51487934db898b4c24072780a451e34eca5c02e3ada24a62bbc600bbc4019e92 |
| `real/boulder_01/textures/boulder_01_arm_1k.jpg` | c57187c5746b6be913fa53846cb44ff78743e7ca5000f131c9627b99563c2b87 |
| `real/boulder_01/textures/boulder_01_diff_1k.jpg` | c38f0e918f6dc16b8d386ba3cdd89805c78320c119a1ceec85856f82b09a65b8 |
| `real/boulder_01/boulder_01.bin` | 7f5b06503d62bd95bfe9c6b8a354a5cc8ff04a4d271a8cf87a3e3125db4232d7 |
| `real/boulder_01/textures/boulder_01_nor_gl_1k.jpg` | 0810cf6e89d89bb6eb065b4d2e2855288f5dcbd2c15c6e40ab90d462021b50aa |
| `real/rock_moss_set_01/rock_moss_set_01_1k.gltf` | c36675aca9c6b2be7785c2534cf413b03ec82a5a2a5407a2b1c0cdb0346c9727 |
| `real/rock_moss_set_01/textures/rock_moss_set_01_nor_gl_1k.jpg` | eb4aad3f207f1dc5b624d74ae240372171626a66912bd71adf7bd3e518181d6e |
| `real/rock_moss_set_01/rock_moss_set_01.bin` | de8360e6175879aaf02c171911069cf5f1852547f9ca7f10e440085dbcc3315e |
| `real/rock_moss_set_01/textures/rock_moss_set_01_rough_1k.jpg` | 4d6ec46623abd8e2cdb855f59c7ce31873ad61b36b60e4de579e9e776a497c6b |
| `real/rock_moss_set_01/textures/rock_moss_set_01_diff_1k.jpg` | 40cea65d8aa4ee73a93b04af19963834d061eee9779c3fc2c1cba76eef812ccc |
| `real/wine_barrel_01/wine_barrel_01_1k.gltf` | 503d3339677217c3241a3cdbc1c803ed1eb82d1a48f51436d1545ec5745ae8d8 |
| `real/wine_barrel_01/wine_barrel_01.bin` | d827c31afed824b923ea9168462c93ab3ad3a88c4a68b155bd35efb1a02cbf00 |
| `real/wine_barrel_01/textures/wine_barrel_01_diff_1k.jpg` | 6bea25b4fadda0636b6b7e46e0cc15153eda21ef62c823d5ee2e06a5a7589214 |
| `real/wine_barrel_01/textures/wine_barrel_01_arm_1k.jpg` | be658e1389dbe8669e847b8fc7df8affdce46d6582f01ac701555b6446a40b9d |
| `real/wine_barrel_01/textures/wine_barrel_01_nor_gl_1k.jpg` | 86cdb0729b44d1687c75d895e6d0ef650f7580d70f3bcb52bce6fedc5fd79b6f |
| `real/fern_02/fern_02_1k.gltf` | 33974295ee19670af4877705fc7d91f33f42d6302f0d44a625e072271223031f |
| `real/fern_02/fern_02.bin` | fe1abb762bcbbc7ad9e86925c8080437a62add257d9280e9142fdc85c226e64c |
| `real/fern_02/textures/fern_02_diff_1k.jpg` | a828a6e7b4c01c826911e2eac4b3afc7457dab7b3b392a31c681ed88b7d50029 |
| `real/fern_02/textures/fern_02_arm_1k.jpg` | ebfb5d76ce9cbdaec20bcd22dce9b755f0b1b8650ef29ca13555e3e6961025d7 |
| `real/fern_02/textures/fern_02_nor_gl_1k.jpg` | 45bce132c6e96a0864bc89ab5da51361ab3f4afa83a6669ae499ab5ca811f621 |

### Gaps in the realistic tier (what is still stylised, and why)

- **Houses**: no realistic CC0 medieval house exists on Poly Haven, ambientCG (materials only) or the CC0 model
  mirrors checked this round; the Quaternius Medieval Village houses stay, with the authored plaster/timber/stone/tile
  detail maps (`r3d_detail.odin`) on their materials. Poly Haven has building *parts* (doors, gates, a fort module) but
  no complete period house. In the realistic tier their flat toy palette (teal roofs, yellow plaster, orange timber)
  is re-coloured at load to matte lime plaster, weathered oak, limestone and aged terracotta albedos
  (shots: notes `shots/houses/`).
- **Crate and hay**: Poly Haven has no wooden crate or hay bale; the Quaternius ones stay next to the realistic barrel,
  stump and rocks.
- **Grass**: Poly Haven's grass clumps (`grass_medium_01`, 1.6M triangles) are far too heavy to scatter; our own
  patches stand in for them (`assets/meadow/`, about 400 triangles each).
- **Horse**: Poly Haven has no animals (only `horse_statue_01`, a static statue); no CC0 or CC-BY realistic rigged
  horse with a clear licence was found (see below). The Quaternius horse stays, refined at load time when the
  stylised kit is not forced (`horse_refine` in main.odin, `src/core/r3d_subdiv.odin`): its flat-shaded facets are
  welded and smoothed (crease 65 deg, 40 on the hooves), two Phong subdivision steps round the silhouette (2.2k -> 30k
  triangles, skin weights carried through), the coat gets bay colouring (black points below the knees, a slight
  dappled variation) and a soft sheen; the mane and tail keep their ridges. Hair cards were not added this round.


## Meadow (our own work)

`assets/meadow/` holds six patches of grass, herbs and flowers modelled blade by blade by `tools/gen_meadow.py`
(Python and numpy, no third-party data; the same files every run). They are committed, and the realistic tier plants
them in place of the kit's two grass clumps (`--kit-grass` brings those back).

| file | what | sha256 |
|---|---|---|
| `turf_a.glb` | taller turf | 98213b3e8affa9c82f7f976b2dc94c92d58f90b5181b51be77c5090592b1d85e |
| `turf_b.glb` | low, dry turf | ed0dab6f2dc3660f4080cc901c8f5ad6101e8c39020e5054471efa05b0529da4 |
| `seeded.glb` | grass in seed | 387cb9fcc7c7c89b9ace19117a78fabe349fd07506734ab56e1f2a650d293cdf |
| `herbs.glb` | broad leaves, the forest floor | 2d5b22ef44cd0533c1e65a87c07409659fb2f7c87122f724eaef4d4896e6ba77 |
| `daisy.glb` | turf with daisies | 3f5419df8d0007f83bd8203a372910cfc2fffad97a1e9b67d84381f7f71b92f0 |
| `poppy.glb` | turf with poppies | bf51550f64d556ff0a94f5a7c6518b98a5f1fd23639f027255e3f2bbd88f6c80 |

## Chapel (generated in Blender, Poly Haven textures, CC0, optional)

The chapel near the west village (roadmap Phase 9c) is our own model: `tools/gen_church.py` builds it in Blender
(`blender -b --factory-startup --python examples/templar_valley/tools/gen_church.py`) and writes
`assets/generated/church.glb` plus `church_lights.txt` (candles and sconces). Its four texture sets are fetched at
1k JPG with `fetch_assets.py --church` into `assets/fetched/church/`. The demo loads the chapel when church.glb
exists (`--no-church` to skip). Licence https://polyhaven.com/license (CC0 1.0).

| file | use | author | page | sha256 |
|---|---|---|---|---|
| `church/castle_brick_07_diff_1k.jpg` | walls, arches, gables | Rob Tuytel | https://polyhaven.com/a/castle_brick_07 | 86c90b92c19922e8f051f1130e45dbf1adc72aa0f51d7cb8aafa275dbec63937 |
| `church/castle_brick_07_nor_gl_1k.jpg` | walls, arches, gables | Rob Tuytel | https://polyhaven.com/a/castle_brick_07 | bf602e16fdedae9eea5933748e48b94cb3cc0b250fda3a0089f57125b781de46 |
| `church/castle_brick_07_rough_1k.jpg` | walls, arches, gables | Rob Tuytel | https://polyhaven.com/a/castle_brick_07 | c390ee285cb5130c9db6388f08a480af485d4451c97ce890a6b287b79dfbba71 |
| `church/large_floor_tiles_02_diff_1k.jpg` | floor, step | Rob Tuytel | https://polyhaven.com/a/large_floor_tiles_02 | 3865ed2510bad61c7c62fe9f854d5af57f1bc37e4b6d8931f03b12d033f9e17c |
| `church/large_floor_tiles_02_nor_gl_1k.jpg` | floor, step | Rob Tuytel | https://polyhaven.com/a/large_floor_tiles_02 | 80eed7cdd3eedaf0e348f0388eb47bed183b025165433ba0eef2bf2bd2546e47 |
| `church/large_floor_tiles_02_rough_1k.jpg` | floor, step | Rob Tuytel | https://polyhaven.com/a/large_floor_tiles_02 | b1b6f5ebdf29610065ad69f75df37b84da3b384ddd3d394547ddcbb95f4cea33 |
| `church/dark_wooden_planks_diff_1k.jpg` | pews, beams, rafters, altar | Amal Kumar | https://polyhaven.com/a/dark_wooden_planks | e8216baa6b2d701b5523fcb904d45570acf7b96d160ef815e96e2dbfa82bdd9b |
| `church/dark_wooden_planks_nor_gl_1k.jpg` | pews, beams, rafters, altar | Amal Kumar | https://polyhaven.com/a/dark_wooden_planks | 87a7b26bc674477865d4589c6589200bfa649a6461422bf56f5600c05a470206 |
| `church/dark_wooden_planks_rough_1k.jpg` | pews, beams, rafters, altar | Amal Kumar | https://polyhaven.com/a/dark_wooden_planks | a10ea0b52fe395a7ad205cacfd28bd1aea48ef8545d171209f528dcf58d0a8d3 |
| `church/grey_roof_tiles_diff_1k.jpg` | roof | Rob Tuytel | https://polyhaven.com/a/grey_roof_tiles | f61107b70cf56074c9db09384a332620c94c678ed2baabfae78029a8242e49a3 |
| `church/grey_roof_tiles_nor_gl_1k.jpg` | roof | Rob Tuytel | https://polyhaven.com/a/grey_roof_tiles | 99546fdc2978d0950a2c61fe94dbd4230bb7825944bb4e4e7ad586839fdc721d |
| `church/grey_roof_tiles_rough_1k.jpg` | roof | Rob Tuytel | https://polyhaven.com/a/grey_roof_tiles | edc3185b560a71b2b5f5f568710b8674da41becb39ca374f5e8efeca15b5794f |

## The Templar knight (generated in code, no third-party files)

The rider is still the Quaternius King rig (`king.glb`, CC0), dressed as a Templar c. 1165 by
`knight_gear.odin` at load time: a conical nasal helm and a mail coif (surfaces of revolution sized from the
King's own skull bounds), a red cross on the chest and back of a white surcoat (the King's body plate re-materialed as
cloth), mail sleeves and chausses (the blue sleeves and leg plates re-materialed as mail), crown and hair hidden. Every
piece is bound with weight 1 to an existing joint (`Head`, `Chest`) through `r3d_model_attach_rigid`, so the leg IK,
stride matching and the seat are unchanged; headless runs (fixtures) skip the kit entirely. No Blender was used
(`pip install bpy` was not attempted inside this round's time budget).

- **Mixamo** (Adobe): skipped, needs an Adobe sign-in; its licence also ties use to an Adobe account.
- **Horse**: the Quaternius horse stays. No free (CC0 / CC-BY), commercially usable, rigged and animated realistic
  horse with a clear licence page was found in this round; keep looking at Poly Haven (no animals so far), ambientCG
  (no rigged models) and CC0 mirrors.

## Paid packs worth buying (recommendations only, nothing here is used)

None of these are in the repo or fetched; check each licence for engine-agnostic use before buying.

- A realistic rigged horse with walk/trot/canter/gallop and rider mount points (e.g. on the Unity Asset Store or
  CGTrader, licence must allow use outside the store's engine).
- A medieval knight / crusader character pack with modular mail, surcoat and helms on a humanoid rig (retarget onto the
  King skeleton, or swap the rider and re-tune the seat).
- Photogrammetry rock and tree packs sold with a standard royalty-free licence (not engine-restricted).

## Committed data

- `assets/valley_props.csv` (sha256 2f96d0c6eee3173c0af3b1221fe97923961039d8e64e3f8dadf2b883d0416aef): Templar Valley's prop layout (buildings, trees, crates:
  kind, position, size) exactly as the Godot build generates it (`spike/tools/gen_cells.gd` on Templar branch
  `m1/terrain-pass` at `1356930`; per-cell RandomNumberGenerator seeded from `hash(Vector2i)`), baked with Godot 4.7
  by `tools/bake_valley.gd`. Generated data, no third-party content. Regenerate in an empty project that holds only
  the script: `godot --headless --path <dir> -s bake_valley.gd -- valley_props.csv`.
- The terrain height and ground-splat rules are ported in code (`valley.odin`, with the engine's FastNoiseLite port
  `src/core/noise_fnl.odin`, MIT, matching Godot's noise bit-for-bit in the tests).
