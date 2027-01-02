package voidengine

// ============================================================================
// The realistic renderer on Vulkan: the frame gl3d draws, built from the same
// shaders through vk3d_program (docs/VULKAN-PORT.md).
//
// M1 holds the two ends of that frame: the sky into the HDR scene target and
// the composite (exposure, tonemap, grade, vignette) into an 8-bit target,
// which is then copied to the swapchain. Everything in between (the world,
// shadows, post chain, UI) arrives with M2 and later and slots in between.
//
//   w := vk3d_world_init(r)
//   vk3d_world_look_apply(w, look, quality)
//   w.camera = cam
//   vk3d_world_frame(w)          // every frame
//   vk3d_world_shutdown(w)       // before vk3d_shutdown
//
// The sky is env_sky, with the atmosphere and the clouds when the look has them.
// Targets keep GL's orientation (vk3d_program.odin); the copy to the
// swapchain flips the image upright.
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:os"
import vk "vendor:vulkan"

// A program that samples one texture of every kind with nothing bound, so a
// validation run covers the fallbacks of vk3d_program_draw.
@(private="file")
VK3D_SELFTEST_FRAG :: `#version 430 core
in vec2 v_ndc;
uniform sampler2D u_t2;
uniform sampler3D u_t3;
uniform samplerCube u_tc;
uniform sampler2DArray u_ta;
uniform sampler2DArrayShadow u_tas;
uniform samplerCubeArrayShadow u_tcs;
out vec4 frag_color;
void main() {
    vec3 c = texture(u_t2, v_ndc).rgb + texture(u_t3, vec3(v_ndc, 0.0)).rgb
           + texture(u_tc, vec3(v_ndc, 1.0)).rgb + texture(u_ta, vec3(v_ndc, 0.0)).rgb;
    float lit = texture(u_tas, vec4(v_ndc, 0.0, 0.5)) + texture(u_tcs, vec4(v_ndc, 1.0, 0.0), 0.5);
    frag_color = vec4(c, lit);
}
`

VK3D_World :: struct {
    r:          ^VK3D_Renderer,
    w, h:       i32,
    hdr:        VK3D_Image, // RGBA16F scene
    ldr:        VK3D_Image, // RGBA8 composited frame
    lut:        VK3D_Image, // grade + saturation (r3d_grade_lut_build)
    lut_grade:  R3D_Grade,
    lut_sat:    f32,
    lut_built:  bool,
    sky:        ^VK3D_Program,
    composite:  ^VK3D_Program,
    probe:      ^VK3D_Program, // VE_VK_SELFTEST=1: reads every fallback texture once a frame
    depth:      VK3D_Image,    // the scene's depth, GL's values (see r3d_vkport.odin)
    pbr:        VK3D_Pbr,
    draws:      [dynamic]VK3D_World_Draw, // this frame's models (vk3d_world_draw_model)
    terrains:   [dynamic]VK3D_World_Terrain, // this frame's terrains (vk3d_world_draw_terrain)
    // the sun's cascaded shadow maps (csm3d.odin), as on GL3D_Env
    shadows:    bool,
    csm:        R3D_Csm,
    prepared:   bool, // vk3d_world_prepare ran for the coming frame
    point_shadows: int, // ... and picked this many shadowed lights
    octimps:    [dynamic]VK3D_World_Octimp, // this frame's octahedral impostors (vk3d_octimp.odin)
    octimp_prog: ^VK3D_Program,
    octimp_failed: bool,
    decals:     VK3D_Decals, // this frame's projected decals (vk3d_decals.odin)
    gpu_cull:   bool, // cull instanced draws on the GPU and draw them indirectly (vk3d_cull.odin; the lit passes only)
    rt:         VK3D_Rt, // the scene for ray queries (vk3d_rt.odin)
    gputime:    VK3D_Gpu_Time, // GPU time per pass (vk3d_gputime.odin)
    ssgi:       VK3D_Ssgi, // screen-space GI; reflections share its setup (vk3d_ssgi.odin)
    clouds:     VK3D_Clouds, // volumetric clouds and their shadows (vk3d_clouds.odin)
    froxel:     VK3D_Froxel, // volumetric fog (vk3d_froxel.odin)
    hiz:        VK3D_Hiz, // the depth pyramid the cull tests against (vk3d_hiz.odin)
    cull:       VK3D_Gpu_Cull,
    depth_prepass: bool, // draw the models' depth first (gl3d_pbr_depth_prepass_begin/_end): less overdraw in the lit pass
    stagger:    R3D_Csm_Stagger, // opt-in far-cascade staggering (stagger.on), as GL3D_Env.stagger
    csm_image:  VK3D_Image, // D32 array, one layer per cascade
    csm_layers: [R3D_CSM_CASCADES]vk.ImageView,
    // image-based lighting (vk3d_ibl.odin)
    ibl:           VK3D_Ibl,
    ibl_prefilter: ^VK3D_Program,
    lights:        VK3D_Lights, // clustered point and spot lights (vk3d_lights.odin)
    atmo:          VK3D_Atmo,   // Hillaire sky LUTs (vk3d_atmo.odin), built when atmo_blend > 0
    volumes:       VK3D_Volumes, // baked sky visibility and irradiance (vk3d_volumes.odin)
    refprobes:     VK3D_Refprobes, // baked local reflection probes (vk3d_refprobe.odin)
    live:          VK3D_Refprobe_Live, // live reflection probes (vk3d_refprobe_live.odin)
    probegrid:     VK3D_Probegrid, // the probe grid (vk3d_probegrid.odin)
    ddgi:          VK3D_Ddgi, // or one traced each frame (vk3d_ddgi.odin)

    // the frame's inputs, as on GL3D_Renderer
    camera:     R3D_Camera,
    sun:        R3D_Sun,
    ambient:    linalg.Vector3f32,
    atmosphere: R3D_Atmosphere,
    env:        R3D_Env_Settings,
    exposure:   f32,
    tonemap:    i32,
    vignette:   f32,
    saturation: f32,
    grain:      f32,
    grade:      R3D_Grade,
    frame_num:  f32,
    taa:      bool, // temporal antialiasing (vk3d_taa.odin); FXAA is skipped while it runs
    temporal: VK3D_Taa,
    upscale:  VK3D_Upscale, // vk3d_world_set_upscale (vk3d_upscale.odin)
    out_w, out_h: i32, // the output size; w, h is what the world renders at
    cine:     VK3D_Cine, // depth of field, motion blur, lens (vk3d_cine.odin)
    // the post passes (vk3d_post.odin)
    post:             VK3D_Post,
    auto_exposure:    R3D_Auto_Exposure, // enabled: `exposure` is a multiplier on the metered one
    bloom:            bool,
    bloom_threshold:  f32,
    bloom_strength:   f32,
    bloom_mix:        f32,  // > 0: the level chain, mixed in at this fraction
    fxaa:             bool,
    ssao_strength:    f32,  // 0: off
    ssao_radius:      f32,  // metres
    ssao_samples:     i32,
    ssao_half:        bool, // at half resolution, upsampled in the composite
    contact_strength: f32,  // 0: off
    contact_length:   f32,  // metres
    contact_steps:    i32,
}

