# Vulkan port plan (rendering roadmap Phase 6)

Status: milestones M0 to M5 are done, except the async compute queue and mesh shaders, which were left out after
measuring (see M4 and M5 below). The OpenGL renderer (gl3d, GL 3.3 with GL 4.3+ paths) is still the default 3D
renderer and the fallback: `Scene_Gfx` and the starters have not moved to Vulkan, and only one GPU vendor (AMD,
RADV) has been tested. This document holds the plan, what was built and the measurements.

## Goals

1. **Parity first.** The same frame on Vulkan as on GL: the standard shot set (`LOOK_SHOTS` plus `--onfoot-shots`,
   templar_dusk and the other looks) within **2/255 per channel** of the GL capture, the 8 fixture routes passing,
   and the 1440p bench no slower than GL.
2. **Then what GL cannot do.** Ray queries (`VK_KHR_ray_query`) for DDGI, RT reflections below roughness 0.4 and
   soft RT sun shadows; mesh shaders (`VK_EXT_mesh_shader`) for the meshlet path; async compute for GI, froxels
   and the Hi-Z pyramid; bindless materials.
3. **One shading source.** The GLSL in `src/core/gl3d_*.odin` stays the only copy of the shading code. Vulkan
   builds it through a mechanical port pass (below), so a look change lands on both backends at once.
4. **No API break.** Games keep calling the `r3d_*` / `gl3d_*` surface; the backend is picked at init
   (`config.use_vulkan`), with GL as the fallback when the device lacks a required feature.

Non-goals for the port itself: a render graph rewrite, D3D12 or Metal, Vulkan on the 2D path.

## What existed before the port

**vk3d** (`src/core/vk3d.odin`, about 2900 lines) drives `examples/void3d`:

- Bootstrap through SDL's Vulkan loader, instance (API 1.1), discrete-GPU pick, one graphics + present queue,
  swapchain with resize, 2 frames in flight, one-shot command buffers, a descriptor pool and texture-set cache.
- Classic render passes (scene HDR pass, post passes, composite to the swapchain), no dynamic rendering.
- Pipelines: instanced lit sprites, meshes (OBJ), a sun shadow map with a comparison sampler, debug lines, a sky,
  and a bloom post chain (bright, separable blur, composite).
- Shaders are hand-written Vulkan GLSL in `src/core/shaders/vk_*.{vert,frag}`, compiled offline by
  `make vk-shaders` (glslc).

That is about where gl3d was at v0.5. Everything the realistic look relies on is GL-only: PBR with the Env block,
CSM with PCSS, IBL and reflection probes, irradiance volume and sky visibility, SSAO, SSGI, Hi-Z SSR, volumetrics
and froxels, clouds and the atmosphere LUTs, TAA/TAAU with motion vectors, cinematic DoF and motion blur, AgX and
the LUT grade, GPU culling with multi-draw-indirect, meshlets, octahedral impostors, BC textures and the UI.

**gl3d by the numbers** (from `gl3d_shader_catalog`): 44 graphics programs and 8 compute shaders, 96 stages in
total. Biggest bindings: `pbr` with 22 samplers, 24 loose uniforms (320 bytes std140) and three uniform blocks
(Frame, Joints, Env).

## Scaffolding in the tree (this step)

| Piece | Where | What it does |
|---|---|---|
| Port pass | `src/core/r3d_vkport.odin`: `r3d_glsl_vk_port_program` | Rewrites one gl3d program (all its stages together) to Vulkan GLSL 450 (rules below), with a report of what moved and what needs a hand. |
| Shader catalog | `gl3d_shader_catalog()` | Every program the engine builds, by name, with its sources. The tests keep it complete. |
| Device requirements | `R3D_Vk_Caps`, `r3d_vk_caps_verdict` | The features the port requires and the Phase 6 extras, as a pure verdict that can be tested. |
| Headless probe | `src/core/vk3d_caps.odin`: `vk3d_query_caps` | Loads `libvulkan` directly, creates a bare instance (no window, no surface) and fills `R3D_Vk_Caps` per device. |
| Tool | `tools/vkport` (`make vkport`) | `./vkport --out DIR` dumps every ported stage plus `report.txt`; `./vkport --caps` prints each device's verdict. |
| Compile check | `tools/vk-port-check.sh` (`make vk-port-check`) | Ports the catalog and compiles every stage with `glslc --target-env=vulkan1.3`; prints the pass count and the files that still need hand work. |
| Tests | `tests/test_vkport.odin` | Port rules on snippets (graphics and compute), the real PBR program fully bound and located, catalog coverage, and the caps verdict. |

The thirteen shader constants that were file-private (Hi-Z, culling, impostors, octahedral impostors, UI) are now
package-private so the catalog can list them; nothing public changed.

### Baseline (2026-12-11, RX 9070 XT, RADV, glslc 2026.4)

```
$ ./vkport --caps
AMD Radeon RX 9070 XT (RADV GFX1201): Vulkan 1.4, ready for the port
AMD Ryzen 7 9800X3D 8-Core Processor (RADV RAPHAEL_MENDOCINO): Vulkan 1.4, ready for the port
$ make vk-port-check
vk-port-check: 96/96 stages compile to SPIR-V (vulkan1.3)
```

Report notes: 13 programs have a VeDraw block above the 128-byte push-constant floor (largest: `motion_wind`,
416 bytes; `pbr` 320), so VeDraw stays a uniform buffer (see below). No binding collisions, no unmatched varyings.

