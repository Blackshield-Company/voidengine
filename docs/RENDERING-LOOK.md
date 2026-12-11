# Rendering look spec (3D, OpenGL 3.3 path)

Owner direction: as realistic as the engine can make it, with its own look: a dark medieval Templar atmosphere.
Cold steel highlights, deep blacks with lifted blue shadows, a restrained crimson and bone accent palette, low sun,
light through mist. Brand colours (sRGB): steel `#8F959C`, blood `#C1121F`, bone `#D8D3C8`, black `#101014`
(`R3D_TEMPLAR_*` in `src/core/look3d.odin`, `r3d_srgb_hex_to_linear` converts them).

## Pipeline (per frame)

| Stage | Where | What it does |
|---|---|---|
| Cascaded sun shadows | `csm3d.odin`, `gl3d_env.odin` `env_shadow` | 3 cascades, texel-snapped (stable), normal-offset + bias, PCF (spacing per quality tier), blend band between cascades |
| Sky | `gl3d_env.odin` `env_sky` | analytic gradient sky, Henyey-Greenstein Mie glow around the sun, sun disc |
| Direct light | `gl3d_env.odin` `env_light` | GGX / Smith / Schlick sun, energy-conserving diffuse |
| Ambient (IBL) | `env_light` | hemisphere irradiance from the sky colours; split-sum specular against the analytic sky as the probe (roughness prefilter by fading to irradiance, ground bounce below the horizon, Karis analytic env BRDF, specular occlusion from AO) |
| HDRI probe | `gl3d_ibl.odin`, `r3d_hdr.odin`, `env_light` | `gl3d_env_load_hdri(r, env, path, sun_dir)`: Radiance .hdr loader (flat + RLE), sun disc clamped at 24x the image median (the analytic sun already lights), yaw so the HDRI's sun sits at the look's sun azimuth, SH9 irradiance on the CPU, GGX-prefiltered cube (128^2, 6 mips, 96 importance samples with pdf-based source mips, rendered at load). `env_light` blends its diffuse and specular with the analytic probe by `R3D_Env_Settings.ibl_blend` (looks: 0.75), levelled so the upward irradiance matches the look's sky ambient (the look keeps the level; the HDRI brings direction, colour variation, ground bounce and real reflections). With the probe bound: multiple-scattering GGX energy compensation (Fdez-Aguera) and an albedo clamp to 0.02-0.9. The visible sky stays analytic; a live sun-azimuth edit does not re-yaw the probe. templar_valley: Poly Haven `spruit_sunrise` 1k (CC0, Greg Zaal; fetch_assets.py), `--no-ibl` for A/B |
| Point and spot lights (clustered) | `gl3d_lights.odin`, `env_cluster_lights` | roadmap Phase 2a. Needs `EngineConfig.gl_prefer_46` (a 4.6 core context, 3.3 fallback; every `#version 330 core` shader is then compiled as GLSL 430 with `VE_GL43`). 16x9x24 clusters, exponential depth slices to 300 m; a 64-thread compute pass tests each light's sphere against each cluster's view-space box and stores up to 31 indices per cluster (SSBOs at bindings 3/4); `env_light` shades the fragment's cluster with the sun's GGX, Karis windowed inverse-square falloff and smooth spot cones. `gl3d_env_light_add(env, R3D_Point_Light)` per frame, up to 1024. No per-light shadows yet (Phase 2c). templar_valley: two torches per building (2,110), the 256 nearest within 160 m lit in `templar_night` with a two-sine flicker; `--gl33` turns the 4.3 paths off, `--bench-lights N` stresses. Cost at 1440p high: 64 lights +0.50 ms, 256 lights +1.82 ms |
| Hero light shadows | `gl3d_lights.odin` (`gl3d_env_point_shadows_pick`, `gl3d_env_point_shadow_face`, `env_point_shadow`) | roadmap Phase 2c: the 4 nearest `cast_shadows` lights get a cube in a depth cube-map array (512^2 per face); the game draws casters per face with `gl3d_pbr_shadow_begin_vp`; the clustered shading compares the major-axis depth with 4 hardware-PCF taps and a normal offset. templar_valley: props within the radius, frustum-culled per face, one LOD coarser than the camera's, plus the horse and rider; stops the light leaking through walls. 1440p night ride: 10.05 -> 10.08 ms; `--no-point-shadows` for A/B |
| Fog / atmosphere | `env_apply_fog` | exponential height fog with aerial perspective, sun-coloured in-scatter toward the sun (the "light through mist" glow) |
| God rays | `env_volumetric` | single scattering of the sun in the mist along the view ray, shadowed through the cascades: 8 jittered single-tap steps over the first 150 m, HG phase (g 0.55) + isotropic, density from `vol_density`; on from medium |
| Froxel fog | `gl3d_froxel.odin` (`gl3d_froxel_pass`, `r3d_froxel_slice_depth`) | roadmap Phase 3a, GL 4.3+ (`gl_prefer_46`): replaces the god-ray march. A 160x90x64 froxel grid (exponential slices 0.5-150 m) is injected by compute with the mist density, the cascade-shadowed sun (HG g 0.55) and the clustered point/spot lights (weight `vol_light`, so torches light the night mist), then integrated front to back (energy-conserving slab integral) and added per pixel up to its depth with IGN-dithered slice lookup. Falls back to the quarter-res march on GL 3.3. Also fixed: the motion pass's previous-joint block shared UBO binding 2 with Env, which fed the volumetric pass garbage after skinned draws (black blotches at night). 1440p ride high 10.23 -> 10.33 ms, medium 8.08 -> 8.04, night 10.08 -> 10.15 |
| Physical sky | `gl3d_atmo.odin` (`gl3d_atmo_update`, `env_atmo_sky`, `r3d_atmo_transmittance`) | roadmap Phase 3b, after Hillaire 2020: Earth-like Rayleigh, Mie and ozone layers; transmittance (256x64) and multiscatter (32x32) LUTs built once, the sky-view LUT (192x108, horizon-packed latitude) re-rendered per frame for the camera altitude and sun. Fragment passes, so GL 3.3 gets it too. `env_sky` blends the art gradient towards it with `atmo_blend` (`atmo_intensity` maps radiance per unit solar illuminance to scene units); the height fog takes its colour from `env_sky`, so the haze follows. clear_day 1.0, templar_dusk 0.7 (warm art haze kept), templar_night 0. 1440p ride high +0.16-0.2 ms; `--no-atmo` for A/B |
| Volumetric clouds | `gl3d_clouds.odin` (`gl3d_clouds_pass`, `env_cloud_shadow`, `r3d_cloud_noise_texel`) | roadmap Phase 3c: tileable 64^3 Perlin-Worley / Worley noise and a 256^2 weather map built once on the CPU; a 48-step march through the cloud slab at half width x half height with a 6-step sun march (three-octave multiple-scattering Beer, powder), dual-lobe HG, sky ambient from `env_sky`, per-frame jitter and direction-reprojected temporal accumulation; composited over sky pixels. `env_shadow` multiplies the cascades by the cloud transmittance along the sun ray, so the ground darkens under clouds. `cloud_coverage` (0 = off), `cloud_density`, `cloud_base`, `cloud_thickness`, `cloud_wind`, `cloud_shadow`, `cloud_sun`; off on low and at night. clear_day 0.5 / shadow 0.55, templar_dusk 0.4 / 0.35. 1440p +0.13-0.18 ms; `--no-clouds` for A/B |
| Screen-space reflections | `gl3d_env.odin` (`env_ssr`), TAA resolve alpha | roadmap Phase 4a, forward: the lit shaders trace last frame's TAA resolve (rgb HDR, alpha = linear view depth written by the TAA pass) through last frame's view-proj: 18 geometric steps with distance-scaled thickness, 4 binary refinements, edge and roughness fades; only for roughness < 0.3 and where Fresnel x (1 - roughness) >= 0.055, so head-on dielectrics never trace. Missed rays keep the IBL/sky reflection. `R3D_Env_Settings.ssr` (high quality with TAA only); on in templar_rain. Rain look 1440p ride +1.1 ms, on foot +0.46 ms; `--no-ssr` for A/B. Hi-Z tracing and local reflection probes deferred |
| Wet surfaces | `gl3d_env.odin` (`env_light`, `wetness`, `puddles`) | roadmap Phase 4a: porous surfaces darken (albedo x0.6) and halve their roughness; flat ground (geometric normal) collects value-noise puddles that are mirror-smooth, flat-normal and non-metal, so they reflect the sky (IBL) and the scene (SSR). `templar_rain` look: overcast (cloud coverage 0.88), soft high sun, grey sky, mist, wetness 0.85; `wet-stone` shot |
| Screen-space GI (epic) | `gl3d_ssgi.odin` (`gl3d_ssgi_update`, `env_gi`), `R3D_Quality.Epic` | roadmap Phase 4b: before the lit passes, a quarter-res pass over last frame's TAA resolve rebuilds position and normal from the stored view depth, traces 6 rotated cosine rays (10 growing steps) through last frame's view-proj and keeps the mean hit radiance plus its depth; a 9-tap depth-aware blur follows. `env_light` reprojects into last frame, rejects disocclusions by depth and adds kd x albedo x bounce; feeding on the lit image gives more bounces over frames. `gi` setting (looks: 1.5). New `epic` tier = high + SSGI, because on high it broke the 5 % rule (+0.7 ms at quarter res, +1.8 ms at half res). Subtle outdoors (ground-to-wall bounce under eaves and trunks, 2-4 % of pixels visibly lifted). 1440p ride: high 10.72, epic 11.42 ms; `--no-gi` for A/B. DDGI probe volumes deferred |
| Cinematic post | `gl3d_cine.odin` (`gl3d_set_cinematic`, `R3D_Cinematic`, `r3d_coc_mm`) | roadmap Phase 5a, off in gameplay (zero cost): physical thin-lens depth of field (focal length from the fov on a 24 mm sensor or `focal_mm`, `f_stop`, `focus_distance`) as half-res CoC + 48-tap golden-spiral scatter-as-gather bokeh + full-res blend (AO and contact shadows fade where blurred); per-pixel motion blur along object motion vectors or camera reprojection (`shutter`, 12 taps, 40 px cap); lens flare ghosts and halo from the bloom chain and radial chromatic aberration in the composite. templar_valley `--cinematic` (50 mm f/1.4 focused on the rider, 180-degree shutter) and the `knight-bokeh` shot. 1440p ride high +0.35 ms with everything on |
| Upscaling | `gl3d_upscale.odin` (`gl3d_set_upscale`, `gl3d_read_output`, `R3D_UPSCALE_*`) | roadmap Phase 5b, FSR 1 style (spatial, after TAA has gathered the jittered detail): the frame renders and composites at the internal size (`gl3d_resize`), then a Lanczos-2 4x4 upsample clamped to the nearest 2x2 (no ringing) and RCAS sharpening with noise detection write the output size. templar_valley `--upscale quality|balanced|performance` or `--render-scale S`; shots read the output. 1440p ride: epic 11.46 -> 9.06 ms (quality, -21 %), -> 8.19 (performance, -29 %); high 10.70 -> 8.90. Less than the 30 % hoped for: part of the frame is geometry/CPU bound. SSAO and contact shadows are applied after TAA at the internal size, so their edges alias a little more once upscaled. A temporal upscaler (FSR 2 class) is deferred |
| Clearcoat and Charlie sheen | `gl3d_pbr.odin` (`u_coat`, `u_cloth.w`), `R3D_Material.clearcoat`, `clearcoat_roughness`, `sheen_roughness`, `r3d_charlie_d` | roadmap Phase 7a: a clear dielectric layer (GGX, Kelemen visibility, Fresnel 0.04) on the geometric normal for the sun and the sky/IBL probe, taking its Fresnel share from the base (lacquer, polish, a groomed coat); cloth sheen is now the Charlie distribution with Neubelt visibility (normalised, tested) plus a grazing ambient term, replacing the heuristic. templar_valley: the horse coat (clearcoat 0.35 / 0.32), mane sheen roughness 0.35. Anisotropy, POM, separable SSS and decals are deferred (they need height data or a G-buffer the forward path lacks) |
| Ground parallax occlusion | `gl3d_terrain.odin` (`GL3D_Terrain.pom_depth`, `pom_distance`, `u_pom`) | roadmap Phase 7b: the dominant splat layer's height (albedo alpha, from the Poly Haven displacement maps) is marched along the view ray in world xz (8-24 steps by view angle, linear refinement, gradients from the unshifted uv); the offset shifts every layer, so trail stones and roots occlude each other up close; fades out by 25 m. templar_valley: 6 cm on high and epic, `--no-pom` for A/B. 1440p ride high +0.06 ms, on foot +0.06 ms |
| Projected decals | `gl3d_decals.odin` (`R3D_Decal`, `R3D_Decal_Kind`, `gl3d_decals_submit`, `gl3d_decals_flush`, `r3d_decal_to_local`) | roadmap Phase 7c: oriented boxes drawn after the world (back faces, no depth test); each pixel rebuilds its world position from the depth buffer, and inside the box a procedural fbm mask (no textures) multiplies the lit colour by the kind's tint: mud, moss, rising damp, soot, blood. Wall kinds rise from the bottom of the box with a ragged edge. Multiplicative only (the forward path has no G-buffer), so decals darken and cannot change specular. templar_valley: damp or moss along every building wall base and mud outside the doors, the ones within 110 m drawn before the characters; off on low, `--no-decals` for A/B. 1440p ride high +0.0 ms (within noise) |
| Weathering layers | `gl3d_pbr.odin` (`u_weather`, `v_origin_y`), `R3D_Material.weathering`, `weather_base` | roadmap Phase 7g: procedural blend layers in world space on static meshes, with no vertex paint or extra textures. Moss grows in small clumps on sky-facing faces (roofs, ledges, sills): dark, rough, non-metal. Splash dirt and damp rise up to about 1.5 m from the ground contact on walls, with a noisy edge. templar_valley: every house on medium and up; `--no-weather` for A/B. 1440p ride high 10.80 -> 10.87, foot high 8.89 -> 8.92 ms |
| Anisotropic specular | `gl3d_env.odin` (`g_aniso`, `env_D_ggx_aniso`), `gl3d_pbr.odin` (`u_aniso`), `R3D_Material.anisotropy`, `r3d_ggx_aniso_d` | roadmap Phase 7d: Burley's anisotropic GGX for the sun lobe (alphas a(1+k), a(1-k) along the uv tangent and bitangent; normalised, tested) and a bent reflection normal for the sky/IBL and SSR (Revie, as in Filament), so brushed metal and hair streak instead of showing a round highlight. Meshes without a tangent brush around the vertical. templar_valley: the helm (0.6) and the mane (0.7); `--no-aniso` for A/B. 1440p ride high 10.79, foot high 8.88 ms (no change) |
| Skin scattering | `gl3d_pbr.odin` (cloth block, `R3D_Material.subsurface`) | roadmap Phase 7e: a forward stand-in for separable SSS (the forward path has no diffuse buffer to blur). Light wraps further in red than in green and blue (wrap x {1, 0.45, 0.3}), and further where screen-space curvature is high (nose, ears, lips); thin back-lit parts transmit red light. It replaces the single warm wrap on materials with `subsurface` > 0. templar_valley: the rider's skin. 1440p ride high 10.77, foot high 8.88 ms (no change; budget 0.6 ms). A screen-space separable blur is deferred to a deferred or visibility-buffer path |
| Impostor normal atlas | `gl3d_impostor.odin` (`gl3d_impostor_bake`) | roadmap Phase 8a: the impostor bake renders a second target (MRT) with each view's foliage normals in the quad's frame (right, up, toward the camera; leaf cards flipped to the side the camera sees). It becomes the impostor's normal map, and the quad normals face their view with a slight outward lean. Far trees now light from their real crown shape (sunlit top and side, shaded underside) instead of one rounded card. The octahedral path adds its own depth atlas in Phase 8d. 1440p ride high 10.80, medium 8.49, foot high 8.89 ms (no change) |
| Grass interaction | `gl3d_pbr.odin` (`wind_offset`, `u_push`, `GL3D_Pbr.push`, `r3d_plant_push`) | roadmap Phase 8b: up to two bodies (centre, radius) push short wind plants (full bend below 1.5 m) aside in the vertex stage. The plant's root decides the push, so a tuft leans as a whole, up to about 45 degrees, flattening a little, falling off with the square of the distance. It also applies in the shadow pass, so the shadows match. templar_valley: the horse (1.6 m) and the rider (0.7 m); `--no-push` for A/B; `grass-push` shot. 1440p ride high 10.88, foot high 8.91 ms (no change) |
| Octahedral impostors | `gl3d_octimp.odin` (`GL3D_Octimp`, `gl3d_octimp_bake`, `gl3d_octimp_draw`, `r3d_hemioct_encode`/`decode`, `r3d_octimp_basis`, `r3d_octimp_frame_projection`) | roadmap Phases 8c/8d: the far tree level is baked from 8 x 8 directions over the upper hemisphere (hemi-octahedral layout; albedo, object-space normal/AO and R8 orthographic-depth atlases, 160 texels per view). It draws as one camera-facing quad per instance. Each vertex is projected into the four surrounding frames' virtual planes; the fragment stage offsets each frame along its view ray by its dilated edge depth before blending albedo and normals, reducing doubled branches at in-between views. Lighting uses the outdoor model at the crown's near surface. The depth pre-pass skips it; shadows keep the crossed-quad casters. templar_valley: default on epic, `--oct-impostors` on any tier. Phase 8c: 1440p ride epic 11.64 -> 11.92 ms; Phase 8d depth/parallax: high 11.17 -> 11.18, epic 11.88 -> 11.92, foot high 8.93 -> 8.89 ms |
| Hi-Z depth pyramid | `gl3d_hiz.odin` (`GL3D_Hiz`, `gl3d_hiz_enable`, `gl3d_hiz_read_level`, `r3d_hiz_levels`, `r3d_hiz_project_sphere`, `r3d_hiz_pick_level`, `r3d_hiz_occluded`, `GL3D_HIZ_TEST_GLSL`) | roadmap Phase 8g: opt-in (GL 4.3+). At the end of each frame the scene depth is reduced with compute into an R32F farthest-depth mip chain, half the render size at level 0, 3 x 3 reads per texel so odd sizes stay conservative. The pyramid is kept with that frame's view-projection as the occlusion source for next frame's GPU culling. The sphere test (bounding-box corners, nearest depth, the level where the rectangle covers at most 2 x 2 texels) has a CPU mirror with tests and a GLSL include. templar_valley `--hiz-stats` reports per shot how many drawn props it would cull: 270/710 trees in `village-close`, 12-19 % of buildings in the valley views, almost no trees in open views (sky inside their rectangles). Build cost at 1440p: ride high 10.88 -> 10.92 ms, foot high 8.93 -> 8.96 ms |
| GPU instance culling | `gl3d_cull.odin` (`gl3d_cull_begin`, `gl3d_cull_add`, `gl3d_cull_run`, `gl3d_pbr_draw_culled`, `gl3d_pbr_draw_model_instanced_culled`, `r3d_cull_instance`) | roadmap Phase 8h: opt-in (GL 4.3+; templar_valley `--gpu-cull`). Per frame the instanced static-prop batches (one per model and LOD) are uploaded once; one compute dispatch tests each instance's padded bounding sphere against the frustum and last frame's Hi-Z pyramid and appends survivors to its batch's compacted region, counting them atomically into the batch's DrawElementsIndirect command; a second dispatch copies the count to the batch's other primitives. The depth pre-pass and the colour pass then draw indirect from the same result with no readback. The pyramid is skipped after camera moves over 3 m and for spheres that reach past last frame's screen (`r3d_hiz_on_screen`). Shadow passes keep plain instanced draws. Pixels match the unculled path within run-to-run noise (all but a few pixels at most 1/255; instance order can differ). Culls about 20 % of instances in `village-close` (4780 of 5944 drawn), 6 % in `valley-north-low` and `night-torches`, 0-3 % in open views. Cost-neutral at 1440p (ride high 10.87 -> 10.90 ms, foot 8.99 -> 8.88, ride medium 8.55 -> 8.57): this scene is not vertex bound, so it stays off by default and is the base for meshlet multi-draw-indirect |
| Meshlet packing and visibility | `r3d_meshlet.odin` (`R3D_Meshlet`, `R3D_Meshlet_Mesh`, `r3d_meshlets_build`, `r3d_meshlet_visible`) | roadmap Phase 8e/8f foundation: deterministic Morton-ordered triangles packed to at most 64 source vertices and 124 triangles per meshlet, with a source-vertex remap, local indices, conservative model-space bounding spheres and area-weighted geometric normal cones (negative cutoff disables cone culling). Both model and simple-mesh vertices are accepted; source geometry and current draw paths are unchanged. A conservative CPU reference predicate combines sphere/frustum and backface-cone visibility, keeping cameras inside the sphere and mixed/double-sided geometry visible. GPU frustum/Hi-Z culling and indirect draws are the next Phase 8 steps, so these items have no pixel or frame-time effect |
| Proof-scene flythrough | `examples/templar_valley/flythrough.odin` (`--flythrough DIR`) | roadmap Phase 9: a repeatable capture of the proof scene. The rider trots the spur road west from the meadows, then north past the forest edge toward the village (about 490 m, 6 m/s), under a slowly swinging follow camera. The sim steps at a fixed 30 Hz and every other frame is saved after a 1.5 s warm-up. Wind and animation follow the frame count. `--look` picks dusk, night, rain or clear day. Frames go through ffmpeg to an mp4 outside the repo. The camera can pass through tree crowns (no occluder fade off the on-foot path) |
| Depth pre-pass | `gl3d_pbr_depth_prepass_begin/end`, templar_valley `draw_static_props` | roadmap Phase 2b: the instanced props and grass are drawn once depth-only with the lit program itself (`u_depth_only`: alpha test then return, colour writes masked; same vertex path, so the depth is bit-identical), then the terrain is rejected early under them and the lit props pass with LEQUAL. Blended materials skip it. Medium/high; `--no-prepass` for A/B. 1440p high ride: terrain 3.74 -> 1.46 ms, props 3.04 -> 2.56 ms for a 1.37 ms pre-pass, frame 11.89 -> 10.23 ms. Only visible change: at range, depth ties between grass blade bases and the ground now resolve to the grass (under 1 % of pixels) |
| HDR target | `gl3d.odin` | RGBA16F scene target, depth as a texture |
| SSAO | `GL3D_COMPOSITE_FRAG` `ssao` | simplified Scalable AO on the scene depth: view-space positions, derivative normals, golden-angle spiral (10 / 16 taps), 1.2 m radius, interleaved gradient noise, faded out 35-80 m |
| Auto exposure | `gl3d_post.odin` `gl3d_auto_exposure` | 64x32 log-luminance pass (4 taps per cell) read back through two pixel-pack buffers one frame late (a synchronous read on cuts, `gl3d_taa_reset`, teleports and the first frame, so shots are exposed correctly); CPU histogram of 128 bins over log2 -14..6, centre-weighted, mean of the 50-95 % band; exponential adaptation (3 /s brightening, 1.5 /s darkening: a 4-stop shade-to-sun pan settles in about 1 s); EV100 clamps per look; `r.exposure` becomes the compensation. Physical camera: `gl3d_set_camera_exposure(aperture, shutter, ISO)`; `R3D_PHOTOMETRIC_SCALE` (40 000) maps engine units to cd/m^2 for EV100 |
| Bloom | `gl3d_post.odin` `gl3d_bloom_chain` (looks with `bloom_mix` > 0), else `gl3d.odin` bright + blur | six levels from half resolution down: 13-tap downsample (Karis average on the first level against fireflies), 3x3 tent upsample added level by level, energy conserving (`mix(scene, sum / 6, bloom_mix)`, no threshold), R11G11B10F; on from the medium tier. Looks without `bloom_mix` keep the threshold bloom |
| Terrain cliffs | `gl3d_terrain.odin` (`cliff_layer`, `cliff_slope`) | the rock layer takes over between two slope thresholds (normal.y), sampled triplanar (blend sharpness 4, 0.7x the layer's scale) with Golus' UDN triplanar normals brought back into the terrain tangent frame; one branch, 9 extra array taps only on steep pixels. templar_valley: rock slot, 26-37 deg (the Godot-baked valley rarely goes steeper, so it shows on the ridge banks), `--no-cliffs` for A/B |
| Terrain detail normals | `gl3d_terrain.odin` | the splat layers' own normal maps re-sampled at 4.7x frequency (rotated), UDN-blended on top of the base normal within 6-22 m; strength per tier (`detail_normal`: off / 0.5 / 0.6), 1-4 extra array taps per close pixel |
| Prop detail normals | `gl3d_pbr.odin` | static outdoor meshes (stone, bark, leaves, crates; skinned characters excluded via `u_skinned`): tangential part of a two-octave analytic 3D value-noise gradient (7 and 19 /m, world space, no texture fetch) perturbs N within 3-18 m; strength `GL3D_Pbr.detail_normal` (templar_valley: the tier's `detail_normal`) |
| Authored detail maps | `r3d_detail.odin`, `gl3d_pbr.odin` (`u_detail_map`, `gl3d_pbr_detail_maps_init`) | per-material `detail` kind (stone, plaster, wood, bark, roof tiles, straw fibre), `detail_scale` (world repeats per metre) and `detail_strength`: tileable 256^2 patterns generated in code from seeded periodic noise and cells (no image files), one RGBA8 array layer each (RG normal, A height), mipmapped, 8x aniso. Sampled triplanar in world space (kit materials have palette UVs; world Y is V on walls so bark ridges and tile rows stand up), UDN-blended within 6-32 m, height darkens and roughens the low parts. Materials without a kind keep the procedural grain. templar_valley assigns by material name (`r3d_detail_for_name`); `--no-detail-maps` compares. Cost within bench noise |
| Contact shadows | `GL3D_COMPOSITE_FRAG` `contact_shadow` | short screen-space ray (0.6 m, 8 / 12 steps, IGN-jittered) from the view-space surface toward the sun against the scene depth; a hit within 0.35 m thickness darkens the lit pixel (scaled by N.L, softer toward the ray end, faded 25-45 m). Catches feet, hooves, crate and rock contact the cascades are too coarse for |
| TAA (high) | `GL3D_TAA_FRAG`, `gl3d_set_taa` | Halton(2,3) 8-frame sub-pixel jitter on the projection (`R3D_Camera.jitter`, set only on the renderer's copy), reprojection of the previous resolved frame from depth + previous unjittered view-proj (static-world motion), 3x3 YCoCg min/max tightened to mean +- 1.25 sigma, range-compressed HDR blend (current weight 0.1, raised with reprojection distance), history reset on camera jumps > 6 m and on `gl3d_taa_reset`; bloom and the composite read the resolved frame; replaces FXAA |
| Foliage wind | `gl3d_pbr.odin` `wind_offset` (vertex + shadow caster), `r3d_wind_offset` (CPU mirror) | per-material `wind` (m) / `wind_height` (m): world-space bend ~ (height above the instance origin / wind_height)^2 so trunks stay stiff and crowns move, per-instance phase from the origin, two slow sway sines + a position-hashed 7 rad/s flutter at the tips; shadows sway with the meshes. templar_valley: stylised pines 0.16 m @ 9 m, broadleaf 0.20 m @ 8 m; realistic firs 0.10 m @ 6 m, broadleaf 0.06 m @ 3 m (their own metres, impostors included); grass 0.07 m @ 0.6 m; shots use a fixed wind phase |
| Cloth / skin terms | `gl3d_pbr.odin` (`u_cloth`) | per-material `sheen`, `wrap`, `subsurface` on the outdoor path: wrap diffuse past the terminator (shadowed through the cascades, warm-tinted toward (1, 0.45, 0.32) for skin as a stand-in for subsurface scattering) and a grazing (1 - N.V)^4 sheen lit by sun + sky, faded by the fog amount. One extra cascade lookup per pixel on those materials only |
| Rider mantle (cloth sim) | `cloth3d.odin`, templar_valley `cloak.odin` | 11 x 25 verlet grid (structural + shear links, 6 iterations, fixed 1/60 s step, fixed order: bit-identical replays) pinned across the back of the shoulders, pushed out of a torso capsule and, mounted, a horse-rump capsule; teleport snap at 0.75 m; settled 1.5 s before still captures; red cross in COLOR_0; ~480 triangles re-uploaded per frame. Render-only (headless fixtures never build it) |
| Composite | `GL3D_COMPOSITE_FRAG` | FXAA (PC lite, low/medium) -> SSAO -> contact shadows -> bloom -> exposure + tonemap (AgX base / punchy, ACES fit, 1 - exp) -> vignette -> saturation + grade from a 32^3 LUT (`gl3d_grade_lut`, rebuilt when the grade changes, indexed in a 1/2.2 power encoding; the inline grade is the fallback) -> grain -> 2.2 gamma |

## Looks are data

`R3D_Look` (src/core/look3d.odin) carries every artist parameter: sun direction and colour, flat ambient, the full
`R3D_Env_Settings` (sky, Mie, fog, hemisphere ambient, shadow filtering), exposure, tonemap, bloom, vignette,
saturation, grain and the `R3D_Grade`. `gl3d_look_apply(renderer, env, look, quality)` applies it. Games pick by
name (`r3d_look_by_name`); templar_valley takes `--look NAME`.

| Preset | Intent | Key values |
|---|---|---|
| `templar_dusk` (default) | signature | sun 21 deg elevation, amber `(2.35, 1.72, 1.20)`; zenith `(0.04, 0.068, 0.14)`, warm haze horizon; fog density 0.0032, start 22 m, sun in-scatter 0.45, volumetric 0.007/m; Mie 0.35; SSAO 1.0 @ 1.2 m; AgX punchy, auto exposure (key 0.18, compensation 1.45, EV100 7-16, centre 0.6), bloom mix 0.05 (was ACES at a fixed 0.78); saturation 0.94; vignette 0.28; grade lift `(0.004, 0.009, 0.022)` (blue-lifted blacks), shadow tint `(0.90, 0.97, 1.10)`, highlight tint `(1.05, 1.0, 0.93)` (bone), gain `(1.02, 1.0, 0.98)` |
| `templar_night` | torchlight | dusk's grade and fog with a cold high moon `(0.055, 0.07, 0.11)`, a deep blue sky, low ambient; auto exposure key 0.1 with an EV100 floor of 5.5 so night stays night; bloom mix 0.07 |
| `clear_day` | reference | the Godot-matched 55 deg noon sun and sky used for the look test; neutral grade, SSAO off; AgX base, auto exposure (compensation 1.4, EV100 8-17), bloom mix 0.04. `--tonemap aces --fixed-exposure` gives the old curve for A/B |

### Grade model

Display-referred, after the tonemap:

```
t  = smoothstep(0, 1, luma(c) + split_balance)
c *= mix(shadow_tint, highlight_tint, t)        // split toning
c  = gain * (c + lift * (1 - c))                // lift / gain
c  = pow(c, 1 / gamma)                          // per-channel gamma
```

The neutral grade (`r3d_grade_neutral`) is the identity. `r3d_grade_apply` is the CPU mirror of the shader and is
what the tests in `tests/test_look3d.odin` check (identity, blue-lifted blacks, warm whites, cooler shadows than
highlights, low sun).

## Quality tiers

`--quality low | medium | high` (`R3D_Quality`, `r3d_quality_settings`). Looks never encode quality.

| Tier | Cascade map | Shadow filter | Bloom | Grain | AA | SSAO | God rays | Contact shadow steps | Terrain detail normals | Motion vectors | Props (templar_valley) |
|---|---|---|---|---|---|---|---|---|---|---|---|
| low | 1024^2 x3 | hard | off | off | FXAA | off | off | off | off | - | stylised kit, LOD chain |
| medium (default) | 2048^2 x3 | PCF 1.0 texel | on | on | FXAA | 10 taps, half resolution + bilateral upsample | 8 taps | 8 | 0.5 | - | realistic tier when fetched (scans + LOD + impostors), else the kit |
| high | 4096^2 x3 | PCSS (contact-hardening, sun tan 0.014) over PCF 1.5 texel | on | on | TAA + per-object motion vectors | 16 taps, full resolution + bilateral blur | 8 taps | 12 | 0.6 | knight, horse | as medium |

Every tier: far cascade staggered (`R3D_Csm_Stagger`: redrawn on even frames, the drawn matrix kept unless the fit
moved more than 0.02; pixel-identical captures, -0.3 to -0.5 ms on the 1080p benches), screen-size mesh LOD chains for
props (`r3d_lod.odin`, vertex clustering, hysteresis), authored detail maps (`r3d_detail.odin`), foliage wind, and
screen-door occlusion fades (`GL3D_Pbr.fade`, 4x4 ordered dither shifted per TAA frame: faded occluders keep their
material, depth and shadows; `--leg-shots` checks it, FADE lines).

### Textures and triangles per tier (templar_valley)

All model and terrain textures are mipmapped with anisotropic filtering (8x models, 16x terrain arrays); glTF
normal / metallic-roughness (ORM) / occlusion / emissive maps are used when present, and tangents are generated when
a mesh has none. Ground layers (4 layers x albedo+height, normal, ORM, RGBA8 + mips):

| Tier | Ground layers | Ground texture memory | Source |
|---|---|---|---|
| low / medium | 1024^2 | 64 MiB | Poly Haven 1k (always fetched) |
| high | 2048^2 when `fetch_assets.py --hq` was run, else 1024^2 | 256 MiB (2k) / 64 MiB | Poly Haven 2k (optional), capped by `GL_MAX_TEXTURE_SIZE` (`r3d_pick_texture_res`) |

Medium moved to 1k in Phase A: measured with a 2k-sized set the 2k layers cost +0.35 ms (+6 %) on the medium ride
bench and +0.4 ms on high (`--ground-1k` compares); foliage wind measured at <= 0.04 ms (`--no-wind`), kept on
every tier.

Model triangles (per instance): king 11 110 + Templar kit ~530 (helm 292, coif 192, crosses 48) + mantle 480
(dynamic); horse 2 182 in the file, 30 412 after `horse_refine` (weld + smooth + 2x Phong subdivision,
`r3d_subdiv.odin`; medium/high); stylised kit: pine 3 650-3 950, broadleaf 5 650-6 270, houses 4 670-7 160, grass
clump 155-494, crate/barrel/hay/rock 340-1 310, each with clustered LOD levels (cells 0.045 / 0.11 of the diagonal,
switch at radius/distance 0.035 / 0.015). Realistic tier (Poly Haven scans, `fetch_assets.py --real`): firs 415k-675k
and the broadleaf 1.07M triangles at LOD 0 (to ~30 m), one fine clustered level (cell 0.02) to ~60 m, then a baked
impostor (`gl3d_impostor.odin`: 3 crossed quads, 1536x512 albedo atlas rendered from the scan at load); rocks, stump
and barrel 10k-66k with the default chain. 1440p high ride bench: stylised 104 FPS, realistic 86 FPS (without the
impostors 24 FPS).

TAA cost: one full-screen pass of 11 texture reads (9 neighbourhood, history, depth) plus two RGBA16F full-size
history targets (16 MB at 1080p). Known limits: no per-object motion vectors, so the knight and horse rely on the
clamp (slight softening while moving, no long ghost trails). The history is fetched with a 5-tap Catmull-Rom filter
(sharper than bilinear; `after-taa-cr/look-high/` vs `after-taa/look-high/`). Still captures (`--shots`,
`--leg-shots`, `--onfoot-shots`) reset the history and render the pose for a full 8-frame jitter cycle
(`draw_world_settled`). Before/after on high: `round2-rendering/before/look-high/` vs `after-taa/look-high/`.

Contact shadows are a look parameter too (`contact_strength`, `contact_length`): 0.55 / 0.6 m on `templar_dusk`,
off on `clear_day` (the Godot reference stays untouched). Cost: 8-12 depth reads per pixel within 45 m of the camera,
early-out for sky, back-facing (to the sun) and distant pixels; same order as the SSAO taps. Limitation: it runs in the
composite on the lit colour, so it cannot tell sun light from ambient and slightly double-darkens pixels the cascades
already shadow; the strength is kept moderate for that reason. Moving it into the lighting pass needs a depth pre-pass.

## Captures

Same camera poses (the Godot-matching `LOOK_SHOTS`, `--shots DIR --size 1100x620`, Xvfb + Mesa llvmpipe):

- before: `/workspace/templar-void-port/playtest-3d5/pass-rendering/before/`
- presets only (dusk grade/atmosphere): `.../pass-rendering/after/`, clear_day check: `.../after-clear_day/`
- + FXAA: `.../after-fxaa/`; + split-sum IBL: `.../after-ibl/`; + SSAO: `.../after-ssao/`; + god rays: `.../after-godrays/` (final). The `toward-sun-trees` shot (added to `LOOK_SHOTS`) looks into the low sun along the
  road: medium reads as backlit mist with a bloomed sun disc (`after-godrays/toward-sun-trees.png`), low stays
  punchier (`toward-sun-trees-quality-low.png`). Distinct shafts need occluders near the sun line; mid-distance foliage
  loses some contrast at 0.007/m, so 0.004-0.005 is the range to try next on a real GPU.

## Performance

The development box only has llvmpipe (CPU rasteriser), so its numbers say nothing about GPU cost. Box `--bench 90`,
1920x1080, 80 measured frames: before 2749 ms avg (p99 10710), presets + FXAA 2651 ms (p99 3473), `--quality low`
2686 ms (p99 3908): identical within noise, which only shows the CPU side did not grow. GPU numbers must come from synthesis (RX 9070 XT), headless, from the
repo copy there:

```
./templar_valley --size 1920x1080 --bench 600 --look templar_dusk --quality high
./templar_valley --size 1920x1080 --bench-onfoot 1200 --quality medium
```

Report avg / p99 / max frame ms before (`git checkout e36a8c6` build) and after. The added GPU work per frame is one
full-screen composite with 9 FXAA taps and 10-16 depth taps for SSAO (two depth reads per tap), a handful of ALU ops
for the grade, and the split-sum terms per lit pixel; the high tier's 4096 cascades are the only large cost. Expected
total on an RX 9070 XT at 1080p: well under 1 ms over the previous frame; to be confirmed on synthesis.

### Tonemap (roadmap Phase 1)

AgX (Troy Sobotka's AgX, Benjamin Wrensch's minimal polynomial fit) replaces the ACES fit on both looks: highlights
desaturate toward white instead of skewing hue (the sun disc and sunlit armour no longer clip to flat yellow), and
the "punchy" look (power 1.35, saturation 1.4) keeps the dusk contrast. `r3d_agx` is the CPU mirror tested in
`tests/test_gl3d_post.odin`, next to the grade LUT (within 3/255 of `r3d_grade_full` in display encoding), the
EV100 maths and the auto-exposure meter and adaptation. templar_valley: `--tonemap exp|aces|agx|agx-punchy` and
`--fixed-exposure` for A/B shots. Before/after at 2560x1440 high: `notes/shots/roadmap/p1/{before,post,post-aces-ab}`.

## Not done yet (ordered by value per effort)

1. ~~Bilateral blur for SSAO and a half-resolution path~~ (Phase A: half resolution on medium).
2. ~~Contact shadows~~ (done: composite pass, medium/high). Before/after: `/workspace/templar-void-port/playtest-3d5/round2-rendering/before/` and `after-contact/` (`look/` = LOOK_SHOTS, `legs/` = `--leg-shots`).
3. God rays at quarter resolution with a bilateral upsample (today: 8 taps per lit pixel at full resolution), and a
   toward-the-sun tuning shot.
4. ~~TAA~~ (done on high, depth reprojection, Catmull-Rom history) and ~~per-object motion vectors~~ for the knight and horse (Phase A).
5. ~~Detail normals~~: terrain (`after-detail/`), static props (procedural, `after-propdetail/`) and ~~authored detail maps per material~~ (`r3d_detail.odin`, village-close shot).
6. ~~PCSS-style penumbra on the high tier~~ (Phase A).
7. ~~Per-asset mesh LOD chains~~ and ~~impostors for far trees~~ (Phase A). Left: octahedral impostors with normal
   atlases (today 3 crossed albedo quads with round-crown normals), alpha-to-coverage for masked foliage under MSAA.
8. ~~Image-based lighting from a Poly Haven HDRI~~ (roadmap Phase 1: SH9 + prefiltered GGX cube).
