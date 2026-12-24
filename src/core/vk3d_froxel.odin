package voidengine

// Vulkan port, M4: froxel volumetric fog, gl3d_froxel.odin's three programs.
// Runs when the look has fog (world.env.vol_density) and the cascades are on,
// after the lit scene and before the TAA resolve. When it cannot start, the
// lit programs march the fog per pixel, as on GL.

import "core:math"
import vk "vendor:vulkan"

VK3D_Froxel :: struct {
    inject, integrate, apply: ^VK3D_Program,
    vol, acc: VK3D_Image, // RGBA16F 3D: per froxel (scatter, extinction); integrated (in-scatter, transmittance)
    frame:    u32,        // the jitter's phase: every frame with fog, drawn or not
    failed:   bool,
}

@(private)
vk3d_froxel_free :: proc(r: ^VK3D_Renderer, F: ^VK3D_Froxel) {
    vk3d_program_destroy(r, F.inject)
    vk3d_program_destroy(r, F.integrate)
    vk3d_program_destroy(r, F.apply)
    vk3d_image_destroy(r, &F.vol)
    vk3d_image_destroy(r, &F.acc)
    F^ = {}
}

// Whether this frame's fog runs here. Creates the programs and volumes on
// first use; the inject program then shades with the environment.
@(private)
vk3d_froxel_on :: proc(w: ^VK3D_World) -> bool {
    r, F := w.r, &w.froxel
    if !w.shadows || w.env.vol_density <= 0 || F.failed || !vk3d_post_depth_cam(&w.camera) { return false }
    if F.inject != nil { return true }
    F.inject = vk3d_program_create(r, {name = "froxel_inject", comp = GL3D_FROXEL_INJECT_COMP})
    F.integrate = vk3d_program_create(r, {name = "froxel_integrate", comp = GL3D_FROXEL_INTEGRATE_COMP})
    F.apply = vk3d_program_create(r, {name = "froxel_apply", vert = GL3D_POST_VERT, frag = GL3D_FROXEL_APPLY_FRAG})
    ok_v, ok_a: bool
    F.vol, ok_v = vk3d_image_create(r, GL3D_FROXEL_X, GL3D_FROXEL_Y, GL3D_FROXEL_Z, .R16G16B16A16_SFLOAT, {.STORAGE})
    F.acc, ok_a = vk3d_image_create(r, GL3D_FROXEL_X, GL3D_FROXEL_Y, GL3D_FROXEL_Z, .R16G16B16A16_SFLOAT, {.STORAGE, .SAMPLED})
    if F.inject == nil || F.integrate == nil || F.apply == nil || !ok_v || !ok_a {
        report_eprintln("vk3d: froxel fog failed to start; fog is marched per pixel")
        vk3d_froxel_free(r, F)
        F.failed = true
        return false
    }
    return true
}

// Add the fog's in-scatter to the lit scene; the depth must be readable.
@(private)
vk3d_froxel_pass :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, blocks: []VK3D_Block_Bind) {
    r, F, cam := w.r, &w.froxel, &w.camera
    right, up, fwd := r3d_camera_basis(cam)
    th := math.tan(cam.fov_y * 0.5)
    p := F.inject
    vk3d_program_set(p, "u_cam_right", right)
    vk3d_program_set(p, "u_cam_up", up)
    vk3d_program_set(p, "u_cam_fwd", fwd)
    vk3d_program_set(p, "u_tan", [2]f32{th * f32(w.w) / f32(max(w.h, 1)), th})
    vk3d_program_set(p, "u_jitter", w.taa ? fract_f32(f32(F.frame) * 0.618034) : 0.5)
    vk3d_program_set(p, "u_light_scale", w.env.vol_light > 0 ? w.env.vol_light : 1)
    if w.lights.culled == 0 { // no light list this frame: the block says so, but a dispatch needs the buffers bound
        vk3d_program_storage(p, "VeLights", r.prog.zero, 0, VK3D_ZERO_BYTES)
        vk3d_program_storage(p, "VeGrid", r.prog.zero, 0, VK3D_ZERO_BYTES)
    }
    vk3d_transition(cmd, F.vol.image, &F.vol.layout, .GENERAL, discard = true)
    vk3d_transition(cmd, F.acc.image, &F.acc.layout, .GENERAL, discard = true)
    vk3d_program_image(p, "u_vol", F.vol.view)
    if !vk3d_program_dispatch(r, cmd, p, blocks, (GL3D_FROXEL_X + 7) / 8, (GL3D_FROXEL_Y + 7) / 8, GL3D_FROXEL_Z) { return }
    b := vk.MemoryBarrier2{
        sType = .MEMORY_BARRIER_2, srcStageMask = {.COMPUTE_SHADER}, srcAccessMask = {.SHADER_STORAGE_WRITE},
        dstStageMask = {.COMPUTE_SHADER}, dstAccessMask = {.SHADER_STORAGE_READ},
    }
    dep := vk.DependencyInfo{sType = .DEPENDENCY_INFO, memoryBarrierCount = 1, pMemoryBarriers = &b}
    vk.CmdPipelineBarrier2(cmd, &dep)
    vk3d_program_image(F.integrate, "u_vol", F.vol.view)
    vk3d_program_image(F.integrate, "u_acc", F.acc.view)
    if !vk3d_program_dispatch(r, cmd, F.integrate, nil, (GL3D_FROXEL_X + 7) / 8, (GL3D_FROXEL_Y + 7) / 8, 1) { return }
    vk3d_transition(cmd, F.acc.image, &F.acc.layout, .SHADER_READ_ONLY_OPTIMAL)

    a := F.apply
    vk3d_program_set(a, "u_near_far", [2]f32{cam.near_z, cam.far_z})
    vk3d_program_set(a, "u_frame", w.taa ? f32(F.frame & 255) : 0)
    vk3d_program_texture(a, "u_acc", F.acc.view, vk3d_sampler(r, vk3d_sampler_desc_target()))
    vk3d_program_texture(a, "u_depth", w.depth.view, vk3d_sampler(r, vk3d_sampler_desc_nearest()), .DEPTH_STENCIL_READ_ONLY_OPTIMAL)
    vk3d_post_draw(r, cmd, a, &w.hdr, .Additive)
}
