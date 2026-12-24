package voidengine

// ============================================================================
// gl3d_cull: GPU-driven instance culling with indirect draws (rendering
// roadmap Phase 8h). A frame's instanced batches (one per model and LOD) are
// collected on the CPU, uploaded once, and culled in one compute dispatch:
// each instance's bounding sphere is tested against the view frustum and the
// previous frame's Hi-Z depth pyramid (gl3d_hiz.odin), and survivors are
// appended to their batch's region of a compacted buffer, counted with an
// atomic in the batch's first DrawElementsIndirect command. A second dispatch
// copies each count into the batch's other primitive commands; after one
// barrier every batch draws from the compacted instances, as often as needed
// (depth pre-pass and colour pass), with no CPU readback.
//
//   gl3d_hiz_enable(r, true)                                  // occlusion source
//   gl3d_cull_begin(&pbr)
//   h := gl3d_cull_add(&pbr, &gm, &pose, mats)                 // per model / LOD
//   gl3d_cull_run(r, &pbr)                                     // once, before drawing
//   gl3d_pbr_draw_culled(r, &pbr, &gm, &pose, h)               // instead of _instanced
//
// gl3d_pbr_draw_model_instanced_culled does all four for one batch. Needs GL
// 4.3+ (gl3d_has_compute); otherwise gl3d_pbr_draw_culled draws the batch's
// instances unculled. Shadow passes keep the plain instanced draws. Bounds are
// the batch LOD's primitives in the rest pose, padded for wind sway; the
// largest axis scale of each instance is used. The Hi-Z test is skipped on the
// first frame and after camera cuts (more than GL3D_CULL_HIZ_MAX_MOVE metres
// since the pyramid), so nothing is culled against a stale view.
//
// Meshlets (Phase 8i): with gl3d_model_build_meshlets done and
// gl3d_cull_add(..., meshlets = true), a heavy batch (at least
// GL3D_CULL_MESHLET_MIN meshlets per instance; GL 4.6) is culled further:
// the instance stage writes its instances in place (a zero matrix when
// culled), then one workgroup per (instance, 64-meshlet chunk) tests every
// meshlet's sphere (frustum, Hi-Z) and backface cone (r3d_cone_visible) and
// merges runs of visible, index-contiguous meshlets into one-instance
// commands, drawn per primitive with glMultiDrawElementsIndirectCount from
// the meshlet-ordered index buffer. Light batches (grass, ferns) stay
// instance-level: splitting their instanced draws costs more than it saves.
// The passes use SSBO bindings 0, 1, 2, 5 and 6; 3 and 4 belong to the
// clustered lights (gl3d_lights.odin) and are never touched.
// ============================================================================

import "core:math"
import "core:math/linalg"
import gl "vendor:OpenGL"
import SDL "vendor:sdl2"

GL3D_CULL_CMD_SIZE :: 20 // DrawElementsIndirectCommand: count, instanceCount, firstIndex, baseVertex, baseInstance
GL3D_CULL_HIZ_MAX_MOVE :: f32(3)
GL3D_CULL_PAD :: f32(0.5) // metres added to every radius (wind sway)
GL3D_CULL_MESHLET_MAX_DRAWS :: 1 << 20 // per batch: instances x meshlets beyond this stay instance-level
// Meshlet culling splits an instanced draw into per-instance draws; it pays
// only for heavy meshes, so lighter batches stay instance-level.
GL3D_CULL_MESHLET_MIN :: 64 // meshlets per instance
GL3D_CULL_LOD_PIXELS :: f32(1) // default cluster-LOD error threshold

// Per-primitive meshlet data of a model (gl3d_model_build_meshlets).
GL3D_Model_Meshlets :: struct {
    ebo:   u32, // the primitive's triangles in meshlet order (source-vertex indices)
    buf:   u32, // meshlet bounds and cones (SSBO, GL3D_Gpu_Meshlet)
    count: int,
}

// std430 meshlet record, in the primitive's space: bounds sphere (centre,
// radius), cone (axis, cutoff), the cluster-LOD error spheres and errors
// (r3d_cluster_lod.odin; plain meshlets: error 0, parent max(f32), always
// selected), then the index range.
GL3D_Gpu_Meshlet :: struct {
    sphere, cone:          [4]f32,
    lod_sphere:            [4]f32, // own error sphere
    parent_sphere:         [4]f32,
    error, parent_error:   f32,
    first, count:          u32,    // first index and index count in GL3D_Model_Meshlets.ebo
}

// A primitive of a meshlet batch: its region of the meshlet command buffer.
GL3D_Cull_Mprim :: struct {
    cmd_first: int, // first command
    max:       int, // instances x meshlets (0: primitive not drawn at the batch LOD)
}

GL3D_Cull_Batch :: struct {
    first, count: int,    // instances in the frame's upload
    cmd_first:    int,    // first command (one per primitive of the model)
    nprims:       int,
    sphere:       [4]f32, // model-space centre, radius
    gm:           ^GL3D_Model,
    lod:          u8,
    mesh_first:   int,    // -1, or the batch's first primitive in GL3D_Pbr_Cull.mprims (meshlet culled)
    pose:         ^R3D_Model_Pose,
}

