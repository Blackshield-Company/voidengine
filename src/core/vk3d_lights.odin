package voidengine

// Vulkan port, M2: clustered point and spot lights, the Vulkan side of
// gl3d_lights.odin. The same compute shader sorts the lights into the
// 16 x 9 x 24 grid and the same env_light code shades them. The light list
// goes into the frame's ring; the grid is one device-local buffer, rebuilt in
// every frame that has lights. Cube shadows for lights are not ported yet:
// cast_shadows is ignored.

import "core:math"
import vk "vendor:vulkan"

VK3D_Lights :: struct {
    lights:   [dynamic]R3D_Point_Light, // stay until vk3d_world_lights_clear, as on GL
    prog:     ^VK3D_Program,
    grid:     vk.Buffer,
    grid_mem: vk.DeviceMemory,
    failed:   bool,
    far:      f32, // cluster range (m; 0 -> 300)
    culled:   int, // lights uploaded this frame
}

@(private="file") GRID_BYTES :: GL3D_CLUSTER_COUNT * GL3D_CLUSTER_STRIDE * 4

vk3d_world_lights_clear :: proc(w: ^VK3D_World) { clear(&w.lights.lights) }

vk3d_world_light_add :: proc(w: ^VK3D_World, l: R3D_Point_Light) {
    if len(w.lights.lights) < GL3D_MAX_LIGHTS { append(&w.lights.lights, l) }
}

@(private)
vk3d_lights_free :: proc(r: ^VK3D_Renderer, L: ^VK3D_Lights) {
    vk3d_program_destroy(r, L.prog)
    if L.grid != 0 { vk.DestroyBuffer(r.device, L.grid, nil) }
    if L.grid_mem != 0 { vk.FreeMemory(r.device, L.grid_mem, nil) }
    delete(L.lights)
    L^ = {}
}

// Upload the lights, record the culling and point the lit program at the
// result. Call outside a rendering pass. False when there is nothing to shade
// (the lit program then reads zeros).
@(private)
vk3d_lights_cull :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, L: ^VK3D_Lights, lit: ^VK3D_Program, cam: ^R3D_Camera, aspect: f32) -> bool {
    L.culled = 0
    vk3d_program_storage(lit, "VeLights", 0, 0, 0)
    vk3d_program_storage(lit, "VeGrid", 0, 0, 0)
    n := min(len(L.lights), GL3D_MAX_LIGHTS)
    if n == 0 || L.failed || cam.ortho_height > 0 || cam.fov_y <= 0 { return false }
    if L.prog == nil {
        L.prog = vk3d_program_create(r, {name = "cluster", comp = GL3D_CLUSTER_COMP})
        L.grid, L.grid_mem = vk3d_create_buffer(r, GRID_BYTES, {.STORAGE_BUFFER}, {.DEVICE_LOCAL})
        if L.prog == nil || L.grid == 0 || L.grid_mem == 0 {
            report_eprintln("vk3d: light clusters failed to start; local lights are off")
            L.failed = true
            return false
        }
    }
    data := make([][4][4]f32, n, context.temp_allocator)
    for l, i in L.lights[:n] { data[i] = r3d_light_pack(l, -1) }
    offset, pushed := vk3d_ring_push(&r.frames[r.frame_index].ring, raw_data(data), n * 64)
    if !pushed { return false } // the ring grows for the next frame
    list := r.frames[r.frame_index].ring.buf
    view := r3d_camera_view(cam)
    far := L.far > 0 ? L.far : 300
    p := L.prog
    vk3d_program_set(p, "u_view", view)
    vk3d_program_set(p, "u_proj", [4]f32{math.tan(cam.fov_y * 0.5), aspect, max(cam.near_z, 0.05), min(far, cam.far_z)})
    vk3d_program_set(p, "u_count", i32(n))
    vk3d_program_storage(p, "VeLights", list, vk.DeviceSize(offset), vk.DeviceSize(n * 64))
    vk3d_program_storage(p, "VeGrid", L.grid, 0, GRID_BYTES)

    // the previous frame's shading may still read the grid; this frame's waits
    // for the culling
    grid_barrier(cmd, L.grid, {.FRAGMENT_SHADER}, {.SHADER_STORAGE_READ}, {.COMPUTE_SHADER}, {.SHADER_STORAGE_WRITE})
    if !vk3d_program_dispatch(r, cmd, p, nil, u32((GL3D_CLUSTER_COUNT + 63) / 64), 1, 1) { return false }
    grid_barrier(cmd, L.grid, {.COMPUTE_SHADER}, {.SHADER_STORAGE_WRITE}, {.FRAGMENT_SHADER}, {.SHADER_STORAGE_READ})

    vk3d_program_storage(lit, "VeLights", list, vk.DeviceSize(offset), vk.DeviceSize(n * 64))
    vk3d_program_storage(lit, "VeGrid", L.grid, 0, GRID_BYTES)
    L.culled = n
    return true
}

@(private="file")
grid_barrier :: proc(cmd: vk.CommandBuffer, buf: vk.Buffer, src_stage: vk.PipelineStageFlags2, src: vk.AccessFlags2, dst_stage: vk.PipelineStageFlags2, dst: vk.AccessFlags2) {
    b := vk.BufferMemoryBarrier2{
        sType               = .BUFFER_MEMORY_BARRIER_2,
        srcStageMask        = src_stage,
        srcAccessMask       = src,
        dstStageMask        = dst_stage,
        dstAccessMask       = dst,
        srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
        dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
        buffer              = buf,
        size                = vk.DeviceSize(vk.WHOLE_SIZE),
    }
    dep := vk.DependencyInfo{sType = .DEPENDENCY_INFO, bufferMemoryBarrierCount = 1, pBufferMemoryBarriers = &b}
    vk.CmdPipelineBarrier2(cmd, &dep)
}
