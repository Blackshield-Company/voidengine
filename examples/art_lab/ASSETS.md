# art_lab assets: sources and licences

The people are MakeHuman bodies in MakeHuman's own clothes, all CC0 1.0 (public domain dedication). No community
asset is used and nothing was purchased. The yard itself is generated in code; the borrowed clips are the CC0
Quaternius King's (`examples/templar3d/ASSETS.md`).

The .glb files are **not committed**. `tools/makehuman-people.sh` downloads the two archives below, checks their
sha256 and builds the files into `assets/people/` (git-ignored). How: [docs/MAKEHUMAN.md](../../docs/MAKEHUMAN.md).

## Archives (downloaded 2026-12-30)

| file | what | source | licence | sha256 |
|---|---|---|---|---|
| `add-on-mpfb-v2.0.18.zip` (46 MB) | MPFB 2.0.18, MakeHuman for Blender, by Joel Palmius: base mesh, body sliders, `game_engine` rig and weights | https://extensions.blender.org/add-ons/mpfb/ | data CC0-1.0, program GPL-3.0-or-later (a tool here; none of it ships) | c075b3e9b94b8e5556a5f03f4653602d02ea306de08126e8f55ed6dee28a2dad |
| `makehuman_system_assets_cc0.zip` (281 MB) | MakeHuman system assets: skins, eyes, hair, brows, lashes, clothes, shoes | https://files.makehumancommunity.org/asset_packs/makehuman_system_assets/makehuman_system_assets_cc0.zip | CC0-1.0 | b542127a8e25547c7c29c19f2d1d2adb9a664c80396ecd694095dbc8028a0107 |

The add-on's sha256 is the one its download page publishes. No published one was found for the asset pack; its
value is that of the file as downloaded.

Where the licence is stated:

- Base mesh, sliders ("targets") and rigs: MPFB's `LICENSE.md`, section C (bundled assets are CC0) and section D (no
  claim on what is made with it), https://github.com/makehumancommunity/mpfb2/blob/master/LICENSE.md. The base mesh
  file repeats it.
- Every pack asset in the next table was checked one by one: its own files say "explicitly released as CC0 in
  september 2020" (holders then: Data Collection AB, Joel Palmius, Jonas Hauquier) and the pack's list
  (`packs/makehuman_system_assets.json`) says `CC0`.

## People

All six also use `eyes/low-poly` and `eyelashes/eyelashes01`. Body sliders: `tools/blender/people.json`. The sha256
is of the file as built on 2026-12-30 with Blender 5.3.1; another Blender version may write other bytes.

| file | skin | eyes | hair | brows | clothes | sha256 |
|---|---|---|---|---|---|---|
| `man_slim.glb` | `young_african_male` | `brown` | `afro01` | `eyebrow001` | `male_casualsuit01`, `shoes05` | 85e997b76151abd1f708ed9981eaf29640c3ec6479c9741a60b2c5136b6c092d |
| `man_strong.glb` | `young_caucasian_male` | `blue` | `short02` | `eyebrow006` | `male_worksuit01`, `shoes04` | e9999222b7d374dda127a3568b9acfc9df28bb4d6f87243f794712f6a924e014 |
| `man_heavy.glb` | `middleage_asian_male` | `brown` | `short04` | `eyebrow006` | `male_casualsuit03`, `shoes01` | d46459b447d4081b3ff5feea0ffd8b1739c4786684546cd99ccbffbf1ab38ea7 |
| `woman_slim.glb` | `young_asian_female` | `brown` | `bob01` | `eyebrow002` | `female_elegantsuit01`, `shoes03` | 6ebf4eddc0b2134f6b7e04abb39fd65b5fe4197f8a3cb5e6805f819c9cc33179 |
| `woman_strong.glb` | `young_african_female` | `brown` | `braid01` | `eyebrow002` | `female_sportsuit01`, `shoes06` | 560bdf92ae5172b24e43085c0ffa85299f5c213d3d86a426a7a4de87a7d528c8 |
| `woman_heavy.glb` | `middleage_caucasian_female` | `green` | `ponytail01` | `eyebrow002` | `male_casualsuit03`, `shoes04` | 4c04cf7115a5a9141fabd13ea6d1b4bb077bcd171b3969a103614c5cb5a49fab |