VK3D_World_Draw :: struct {
    model:  ^VK3D_Model,
    pose:   ^R3D_Model_Pose,
    matrix_: linalg.Matrix4f32,
    instances: []linalg.Matrix4f32, // nil: one copy at matrix_
    lod:    u8,  // the model's LOD when it was queued: one model may be queued at several
    pass:   VK3D_World_Pass,
    index:  int, // .Cascade: the cascade; .Point: slot * 6 + face
    late:   bool, // the main view: after the decals (they then leave it untouched)
}

// Where a queued model is drawn. The plain queue calls use .All; a game that
// culls its casters per shadow map queues .Main for what the camera sees and
// vk3d_world_draw_caster for each map (after vk3d_world_prepare).
VK3D_World_Pass :: enum u8 {
    All,     // the main view and every shadow map
    Main,    // the main view only (lit pass, depth pre-pass, live probe captures)
    Cascade, // one sun cascade's map
    Point,   // one face of a local light's cube map
}

@(private)
world_draw_in :: proc "contextless" (d: VK3D_World_Draw, pass: VK3D_World_Pass, index := 0) -> bool {
    return d.pass == .All || (d.pass == pass && (pass == .Main || d.index == index))
}

// Fit this frame's cascades and pick its shadowed local lights now, so the
// caller can cull casters against them before queuing: w.csm.light_vp,
// vk3d_world_cascade_due, vk3d_world_point_shadow_face. Set the camera, the
// sun and the lights first. Returns the number of shadowed lights.
// vk3d_world_frame does this itself when it was not called.
vk3d_world_prepare :: proc(w: ^VK3D_World) -> int {
    r := w.r
    iw, ih := vk3d_upscale_internal(w, r.width, r.height)
    aspect := f32(iw) / f32(max(ih, 1))
    r3d_csm_update(&w.csm, &w.camera, aspect, w.sun.direction)
    r3d_csm_stagger_apply(&w.stagger, &w.csm) // a skipped cascade keeps the matrix its map was drawn with
    w.point_shadows = vk3d_lights_shadows_pick(r, &w.lights, w.camera.position)
    w.prepared = true
    return w.point_shadows
}

// Whether cascade c's map is redrawn this frame (staggering skips the far one).
vk3d_world_cascade_due :: proc(w: ^VK3D_World, c: int) -> bool {
    return !w.stagger.on || w.stagger.due[c]
}

// One face of a shadowed light's cube (slot < vk3d_world_prepare's count): the
// matrix its casters are drawn with, and the light's position and radius.
vk3d_world_point_shadow_face :: proc(w: ^VK3D_World, slot, face: int) -> (vp: linalg.Matrix4f32, position: [3]f32, radius: f32) {
    l := w.lights.lights[w.lights.shadow_light[slot]]
    _, vp = vk3d_lights_shadow_face(&w.lights, slot, face)
    return vp, l.position, l.radius
}

// Queue a model for the main view only (instances nil: one copy at `model`).
// after_decals: drawn once the frame's decals are down (characters), and not
// part of the depth pre-pass.
vk3d_world_draw_main :: proc(
    w: ^VK3D_World, vm: ^VK3D_Model, pose: ^R3D_Model_Pose, model: linalg.Matrix4f32, instances: []linalg.Matrix4f32 = nil, after_decals := false,
) {
    append(&w.draws, VK3D_World_Draw{model = vm, pose = pose, matrix_ = model, instances = instances, lod = vm.lod, pass = .Main, late = after_decals})
}

// Queue a shadow caster for one map: cascade >= 0, or a light's slot and face.
vk3d_world_draw_caster :: proc(
    w: ^VK3D_World, vm: ^VK3D_Model, pose: ^R3D_Model_Pose, model: linalg.Matrix4f32, instances: []linalg.Matrix4f32 = nil,
    cascade := -1, slot := 0, face := 0,
) {
    d := VK3D_World_Draw{model = vm, pose = pose, matrix_ = model, instances = instances, lod = vm.lod}
    if cascade >= 0 { d.pass, d.index = .Cascade, cascade } else { d.pass, d.index = .Point, slot * 6 + face }
    append(&w.draws, d)
}

// Queue one copy of a model per matrix (static primitives). The slice must
// stay alive until vk3d_world_frame returns.
vk3d_world_draw_model_instanced :: proc(w: ^VK3D_World, vm: ^VK3D_Model, pose: ^R3D_Model_Pose, instances: []linalg.Matrix4f32) {
    if len(instances) == 0 { return }
    append(&w.draws, VK3D_World_Draw{model = vm, pose = pose, matrix_ = 1, instances = instances, lod = vm.lod})
}

// Queue a lit model for the next vk3d_world_frame (the model and pose must
// stay alive until it returns).
VK3D_World_Terrain :: struct {
    gpu:     ^VK3D_Terrain,
    terrain: ^R3D_Terrain,
    // a cell of a shared grid (vk3d_world_draw_terrain_cell): its own maps
    cell:          bool,
    height, splat: VK3D_Image,
    hf_params:     [4]f32,
    splat_rect:    [4]f32,
}

// Queue one cell drawn through a shared grid terrain (vk3d_terrain_init_grid)
// with its own height and splat images, which must stay alive until the
// frame is drawn. hf_params: origin x, z, spacing, size; splat_rect: origin
// x, z and 1 / size on each axis.
vk3d_world_draw_terrain_cell :: proc(w: ^VK3D_World, vt: ^VK3D_Terrain, ter: ^R3D_Terrain, height, splat: ^VK3D_Image, hf_params, splat_rect: [4]f32) {
    append(&w.terrains, VK3D_World_Terrain{gpu = vt, terrain = ter, cell = true, height = height^, splat = splat^, hf_params = hf_params, splat_rect = splat_rect})
}

// Before a queued terrain is drawn: a cell lends the shared grid its maps.
@(private)
vk3d_world_terrain_bind :: proc(t: VK3D_World_Terrain) {
    if !t.cell { return }
    t.gpu.height, t.gpu.splat = t.height, t.splat
    t.gpu.hf_params, t.gpu.splat_rect = t.hf_params, t.splat_rect
}

