package voidengine

// Vulkan port, M2: GPU instance culling with indirect draws, the Vulkan side
// of gl3d_cull.odin's instance stage. The frame's instanced batches go up
// once (the frame's ring); GL's two compute programs cull every instance
// against the view frustum and count the survivors into each batch's
// VkDrawIndexedIndirectCommand, and the lit passes draw every primitive of a
// batch with vkCmdDrawIndexedIndirect from the compacted instances. Nothing
// is read back.
//
//   vk3d_cull_begin(r, &cull)
//   h := vk3d_cull_add(&cull, model, pose, mats)                  // per model / LOD
//   vk3d_cull_run(r, cmd, &cull, &camera, aspect)                 // once, outside a rendering pass
//   vk3d_pbr_draw_culled(r, cmd, &pbr, &cull, h, state, blocks, true)
//
// VK3D_World does this for its instanced draws when world.gpu_cull is set.
// With a pyramid (vk3d_hiz.odin) it also drops instances hidden behind last
// frame's depth. Not yet: the meshlet stage; shadow passes keep the plain instanced draws, as GL.

import "core:math/linalg"
import vk "vendor:vulkan"

VK3D_Cull_Batch :: struct {
    first, count: int, // instances in the frame's upload
    cmd_first:    int, // first command (one per primitive of the model)
    nprims:       int,
    sphere:       [4]f32, // model-space centre, radius
    vm:           ^VK3D_Model,
    pose:         ^R3D_Model_Pose,
    lod:          u8,
}

// What one frame in flight draws from: reused when its frame comes round again.
VK3D_Cull_Slot :: struct {
    out, cmd, stats:             vk.Buffer, // compacted instances; commands; a host copy of the commands (stats)
    out_mem, cmd_mem, stats_mem: vk.DeviceMemory,
    out_cap, cmd_cap, stats_cap: int, // bytes
    stats_map:                   [^]u32,
    pending:                     [dynamic]int, // the first command of each batch copied to `stats`
    pending_submitted:           int,
}

VK3D_Gpu_Cull :: struct {
    prog, finalize_prog: ^VK3D_Program,
    failed:    bool,
    batches:   [dynamic]VK3D_Cull_Batch,
    mats:      [dynamic]linalg.Matrix4f32, // this frame's instances (batch id in m[3, 0])
    ran:       bool, // vk3d_cull_run culled this frame's batches
    slots:     [VK3D_FRAMES_IN_FLIGHT]VK3D_Cull_Slot,
    // statistics, for profiling
    submitted: int,  // this frame's instances
    stats:     bool, // copy the counts out each frame (no stall: they arrive VK3D_FRAMES_IN_FLIGHT frames late)
    stats_submitted, stats_survived: int, // the latest frame whose counts are in
}

@(private="file")
slot_buffer :: proc(r: ^VK3D_Renderer, buf: ^vk.Buffer, memory: ^vk.DeviceMemory, cap: ^int, bytes: int, usage: vk.BufferUsageFlags, props: vk.MemoryPropertyFlags) -> (ok, replaced: bool) {
    if bytes <= cap^ && buf^ != 0 { return true, false }
    // the frame that last drew from this slot has finished (its fence was waited for)
    if buf^ != 0 { vk.DestroyBuffer(r.device, buf^, nil); vk3d_descriptors_invalidate(r) }
    if memory^ != 0 { vk.FreeMemory(r.device, memory^, nil) }
    n := max(cap^, 1 << 14)
    for n < bytes { n *= 2 }
    buf^, memory^ = vk3d_create_buffer(r, vk.DeviceSize(n), usage, props)
    cap^ = buf^ != 0 && memory^ != 0 ? n : 0
    return cap^ > 0, true
}

