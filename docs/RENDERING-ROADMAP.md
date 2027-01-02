# Rendering roadmap: Unreal-tier look

Owner direction (2026-12-11): Void Engine should look second only to Unreal Engine 5. This replaces the one-and-done
realism pass in the engine queue. Brand look stays: dark medieval Templar atmosphere (`docs/RENDERING-LOOK.md`).

Target hardware: synthesis, AMD RX 9070 XT (RDNA 4, 16 GB, hardware ray tracing), Mesa radeonsi / RADV.
Reference resolution 2560x1440. Frame budget: **high tier >= 60 FPS (<= 16.6 ms GPU) at 1440p**, native through
Phase 4, then with the upscaler from Phase 5 on; an **epic tier** may spend up to 16.6 ms at 1440p output from a
960p internal resolution (FSR Quality). Medium stays >= 60 FPS at 1080p on a mid GPU. Low stays the llvmpipe / CI path.

Every number below is a budget, measured on synthesis with
`./templar_valley --size 2560x1440 --bench 600 --look templar_dusk --quality high` and `--bench-onfoot 1200`
(avg / p99 / max ms, before vs after). Baseline at b1ab3d3: realistic tier 86 FPS (11.6 ms), stylised 104 FPS
on the 1440p high ride bench.

## Where we are (honest)

Strong for an indie engine: GGX PBR, 3 stable texel-snapped cascades with PCSS on high, analytic sky with split-sum
IBL, height fog with aerial perspective, shadowed single-scatter god rays, SSAO, screen-space contact shadows,
TAA (Halton, YCoCg clamp, Catmull-Rom history), detail normals, foliage wind, LOD chains and crossed-quad impostors,
Poly Haven scans, data-driven looks and a display-referred grade.

The gaps that separate it from UE5, biggest first:

| # | Gap | Why it shows | UE5 equivalent |
|---|---|---|---|
| G1 | **The realistic path is OpenGL 3.3 core.** No compute shaders, SSBOs, indirect draws, bindless, async compute or ray queries. The Vulkan backend (`vk3d.odin`) only draws sprites. | Blocks GI, GPU culling, an upscaler, froxel volumetrics, virtual shadows | RHI on DX12/Vulkan |
| G2 | No global illumination. Ambient is a sky hemisphere plus SSAO, so interiors, the forest floor and the shaded sides of buildings read flat. **Now:** baked bounce volume, SSGI (epic) and a dynamic probe grid with visibility ([PROBE-GI](PROBE-GI.md)); a GPU or RT tracer remains. | The biggest single "CG" tell | Lumen |
| G3 | One directional light. No clustered local lights and no local shadows, so no torchlit interiors or night scenes. | Medieval nights need fire | Clustered lighting plus local shadows |
| G4 | Tonemap is an ACES fit with a fixed exposure. No physical camera, no auto exposure, no LUT grading. | Highlights skew hue; sun-to-shade transitions don't adapt | Filmic tonemapper, EV100 camera, eye adaptation, LUTs |
| G5 | Reflections are the analytic sky only. No SSR and no local reflection probes. **Now:** Hi-Z SSR, baked box probes and live GPU-captured box probes (4 slots, blended, time-sliced, [PROBE-GI](PROBE-GI.md)); RT reflections remain Phase 6. | Wet stone, armour and water look painted | Lumen reflections, SSR |
| G6 | Motion vectors exist only for the knight and horse; there is no depth pre-pass. | Caps TAA quality, blocks the upscaler and motion blur, contact shadows double-darken | Full velocity buffer |
| G7 | Single-scatter god rays over 150 m; analytic sky. No froxel fog, no volumetric clouds, no multiple-scattering atmosphere. | Skies and distant haze look flat | Sky Atmosphere, Volumetric Clouds, Volumetric Fog |
| G8 | Materials: wrap-lit sheen and subsurface stand-ins only. No clearcoat, anisotropy, real skin SSS, hair, POM, decals or vertex blending. | Characters and close-ups give it away | Substrate / default lit models |
| G9 | Geometry: CPU LOD and 3-quad impostors. The 1M-triangle scans need impostors beyond 60 m (24 FPS without them). | Pop-in and density limits | Nanite |
| G10 | No physical DoF, motion blur, lens flare or chromatic aberration. | The cinematic finish | Cinematic post |
| G11 | Content: CC0 scans for trees and ground; characters are a CC0 king rig. **Now:** six CC0 MakeHuman people ([MAKEHUMAN](MAKEHUMAN.md)). | UE's look is half Megascans and MetaHuman | Quixel, MetaHuman |

