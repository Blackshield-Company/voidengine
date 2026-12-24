package voidengine

// Vulkan port, M3: upscaling, the counterpart of gl3d_upscale.odin with its
// shaders. The world renders at `scale` of the output size; the composite is
// brought up with Lanczos-2 and sharpened (RCAS), or with `temporal` and TAA
// on the resolve itself reconstructs the output size and only the sharpening
// is left.
//
//   vk3d_world_set_upscale(w, R3D_UPSCALE_QUALITY, temporal = true)

import "core:math"
import vk "vendor:vulkan"

VK3D_Upscale :: struct {
    scale:     f32,  // internal size / output size; 0 or 1: off
    sharpness: f32,  // RCAS strength in stops (0 = strongest, 2 = mild)
    temporal:  bool, // TAA resolves straight to the output size
    up, sharp: ^VK3D_Program,
    image:     [2]VK3D_Image, // upsampled, sharpened
    failed:    bool,
    now_temporal: bool, // what the targets were made for
}

// Render the world at `scale` of the window's size and upscale it; 1 turns
// it off. sharpness: RCAS in stops, as gl3d_set_upscale.
vk3d_world_set_upscale :: proc(w: ^VK3D_World, scale: f32, sharpness: f32 = 0.25, temporal := false) {
    U := &w.upscale
    U.scale, U.sharpness, U.temporal = scale, sharpness, temporal
}

@(private)
vk3d_upscale_on :: proc(w: ^VK3D_World) -> bool {
    return w.upscale.scale > 0 && w.upscale.scale < 1 && !w.upscale.failed
}

// Whether TAA resolves at the output size.
@(private)
vk3d_taau_on :: proc(w: ^VK3D_World) -> bool {
    return vk3d_upscale_on(w) && w.upscale.temporal && w.taa && !w.temporal.failed
}

// The size the world should render at for this output size.
@(private)
vk3d_upscale_internal :: proc(w: ^VK3D_World, out_w, out_h: i32) -> (iw, ih: i32) {
    if !vk3d_upscale_on(w) { return out_w, out_h }
    return max(i32(math.round(f32(out_w) * w.upscale.scale)), 1), max(i32(math.round(f32(out_h) * w.upscale.scale)), 1)
}

@(private)
vk3d_upscale_targets_free :: proc(r: ^VK3D_Renderer, U: ^VK3D_Upscale) {
    for &i in U.image { vk3d_image_destroy(r, &i) }
}

@(private)
vk3d_upscale_free :: proc(r: ^VK3D_Renderer, U: ^VK3D_Upscale) {
    vk3d_upscale_targets_free(r, U)
    vk3d_program_destroy(r, U.up)
    vk3d_program_destroy(r, U.sharp)
    U^ = {}
}

// Programs and output-size images, before the frame uses them. False: off.
@(private)
vk3d_upscale_ready :: proc(w: ^VK3D_World) -> bool {
    r, U := w.r, &w.upscale
    if !vk3d_upscale_on(w) { return false }
    if U.up == nil {
        U.up = vk3d_program_create(r, {name = "upscale", vert = GL3D_POST_VERT, frag = GL3D_UPSCALE_FRAG})
        U.sharp = vk3d_program_create(r, {name = "rcas", vert = GL3D_POST_VERT, frag = GL3D_RCAS_FRAG})
        if U.up == nil || U.sharp == nil { report_eprintln("vk3d_upscale: programs failed"); U.failed = true; return false }
    }
    if U.image[0].image == 0 {
        for &i in U.image {
            ok: bool
            i, ok = vk3d_image_create(r, u32(w.out_w), u32(w.out_h), 1, .R8G8B8A8_UNORM, {.COLOR_ATTACHMENT, .SAMPLED, .TRANSFER_SRC})
            if !ok { U.failed = true; return false }
        }
    }
    return true
}

// The composite (internal size, or image[0] when temporal) -> the image to present.
@(private)
vk3d_upscale_pass :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, composited_out: bool) -> ^VK3D_Image {
    r, U := w.r, &w.upscale
    nearest := vk3d_sampler(r, vk3d_sampler_desc_nearest())
    if !composited_out {
        vk3d_transition(cmd, w.ldr.image, &w.ldr.layout, .SHADER_READ_ONLY_OPTIMAL)
        vk3d_program_texture(U.up, "u_src", w.ldr.view, nearest)
        vk3d_post_draw(r, cmd, U.up, &U.image[0])
    } else {
        vk3d_transition(cmd, U.image[0].image, &U.image[0].layout, .SHADER_READ_ONLY_OPTIMAL)
    }
    vk3d_program_set(U.sharp, "u_sharp", math.pow(2, -max(U.sharpness, 0)))
    vk3d_program_texture(U.sharp, "u_src", U.image[0].view, nearest)
    vk3d_post_draw(r, cmd, U.sharp, &U.image[1])
    return &U.image[1]
}