@(private="file")
cull_barrier :: proc(cmd: vk.CommandBuffer, buf: vk.Buffer, src_stage: vk.PipelineStageFlags2, src: vk.AccessFlags2, dst_stage: vk.PipelineStageFlags2, dst: vk.AccessFlags2) {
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

// Model-space bounding sphere of the primitives drawn at `lod` (rest pose), as gl3d_cull's.
@(private="file")
cull_sphere :: proc(vm: ^VK3D_Model, pose: ^R3D_Model_Pose, lod: u8) -> (s: [4]f32, ok: bool) {
    bmin := [3]f32{max(f32), max(f32), max(f32)}
    bmax := -bmin
    for pi in 0 ..< len(vm.prims) {
        p := &vm.src.prims[pi]
        if vm.hidden[pi] || p.lod != lod || vm.prims[pi].index_count == 0 { continue }
        g := linalg.MATRIX4F32_IDENTITY
        if pose != nil && p.node >= 0 && p.node < len(pose.global) { g = pose.global[p.node] }
        for k in 0 ..< 8 {
            q := [3]f32{k & 1 != 0 ? p.bounds_max.x : p.bounds_min.x, k & 2 != 0 ? p.bounds_max.y : p.bounds_min.y, k & 4 != 0 ? p.bounds_max.z : p.bounds_min.z}
            w := r3d_mat4_transform_point(g, q)
            bmin = linalg.min(bmin, w)
            bmax = linalg.max(bmax, w)
        }
    }
    if bmin.x > bmax.x { return }
    c := (bmin + bmax) * 0.5
    return {c.x, c.y, c.z, linalg.length(bmax - bmin) * 0.5}, true
}

// Start collecting this frame's batches (after vk3d_begin_frame). With
// `stats`, takes in the counts of the frame that last used this frame's slot.
vk3d_cull_begin :: proc(r: ^VK3D_Renderer, C: ^VK3D_Gpu_Cull) {
    clear(&C.batches)
    clear(&C.mats)
    C.ran = false
    C.submitted = 0
    S := &C.slots[r.frame_index]
    if len(S.pending) > 0 && S.stats_map != nil {
        C.stats_submitted, C.stats_survived = S.pending_submitted, 0
        for first in S.pending { C.stats_survived += int(S.stats_map[first * 5 + 1]) }
    }
    clear(&S.pending)
}

// Add one batch: the instances of vm drawn at its current LOD. Returns the
// handle for vk3d_pbr_draw_culled (-1: nothing to draw). The model, the pose
// and the LOD must stay as they are until the batch is drawn.
vk3d_cull_add :: proc(C: ^VK3D_Gpu_Cull, vm: ^VK3D_Model, pose: ^R3D_Model_Pose, instances: []linalg.Matrix4f32) -> int {
    if len(instances) == 0 || vm == nil || vm.src == nil { return -1 }
    s, ok := cull_sphere(vm, pose, vm.lod)
    if !ok { return -1 }
    id := len(C.batches)
    cmd_first := 0
    if id > 0 { last := C.batches[id - 1]; cmd_first = last.cmd_first + last.nprims }
    append(&C.batches, VK3D_Cull_Batch{first = len(C.mats), count = len(instances), cmd_first = cmd_first, nprims = len(vm.prims), sphere = s, vm = vm, pose = pose, lod = vm.lod})
    for m in instances {
        mm := m
        mm[3, 0] = f32(id) // m[0][3] in GLSL: zero in an affine matrix
        append(&C.mats, mm)
    }
    C.submitted += len(instances)
    return id
}

// Cull every batch added since vk3d_cull_begin against cam's frustum: call
// inside the frame, outside a rendering pass. When it cannot run (no ring
// space this frame, a program that failed) the draws fall back to the
// unculled instances.
vk3d_cull_run :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, C: ^VK3D_Gpu_Cull, cam: ^R3D_Camera, aspect: f32, hiz: ^VK3D_Hiz = nil) {
    C.ran = false
    if len(C.batches) == 0 || C.failed { return }
    if C.prog == nil {
        C.prog = vk3d_program_create(r, {name = "cull", comp = CULL_COMP})
        C.finalize_prog = vk3d_program_create(r, {name = "cull_finalize", comp = CULL_FINALIZE_COMP})
        if C.prog == nil || C.finalize_prog == nil {
            report_eprintln("vk3d: GPU culling failed to start; instanced draws are unculled")
            C.failed = true
            return
        }
    }
    MAT :: size_of(linalg.Matrix4f32)
    CMD :: size_of(vk.DrawIndexedIndirectCommand)
    #assert(CMD == GL3D_CULL_CMD_SIZE)
    n, nb := len(C.mats), len(C.batches)
    last := C.batches[nb - 1]
    ncmd := last.cmd_first + last.nprims
    Gpu_Batch :: struct { sphere: [4]f32, out_first, cmd_first, nprims, flags: u32 }
    table := make([]Gpu_Batch, nb, context.temp_allocator)
    cmds := make([]u32, ncmd * 5, context.temp_allocator)
    for b, i in C.batches {
        table[i] = {sphere = b.sphere, out_first = u32(b.first), cmd_first = u32(b.cmd_first), nprims = u32(b.nprims)}
        for pi in 0 ..< b.nprims { cmds[(b.cmd_first + pi) * 5] = b.vm.prims[pi].index_count }
    }

    S := &C.slots[r.frame_index]
    ok_o, _ := slot_buffer(r, &S.out, &S.out_mem, &S.out_cap, n * MAT, {.STORAGE_BUFFER, .VERTEX_BUFFER}, {.DEVICE_LOCAL})
    ok_c, _ := slot_buffer(r, &S.cmd, &S.cmd_mem, &S.cmd_cap, ncmd * CMD, {.STORAGE_BUFFER, .INDIRECT_BUFFER, .TRANSFER_DST, .TRANSFER_SRC}, {.DEVICE_LOCAL})
    if !ok_o || !ok_c { C.failed = true; return }
    if C.stats {
        ok_s, replaced := slot_buffer(r, &S.stats, &S.stats_mem, &S.stats_cap, ncmd * CMD, {.TRANSFER_DST}, {.HOST_VISIBLE, .HOST_COHERENT})
        if ok_s && replaced {
            mapped: rawptr
            S.stats_map = nil
            if vk.MapMemory(r.device, S.stats_mem, 0, vk.DeviceSize(S.stats_cap), {}, &mapped) == .SUCCESS { S.stats_map = cast([^]u32)mapped }
        }
    }

    ring := &r.frames[r.frame_index].ring
    in_off, ok_i := vk3d_ring_push(ring, raw_data(C.mats), n * MAT)
    table_off, ok_t := vk3d_ring_push(ring, raw_data(table), nb * size_of(Gpu_Batch))
    cmds_off, ok_m := vk3d_ring_push(ring, raw_data(cmds), ncmd * CMD)
    if !ok_i || !ok_t || !ok_m { return } // the ring grows for the next frame

    // the commands start as index counts with zero instances
    region := vk.BufferCopy{srcOffset = vk.DeviceSize(cmds_off), size = vk.DeviceSize(ncmd * CMD)}
    vk.CmdCopyBuffer(cmd, ring.buf, S.cmd, 1, &region)
    cull_barrier(cmd, S.cmd, {.COPY}, {.TRANSFER_WRITE}, {.COMPUTE_SHADER}, {.SHADER_STORAGE_READ, .SHADER_STORAGE_WRITE})

    vp := r3d_camera_view_proj(cam, aspect, false)
    fr := r3d_frustum_from_matrix(vp, true)
    count, pad := u32(n), GL3D_CULL_PAD
    p := C.prog
    vk3d_program_set_raw(p, "u_count", "uint", &count, 4)
    vk3d_program_set(p, "u_pad", pad)
    vk3d_program_set_raw(p, "u_planes", "vec4", &fr.planes[0], size_of([4]f32), 6)
    use_hiz := hiz != nil && hiz.enabled && hiz.valid && linalg.length(cam.position - hiz.cam_pos) < GL3D_CULL_HIZ_MAX_MOVE
    vk3d_program_set(p, "u_use_hiz", i32(use_hiz ? 1 : 0))
    if use_hiz {
        size := [3]i32{hiz.size.x, hiz.size.y, hiz.levels}
        vk3d_program_set(p, "u_hiz_vp", hiz.vp)
        vk3d_program_set_raw(p, "u_hiz_size", "ivec3", &size, size_of(size))
    }
    vk3d_program_texture(p, "u_hiz", use_hiz ? hiz.image.view : 0, vk3d_sampler(r, vk3d_sampler_desc_nearest()))
    vk3d_program_storage(p, "Src", ring.buf, vk.DeviceSize(in_off), vk.DeviceSize(n * MAT))
    vk3d_program_storage(p, "Dst", S.out, 0, vk.DeviceSize(n * MAT))
    vk3d_program_storage(p, "Cmd", S.cmd, 0, vk.DeviceSize(ncmd * CMD))
    vk3d_program_storage(p, "Batches", ring.buf, vk.DeviceSize(table_off), vk.DeviceSize(nb * size_of(Gpu_Batch)))
    if !vk3d_program_dispatch(r, cmd, p, nil, u32(n + 63) / 64, 1, 1) { return }
    cull_barrier(cmd, S.cmd, {.COMPUTE_SHADER}, {.SHADER_STORAGE_WRITE}, {.COMPUTE_SHADER}, {.SHADER_STORAGE_READ, .SHADER_STORAGE_WRITE})

    f := C.finalize_prog
    nbu := u32(nb)
    vk3d_program_set_raw(f, "u_batches", "uint", &nbu, 4)
    vk3d_program_storage(f, "Cmd", S.cmd, 0, vk.DeviceSize(ncmd * CMD))
    vk3d_program_storage(f, "Batches", ring.buf, vk.DeviceSize(table_off), vk.DeviceSize(nb * size_of(Gpu_Batch)))
    if !vk3d_program_dispatch(r, cmd, f, nil, u32(nb + 63) / 64, 1, 1) { return }
    cull_barrier(cmd, S.cmd, {.COMPUTE_SHADER}, {.SHADER_STORAGE_WRITE}, {.DRAW_INDIRECT, .COPY}, {.INDIRECT_COMMAND_READ, .TRANSFER_READ})
    cull_barrier(cmd, S.out, {.COMPUTE_SHADER}, {.SHADER_STORAGE_WRITE}, {.VERTEX_ATTRIBUTE_INPUT}, {.VERTEX_ATTRIBUTE_READ})
    C.ran = true

    if C.stats && S.stats != 0 && S.stats_map != nil {
        whole := vk.BufferCopy{size = vk.DeviceSize(ncmd * CMD)}
        vk.CmdCopyBuffer(cmd, S.cmd, S.stats, 1, &whole)
        for b in C.batches { append(&S.pending, b.cmd_first) }
        S.pending_submitted = C.submitted
    }
}