## Ceiling (what we will and won't get)

- **Achievable** with this roadmap: a frame that passes for UE5 at 1440p in outdoor and interior stills and normal
  play in Templar-style scenes: dynamic GI (hardware ray-query probes plus SSGI), ray-traced or screen-space
  reflections, froxel volumetrics, a multiple-scattering sky with clouds, filmic exposure, a full velocity buffer
  with FSR, meshlets with GPU culling. That is clearly best in class among open and indie engines (above Godot 4,
  Bevy and O3DE on look, at our scene scale).
- **Out of reach** for a small team: true Nanite (software rasterised micro-triangles, streamed cluster DAGs,
  billions of triangles), full Lumen (surface cache, radiance cache, far field, every edge case), 16k-page virtual
  shadow maps at UE quality, MetaHuman-grade faces and groom, and UE's breadth of tooling. Unreal has hundreds of
  rendering engineers. We match the *look* in the scenes we ship, not the generality.
- **The content ceiling is real.** Renderer work tops out where the assets do. Characters are the weakest link:
  MetaHuman is licensed for Unreal only and is off the table. Mixamo animation plus our own skin and hair shaders
  gets "good AAA-indie", not MetaHuman.

## Backend decision

Two steps, so visible wins land before the big port:

1. **Phase 2 moves the realistic path to OpenGL 4.6 core** (radeonsi supports 4.6; llvmpipe supports 4.5, so CI
   shots keep working). Adds compute, SSBOs, multi-draw-indirect and image load/store with a small diff. Low tier
   keeps a 3.3 fallback.
2. **Phase 6 ports the 3D renderer to Vulkan 1.3** (dynamic rendering, descriptor indexing, `VK_KHR_ray_query`,
   `VK_EXT_mesh_shader` on RADV), reusing vk3d's device, swapchain and SPIR-V tooling. Hardware ray tracing and
   mesh shaders need it. GL stays as the fallback.

## Phases (most visible wins first)

Each phase ends with: (a) the acceptance shots at 2560x1440 high, before/after, in `notes/shots/roadmap/pN/`;
(b) the bench table on synthesis; (c) `notes/tools/gate.sh` green; (d) RENDERING-LOOK.md updated. Standard shot set
(add the missing poses to `LOOK_SHOTS` in Phase 1): `toward-sun-trees`, `village-close`, `wide-vista`,
`forest-floor`, `knight-close` (face and armour), `horse-close`, `interior-day` (church or house), `night-torches`,
`wet-stone` (rain look), plus `--onfoot-shots`.

### Phase 1: Camera, tonemap, IBL, materials (GL 3.3, fastest visible win). Effort M (about 1 run)
- Physical camera: EV100 from aperture, shutter and ISO; histogram auto exposure (luminance downsample chain; a
  CPU readback is fine until Phase 2) with adaptation speed and EV clamps per look. Sun around 100k lux.
- **AgX** tonemapping (base plus a punchy look; ACES kept for A/B), then the grade baked into a 32^3 **LUT** from
  `R3D_Grade` (the CPU mirror stays the test oracle).
- Real HDRI IBL: `.hdr` loader, a CC0 Poly Haven dusk HDRI, prefiltered GGX cube (fragment-shader prefilter at load)
  and SH9 irradiance; the analytic sky stays for the visible sky and blends with the probe.
- Multi-level bloom (6-level downsample/upsample, energy conserving; replaces threshold bloom).
- PBR audit: albedo ranges (0.03-0.9), roughness and metal maps on the scans, normal map strength, specular
  occlusion, multiscatter GGX energy compensation.
- Terrain: slope and height blending, triplanar on cliffs, height-based layer blending (from the old realism item).
- Accept: `toward-sun-trees` keeps sun-disc detail without clipping; `knight-close` armour reflects the HDRI; a
  shade-to-sun pan adapts in about 1 s. Budget: **<= +0.8 ms**.

### Phase 2: GL 4.6, depth pre-pass, full velocity buffer, clustered lights. Effort L (1-2 runs)
- Context bump with a 3.3 fallback on low; a depth pre-pass (also moves contact shadows into the lighting pass,
  ending the double-darkening).
- A velocity buffer for everything: skinned, wind-animated, cloth and camera. TAA uses it (disocclusion and depth
  rejection, less softening).
- **Clustered forward+** lighting (16x9x24 clusters built in compute); point and spot lights with a shadow atlas
  (cube maps for 4-8 hero lights, cached when static); torch flicker.