"Compiles" is the first bar, not parity: the semantic differences below (clip space, origin, sampler state) are
handled by the backend, and each pass still has to pass its parity shot.

## Shader strategy

The port pass is mechanical and runs at build time (later: at engine init with shaderc, or offline into a SPIR-V
cache keyed by the source hash, like the BC and bake caches). Rules:

- `#version 330 core` / `430 core` becomes `#version 450` with `VE_GL43` and `VE_VULKAN` defined. Vulkan always
  takes the GL 4.3 paths (compute culling, Hi-Z, froxels); `VE_VULKAN` guards the few backend differences.
- **Descriptor sets by update frequency:**

  | Set | Contents | Binding numbers |
  |---|---|---|
  | 0 | Uniform blocks: Frame 0, Joints 1, Env 2 (`GL3D_ENV_BINDING`), PrevJoints 5, others from 8 | the GL binding |
  | 1 | Combined image samplers | the GL texture unit (`u_base_tex` 0 ... `u_hiz` 21), others from 32 |
  | 2 | Storage buffers and storage images | the GL binding |
  | 3 | `VeDraw`: the former default-block uniforms, one std140 block shared by all stages | 0 |

  Keeping GL's numbers means the Odin side that binds units today maps one-to-one onto descriptor writes.
- **Loose uniforms** from every stage merge into one identical `VeDraw` block, so vertex and fragment agree on the
  layout. On the host, the `glUniform*` calls become writes into a per-draw slice of a ring buffer (dynamic
  offset). Push constants are reserved for small per-draw data (model matrix index, material index) once bindless
  materials land; 13 programs exceed the 128-byte guaranteed push range, so the default stays a buffer.
- **Interface locations**: vertex inputs numbered in declaration order (explicit locations kept), varyings
  numbered from the vertex outputs and matched by name (mat4 takes 4, arrays n), fragment outputs in order.
- `gl_VertexID` / `gl_InstanceID` become `gl_VertexIndex` / `gl_InstanceIndex`. The three uses today (two
  fullscreen triangles, the octahedral impostor quad corners) are non-indexed draws from vertex 0, where the two
  agree; Vulkan's `gl_InstanceIndex` includes the base instance, so instanced passes that start past 0 subtract
  `gl_BaseInstance` under `VE_VULKAN`.
- Initialisers on uniforms are dropped and reported (the host sets the value).

## Backend differences to handle

| Topic | GL today | Vulkan plan |
|---|---|---|
| Clip depth | -1..1 (no `glClipControl`) | 0..1: the projections already exist for both (`r3d_perspective_gl` / `r3d_perspective_vk`, `r3d_camera_view_proj(..., vulkan)`, `r3d_sun_view_proj`); reverse-Z on both later. Shaders that rebuild view position from depth (SSAO, SSR, froxels, TAA) move to one `VE_VULKAN`-aware helper. |
| Framebuffer origin | bottom-left | top-left: negative viewport height (VK_KHR_maintenance1, core), so `gl_FragCoord` math, UVs and readbacks stay the same. |
| Sampler state | per texture object | separate `VkSampler` objects: a small cache keyed by filter, wrap, compare and anisotropy. |
| Shadow compare | `sampler2DArrayShadow` + `GL_COMPARE_REF_TO_TEXTURE` | the same GLSL; compare sampler on the descriptor. |
| Render targets | FBOs | dynamic rendering (`vkCmdBeginRendering`), images with explicit layouts. |
| Barriers | implicit (`glMemoryBarrier` in a few places) | `synchronization2` barriers emitted by a small pass list that knows each pass's reads and writes. |
| Indirect | `glMultiDrawElementsIndirect` + count | `vkCmdDrawIndexedIndirectCount` (core 1.2). |
| Queries | GL timer queries (`--profile`) | timestamp query pools, same stage names. |
| Readback | `glReadPixels` (shots, fixtures) | copy to a host-visible buffer after the frame fence. |
| BC textures | `GL_COMPRESSED_RGBA_BPTC_UNORM` | `VK_FORMAT_BC7_UNORM_BLOCK`, same cached blocks. |

## Required device features

`r3d_vk_caps_verdict` (tested) requires: Vulkan 1.3; dynamicRendering; synchronization2; descriptor indexing
(runtime arrays, partially bound, non-uniform sampled-image indexing); timeline semaphores; shaderDrawParameters;
multiDrawIndirect; drawIndirectFirstInstance (meshlet draws); drawIndirectCount; samplerAnisotropy; textureCompressionBC; imageCubeArray (point-light shadow
cubes); shaderStorageImageExtendedFormats (the depth pyramid); at least 4 bound descriptor sets, 128 bytes of push constants and 32 sampled images per stage.
Optional (Phase 6 extras, the port runs without them): bufferDeviceAddress, ray query with acceleration
structures, mesh shaders. A device that misses a required feature falls back to GL at init.

## Milestones

Each milestone ends with the full gate (`notes/tools/gate.sh`), parity shots against GL and a 1440p bench line,
like the rendering roadmap phases.

