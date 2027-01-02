package voidengine

// Vulkan, M5: the scene for ray queries. One bottom-level acceleration
// structure (BLAS) per mesh primitive, built the first frame it is seen, and
// one top-level structure (TLAS) per frame over that frame's queued models.
//
//   w.rt.on = true // when r.ray_query: the device has it
//
// A shader traces it with GL_EXT_ray_query through the structure's address
// (u_tlas, a uvec2), so it needs no descriptor of its own:
//
//   rayQueryInitializeEXT(q, accelerationStructureEXT(u_tlas), flags, mask, ...)
//
// In it: solid (mask 1), alpha-tested (mask 2) and wind-blown (mask 4)
// triangles, at rest, terrain (mask 8), and skinned and morphed meshes in this
// frame's pose (mask 16), rebuilt each frame. Not in it yet: blended materials,
// impostors and streamed terrain cells.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import vk "vendor:vulkan"

VK3D_RT_SOLID  :: 1 // instance mask bits
VK3D_RT_MASKED :: 2
VK3D_RT_TERRAIN :: 8 // at its finest LOD
VK3D_RT_POSED :: 16 // skinned or morphed, as posed this frame (instead of the first two)
VK3D_RT_WINDY  :: 4 // sways when drawn, at rest here (instead of the other two)

VK3D_Accel :: struct {
    handle:  vk.AccelerationStructureKHR,
    buf:     vk.Buffer,
    memory:  vk.DeviceMemory,
    size:    vk.DeviceSize,
    address: vk.DeviceAddress,
}

@(private="file")
Rt_Buffer :: struct { buf: vk.Buffer, memory: vk.DeviceMemory, size: vk.DeviceSize, address: vk.DeviceAddress }

@(private="file")
Rt_Slot :: struct {
    tlas:      VK3D_Accel,
    instances: Rt_Buffer,
    mapped:    [^]vk.AccelerationStructureInstanceKHR,
    scratch:   Rt_Buffer,
    prims:     Rt_Buffer, // Rt_Prim entries, for traced reflections
    prims_at:  [^]Rt_Prim,
    posed:     [dynamic]Rt_Posed, // reused in the order they are asked for
}

// What a hit needs to be shaded: the triangle's corners and a flat colour
// (RtWords in GL3D_ENV_FUNCS reads it word by word).
@(private="file")
Rt_Prim :: struct #packed {
    vertices, indices: vk.DeviceAddress,
    stride:   u32,    // in words; 0: terrain
    albedo:   [4]u8,  // square roots
    emissive: [4]f16, // the fourth: 1 for a double-sided material
}
#assert(size_of(Rt_Prim) == 32)

@(private="file")
Rt_Prim_Key :: struct { model: ^VK3D_Model, prim: int }

// The average colour of sRGB pixels, linear, from at most a few thousand.
r3d_average_srgb :: proc(pixels: []u8) -> [3]f32 {
    n := len(pixels) / 4
    if n == 0 { return 1 }
    step := max(n / 4093, 1)
    sum: [3]f32
    count: f32
    for i := 0; i < n; i += step {
        for c in 0 ..< 3 { sum[c] += math.pow(f32(pixels[i * 4 + c]) / 255, 2.2) }
        count += 1
    }
    return sum / count
}

// The average colour a mesh takes from its base texture, linear: the texel at
// the middle of (at most a few thousand of) its triangles, not the whole
// image, which may be an atlas.
r3d_average_used :: proc(sp: ^R3D_Model_Prim, img: ^R3D_Image, uv_scale: [2]f32) -> [3]f32 {
    tris := len(sp.indices) / 3
    if tris == 0 || img.width <= 0 || img.height <= 0 || len(img.pixels) < img.width * img.height * 4 { return 1 }
    step := max(tris / 4093, 1)
    sum: [3]f32
    count: f32
    for t := 0; t < tris; t += step {
        uv: [2]f32
        for k in 0 ..< 3 { uv += sp.vertices[sp.indices[t * 3 + k]].uv / 3 }
        uv *= uv_scale
        uv -= {math.floor(uv.x), math.floor(uv.y)} // repeats
        x, y := min(int(uv.x * f32(img.width)), img.width - 1), min(int(uv.y * f32(img.height)), img.height - 1)
        px := img.pixels[(y * img.width + x) * 4:]
        if px[3] < 128 { continue } // cut away
        for c in 0 ..< 3 { sum[c] += math.pow(f32(px[c]) / 255, 2.2) }
        count += 1
    }
    return count > 0 ? sum / count : 1
}

@(private="file")
rt_prim_entry :: proc(vm: ^VK3D_Model, pi: int) -> (e: Rt_Prim) {
    g, sp := &vm.prims[pi], &vm.src.prims[pi]
    mt := r3d_default_material()
    if sp.material >= 0 && sp.material < len(vm.src.materials) { mt = vm.src.materials[sp.material] }
    if g.average.w == 0 {
        avg: [3]f32 = 1
        if mt.base_color_tex >= 0 && mt.base_color_tex < len(vm.src.images) { avg = r3d_average_used(sp, &vm.src.images[mt.base_color_tex], mt.uv_scale) }
        g.average = {avg.x, avg.y, avg.z, 1}
    }
    e.albedo = rt_albedo(g.average.xyz * mt.base_color.xyz)
    if mt.double_sided { e.emissive[3] = 1 }
    if mt.emissive_tex < 0 { for c in 0 ..< 3 { e.emissive[c] = f16(mt.emissive[c]) } }
    return
}

@(private="file")
rt_albedo :: proc(c: [3]f32) -> (o: [4]u8) {
    for k in 0 ..< 3 { o[k] = u8(math.sqrt(clamp(c[k], 0, 1)) * 255 + 0.5) }
    return
}

// One posed primitive of one drawn model: its vertices this frame and the
// structure over them.
@(private="file")
Rt_Posed :: struct { positions: Rt_Buffer, accel: VK3D_Accel, vertices: int, indices: u32, model: ^VK3D_Model, prim, refits: int }

