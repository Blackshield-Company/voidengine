package voidengine

// Vulkan port, M4: the hierarchical depth pyramid, the counterpart of
// gl3d_hiz.odin with its two compute programs. After the scene is drawn its
// depth is reduced into an RG32F mip chain (r the farthest depth of a block,
// g the nearest), kept with the view-projection it was drawn with; the next
// frame's instance cull (vk3d_cull.odin) tests against it.
//
//   w.hiz.enabled = true // with w.gpu_cull: occlusion culling

import "core:math/linalg"
import vk "vendor:vulkan"

VK3D_Hiz :: struct {
    enabled: bool, // the GPU cull tests against it
    ssr:     bool, // screen-space reflections march it (set each frame by vk3d_ssr_gi_update)
    valid:   bool,                 // image holds an earlier frame's pyramid
    image:   VK3D_Image,           // RG32F, `levels` mips
    views:   [dynamic]vk.ImageView, // one per level, for the reduction
    size:    [2]i32,               // level 0
    levels:  i32,
    vp:      linalg.Matrix4f32,
    cam_pos: [3]f32,
    first, reduce: ^VK3D_Program,
    failed:  bool,
}

@(private)
vk3d_hiz_targets_free :: proc(r: ^VK3D_Renderer, H: ^VK3D_Hiz) {
    for v in H.views { vk.DestroyImageView(r.device, v, nil) }
    if len(H.views) > 0 { vk3d_descriptors_invalidate(r) }
    clear(&H.views)
    vk3d_image_destroy(r, &H.image)
    H.valid = false
}

@(private)
vk3d_hiz_free :: proc(r: ^VK3D_Renderer, H: ^VK3D_Hiz) {
    vk3d_hiz_targets_free(r, H)
    vk3d_program_destroy(r, H.first)
    vk3d_program_destroy(r, H.reduce)
    delete(H.views)
    H^ = {}
}

@(private="file")
hiz_ready :: proc(w: ^VK3D_World) -> bool {
    r, H := w.r, &w.hiz
    if H.first == nil {
        H.first = vk3d_program_create(r, {name = "hiz_init", comp = HIZ_INIT_COMP})
        H.reduce = vk3d_program_create(r, {name = "hiz_reduce", comp = HIZ_REDUCE_COMP})
        if H.first == nil || H.reduce == nil { return false }
    }
    if H.image.image != 0 { return true } // dropped with the world's targets when the size changes
    H.size = {max((w.w + 1) / 2, 1), max((w.h + 1) / 2, 1)}
    H.levels = r3d_hiz_levels(H.size.x, H.size.y)
    ok: bool
    // transfer source: vk3d_image_create asks for it with mips
    H.image, ok = vk3d_image_create(r, u32(H.size.x), u32(H.size.y), 1, .R32G32_SFLOAT, {.STORAGE, .SAMPLED, .TRANSFER_SRC}, mips = u32(H.levels))
    if !ok { return false }
    for l in 0 ..< H.levels {
        view: vk.ImageView
        ci := vk.ImageViewCreateInfo{
            sType = .IMAGE_VIEW_CREATE_INFO, image = H.image.image, viewType = .D2, format = H.image.format,
            subresourceRange = {aspectMask = {.COLOR}, baseMipLevel = u32(l), levelCount = 1, layerCount = 1},
        }
        if vk.CreateImageView(r.device, &ci, nil, &view) != .SUCCESS { return false }
        append(&H.views, view)
    }
    return true
}

// Build the pyramid from this frame's depth, which must be readable.
@(private)
vk3d_hiz_build :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer) {
    r, H := w.r, &w.hiz
    if !(H.enabled || H.ssr) || H.failed || w.camera.ortho_height > 0 { H.valid = false; return }
    if !hiz_ready(w) {
        report_eprintln("vk3d_hiz: the depth pyramid failed to start; no occlusion culling")
        H.failed, H.valid = true, false
        return
    }
    vk3d_transition(cmd, H.image.image, &H.image.layout, .GENERAL, discard = true)
    src := [2]i32{w.w, w.h}
    vk3d_program_set_raw(H.first, "u_src_size", "ivec2", &src, size_of(src))
    vk3d_program_texture(H.first, "u_depth", w.depth.view, vk3d_sampler(r, vk3d_sampler_desc_nearest()), .DEPTH_STENCIL_READ_ONLY_OPTIMAL)
    vk3d_program_image(H.first, "u_dst", H.views[0])
    ok := vk3d_program_dispatch(r, cmd, H.first, nil, u32(H.size.x + 7) / 8, u32(H.size.y + 7) / 8, 1)
    for l in 1 ..< H.levels {
        if !ok { break }
        b := vk.MemoryBarrier2{
            sType = .MEMORY_BARRIER_2, srcStageMask = {.COMPUTE_SHADER}, srcAccessMask = {.SHADER_STORAGE_WRITE},
            dstStageMask = {.COMPUTE_SHADER}, dstAccessMask = {.SHADER_STORAGE_READ, .SHADER_STORAGE_WRITE},
        }
        dep := vk.DependencyInfo{sType = .DEPENDENCY_INFO, memoryBarrierCount = 1, pMemoryBarriers = &b}
        vk.CmdPipelineBarrier2(cmd, &dep)
        lw, lh := max(H.size.x >> u32(l), 1), max(H.size.y >> u32(l), 1)
        vk3d_program_image(H.reduce, "u_src", H.views[l - 1])
        vk3d_program_image(H.reduce, "u_dst", H.views[l])
        ok = vk3d_program_dispatch(r, cmd, H.reduce, nil, u32(lw + 7) / 8, u32(lh + 7) / 8, 1)
    }
    vk3d_transition(cmd, H.image.image, &H.image.layout, .SHADER_READ_ONLY_OPTIMAL)
    H.vp = r3d_camera_view_proj(&w.camera, f32(w.w) / f32(max(w.h, 1)), false) // jittered, as the depth was drawn
    H.cam_pos = w.camera.position
    H.valid = ok
}