GL3D_Pbr_Cull :: struct {
    prog, finalize_prog: u32,
    failed:    bool,
    batches:   [dynamic]GL3D_Cull_Batch,
    mats:      [dynamic]linalg.Matrix4f32, // this frame's instances (batch id in m[0][3])
    ran:       bool,                       // gl3d_cull_run culled this frame's batches on the GPU
    in_buf, out_buf, cmd_buf, batch_buf: u32,
    in_cap, out_cap, cmd_cap, batch_cap: int, // bytes
    // the batch being drawn (gl3d_pbr_draw_impl reads these while `indirect`)
    out_base:  int,
    cmd_base:  int,
    indirect:  bool,
    mesh_draw: int,  // mesh_first of the batch being drawn (-1: instance-level)
    // meshlet stage (GL 4.6 multi-draw-indirect-count)
    mesh_prog: u32,
    mesh_failed: bool,
    lod_pixels: f32, // cluster-LOD threshold in pixels (0: GL3D_CULL_LOD_PIXELS)
    mprims:    [dynamic]GL3D_Cull_Mprim,
    mcmd_total: int,
    mcmd_buf, mcount_buf: u32,
    mcmd_cap, mcount_cap: int,
    // statistics of the frame, for profiling
    submitted: int,
    survived:  int,  // counted only with `stats` on (reads the counters back: stalls)
    stats:     bool,
    mesh_submitted: int, // meshlet draws possible (instances x meshlets of meshlet batches)
    mesh_survived:  int, // meshlet draws issued (with `stats`)
    mesh_tris:      int, // triangles those draws cover (with `stats`)
}

// World-space bounding sphere of an instance (model-space sphere c, r), using
// the largest axis scale, and whether it survives the frustum test (the CPU
// mirror of the compute pass's first stage).
r3d_cull_instance :: proc "contextless" (m: linalg.Matrix4f32, c: [3]f32, r: f32, f: ^R3D_Frustum) -> (center: [3]f32, radius: f32, visible: bool) {
    w := m * linalg.Vector4f32{c.x, c.y, c.z, 1}
    center = w.xyz
    sx := linalg.length(m[0].xyz)
    sy := linalg.length(m[1].xyz)
    sz := linalg.length(m[2].xyz)
    radius = r * max(sx, max(sy, sz)) + GL3D_CULL_PAD
    visible = r3d_frustum_sphere(f, center, radius)
    return
}

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
CULL_COMP :: `#version 430 core
layout(local_size_x = 64) in;
struct Batch { vec4 sphere; uint out_first; uint cmd_first; uint nprims; uint flags; };
layout(std430, binding = 0) readonly buffer Src { mat4 src[]; };
layout(std430, binding = 1) writeonly buffer Dst { mat4 dst[]; };
layout(std430, binding = 2) buffer Cmd { uint cmd[]; };
layout(std430, binding = 5) readonly buffer Batches { Batch batch[]; };
uniform uint u_count;
uniform float u_pad;
uniform vec4 u_planes[6];
uniform int u_use_hiz;
uniform sampler2D u_hiz;
uniform mat4 u_hiz_vp;
uniform ivec3 u_hiz_size;
` + GL3D_HIZ_TEST_GLSL + `
void main() {
    uint i = gl_GlobalInvocationID.x;
    if (i >= u_count) return;
    mat4 m = src[i];
    uint b = uint(m[0][3] + 0.5);
    m[0][3] = 0.0;
    Batch B = batch[b];
    vec3 c = (m * vec4(B.sphere.xyz, 1.0)).xyz;
    float s = max(length(m[0].xyz), max(length(m[1].xyz), length(m[2].xyz)));
    float r = B.sphere.w * s + u_pad;
    bool vis = true;
    for (int k = 0; k < 6; k++) {
        if (dot(u_planes[k].xyz, c) + u_planes[k].w < -r) vis = false;
    }
    if (vis && u_use_hiz == 1 && hiz_occluded(c, r)) vis = false;
    if (B.flags == 1u) { // meshlet batch: in place, a zero matrix marks a culled instance
        dst[i] = vis ? m : mat4(0.0);
        return;
    }
    if (!vis) return;
    uint slot = atomicAdd(cmd[B.cmd_first * 5u + 1u], 1u);
    dst[B.out_first + slot] = m;
}
`

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
CULL_FINALIZE_COMP :: `#version 430 core
layout(local_size_x = 64) in;
struct Batch { vec4 sphere; uint out_first; uint cmd_first; uint nprims; uint flags; };
layout(std430, binding = 2) buffer Cmd { uint cmd[]; };
layout(std430, binding = 5) readonly buffer Batches { Batch batch[]; };
uniform uint u_batches;
void main() {
    uint b = gl_GlobalInvocationID.x;
    if (b >= u_batches) return;
    uint f = batch[b].cmd_first;
    uint n = cmd[f * 5u + 1u];
    for (uint p = 1u; p < batch[b].nprims; p++) cmd[(f + p) * 5u + 1u] = n;
}
`

