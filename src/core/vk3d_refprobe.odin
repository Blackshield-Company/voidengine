package voidengine

// Vulkan port, M2: baked local reflection probes, the Vulkan side of
// gl3d_env_set_reflection_probe (gl3d_refprobe.odin). Each slot holds a cube
// prefiltered by GL's own shader; the lit programs blend them by influence
// with GL's lighting code. Live (captured) probes: vk3d_refprobe_live.odin.
//
//   vk3d_world_set_reflection_probe(world, 0, &probe, model)   // nil clears the slot

import "core:math/linalg"
import vk "vendor:vulkan"

VK3D_Refprobes :: struct {
    cube: [GL3D_ENV_REFPROBES]VK3D_Image, // RGBA16F, GGX mips
    prog: ^VK3D_Program,
    // what the Env block takes, as gl3d fills it
    inv:      [GL3D_ENV_REFPROBES]linalg.Matrix4f32,
    box_min:  [GL3D_ENV_REFPROBES][4]f32,
    box_max:  [GL3D_ENV_REFPROBES][4]f32,
    center:   [GL3D_ENV_REFPROBES][4]f32,
    max_mip:  f32,
}

vk3d_refprobes_free :: proc(r: ^VK3D_Renderer, P: ^VK3D_Refprobes) {
    for &c in P.cube { vk3d_image_destroy(r, &c) }
    vk3d_program_destroy(r, P.prog)
    P^ = {}
}

// Record the GGX prefilter of the cube behind `src` (face size n, with a mip
// chain) into `cube`: level m holds roughness m / (mips - 1). views: cube's
// faces per level (m * 6 + f). Leaves cube readable by shaders.
vk3d_refprobe_prefilter :: proc(
    r: ^VK3D_Renderer, cmd: vk.CommandBuffer, prog: ^VK3D_Program, src: vk.ImageView, cube: ^VK3D_Image, views: []vk.ImageView, n, mips: int,
) -> bool {
    sd := VK3D_Sampler_Desc{mag = .LINEAR, min = .LINEAR, mip = .LINEAR, wrap_u = .CLAMP_TO_EDGE, wrap_v = .CLAMP_TO_EDGE, wrap_w = .CLAMP_TO_EDGE, max_lod = 16}
    vk3d_program_texture(prog, "u_src", src, vk3d_sampler(r, sd))
    vk3d_program_set(prog, "u_src_size", f32(n))
    state := VK3D_Pipeline_State{color_count = 1, vertex = .Post}
    state.color_formats[0] = cube.format
    vk3d_transition(cmd, cube.image, &cube.layout, .COLOR_ATTACHMENT_OPTIMAL, discard = true)
    drawn := true
    for m in 0 ..< mips {
        s := i32(n >> uint(m))
        vk3d_program_set(prog, "u_rough", mips > 1 ? f32(m) / f32(mips - 1) : 0)
        for f in 0 ..< 6 {
            color := [1]VK3D_Attachment{{view = views[m * 6 + f], load = .DONT_CARE, store = .STORE}}
            vk3d_begin_rendering(cmd, s, s, color[:])
            vk3d_set_viewport(cmd, s, s)
            vk3d_program_set(prog, "u_face", i32(f))
            drawn &&= vk3d_program_draw(r, cmd, prog, state, nil, 6)
            vk.CmdEndRendering(cmd)
        }
    }
    vk3d_transition(cmd, cube.image, &cube.layout, .SHADER_READ_ONLY_OPTIMAL)
    return drawn
}

// Upload probe p into slot (0 ..< GL3D_ENV_REFPROBES), placed in the world by
// `model` (probe space -> world, rigid). fade: metres outside the box over
// which the influence falls to 0; intensity scales its radiance. nil clears
// the slot. Waits for the GPU.
vk3d_world_set_reflection_probe :: proc(
    w: ^VK3D_World, slot: int, p: ^R3D_Reflection_Probe, model := linalg.MATRIX4F32_IDENTITY, fade: f32 = 0.3, intensity: f32 = 1,
) -> bool {
    if slot < 0 || slot >= GL3D_ENV_REFPROBES { return false }
    r, P := w.r, &w.refprobes
    vk.DeviceWaitIdle(r.device)
    vk3d_image_destroy(r, &P.cube[slot])
    P.box_min[slot] = {}
    if p == nil { return true }
    if p.size <= 0 { return false }
    n := p.size
    for f in 0 ..< 6 { if len(p.data[f]) < n * n * 4 { return false } }
    if P.prog == nil {
        P.prog = vk3d_program_create(r, {name = "refprobe_prefilter", vert = GL3D_POST_VERT, frag = GL3D_REFPROBE_PREFILTER_FRAG})
        if P.prog == nil { report_eprintln("vk3d_refprobe: prefilter program failed"); return false }
    }
    // source: the traced faces with a box-filtered mip chain
    face := n * n * 4
    half := make([]f16, face * 6)
    defer delete(half)
    for f in 0 ..< 6 {
        for i in 0 ..< face { half[f * face + i] = f16(p.data[f][i]) }
    }
    src, src_ok := vk3d_image_create(
        r, u32(n), u32(n), 1, .R16G16B16A16_SFLOAT, {.SAMPLED, .TRANSFER_DST, .TRANSFER_SRC}, kind = .Cube, mips = vk3d_mip_count(u32(n), u32(n)),
    )
    defer vk3d_image_destroy(r, &src)
    if !src_ok || !vk3d_image_upload(r, &src, (cast([^]u8)raw_data(half))[:len(half) * size_of(f16)]) { return false }

    mips := GL3D_REFPROBE_MIPS
    for (n >> uint(mips - 1)) < 4 && mips > 1 { mips -= 1 }
    cube, cube_ok := vk3d_image_create(r, u32(n), u32(n), 1, .R16G16B16A16_SFLOAT, {.SAMPLED, .COLOR_ATTACHMENT}, kind = .Cube, mips = u32(mips))
    if !cube_ok { return false }
    views: [GL3D_REFPROBE_MIPS * 6]vk.ImageView
    defer for v in views {
        if v != 0 { vk.DestroyImageView(r.device, v, nil) }
    }
    for m in 0 ..< mips {
        for f in 0 ..< 6 {
            vci := vk.ImageViewCreateInfo{
                sType            = .IMAGE_VIEW_CREATE_INFO,
                image            = cube.image,
                viewType         = .D2,
                format           = cube.format,
                subresourceRange = {aspectMask = {.COLOR}, baseMipLevel = u32(m), levelCount = 1, baseArrayLayer = u32(f), layerCount = 1},
            }
            if vk.CreateImageView(r.device, &vci, nil, &views[m * 6 + f]) != .SUCCESS { vk3d_image_destroy(r, &cube); return false }
        }
    }
    prog := P.prog
    cmd := vk3d_begin_one_shot(r)
    drawn := vk3d_refprobe_prefilter(r, cmd, prog, src.view, &cube, views[:mips * 6], n, mips)
    vk3d_end_one_shot(r, cmd)
    vk3d_program_texture(prog, "u_src", 0, 0) // the source goes away with this call
    if !drawn { vk3d_image_destroy(r, &cube); return false }
    P.cube[slot] = cube
    P.inv[slot] = linalg.matrix4_inverse(model)
    P.box_min[slot] = {p.box_min.x, p.box_min.y, p.box_min.z, 1}
    P.box_max[slot] = {p.box_max.x, p.box_max.y, p.box_max.z, fade}
    P.center[slot] = {p.center.x, p.center.y, p.center.z, intensity}
    P.max_mip = f32(mips - 1)
    return true
}