1. **M0 Groundwork (done here).** Plan, port pass, catalog, caps probe, glslc baseline 96/96.
2. **M1 Device and frame (done, see [M1 as built](#m1-as-built)).** vk3d's bootstrap on Vulkan 1.3 (dynamic
   rendering, sync2, timeline semaphore per frame), the sampler cache, a ring allocator for VeDraw and per-frame
   uniform blocks, SPIR-V built from the port pass with a hash-keyed cache, validation layers on in debug builds.
   Accepted: an empty templar_valley frame with the sky and tonemap, clean validation, within 1/255 of GL.
3. **M2 Opaque world.** Frame/Env blocks, PBR + terrain + CSM (PCSS) + IBL + irradiance + reflection probes
   (four slots, live capture) + the probe GI grid ([PROBE-GI](PROBE-GI.md)),
   instanced and indirect draws, BC textures. Accept: `village-close`, `forest-floor`, `knight-close` within
   2/255 with post off on both backends.
4. **M3 Post and temporal.** Motion vectors (with foliage), TAA/TAAU, bloom, AgX and the LUT, auto exposure,
   SSAO, cinematic. Accept: the full standard set within 2/255, fixtures 8/8 on Vulkan.
5. **M4 Compute.** Hi-Z (culling and SSR), GPU culling and meshlets, clusters, froxels, clouds, SSGI; then move
   GI, froxels and Hi-Z to an async compute queue. Accept: bench at or below GL.
6. **M5 Phase 6 extras.** BLAS/TLAS from the meshlet data, ray-query DDGI, RT reflections (SSR fallback),
   RT sun shadows, mesh-shader meshlets. Accept: the roadmap's Phase 6 budget (RT GI + reflections <= 4 ms at
   960p internal).

## M1 as built