// One workgroup per instance of one primitive of a meshlet batch: each meshlet's
// sphere against the frustum, its cone against the camera and the sphere
// against the Hi-Z pyramid. Meshlets are contiguous in the index buffer, so
// runs of visible ones merge into one command (baseInstance = the instance),
// appended to the primitive's region.
@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
CULL_MESHLET_COMP :: `#version 430 core
layout(local_size_x = 64) in;
struct Meshlet { vec4 sphere; vec4 cone; vec4 lod_sphere; vec4 parent_sphere; float error; float parent_error; uint first; uint count; };
layout(std430, binding = 0) readonly buffer Meshlets { Meshlet ml[]; };
layout(std430, binding = 1) readonly buffer Dst { mat4 dst[]; };
layout(std430, binding = 2) buffer Count { uint mcount[]; };
layout(std430, binding = 6) writeonly buffer MCmd { uint mcmd[]; };
uniform uint u_first, u_inst, u_meshlets, u_cmd_first, u_slot;
uniform int u_cone;
uniform float u_lod_scale, u_lod_pixels;
uniform mat4 u_node;
uniform vec3 u_cam;
uniform float u_pad;
uniform vec4 u_planes[6];
uniform int u_use_hiz;
uniform sampler2D u_hiz;
uniform mat4 u_hiz_vp;
uniform ivec3 u_hiz_size;
` + GL3D_HIZ_TEST_GLSL + `
// r3d_cluster_projected_error in world space (scaled by the instance)
float proj_error(mat4 M, float smax, float e, vec4 s) {
    if (e <= 0.0) return 0.0;
    if (e >= 1e37) return 3.0e38;
    float d = length((M * vec4(s.xyz, 1.0)).xyz - u_cam) - s.w * smax;
    if (d <= 1e-6) return 3.0e38;
    return e * smax / d * u_lod_scale;
}
bool meshlet_visible(mat4 M, vec3 sc, float smax, bool cone_ok, uint k) {
    Meshlet L = ml[k];
    // cluster LOD cut (r3d_cluster_selected): fine enough, and the parent is not
    if (proj_error(M, smax, L.error, L.lod_sphere) > u_lod_pixels) return false;
    if (proj_error(M, smax, L.parent_error, L.parent_sphere) <= u_lod_pixels) return false;
    vec3 c = (M * vec4(L.sphere.xyz, 1.0)).xyz;
    float r = L.sphere.w * smax + u_pad;
    for (int p = 0; p < 6; p++) {
        if (dot(u_planes[p].xyz, c) + u_planes[p].w < -r) return false;
    }
    // r3d_cone_visible on the world sphere
    if (cone_ok && L.cone.w > 0.0) {
        vec3 to = u_cam - c;
        float d = length(to);
        if (d > r) {
            float spread = acos(min(L.cone.w, 1.0)) + asin(min(r / d, 1.0));
            if (spread < 1.5707963 && dot(normalize(mat3(M) * L.cone.xyz), to / d) < -sin(spread)) return false;
        }
    }
    return !(u_use_hiz == 1 && hiz_occluded(c, r));
}
void emit(uint first, uint count, uint inst) {
    uint o = (u_cmd_first + atomicAdd(mcount[u_slot], 1u)) * 5u;
    mcmd[o] = count;
    mcmd[o + 1u] = 1u;
    mcmd[o + 2u] = first;
    mcmd[o + 3u] = 0u;
    mcmd[o + 4u] = inst;
}
shared bool vis[64];
void main() {
    uint i = gl_WorkGroupID.x; // workgroup (instance, 64-meshlet chunk), one lane per meshlet
    uint lane = gl_LocalInvocationID.x;
    uint base = gl_WorkGroupID.y * 64u;
    mat4 m = dst[u_first + i];
    if (m[3][3] == 0.0) return; // instance culled (uniform across the group)
    mat4 M = m * u_node;
    vec3 sc = vec3(length(M[0].xyz), length(M[1].xyz), length(M[2].xyz));
    float smax = max(sc.x, max(sc.y, sc.z));
    // non-uniform scale bends normals: no cone test then
    bool cone_ok = u_cone == 1 && min(sc.x, min(sc.y, sc.z)) > 0.99 * smax;
    uint k = base + lane;
    vis[lane] = k < u_meshlets && meshlet_visible(M, sc, smax, cone_ok, k);
    barrier();
    // the first lane of each visible run sums the run and emits it
    if (vis[lane] && (lane == 0u || !vis[lane - 1u])) {
        uint n = 0u;
        for (uint j = lane; j < 64u && vis[j]; j++) n += ml[base + j].count;
        emit(ml[k].first, n, i);
    }
}
`

@(private="file")
Mdi_Count_Proc :: #type proc "c" (mode, type: u32, indirect: uintptr, drawcount: int, maxdrawcount, stride: i32)
@(private="file")
cull_mdi_count: Mdi_Count_Proc
@(private="file")
cull_mdi_tried: bool

