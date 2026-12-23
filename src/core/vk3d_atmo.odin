package voidengine

// Vulkan port, M2: the physically based sky, the Vulkan side of gl3d_atmo.odin.
// The same three fragment passes fill the same three RGBA16F LUTs:
// transmittance and multiscatter once, the sky view every frame. They are
// recorded into the frame's command buffer, outside any rendering pass.

import "core:math"
import vk "vendor:vulkan"

VK3D_Atmo :: struct {
    trans, ms, sky:                VK3D_Image,
    trans_prog, ms_prog, sky_prog: ^VK3D_Program,
    ready, failed:                 bool,
}

@(private)
vk3d_atmo_free :: proc(r: ^VK3D_Renderer, A: ^VK3D_Atmo) {
    vk3d_program_destroy(r, A.trans_prog)
    vk3d_program_destroy(r, A.ms_prog)
    vk3d_program_destroy(r, A.sky_prog)
    vk3d_image_destroy(r, &A.trans)
    vk3d_image_destroy(r, &A.ms)
    vk3d_image_destroy(r, &A.sky)
    A^ = {}
}

@(private="file")
atmo_draw_into :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, p: ^VK3D_Program, img: ^VK3D_Image) -> bool {
    vk3d_transition(cmd, img.image, &img.layout, .COLOR_ATTACHMENT_OPTIMAL, discard = true)
    color := [1]VK3D_Attachment{{view = img.view, load = .DONT_CARE, store = .STORE}}
    vk3d_begin_rendering(cmd, i32(img.w), i32(img.h), color[:])
    vk3d_set_viewport(cmd, i32(img.w), i32(img.h))
    state := VK3D_Pipeline_State{color_count = 1, vertex = .Post}
    state.color_formats[0] = img.format
    ok := vk3d_program_draw(r, cmd, p, state, nil, 6)
    vk.CmdEndRendering(cmd)
    vk3d_transition(cmd, img.image, &img.layout, .SHADER_READ_ONLY_OPTIMAL)
    return ok
}

// Render the sky-view LUT for the camera altitude (km) and the sun direction
// (towards the sun, world space, y up); on the first call also the two static
// LUTs. False (the sky stays analytic) on failure. Call outside a rendering
// pass; bind A.sky as u_skyview afterwards.
@(private)
vk3d_atmo_update :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, A: ^VK3D_Atmo, cam_km: f32, to_sun: [3]f32) -> bool {
    if A.failed { return false }
    sampler := vk3d_sampler(r, vk3d_sampler_desc_target()) // GL: linear, clamped, no mips
    if A.trans_prog == nil {
        A.trans_prog = vk3d_program_create(r, {name = "atmo_trans", vert = GL3D_POST_VERT, frag = GL3D_ATMO_TRANS_FRAG})
        A.ms_prog = vk3d_program_create(r, {name = "atmo_ms", vert = GL3D_POST_VERT, frag = GL3D_ATMO_MS_FRAG})
        A.sky_prog = vk3d_program_create(r, {name = "atmo_sky", vert = GL3D_POST_VERT, frag = GL3D_ATMO_SKY_FRAG})
        target :: proc(r: ^VK3D_Renderer, w, h: u32) -> (VK3D_Image, bool) {
            return vk3d_image_create(r, w, h, 1, .R16G16B16A16_SFLOAT, {.COLOR_ATTACHMENT, .SAMPLED})
        }
        ok1, ok2, ok3: bool
        A.trans, ok1 = target(r, GL3D_ATMO_TRANS_W, GL3D_ATMO_TRANS_H)
        A.ms, ok2 = target(r, GL3D_ATMO_MS, GL3D_ATMO_MS)
        A.sky, ok3 = target(r, GL3D_ATMO_SKY_W, GL3D_ATMO_SKY_H)
        if A.trans_prog == nil || A.ms_prog == nil || A.sky_prog == nil || !ok1 || !ok2 || !ok3 {
            report_eprintln("vk3d_atmo: programs failed, analytic sky")
            A.failed = true
            return false
        }
    }
    if !A.ready {
        if !atmo_draw_into(r, cmd, A.trans_prog, &A.trans) { return false }
        vk3d_program_texture(A.ms_prog, "u_trans", A.trans.view, sampler)
        if !atmo_draw_into(r, cmd, A.ms_prog, &A.ms) { return false }
        vk3d_program_texture(A.sky_prog, "u_trans", A.trans.view, sampler)
        vk3d_program_texture(A.sky_prog, "u_ms", A.ms.view, sampler)
        A.ready = true
    }
    l := math.sqrt(to_sun.x * to_sun.x + to_sun.y * to_sun.y + to_sun.z * to_sun.z)
    el := l > 0 ? math.asin(max(min(to_sun.y / l, 1), -1)) : 0
    vk3d_program_set(A.sky_prog, "u_cam_km", cam_km)
    vk3d_program_set(A.sky_prog, "u_sun_el", el)
    return atmo_draw_into(r, cmd, A.sky_prog, &A.sky)
}
