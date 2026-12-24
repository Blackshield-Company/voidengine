package voidengine

// Vulkan port, M2: the impostor bake (gl3d_impostor.odin) on Vulkan. Same
// shaders, same views, the same atlas rows as GL reads them back, and the
// shared CPU half (r3d_impostor_append), so a model gets the same far level
// on both backends.
//
//   if vk3d_impostor_bake(r, &model, 3, 256, u8(lods + 1)) { lods += 1 }
//   vm, ok := vk3d_model_upload(r, &model)

import "core:math"
import "core:math/linalg"
import "core:mem"
import vk "vendor:vulkan"

// Render `m` from `views` directions and append the impostor to it at LOD
// `lod` (see gl3d_impostor_bake). Call before vk3d_model_upload; waits for
// the GPU.
vk3d_impostor_bake :: proc(r: ^VK3D_Renderer, m: ^R3D_Model, views: int, tile: int, lod: u8) -> bool {
    if views <= 0 || tile <= 0 { return false }
    pose: R3D_Model_Pose
    r3d_model_pose_init(&pose, m)
    defer r3d_model_pose_destroy(&pose)
    bmin, bmax, has := r3d_impostor_bounds(m, &pose)
    if !has { return false }

    prog := vk3d_program_create(r, {name = "impostor", vert = IMPOSTOR_VERT, frag = IMPOSTOR_FRAG})
    if prog == nil { return false }
    defer vk3d_program_destroy(r, prog)
    vm, up := vk3d_model_upload(r, m)
    defer vk3d_model_destroy(r, &vm)
    if !up { return false }
    wpx := [4]u8{255, 255, 255, 255}
    white, ok_w := vk3d_image_create(r, 1, 1, 1, .R8G8B8A8_SRGB, {.SAMPLED, .TRANSFER_DST})
    defer vk3d_image_destroy(r, &white)
    if !ok_w || !vk3d_image_upload(r, &white, wpx[:]) { return false }

    W, H := views * tile, tile
    n := W * H * 4
    tex, ok_t := vk3d_image_create(r, u32(W), u32(H), 1, .R8G8B8A8_UNORM, {.COLOR_ATTACHMENT, .TRANSFER_SRC})
    defer vk3d_image_destroy(r, &tex)
    ntex, ok_n := vk3d_image_create(r, u32(W), u32(H), 1, .R8G8B8A8_UNORM, {.COLOR_ATTACHMENT, .TRANSFER_SRC})
    defer vk3d_image_destroy(r, &ntex)
    depth, ok_d := vk3d_image_create(r, u32(W), u32(H), 1, .D32_SFLOAT, {.DEPTH_STENCIL_ATTACHMENT}, {.DEPTH})
    defer vk3d_image_destroy(r, &depth)
    if !ok_t || !ok_n || !ok_d { return false }
    out, out_mem := vk3d_create_buffer(r, vk.DeviceSize(n * 2), {.TRANSFER_DST}, {.HOST_VISIBLE, .HOST_COHERENT})
    defer {
        if out != 0 { vk.DestroyBuffer(r.device, out, nil) }
        if out_mem != 0 { vk.FreeMemory(r.device, out_mem, nil) }
    }
    if out == 0 || out_mem == 0 { return false }

    sampler := vk3d_sampler(r, vk3d_sampler_desc_linear(.REPEAT))
    state := VK3D_Pipeline_State{color_count = 2, depth_format = depth.format, depth_test = true, depth_write = true, depth_compare = .LESS}
    state.color_formats[0], state.color_formats[1] = tex.format, ntex.format

    cmd := vk3d_begin_one_shot(r)
    vk3d_transition(cmd, tex.image, &tex.layout, .COLOR_ATTACHMENT_OPTIMAL, discard = true)
    vk3d_transition(cmd, ntex.image, &ntex.layout, .COLOR_ATTACHMENT_OPTIMAL, discard = true)
    vk3d_transition(cmd, depth.image, &depth.layout, .DEPTH_ATTACHMENT_OPTIMAL, {.DEPTH}, discard = true)
    color := [2]VK3D_Attachment{
        {view = tex.view, load = .CLEAR, store = .STORE},
        {view = ntex.view, load = .CLEAR, store = .STORE},
    }
    da := VK3D_Attachment{view = depth.view, load = .CLEAR, store = .DONT_CARE, clear = {depthStencil = {depth = 1}}}
    vk3d_begin_rendering(cmd, i32(W), i32(H), color[:], &da)

    c := (bmin + bmax) * 0.5
    half := 0.5 * max(bmax.x - bmin.x, bmax.z - bmin.z)
    reach := linalg.length(bmax - bmin) + 1
    def := r3d_default_material()
    drawn := true
    for k in 0 ..< views {
        // GL's Viewport(k * tile, 0, tile, tile): targets keep GL's row order
        viewport := vk.Viewport{x = f32(k * tile), y = 0, width = f32(tile), height = f32(tile), minDepth = 0, maxDepth = 1}
        scissor := vk.Rect2D{offset = {x = i32(k * tile), y = 0}, extent = {width = u32(tile), height = u32(tile)}}
        vk.CmdSetViewport(cmd, 0, 1, &viewport)
        vk.CmdSetScissor(cmd, 0, 1, &scissor)
        a := f32(k) * math.PI / f32(views)
        dir := [3]f32{math.sin(a), 0, math.cos(a)}
        eye := c + dir * reach
        view := linalg.matrix4_look_at_f32(eye, c, {0, 1, 0})
        proj := linalg.matrix_ortho3d_f32(-half, half, bmin.y - c.y, bmax.y - c.y, 0.01, reach * 2)
        vp := proj * view
        right := [3]f32{dir.z, 0, -dir.x}
        for pi in 0 ..< len(m.prims) {
            p := &m.prims[pi]
            g := &vm.prims[pi]
            if p.lod != 0 || p.skin >= 0 || g.index_count == 0 { continue }
            mt := &def
            if p.material >= 0 && p.material < len(m.materials) { mt = &m.materials[p.material] }
            node := p.node >= 0 && p.node < len(pose.global) ? pose.global[p.node] : linalg.MATRIX4F32_IDENTITY
            vk3d_program_set(prog, "u_mvp", vp * node)
            frame := linalg.Matrix3f32{
                right.x, right.y, right.z,
                0, 1, 0,
                dir.x, dir.y, dir.z,
            }
            nrm := frame * linalg.Matrix3f32(node)
            cols := [3][4]f32{{nrm[0, 0], nrm[1, 0], nrm[2, 0], 0}, {nrm[0, 1], nrm[1, 1], nrm[2, 1], 0}, {nrm[0, 2], nrm[1, 2], nrm[2, 2], 0}} // std140 mat3
            vk3d_program_set_raw(prog, "u_nrm", "mat3", &cols, 48)
            vk3d_program_set(prog, "u_uv_scale", mt.uv_scale)
            vk3d_program_set(prog, "u_base_color", [4]f32{mt.base_color.x, mt.base_color.y, mt.base_color.z, 1})
            vk3d_program_set(prog, "u_cutoff", mt.alpha_mode == .Opaque ? f32(-1) : max(mt.alpha_cutoff, 0.3))
            colored := mt.vertex_color && g.colors != 0
            vk3d_program_set(prog, "u_vertex_color", i32(colored ? 1 : 0))
            t := white.view
            if mt.base_color_tex >= 0 && mt.base_color_tex < len(vm.tex_srgb) && vm.tex_srgb[mt.base_color_tex].view != 0 { t = vm.tex_srgb[mt.base_color_tex].view }
            vk3d_program_texture(prog, "u_base_tex", t, sampler)
            s := state
            s.vertex = g.colors != 0 ? .Skin_Color : .Skin
            mesh := VK3D_Draw_Mesh{vbo = g.vbo, ibo = g.ibo, colors = g.colors, index_count = g.index_count}
            drawn &&= vk3d_program_draw(r, cmd, prog, s, nil, 0, mesh = &mesh)
        }
    }
    vk.CmdEndRendering(cmd)
    vk3d_transition(cmd, tex.image, &tex.layout, .TRANSFER_SRC_OPTIMAL)
    vk3d_transition(cmd, ntex.image, &ntex.layout, .TRANSFER_SRC_OPTIMAL)
    region := vk.BufferImageCopy{
        imageSubresource = {aspectMask = {.COLOR}, layerCount = 1},
        imageExtent      = {width = u32(W), height = u32(H), depth = 1},
    }
    vk.CmdCopyImageToBuffer(cmd, tex.image, .TRANSFER_SRC_OPTIMAL, out, 1, &region)
    region.bufferOffset = vk.DeviceSize(n)
    vk.CmdCopyImageToBuffer(cmd, ntex.image, .TRANSFER_SRC_OPTIMAL, out, 1, &region)
    vk3d_end_one_shot(r, cmd)
    vk3d_program_texture(prog, "u_base_tex", 0, 0)
    if !drawn { return false }

    mapped: rawptr
    if vk.MapMemory(r.device, out_mem, 0, vk.DeviceSize(n * 2), {}, &mapped) != .SUCCESS { return false }
    raw := make([]u8, n * 2, context.temp_allocator)
    mem.copy_non_overlapping(raw_data(raw), mapped, n * 2)
    vk.UnmapMemory(r.device, out_mem)
    r3d_impostor_append(m, raw[:n], raw[n:], W, H, bmin, bmax, views, lod)
    return true
}