// Meshlet culling needs compute and glMultiDrawElementsIndirectCount (GL 4.6).
// Loaded here with its GLintptr parameter (the vendor binding declares an i32).
gl3d_cull_has_meshlets :: proc() -> bool {
    if !gl3d_has_compute() || !(gl3d_gl_major > 4 || (gl3d_gl_major == 4 && gl3d_gl_minor >= 6)) { return false }
    if !cull_mdi_tried {
        cull_mdi_tried = true
        cull_mdi_count = cast(Mdi_Count_Proc)SDL.GL_GetProcAddress("glMultiDrawElementsIndirectCount")
    }
    return cull_mdi_count != nil
}

// A primitive's meshlets as the cull's records, with its triangles in meshlet order.
@(private)
gl3d_meshlet_records :: proc(p: ^R3D_Model_Prim, allocator := context.allocator) -> (idx: []u32, recs: []GL3D_Gpu_Meshlet, ok: bool) {
    mesh, built := r3d_meshlets_build(p.vertices[:], p.indices[:])
    defer r3d_meshlets_destroy(&mesh)
    if !built || len(mesh.meshlets) == 0 { return }
    idx = r3d_meshlets_source_indices(&mesh, allocator)
    recs = make([]GL3D_Gpu_Meshlet, len(mesh.meshlets), allocator)
    for ml, k in mesh.meshlets {
        recs[k] = {sphere = {ml.center.x, ml.center.y, ml.center.z, ml.radius}, cone = {ml.cone_axis.x, ml.cone_axis.y, ml.cone_axis.z, ml.cone_cutoff}, parent_error = max(f32), first = ml.index_offset, count = ml.triangle_count * 3}
    }
    return idx, recs, true
}

// A cluster-LOD DAG's clusters as the cull's records.
@(private)
gl3d_cluster_records :: proc(cm: ^R3D_Cluster_Mesh, allocator := context.allocator) -> []GL3D_Gpu_Meshlet {
    recs := make([]GL3D_Gpu_Meshlet, len(cm.clusters), allocator)
    for c, k in cm.clusters {
        recs[k] = {
            sphere = {c.center.x, c.center.y, c.center.z, c.radius},
            cone = {c.cone_axis.x, c.cone_axis.y, c.cone_axis.z, c.cone_cutoff},
            lod_sphere = {c.error_center.x, c.error_center.y, c.error_center.z, c.error_radius},
            parent_sphere = {c.parent_center.x, c.parent_center.y, c.parent_center.z, c.parent_radius},
            error = c.error, parent_error = c.parent_error,
            first = c.index_offset, count = c.triangle_count * 3,
        }
    }
    return recs
}

// Build and upload meshlets for the model's primitives (only those of `lod`
// when lod >= 0); primitives that already have them are kept. Returns the
// model's meshlet count. Needed before gl3d_cull_add(..., meshlets = true).
gl3d_model_build_meshlets :: proc(gm: ^GL3D_Model, lod := -1) -> (total: int) {
    if gm.src == nil { return }
    if len(gm.meshlets) < len(gm.prims) { resize(&gm.meshlets, len(gm.prims)) }
    gl.BindVertexArray(0)
    for pi in 0 ..< len(gm.prims) {
        p := &gm.src.prims[pi]
        if gm.meshlets[pi].count == 0 && (lod < 0 || int(p.lod) == lod) && len(p.indices) > 0 {
            if idx, recs, ok := gl3d_meshlet_records(p, context.temp_allocator); ok {
                M := &gm.meshlets[pi]
                gl.GenBuffers(1, &M.ebo)
                gl.BindBuffer(gl.COPY_WRITE_BUFFER, M.ebo)
                gl.BufferData(gl.COPY_WRITE_BUFFER, len(idx) * 4, raw_data(idx), gl.STATIC_DRAW)
                gl.GenBuffers(1, &M.buf)
                gl.BindBuffer(gl.COPY_WRITE_BUFFER, M.buf)
                gl.BufferData(gl.COPY_WRITE_BUFFER, len(recs) * size_of(GL3D_Gpu_Meshlet), raw_data(recs), gl.STATIC_DRAW)
                gl.BindBuffer(gl.COPY_WRITE_BUFFER, 0)
                M.count = len(recs)
            }
        }
        total += gm.meshlets[pi].count
    }
    return
}

// The meshlet program, built on first use; on failure batches stay instance-level.
@(private="file")
cull_mesh_prog_ready :: proc(C: ^GL3D_Pbr_Cull) -> bool {
    if C.mesh_prog != 0 { return true }
    if C.mesh_failed || !gl3d_cull_has_meshlets() { return false }
    ok: bool
    C.mesh_prog, ok = gl3d_froxel_build_compute(CULL_MESHLET_COMP)
    if !ok { C.mesh_prog = 0; C.mesh_failed = true }
    return ok
}