// Draw a batch added with vk3d_cull_add inside the current rendering scope,
// as vk3d_pbr_draw_model does an instanced draw. Falls back to the unculled
// instances when the cull did not run.
vk3d_pbr_draw_culled :: proc(
    r: ^VK3D_Renderer, cmd: vk.CommandBuffer, pbr: ^VK3D_Pbr, C: ^VK3D_Gpu_Cull, handle: int,
    state: VK3D_Pipeline_State, blocks: []VK3D_Block_Bind, env_on: bool,
) {
    if handle < 0 || handle >= len(C.batches) { return }
    b := C.batches[handle]
    mats := C.mats[b.first:][:b.count]
    if !C.ran {
        for &m in mats { m[3, 0] = 0 }
        vk3d_pbr_draw_model(r, cmd, pbr, b.vm, b.pose, linalg.MATRIX4F32_IDENTITY, state, blocks, env_on, mats)
        return
    }
    S := &C.slots[r.frame_index]
    pbr.indirect = {
        on = true, instances = S.out, instance_offset = vk.DeviceSize(b.first * size_of(linalg.Matrix4f32)),
        commands = S.cmd, command_offset = vk.DeviceSize(b.cmd_first * size_of(vk.DrawIndexedIndirectCommand)),
    }
    vk3d_pbr_draw_model(r, cmd, pbr, b.vm, b.pose, linalg.MATRIX4F32_IDENTITY, state, blocks, env_on, mats[:1])
    pbr.indirect = {}
}

vk3d_cull_free :: proc(r: ^VK3D_Renderer, C: ^VK3D_Gpu_Cull) {
    vk3d_program_destroy(r, C.prog)
    vk3d_program_destroy(r, C.finalize_prog)
    for &S in C.slots {
        for b in ([]vk.Buffer{S.out, S.cmd, S.stats}) { if b != 0 { vk.DestroyBuffer(r.device, b, nil) } }
        for m in ([]vk.DeviceMemory{S.out_mem, S.cmd_mem, S.stats_mem}) { if m != 0 { vk.FreeMemory(r.device, m, nil) } }
        delete(S.pending)
    }
    vk3d_descriptors_invalidate(r)
    delete(C.batches)
    delete(C.mats)
    C^ = {}
}