// A posed structure is refitted to the new pose, which is far cheaper than a
// build, and built anew after this many: a refit keeps the old pose's tree.
RT_REFITS :: 60

@(private="file")
Rt_Pose_Job :: struct { model: ^VK3D_Model, pose: ^R3D_Model_Pose, prim, slot: int }

@(private="file")
Rt_Key :: struct { model: ^VK3D_Model, at: [16]u32 } // the matrix's bits (the compiler cannot hash a matrix)

VK3D_Rt :: struct {
    on:        bool, // build the structures each frame
    ready:     bool, // this frame's TLAS is there to trace
    failed:    bool,
    slots:     [VK3D_FRAMES_IN_FLIGHT]Rt_Slot,
    list:      [dynamic]vk.AccelerationStructureInstanceKHR,
    seen:      map[Rt_Key]bool,
    align:     vk.DeviceSize, // of scratch addresses
    shadows:   bool, // the last frame traced the sun's shadows
    hits:      bool, // hits are shaded this frame (reflections, bounce light): fill the table
    skin_prog: ^VK3D_Program,
    jobs:      [dynamic]Rt_Pose_Job, // this frame's posed primitives
    prims:     [dynamic]Rt_Prim, // what the instances' custom indices point at
    prim_of:   map[Rt_Prim_Key]u32, // those at rest
    built:     int, // BLASes built so far (stats)
    instances: int, // in the latest TLAS (stats)
    // the self-check (vk3d_rt_check)
    check:      bool,
    check_failed: bool,
    check_prog: ^VK3D_Program,
    check_buf:  Rt_Buffer,
}

@(private="file")
rt_buffer :: proc(r: ^VK3D_Renderer, size: vk.DeviceSize, usage: vk.BufferUsageFlags, props: vk.MemoryPropertyFlags) -> (b: Rt_Buffer, ok: bool) {
    ci := vk.BufferCreateInfo{sType = .BUFFER_CREATE_INFO, size = size, usage = usage + {.SHADER_DEVICE_ADDRESS}, sharingMode = .EXCLUSIVE}
    if vk.CreateBuffer(r.device, &ci, nil, &b.buf) != .SUCCESS { return {}, false }
    req: vk.MemoryRequirements
    vk.GetBufferMemoryRequirements(r.device, b.buf, &req)
    flags := vk.MemoryAllocateFlagsInfo{sType = .MEMORY_ALLOCATE_FLAGS_INFO, flags = {.DEVICE_ADDRESS}}
    ai := vk.MemoryAllocateInfo{sType = .MEMORY_ALLOCATE_INFO, pNext = &flags, allocationSize = req.size, memoryTypeIndex = vk3d_find_memory_type(r, req.memoryTypeBits, props)}
    if vk.AllocateMemory(r.device, &ai, nil, &b.memory) != .SUCCESS { rt_buffer_free(r, &b); return {}, false }
    if vk.BindBufferMemory(r.device, b.buf, b.memory, 0) != .SUCCESS { rt_buffer_free(r, &b); return {}, false }
    b.size = size
    b.address = rt_address(r, b.buf)
    return b, true
}

@(private="file")
rt_buffer_free :: proc(r: ^VK3D_Renderer, b: ^Rt_Buffer) {
    if b.buf != 0 { vk.DestroyBuffer(r.device, b.buf, nil) }
    if b.memory != 0 { vk.FreeMemory(r.device, b.memory, nil) }
    b^ = {}
}

@(private="file")
rt_address :: proc(r: ^VK3D_Renderer, buf: vk.Buffer) -> vk.DeviceAddress {
    info := vk.BufferDeviceAddressInfo{sType = .BUFFER_DEVICE_ADDRESS_INFO, buffer = buf}
    return vk.GetBufferDeviceAddress(r.device, &info)
}

@(private="file")
accel_create :: proc(r: ^VK3D_Renderer, size: vk.DeviceSize, type: vk.AccelerationStructureTypeKHR) -> (a: VK3D_Accel, ok: bool) {
    b := rt_buffer(r, size, {.ACCELERATION_STRUCTURE_STORAGE_KHR}, {.DEVICE_LOCAL}) or_return
    a.buf, a.memory, a.size = b.buf, b.memory, size
    ci := vk.AccelerationStructureCreateInfoKHR{sType = .ACCELERATION_STRUCTURE_CREATE_INFO_KHR, buffer = a.buf, size = size, type = type}
    if vk.CreateAccelerationStructureKHR(r.device, &ci, nil, &a.handle) != .SUCCESS { vk3d_accel_free(r, &a); return {}, false }
    ai := vk.AccelerationStructureDeviceAddressInfoKHR{sType = .ACCELERATION_STRUCTURE_DEVICE_ADDRESS_INFO_KHR, accelerationStructure = a.handle}
    a.address = vk.GetAccelerationStructureDeviceAddressKHR(r.device, &ai)
    return a, true
}

// The caller has waited for the GPU.
@(private)
vk3d_accel_free :: proc(r: ^VK3D_Renderer, a: ^VK3D_Accel) {
    if a.handle != 0 { vk.DestroyAccelerationStructureKHR(r.device, a.handle, nil) }
    if a.buf != 0 { vk.DestroyBuffer(r.device, a.buf, nil) }
    if a.memory != 0 { vk.FreeMemory(r.device, a.memory, nil) }
    a^ = {}
}

