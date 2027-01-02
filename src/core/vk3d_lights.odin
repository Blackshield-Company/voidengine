package voidengine

// Vulkan port, M2: clustered point and spot lights, the Vulkan side of
// gl3d_lights.odin. The same compute shader sorts the lights into the
// 16 x 9 x 24 grid and the same env_light code shades them. The light list
// goes into the frame's ring; the grid is one device-local buffer, rebuilt in
// every frame that has lights. The nearest GL3D_POINT_SHADOWS lights with
// cast_shadows get a cube shadow map each, drawn by the world frame.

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
    // cube shadow maps of the hero lights (r3d_point_shadows_pick)
    shadow:       VK3D_Image, // D32 cube array, GL3D_POINT_SHADOWS cubes
    shadow_faces: [GL3D_POINT_SHADOWS * 6]vk.ImageView,
    shadow_light: [GL3D_POINT_SHADOWS]int, // index into lights per slot (-1 = free)
    shadow_count: int,
}

@(private="file") GRID_BYTES :: GL3D_CLUSTER_COUNT * GL3D_CLUSTER_STRIDE * 4

vk3d_world_lights_clear :: proc(w: ^VK3D_World) { clear(&w.lights.lights) }

vk3d_world_light_add :: proc(w: ^VK3D_World, l: R3D_Point_Light) {
    if len(w.lights.lights) < GL3D_MAX_LIGHTS { append(&w.lights.lights, l) }
}

@(private)
vk3d_lights_free :: proc(r: ^VK3D_Renderer, L: ^VK3D_Lights) {
    vk3d_program_destroy(r, L.prog)
    if L.grid != 0 { vk.DestroyBuffer(r.device, L.grid, nil); vk3d_descriptors_invalidate(r) }
    if L.grid_mem != 0 { vk.FreeMemory(r.device, L.grid_mem, nil) }
    for v in L.shadow_faces {
        if v != 0 { vk.DestroyImageView(r.device, v, nil) }
    }
    vk3d_image_destroy(r, &L.shadow)
    delete(L.lights)
    L^ = {}
}

// Upload the lights, record the culling and point the lit programs at the
// result. Call outside a rendering pass. False when there is nothing to shade
// (the lit program then reads zeros).
@(private)
vk3d_lights_cull :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, L: ^VK3D_Lights, lit: []^VK3D_Program, cam: ^R3D_Camera, aspect: f32) -> bool {
    L.culled = 0
    for lp in lit {
        vk3d_program_storage(lp, "VeLights", 0, 0, 0)
        vk3d_program_storage(lp, "VeGrid", 0, 0, 0)
    }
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
    for l, i in L.lights[:n] {
        slot := -1
        for s in 0 ..< L.shadow_count { if L.shadow_light[s] == i { slot = s } }
        data[i] = r3d_light_pack(l, slot)
    }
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
    grid_barrier(cmd, L.grid, {.FRAGMENT_SHADER, .COMPUTE_SHADER}, {.SHADER_STORAGE_READ}, {.COMPUTE_SHADER}, {.SHADER_STORAGE_WRITE})
    if !vk3d_program_dispatch(r, cmd, p, nil, u32((GL3D_CLUSTER_COUNT + 63) / 64), 1, 1) { return false }
    grid_barrier(cmd, L.grid, {.COMPUTE_SHADER}, {.SHADER_STORAGE_WRITE}, {.FRAGMENT_SHADER, .COMPUTE_SHADER}, {.SHADER_STORAGE_READ}) // compute: the froxel fog

    for lp in lit {
        vk3d_program_storage(lp, "VeLights", list, vk.DeviceSize(offset), vk.DeviceSize(n * 64))
        vk3d_program_storage(lp, "VeGrid", L.grid, 0, GRID_BYTES)
    }
    L.culled = n
    return true
}

// Pick this frame's shadowed lights and make the cube array on first use.
// Returns how many slots to draw (vk3d_lights_shadow_face). Call before
// vk3d_lights_cull, which writes each light's slot into the list.
@(private)
vk3d_lights_shadows_pick :: proc(r: ^VK3D_Renderer, L: ^VK3D_Lights, eye: [3]f32) -> int {
    L.shadow_count = 0
    if L.failed { return 0 }
    slots, count := r3d_point_shadows_pick(L.lights[:], eye)
    if count > 0 && L.shadow.image == 0 {
        ok: bool
        L.shadow, ok = vk3d_image_create(
            r, GL3D_POINT_SHADOW_RES, GL3D_POINT_SHADOW_RES, 1, .D32_SFLOAT, {.DEPTH_STENCIL_ATTACHMENT, .SAMPLED}, {.DEPTH}, .Cube_Array, GL3D_POINT_SHADOWS,
        )
        for i in 0 ..< GL3D_POINT_SHADOWS * 6 {
            if !ok { break }
            vci := vk.ImageViewCreateInfo{
                sType            = .IMAGE_VIEW_CREATE_INFO,
                image            = L.shadow.image,
                viewType         = .D2,
                format           = .D32_SFLOAT,
                subresourceRange = {aspectMask = {.DEPTH}, levelCount = 1, baseArrayLayer = u32(i), layerCount = 1},
            }
            ok = vk.CreateImageView(r.device, &vci, nil, &L.shadow_faces[i]) == .SUCCESS
        }
        if !ok {
            report_eprintln("vk3d: the local lights' shadow maps failed to start; they cast no shadows")
            for &v in L.shadow_faces {
                if v != 0 { vk.DestroyImageView(r.device, v, nil) }
                v = 0
            }
            vk3d_image_destroy(r, &L.shadow)
            return 0
        }
    }
    if L.shadow.image == 0 { return 0 }
    L.shadow_light, L.shadow_count = slots, count
    return count
}

// One face of a slot's cube: the view to draw depth into and the matrix to
// draw the casters with (GL's cube face order).
@(private)
vk3d_lights_shadow_face :: proc(L: ^VK3D_Lights, slot, face: int) -> (view: vk.ImageView, vp: matrix[4, 4]f32) {
    l := L.lights[L.shadow_light[slot]]
    return L.shadow_faces[slot * 6 + face], r3d_point_shadow_face_vp(l.position, l.radius, face)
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
