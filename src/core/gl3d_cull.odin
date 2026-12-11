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
// The passes use SSBO bindings 0, 1, 2 and 5; 3 and 4 belong to the clustered
// lights (gl3d_lights.odin) and are never touched.
// ============================================================================

import "core:math/linalg"
import gl "vendor:OpenGL"

GL3D_CULL_CMD_SIZE :: 20 // DrawElementsIndirectCommand: count, instanceCount, firstIndex, baseVertex, baseInstance
GL3D_CULL_HIZ_MAX_MOVE :: f32(3)
GL3D_CULL_PAD :: f32(0.5) // metres added to every radius (wind sway)

GL3D_Cull_Batch :: struct {
    first, count: int,    // instances in the frame's upload
    cmd_first:    int,    // first command (one per primitive of the model)
    nprims:       int,
    sphere:       [4]f32, // model-space centre, radius
    gm:           ^GL3D_Model,
    lod:          u8,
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
    // statistics of the frame, for profiling
    submitted: int,
    survived:  int,  // counted only with `stats` on (reads the counters back: stalls)
    stats:     bool,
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

@(private="file")
CULL_COMP :: `#version 430 core
layout(local_size_x = 64) in;
struct Batch { vec4 sphere; uint out_first; uint cmd_first; uint nprims; uint pad; };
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
    for (int k = 0; k < 6; k++) {
        if (dot(u_planes[k].xyz, c) + u_planes[k].w < -r) return;
    }
    if (u_use_hiz == 1 && hiz_occluded(c, r)) return;
    uint slot = atomicAdd(cmd[B.cmd_first * 5u + 1u], 1u);
    dst[B.out_first + slot] = m;
}
`

@(private="file")
CULL_FINALIZE_COMP :: `#version 430 core
layout(local_size_x = 64) in;
struct Batch { vec4 sphere; uint out_first; uint cmd_first; uint nprims; uint pad; };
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
    C.ran = false
    C.submitted = 0
    C.survived = 0
}

// Add one batch: the instances of gm drawn at its current LOD (gm.lod).
// Returns the handle for gl3d_pbr_draw_culled (-1: nothing to draw).
gl3d_cull_add :: proc(pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pose: ^R3D_Model_Pose, instances: []linalg.Matrix4f32) -> int {
    C := &pbr.cull
    if len(instances) == 0 { return -1 }
    s, ok := cull_sphere(gm, pose, gm.lod)
    if !ok { return -1 }
    id := len(C.batches)
    cmd_first := 0
    if id > 0 { last := C.batches[id - 1]; cmd_first = last.cmd_first + last.nprims }
    append(&C.batches, GL3D_Cull_Batch{first = len(C.mats), count = len(instances), cmd_first = cmd_first, nprims = len(gm.prims), sphere = s, gm = gm, lod = gm.lod})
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
    Gpu_Batch :: struct { sphere: [4]f32, out_first, cmd_first, nprims, pad: u32 }
    table := make([]Gpu_Batch, nb, context.temp_allocator)
    cmds := make([]u32, ncmd * 5, context.temp_allocator)
    for b, i in C.batches {
        table[i] = {sphere = b.sphere, out_first = u32(b.first), cmd_first = u32(b.cmd_first), nprims = u32(b.nprims)}
        for pi in 0 ..< b.nprims { cmds[(b.cmd_first + pi) * 5] = u32(b.gm.prims[pi].index_count) }
    }
    cull_buffer(&C.in_buf, &C.in_cap, n * MAT, raw_data(C.mats))
    cull_buffer(&C.out_buf, &C.out_cap, n * MAT, nil)
    cull_buffer(&C.cmd_buf, &C.cmd_cap, len(cmds) * 4, raw_data(cmds))
    cull_buffer(&C.batch_buf, &C.batch_cap, nb * size_of(Gpu_Batch), raw_data(table))

    aspect := f32(r.width) / f32(max(r.height, 1))
    vp := r3d_camera_view_proj(&r.camera, aspect, false)
    fr := r3d_frustum_from_matrix(vp, true)
    H := &r.hiz
    use_hiz := H.valid && linalg.length(r.camera.position - H.cam_pos) < GL3D_CULL_HIZ_MAX_MOVE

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
    gl.MemoryBarrier(gl.COMMAND_BARRIER_BIT | gl.VERTEX_ATTRIB_ARRAY_BARRIER_BIT | gl.SHADER_STORAGE_BARRIER_BIT)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.UseProgram(0)
    // Slots 3/4 belong to the clustered lights; leave them alone.
    for i in ([4]u32{0, 1, 2, 5}) { gl.BindBufferBase(gl.SHADER_STORAGE_BUFFER, i, 0) }
    C.ran = true
    if C.stats {
        got := make([]u32, len(cmds), context.temp_allocator)
        gl.BindBuffer(gl.COPY_READ_BUFFER, C.cmd_buf)
        gl.GetBufferSubData(gl.COPY_READ_BUFFER, 0, len(cmds) * 4, raw_data(got))
        gl.BindBuffer(gl.COPY_READ_BUFFER, 0)
        for b in C.batches { C.survived += int(got[b.cmd_first * 5 + 1]) }
    }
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
    C.indirect = true
    one := [1]linalg.Matrix4f32{linalg.MATRIX4F32_IDENTITY} // marks the draw as instanced
    gl3d_pbr_draw_impl(r, pbr, gm, pose, linalg.MATRIX4F32_IDENTITY, one[:])
    C.indirect = false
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
    for b in ([]^u32{&C.in_buf, &C.out_buf, &C.cmd_buf, &C.batch_buf}) { if b^ != 0 { gl.DeleteBuffers(1, b) } }
    delete(C.batches)
    delete(C.mats)
    C^ = {}
}