@(private)
vk3d_rt_free :: proc(r: ^VK3D_Renderer, R: ^VK3D_Rt) {
    for &s in R.slots {
        vk3d_accel_free(r, &s.tlas)
        rt_buffer_free(r, &s.instances)
        rt_buffer_free(r, &s.scratch)
        rt_buffer_free(r, &s.prims)
        for &P in s.posed { rt_buffer_free(r, &P.positions); vk3d_accel_free(r, &P.accel) }
        if len(s.posed) > 0 { vk3d_descriptors_invalidate(r) }
        delete(s.posed)
    }
    delete(R.jobs)
    delete(R.prims)
    delete(R.prim_of)
    vk3d_program_destroy(r, R.skin_prog)
    vk3d_program_destroy(r, R.check_prog)
    if R.check_buf.buf != 0 { vk3d_descriptors_invalidate(r) }
    rt_buffer_free(r, &R.check_buf)
    delete(R.list)
    delete(R.seen)
    R^ = {}
}

@(private="file")
align_up :: proc "contextless" (v, a: vk.DeviceSize) -> vk.DeviceSize { return (v + a - 1) / a * a }

// The slot's scratch memory, at least `size` after alignment. The frame that
// last used the slot has finished, but this frame's command buffer may hold
// builds from it: grown only before any is recorded.
@(private="file")
rt_scratch :: proc(r: ^VK3D_Renderer, R: ^VK3D_Rt, S: ^Rt_Slot, size: vk.DeviceSize) -> bool {
    if S.scratch.size >= size + R.align { return true }
    rt_buffer_free(r, &S.scratch)
    ok: bool
    S.scratch, ok = rt_buffer(r, (size + R.align) * 5 / 4, {.STORAGE_BUFFER}, {.DEVICE_LOCAL})
    return ok
}

@(private="file")
rt_barrier :: proc(cmd: vk.CommandBuffer, dst: vk.PipelineStageFlags2, access: vk.AccessFlags2) {
    b := vk.MemoryBarrier2{
        sType = .MEMORY_BARRIER_2,
        srcStageMask = {.ACCELERATION_STRUCTURE_BUILD_KHR}, srcAccessMask = {.ACCELERATION_STRUCTURE_WRITE_KHR},
        dstStageMask = dst, dstAccessMask = access,
    }
    dep := vk.DependencyInfo{sType = .DEPENDENCY_INFO, memoryBarrierCount = 1, pMemoryBarriers = &b}
    vk.CmdPipelineBarrier2(cmd, &dep)
}

// Whether a primitive's vertices move with the pose.
@(private="file")
rt_poses :: proc(vm: ^VK3D_Model, pi: int) -> bool { return vm.src.prims[pi].skin >= 0 || vm.prims[pi].morph != 0 }

// Whether a primitive is in the structures, and under which mask.
@(private="file")
rt_prim :: proc(vm: ^VK3D_Model, pi: int) -> (mask: u32, double_sided, ok: bool) {
    g, sp := &vm.prims[pi], &vm.src.prims[pi]
    if vm.hidden[pi] || g.index_count == 0 || g.vbo == 0 { return }
    mask = VK3D_RT_SOLID
    if rt_poses(vm, pi) { mask = VK3D_RT_POSED }
    if sp.material >= 0 && sp.material < len(vm.src.materials) {
        mt := &vm.src.materials[sp.material]
        if mt.alpha_mode == .Blend { return }
        if mt.alpha_mode == .Mask { mask = VK3D_RT_MASKED }
        if mt.wind > 0 && mt.alpha_mode != .Mask { mask = VK3D_RT_WINDY }
        double_sided = mt.double_sided
    }
    return mask, double_sided, true
}

@(private="file")
Rt_Build :: struct { geo: vk.AccelerationStructureGeometryKHR, info: vk.AccelerationStructureBuildGeometryInfoKHR, count: u32, accel: ^VK3D_Accel, posed: bool, scratch: vk.DeviceSize }

// Set up one BLAS over an indexed triangle list (u32, positions first at
// `vertices`): creates it into `accel`; built later, by B.info.
@(private="file")
rt_blas_prepare :: proc(r: ^VK3D_Renderer, accel: ^VK3D_Accel, vertices, indices: vk.DeviceAddress, stride, vertex_count: int, index_count: u32, out: ^[dynamic]^Rt_Build, flags := vk.BuildAccelerationStructureFlagsKHR{.PREFER_FAST_TRACE}) -> (scratch: vk.DeviceSize, ok: bool) {
    B := new(Rt_Build, context.temp_allocator)
    B.count, B.accel, B.posed = index_count / 3, accel, .ALLOW_UPDATE in flags
    B.geo = {sType = .ACCELERATION_STRUCTURE_GEOMETRY_KHR, geometryType = .TRIANGLES}
    B.geo.geometry.triangles = {
        sType = .ACCELERATION_STRUCTURE_GEOMETRY_TRIANGLES_DATA_KHR,
        vertexFormat = .R32G32B32_SFLOAT, vertexStride = vk.DeviceSize(stride), maxVertex = u32(max(vertex_count, 1) - 1),
        indexType = .UINT32,
    }
    B.geo.geometry.triangles.vertexData.deviceAddress = vertices
    B.geo.geometry.triangles.indexData.deviceAddress = indices
    B.info = {
        sType = .ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR, type = .BOTTOM_LEVEL, flags = flags,
        mode = .BUILD, geometryCount = 1, pGeometries = &B.geo,
    }
    sizes := vk.AccelerationStructureBuildSizesInfoKHR{sType = .ACCELERATION_STRUCTURE_BUILD_SIZES_INFO_KHR}
    vk.GetAccelerationStructureBuildSizesKHR(r.device, .DEVICE, &B.info, &B.count, &sizes)
    if accel.size < sizes.accelerationStructureSize { // a posed one is built again in place
        vk3d_accel_free(r, accel)
        accel^ = accel_create(r, sizes.accelerationStructureSize, .BOTTOM_LEVEL) or_return
    }
    B.info.dstAccelerationStructure = accel.handle
    append(out, B)
    B.scratch = sizes.buildScratchSize
    return sizes.buildScratchSize, true
}