// Queue a terrain for this frame. The frame culls its chunks itself, for each
// cascade and then for the camera (r3d_terrain_update).
vk3d_world_draw_terrain :: proc(w: ^VK3D_World, vt: ^VK3D_Terrain, ter: ^R3D_Terrain) {
    append(&w.terrains, VK3D_World_Terrain{gpu = vt, terrain = ter})
}

vk3d_world_draw_model :: proc(w: ^VK3D_World, vm: ^VK3D_Model, pose: ^R3D_Model_Pose, model: linalg.Matrix4f32) {
    append(&w.draws, VK3D_World_Draw{model = vm, pose = pose, matrix_ = model, lod = vm.lod})
}

// One queued model in a lit pass of the main view: from the GPU-culled
// instances when it has a batch (handle >= 0).
@(private="file")
world_draw_lit :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, d: VK3D_World_Draw, handle: int, state: VK3D_Pipeline_State, blocks: []VK3D_Block_Bind, late := false) {
    if !world_draw_in(d, .Main) || d.late != late { return }
    d.model.lod = d.lod
    if handle >= 0 {
        vk3d_pbr_draw_culled(w.r, cmd, &w.pbr, &w.cull, handle, state, blocks, true)
        return
    }
    vk3d_pbr_draw_model(w.r, cmd, &w.pbr, d.model, d.pose, d.matrix_, state, blocks, true, d.instances)
}

// The cascade array and a view of each layer to render into. GL's is 24-bit
// fixed point; no AMD device has that format, so this is 32-bit float.
@(private="file")
world_csm_create :: proc(w: ^VK3D_World) -> bool {
    r := w.r
    res := u32(max(w.csm.res, 1))
    ok: bool
    w.csm_image, ok = vk3d_image_create(r, res, res, 1, .D32_SFLOAT, {.DEPTH_STENCIL_ATTACHMENT, .SAMPLED}, {.DEPTH}, .Array, R3D_CSM_CASCADES)
    if !ok { return false }
    for c in 0 ..< R3D_CSM_CASCADES {
        vci := vk.ImageViewCreateInfo{
            sType            = .IMAGE_VIEW_CREATE_INFO,
            image            = w.csm_image.image,
            viewType         = .D2,
            format           = .D32_SFLOAT,
            subresourceRange = {aspectMask = {.DEPTH}, levelCount = 1, baseArrayLayer = u32(c), layerCount = 1},
        }
        if vk.CreateImageView(r.device, &vci, nil, &w.csm_layers[c]) != .SUCCESS { return false }
    }
    return true
}

@(private="file")
world_targets_create :: proc(w: ^VK3D_World) -> bool {
    r := w.r
    w.out_w, w.out_h = r.width, r.height
    w.w, w.h = vk3d_upscale_internal(w, r.width, r.height)
    w.upscale.now_temporal = vk3d_taau_on(w)
    ok_h, ok_l, ok_d: bool
    w.depth, ok_d = vk3d_image_create(r, u32(w.w), u32(w.h), 1, .D32_SFLOAT, {.DEPTH_STENCIL_ATTACHMENT, .SAMPLED}, {.DEPTH})
    w.hdr, ok_h = vk3d_image_create(r, u32(w.w), u32(w.h), 1, .R16G16B16A16_SFLOAT, {.COLOR_ATTACHMENT, .SAMPLED})
    w.ldr, ok_l = vk3d_image_create(r, u32(w.w), u32(w.h), 1, .R8G8B8A8_UNORM, {.COLOR_ATTACHMENT, .TRANSFER_SRC, .SAMPLED})
    return ok_h && ok_l && ok_d
}

// nil when a program or target cannot be built (reported).
vk3d_world_init :: proc(r: ^VK3D_Renderer, csm_res := 2048) -> ^VK3D_World {
    if !r.can_blit {
        report_eprintln("vk3d: the surface's swapchain images cannot be copied into; the world path needs that")
        return nil
    }
    w := new(VK3D_World)
    w.r = r
    w.atmosphere = r3d_default_atmosphere()
    w.exposure, w.saturation = 1, 1
    w.sky = vk3d_program_create(r, {name = "env_sky", vert = GL3D_ENV_SKY_VERT, frag = GL3D_ENV_SKY_FRAG})
    w.composite = vk3d_program_create(r, {name = "composite", vert = GL3D_POST_VERT, frag = GL3D_COMPOSITE_FRAG})
    selftest := os.get_env("VE_VK_SELFTEST", context.temp_allocator) == "1"
    if selftest { w.probe = vk3d_program_create(r, {name = "selftest_fallbacks", vert = GL3D_ENV_SKY_VERT, frag = VK3D_SELFTEST_FRAG}) }
    pbr_ok: bool
    w.pbr, pbr_ok = vk3d_pbr_init(r)
    w.csm = r3d_csm_default()
    w.csm.res = csm_res
    w.shadows = true
    if pbr_ok { pbr_ok = world_csm_create(w) }
    if w.sky == nil || w.composite == nil || !pbr_ok || (selftest && w.probe == nil) || !world_targets_create(w) {
        vk3d_world_shutdown(w)
        return nil
    }
    return w
}

vk3d_world_shutdown :: proc(w: ^VK3D_World) {
    if w == nil { return }
    r := w.r
    vk.DeviceWaitIdle(r.device)
    vk3d_program_destroy(r, w.sky)
    vk3d_program_destroy(r, w.composite)
    vk3d_program_destroy(r, w.probe)
    vk3d_program_destroy(r, w.ibl_prefilter)
    vk3d_lights_free(r, &w.lights)
    vk3d_atmo_free(r, &w.atmo)
    vk3d_volumes_free(r, &w.volumes)
    vk3d_refprobe_live_free(r, &w.live)
    vk3d_refprobes_free(r, &w.refprobes)
    vk3d_probegrid_free(r, &w.probegrid)
    vk3d_ddgi_free(r, &w.ddgi)
    vk3d_image_destroy(r, &w.ibl.cube)
    vk3d_cull_free(r, &w.cull)
    vk3d_hiz_free(r, &w.hiz)
    vk3d_froxel_free(r, &w.froxel)
    vk3d_clouds_free(r, &w.clouds)
    vk3d_ssgi_free(r, &w.ssgi)
    vk3d_gputime_free(r, &w.gputime)
    vk3d_rt_free(r, &w.rt)
    vk3d_decals_free(r, &w.decals)
    vk3d_program_destroy(r, w.octimp_prog)
    vk3d_post_free(r, &w.post)
    vk3d_taa_free(r, &w.temporal)
    vk3d_cine_free(r, &w.cine)
    vk3d_upscale_free(r, &w.upscale)
    delete(w.octimps)
    vk3d_pbr_destroy(r, &w.pbr)
    for v in w.csm_layers {
        if v != 0 { vk.DestroyImageView(r.device, v, nil) }
    }
    vk3d_image_destroy(r, &w.csm_image)
    vk3d_image_destroy(r, &w.depth)
    delete(w.draws)
    delete(w.terrains)
    vk3d_image_destroy(r, &w.hdr)
    vk3d_image_destroy(r, &w.ldr)
    vk3d_image_destroy(r, &w.lut)
    free(w)
}

