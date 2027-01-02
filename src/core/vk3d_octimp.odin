package voidengine

// Vulkan port, M2: hemi-octahedral impostors (gl3d_octimp.odin) on Vulkan.
// The same shaders, frames and atlas rows as GL, and the shared CPU half
// (r3d_octimp_atlases).
//
//   imp, ok := vk3d_octimp_bake(r, &model, 8, 128)
//   vk3d_world_draw_octimp(world, &imp, instance_matrices)   // each frame, before vk3d_world_frame
//   vk3d_octimp_destroy(r, &imp)
//
// As on GL they are not in the depth pre-pass and cast no shadow: keep a
// cheap caster (the crossed-quad level) in the shadow passes.

import "core:math"
import "core:math/linalg"
import "core:mem"
import vk "vendor:vulkan"

VK3D_Octimp :: struct {
    albedo, normal, depth: VK3D_Image,
    grid:        int,    // frames per side
    tile:        int,    // texels per frame side
    center:      [3]f32, // model-space bounding sphere
    radius:      f32,
    depth_scale: f32,    // parallax strength (0: virtual planes only)
}

// One queued impostor batch of the main view.
VK3D_World_Octimp :: struct {
    imp:       ^VK3D_Octimp,
    instances: []linalg.Matrix4f32,
}