// Use a cluster-LOD DAG (r3d_cluster_lod_build / _load, built from this
// primitive's vertices and indices) as primitive pi's meshlets: every level's
// clusters, selected per instance by projected error in the meshlet stage
// (GL3D_Pbr_Cull.lod_pixels). Replaces plain meshlets of that primitive.
gl3d_model_attach_cluster_lod :: proc(gm: ^GL3D_Model, pi: int, cm: ^R3D_Cluster_Mesh) -> bool {
    if pi < 0 || pi >= len(gm.prims) || len(cm.clusters) == 0 { return false }
    if len(gm.meshlets) < len(gm.prims) { resize(&gm.meshlets, len(gm.prims)) }
    M := &gm.meshlets[pi]
    if M.ebo != 0 { gl.DeleteBuffers(1, &M.ebo) }
    if M.buf != 0 { gl.DeleteBuffers(1, &M.buf) }
    M^ = {}
    recs := gl3d_cluster_records(cm, context.temp_allocator)
    gl.BindVertexArray(0)
    gl.GenBuffers(1, &M.ebo)
    gl.BindBuffer(gl.COPY_WRITE_BUFFER, M.ebo)
    gl.BufferData(gl.COPY_WRITE_BUFFER, len(cm.indices) * 4, raw_data(cm.indices), gl.STATIC_DRAW)
    gl.GenBuffers(1, &M.buf)
    gl.BindBuffer(gl.COPY_WRITE_BUFFER, M.buf)
    gl.BufferData(gl.COPY_WRITE_BUFFER, len(recs) * size_of(GL3D_Gpu_Meshlet), raw_data(recs), gl.STATIC_DRAW)
    gl.BindBuffer(gl.COPY_WRITE_BUFFER, 0)
    M.count = len(recs)
    return true
}

@(private)
gl3d_model_free_meshlets :: proc(gm: ^GL3D_Model) {
    for &M in gm.meshlets {
        if M.ebo != 0 { gl.DeleteBuffers(1, &M.ebo) }
        if M.buf != 0 { gl.DeleteBuffers(1, &M.buf) }
    }
    delete(gm.meshlets)
    gm.meshlets = nil
}

@(private="file")
cull_buffer :: proc(buf: ^u32, cap: ^int, bytes: int, data: rawptr) {
    if buf^ == 0 { gl.GenBuffers(1, buf) }
    gl.BindBuffer(gl.COPY_WRITE_BUFFER, buf^)
    if bytes > cap^ {
        for cap^ < bytes { cap^ = max(cap^ * 2, 1 << 16) }
    }
    gl.BufferData(gl.COPY_WRITE_BUFFER, cap^, nil, gl.DYNAMIC_DRAW) // orphan: last frame's draws keep theirs
    if data != nil { gl.BufferSubData(gl.COPY_WRITE_BUFFER, 0, bytes, data) }
    gl.BindBuffer(gl.COPY_WRITE_BUFFER, 0)
}