// The look's sun, sky and grade, as gl3d_look_apply sets them on GL.
vk3d_world_look_apply :: proc(w: ^VK3D_World, look: R3D_Look, quality := R3D_Quality.Medium) {
    q := r3d_quality_settings(quality)
    w.sun = {}
    w.sun.direction = linalg.normalize(look.sun_direction)
    w.sun.color = look.sun_color
    w.sun.enabled = true
    w.sun.cast_shadows = true
    w.sun.shadow_bias = 0.0025
    w.sun.shadow_radius = 12
    w.ambient = look.ambient
    w.exposure = look.exposure
    w.tonemap = look.tonemap
    w.vignette = look.vignette
    w.saturation = look.saturation
    w.grain = q.grain ? look.grain : 0
    w.grade = look.grade
    w.env = r3d_look_env(look, quality)
    w.auto_exposure = look.auto_exposure
    w.bloom = q.bloom
    w.bloom_threshold = look.bloom_threshold
    w.bloom_strength = look.bloom_strength
    w.bloom_mix = look.bloom_mix
    w.fxaa = q.fxaa
    w.taa = q.taa
    w.ssao_strength = look.ssao_strength
    w.ssao_radius = look.ssao_radius
    w.ssao_samples = q.ssao_samples
    w.ssao_half = q.ssao_half
    w.contact_strength = look.contact_strength
    w.contact_length = look.contact_length
    w.contact_steps = q.contact_steps
}

// The grade LUT gl3d samples in the composite, rebuilt when the grade changes.
@(private="file")
world_lut :: proc(w: ^VK3D_World) -> bool {
    if w.lut_built && w.lut_grade == w.grade && w.lut_sat == w.saturation { return true }
    r := w.r
    n := GL3D_LUT_SIZE
    rgb := r3d_grade_lut_build(w.grade, w.saturation, n, context.temp_allocator)
    texels := make([]f16, n * n * n * 4, context.temp_allocator)
    for i in 0 ..< n * n * n {
        texels[i * 4 + 0] = f16(rgb[i * 3 + 0])
        texels[i * 4 + 1] = f16(rgb[i * 3 + 1])
        texels[i * 4 + 2] = f16(rgb[i * 3 + 2])
        texels[i * 4 + 3] = 1
    }
    if w.lut.image == 0 {
        ok: bool
        w.lut, ok = vk3d_image_create(r, u32(n), u32(n), u32(n), .R16G16B16A16_SFLOAT, {.SAMPLED, .TRANSFER_DST})
        if !ok { return false }
    } else {
        vk.DeviceWaitIdle(r.device) // a frame in flight may still sample it
    }
    bytes := (cast([^]u8)raw_data(texels))[:len(texels) * size_of(f16)]
    if !vk3d_image_upload(r, &w.lut, bytes) { return false }
    w.lut_grade, w.lut_sat, w.lut_built = w.grade, w.saturation, true
    return true
}