// Bake the atlases of m's LOD 0 static primitives (rest pose). Waits for the GPU.
vk3d_octimp_bake :: proc(r: ^VK3D_Renderer, m: ^R3D_Model, grid := 8, tile := 128) -> (imp: VK3D_Octimp, ok: bool) {
    if grid < 2 || tile <= 0 { return }
    pose: R3D_Model_Pose
    r3d_model_pose_init(&pose, m)
    defer r3d_model_pose_destroy(&pose)
    bmin, bmax, has := r3d_impostor_bounds(m, &pose)
    if !has { return }
    imp.grid, imp.tile = grid, tile
    imp.center = (bmin + bmax) * 0.5
    imp.radius = linalg.length(bmax - bmin) * 0.5
    imp.depth_scale = 1

    prog := vk3d_program_create(r, {name = "octimp_bake", vert = OCTIMP_BAKE_VERT, frag = OCTIMP_BAKE_FRAG})
    if prog == nil { return }
    defer vk3d_program_destroy(r, prog)
    vm, up := vk3d_model_upload(r, m)
    defer vk3d_model_destroy(r, &vm)
    if !up { return }
    wpx := [4]u8{255, 255, 255, 255}
    white, ok_w := vk3d_image_create(r, 1, 1, 1, .R8G8B8A8_SRGB, {.SAMPLED, .TRANSFER_DST})
    defer vk3d_image_destroy(r, &white)
    if !ok_w || !vk3d_image_upload(r, &white, wpx[:]) { return }

    S := grid * tile
    n := S * S * 4
    targets: [3]VK3D_Image
    defer for &t in targets { vk3d_image_destroy(r, &t) }
    for &t in targets {
        t_ok: bool
        t, t_ok = vk3d_image_create(r, u32(S), u32(S), 1, .R8G8B8A8_UNORM, {.COLOR_ATTACHMENT, .TRANSFER_SRC})
        if !t_ok { return }
    }
    zbuf, ok_d := vk3d_image_create(r, u32(S), u32(S), 1, .D32_SFLOAT, {.DEPTH_STENCIL_ATTACHMENT}, {.DEPTH})
    defer vk3d_image_destroy(r, &zbuf)
    if !ok_d { return }
    out, out_mem := vk3d_create_buffer(r, vk.DeviceSize(n * 3), {.TRANSFER_DST}, {.HOST_VISIBLE, .HOST_COHERENT})
    defer {
        if out != 0 { vk.DestroyBuffer(r.device, out, nil) }
        if out_mem != 0 { vk.FreeMemory(r.device, out_mem, nil) }
    }
    if out == 0 || out_mem == 0 { return }

    sampler := vk3d_sampler(r, vk3d_sampler_desc_linear(.REPEAT))
    state := VK3D_Pipeline_State{color_count = 3, depth_format = zbuf.format, depth_test = true, depth_write = true, depth_compare = .LESS}
    for i in 0 ..< 3 { state.color_formats[i] = targets[i].format }

    cmd := vk3d_begin_one_shot(r)
    color: [3]VK3D_Attachment
    for &t, i in targets {
        vk3d_transition(cmd, t.image, &t.layout, .COLOR_ATTACHMENT_OPTIMAL, discard = true)
        color[i] = {view = t.view, load = .CLEAR, store = .STORE}
    }
    vk3d_transition(cmd, zbuf.image, &zbuf.layout, .DEPTH_ATTACHMENT_OPTIMAL, {.DEPTH}, discard = true)
    da := VK3D_Attachment{view = zbuf.view, load = .CLEAR, store = .DONT_CARE, clear = {depthStencil = {depth = 1}}}
    vk3d_begin_rendering(cmd, i32(S), i32(S), color[:], &da)
    vk3d_program_set(prog, "u_y_range", [2]f32{bmin.y, bmax.y})
    R, c := imp.radius, imp.center
    def := r3d_default_material()
    drawn := true
    for j in 0 ..< grid {
        for i in 0 ..< grid {
            // GL's Viewport(i * tile, j * tile, tile, tile): targets keep GL's row order
            viewport := vk.Viewport{x = f32(i * tile), y = f32(j * tile), width = f32(tile), height = f32(tile), minDepth = 0, maxDepth = 1}
            scissor := vk.Rect2D{offset = {x = i32(i * tile), y = i32(j * tile)}, extent = {width = u32(tile), height = u32(tile)}}
            vk.CmdSetViewport(cmd, 0, 1, &viewport)
            vk.CmdSetScissor(cmd, 0, 1, &scissor)
            dir := r3d_octimp_frame_dir(i, j, grid)
            _, up_dir := r3d_octimp_basis(dir)
            eye := c + dir * (R * 2 + 1)
            view := linalg.matrix4_look_at_f32(eye, c, up_dir)
            proj := linalg.matrix_ortho3d_f32(-R, R, -R, R, 0.01, R * 4 + 2)
            vp := proj * view
            vk3d_program_set(prog, "u_view_dir", dir)
            for pi in 0 ..< len(m.prims) {
                p := &m.prims[pi]
                g := &vm.prims[pi]
                if p.lod != 0 || p.skin >= 0 || g.index_count == 0 { continue }
                mt := &def
                if p.material >= 0 && p.material < len(m.materials) { mt = &m.materials[p.material] }
                node := p.node >= 0 && p.node < len(pose.global) ? pose.global[p.node] : linalg.MATRIX4F32_IDENTITY
                vk3d_program_set(prog, "u_mvp", vp * node)
                vk3d_program_set(prog, "u_node", node)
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
    }
    vk.CmdEndRendering(cmd)
    region := vk.BufferImageCopy{
        imageSubresource = {aspectMask = {.COLOR}, layerCount = 1},
        imageExtent      = {width = u32(S), height = u32(S), depth = 1},
    }
    for &t, i in targets {
        vk3d_transition(cmd, t.image, &t.layout, .TRANSFER_SRC_OPTIMAL)
        region.bufferOffset = vk.DeviceSize(n * i)
        vk.CmdCopyImageToBuffer(cmd, t.image, .TRANSFER_SRC_OPTIMAL, out, 1, &region)
    }
    vk3d_end_one_shot(r, cmd)
    vk3d_program_texture(prog, "u_base_tex", 0, 0)
    if !drawn { return }

    mapped: rawptr
    if vk.MapMemory(r.device, out_mem, 0, vk.DeviceSize(n * 3), {}, &mapped) != .SUCCESS { return }
    raw := make([]u8, n * 3, context.temp_allocator)
    mem.copy_non_overlapping(raw_data(raw), mapped, n * 3)
    vk.UnmapMemory(r.device, out_mem)
    px := raw[:n]
    normal_px, depth_px := r3d_octimp_atlases(px, raw[n:][:n], raw[n * 2:][:n], S, tile)

    // frames must not bleed into each other through the mip chain (GL's TEXTURE_MAX_LEVEL)
    mips := u32(max(int(math.log2(f32(tile))) - 3, 0) + 1)
    ok_a, ok_n, ok_z: bool
    imp.albedo, ok_a = vk3d_image_create(r, u32(S), u32(S), 1, .R8G8B8A8_SRGB, {.SAMPLED, .TRANSFER_DST, .TRANSFER_SRC}, mips = mips)
    imp.normal, ok_n = vk3d_image_create(r, u32(S), u32(S), 1, .R8G8B8A8_UNORM, {.SAMPLED, .TRANSFER_DST, .TRANSFER_SRC}, mips = mips)
    imp.depth, ok_z = vk3d_image_create(r, u32(S), u32(S), 1, .R8_UNORM, {.SAMPLED, .TRANSFER_DST})
    ok = ok_a && ok_n && ok_z
    ok = ok && vk3d_image_upload(r, &imp.albedo, px) && vk3d_image_upload(r, &imp.normal, normal_px) && vk3d_image_upload(r, &imp.depth, depth_px)
    if !ok { vk3d_octimp_destroy(r, &imp) }
    return
}

vk3d_octimp_destroy :: proc(r: ^VK3D_Renderer, imp: ^VK3D_Octimp) {
    if imp.albedo.image != 0 || imp.normal.image != 0 || imp.depth.image != 0 { vk.DeviceWaitIdle(r.device) }
    vk3d_image_destroy(r, &imp.albedo)
    vk3d_image_destroy(r, &imp.normal)
    vk3d_image_destroy(r, &imp.depth)
    imp^ = {}
}

// Queue instances of an impostor (model matrices of the original model) for
// the next vk3d_world_frame: the main view only, after the models and the
// ground, outside the depth pre-pass.
vk3d_world_draw_octimp :: proc(w: ^VK3D_World, imp: ^VK3D_Octimp, instances: []linalg.Matrix4f32) {
    if imp == nil || imp.albedo.view == 0 || len(instances) == 0 { return }
    if w.octimp_prog == nil && !w.octimp_failed {
        w.octimp_prog = vk3d_program_create(w.r, {name = "octimp", vert = OCTIMP_VERT, frag = OCTIMP_FRAG})
        if w.octimp_prog == nil {
            w.octimp_failed = true
            report_eprintln("vk3d_octimp: the program failed; octahedral impostors are off")
        }
    }
    if w.octimp_prog == nil { return }
    append(&w.octimps, VK3D_World_Octimp{imp, instances})
}

// Draw the queue in the lit pass (state: the lit pass's).
@(private)
vk3d_octimps_draw :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, state: VK3D_Pipeline_State, blocks: []VK3D_Block_Bind) {
    r, p := w.r, w.octimp_prog
    if p == nil || len(w.octimps) == 0 { return }
    atlas := VK3D_Sampler_Desc{mag = .LINEAR, min = .LINEAR, mip = .LINEAR, wrap_u = .CLAMP_TO_EDGE, wrap_v = .CLAMP_TO_EDGE, wrap_w = .CLAMP_TO_EDGE, anisotropy = 8, max_lod = 16}
    flat := VK3D_Sampler_Desc{mag = .LINEAR, min = .LINEAR, wrap_u = .CLAMP_TO_EDGE, wrap_v = .CLAMP_TO_EDGE, wrap_w = .CLAMP_TO_EDGE}
    s := state
    s.vertex, s.strip, s.cull, s.blend = .Instances, true, .None, .Opaque
    for o in w.octimps {
        imp := o.imp
        offset, ok := vk3d_ring_push(&r.frames[r.frame_index].ring, raw_data(o.instances), len(o.instances) * size_of(linalg.Matrix4f32))
        if !ok { continue }
        vk3d_program_set(p, "u_grid", [2]f32{f32(imp.grid), 1 / f32(imp.grid)})
        vk3d_program_set(p, "u_sphere", [4]f32{imp.center.x, imp.center.y, imp.center.z, imp.radius})
        vk3d_program_set(p, "u_texel", 1 / f32(max(imp.tile, 1)))
        vk3d_program_set(p, "u_depth_mode", i32(imp.depth.view == 0 ? 0 : (imp.depth_scale != 0 ? 2 : 1)))
        vk3d_program_set(p, "u_depth_scale", imp.depth.view != 0 ? imp.depth_scale : 0)
        vk3d_program_texture(p, "u_albedo", imp.albedo.view, vk3d_sampler(r, atlas))
        vk3d_program_texture(p, "u_normal", imp.normal.view, vk3d_sampler(r, atlas))
        vk3d_program_texture(p, "u_depth", imp.depth.view, vk3d_sampler(r, flat))
        mesh := VK3D_Draw_Mesh{instances = r.frames[r.frame_index].ring.buf, instance_offset = vk.DeviceSize(offset), instance_count = u32(len(o.instances))}
        vk3d_program_draw(r, cmd, p, s, blocks, 4, mesh = &mesh)
    }
}