- Accept: `night-torches` and `interior-day`; moving TAA shots with no ghosting on the horse's legs. Budget:
  pre-pass plus velocity **<= +1.0 ms**; 64 lights in view **<= 1.5 ms**.

### Phase 3: Shadows and volumetrics. Effort L (1-2 runs)
- Shadows: 4 cascades with cached far cascades, receiver-plane depth bias, PCSS blocker search with Poisson taps
  rotated per TAA frame; stretch: a **shadow clipmap with page caching** ("VSM-lite": 8k virtual clipmap, only dirty
  pages re-rendered).
- **Froxel volumetric fog** (160x90x64, temporal reprojection) lit by the cascades and clustered lights; replaces the
  8-tap god rays.
- **Atmosphere**: Hillaire 2020 transmittance, multiscatter and sky-view LUTs (physically based dusk);
  **volumetric clouds** (ray-marched at quarter res, temporal) with cloud shadows on the terrain.
- Accept: shafts through the trees in `toward-sun-trees`; sky and clouds in `wide-vista`; torches lighting the mist
  in `night-torches`. Budget: fog **<= 1.2 ms**, sky plus clouds **<= 1.5 ms**, shadows **<= 3 ms** total.

### Phase 4: GI and reflections without hardware RT. Effort L (about 2 runs)
- **DDGI probe volumes** (octahedral irradiance plus visibility atlases) updated by a compute tracer against a
  low-poly SDF or BVH proxy, with a per-frame probe budget; **SSGI** for small-scale bounce.
  **Status: partly done.** SSGI is in (epic). A dynamic probe grid is in ([PROBE-GI](PROBE-GI.md)): L1 SH
  irradiance with six-lobe Chebyshev visibility, traced on the CPU job workers against the BVH, a full bake at
  load, a budgeted incremental update with hysteresis, and tier settings. In tactics3d at 1440p on the RX 9070 XT
  it costs 1.7 ms on High, inside the 2.5 ms budget. Still open: the GPU compute tracer (the GL path has no
  compute in the forward renderer), octahedral atlases, use in templar_valley, and the Vulkan path.
- **SSR** (hierarchical Z, roughness aware, temporal) with **local reflection probes** (box-projected cubes captured
  in-engine and relit) as the fallback; wet-surface material params (rain look).
  **Status: done on GL.** Hi-Z SSR, plus baked and live box probes. Live probes capture one cube face per due
  frame on the GPU, go through the GGX prefilter, take four slots blended by influence and show the sky through
  openings ([PROBE-GI](PROBE-GI.md)).
- Accept: `interior-day` lit through the windows with coloured bounce; `forest-floor` no longer flat; `wet-stone`
  reflects sky and buildings. Budget: GI **<= 2.5 ms**, SSR **<= 1.2 ms**.

