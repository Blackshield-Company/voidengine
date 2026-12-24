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
// frame's depth. With `meshlets` set, batches whose model has them
// (vk3d_meshlets.odin) are culled further, per meshlet, and drawn with one
// vkCmdDrawIndexedIndirectCount per primitive. Shadow passes keep the plain
// instanced draws, as GL.

import "core:math"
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
    mesh_first:   int, // -1, or the batch's first primitive in VK3D_Gpu_Cull.mprims (meshlet culled)
}

// What one frame in flight draws from: reused when its frame comes round again.
VK3D_Cull_Slot :: struct {
    out, cmd, stats:             vk.Buffer, // compacted instances; commands; a host copy of the commands (stats)
    out_mem, cmd_mem, stats_mem: vk.DeviceMemory,
    out_cap, cmd_cap, stats_cap: int, // bytes
    stats_map:                   [^]u32,
    mcmd, mcount:                vk.Buffer, // meshlet stage: commands, and how many per primitive
    mcmd_mem, mcount_mem:        vk.DeviceMemory,
    mcmd_cap, mcount_cap:        int,
    pending_cmds:                int, // commands of the copied frame: its meshlet counts come after them
    pending_mprims:              int,
    pending_mesh:                int,
    pending:                     [dynamic]int, // the first command of each batch copied to `stats`
    pending_submitted:           int,
}