// Draw and present one frame. False when the frame was skipped (the
// swapchain was out of date and has been rebuilt).
vk3d_world_frame :: proc(w: ^VK3D_World) -> bool {
    r := w.r
    defer clear(&w.draws)
    defer {
        for t in w.terrains { if t.cell { t.gpu.height, t.gpu.splat = {}, {} } } // the cells' own, not the grid's to free
        clear(&w.terrains)
    }
    defer clear(&w.decals.queue)
    defer clear(&w.octimps)
    defer clear(&w.temporal.queue)
    defer w.prepared = false
    // each draw at the LOD it was queued with; the models get theirs back
    lods := make(map[^VK3D_Model]u8, len(w.draws), context.temp_allocator)
    for d in w.draws { if d.model not_in lods { lods[d.model] = d.model.lod } }
    defer for m, lod in lods { m.lod = lod }
    if !world_lut(w) { return false } // before the frame's command buffer: it uploads with its own
    clouds_on := vk3d_clouds_on(w) // uploads too, on first use
    if !vk3d_frame_acquire(r) { return false }
    vk3d_upscale_ready(w)
    if iw, ih := vk3d_upscale_internal(w, r.width, r.height); w.w != iw || w.h != ih || w.out_w != r.width || w.out_h != r.height || w.upscale.now_temporal != vk3d_taau_on(w) {
        vk.DeviceWaitIdle(r.device)
        vk3d_image_destroy(r, &w.hdr)
        vk3d_image_destroy(r, &w.ldr)
        vk3d_image_destroy(r, &w.depth)
        vk3d_taa_targets_free(r, &w.temporal)
        vk3d_hiz_targets_free(r, &w.hiz)
        vk3d_clouds_targets_free(r, &w.clouds)
        vk3d_ssgi_targets_free(r, &w.ssgi)
        vk3d_cine_targets_free(r, &w.cine)
        vk3d_upscale_targets_free(r, &w.upscale)
        if !world_targets_create(w) { return false }
        vk3d_upscale_ready(w)
    }
    cmd := r.frames[r.frame_index].cmd
    w.frame_num += 1
    vk3d_gputime_begin(w, cmd)
    w.camera.jitter = vk3d_taa_jitter(w)
    defer w.camera.jitter = {0, 0}
    aspect := f32(w.w) / f32(max(w.h, 1))
    target_sampler := vk3d_sampler(r, vk3d_sampler_desc_target())

    // the programs that shade with the environment: they all get the frame's
    // shadow maps, sky, HDRI and lights
    lit_progs := make([dynamic]^VK3D_Program, 0, 1 + len(w.terrains), context.temp_allocator)
    append(&lit_progs, w.pbr.prog)
    for t in w.terrains {
        seen := t.gpu.prog == nil
        for lp in lit_progs { if lp == t.gpu.prog { seen = true } }
        if !seen { append(&lit_progs, t.gpu.prog) }
    }
    if w.octimp_prog != nil && len(w.octimps) > 0 { append(&lit_progs, w.octimp_prog) }
    ddgi_on := vk3d_ddgi_on(w)
    if ddgi_on { append(&lit_progs, w.ddgi.prog) }

    fog_on := vk3d_froxel_on(w)
    if fog_on {
        w.froxel.frame += 1
        append(&lit_progs, w.froxel.inject)
    }

    if clouds_on { append(&lit_progs, w.clouds.prog) } else { w.clouds.valid = false }
    vk3d_clouds_bind(w, lit_progs[:], clouds_on)

    // the two uniform blocks every lit program reads
    frame_u := r3d_make_frame_uniforms(&w.camera, aspect, false, w.ambient, nil, &w.sun, &w.atmosphere)
    env_u: GL3D_Env_Uniforms
    r3d_env_uniforms_sky(&env_u, &w.env, &w.camera, w.shadows ? w.env.vol_density : 0)
    // the physical sky, as gl3d_env_update asks for it
    atmo_on := false
    if w.env.atmo_blend > 0 {
        sd := w.sun.direction
        atmo_on = vk3d_atmo_update(r, cmd, &w.atmo, w.env.atmo_altitude_km + w.camera.position.y * 0.001, {-sd.x, -sd.y, -sd.z})
    }
    vk3d_program_texture(w.sky, "u_skyview", atmo_on ? w.atmo.sky.view : 0, target_sampler)
    for lp in lit_progs { vk3d_program_texture(lp, "u_skyview", atmo_on ? w.atmo.sky.view : 0, target_sampler) }
    env_u.atmo = {atmo_on ? w.env.atmo_blend : 0, w.env.atmo_intensity > 0 ? w.env.atmo_intensity : 1, 0, 0}
    vk3d_clouds_uniforms(w, &env_u, clouds_on)
    // the probe grid: its texels go up here when the grid moved on
    {
        PG := &w.probegrid
        on := vk3d_probegrid_update(r, cmd, PG)
        if on {
            g := PG.grid
            env_u.pg_origin = {g.origin.x, g.origin.y, g.origin.z, g.spacing}
            env_u.pg_res = {f32(g.res.x), f32(g.res.y), f32(g.res.z), 1}
            env_u.pg_p = {r3d_probegrid_bias(g), PG.strength, PG.edge_fade > 0 ? PG.edge_fade : g.spacing, g.no_visibility ? 0 : 1}
        }
        nearest := vk3d_sampler(r, vk3d_sampler_desc_nearest())
        for lp in lit_progs {
            vk3d_program_texture(lp, "u_pgrid", on ? PG.tex.view : 0, nearest)
            vk3d_program_texture(lp, "u_pgrid3", on ? PG.tex3.view : 0, target_sampler)
        }
    }
    // local reflection probes: an empty slot reads the black cube, unbound in the block
    {
        P := &w.refprobes
        env_u.refp, env_u.refp_min, env_u.refp_max, env_u.refp_c = P.inv, P.box_min, P.box_max, P.center
        env_u.refp_p = {P.max_mip, 0, 0, 0}
        cube := vk3d_sampler(r, VK3D_Sampler_Desc{mag = .LINEAR, min = .LINEAR, mip = .LINEAR, wrap_u = .CLAMP_TO_EDGE, wrap_v = .CLAMP_TO_EDGE, wrap_w = .CLAMP_TO_EDGE, max_lod = 16})
        names := [GL3D_ENV_REFPROBES]string{"u_refp0", "u_refp1", "u_refp2", "u_refp3"}
        for lp in lit_progs {
            for name, slot in names {
                bound := P.box_min[slot].w > 0 // a live probe's cube exists before its first capture is in
                vk3d_program_texture(lp, name, bound ? P.cube[slot].view : 0, bound ? cube : 0)
            }
        }
    }
    // the baked volumes (view 0: the fallback, which the zeroed params keep unread)
    V := &w.volumes
    env_u.skyvis, env_u.skyvis_rot, env_u.skyvis_p, env_u.skyvis_size = V.skyvis_m, V.skyvis_rot, V.skyvis_p, V.skyvis_size
    env_u.irr, env_u.irr_rot, env_u.irr_p, env_u.irr_size = V.irr_m, V.irr_rot, V.irr_p, V.irr_size
    vk3d_program_texture(w.sky, "u_skyvis", V.skyvis.view, target_sampler)
    for lp in lit_progs {
        vk3d_program_texture(lp, "u_skyvis", V.skyvis.view, target_sampler)
        vk3d_program_texture(lp, "u_irr_r", V.irr[0].view, target_sampler)
        vk3d_program_texture(lp, "u_irr_g", V.irr[1].view, target_sampler)
        vk3d_program_texture(lp, "u_irr_b", V.irr[2].view, target_sampler)
    }
    // cascades, as gl3d_env_update fills them
    if !w.prepared { vk3d_world_prepare(w) }
    for i in 0 ..< R3D_CSM_CASCADES { env_u.csm_vp[i] = w.csm.light_vp[i] }
    env_u.csm_splits = {w.csm.splits[1], w.csm.splits[2], w.csm.splits[3], w.shadows ? 1 : 0}
    env_u.csm_params = {w.env.shadow_normal_offset, w.env.shadow_bias, w.env.shadow_blend, w.env.shadow_pcf}
    env_u.csm_texel = {w.csm.texel_world[0], w.csm.texel_world[1], w.csm.texel_world[2], 0}
    env_u.csm_pcss = {w.env.shadow_pcss, GL3D_PCSS_MAX_TEXELS, fog_on ? 1 : 0, 0}
    vk3d_gputime_mark(w, cmd, "sky")
    w.rt.hits = r.rt_reflections || ddgi_on
    if (r.rt_shadows && w.shadows) || w.rt.hits { w.rt.on = true }
    vk3d_rt_update(w, cmd)
    vk3d_gputime_mark(w, cmd, "rt build")
    traced := r.rt_shadows && w.shadows && w.rt.ready
    if w.rt.ready && (traced || w.rt.hits) {
        a := transmute([2]f32)u64(w.rt.slots[r.frame_index].tlas.address)
        env_u.csm_texel.w, env_u.csm_pcss.w = a[0], a[1]
    }
    if traced != w.rt.shadows { w.stagger.have = {} } // the maps hold other casters now
    w.rt.shadows = traced
    point_shadows := w.point_shadows
    lights_on := vk3d_lights_cull(r, cmd, &w.lights, lit_progs[:], &w.camera, aspect)
    if !lights_on { point_shadows = 0 }
    lights_far := w.lights.far > 0 ? w.lights.far : 300
    env_u.cluster = {lights_on ? 1 : 0, max(w.camera.near_z, 0.05), min(lights_far, w.camera.far_z), f32(w.lights.culled)}
    env_u.cluster_screen = {f32(w.w), f32(w.h), 0, 0}
    // the HDRI, as gl3d_env_update fills it
    ibl_on := w.ibl.ok && w.env.ibl_blend > 0
    env_u.ibl = {ibl_on ? 1 : 0, w.env.ibl_blend, ibl_on ? r3d_ibl_level(w.ibl.sh, &w.env, w.ambient) : 0, GL3D_IBL_MIPS - 1}
    for k in 0 ..< 9 { env_u.ibl_sh[k] = {w.ibl.sh[k].x, w.ibl.sh[k].y, w.ibl.sh[k].z, 0} }
    if w.ibl.ok {
        cube := VK3D_Sampler_Desc{mag = .LINEAR, min = .LINEAR, mip = .LINEAR, wrap_u = .CLAMP_TO_EDGE, wrap_v = .CLAMP_TO_EDGE, wrap_w = .CLAMP_TO_EDGE, max_lod = 16}
        for lp in lit_progs { vk3d_program_texture(lp, "u_ibl", w.ibl.cube.view, vk3d_sampler(r, cube)) }
    } else {
        for lp in lit_progs { vk3d_program_texture(lp, "u_ibl", 0, 0) } // the black cube (a freed HDRI's view must not stay bound)
    }
    env_u.wet = {w.env.wetness, w.env.puddles > 0 ? w.env.puddles : 0.5, traced ? 1 : 0, 0}
    vk3d_gputime_mark(w, cmd, "sky+lights")
    vk3d_ssr_gi_update(w, cmd, &env_u, lit_progs[:])
    if w.rt.ready && w.rt.hits {
        a := transmute([2]f32)u64(w.rt.slots[r.frame_index].prims.address)
        env_u.gi.y, env_u.gi.z, env_u.gi.w = a[0], a[1], r.rt_reflections ? 1 : 0
    }
    vk3d_gputime_mark(w, cmd, "gi")
    frame_bind, ok_f := vk3d_block_push(r, "Frame", &frame_u, size_of(frame_u))
    if ddgi_on && ok_f { vk3d_ddgi_update(w, cmd, frame_bind, &env_u, lit_progs[:]) }
    vk3d_gputime_mark(w, cmd, "ddgi")
    env_bind, ok_e := vk3d_block_push(r, "Env", &env_u, size_of(env_u))
    blocks := [2]VK3D_Block_Bind{frame_bind, env_bind}
    drawn := ok_f && ok_e

    // --- the sun's cascades: every queued model as a caster ---
    {
        res := i32(max(w.csm.res, 1))
        // a skipped cascade's layer must survive the frame, so the image is
        // only discarded when every cascade is redrawn
        all_due := true
        for c in 0 ..< R3D_CSM_CASCADES { if w.stagger.on && !w.stagger.due[c] { all_due = false } }
        if !(drawn && w.shadows) { w.stagger.have = {} } // nothing was cast: the next frame redraws them all
        vk3d_transition(cmd, w.csm_image.image, &w.csm_image.layout, .DEPTH_ATTACHMENT_OPTIMAL, {.DEPTH}, discard = all_due)
        caster := VK3D_Pipeline_State{depth_format = w.csm_image.format, depth_test = true, depth_write = true, depth_compare = .LESS, depth_bias = true}
        for c in 0 ..< R3D_CSM_CASCADES {
            if w.stagger.on && !w.stagger.due[c] { continue }
            depth := VK3D_Attachment{view = w.csm_layers[c], load = .CLEAR, store = .STORE, clear = {depthStencil = {depth = 1}}}
            vk3d_begin_rendering(cmd, res, res, nil, &depth)
            vk3d_set_viewport(cmd, res, res)
            if drawn && w.shadows {
                for d in w.draws {
                    if !world_draw_in(d, .Cascade, c) { continue }
                    d.model.lod = d.lod
                    vk3d_pbr_draw_model_shadow(r, cmd, &w.pbr, d.model, d.pose, d.matrix_, w.csm.light_vp[c], caster, d.instances, untraced = traced)
                }
                for t in w.terrains {
                    if traced && !t.cell { continue }
                    vk3d_world_terrain_bind(t)
                    vk3d_terrain_draw_shadow(r, cmd, t.gpu, t.terrain, w.csm.light_vp[c], w.camera.position, caster, blocks[:], t.cell ? 0 : 1)
                }
            }
            vk.CmdEndRendering(cmd)
        }
        vk3d_transition(cmd, w.csm_image.image, &w.csm_image.layout, .DEPTH_STENCIL_READ_ONLY_OPTIMAL, {.DEPTH})
        compare := vk3d_sampler_desc_target()
        compare.compare, compare.compare_op = true, .LESS_OR_EQUAL
        for lp in lit_progs { vk3d_program_texture(lp, "u_csm", w.csm_image.view, vk3d_sampler(r, compare), .DEPTH_STENCIL_READ_ONLY_OPTIMAL) }
        for lp in lit_progs { vk3d_program_texture(lp, "u_csm_raw", w.csm_image.view, vk3d_sampler(r, vk3d_sampler_desc_nearest()), .DEPTH_STENCIL_READ_ONLY_OPTIMAL) }
    }

    vk3d_gputime_mark(w, cmd, "cascades")
    // --- the nearest shadow-casting lights: six cube faces each ---
    for lp in lit_progs { vk3d_program_texture(lp, "u_point_shadow", 0, 0) } // none: the fallback, fully lit
    if drawn && point_shadows > 0 {
        L := &w.lights
        res := i32(GL3D_POINT_SHADOW_RES)
        vk3d_transition(cmd, L.shadow.image, &L.shadow.layout, .DEPTH_ATTACHMENT_OPTIMAL, {.DEPTH}, discard = true)
        caster := VK3D_Pipeline_State{depth_format = L.shadow.format, depth_test = true, depth_write = true, depth_compare = .LESS, depth_bias = true, depth_bias_point = true}
        for slot in 0 ..< point_shadows {
            for face in 0 ..< 6 {
                view, face_vp := vk3d_lights_shadow_face(L, slot, face)
                depth := VK3D_Attachment{view = view, load = .CLEAR, store = .STORE, clear = {depthStencil = {depth = 1}}}
                vk3d_begin_rendering(cmd, res, res, nil, &depth)
                vk3d_set_viewport(cmd, res, res)
                for d in w.draws {
                    if !world_draw_in(d, .Point, slot * 6 + face) { continue }
                    d.model.lod = d.lod
                    vk3d_pbr_draw_model_shadow(r, cmd, &w.pbr, d.model, d.pose, d.matrix_, face_vp, caster, d.instances)
                }
                vk.CmdEndRendering(cmd)
            }
        }
        vk3d_transition(cmd, L.shadow.image, &L.shadow.layout, .DEPTH_STENCIL_READ_ONLY_OPTIMAL, {.DEPTH})
        compare := vk3d_sampler_desc_target() // GL: linear, clamped, comparing
        compare.compare, compare.compare_op = true, .LESS_OR_EQUAL
        for lp in lit_progs { vk3d_program_texture(lp, "u_point_shadow", L.shadow.view, vk3d_sampler(r, compare), .DEPTH_STENCIL_READ_ONLY_OPTIMAL) }
    }

    // --- a live reflection probe's face, when one is due ---
    if drawn { vk3d_refprobe_live_capture(w, cmd, &env_u) }

    vk3d_gputime_mark(w, cmd, "point+probe")
    // --- the instanced draws' instances against the camera's frustum ---
    handles := make([]int, len(w.draws), context.temp_allocator)
    for &h in handles { h = -1 }
    if drawn && w.gpu_cull {
        vk3d_cull_begin(r, &w.cull)
        for d, i in w.draws {
            if d.instances == nil || !world_draw_in(d, .Main) { continue }
            d.model.lod = d.lod
            handles[i] = vk3d_cull_add(&w.cull, d.model, d.pose, d.instances)
        }
        vk3d_cull_run(r, cmd, &w.cull, &w.camera, aspect, &w.hiz, w.h)
    }

    vk3d_gputime_mark(w, cmd, "cull")

    // --- sky, then the lit models -> HDR scene ---
    {
        vk3d_transition(cmd, w.hdr.image, &w.hdr.layout, .COLOR_ATTACHMENT_OPTIMAL, discard = true)
        vk3d_transition(cmd, w.depth.image, &w.depth.layout, .DEPTH_ATTACHMENT_OPTIMAL, {.DEPTH}, discard = true)
        color := [1]VK3D_Attachment{
            {view = w.hdr.view, load = .CLEAR, store = .STORE, clear = {color = {float32 = {0.02, 0.01, 0.05, 1.0}}}},
        }
        depth := VK3D_Attachment{view = w.depth.view, load = .CLEAR, store = .STORE, clear = {depthStencil = {depth = 1}}}
        vk3d_begin_rendering(cmd, w.w, w.h, color[:], &depth)
        vk3d_set_viewport(cmd, w.w, w.h)
        vp := r3d_camera_view_proj(&w.camera, aspect, false)
        vk3d_program_set(w.sky, "u_inv_vp", linalg.inverse(vp))
        state := VK3D_Pipeline_State{color_count = 1, depth_format = w.depth.format}
        state.color_formats[0] = w.hdr.format
        if drawn && w.probe != nil { vk3d_program_draw(r, cmd, w.probe, state, nil, 3) } // the sky covers it
        if drawn { vk3d_program_draw(r, cmd, w.sky, state, blocks[:], 3) }
        if drawn {
            lit := state
            lit.depth_test, lit.depth_write, lit.depth_compare = true, true, .LESS
            if w.depth_prepass {
                // the same program and vertex path, so the depth is bit-identical and the lit pass passes on equal
                w.pbr.depth_only = true
                for d, i in w.draws { world_draw_lit(w, cmd, d, handles[i], lit, blocks[:]) }
                w.pbr.depth_only = false
                lit.depth_compare = .LESS_OR_EQUAL
            }
            w.pbr.depth_in = w.depth_prepass
            for d, i in w.draws { world_draw_lit(w, cmd, d, handles[i], lit, blocks[:]) }
            w.pbr.depth_in = false
            frustum := r3d_frustum_from_matrix(vp, true)
            for t in w.terrains {
                r3d_terrain_update(t.terrain, w.camera.position, &frustum) // the cascades left it culled for the light
                if t.terrain.drawn == 0 { continue }
                vk3d_world_terrain_bind(t)
                vk3d_terrain_draw(r, cmd, t.gpu, t.terrain, lit, blocks[:])
            }
            vk3d_octimps_draw(w, cmd, lit, blocks[:])
            // decals over the world, then what was queued for after them
            any_late := false
            for d in w.draws { if d.late && world_draw_in(d, .Main) { any_late = true } }
            if len(w.decals.queue) > 0 || any_late {
                vk.CmdEndRendering(cmd)
                over := [1]VK3D_Attachment{{view = w.hdr.view, load = .LOAD, store = .STORE}}
                if len(w.decals.queue) > 0 {
                    vk3d_transition(cmd, w.depth.image, &w.depth.layout, .DEPTH_STENCIL_READ_ONLY_OPTIMAL, {.DEPTH})
                    vk3d_begin_rendering(cmd, w.w, w.h, over[:])
                    vk3d_set_viewport(cmd, w.w, w.h)
                    vk3d_decals_draw(w, cmd, w.hdr.format, w.depth.view)
                    vk.CmdEndRendering(cmd)
                    vk3d_transition(cmd, w.depth.image, &w.depth.layout, .DEPTH_ATTACHMENT_OPTIMAL, {.DEPTH})
                }
                keep := VK3D_Attachment{view = w.depth.view, load = .LOAD, store = .STORE}
                vk3d_begin_rendering(cmd, w.w, w.h, over[:], &keep)
                vk3d_set_viewport(cmd, w.w, w.h)
                for d, i in w.draws { world_draw_lit(w, cmd, d, handles[i], lit, blocks[:], true) }
            }
        }
        vk.CmdEndRendering(cmd)
        vk3d_transition(cmd, w.hdr.image, &w.hdr.layout, .SHADER_READ_ONLY_OPTIMAL)
    }

    vk3d_gputime_mark(w, cmd, "lit")
    // --- motion vectors and the TAA resolve; the later passes read its image ---
    scene := w.hdr.view
    taa_ran := false
    if drawn {
        has_motion := vk3d_motion_draw(w, cmd, &w.camera)
        vk3d_transition(cmd, w.depth.image, &w.depth.layout, .DEPTH_STENCIL_READ_ONLY_OPTIMAL, {.DEPTH})
        vk3d_gputime_mark(w, cmd, "motion")
        vk3d_rt_check_pass(w, cmd)
        vk3d_hiz_build(w, cmd)
        vk3d_gputime_mark(w, cmd, "hiz")
        if clouds_on { vk3d_clouds_pass(w, cmd, blocks[:], true) }
        vk3d_gputime_mark(w, cmd, "clouds")
        if fog_on { vk3d_froxel_pass(w, cmd, blocks[:]) }
        vk3d_gputime_mark(w, cmd, "fog")
        if resolved := vk3d_taa_resolve(w, cmd, &w.camera, has_motion); resolved != 0 { scene, taa_ran = resolved, true }
        vk3d_gputime_mark(w, cmd, "taa")
        scene = vk3d_cine_pass(w, cmd, scene, has_motion)
    } else if clouds_on || w.taa { // nothing drawn (the ring is growing): the jitter moves on, the history starts over
        if clouds_on { vk3d_clouds_pass(w, cmd, blocks[:], false) }
        if w.taa { w.temporal.index += 1 }
        w.temporal.valid = false
        w.hiz.valid = false
    } else {
        w.hiz.valid = false
    }
    vk3d_motion_finish(w)

    composited_out := taa_ran && vk3d_taau_on(w)

    vk3d_gputime_mark(w, cmd, "cine")
    // --- exposure, bloom and AO, in gl3d_end_frame's order ---
    vk3d_post_size(w)
    exposure := w.exposure
    bloom: vk.ImageView
    bloom_norm := f32(1)
    bloom_chain, ao_on: bool
    contact_on := drawn && w.contact_strength > 0 && w.contact_steps > 0 && w.contact_length > 0 && vk3d_post_depth_cam(&w.camera)
    if drawn {
        exposure = vk3d_post_exposure(w, cmd, scene)
        bloom, bloom_norm, bloom_chain = vk3d_post_bloom(w, cmd, scene)
        ao_on = vk3d_post_ssao(w, cmd)
    }

    vk3d_gputime_mark(w, cmd, "bloom+ao")
    // --- composite -> LDR (the uniforms gl3d_end_frame sets, with the passes
    //     that are not ported yet switched off) ---
    {
        p := w.composite
        cam := &w.camera
        // temporal upscaling: the composite runs at the output size, straight into the sharpener's input
        target := composited_out ? &w.upscale.image[0] : &w.ldr
        snap, jit: [2]f32
        if composited_out { snap, jit = {f32(w.w), f32(w.h)}, cam.jitter * 0.5 }
        vk3d_program_set(p, "u_frame", w.frame_num)
        vk3d_program_set(p, "u_depth_snap", snap)
        vk3d_program_set(p, "u_depth_jit", jit)
        vk3d_program_set(p, "u_bloom_enabled", f32(bloom != 0 ? 1 : 0))
        vk3d_program_set(p, "u_bloom_strength", w.bloom_strength)
        vk3d_program_set(p, "u_exposure", exposure)
        vk3d_program_set(p, "u_bloom_mix", bloom_chain ? w.bloom_mix : 0)
        vk3d_program_set(p, "u_bloom_norm", bloom_norm)
        vk3d_program_set(p, "u_lens", vk3d_cine_lens(w))
        vk3d_program_set(p, "u_lut_on", f32(1))
        vk3d_program_set(p, "u_vignette", w.vignette)
        vk3d_program_set(p, "u_saturation", w.saturation)
        vk3d_program_set(p, "u_tonemap", w.tonemap)
        vk3d_program_set(p, "u_grain", w.grain)
        g := w.grade
        vk3d_program_set(p, "u_lift", [3]f32{g.lift.r, g.lift.g, g.lift.b})
        vk3d_program_set(p, "u_gamma", [3]f32{g.gamma.r, g.gamma.g, g.gamma.b})
        vk3d_program_set(p, "u_gain", [3]f32{g.gain.r, g.gain.g, g.gain.b})
        vk3d_program_set(p, "u_shadow_tint", [3]f32{g.shadow_tint.r, g.shadow_tint.g, g.shadow_tint.b})
        vk3d_program_set(p, "u_highlight_tint", [3]f32{g.highlight_tint.r, g.highlight_tint.g, g.highlight_tint.b})
        vk3d_program_set(p, "u_split_balance", g.split_balance)
        vk3d_program_set(p, "u_fxaa", f32(w.fxaa && !taa_ran ? 1 : 0))
        vk3d_program_set(p, "u_ssao", [4]f32{ao_on ? w.ssao_strength : 0, w.ssao_radius, f32(w.ssao_samples), 0})
        vk3d_program_set(p, "u_ao_size", ao_on ? [2]f32{f32(w.post.ao[0].w), f32(w.post.ao[0].h)} : [2]f32{1, 1})
        vk3d_program_set(p, "u_ssao_cam", [4]f32{cam.near_z, cam.far_z, math.tan(cam.fov_y * 0.5), aspect})
        vk3d_program_set(p, "u_contact", [4]f32{contact_on ? w.contact_strength : 0, w.contact_length, f32(w.contact_steps), 0.35})
        sun_view := r3d_dir_to_view(cam, -w.sun.direction)
        vk3d_program_set(p, "u_sun_view", [3]f32{sun_view.x, sun_view.y, sun_view.z})
        vk3d_program_texture(p, "u_scene", scene, target_sampler)
        nearest := vk3d_sampler(r, vk3d_sampler_desc_nearest())
        vk3d_program_texture(p, "u_bloom", bloom, target_sampler)
        vk3d_program_texture(p, "u_ao", ao_on ? w.post.ao[0].view : 0, nearest)
        if w.depth.layout == .DEPTH_STENCIL_READ_ONLY_OPTIMAL { vk3d_program_texture(p, "u_depth", w.depth.view, nearest, .DEPTH_STENCIL_READ_ONLY_OPTIMAL) }
        vk3d_program_texture(p, "u_lut", w.lut.view, target_sampler)

        vk3d_transition(cmd, target.image, &target.layout, .COLOR_ATTACHMENT_OPTIMAL, discard = true)
        color := [1]VK3D_Attachment{{view = target.view, load = .DONT_CARE, store = .STORE}}
        vk3d_begin_rendering(cmd, i32(target.w), i32(target.h), color[:])
        vk3d_set_viewport(cmd, i32(target.w), i32(target.h))
        state := VK3D_Pipeline_State{color_count = 1, vertex = .Post}
        state.color_formats[0] = target.format
        if drawn { vk3d_program_draw(r, cmd, p, state, blocks[:], 6) }
        vk.CmdEndRendering(cmd)
    }

    vk3d_gputime_mark(w, cmd, "composite")
    // --- LDR (upscaled) -> swapchain, flipped upright ---
    {
        present := vk3d_upscale_on(w) ? vk3d_upscale_pass(w, cmd, composited_out) : &w.ldr
        swap := r.swap_images[r.swap_image_index]
        swap_layout := &r.swap_layouts[r.swap_image_index]
        vk3d_transition(cmd, present.image, &present.layout, .TRANSFER_SRC_OPTIMAL)
        // the image's first use this frame: after the acquire the submit waits for
        vk3d_transition(cmd, swap, swap_layout, .TRANSFER_DST_OPTIMAL, discard = true, src_stage = {.COLOR_ATTACHMENT_OUTPUT})
        blit := vk.ImageBlit{
            srcSubresource = {aspectMask = {.COLOR}, layerCount = 1},
            srcOffsets     = {{0, i32(present.h), 0}, {i32(present.w), 0, 1}},
            dstSubresource = {aspectMask = {.COLOR}, layerCount = 1},
            dstOffsets     = {{0, 0, 0}, {i32(r.swap_extent.width), i32(r.swap_extent.height), 1}},
        }
        vk.CmdBlitImage(cmd, present.image, .TRANSFER_SRC_OPTIMAL, swap, .TRANSFER_DST_OPTIMAL, 1, &blit, .NEAREST)
    }
    vk3d_gputime_mark(w, cmd, "present")
    capturing := vk3d_capture_record(r, cmd)
    vk3d_frame_submit(r, capturing)
    return true
}