// Model-space bounding sphere of the primitives drawn at `lod` (rest pose).
@(private="file")
cull_sphere :: proc(gm: ^GL3D_Model, pose: ^R3D_Model_Pose, lod: u8) -> (s: [4]f32, ok: bool) {
    bmin := [3]f32{max(f32), max(f32), max(f32)}
    bmax := -bmin
    for pi in 0 ..< len(gm.prims) {
        p := &gm.src.prims[pi]
        if gm.hidden[pi] || p.lod != lod || gm.prims[pi].index_count == 0 { continue }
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

// Start collecting this frame's batches.
gl3d_cull_begin :: proc(pbr: ^GL3D_Pbr) {
    C := &pbr.cull
    clear(&C.batches)
    clear(&C.mats)
    clear(&C.mprims)
    C.mcmd_total = 0
    C.mesh_submitted = 0
    C.mesh_survived = 0
    C.mesh_tris = 0
    C.ran = false
    C.submitted = 0
    C.survived = 0
}

// Add one batch: the instances of gm drawn at its current LOD (gm.lod).
// Returns the handle for gl3d_pbr_draw_culled (-1: nothing to draw). With
// meshlets = true (and gl3d_model_build_meshlets done for every primitive at
// that LOD, GL 4.6) each visible instance is further culled per meshlet and
// drawn with one multi-draw per primitive; otherwise per instance.
gl3d_cull_add :: proc(pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pose: ^R3D_Model_Pose, instances: []linalg.Matrix4f32, meshlets := false) -> int {
    C := &pbr.cull
    if len(instances) == 0 { return -1 }
    s, ok := cull_sphere(gm, pose, gm.lod)
    if !ok { return -1 }
    id := len(C.batches)
    cmd_first := 0
    if id > 0 { last := C.batches[id - 1]; cmd_first = last.cmd_first + last.nprims }
    mesh_first := -1
    if meshlets && len(gm.meshlets) >= len(gm.prims) && cull_mesh_prog_ready(C) {
        need, all := 0, true
        for pi in 0 ..< len(gm.prims) {
            if gm.hidden[pi] || gm.src.prims[pi].lod != gm.lod || gm.prims[pi].index_count == 0 { continue }
            if gm.meshlets[pi].count == 0 { all = false; break }
            need += len(instances) * gm.meshlets[pi].count
        }
        if all && need >= len(instances) * GL3D_CULL_MESHLET_MIN && need <= GL3D_CULL_MESHLET_MAX_DRAWS {
            mesh_first = len(C.mprims)
            for pi in 0 ..< len(gm.prims) {
                mp := GL3D_Cull_Mprim{cmd_first = C.mcmd_total}
                if !gm.hidden[pi] && gm.src.prims[pi].lod == gm.lod && gm.prims[pi].index_count > 0 {
                    mp.max = len(instances) * gm.meshlets[pi].count
                }
                C.mcmd_total += mp.max
                append(&C.mprims, mp)
            }
            C.mesh_submitted += need
        }
    }
    append(&C.batches, GL3D_Cull_Batch{first = len(C.mats), count = len(instances), cmd_first = cmd_first, nprims = len(gm.prims), sphere = s, gm = gm, lod = gm.lod, mesh_first = mesh_first, pose = pose})
    for m in instances {
        mm := m
        mm[3, 0] = f32(id) // m[0][3] in GLSL: the bottom row of column 0, zero in an affine matrix
        append(&C.mats, mm)
    }
    C.submitted += len(instances)
    return id
}

// Cull every batch added since gl3d_cull_begin (one upload, two dispatches,
// one barrier). Without compute it does nothing and the draws fall back.
gl3d_cull_run :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr) {
    C := &pbr.cull
    C.ran = false
    if len(C.batches) == 0 || !gl3d_has_compute() || C.failed { return }
    if C.prog == 0 {
        ok1, ok2: bool
        C.prog, ok1 = gl3d_froxel_build_compute(CULL_COMP)
        C.finalize_prog, ok2 = gl3d_froxel_build_compute(CULL_FINALIZE_COMP)
        if !ok1 || !ok2 { C.failed = true; return }
    }
    gl3d_flush(r)
    MAT :: size_of(linalg.Matrix4f32)
    n := len(C.mats)
    nb := len(C.batches)
    last := C.batches[nb - 1]
    ncmd := last.cmd_first + last.nprims
    // batch table (std430: vec4 + 4 uints = 32 bytes) and commands
    Gpu_Batch :: struct { sphere: [4]f32, out_first, cmd_first, nprims, flags: u32 }
    table := make([]Gpu_Batch, nb, context.temp_allocator)
    cmds := make([]u32, ncmd * 5, context.temp_allocator)
    for b, i in C.batches {
        table[i] = {sphere = b.sphere, out_first = u32(b.first), cmd_first = u32(b.cmd_first), nprims = u32(b.nprims), flags = b.mesh_first >= 0 ? 1 : 0}
        for pi in 0 ..< b.nprims { cmds[(b.cmd_first + pi) * 5] = u32(b.gm.prims[pi].index_count) }
    }
    cull_buffer(&C.in_buf, &C.in_cap, n * MAT, raw_data(C.mats))
    cull_buffer(&C.out_buf, &C.out_cap, n * MAT, nil)
    cull_buffer(&C.cmd_buf, &C.cmd_cap, len(cmds) * 4, raw_data(cmds))
    cull_buffer(&C.batch_buf, &C.batch_cap, nb * size_of(Gpu_Batch), raw_data(table))

    aspect := gl3d_aspect(r)
    vp := r3d_camera_view_proj(&r.camera, aspect, false)
    fr := r3d_frustum_from_matrix(vp, true)
    H := &r.hiz
    use_hiz := H.enabled && H.valid && linalg.length(r.camera.position - H.cam_pos) < GL3D_CULL_HIZ_MAX_MOVE

    gl.UseProgram(C.prog)
    gl.BindBufferRange(gl.SHADER_STORAGE_BUFFER, 0, C.in_buf, 0, n * MAT)
    gl.BindBufferRange(gl.SHADER_STORAGE_BUFFER, 1, C.out_buf, 0, n * MAT)
    gl.BindBufferRange(gl.SHADER_STORAGE_BUFFER, 2, C.cmd_buf, 0, len(cmds) * 4)
    gl.BindBufferRange(gl.SHADER_STORAGE_BUFFER, 5, C.batch_buf, 0, nb * size_of(Gpu_Batch))
    gl.Uniform1ui(gl.GetUniformLocation(C.prog, "u_count"), u32(n))
    gl.Uniform1f(gl.GetUniformLocation(C.prog, "u_pad"), GL3D_CULL_PAD)
    gl.Uniform4fv(gl.GetUniformLocation(C.prog, "u_planes"), 6, &fr.planes[0][0])
    gl.Uniform1i(gl.GetUniformLocation(C.prog, "u_use_hiz"), use_hiz ? 1 : 0)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindSampler(0, 0)
    gl.BindTexture(gl.TEXTURE_2D, use_hiz ? H.tex : 0)
    gl.Uniform1i(gl.GetUniformLocation(C.prog, "u_hiz"), 0)
    if use_hiz {
        hvp := H.vp
        gl.UniformMatrix4fv(gl.GetUniformLocation(C.prog, "u_hiz_vp"), 1, false, &hvp[0][0])
        gl.Uniform3i(gl.GetUniformLocation(C.prog, "u_hiz_size"), H.size.x, H.size.y, H.levels)
    }
    gl.DispatchCompute(u32(n + 63) / 64, 1, 1)
    gl.MemoryBarrier(gl.SHADER_STORAGE_BARRIER_BIT)
    gl.UseProgram(C.finalize_prog)
    gl.Uniform1ui(gl.GetUniformLocation(C.finalize_prog, "u_batches"), u32(nb))
    gl.DispatchCompute(u32(nb + 63) / 64, 1, 1)
    if len(C.mprims) > 0 { cull_meshlet_stage(r, C, &fr, use_hiz) }
    gl.MemoryBarrier(gl.COMMAND_BARRIER_BIT | gl.VERTEX_ATTRIB_ARRAY_BARRIER_BIT | gl.SHADER_STORAGE_BARRIER_BIT)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.UseProgram(0)
    // Slots 3/4 belong to the clustered lights; leave them alone.
    for i in ([5]u32{0, 1, 2, 5, 6}) { gl.BindBufferBase(gl.SHADER_STORAGE_BUFFER, i, 0) }
    C.ran = true
    if C.stats {
        got := make([]u32, len(cmds), context.temp_allocator)
        gl.BindBuffer(gl.COPY_READ_BUFFER, C.cmd_buf)
        gl.GetBufferSubData(gl.COPY_READ_BUFFER, 0, len(cmds) * 4, raw_data(got))
        for b in C.batches { C.survived += int(got[b.cmd_first * 5 + 1]) }
        if len(C.mprims) > 0 {
            mc := make([]u32, len(C.mprims), context.temp_allocator)
            gl.BindBuffer(gl.COPY_READ_BUFFER, C.mcount_buf)
            gl.GetBufferSubData(gl.COPY_READ_BUFFER, 0, len(mc) * 4, raw_data(mc))
            for v in mc { C.mesh_survived += int(v) }
            // triangles the meshlet draws issue (sum of their index counts)
            if C.mcmd_total > 0 {
                cmdv := make([]u32, C.mcmd_total * 5, context.temp_allocator)
                gl.BindBuffer(gl.COPY_READ_BUFFER, C.mcmd_buf)
                gl.GetBufferSubData(gl.COPY_READ_BUFFER, 0, len(cmdv) * 4, raw_data(cmdv))
                for mp, k in C.mprims {
                    for d in 0 ..< min(int(mc[k]), mp.max) { C.mesh_tris += int(cmdv[(mp.cmd_first + d) * 5]) / 3 }
                }
            }
        }
        gl.BindBuffer(gl.COPY_READ_BUFFER, 0)
    }
}

// Second stage for meshlet batches (after the instance stage's barrier):
// one dispatch per drawn primitive. The Hi-Z texture is still on unit 0.
@(private="file")
cull_meshlet_stage :: proc(r: ^GL3D_Renderer, C: ^GL3D_Pbr_Cull, fr: ^R3D_Frustum, use_hiz: bool) {
    zeros := make([]u32, len(C.mprims), context.temp_allocator)
    cull_buffer(&C.mcount_buf, &C.mcount_cap, len(zeros) * 4, raw_data(zeros))
    cull_buffer(&C.mcmd_buf, &C.mcmd_cap, max(C.mcmd_total, 1) * GL3D_CULL_CMD_SIZE, nil)
    P := C.mesh_prog
    gl.UseProgram(P)
    loc :: proc(p: u32, n: cstring) -> i32 { return gl.GetUniformLocation(p, n) }
    gl.Uniform1f(loc(P, "u_pad"), GL3D_CULL_PAD)
    gl.Uniform4fv(loc(P, "u_planes"), 6, &fr.planes[0][0])
    cam := r.camera.position
    gl.Uniform3f(loc(P, "u_cam"), cam.x, cam.y, cam.z)
    // pixels per unit of error at unit distance: viewport height / (2 tan(fov_y / 2))
    gl.Uniform1f(loc(P, "u_lod_scale"), f32(r.height) / (2 * math.tan(r.camera.fov_y * 0.5)))
    gl.Uniform1f(loc(P, "u_lod_pixels"), C.lod_pixels > 0 ? C.lod_pixels : GL3D_CULL_LOD_PIXELS)
    gl.Uniform1i(loc(P, "u_use_hiz"), use_hiz ? 1 : 0)
    gl.Uniform1i(loc(P, "u_hiz"), 0)
    if use_hiz {
        H := &r.hiz
        hvp := H.vp
        gl.UniformMatrix4fv(loc(P, "u_hiz_vp"), 1, false, &hvp[0][0])
        gl.Uniform3i(loc(P, "u_hiz_size"), H.size.x, H.size.y, H.levels)
    }
    gl.MemoryBarrier(gl.SHADER_STORAGE_BARRIER_BIT) // the instance stage's in-place matrices
    gl.BindBufferBase(gl.SHADER_STORAGE_BUFFER, 1, C.out_buf)
    gl.BindBufferBase(gl.SHADER_STORAGE_BUFFER, 2, C.mcount_buf)
    gl.BindBufferBase(gl.SHADER_STORAGE_BUFFER, 6, C.mcmd_buf)
    for &b in C.batches {
        if b.mesh_first < 0 { continue }
        gm := b.gm
        for pi in 0 ..< b.nprims {
            mp := C.mprims[b.mesh_first + pi]
            if mp.max == 0 { continue }
            src := &gm.src.prims[pi]
            node := linalg.MATRIX4F32_IDENTITY
            if b.pose != nil && src.node >= 0 && src.node < len(b.pose.global) { node = b.pose.global[src.node] }
            mt_double := src.material >= 0 && src.material < len(gm.src.materials) && gm.src.materials[src.material].double_sided
            gl.BindBufferBase(gl.SHADER_STORAGE_BUFFER, 0, gm.meshlets[pi].buf)
            gl.Uniform1ui(loc(P, "u_first"), u32(b.first))
            gl.Uniform1ui(loc(P, "u_inst"), u32(b.count))
            gl.Uniform1ui(loc(P, "u_meshlets"), u32(gm.meshlets[pi].count))
            gl.Uniform1ui(loc(P, "u_cmd_first"), u32(mp.cmd_first))
            gl.Uniform1ui(loc(P, "u_slot"), u32(b.mesh_first + pi))
            gl.Uniform1i(loc(P, "u_cone"), mt_double ? 0 : 1)
            gl.UniformMatrix4fv(loc(P, "u_node"), 1, false, &node[0][0])
            gl.DispatchCompute(u32(b.count), u32(gm.meshlets[pi].count + 63) / 64, 1)
        }
    }
}

// Issue one meshlet batch primitive: a multi-draw of the commands the meshlet
// stage wrote, the count read on the GPU (gl3d_pbr_draw_impl, VAO bound).
@(private)
gl3d_cull_draw_meshlets :: proc(pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pi: int) {
    C := &pbr.cull
    mp := C.mprims[C.mesh_draw + pi]
    if mp.max == 0 { return }
    gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, gm.meshlets[pi].ebo)
    gl.BindBuffer(gl.DRAW_INDIRECT_BUFFER, C.mcmd_buf)
    gl.BindBuffer(gl.PARAMETER_BUFFER, C.mcount_buf)
    cull_mdi_count(gl.TRIANGLES, gl.UNSIGNED_INT, uintptr(mp.cmd_first * GL3D_CULL_CMD_SIZE), (C.mesh_draw + pi) * 4, i32(mp.max), GL3D_CULL_CMD_SIZE)
    gl.BindBuffer(gl.PARAMETER_BUFFER, 0)
    gl.BindBuffer(gl.DRAW_INDIRECT_BUFFER, 0)
    gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, gm.prims[pi].ebo) // the VAO keeps its own index buffer
}