VK3D_Gpu_Cull :: struct {
    prog, finalize_prog: ^VK3D_Program,
    failed:    bool,
    meshlets:  bool, // cull per meshlet where the model has them
    mesh_prog: ^VK3D_Program,
    mesh_failed: bool,
    lod_pixels: f32, // cluster-LOD threshold in pixels (0: GL3D_CULL_LOD_PIXELS)
    mprims:    [dynamic]GL3D_Cull_Mprim,
    mcmd_total: int,
    max_draws, max_cmds: int, // the device's limits: commands per draw, commands in one buffer binding
    mesh_submitted: int, // meshlet draws possible this frame
    batches:   [dynamic]VK3D_Cull_Batch,
    mats:      [dynamic]linalg.Matrix4f32, // this frame's instances (batch id in m[3, 0])
    ran:       bool, // vk3d_cull_run culled this frame's batches
    slots:     [VK3D_FRAMES_IN_FLIGHT]VK3D_Cull_Slot,
    // statistics, for profiling
    submitted: int,  // this frame's instances
    stats:     bool, // copy the counts out each frame (no stall: they arrive VK3D_FRAMES_IN_FLIGHT frames late)
    stats_mesh_submitted, stats_mesh_survived: int, // meshlet draws possible and issued (merged runs)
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
    clear(&C.mprims)
    C.mcmd_total, C.mesh_submitted = 0, 0
    C.max_draws = int(r.limits.maxDrawIndirectCount)
    C.max_cmds = int(r.limits.maxStorageBufferRange) / GL3D_CULL_CMD_SIZE
    C.ran = false
    C.submitted = 0
    if C.meshlets && C.mesh_prog == nil && !C.mesh_failed {
        C.mesh_prog = vk3d_program_create(r, {name = "cull_meshlet", comp = CULL_MESHLET_COMP})
        if C.mesh_prog == nil {
            report_eprintln("vk3d: meshlet culling failed to start; batches are culled per instance")
            C.mesh_failed = true
        }
    }
    S := &C.slots[r.frame_index]
    if len(S.pending) > 0 && S.stats_map != nil {
        C.stats_submitted, C.stats_survived = S.pending_submitted, 0
        for first in S.pending { C.stats_survived += int(S.stats_map[first * 5 + 1]) }
        C.stats_mesh_submitted, C.stats_mesh_survived = S.pending_mesh, 0
        for k in 0 ..< S.pending_mprims { C.stats_mesh_survived += int(S.stats_map[S.pending_cmds * 5 + k]) }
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
    mesh_first := -1
    if C.meshlets && C.mesh_prog != nil && len(vm.meshlets) >= len(vm.prims) {
        need, all := 0, true
        for pi in 0 ..< len(vm.prims) {
            if vm.hidden[pi] || vm.src.prims[pi].lod != vm.lod || vm.prims[pi].index_count == 0 { continue }
            k := vm.meshlets[pi].count
            if k == 0 || len(instances) * k > C.max_draws { all = false; break }
            need += len(instances) * k
        }
        if all && need >= len(instances) * GL3D_CULL_MESHLET_MIN && need <= GL3D_CULL_MESHLET_MAX_DRAWS && C.mcmd_total + need <= C.max_cmds {
            mesh_first = len(C.mprims)
            for pi in 0 ..< len(vm.prims) {
                mp := GL3D_Cull_Mprim{cmd_first = C.mcmd_total}
                if !vm.hidden[pi] && vm.src.prims[pi].lod == vm.lod && vm.prims[pi].index_count > 0 {
                    mp.max = len(instances) * vm.meshlets[pi].count
                }
                C.mcmd_total += mp.max
                append(&C.mprims, mp)
            }
            C.mesh_submitted += need
        }
    }
    append(&C.batches, VK3D_Cull_Batch{first = len(C.mats), count = len(instances), cmd_first = cmd_first, nprims = len(vm.prims), sphere = s, vm = vm, pose = pose, lod = vm.lod, mesh_first = mesh_first})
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
// unculled instances. `height` (0: the surface's) is the height rendered at,
// for the cluster LOD's error in pixels.
vk3d_cull_run :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, C: ^VK3D_Gpu_Cull, cam: ^R3D_Camera, aspect: f32, hiz: ^VK3D_Hiz = nil, height: i32 = 0) {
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
        table[i] = {sphere = b.sphere, out_first = u32(b.first), cmd_first = u32(b.cmd_first), nprims = u32(b.nprims), flags = b.mesh_first >= 0 ? 1 : 0}
        for pi in 0 ..< b.nprims { cmds[(b.cmd_first + pi) * 5] = b.vm.prims[pi].index_count }
    }

    S := &C.slots[r.frame_index]
    ok_o, _ := slot_buffer(r, &S.out, &S.out_mem, &S.out_cap, n * MAT, {.STORAGE_BUFFER, .VERTEX_BUFFER}, {.DEVICE_LOCAL})
    ok_c, _ := slot_buffer(r, &S.cmd, &S.cmd_mem, &S.cmd_cap, ncmd * CMD, {.STORAGE_BUFFER, .INDIRECT_BUFFER, .TRANSFER_DST, .TRANSFER_SRC}, {.DEVICE_LOCAL})
    if !ok_o || !ok_c { C.failed = true; return }
    if C.stats {
        ok_s, replaced := slot_buffer(r, &S.stats, &S.stats_mem, &S.stats_cap, ncmd * CMD + len(C.mprims) * 4, {.TRANSFER_DST}, {.HOST_VISIBLE, .HOST_COHERENT})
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
    if len(C.mprims) > 0 && !cull_meshlet_stage(r, cmd, C, S, cam, &fr, use_hiz ? hiz : nil, height > 0 ? height : r.height) { return }
    cull_barrier(cmd, S.out, {.COMPUTE_SHADER}, {.SHADER_STORAGE_WRITE}, {.VERTEX_ATTRIBUTE_INPUT}, {.VERTEX_ATTRIBUTE_READ})
    C.ran = true

    if C.stats && S.stats != 0 && S.stats_map != nil {
        whole := vk.BufferCopy{size = vk.DeviceSize(ncmd * CMD)}
        vk.CmdCopyBuffer(cmd, S.cmd, S.stats, 1, &whole)
        for b in C.batches { append(&S.pending, b.cmd_first) }
        S.pending_submitted = C.submitted
        S.pending_cmds, S.pending_mprims, S.pending_mesh = ncmd, len(C.mprims), C.mesh_submitted
        if len(C.mprims) > 0 {
            counts := vk.BufferCopy{dstOffset = vk.DeviceSize(ncmd * CMD), size = vk.DeviceSize(len(C.mprims) * 4)}
            vk.CmdCopyBuffer(cmd, S.mcount, S.stats, 1, &counts)
        }
    }
}

// Second stage, for meshlet batches: one dispatch per drawn primitive, each
// appending its runs of visible meshlets to its own part of the commands.
@(private="file")
cull_meshlet_stage :: proc(
    r: ^VK3D_Renderer, cmd: vk.CommandBuffer, C: ^VK3D_Gpu_Cull, S: ^VK3D_Cull_Slot,
    cam: ^R3D_Camera, fr: ^R3D_Frustum, hiz: ^VK3D_Hiz, height: i32,
) -> bool {
    ok_m, _ := slot_buffer(r, &S.mcmd, &S.mcmd_mem, &S.mcmd_cap, max(C.mcmd_total, 1) * GL3D_CULL_CMD_SIZE, {.STORAGE_BUFFER, .INDIRECT_BUFFER}, {.DEVICE_LOCAL})
    ok_n, _ := slot_buffer(r, &S.mcount, &S.mcount_mem, &S.mcount_cap, len(C.mprims) * 4, {.STORAGE_BUFFER, .INDIRECT_BUFFER, .TRANSFER_DST, .TRANSFER_SRC}, {.DEVICE_LOCAL})
    if !ok_m || !ok_n {
        report_eprintln("vk3d: no memory for meshlet culling; batches are culled per instance")
        vk3d_program_destroy(r, C.mesh_prog)
        C.mesh_prog, C.mesh_failed = nil, true
        return false
    }
    vk.CmdFillBuffer(cmd, S.mcount, 0, vk.DeviceSize(len(C.mprims) * 4), 0)
    cull_barrier(cmd, S.mcount, {.ALL_TRANSFER}, {.TRANSFER_WRITE}, {.COMPUTE_SHADER}, {.SHADER_STORAGE_READ, .SHADER_STORAGE_WRITE})
    cull_barrier(cmd, S.out, {.COMPUTE_SHADER}, {.SHADER_STORAGE_WRITE}, {.COMPUTE_SHADER}, {.SHADER_STORAGE_READ})
    p := C.mesh_prog
    vk3d_program_set(p, "u_pad", GL3D_CULL_PAD)
    vk3d_program_set_raw(p, "u_planes", "vec4", &fr.planes[0], size_of([4]f32), 6)
    vk3d_program_set(p, "u_cam", cam.position)
    // pixels per unit of error at unit distance: viewport height / (2 tan(fov_y / 2))
    vk3d_program_set(p, "u_lod_scale", f32(height) / (2 * math.tan(cam.fov_y * 0.5)))
    vk3d_program_set(p, "u_lod_pixels", C.lod_pixels > 0 ? C.lod_pixels : GL3D_CULL_LOD_PIXELS)
    vk3d_program_set(p, "u_use_hiz", i32(hiz != nil ? 1 : 0))
    if hiz != nil {
        size := [3]i32{hiz.size.x, hiz.size.y, hiz.levels}
        vk3d_program_set(p, "u_hiz_vp", hiz.vp)
        vk3d_program_set_raw(p, "u_hiz_size", "ivec3", &size, size_of(size))
    }
    vk3d_program_texture(p, "u_hiz", hiz != nil ? hiz.image.view : 0, vk3d_sampler(r, vk3d_sampler_desc_nearest()))
    vk3d_program_storage(p, "Dst", S.out, 0, vk.DeviceSize(len(C.mats) * size_of(linalg.Matrix4f32)))
    vk3d_program_storage(p, "Count", S.mcount, 0, vk.DeviceSize(len(C.mprims) * 4))
    vk3d_program_storage(p, "MCmd", S.mcmd, 0, vk.DeviceSize(max(C.mcmd_total, 1) * GL3D_CULL_CMD_SIZE))
    set_uint :: proc(p: ^VK3D_Program, name: string, v: int) {
        u := u32(v)
        vk3d_program_set_raw(p, name, "uint", &u, 4)
    }
    for b in C.batches {
        if b.mesh_first < 0 { continue }
        for pi in 0 ..< b.nprims {
            mp := C.mprims[b.mesh_first + pi]
            if mp.max == 0 { continue }
            src, M := &b.vm.src.prims[pi], &b.vm.meshlets[pi]
            node := linalg.MATRIX4F32_IDENTITY
            if b.pose != nil && src.node >= 0 && src.node < len(b.pose.global) { node = b.pose.global[src.node] }
            double := src.material >= 0 && src.material < len(b.vm.src.materials) && b.vm.src.materials[src.material].double_sided
            vk3d_program_storage(p, "Meshlets", M.buf, 0, vk.DeviceSize(M.count * size_of(GL3D_Gpu_Meshlet)))
            set_uint(p, "u_first", b.first)
            set_uint(p, "u_inst", b.count)
            set_uint(p, "u_meshlets", M.count)
            set_uint(p, "u_cmd_first", mp.cmd_first)
            set_uint(p, "u_slot", b.mesh_first + pi)
            vk3d_program_set(p, "u_cone", i32(double ? 0 : 1))
            vk3d_program_set(p, "u_node", node)
            if !vk3d_program_dispatch(r, cmd, p, nil, u32(b.count), u32(M.count + 63) / 64, 1) { return false }
        }
    }
    cull_barrier(cmd, S.mcmd, {.COMPUTE_SHADER}, {.SHADER_STORAGE_WRITE}, {.DRAW_INDIRECT}, {.INDIRECT_COMMAND_READ})
    cull_barrier(cmd, S.mcount, {.COMPUTE_SHADER}, {.SHADER_STORAGE_WRITE}, {.DRAW_INDIRECT, .COPY}, {.INDIRECT_COMMAND_READ, .TRANSFER_READ})
    return true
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
    if b.mesh_first >= 0 {
        pbr.indirect.commands = S.mcmd
        pbr.indirect.mprims = C.mprims[b.mesh_first:][:b.nprims]
        pbr.indirect.counts, pbr.indirect.count_offset = S.mcount, vk.DeviceSize(b.mesh_first * 4)
    }
    vk3d_pbr_draw_model(r, cmd, pbr, b.vm, b.pose, linalg.MATRIX4F32_IDENTITY, state, blocks, env_on, mats[:1])
    pbr.indirect = {}
}

vk3d_cull_free :: proc(r: ^VK3D_Renderer, C: ^VK3D_Gpu_Cull) {
    vk3d_program_destroy(r, C.prog)
    vk3d_program_destroy(r, C.finalize_prog)
    vk3d_program_destroy(r, C.mesh_prog)
    for &S in C.slots {
        for b in ([]vk.Buffer{S.out, S.cmd, S.stats, S.mcmd, S.mcount}) { if b != 0 { vk.DestroyBuffer(r.device, b, nil) } }
        for m in ([]vk.DeviceMemory{S.out_mem, S.cmd_mem, S.stats_mem, S.mcmd_mem, S.mcount_mem}) { if m != 0 { vk.FreeMemory(r.device, m, nil) } }
        delete(S.pending)
    }
    vk3d_descriptors_invalidate(r)
    delete(C.batches)
    delete(C.mprims)
    delete(C.mats)
    C^ = {}
}