// A terrain at its finest LOD, in world space, with the triangles that LOD
// draws. The mesh is only needed for the build: it goes with this frame.
@(private="file")
rt_terrain_prepare :: proc(r: ^VK3D_Renderer, vt: ^VK3D_Terrain, ter: ^R3D_Terrain, out: ^[dynamic]^Rt_Build) -> (scratch: vk.DeviceSize, ok: bool) {
    hf := ter.hf
    n := hf.size
    verts := make([][3]f32, n * n)
    defer delete(verts)
    for z in 0 ..< n { for x in 0 ..< n {
        verts[z * n + x] = {hf.origin[0] + f32(x) * hf.spacing, hf.heights[z * n + x], hf.origin[1] + f32(z) * hf.spacing}
    } }
    idx := make([]u32, (n - 1) * (n - 1) * 6)
    defer delete(idx)
    k := 0
    for z in 0 ..< n - 1 { for x in 0 ..< n - 1 {
        a := u32(z * n + x)
        b, c, d := a + 1, a + u32(n), a + u32(n) + 1
        for v in ([6]u32{a, c, b, b, c, d}) { idx[k] = v; k += 1 }
    } }
    vbo, vmem := vk3d_static_buffer(r, raw_data(verts), len(verts) * size_of([3]f32), {.VERTEX_BUFFER}) or_return
    ibo, imem, ok_i := vk3d_static_buffer(r, raw_data(idx), len(idx) * size_of(u32), {.INDEX_BUFFER})
    retired := &r.frames[r.frame_index].retired
    append(retired, VK3D_Retired_Buffer{buf = vbo, mem = vmem})
    if !ok_i { return }
    append(retired, VK3D_Retired_Buffer{buf = ibo, mem = imem})
    return rt_blas_prepare(r, &vt.blas, rt_address(r, vbo), rt_address(r, ibo), size_of([3]f32), len(verts), u32(len(idx)), out)
}

// Row-major 3x4, as instances want it.
@(private="file")
rt_transform :: proc "contextless" (m: linalg.Matrix4f32) -> (t: vk.TransformMatrixKHR) {
    for row in 0 ..< 3 { for col in 0 ..< 4 { t.mat[row][col] = m[row, col] } }
    return
}

@(private="file")
rt_add :: proc(r: ^VK3D_Renderer, R: ^VK3D_Rt, vm: ^VK3D_Model, pose: ^R3D_Model_Pose, at: linalg.Matrix4f32, instanced: bool, builds: ^[dynamic]^Rt_Build) -> (scratch: vk.DeviceSize, ok: bool) {
    // a model queued for the camera and for its shadows is one instance
    key := Rt_Key{vm, transmute([16]u32)at}
    if key in R.seen { return 0, true }
    R.seen[key] = true
    for pi in 0 ..< len(vm.prims) {
        g, sp := &vm.prims[pi], &vm.src.prims[pi]
        if sp.lod != vm.lod { continue }
        mask, double_sided, used := rt_prim(vm, pi)
        if !used { continue }
        blas := g.blas.address
        positions: vk.DeviceAddress
        skinned := sp.skin >= 0 && pose != nil && sp.skin < len(pose.joints)
        if !instanced && (skinned || g.morph != 0) { // instanced draws are drawn at rest
            size: vk.DeviceSize
            blas, size = rt_posed(r, R, vm, pose, pi, builds) or_return
            scratch = max(scratch, size)
            positions = R.slots[r.frame_index].posed[len(R.jobs) - 1].positions.address
        }
        if blas == 0 { continue }
        m := at
        if (instanced || !skinned) && pose != nil && sp.node >= 0 && sp.node < len(pose.global) { m = m * pose.global[sp.node] }
        // Vulkan's front face (clockwise, in a left-handed space) is GL's
        // counter-clockwise one. It is decided before the transform, the
        // rasteriser's after it: a mirrored model flips.
        bits: u32
        if double_sided { bits |= 1 << u32(vk.GeometryInstanceFlagKHR.TRIANGLE_FACING_CULL_DISABLE) }
        if linalg.determinant(linalg.matrix3_from_matrix4(m)) < 0 { bits |= 1 << u32(vk.GeometryInstanceFlagKHR.TRIANGLE_FLIP_FACING) }
        inst := vk.AccelerationStructureInstanceKHR{transform = rt_transform(m), accelerationStructureReference = u64(blas)}
        inst.mask = mask
        inst.instanceCustomIndex = rt_entry(r, R, vm, pi, positions)
        inst.flags = vk.GeometryInstanceFlagKHR(bits)
        append(&R.list, inst)
    }
    return scratch, true
}

// The table entry for a primitive: shared at rest, its own when posed.
@(private="file")
rt_entry :: proc(r: ^VK3D_Renderer, R: ^VK3D_Rt, vm: ^VK3D_Model, pi: int, positions: vk.DeviceAddress) -> u32 {
    if !R.hits { return 0 }
    key := Rt_Prim_Key{vm, pi}
    if positions == 0 { if k, ok := R.prim_of[key]; ok { return k } }
    e := rt_prim_entry(vm, pi)
    g := &vm.prims[pi]
    e.indices = rt_address(r, g.ibo)
    if positions != 0 {
        e.vertices, e.stride = positions, 3
    } else {
        e.vertices, e.stride = rt_address(r, g.vbo) + vk.DeviceAddress(offset_of(R3D_Skin_Vertex, pos)), R3D_SKIN_VERTEX_STRIDE / 4
    }
    k := u32(len(R.prims))
    append(&R.prims, e)
    if positions == 0 { R.prim_of[key] = k }
    return k
}