### Phase 5: Upscaling and cinematic post. Effort M (about 1 run)
- **FSR 2** (FidelityFX, MIT; Godot's port is a usable reference) replacing TAA on epic: Quality, Balanced and
  Performance modes plus sharpening. FSR 4 is ML-based and not open source, so it stays out.
- Physical **depth of field** (CoC from the camera, gather bokeh, half res), per-object **motion blur** (tile max),
  **lens** flares and ghosts from the bloom chain, light chromatic aberration, a dirt mask. Off in gameplay by
  default; on in cinematics and photo mode.
- Accept: `knight-close` with bokeh; a ride capture with motion blur; FSR Quality vs native A/B. Budget: FSR
  **<= 1.2 ms** at 1440p output, post **<= 1.0 ms**; net epic frame time about 30 % lower.

### Phase 6: Vulkan 1.3 3D renderer and hardware ray tracing. Effort XL (3-5 runs)
- Plan, milestones and the groundwork already in the tree (port pass, shader catalog, device caps probe,
  `make vk-port-check`): [VULKAN-PORT.md](VULKAN-PORT.md).
- Port gl3d (PBR, env, terrain, impostors, post) onto Vulkan 1.3 on vk3d's base; bindless materials, async compute
  for GI and volumetrics. Parity first (within 2/255 of GL on the standard set), then:
- **"Lumen-lite"**: ray-query DDGI (probes traced against the real BLAS/TLAS), **RT reflections** below roughness
  0.4 with SSR fallback, optional **RT sun shadows** (soft, from the sun cone), spatiotemporal denoising.
- Accept: the parity set, then `interior-day` and `wet-stone` RT vs Phase 4. Budget: RT GI plus reflections
  **<= 4 ms** at 960p internal.

### Phase 7: Materials and characters. Effort L (about 2 runs)
- Clearcoat (lacquer, wet), anisotropy (brushed steel, hair), Charlie sheen for cloth, **separable SSS** for skin
  with transmission, **hair cards** with a Marschner-style model (mane, tail, beards), **parallax occlusion**
  (cobbles, roof tiles, wall stone), deferred **decals** (blood, mud, moss, wear), vertex-colour blend layers (moss
  and dirt on walls); stretch: terrain virtual texturing.
- **Mixamo pipeline** (carried from the old realism item): FBX or glTF-converted import plus retarget onto the King
  rig; clips from `~/Downloads/mixamo/` or `~/work/mixamo/`; until they exist, a CC0 test clip and a doc listing the
  exact clips to download (FBX Binary, 30 fps, Y Bot with skin once, the rest without skin, In Place for locomotion).
- Horse mane, tail and tack; crate, hay and grass from CC0 scans where they exist.
- Accept: `knight-close` (skin, mail, cloth), `horse-close` (mane), `village-close` (POM, decals). Budget: SSS
  **<= 0.6 ms**.

### Phase 8: Geometry at scale. Effort XL (3-5 runs)
- **GPU-driven rendering**: meshlets (meshoptimizer, MIT), compute frustum plus Hi-Z occlusion culling,
  multi-draw-indirect on GL 4.6 and **mesh shaders** on Vulkan; **cluster LOD** with a simplified DAG
  (error-bounded, crack-free). This is the Nanite-like path, without software rasterisation.
- **Octahedral impostors** with normal and depth atlases; dense foliage instancing (100k+), GPU grass with wind and
  interaction.
- Accept: the realistic tier at full density with no crossed-quad impostors inside 120 m at >= 60 FPS;
  `wide-vista` forest to the horizon. Budget: culling **<= 0.5 ms**.

### Phase 9: Content pipeline and the proof scene. Effort M (alongside 7-8)
- `tools/fetch_assets.py` grows into a pipeline: CC0 sources by default (**Poly Haven**, **ambientCG**, Quaternius),
  URL, author, licence and sha256 in ASSETS.md and assets.lock, never committing binaries; converts to engine formats
  (BC7/BC5 with mips, baked meshlets and LODs).
- Quixel Megascans only for assets synth already owns under Fab's Standard License, checked per asset (the free
  Megascans period ended in 2024). MetaHuman never (Unreal-only EULA).
- **Proof scene "Templar Dusk Valley"**: forest edge, village, church interior, torchlit night and rain variants. A
  flythrough capture plus the standard shot set, side by side with UE5 reference frames of a similar scene, judged
  by synth.

## Order inside the engine queue

The scene-view mirror (done) and the AI layer keep their place; rendering follows them. Nothing here depends on the
AI layer and vice versa, so there is no technical reason to reorder. Phase 1 is the right first block for the time
left in a run because it changes every shot at low risk. Phases 2-9 take several more runs; each phase lands as its
own green commit with shots, and nothing merges until synth has seen them.

## Risks
- llvmpipe CI cannot measure GPU cost; every budget is checked on synthesis.
- GL 4.6 then Vulkan means some passes are written twice (clustering, GI). Keep shading in shared GLSL includes that
  also compile to SPIR-V (glslc).
- RADV ray query and mesh shaders are solid on RDNA 4; keep the non-RT Phase 4 path for other GPUs.
- Asset size: 2k/4k scans plus HDRIs push the fetch to several GB; keep the tiers.

## Asset rule (synth, 2026-12-11 5:45 AM ET)
If no free asset (CC0 / CC-BY) exists for what we need, we make it ourselves. Self-made pipeline:
- Characters: MakeHuman (CC0 output) base meshes refined in Blender (sculpt, retopo, bake), Mixamo for rigging/animation, own skin/hair shaders. Templar knight, horse, mercenaries first.
- Props/architecture: Blender (Blender MCP on synthesis), geometry nodes for modular kits and procedural variation.
- Materials: procedural PBR in Material Maker (MIT) or Blender bakes; synth's own photos through Meshroom/COLMAP photogrammetry for scans.
- Foliage: procedural trees/grass (Blender sapling/geometry nodes) with impostor bakes.
- All self-made assets are owned by Blackshield Company; track provenance in assets/CREDITS.md (self-made vs CC0/CC-BY). Nothing paid, no MetaHuman.
