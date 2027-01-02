package voidengine

// Vulkan port, M2: image-based lighting from an HDRI, the Vulkan side of
// gl3d_ibl.odin. The CPU half is shared (sun clamp, yaw, SH9); the specular
// cube is prefiltered by the same fragment shader, one draw per face and mip,
// in a command buffer of its own at load.

import "core:math"
import vk "vendor:vulkan"

VK3D_Ibl :: struct {
    ok:        bool,
    cube:      VK3D_Image, // RGBA16F, GL3D_IBL_CUBE^2, GL3D_IBL_MIPS levels
    sh:        R3D_SH9,
    rot:       f32,
    sun_img:   [3]f32,
    clamp_lum: f32,
}

// Light the world from a Radiance .hdr (gl3d_env_load_hdri).
vk3d_world_load_hdri :: proc(w: ^VK3D_World, path: string, sun_direction: [3]f32) -> bool {
    img, ok := r3d_hdr_load(path)
    if !ok { return false }
    defer r3d_hdr_destroy(&img)
    return vk3d_world_set_hdri(w, &img, sun_direction)
}

// The same from an image already in memory (gl3d_env_set_hdri). The image's
// sun disc is clamped in place.
vk3d_world_set_hdri :: proc(w: ^VK3D_World, img: ^R3D_Hdr_Image, sun_direction: [3]f32) -> bool {
    r := w.r
    vk.DeviceWaitIdle(r.device) // the prefilter draws borrow the current frame's ring and descriptor pool
    vk3d_world_free_hdri(w)
    if img.width <= 0 || img.height <= 0 || len(img.pixels) < img.width * img.height * 3 { return false }
    to_sun := -sun_direction
    sun_img := r3d_hdr_sun_dir(img)
    rot := math.atan2(sun_img.z, sun_img.x) - math.atan2(to_sun.z, to_sun.x)
    lim := r3d_hdr_clamp_hotspots(img, 24)
    ibl := &w.ibl
    ibl.sh = r3d_sh9_from_equirect(img, rot, 4)
    ibl.rot = rot
    ibl.sun_img = sun_img
    ibl.clamp_lum = lim

    if w.ibl_prefilter == nil {
        w.ibl_prefilter = vk3d_program_create(r, {name = "ibl_prefilter", vert = GL3D_POST_VERT, frag = GL3D_IBL_PREFILTER_FRAG})
        if w.ibl_prefilter == nil { report_eprintln("vk3d_ibl: prefilter program failed"); return false }
    }
    p := w.ibl_prefilter

    // the equirect with its mip chain (GL: RGB16F + GenerateMipmap)
    sw, sh := u32(img.width), u32(img.height)
    half := make([]f16, img.width * img.height * 4)
    defer delete(half)
    for i in 0 ..< img.width * img.height {
        half[i * 4 + 0] = f16(img.pixels[i * 3 + 0])
        half[i * 4 + 1] = f16(img.pixels[i * 3 + 1])
        half[i * 4 + 2] = f16(img.pixels[i * 3 + 2])
        half[i * 4 + 3] = 1
    }
    src, src_ok := vk3d_image_create(r, sw, sh, 1, .R16G16B16A16_SFLOAT, {.SAMPLED, .TRANSFER_DST, .TRANSFER_SRC}, mips = vk3d_mip_count(sw, sh))
    defer vk3d_image_destroy(r, &src)
    if !src_ok || !vk3d_image_upload(r, &src, (cast([^]u8)raw_data(half))[:len(half) * size_of(f16)]) { return false }

    cube_ok: bool
    ibl.cube, cube_ok = vk3d_image_create(
        r, GL3D_IBL_CUBE, GL3D_IBL_CUBE, 1, .R16G16B16A16_SFLOAT, {.SAMPLED, .COLOR_ATTACHMENT}, kind = .Cube, mips = GL3D_IBL_MIPS,
    )
    if !cube_ok { vk3d_world_free_hdri(w); return false }
    views: [GL3D_IBL_MIPS * 6]vk.ImageView
    defer for v in views {
        if v != 0 { vk.DestroyImageView(r.device, v, nil) }
    }
    for m in 0 ..< GL3D_IBL_MIPS {
        for f in 0 ..< 6 {
            vci := vk.ImageViewCreateInfo{
                sType            = .IMAGE_VIEW_CREATE_INFO,
                image            = ibl.cube.image,
                viewType         = .D2,
                format           = ibl.cube.format,
                subresourceRange = {aspectMask = {.COLOR}, baseMipLevel = u32(m), levelCount = 1, baseArrayLayer = u32(f), layerCount = 1},
            }
            if vk.CreateImageView(r.device, &vci, nil, &views[m * 6 + f]) != .SUCCESS { vk3d_world_free_hdri(w); return false }
        }
    }

    // GL's sampler for the source: trilinear, repeating around, clamped at the poles
    sd := VK3D_Sampler_Desc{mag = .LINEAR, min = .LINEAR, mip = .LINEAR, wrap_u = .REPEAT, wrap_v = .CLAMP_TO_EDGE, wrap_w = .CLAMP_TO_EDGE, max_lod = 16}
    vk3d_program_texture(p, "u_equirect", src.view, vk3d_sampler(r, sd))
    vk3d_program_set(p, "u_rot", rot)
    vk3d_program_set(p, "u_src_size", [2]f32{f32(img.width), f32(img.height)})
    state := VK3D_Pipeline_State{color_count = 1, vertex = .Post}
    state.color_formats[0] = ibl.cube.format

    cmd := vk3d_begin_one_shot(r)
    vk3d_transition(cmd, ibl.cube.image, &ibl.cube.layout, .COLOR_ATTACHMENT_OPTIMAL, discard = true)
    drawn := true
    for m in 0 ..< GL3D_IBL_MIPS {
        s := i32(GL3D_IBL_CUBE >> uint(m))
        vk3d_program_set(p, "u_rough", f32(m) / f32(GL3D_IBL_MIPS - 1))
        for f in 0 ..< 6 {
            color := [1]VK3D_Attachment{{view = views[m * 6 + f], load = .DONT_CARE, store = .STORE}}
            vk3d_begin_rendering(cmd, s, s, color[:])
            vk3d_set_viewport(cmd, s, s)
            vk3d_program_set(p, "u_face", i32(f))
            drawn &&= vk3d_program_draw(r, cmd, p, state, nil, 6)
            vk.CmdEndRendering(cmd)
        }
    }
    vk3d_transition(cmd, ibl.cube.image, &ibl.cube.layout, .SHADER_READ_ONLY_OPTIMAL)
    vk3d_end_one_shot(r, cmd)
    if !drawn { vk3d_world_free_hdri(w); return false }
    ibl.ok = true
    return true
}

vk3d_world_free_hdri :: proc(w: ^VK3D_World) {
    if w.ibl.cube.image != 0 {
        vk.DeviceWaitIdle(w.r.device) // a frame in flight may still sample it
        vk3d_image_destroy(w.r, &w.ibl.cube)
    }
    if w.pbr.prog != nil { vk3d_program_texture(w.pbr.prog, "u_ibl", 0, 0) } // back to the black cube
    w.ibl = {}
}