// A structure for this primitive in this pose: the slot's next one, remade
// when it last held a mesh of another size.
@(private="file")
rt_posed :: proc(r: ^VK3D_Renderer, R: ^VK3D_Rt, vm: ^VK3D_Model, pose: ^R3D_Model_Pose, pi: int, builds: ^[dynamic]^Rt_Build) -> (address: vk.DeviceAddress, scratch: vk.DeviceSize, ok: bool) {
    S := &R.slots[r.frame_index]
    g := &vm.prims[pi]
    k := len(R.jobs)
    if k == len(S.posed) { append(&S.posed, Rt_Posed{}) }
    P := &S.posed[k]
    n := len(vm.src.prims[pi].vertices)
    if P.vertices != n || P.indices != g.index_count {
        if P.positions.buf != 0 { vk3d_descriptors_invalidate(r) }
        rt_buffer_free(r, &P.positions)
        vk3d_accel_free(r, &P.accel)
        P.vertices, P.indices = 0, 0
        P.positions = rt_buffer(r, vk.DeviceSize(max(n, 1) * size_of([3]f32)), {.STORAGE_BUFFER, .ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_KHR}, {.DEVICE_LOCAL}) or_return
    }
    scratch = rt_blas_prepare(r, &P.accel, P.positions.address, rt_address(r, g.ibo), size_of([3]f32), n, g.index_count, builds, {.PREFER_FAST_TRACE, .ALLOW_UPDATE}) or_return
    // the first rebuild comes early for some, so they do not all fall on one frame
    if P.model == vm && P.prim == pi && P.vertices == n && P.indices == g.index_count && P.refits > 0 {
        B := builds[len(builds) - 1]
        B.info.mode = .UPDATE
        B.info.srcAccelerationStructure = P.accel.handle
        P.refits -= 1
    } else {
        P.refits = P.model == nil ? 1 + k * 7 % RT_REFITS : RT_REFITS
    }
    P.model, P.prim = vm, pi
    P.vertices, P.indices = n, g.index_count
    append(&R.jobs, Rt_Pose_Job{vm, pose, pi, k})
    return P.accel.address, scratch, true
}

// Pose the vertices of this frame's jobs. Not `posed`: the frame's ring is
// full and grows for the next one.
@(private="file")
rt_pose_dispatch :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer) -> (posed, ok: bool) {
    r, R := w.r, &w.rt
    if len(R.jobs) == 0 { return true, true }
    if R.skin_prog == nil {
        R.skin_prog = vk3d_program_create(r, {name = "rt_skin", comp = RT_SKIN_COMP})
        if R.skin_prog == nil { return false, false }
    }
    p := R.skin_prog
    for j in R.jobs {
        g, sp := &j.model.prims[j.prim], &j.model.src.prims[j.prim]
        P := &R.slots[r.frame_index].posed[j.slot]
        skinned := sp.skin >= 0 && j.pose != nil && sp.skin < len(j.pose.joints)
        block := make([]linalg.Matrix4f32, GL3D_PBR_MAX_JOINTS, context.temp_allocator)
        if skinned {
            mats := j.pose.joints[sp.skin][:]
            copy(block, mats[:min(len(mats), GL3D_PBR_MAX_JOINTS)])
        }
        joints, pushed := vk3d_block_push(r, "Joints", raw_data(block), len(block) * size_of(linalg.Matrix4f32))
        if !pushed { return false, true }
        prim_morph(p, j.model, j.prim, j.pose, false)
        vk3d_program_set(p, "u_skinned", i32(skinned ? 1 : 0))
        vk3d_program_set(p, "u_count", i32(P.vertices))
        vk3d_program_storage(p, "Src", g.vbo, 0, vk.DeviceSize(P.vertices * R3D_SKIN_VERTEX_STRIDE))
        vk3d_program_storage(p, "Dst", P.positions.buf, 0, P.positions.size)
        blocks := [1]VK3D_Block_Bind{joints}
        if !vk3d_program_dispatch(r, cmd, p, blocks[:], u32(P.vertices + 63) / 64, 1, 1) { return false, true }
    }
    b := vk.MemoryBarrier2{
        sType = .MEMORY_BARRIER_2, srcStageMask = {.COMPUTE_SHADER}, srcAccessMask = {.SHADER_STORAGE_WRITE},
        dstStageMask = {.ACCELERATION_STRUCTURE_BUILD_KHR, .FRAGMENT_SHADER, .COMPUTE_SHADER}, dstAccessMask = {.SHADER_READ}, // traced reflections read them too
    }
    dep := vk.DependencyInfo{sType = .DEPENDENCY_INFO, memoryBarrierCount = 1, pMemoryBarriers = &b}
    vk.CmdPipelineBarrier2(cmd, &dep)
    return true, true
}

// The position GL3D_PBR_VERT gives a skinned or morphed vertex before u_model.
@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
RT_SKIN_COMP :: `#version 430 core
layout(local_size_x = 64) in;
layout(std430, binding = 0) readonly buffer Src { uint src[]; }; // R3D_Skin_Vertex, 18 words
layout(std430, binding = 1) writeonly buffer Dst { float dst[]; };
layout(std140) uniform Joints { mat4 u_joint[128]; };
uniform int u_count;
uniform int u_skinned;
uniform samplerBuffer u_morph_tex;
uniform int   u_morph_n;
uniform int   u_morph_verts;
uniform ivec4 u_morph_i[2];
uniform vec4  u_morph_w[2];
void main() {
    int i = int(gl_GlobalInvocationID.x);
    if (i >= u_count) return;
    int o = i * 18;
    vec3 p = vec3(uintBitsToFloat(src[o]), uintBitsToFloat(src[o + 1]), uintBitsToFloat(src[o + 2]));
    for (int k = 0; k < u_morph_n; k++) {
        int t = u_morph_i[k >> 2][k & 3];
        p += u_morph_w[k >> 2][k & 3] * texelFetch(u_morph_tex, (t * u_morph_verts + i) * 2).xyz;
    }
    if (u_skinned == 1) {
        uvec4 j = uvec4(src[o + 12] & 0xffffu, src[o + 12] >> 16, src[o + 13] & 0xffffu, src[o + 13] >> 16);
        vec4 wt = vec4(uintBitsToFloat(src[o + 14]), uintBitsToFloat(src[o + 15]), uintBitsToFloat(src[o + 16]), uintBitsToFloat(src[o + 17]));
        mat4 m = u_joint[j.x] * wt.x + u_joint[j.y] * wt.y + u_joint[j.z] * wt.z + u_joint[j.w] * wt.w;
        p = (m * vec4(p, 1.0)).xyz;
    }
    dst[i * 3] = p.x; dst[i * 3 + 1] = p.y; dst[i * 3 + 2] = p.z;
}
`