**The base (`vk3d_core.odin`).** `vk3d_init` asks for Vulkan 1.3 and returns nil on a device that fails
`r3d_vk_caps_verdict`, so a game can fall back to gl3d. There are no render passes or framebuffers: passes are
`vk3d_begin_rendering` scopes, every image carries its tracked layout and moves with `vk3d_transition`
(synchronization2). Each frame in flight has a timeline semaphore (its value is the frame's submit count), a
uniform ring (`VK3D_Ring`, grows for the next frame when one runs out) and a descriptor pool that is reset at the
start of the frame. Present semaphores are per swapchain image. Samplers come from `vk3d_sampler` (one per
distinct `VK3D_Sampler_Desc`). The old sprite and mesh path of `vk3d.odin` (void3d) runs on the same base.

**Validation.** On in debug builds when the layer is installed, or forced with `VE_VK_VALIDATION=1` (`0` turns it
off). Messages are printed and counted (`vk3d_validation_counts`); the gate item is zero. The path as it was
before M1 produced 30 errors in a void3d run (a present semaphore reused while still pending, mesh buffers
destroyed in use, textures never freed); all three are fixed.

**Shaders (`vk3d_spirv.odin`).** A program's stages are ported, then compiled by `glslc --target-env=vulkan1.3 -O`
into `VE_SPIRV_CACHE` (default: the user cache directory, `voidengine/spirv`), one file per stage named by a hash
of the ported text. A game that ships sets `vk3d_spirv_shipped_dir` to a directory holding those files and needs
no compiler on the player's machine. `vk3d_spirv_bindings` lists the descriptors a compiled stage still reaches.

**Programs (`vk3d_program.odin`).** `vk3d_program_create` wraps one gl3d program: descriptor layouts from the port
report (`R3D_Vk_Port_Report.bindings`, `.members`), uniforms set by name into a CPU copy of VeDraw
(`vk3d_program_set`), textures by sampler name, pipelines created per `VK3D_Pipeline_State` on first use.
`vk3d_program_draw` pushes VeDraw to the ring, allocates and writes the draw's sets, and draws. Samplers nothing
was bound to read black, as in GL (2D and 3D so far).

**Conventions, decided here for every later milestone.** The shaders must not notice the backend, so:

- GL matrices are used as they are (`r3d_camera_view_proj(..., vulkan = false)`).
- Offscreen targets are drawn with a positive-height viewport. A target then holds the image the way a GL
  texture does: uv, `gl_FragCoord` and `texelFetch` agree with GL in every later pass. The frame is flipped
  once, in the copy to the swapchain.
- That viewport mirrors the winding: GL's counter-clockwise front face is `CLOCKWISE` in every program pipeline.
- Depth: GL clip z is -w..w and Vulkan's is 0..w. The port pass appends
  `gl_Position.z = (gl_Position.z + gl_Position.w) * 0.5` to vertex stages, which gives the depth buffer the
  values GL's has, so depth reads in post stay shared.

**The frame (`vk3d_world.odin`).** `vk3d_world_frame` draws `env_sky` into an RGBA16F target and `composite` into
an RGBA8 one, both from gl3d's sources with the uniforms gl3d sets, then blits to the swapchain. The Env block's
settings part is shared with GL through `r3d_env_uniforms_sky`. Not there yet, and off in the parity run on both
sides: the atmosphere LUTs and clouds (their passes are M3/M4), bloom, auto exposure, TAA, FXAA, SSAO, contact
shadows, grain.

**Parity run.**

    ./templar_valley --empty-frame gl.png --backend gl --size 1280x720
    ./templar_valley --empty-frame vk.png --backend vk --size 1280x720
    python3 tools/vk-parity.py gl.png vk.png

Result on the RX 9070 XT (RADV): largest difference 1/255, 580 of 921600 pixels differ; validation 0 errors,
0 warnings. `make vk-parity` runs the three commands offscreen. The mode needs no game assets.

**Handed to M2.** Pipelines are compiled on first use, on the frame's thread. Swapchain recreation on resize is
carried over from the old path and has only been exercised offscreen at a fixed size.

## M2 so far (the first lit meshes)

Branch `feat/vk-m2`, on top of M1.

- **Depth.** The port pass ends every vertex `main` with `gl_Position.z = (gl_Position.z + gl_Position.w) * 0.5`,
  so the matrices stay GL's and the depth buffer holds GL's values. The world frame has a D32 depth target.
- **Every sampler has a fallback.** Cube, array and both shadow samplers read a 1x1 image (black, or depth 1 =
  "lit"); `samplerBuffer` and storage buffers read a small zeroed buffer. `vk3d_program_texels` and
  `vk3d_program_storage` bind real ones. Storage images still wait for M4. `VE_VK_SELFTEST=1` samples each image
  fallback every frame so a validation run covers them.
- **Mesh draws.** Vertex layouts `.Skin` and `.Skin_Color` take `R3D_Skin_Vertex`. GL's constant attributes
  (white colour, identity instance matrix, white tint, pose row 0) come from one record bound with stride 0. A
  pipeline describes only the inputs the compiled vertex stage declares (`vk3d_spirv_inputs`). Draws are indexed.
- **Models.** `vk3d_model_upload` makes the buffers and the textures (RGBA8, full mip chain by blits, trilinear,
  8x anisotropic). `vk3d_pbr_draw_model` sets what `gl3d_pbr_draw_model` sets, by name, and pushes a Joints block
  per skinned primitive. `vk3d_world_draw_model` queues a model for the frame.
- **Sun shadows.** The world frame draws every queued model into three cascades (`csm3d.odin`, the same
  matrices as GL) with the `pbr_shadow` caster and GL's polygon offset as a depth bias, then binds the array to
  the lit program with a comparing and a raw sampler. The array is 32-bit float where GL's is 24-bit fixed
  point (no AMD device has that format).
- **Second parity scene.** `templar_valley --mesh-frame PATH --backend gl|vk`: a textured slab, a cube and a
  metal capsule under the look's sun and sky light, casting shadows. On the RX 9070 XT (RADV) about 1000 of 921600 pixels differ
  at all and about 30 by more than 2/255: a few silhouette pixels where the two rasterizers pick different
  triangles, and isolated texels on the slab's grout lines where anisotropic filtering rounds differently
  (3 to 7/255). `make vk-parity` allows 64 such pixels in this scene and none in the empty frame. Validation: 0
  errors, 0 warnings.

- **Instanced draws.** `vk3d_world_draw_model_instanced` draws one copy per matrix: the matrices go into the
  frame's ring and feed locations 6..9 at instance rate (lit and shadow passes). Both mesh scenes carry a row
  of seven instanced posts. Baked pose palettes and per-instance tint are not ported.
- **Block-compressed textures.** While `gl3d_tex_compression` is on, a model's textures go up as the same BC7
  and BC5 blocks GL uploads (same compressor, same cache files). The third scene runs with it on.
- **Image-based lighting.** `vk3d_world_load_hdri` / `vk3d_world_set_hdri` (`vk3d_ibl.odin`) project SH9 on the CPU
  and prefilter the specular cube with GL's shader, one draw per face and mip. GL gained `gl3d_env_set_hdri`, the
  same from an image in memory. Both mesh scenes are lit by a small procedural sky.
- **Local lights.** Compute programs run through `vk3d_program_dispatch`. `vk3d_world_light_add` queues point and
  spot lights; each frame GL's `cluster` compute shader sorts them into the 16 x 9 x 24 grid (`vk3d_lights.odin`)
  and the lit program reads the list and the grid as storage buffers. Both mesh scenes carry a warm point light
  and a blue spot.
- **Shadows from local lights.** The nearest four lights with `cast_shadows` get a cube shadow map each (a D32
  cube array, six draws per light, GL's face matrices and polygon offset); the world frame draws every queued
  model into them. Both lamps in the mesh scenes cast shadows.
- **Physical sky.** `vk3d_atmo.odin` fills GL's three Hillaire LUTs with GL's shaders (transmittance and
  multiscatter once, the sky view each frame) whenever the look's `atmo_blend` is above zero. All three parity
  scenes now run with it on.
- **Third parity scene.** `--skin-frame` adds a rigged, textured figure (the CC0 king of
  `examples/templar3d/assets`) half a second into its first clip: skinning through the Joints block and the
  model's own textures. 32 pixels over 2/255, validation clean. It reads the model from the working directory,
  so run it from the engine's folder (`make vk-parity` does).
- **Terrain.** `vk3d_terrain.odin` draws an `R3D_Terrain` with GL's two terrain programs: heights in an R32F
  image, one shared chunk grid with an index buffer per LOD (the `.Grid` vertex layout), the ground layers in
  three array images (BC7 / BC5 while `gl3d_tex_compression` is on) and the splat map. Queue it with
  `vk3d_world_draw_terrain`; the frame culls its chunks for each cascade and then for the camera, and gives
  the terrain program the same shadows, sky, HDRI and lights as the model program.
- **Baked light volumes.** `vk3d_volumes.odin`: `vk3d_world_set_sky_vis` and `vk3d_world_set_irradiance`
  upload the sky-visibility volume (RGBA8) and the irradiance volume (three RGBA16F images) as 3D images.
  GL and Vulkan place them with the same `r3d_volume_placement`. The mesh, skin and terrain scenes carry
  one of each, filled by formula and turned with the shapes.
- **Baked reflection probes.** `vk3d_refprobe.odin`: `vk3d_world_set_reflection_probe` uploads a traced
  probe into one of the four slots and prefilters it with GL's shader. The scenes with shapes carry one,
  filled by formula.
- **Live reflection probes.** `vk3d_refprobe_live.odin`: `vk3d_world_live_probe_add` and
  `vk3d_world_live_probes_set_quality`. One cube face per due frame, with GL's schedule: the world's queued
  models and terrains are drawn from the probe's centre, resampled into the capture cube, and the sixth face
  prefilters the cube into the slot, all inside the frame's command buffer. A face is retaken when the
  frame's ring ran out while it was drawn. The slot's box takes effect the frame after the cube is in (GL:
  the same frame). The scenes with shapes run one in slot 0 beside the baked probe in slot 1.
- **The probe grid.** `vk3d_probegrid.odin`: `vk3d_world_set_probe_grid` takes an `R3D_Probe_Grid` in either
  layout (six texels a probe with the visibility test, or the trilinear SH slabs). The texels go up inside
  the frame from the frame's ring when the grid's version moved, so a grid that retraces probes every frame
  does not stall. The mesh and skin scenes use the first layout, the terrain scene the second.
- **Blend shapes.** A primitive's targets go up as an RGBA32F texel buffer and the vertex stage adds the
  active ones, as on GL (the pose's weights, or the mesh defaults). The capsule in the parity scenes carries
  two.
- **Blended materials.** A material with `alpha_mode = .Blend` draws with GL's alpha blend, in the order it
  was queued (neither backend sorts: queue such models last). A sheet of tinted glass in the parity scenes
  covers it.
- **Cascade staggering.** `world.stagger.on` redraws the far cascade every other frame, with GL's
  `r3d_csm_stagger_apply`; the skipped layer keeps its contents. The terrain scene runs with it on and its
  shot lands on a skipped frame.
- **Depth pre-pass.** `world.depth_prepass` draws the queued models' depth first (the lit program with
  colour writes off, blended materials skipped), then the lit pass on less-or-equal. The figure scene runs
  with it on.
- **Fourth parity scene.** `--terrain-frame` puts the shapes on rolling ground in three layers, with cliff
  rock, the detail normal and parallax on. About 70 pixels over 2/255, each one alone on an edge, so this scene
  allows 128 where the others allow 64; validation clean.

**Descriptor sets.** A draw's block, texture and storage sets are reused within a frame when they would hold
what an earlier draw's held (a terrain's chunks, one material's primitives, a caster across cascades); only
the per-draw VeDraw set is always new. In the parity scenes that serves 40 to 50 % of the sets from the
cache. `vk3d_descriptors_invalidate` drops the cache when a view or buffer is destroyed.

- **GPU instance culling and indirect draws.** `vk3d_cull.odin`: `vk3d_cull_begin`, `_add`, `_run` and
  `vk3d_pbr_draw_culled`, or `world.gpu_cull` for the world's instanced draws. GL's two compute programs cull
  the frame's instances against the view frustum into per-frame buffers, and the lit passes draw each
  primitive with `vkCmdDrawIndexedIndirect`. Counts come back without a stall, two frames late
  (`world.cull.stats`). The scenes with shapes give it twelve posts, five of them behind the camera: both
  backends draw seven. Not ported: the Hi-Z occlusion test (the pyramid needs storage images, M4) and the
  meshlet stage.

- **Per-pass draw queue.** A queued model keeps the LOD it had when queued, so one model can be drawn at
  several. `vk3d_world_prepare` fits the cascades and picks the shadowed lights ahead of the frame;
  `vk3d_world_draw_main` and `vk3d_world_draw_caster` then queue what the camera sees and what each
  cascade or cube face sees, culled by the caller.
- **The game's own frame.** `templar_valley --scene-frame NAME PATH --backend gl|vk` draws a look shot of the
  real valley (terrain, about a thousand trees, houses, five thousand grass tufts, the knight) with post
  off; `make vk-scenes` runs the three acceptance scenes on both backends and compares them.

### Acceptance scenes: where they stand

1280x720, post off, Vulkan validation clean. Pixels more than 2/255 apart:

| Scene | Pixels over 2/255 | Share |
|---|---|---|
| `village-close` | 2211 | 0.24 % |
| `forest-floor` | 1930 | 0.21 % |
| `knight-close` | 881 | 0.10 % |

The first acceptance bar (every pixel within 2/255) is not met, and the measurements below say it cannot
be met from the engine's side on this driver pair (radeonsi and radv, Mesa 26.3). The check that replaced
it is at the end of this section; all three scenes pass it.

**Where the rest comes from** (`forest-floor`, 2026-12-23):

| Test, both backends | Pixels over 2/255 |
|---|---|
| as shipped | 1869 |
| grass casts no shadow | 947 |
| no grass at all | 507 |
| each backend against itself, run twice | 0 |

The grass is plain geometry about one shadow-map texel wide. Reading back the first sun cascade from both
backends: 618 of 4,194,304 texels hold a different surface, all on blade and leaf edges, about as many
nearer on one backend as on the other. The cause is the rasteriser, not the shaders:

- a caster vertex shader with every product and sum written out and `precise` leaves it at 593;
- wind off 637, OpenGL on 32-bit float depth unchanged, exact noise hashes unchanged;
- an 8192 shadow map keeps the same rate per edge texel (3215 of 67 million);
- shifting the Vulkan viewport by 0.002 px in x doubles the count (1199 to 1384), 0.004 px quadruples it.

So the two drivers already disagree by the equivalent of about 1/500 of a pixel in where they snap
vertices, and thin geometry turns that into flipped texels. Twelve feature switches (texture compression,
anisotropy, parallax, pre-pass, LOD, IBL, atmosphere, sky visibility, bounce, probes, point shadows)
each leave the count within 50 of 1855.

**The acceptance check, as agreed 2026-12-23** (`make vk-scenes`): per scene, at most 0.3 % of the frame
(2765 pixels at 1280x720) over 2/255 against OpenGL; the Vulkan frame identical, pixel for pixel, when
rendered twice; validation clean. The four small parity scenes (`make vk-parity`, 0 to 70 pixels) stay
the tight guard against a real regression hiding under that ceiling.

The
chapel is off on both backends (it needs a generated file). The far trees are baked impostors (`vk3d_impostor_bake`; the scenes pass
`--tree-impostors` so the stand-in trees get one, as the scanned trees always do): the two backends'
atlases differ in a few dozen edge texels of 786,432 per tree. Beyond them the trees are hemi-octahedral
impostors (`vk3d_octimp.odin`: `vk3d_octimp_bake`, `vk3d_world_draw_octimp`; the scenes pass
`--oct-impostors`). Authored detail maps
are on (`vk3d_pbr_detail_maps_init`), and so are projected decals (`vk3d_decals.odin`:
`vk3d_world_decals_submit`; draws queued with `after_decals` come after them, as the characters do on
OpenGL).

One change reached the OpenGL look: the shader's noise hash (`env_hash2`) is now `precise` on GL 4.3+ and
Vulkan. The two shader compilers contracted its dot product differently, which moved the weathering moss
by up to its finest octave (6,400 pixels in `village-close`). The GL 3.3 fallback keeps the old form.

**The streamed world** (`vk3d_stream.odin`, the counterpart of `gl3d_world.odin`): one grid terrain
(`vk3d_terrain_init_grid`) draws every cell with the cell's own height and splat images
(`vk3d_world_draw_terrain_cell`); props go through the PBR path, near and as baked impostors, per pass
(`vk3d_stream_sync`, `vk3d_stream_queue`). `world_lab --stream-frame FILE.ppm --backend gl|vk` draws it on
either backend and `make vk-parity` compares the two: 63 of 921,600 pixels over 2/255.

**Left for M4.** Hi-Z occlusion and meshlets in the GPU cull (both done, see M4 below).

## M3 so far

`vk3d_post.odin` runs GL's passes in GL's order with GL's shaders: auto exposure, bloom (the level chain, or the
threshold bloom when `bloom_mix` is 0), SSAO; contact shadows and FXAA are in the composite. A frame that must
meter at once (the first, or after `vk3d_world_exposure_reset`) submits what it has recorded and waits, like GL's
synchronous read; the others read the metering of the frame that last used their slot. `make vk-parity` compares
the mesh, figure and ground frames with every pass on (`--frame-post`), at most 192 pixels over 2/255.

Film grain works but is left out of the comparison: its `fract(sin(x) * 43758)` hash turns last-bit differences
between the two shader compilers into different noise with the same mean.

`vk3d_taa.odin` is GL's TAA resolve and motion vector pass: the queued models' and foliage's motion is drawn over
the finished scene against its depth, then the scene is resolved against the last frame's image, and exposure,
bloom and the composite read that. The jitter's phase moves on every frame, also when one could not be resolved.
`make vk-parity` compares the four frames with the camera, the shapes, the figure's animation and the posts' sway
all moving (`--frame-taa`), at most 256 pixels over 2/255.

`vk3d_cine.odin` is GL's cinematic pass between the TAA resolve and the exposure; flare and chromatic aberration are
in the composite. `make vk-parity` compares the four moving frames with TAA, every post pass and the cinematic pass on
together (`--frame-cine`), at most 128 pixels over 2/255.

`vk3d_upscale.odin` renders the world at a fraction of the output size and brings it up as GL does: Lanczos-2 and
RCAS after the composite, or with TAA and `temporal` a resolve at the output size, with the composite at that size
too. `make vk-parity` compares both modes from two thirds of the size, at most 256 pixels over 2/255, with the
sharpening nearly off: at full strength RCAS multiplies one-step rounding differences between the backends by up to
four (2,000 to 8,000 pixels over 2/255, the largest 4/255 to 41/255 depending on the frame).

`make vk-scenes` compares the three valley scenes twice: with post off, at the agreed limit of 2,765 pixels over
2/255, and with TAA, auto exposure, bloom, SSAO and contact shadows on (`--scene-post`). With them on, 3,293 to 7,716
pixels are over 2/255, so that run has a limit of its own, 9,216 (1%). That limit was agreed on 2026-12-24.
The extra pixels are the edge pixels the backends already disagree on in each jittered frame (1,930 in forest-floor
with post off), spread by TAA over their neighbours and brightened by the exposure: 4,491 with TAA alone, none of
them more than 64/255.

Two things the comparison has to line up. Both backends start their TAA history at the fifth frame, because
Vulkan's first frames are incomplete while its ring grows. And GL composites offscreen: into the window it
gets the other row of each 2x2 block in `dFdx` and `dFdy`, which moves 18,496 pixels of knight-close between GL and GL.

## Risks

- **Two backends drift.** Mitigation: one GLSL source through the port pass, `make vk-port-check` in the gate
  once M1 lands, and parity shots per milestone.
- **Hidden GL state.** gl3d relies on GL defaults (blend, depth func, sampler state on textures). Mitigation:
  each pass declares its pipeline state explicitly when ported; the parity shots catch misses.
- **Uniform churn.** gl3d sets uniforms per draw; a naive port means one descriptor write per draw. Mitigation:
  VeDraw in a ring buffer with dynamic offsets, then bindless materials (a material index in push constants).
- **Driver variance.** RADV is the only target hardware here. Mitigation: lavapipe in CI for validation and
  correctness (slow but deterministic); test on another vendor before Vulkan becomes the default.
- **Clip-space changes** touch every depth reconstruction (SSAO, SSR, froxels, TAA). Mitigation: one helper,
  covered by a CPU test like the Hi-Z trace test.

## Testing

- Unit tests (`make test`): port rules, catalog coverage, the caps verdict, and from M1 (`test_vk3d_core.odin`)
  sampler keys, ring arithmetic, the layout table, cache keys, SPIR-V binding listing, VeDraw member offsets and
  pipeline state keys. Next: the listed bindings of every catalog program against the layout the host builds.
- `make vk-port-check`: every catalog stage compiles with glslc for Vulkan 1.3.
- `./vkport --caps`: device verdict, headless.
- Validation layers (`VK_LAYER_KHRONOS_validation`) with zero messages as a gate item: `VE_VK_VALIDATION=1`
  on the void3d Vulkan run and on `make vk-parity`.
- GL vs Vulkan shot diffs with `tools/vk-parity.py` (max 2/255); `make vk-parity` is the M1 one.
- Still to set up: lavapipe runs of the fixtures.

## M4 so far

`vk3d_hiz.odin` builds GL's depth pyramid with its two compute programs after the scene is drawn, one image view per
level, and the next frame's instance cull tests against it (`world.gpu_cull` and `world.hiz.enabled`). Storage images
are bound with `vk3d_program_image` and must be in `.GENERAL`; the rg32f format needs the device feature
`shaderStorageImageExtendedFormats`, which the caps check now requires. `make vk-scenes` runs the three scenes with
`--gpu-cull` on both backends: the kept instances must be equal in number and the picture must not change by a pixel.

Meshlets: `vk3d_model_build_meshlets` (or `vk3d_model_attach_cluster_lod`) puts GL's records on the model, and with
`world.cull.meshlets` set the cull's second stage tests each visible instance's meshlets and writes one command per run
of visible ones; a primitive is one `vkCmdDrawIndexedIndirectCount`. `make vk-scenes` runs the scenes with
`--gpu-meshlets`: as many draws as on GL, and at most 32 pixels changed from the unculled picture (the meshlet order
decides which of two surfaces at one depth wins; the culling itself changes none, checked by drawing every meshlet).
Not tested: choosing between cluster-LOD levels, as the props in this repository give DAGs of one level.

Froxel fog: `vk3d_froxel.odin` runs GL's inject, integrate and apply programs after the lit scene and before the TAA
resolve, when the look has `vol_density` and the cascades are on. The inject program gets the frame's shadow maps and
light clusters with the lit programs. `make vk-parity` compares the shapes in fog with and without TAA (`--frame-fog`,
at most 256 pixels over 2/255), and the valley scenes with every pass on now have the look's fog.

Clouds: `vk3d_clouds.odin` marches GL's clouds at half size with their history, lays them over the sky pixels before the
fog, and binds the weather map so the lit programs get the cloud shadows. `make vk-parity` compares the sky and the
ground scene under clouds with and without TAA (`--frame-clouds`, at most 256 pixels over 2/255), and the valley scenes
with every pass on have the look's clouds.

Reflections and GI: `vk3d_ssgi.odin` binds last frame's TAA resolve and the depth pyramid for env_ssr, and runs GL's
GI trace and blur before the lit pass. `make vk-parity` compares the wet shapes at epic quality (`--frame-ssr`, at most
1536 pixels over 2/255) and `make vk-scenes` the valley scenes at epic quality under the 1% limit. The GI limit is wide
because its rays flip between hit and miss: moving the camera 0.05 mm changes 773 pixels on GL against itself, and 28
with GI off.

Speed against GL (`make bench-valley`, 1280x720, ms a frame, 2026-12-24; "culling" is `--gpu-meshlets`):

| Scene | post off, GL | Vulkan | epic, GL | Vulkan | epic with culling, GL | Vulkan |
|---|---|---|---|---|---|---|
| village-close | 1.75 | 1.59 | 2.93 | 2.63 | 2.82 | 2.64 |
| forest-floor | 1.78 | 1.62 | 2.83 | 2.64 | 2.76 | 2.66 |
| knight-close | 1.99 | 1.78 | 3.03 | 2.81 | 2.99 | 2.81 |

That meets M4's "at or below GL". Two things made the difference, neither changing a pixel:

- Static geometry in video memory (`vk3d_static_buffer`). It was in system memory, read over the bus every frame.
- After the depth pre-pass, the lit pass no longer writes the depth that is already there (`VK3D_Pbr.depth_in`). A shader
  that can `discard` and writes depth is tested late, so hidden pixels were shaded. GL still writes it.

`--gpu-time` with `--scene-bench` prints the GPU time of each pass (`vk3d_gputime.odin`). Tried and dropped, because they
gained under 1%: solid shadow casters without a fragment stage, and solid casters before alpha-tested ones.

Left out for now: the async compute queue (2026-12-24; M4 is closed without it). GI, fog and Hi-Z together take 0.16 to 0.18 ms of a 2.7 to 3.0 ms frame, and fog has
to wait for the scene's depth and be done before TAA, so little of that could overlap graphics work. To take it up again: a second
queue from the compute-only family, a timeline semaphore each way, and queue ownership transfers for the images it writes.

## M5: ray queries

Optional: without `VK_KHR_ray_query`, `VK_KHR_acceleration_structure` and `bufferDeviceAddress`, `Renderer.ray_query` is
false and nothing changes. `World.rt.on` builds the scene each frame (`vk3d_rt.odin`): one structure per mesh primitive,
once, and one over the frame's queued models, those queued only for shadows included. Shaders get its address as a `uvec2` (`u_tlas`), so
it needs no descriptor; a source that says `#version 460` keeps it, which ray queries need.

Instance masks: 1 solid, 2 alpha-tested, 4 wind-blown but not alpha-tested (at rest), 8 terrain at its finest LOD, 16 skinned or morphed.
Posed meshes get their own vertices (`RT_SKIN_COMP`, the vertex shader's pose) and a structure refitted every frame.
Missing: blended materials, impostors and streamed terrain cells.

`make vk-scenes` runs `--rt-check`: a ray per pixel through the solid, terrain and posed masks against the depth that was drawn.
At most 1% may stop short of it or where nothing was drawn (0.02 to 0.36% on 2026-12-24).

**Sun shadows** (`Renderer.rt_shadows`, set before the world and its terrains are made; `--rt-shadows` in templar_valley).
Solid, terrain and posed casters are traced from the shaded point; the cascades then draw only leaves, plants, blended
materials and streamed cells, and end at the same distance. With PCSS on: two rays over the sun's disc, two more where
they disagree. God rays trace one ray per froxel. Off, the shaders are the same as before.
Cost at 1280x720, epic, on an RX 9070 XT (2026-12-24, other work running): about 1.4 ms a frame more than the maps alone,
0.6 of it building the structures and 1.1 in the lit pass, less what the cascades save. The gain is detail (roof tiles,
stonework, contact under feet), not speed. Leaves keep the maps because a cut-out needs its texture at every hit.

**Reflections** (`Renderer.rt_reflections`, set likewise; `--rt-reflections`, with `--wet` for puddles). Where the
screen-space reflection finds nothing, a smooth surface (roughness up to 0.3, the same limit) traces one ray. A hit the
last frame also saw takes its colour from there. Any other is lit by the sun (with a shadow ray) and the sky, in the
average colour of the texels its mesh uses; terrain takes the average of its layers and faces up. A miss keeps the probes
and the sky. Cut-out leaves are not reflected unless they are on screen; the lamps do not light a traced hit.
Cost, wet, 1280x720 epic, same card (2026-12-24, other work running; from the passes' GPU times): about 1.8 ms on knight-close, 0.6 of it
the structures; with traced shadows as well, about 2.1 ms. Without the flag nothing is traced.

**Bounce light** (`World.ddgi.on`, at any time; `--rt-gi`; `vk3d_ddgi.odin`). 32 x 8 x 32 probes, 2 m apart, follow the
camera in whole cells. Half of them trace 64 rays each frame, the rest the next one, and blend the result into what they
had (6% new once settled). One GPU thread traces one ray: with a thread per probe the same pass took 2.7 to 3.3 ms, not 0.43.
The texture is the probe grid's, so the lit shaders read it as they read a baked one; it replaces the screen-space
bounce and a grid that was set by hand. Hits are lit by the sun, their own emission and last frame's probes. Lamps do
not light the hits; cut-out leaves and skinned meshes are not seen. Beyond the grid (32 m) the sky ambient fades back in.
`--rt-gi-check` compares it with the CPU tracer (`r3d_probegrid_bake`) in a small room, after the grid has moved:
at most 0.9% apart on average and 1.7% per point in any colour (2026-12-24); `make vk-scenes` fails above 5% and 10%.
Cost: 0.43 ms, and 0.57 for the structures, which all three effects share (knight-close, 1706x960).

**Budget.** The aim was 4 ms for traced bounce light and reflections at 960p. Measured on knight-close, wet, epic, at
1706x960 on an RX 9070 XT (2026-12-24, whole frame): 4.8 ms with neither, 7.5 with both, so 2.7 ms with the
structures; 8.35 ms with traced shadows too. Other programs used the GPU on and off, so the "neither" figure comes from
the quiet runs of the same hour. Off, each costs nothing.

Posed structures are refitted and built anew every 60 uses, all in one batch: 0.5 ms for 26 of them (94,000 triangles),
against 8.8 when they were rebuilt one by one every frame.

Facing: Vulkan's front is clockwise in a left-handed space, which is GL's counter-clockwise, so nothing is flipped but
mirrored instances.

Left out for now: mesh shaders for the meshlet path (2026-12-24; M5 is closed without them). Measured on the valley
scenes, epic, RX 9070 XT, lowest of several runs on a shared GPU:

- Scene pass: at 64x36, where next to no pixel is shaded, it takes 0.22 to 0.33 ms with `--gpu-meshlets`, against 1.7 to
  2.0 ms at 1280x720. Mesh shaders could save part of that at most.
- Cascades: 1.62 ms (forest-floor) and 1.05 ms (knight-close) at full size, 0.32 and 0.19 with 128-pixel maps. About four
  fifths is filling the maps, which mesh shaders do not change.

They would need a second version of every lit, depth and shadow vertex stage. Worth taking up when a scene spends its
time on triangles: the caps check already reports `mesh_shader`, and the records in `vk3d_meshlets.odin` hold the bounds,
cones and index ranges a task shader needs.
