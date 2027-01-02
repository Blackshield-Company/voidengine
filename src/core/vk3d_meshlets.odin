package voidengine

// Vulkan port, M4: per-model meshlet buffers for the GPU cull's second stage
// (vk3d_cull.odin), the counterpart of gl3d_model_build_meshlets and
// gl3d_model_attach_cluster_lod, with the same records.
//
//   vk3d_model_build_meshlets(r, &vm, 0) // the primitives of LOD 0
//   w.gpu_cull, w.cull.meshlets = true, true

import vk "vendor:vulkan"

// One primitive's meshlets.
VK3D_Model_Meshlets :: struct {
    ibo:     vk.Buffer, // the primitive's triangles in meshlet order (source-vertex indices)
    buf:     vk.Buffer, // GL3D_Gpu_Meshlet records
    ibo_mem: vk.DeviceMemory,
    buf_mem: vk.DeviceMemory,
    count:   int,
}

@(private="file")
meshlets_free :: proc(r: ^VK3D_Renderer, M: ^VK3D_Model_Meshlets) {
    if M.buf != 0 { vk3d_descriptors_invalidate(r) }
    for b in ([2]vk.Buffer{M.ibo, M.buf}) { if b != 0 { vk.DestroyBuffer(r.device, b, nil) } }
    for m in ([2]vk.DeviceMemory{M.ibo_mem, M.buf_mem}) { if m != 0 { vk.FreeMemory(r.device, m, nil) } }
    M^ = {}
}

@(private="file")
meshlets_upload :: proc(r: ^VK3D_Renderer, M: ^VK3D_Model_Meshlets, idx: []u32, recs: []GL3D_Gpu_Meshlet) -> bool {
    ok_i, ok_r: bool
    M.ibo, M.ibo_mem, ok_i = vk3d_static_buffer(r, raw_data(idx), len(idx) * size_of(u32), {.INDEX_BUFFER})
    M.buf, M.buf_mem, ok_r = vk3d_static_buffer(r, raw_data(recs), len(recs) * size_of(GL3D_Gpu_Meshlet), {.STORAGE_BUFFER})
    if !ok_i || !ok_r {
        meshlets_free(r, M)
        return false
    }
    M.count = len(recs)
    return true
}

// Build and upload meshlets for the model's primitives (only those of `lod`
// when lod >= 0); primitives that already have them are kept. Returns the
// model's meshlet count.
vk3d_model_build_meshlets :: proc(r: ^VK3D_Renderer, vm: ^VK3D_Model, lod := -1) -> (total: int) {
    if vm.src == nil { return }
    if len(vm.meshlets) < len(vm.prims) { resize(&vm.meshlets, len(vm.prims)) }
    for pi in 0 ..< len(vm.prims) {
        p := &vm.src.prims[pi]
        if vm.meshlets[pi].count == 0 && (lod < 0 || int(p.lod) == lod) && len(p.indices) > 0 {
            if idx, recs, ok := gl3d_meshlet_records(p, context.temp_allocator); ok {
                if !meshlets_upload(r, &vm.meshlets[pi], idx, recs) {
                    report_eprintln("vk3d: a primitive's meshlets could not be uploaded; it draws whole")
                }
            }
        }
        total += vm.meshlets[pi].count
    }
    return
}

// Use a cluster-LOD DAG as primitive pi's meshlets (gl3d_model_attach_cluster_lod).
// Waits for the GPU when it replaces meshlets a frame in flight may draw.
vk3d_model_attach_cluster_lod :: proc(r: ^VK3D_Renderer, vm: ^VK3D_Model, pi: int, cm: ^R3D_Cluster_Mesh) -> bool {
    if pi < 0 || pi >= len(vm.prims) || len(cm.clusters) == 0 { return false }
    if len(vm.meshlets) < len(vm.prims) { resize(&vm.meshlets, len(vm.prims)) }
    fresh: VK3D_Model_Meshlets
    if !meshlets_upload(r, &fresh, cm.indices[:], gl3d_cluster_records(cm, context.temp_allocator)) { return false }
    M := &vm.meshlets[pi]
    if M.count > 0 { vk.DeviceWaitIdle(r.device) }
    meshlets_free(r, M)
    M^ = fresh
    return true
}

// The caller has waited for the GPU.
@(private)
vk3d_model_free_meshlets :: proc(r: ^VK3D_Renderer, vm: ^VK3D_Model) {
    for &M in vm.meshlets { meshlets_free(r, &M) }
    delete(vm.meshlets)
    vm.meshlets = nil
}