// Build what this frame's queued models need, then the TLAS over them.
// Outside a rendering pass; sets R.ready.
@(private)
vk3d_rt_update :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer) {
    r, R := w.r, &w.rt
    R.ready = false
    if !R.on || R.failed || !r.ray_query { return }
    if R.align == 0 {
        ap := vk.PhysicalDeviceAccelerationStructurePropertiesKHR{sType = .PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_PROPERTIES_KHR}
        p2 := vk.PhysicalDeviceProperties2{sType = .PHYSICAL_DEVICE_PROPERTIES_2, pNext = &ap}
        vk.GetPhysicalDeviceProperties2(r.physical_device, &p2)
        R.align = max(vk.DeviceSize(ap.minAccelerationStructureScratchOffsetAlignment), 1)
    }
    if !rt_build(w, cmd) {
        report_eprintln("vk3d_rt: the acceleration structures failed; no ray queries")
        R.failed = true
    }
}

@(private="file")
rt_build :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer) -> bool {
    r, R := w.r, &w.rt
    S := &R.slots[r.frame_index]

    // the primitives seen for the first time
    builds := make([dynamic]^Rt_Build, context.temp_allocator)
    scratch: vk.DeviceSize
    models := make(map[Rt_Lod]bool, context.temp_allocator)
    for d in w.draws {
        k := Rt_Lod{d.model, d.lod}
        if d.pass == .Point || d.model.src == nil || k in models { continue }
        models[k] = true
        for pi in 0 ..< len(d.model.prims) {
            if d.model.src.prims[pi].lod != d.lod || d.model.prims[pi].blas.handle != 0 { continue }
            if _, _, use := rt_prim(d.model, pi); !use || (d.instances == nil && rt_poses(d.model, pi)) { continue }
            g := &d.model.prims[pi]
            size := rt_blas_prepare(
                r, &g.blas, rt_address(r, g.vbo) + vk.DeviceAddress(offset_of(R3D_Skin_Vertex, pos)), rt_address(r, g.ibo),
                R3D_SKIN_VERTEX_STRIDE, len(d.model.src.prims[pi].vertices), g.index_count, &builds,
            ) or_return
            scratch = max(scratch, size)
        }
    }
    for t in w.terrains {
        if t.cell || t.gpu.blas.handle != 0 { continue }
        scratch = max(scratch, rt_terrain_prepare(r, t.gpu, t.terrain, &builds) or_return)
    }

    // the instances
    clear(&R.list)
    clear(&R.seen)
    clear(&R.jobs)
    clear(&R.prims)
    clear(&R.prim_of)
    for pass in ([2]bool{true, false}) { // what the camera draws first: its LOD wins over the shadows'
        for d in w.draws {
            if d.pass == .Point || d.model.src == nil || (d.pass != .Cascade) != pass { continue }
            if R.check && !pass { continue } // the check compares with what the camera draws
            d.model.lod = d.lod
            if d.instances != nil {
                for m in d.instances { scratch = max(scratch, rt_add(r, R, d.model, d.pose, m, true, &builds) or_return) }
            } else {
                scratch = max(scratch, rt_add(r, R, d.model, d.pose, d.matrix_, false, &builds) or_return)
            }
        }
    }
    for t in w.terrains {
        if t.cell || t.gpu.blas.handle == 0 { continue }
        inst := vk.AccelerationStructureInstanceKHR{transform = rt_transform(1), accelerationStructureReference = u64(t.gpu.blas.address)}
        inst.mask = VK3D_RT_TERRAIN
        if R.hits {
            inst.instanceCustomIndex = u32(len(R.prims))
            append(&R.prims, Rt_Prim{albedo = rt_albedo(t.gpu.average)})
        }
        append(&R.list, inst)
    }
    n := u32(len(R.list))
    R.instances = int(n)
    bytes := vk.DeviceSize(max(n, 1)) * size_of(vk.AccelerationStructureInstanceKHR)
    if S.instances.size < bytes {
        rt_buffer_free(r, &S.instances) // unmaps
        S.instances = rt_buffer(r, bytes * 3 / 2, {.ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_KHR}, {.HOST_VISIBLE, .HOST_COHERENT}) or_return
        p: rawptr
        if vk.MapMemory(r.device, S.instances.memory, 0, S.instances.size, {}, &p) != .SUCCESS { return false }
        S.mapped = ([^]vk.AccelerationStructureInstanceKHR)(p)
    }
    copy(S.mapped[:n], R.list[:])
    if len(R.prims) > 0 {
        size := vk.DeviceSize(len(R.prims) * size_of(Rt_Prim))
        if S.prims.size < size {
            rt_buffer_free(r, &S.prims)
            S.prims = rt_buffer(r, size * 3 / 2, {.STORAGE_BUFFER}, {.HOST_VISIBLE, .HOST_COHERENT}) or_return
            at: rawptr
            if vk.MapMemory(r.device, S.prims.memory, 0, S.prims.size, {}, &at) != .SUCCESS { return false }
            S.prims_at = ([^]Rt_Prim)(at)
        }
        copy(S.prims_at[:len(R.prims)], R.prims[:])
    }

    geo := vk.AccelerationStructureGeometryKHR{sType = .ACCELERATION_STRUCTURE_GEOMETRY_KHR, geometryType = .INSTANCES}
    geo.geometry.instances = {sType = .ACCELERATION_STRUCTURE_GEOMETRY_INSTANCES_DATA_KHR}
    geo.geometry.instances.data.deviceAddress = S.instances.address
    info := vk.AccelerationStructureBuildGeometryInfoKHR{
        sType = .ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR, type = .TOP_LEVEL, flags = {.PREFER_FAST_TRACE},
        mode = .BUILD, geometryCount = 1, pGeometries = &geo,
    }
    sizes := vk.AccelerationStructureBuildSizesInfoKHR{sType = .ACCELERATION_STRUCTURE_BUILD_SIZES_INFO_KHR}
    vk.GetAccelerationStructureBuildSizesKHR(r.device, .DEVICE, &info, &n, &sizes)
    if S.tlas.size < sizes.accelerationStructureSize {
        vk3d_accel_free(r, &S.tlas) // the slot's last frame has finished
        S.tlas = accel_create(r, sizes.accelerationStructureSize * 3 / 2, .TOP_LEVEL) or_return
    }
    together: vk.DeviceSize // the posed ones are built side by side
    for B in builds { if B.posed { together += align_up(B.scratch, R.align) } }
    rt_scratch(r, R, S, max(scratch, together, sizes.buildScratchSize)) or_return
    at := vk.DeviceAddress(align_up(vk.DeviceSize(S.scratch.address), R.align))

    posed := rt_pose_dispatch(w, cmd) or_return

    // one scratch, so one build after another
    for B in builds {
        if B.posed { continue }
        B.info.scratchData.deviceAddress = at
        range := vk.AccelerationStructureBuildRangeInfoKHR{primitiveCount = B.count}
        ranges := ([^]vk.AccelerationStructureBuildRangeInfoKHR)(&range)
        vk.CmdBuildAccelerationStructuresKHR(cmd, 1, &B.info, &ranges)
        rt_barrier(cmd, {.ACCELERATION_STRUCTURE_BUILD_KHR}, {.ACCELERATION_STRUCTURE_READ_KHR, .ACCELERATION_STRUCTURE_WRITE_KHR})
    }
    R.built += len(builds) - len(R.jobs)
    if !posed { // nothing to trace this frame, and nothing to refit in the next
        for j in R.jobs { S.posed[j.slot].model = nil }
        return true
    }
    if len(R.jobs) > 0 {
        infos := make([dynamic]vk.AccelerationStructureBuildGeometryInfoKHR, 0, len(R.jobs), context.temp_allocator)
        spans := make([]vk.AccelerationStructureBuildRangeInfoKHR, len(R.jobs), context.temp_allocator)
        span_ptrs := make([][^]vk.AccelerationStructureBuildRangeInfoKHR, len(R.jobs), context.temp_allocator)
        next := at
        for B in builds {
            if !B.posed { continue }
            B.info.scratchData.deviceAddress = next
            next += vk.DeviceAddress(align_up(B.scratch, R.align))
            i := len(infos)
            spans[i].primitiveCount = B.count
            span_ptrs[i] = ([^]vk.AccelerationStructureBuildRangeInfoKHR)(&spans[i])
            append(&infos, B.info)
        }
        vk.CmdBuildAccelerationStructuresKHR(cmd, u32(len(infos)), raw_data(infos), raw_data(span_ptrs))
        rt_barrier(cmd, {.ACCELERATION_STRUCTURE_BUILD_KHR}, {.ACCELERATION_STRUCTURE_READ_KHR, .ACCELERATION_STRUCTURE_WRITE_KHR})
    }
    info.dstAccelerationStructure = S.tlas.handle
    info.scratchData.deviceAddress = at
    range := vk.AccelerationStructureBuildRangeInfoKHR{primitiveCount = n}
    ranges := ([^]vk.AccelerationStructureBuildRangeInfoKHR)(&range)
    vk.CmdBuildAccelerationStructuresKHR(cmd, 1, &info, &ranges)
    rt_barrier(cmd, {.FRAGMENT_SHADER, .COMPUTE_SHADER}, {.ACCELERATION_STRUCTURE_READ_KHR})
    R.ready = true
    return true
}

