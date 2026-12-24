package voidengine

// Vulkan port, M2: projected box decals, the Vulkan side of gl3d_decals.odin
// (same shaders). VK3D_World draws them between the world and the draws
// queued with after_decals (the characters): the lit pass ends, the decals
// multiply the HDR scene while reading its depth, and a second lit pass
// takes the late draws.
//
//   vk3d_world_decals_submit(world, decals)     // each frame, before vk3d_world_frame

import "base:runtime"
import "core:math/linalg"
import vk "vendor:vulkan"

VK3D_Decals :: struct {
    queue:            [dynamic]R3D_Decal,
    prog:             ^VK3D_Program,
    vbo, ibo:         vk.Buffer,
    vbo_mem, ibo_mem: vk.DeviceMemory,
    failed:           bool,
    drawn:            int, // decals drawn last frame (stats)
}

// Queue decals for the next vk3d_world_frame (cleared when it is drawn).
vk3d_world_decals_submit :: proc(w: ^VK3D_World, decals: []R3D_Decal) {
    append(&w.decals.queue, ..decals)
}

@(private="file")
decal_buffer :: proc(r: ^VK3D_Renderer, data: rawptr, size: int, usage: vk.BufferUsageFlags) -> (buf: vk.Buffer, memory: vk.DeviceMemory, ok: bool) {
    buf, memory = vk3d_create_buffer(r, vk.DeviceSize(size), usage, {.HOST_VISIBLE, .HOST_COHERENT})
    if buf == 0 || memory == 0 { return }
    mapped: rawptr
    if vk.MapMemory(r.device, memory, 0, vk.DeviceSize(size), {}, &mapped) != .SUCCESS { return }
    runtime.mem_copy_non_overlapping(mapped, data, size)
    vk.UnmapMemory(r.device, memory)
    return buf, memory, true
}

@(private="file")
decals_init :: proc(r: ^VK3D_Renderer, D: ^VK3D_Decals) -> bool {
    if D.prog != nil { return true }
    if D.failed { return false }
    D.prog = vk3d_program_create(r, {name = "decal", vert = GL3D_DECAL_VERT, frag = GL3D_DECAL_FRAG})
    // the unit cube, GL's triangles
    pts := [8][3]f32{{-1, -1, -1}, {1, -1, -1}, {1, 1, -1}, {-1, 1, -1}, {-1, -1, 1}, {1, -1, 1}, {1, 1, 1}, {-1, 1, 1}}
    idx := [36]u32{0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7, 0, 1, 5, 0, 5, 4, 3, 7, 6, 3, 6, 2, 0, 4, 7, 0, 7, 3, 1, 2, 6, 1, 6, 5}
    ok_v, ok_i: bool
    D.vbo, D.vbo_mem, ok_v = decal_buffer(r, &pts, size_of(pts), {.VERTEX_BUFFER})
    D.ibo, D.ibo_mem, ok_i = decal_buffer(r, &idx, size_of(idx), {.INDEX_BUFFER})
    if D.prog == nil || !ok_v || !ok_i {
        report_eprintln("vk3d_decals: could not start; decals are off")
        D.failed = true
        return false
    }
    return true
}

// Draw the queue into the current rendering scope: the HDR scene as the one
// colour attachment, no depth attachment, `depth` readable by shaders.
@(private)
vk3d_decals_draw :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, color_format: vk.Format, depth: vk.ImageView) {
    r, D := w.r, &w.decals
    D.drawn = 0
    if len(D.queue) == 0 || w.camera.ortho_height > 0 || !decals_init(r, D) { return }
    p := D.prog
    aspect := f32(w.w) / f32(max(w.h, 1))
    vp := r3d_camera_view_proj(&w.camera, aspect, false)
    vk3d_program_set(p, "u_vp", vp)
    vk3d_program_set(p, "u_inv_vp", linalg.inverse(vp))
    vk3d_program_set(p, "u_screen", [2]f32{f32(w.w), f32(w.h)})
    vk3d_program_texture(p, "u_depth", depth, vk3d_sampler(r, vk3d_sampler_desc_nearest()), .DEPTH_STENCIL_READ_ONLY_OPTIMAL)
    // back faces, so the box covers its pixels with the camera inside it; the colour multiplies the scene
    state := VK3D_Pipeline_State{color_count = 1, vertex = .Grid, cull = .Front, blend = .Multiply}
    state.color_formats[0] = color_format
    mesh := VK3D_Draw_Mesh{vbo = D.vbo, ibo = D.ibo, index_count = 36}
    for d in D.queue {
        to_local := r3d_decal_to_local(d)
        tint := r3d_decal_tint(d.kind)
        vk3d_program_set(p, "u_model", linalg.inverse(to_local))
        vk3d_program_set(p, "u_to_local", to_local)
        vk3d_program_set(p, "u_tint", [4]f32{tint.x, tint.y, tint.z, d.opacity > 0 ? d.opacity : 1})
        vk3d_program_set(p, "u_kind", [2]f32{f32(d.kind), d.seed})
        if vk3d_program_draw(r, cmd, p, state, nil, 0, mesh = &mesh) { D.drawn += 1 }
    }
}

@(private)
vk3d_decals_free :: proc(r: ^VK3D_Renderer, D: ^VK3D_Decals) {
    vk3d_program_destroy(r, D.prog)
    for b in ([]vk.Buffer{D.vbo, D.ibo}) { if b != 0 { vk.DestroyBuffer(r.device, b, nil) } }
    for m in ([]vk.DeviceMemory{D.vbo_mem, D.ibo_mem}) { if m != 0 { vk.FreeMemory(r.device, m, nil) } }
    delete(D.queue)
    D^ = {}
}