// Draw a batch added with gl3d_cull_add (its model must still be at the
// batch's LOD). Falls back to the unculled instances when the cull did not run.
gl3d_pbr_draw_culled :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pose: ^R3D_Model_Pose, handle: int) {
    C := &pbr.cull
    if handle < 0 || handle >= len(C.batches) { return }
    b := C.batches[handle]
    if !C.ran {
        mats := C.mats[b.first:][:b.count]
        for &m in mats { m[3, 0] = 0 }
        gl3d_pbr_draw_model_instanced(r, pbr, gm, pose, mats)
        return
    }
    C.out_base = b.first * size_of(linalg.Matrix4f32)
    C.cmd_base = b.cmd_first * GL3D_CULL_CMD_SIZE
    C.mesh_draw = b.mesh_first
    C.indirect = true
    one := [1]linalg.Matrix4f32{linalg.MATRIX4F32_IDENTITY} // marks the draw as instanced
    gl3d_pbr_draw_impl(r, pbr, gm, pose, linalg.MATRIX4F32_IDENTITY, one[:])
    C.indirect = false
    C.mesh_draw = -1
}

// One batch, culled and drawn at once (convenience; prefer one gl3d_cull_run
// per frame for many batches).
gl3d_pbr_draw_model_instanced_culled :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pose: ^R3D_Model_Pose, instances: []linalg.Matrix4f32) {
    if len(instances) == 0 { return }
    if !gl3d_has_compute() || pbr.cull.failed || !gm.instancing {
        gl3d_pbr_draw_model_instanced(r, pbr, gm, pose, instances)
        return
    }
    gl3d_cull_begin(pbr)
    h := gl3d_cull_add(pbr, gm, pose, instances)
    gl3d_cull_run(r, pbr)
    gl3d_pbr_draw_culled(r, pbr, gm, pose, h)
}

@(private)
gl3d_cull_free :: proc(p: ^GL3D_Pbr) {
    C := &p.cull
    if C.prog != 0 { gl.DeleteProgram(C.prog) }
    if C.finalize_prog != 0 { gl.DeleteProgram(C.finalize_prog) }
    if C.mesh_prog != 0 { gl.DeleteProgram(C.mesh_prog) }
    for b in ([]^u32{&C.mcmd_buf, &C.mcount_buf}) { if b^ != 0 { gl.DeleteBuffers(1, b) } }
    delete(C.mprims)
    for b in ([]^u32{&C.in_buf, &C.out_buf, &C.cmd_buf, &C.batch_buf}) { if b^ != 0 { gl.DeleteBuffers(1, b) } }
    delete(C.batches)
    delete(C.mats)
    C^ = {}
}