@(private="file")
Rt_Lod :: struct { model: ^VK3D_Model, lod: u8 }

// Whether traced sun shadows cover this primitive, and whether they leave out
// any of the model's current LOD: the cascades draw those.
@(private)
vk3d_rt_casts :: proc(vm: ^VK3D_Model, pi: int) -> bool {
    mask, _, ok := rt_prim(vm, pi)
    return ok && mask & (VK3D_RT_SOLID | VK3D_RT_TERRAIN | VK3D_RT_POSED) != 0
}
@(private)
vk3d_rt_leaves :: proc(vm: ^VK3D_Model) -> bool {
    if vm.src == nil { return false }
    for pi in 0 ..< len(vm.prims) { if vm.src.prims[pi].lod == vm.lod && !vk3d_rt_casts(vm, pi) { return true } }
    return false
}

// Give a program this frame's structure.
@(private)
vk3d_rt_bind :: proc(w: ^VK3D_World, p: ^VK3D_Program) {
    a := w.rt.slots[w.r.frame_index].tlas.address
    v := [2]u32{u32(a), u32(a >> 32)}
    vk3d_program_set_raw(p, "u_tlas", "uvec2", &v, size_of(v))
}

// ----------------------------------------------------------------------------
// The self-check: a camera ray per pixel against the depth that was drawn.
// ----------------------------------------------------------------------------

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
RT_CHECK_COMP :: `#version 460 core
#extension GL_EXT_ray_query : require
layout(local_size_x = 8, local_size_y = 8) in;
uniform sampler2D u_depth;
uniform uvec2 u_tlas;
uniform mat4 u_inv_vp;
uniform vec3 u_cam;
uniform ivec2 u_size;
layout(std430, binding = 0) buffer Counts { uint n[8]; };
vec3 at(vec2 uv, float z) { vec4 p = u_inv_vp * vec4(uv * 2.0 - 1.0, z * 2.0 - 1.0, 1.0); return p.xyz / p.w; }
void main() {
    ivec2 px = ivec2(gl_GlobalInvocationID.xy);
    if (any(greaterThanEqual(px, u_size))) return;
    vec2 uv = (vec2(px) + 0.5) / vec2(u_size);
    float z = texelFetch(u_depth, px, 0).r;
    vec3 dir = normalize(at(uv, 1.0) - u_cam);
    rayQueryEXT q;
    rayQueryInitializeEXT(q, accelerationStructureEXT(u_tlas), gl_RayFlagsOpaqueEXT | gl_RayFlagsCullBackFacingTrianglesEXT, 25u, u_cam, 0.01, dir, 4000.0);
    while (rayQueryProceedEXT(q)) {}
    bool hit = rayQueryGetIntersectionTypeEXT(q, true) != gl_RayQueryCommittedIntersectionNoneEXT;
    bool drawn = z < 1.0;
    uint k;
    if (!hit) k = drawn ? 1u : 0u;
    else if (!drawn) k = 2u;
    else {
        float t = rayQueryGetIntersectionTEXT(q, true), d = dot(at(uv, z) - u_cam, dir);
        k = abs(t - d) < 0.01 + d * 0.005 ? 3u : t < d ? 4u : 5u;
    }
    atomicAdd(n[k], 1u);
}
`

