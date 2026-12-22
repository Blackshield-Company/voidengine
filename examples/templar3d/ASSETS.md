# templar3d assets: sources and licences

Every file here is CC0 1.0 (public domain dedication) except the realistic knight and horse
(`knight_k2.glb`, `horse_h1.glb`), which are CC-BY 4.0 and **must be credited** wherever the demo, its
screenshots or footage are shared (see "Realistic knight and horse" below). Nothing was purchased.
sha256 values are of the files in this folder.

| file | what | author | source | licence | sha256 |
|---|---|---|---|---|---|
| `knight_k2.glb` | realistic armoured knight in Templar kit, the demo's character (82 joints, 33 clips retargeted from CMU mocap, 3 authored LODs) | INKXO, modified | see below | CC-BY-4.0 | 3f6fcbc5ac3adea26ad9dabb34a62cfd1d3b9e923e69020cf7727c06ca25cec2 |
| `horse_h1.glb` | realistic horse with our own medieval tack (Templar Valley's mount; 3 authored LODs) | Animal Animator, modified; tack ours | see below | CC-BY-4.0 | 5a7401338162b81336241ffeedc4c3e7a1d51057b916d954b4e5fec8da649b1e |
| `quaternius_king.glb` | King from Quaternius' Ultimate Modular Men pack: realistic proportions, skinned (62 joints, 24 clips incl. Idle/Walk/Run), flat material colours; the demo's character from 3D-2 until the realistic knight; still used by tests and `--king` | Quaternius (https://quaternius.com/) | mirrored at https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs/quaternius-ultimatemodularcharacters/models/king (downloaded 2026-11-23, unmodified) | CC0-1.0 | c40d2a51983565a5614d7f280d1e591c73ff4a38d93a2fbf3c03f26186b7bccd |
| `kaykit_knight.glb` | Knight from KayKit: Adventurers Character Pack (skinned, 41 joints, 76 clips, palette texture, sword/shield/helmet/cape props on joints; the 3D-1 character, no longer loaded) | Kay Lousberg (https://kaylousberg.com/) | https://kaylousberg.itch.io/kaykit-adventurers, mirrored at https://github.com/Papyszoo/CC0-Public-Domain-Models/blob/main/packs/kaykit-character-pack-adventures/models/knight/knight.glb (downloaded 2026-11-23, unmodified) | CC0-1.0 | 60428e3abc09ba83e595d256e3af8c5c976b46cdae599f0802fc82b4a3445168 |
| `ground_grass_albedo.png` | Poly Haven `forrest_ground_01` albedo | Rob Tuytel | https://polyhaven.com/a/forrest_ground_01 | CC0-1.0 | d93e0683e82a1353945c69a673f3b04241f827bc87e27bba1afd0a96af66cc74 |
| `ground_grass_normal.png` | same, OpenGL normal | Rob Tuytel | same | CC0-1.0 | 7e928ff3621aa6e773d06cbdab02a7558abe9b752ff3c2fc6a0054a5977375b2 |
| `ground_grass_orm.png` | same, AO (cavity from displacement) / roughness / metallic 0 | Rob Tuytel | same | CC0-1.0 | ac9b4aed9acd9756246e2b7b64be14b4dfe44609d397db7d9e27bc061cff9b85 |
| `ground_dirt_albedo.png` | Poly Haven `rocky_trail` albedo | Amal Kumar | https://polyhaven.com/a/rocky_trail | CC0-1.0 | d568b460b82e635bd51f1fd4b5c6b722b751c40a9c7459c9d13109c95f43cbd8 |
| `ground_dirt_normal.png` | same, OpenGL normal | Amal Kumar | same | CC0-1.0 | 495dffe2f9a806c41bba6c11e4a0f058961474729ae1d9dfba52e0bb575a733a |
| `ground_dirt_orm.png` | same, AO / roughness / metallic 0 | Amal Kumar | same | CC0-1.0 | a8db1d6352cc53e0804e0c4c53588095bc1f7efb74c4026fea6a34a3d3e4419b |

The ground maps are derived, with `tools/pack_ground.py`, from Templar Valley's packed terrain textures
(`assets/terrain/0_grass_*.png` and `3_dirt_*.png` on branch `m1/terrain-pass` at `1356930`, whose own
`SOURCES.md` records the Poly Haven downloads). Inputs used, sha256:

- `0_grass_albedo_height.png` 8226b09aeefae34729a1ebabd426f3bde6c1e85b779ed002db039e5846cca3c2
- `0_grass_normal_rough.png` 7603c00863aab162246aea3e5a1c7d11890ba47b8d69b7b2b3ab4eb2a054f6cc
- `3_dirt_albedo_height.png` 00001974bb330d10f518720055cdc3bb4f080eb0ac81eed30c00104dbac2c021
- `3_dirt_normal_rough.png` 85492e49c88c9462e4f39b3b9cf5c5a6c7c65dc48f13872e8e0c78508b1ea2f0

Regenerate: `python3 examples/templar3d/tools/pack_ground.py <templar>/assets/terrain examples/templar3d/assets 0:grass 3:dirt`

## Realistic knight and horse (CC-BY 4.0)

Licence texts as shipped by Sketchfab: `LICENSE-knight_k2.txt`, `LICENSE-horse_h1.txt` (next to the GLBs).

**Knight** (`knight_k2.glb`):
This work is based on "Medieval Knight Armor (Low-poly / Rigged)" (https://sketchfab.com/3d-models/medieval-knight-armor-low-poly-rigged-428913948904425e8daec81eea9aa287) by INKXO (https://sketchfab.com/Inkxo) licensed under CC-BY-4.0 (http://creativecommons.org/licenses/by/4.0/)

Changes: bones renamed to the demo's rig names, a `Blade` joint added (sword drawn/sheathed), textures
downscaled to 2K/1K and small maps atlased, materials merged, LOD1/LOD2 meshes added, original
animations replaced by retargeted motion capture (below). PBR fixes by our build script: the leather,
belt and padding maps had metallic 1 (now 0, with leather / cloth roughness) and the plate steel base
colour was brightened toward polished steel. Templar kit (`tools/assetgen/templar_gear.py`): the original
plumed helmet removed; a white wool surcoat with a red cross (split skirt, `Skirt.L` / `Skirt.R` hinge
joints for its back panels, `SkirtFront.L` / `SkirtFront.R` under the thighs for the rest of the skirt; modelled folds, a stitched hem and a leather belt with an iron buckle, `SurcoatBelt`), a 13th-century great helm and a white heater shield with a red cross on the
left forearm (`Shield` joint) modelled by us; the left arm's clips re-posed to carry the shield. Their
textures (wool, belt leather, helm steel, painted wood with a leather back: base colour, metallic-roughness, normal maps) are
generated procedurally by our build script (numpy noise); no third-party images.

**Horse** (`horse_h1.glb`):
This work is based on "Akhal-Teke Stallion — Rigged & Animated 3D Model" (https://sketchfab.com/3d-models/akhal-teke-stallion-rigged-animated-3d-model-3d6e93ffd4154c308ee2e35cfde3bc42) by Animal Animator (https://sketchfab.com/animalanimator) licensed under CC-BY-4.0 (http://creativecommons.org/licenses/by/4.0/)

Changes: textures downscaled, LOD1/LOD2 meshes added, a `Back` joint for the saddle, `Stirrup.L` / `Stirrup.R`
hinge joints for the stirrup leathers (the game swings them out under the rider's legs), clips renamed
for the demos, Walk and Canter retargeted from the horse below, Idle/chewing added, and medieval tack
(saddle, saddle cloth, bridle, reins, stirrups) modelled by us. The tack textures (leather, wool cloth with
woven trim, hammered iron, wood: base colour, metallic-roughness, normal maps) are generated procedurally
by our build script (numpy noise); no third-party images.

**Horse motion source** (Walk, Canter retargeted onto the horse above; only motion used, no mesh or textures):
- "Horse Rigged All Gaits" by fdoss001, BlendSwap #28627 (https://www.blendswap.com/blend/28627), CC0 1.0.
- Probably derived from "Horse" by Tarnyloo, BlendSwap #17172 (https://www.blendswap.com/blend/17172),
  CC-BY 4.0 (https://creativecommons.org/licenses/by/4.0/), so Tarnyloo is credited too.

**Knight motion** (all clips): Carnegie Mellon University Motion Capture Database.
The data used in this project was obtained from mocap.cs.cmu.edu. The database was created with funding
from NSF EIA-0196217. Trials used (subject_trial → clip): 139_02 Idle; 02_01 Walk; 09_02 Run;
143_39 Run_Back; 143_40 Run_Left / Run_Right (mirrored); 69_16 Turn_Left / Turn_Right (mirrored);
02_07 Idle_Sword, Sword_Slash, Sword_Slash_2, Block; 77_09 HitRecieve; 90_18 Death; 40_06 Mount,
Dismount; 132_38 Ride (seated pose layered on top); 143_25 Wave; 143_23 Punch_Right / Punch_Left;
74_03 Kick_Right / Kick_Left; 143_10 Interact; 127_23 Roll; 139_18 GetUp_Back; 140_01 GetUp_Front. The build, retarget and cleanup
scripts (Blender) are in `tools/assetgen/` (not part of the engine; the sources are not in the repo).