// Trace the check over this frame's depth, which must be readable.
@(private)
vk3d_rt_check_pass :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer) {
    r, R := w.r, &w.rt
    if !R.check || !R.ready || R.check_failed { return }
    if R.check_prog == nil {
        R.check_prog = vk3d_program_create(r, {name = "rt_check", comp = RT_CHECK_COMP})
        ok: bool
        R.check_buf, ok = rt_buffer(r, 32, {.STORAGE_BUFFER, .TRANSFER_DST}, {.HOST_VISIBLE, .HOST_COHERENT})
        if R.check_prog == nil || !ok { R.check_failed = true; return }
    }
    p := R.check_prog
    vk.CmdFillBuffer(cmd, R.check_buf.buf, 0, 32, 0)
    b := vk.MemoryBarrier2{
        sType = .MEMORY_BARRIER_2, srcStageMask = {.ALL_TRANSFER}, srcAccessMask = {.TRANSFER_WRITE},
        dstStageMask = {.COMPUTE_SHADER}, dstAccessMask = {.SHADER_STORAGE_READ, .SHADER_STORAGE_WRITE},
    }
    dep := vk.DependencyInfo{sType = .DEPENDENCY_INFO, memoryBarrierCount = 1, pMemoryBarriers = &b}
    vk.CmdPipelineBarrier2(cmd, &dep)
    size := [2]i32{w.w, w.h}
    vk3d_program_set_raw(p, "u_size", "ivec2", &size, size_of(size))
    vk3d_program_set(p, "u_inv_vp", linalg.inverse(r3d_camera_view_proj(&w.camera, f32(w.w) / f32(max(w.h, 1)), false)))
    vk3d_program_set(p, "u_cam", w.camera.position)
    vk3d_program_texture(p, "u_depth", w.depth.view, vk3d_sampler(r, vk3d_sampler_desc_nearest()), .DEPTH_STENCIL_READ_ONLY_OPTIMAL)
    vk3d_program_storage(p, "Counts", R.check_buf.buf, 0, 32)
    vk3d_rt_bind(w, p)
    vk3d_program_dispatch(r, cmd, p, nil, u32(w.w + 7) / 8, u32(w.h + 7) / 8, 1)
    h := vk.MemoryBarrier2{
        sType = .MEMORY_BARRIER_2, srcStageMask = {.COMPUTE_SHADER}, srcAccessMask = {.SHADER_STORAGE_WRITE},
        dstStageMask = {.HOST}, dstAccessMask = {.HOST_READ},
    }
    dep.pMemoryBarriers = &h
    vk.CmdPipelineBarrier2(cmd, &dep)
}

// The last frame's check, in pixels (waits for the GPU).
VK3D_Rt_Check :: struct { sky, drawn_only, traced_only, agree, traced_nearer, traced_farther: int }

vk3d_rt_check :: proc(w: ^VK3D_World) -> (c: VK3D_Rt_Check, ok: bool) {
    r, R := w.r, &w.rt
    if R.check_buf.buf == 0 { return }
    vk.DeviceWaitIdle(r.device)
    p: rawptr
    if vk.MapMemory(r.device, R.check_buf.memory, 0, 32, {}, &p) != .SUCCESS { return }
    n := ([^]u32)(p)[:8]
    c = {int(n[0]), int(n[1]), int(n[2]), int(n[3]), int(n[4]), int(n[5])}
    vk.UnmapMemory(r.device, R.check_buf.memory)
    return c, true
}

// False when the structures disagree with the picture: rays that stop where
// nothing was drawn, or in front of it, on more than 1% of the pixels (distant
// terrain is drawn coarser than it is traced), or no agreement at all. Rays
// that go farther are fine: the check leaves out what sways or is cut out.
vk3d_rt_check_print :: proc(w: ^VK3D_World) -> bool {
    if !w.r.ray_query { fmt.println("vk3d_rt: no ray queries on this device, nothing to check"); return true }
    c, ok := vk3d_rt_check(w)
    if !ok { fmt.println("vk3d_rt: the check did not run"); return false }
    fmt.printfln("vk3d_rt: %d instances, %d structures built and %d posed; rays agree with the drawn depth on %d pixels, sky on %d; drawn only %d, traced only %d, traced nearer %d, farther %d",
        w.rt.instances, w.rt.built, len(w.rt.jobs), c.agree, c.sky, c.drawn_only, c.traced_only, c.traced_nearer, c.traced_farther)
    return c.agree > 0 && (c.traced_only + c.traced_nearer) * 100 <= int(w.w) * int(w.h)
}
