package voidengine

// ============================================================================
// gl3d_hiz: hierarchical depth pyramid (rendering roadmap Phase 8g), the
// occlusion source for GPU culling. At the end of every frame (before the
// post passes) the scene depth is reduced with compute into an R32F mip
// chain that keeps the farthest depth of each block: level 0 is half the
// render size, each level halves again. The frame's view-projection
// (jittered, as the depth was drawn) is kept with it, so the next frame can
// test bounds against what was visible last frame:
//
//   gl3d_hiz_enable(r, true)          // GL 4.3+ (gl3d_has_compute); no-op otherwise
//   ... next frame: r.hiz.valid, r.hiz.tex, r.hiz.vp, r.hiz.size, r.hiz.levels
//
// A sphere is occluded when its nearest depth lies behind the farthest depth
// stored over its screen rectangle, read at the level where that rectangle
// spans at most 2 x 2 texels (r3d_hiz_* mirror the test on the CPU; the GPU
// cull uses GL3D_HIZ_TEST_GLSL). The reduction reads a 3 x 3 source block per
// texel, so odd sizes stay conservative.
// ============================================================================

import "core:math"
import "core:math/linalg"
import gl "vendor:OpenGL"

GL3D_Hiz :: struct {
    enabled:  bool,
    valid:    bool,              // tex holds a finished pyramid of an earlier frame
    tex:      u32,               // R32F, `levels` mips, farthest depth (0..1)
    size:     [2]i32,            // level 0 size
    levels:   i32,
    vp:       linalg.Matrix4f32, // view-projection the depth was drawn with
    cam_pos:  [3]f32,            // camera position then (culling skips the pyramid after a cut)
    init_prog, reduce_prog: u32,
    failed:   bool,
}

gl3d_hiz_enable :: proc(r: ^GL3D_Renderer, on: bool) {
    r.hiz.enabled = on
    if !on { r.hiz.valid = false }
}

// Mip count for a level-0 size (down to 1 x 1): GL's floor(log2) + 1, mip
// sizes halving with rounding down (the reduction's 3 x 3 reads cover the
// odd row and column).
r3d_hiz_levels :: proc "contextless" (w, h: i32) -> i32 {
    n := i32(1)
    m := max(w, h)
    for m > 1 { m /= 2; n += 1 }
    return n
}

// Screen rectangle (uv, 0..1, y up) and nearest depth (0..1) of a sphere
// under `vp` (OpenGL clip space), from the 8 corners of its bounding box.
// ok = false when a corner is behind the eye: such a sphere must be drawn.
r3d_hiz_project_sphere :: proc "contextless" (center: [3]f32, radius: f32, vp: linalg.Matrix4f32) -> (uv_min, uv_max: [2]f32, zmin: f32, ok: bool) {
    uv_min = {max(f32), max(f32)}
    uv_max = {-max(f32), -max(f32)}
    zmin = max(f32)
    for c in 0 ..< 8 {
        p := center + [3]f32{c & 1 != 0 ? radius : -radius, c & 2 != 0 ? radius : -radius, c & 4 != 0 ? radius : -radius}
        q := vp * linalg.Vector4f32{p.x, p.y, p.z, 1}
        if q.w <= 1e-4 { return {}, {}, 0, false }
        n := q.xyz / q.w
        uv := [2]f32{n.x * 0.5 + 0.5, n.y * 0.5 + 0.5}
        uv_min = linalg.min(uv_min, uv)
        uv_max = linalg.max(uv_max, uv)
        zmin = min(zmin, n.z * 0.5 + 0.5)
    }
    ok = true
    return
}

// True when the projected rectangle (and its depth) lies wholly inside the
// pyramid's frame. Anything reaching past an edge was not on that screen, so
// the pyramid knows nothing about it and the object must be kept.
r3d_hiz_on_screen :: proc "contextless" (uv_min, uv_max: [2]f32, zmin: f32) -> bool {
    return uv_min.x >= 0 && uv_min.y >= 0 && uv_max.x <= 1 && uv_max.y <= 1 && zmin >= 0
}

// The pyramid level whose texels are at least as large as the rectangle, so
// it spans at most 2 x 2 texels there (clamped to the last level).
r3d_hiz_pick_level :: proc "contextless" (uv_min, uv_max: [2]f32, size: [2]i32, levels: i32) -> i32 {
    ext := max((uv_max.x - uv_min.x) * f32(size.x), (uv_max.y - uv_min.y) * f32(size.y))
    l := i32(math.ceil(math.log2(max(ext, 1))))
    return max(min(l, levels - 1), 0)
}

// Occlusion verdict from the farthest depths of the (up to) four texels the
// rectangle touches at the picked level.
r3d_hiz_occluded :: proc "contextless" (zmin: f32, texels: [4]f32) -> bool {
    far := max(max(texels[0], texels[1]), max(texels[2], texels[3]))
    return zmin > far
}

// GLSL of the same test, for culling shaders (GLSL 430): include it after
// declaring `uniform sampler2D u_hiz; uniform mat4 u_hiz_vp; uniform ivec3
// u_hiz_size;` (x, y level-0 size, z levels).
GL3D_HIZ_TEST_GLSL :: `
bool hiz_occluded(vec3 c, float r) {
    vec2 lo = vec2(1e30), hi = vec2(-1e30);
    float zmin = 1e30;
    for (int k = 0; k < 8; k++) {
        vec3 p = c + vec3((k & 1) != 0 ? r : -r, (k & 2) != 0 ? r : -r, (k & 4) != 0 ? r : -r);
        vec4 q = u_hiz_vp * vec4(p, 1.0);
        if (q.w <= 1e-4) return false;
        vec3 n = q.xyz / q.w;
        vec2 uv = n.xy * 0.5 + 0.5;
        lo = min(lo, uv); hi = max(hi, uv);
        zmin = min(zmin, n.z * 0.5 + 0.5);
    }
    // Any part off last frame's screen is unknown there: keep the sphere.
    if (lo.x < 0.0 || lo.y < 0.0 || hi.x > 1.0 || hi.y > 1.0 || zmin < 0.0) return false;
    vec2 ext = (hi - lo) * vec2(u_hiz_size.xy);
    int l = clamp(int(ceil(log2(max(max(ext.x, ext.y), 1.0)))), 0, u_hiz_size.z - 1);
    ivec2 sz = max(u_hiz_size.xy >> l, ivec2(1));
    ivec2 a = clamp(ivec2(lo * vec2(sz)), ivec2(0), sz - 1);
    ivec2 b = clamp(ivec2(hi * vec2(sz)), ivec2(0), sz - 1);
    float far = max(max(texelFetch(u_hiz, a, l).r, texelFetch(u_hiz, ivec2(b.x, a.y), l).r),
                    max(texelFetch(u_hiz, ivec2(a.x, b.y), l).r, texelFetch(u_hiz, b, l).r));
    return zmin > far;
}
`

@(private="file")
HIZ_INIT_COMP :: `#version 430 core
layout(local_size_x = 8, local_size_y = 8) in;
uniform sampler2D u_depth;
layout(r32f, binding = 0) writeonly uniform image2D u_dst;
uniform ivec2 u_src_size;
void main() {
    ivec2 d = ivec2(gl_GlobalInvocationID.xy);
    if (any(greaterThanEqual(d, imageSize(u_dst)))) return;
    float m = 0.0;
    for (int y = 0; y < 3; y++) for (int x = 0; x < 3; x++) {
        ivec2 s = min(d * 2 + ivec2(x, y), u_src_size - 1);
        m = max(m, texelFetch(u_depth, s, 0).r);
    }
    imageStore(u_dst, d, vec4(m));
}
`

@(private="file")
HIZ_REDUCE_COMP :: `#version 430 core
layout(local_size_x = 8, local_size_y = 8) in;
layout(r32f, binding = 0) readonly uniform image2D u_src;
layout(r32f, binding = 1) writeonly uniform image2D u_dst;
void main() {
    ivec2 d = ivec2(gl_GlobalInvocationID.xy);
    if (any(greaterThanEqual(d, imageSize(u_dst)))) return;
    ivec2 ss = imageSize(u_src);
    float m = 0.0;
    for (int y = 0; y < 3; y++) for (int x = 0; x < 3; x++) {
        m = max(m, imageLoad(u_src, min(d * 2 + ivec2(x, y), ss - 1)).r);
    }
    imageStore(u_dst, d, vec4(m));
}
`

// Build the pyramid from this frame's scene depth (gl3d_end_frame calls it).
@(private)
gl3d_hiz_build :: proc(r: ^GL3D_Renderer) {
    H := &r.hiz
    if !H.enabled || H.failed || !gl3d_has_compute() || r.scene_depth_tex == 0 { H.valid = false; return }
    if r.camera.ortho_height > 0 { H.valid = false; return }
    if H.init_prog == 0 {
        ok1, ok2: bool
        H.init_prog, ok1 = gl3d_froxel_build_compute(HIZ_INIT_COMP)
        H.reduce_prog, ok2 = gl3d_froxel_build_compute(HIZ_REDUCE_COMP)
        if !ok1 || !ok2 { H.failed = true; H.valid = false; return }
    }
    w0, h0 := max((r.width + 1) / 2, 1), max((r.height + 1) / 2, 1)
    if H.tex == 0 || H.size != {w0, h0} {
        if H.tex != 0 { gl.DeleteTextures(1, &H.tex) }
        H.size = {w0, h0}
        H.levels = r3d_hiz_levels(w0, h0)
        gl.GenTextures(1, &H.tex)
        gl.BindTexture(gl.TEXTURE_2D, H.tex)
        gl.TexStorage2D(gl.TEXTURE_2D, H.levels, gl.R32F, w0, h0)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST_MIPMAP_NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        gl.BindTexture(gl.TEXTURE_2D, 0)
    }
    gl.UseProgram(H.init_prog)
    gl.BindSampler(0, 0) // the depth texture's own state (no compare mode)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
    gl.Uniform1i(gl.GetUniformLocation(H.init_prog, "u_depth"), 0)
    gl.Uniform2i(gl.GetUniformLocation(H.init_prog, "u_src_size"), r.width, r.height)
    gl.BindImageTexture(0, H.tex, 0, false, 0, gl.WRITE_ONLY, gl.R32F)
    gl.DispatchCompute(u32(w0 + 7) / 8, u32(h0 + 7) / 8, 1)
    gl.UseProgram(H.reduce_prog)
    for l in 1 ..< H.levels {
        gl.MemoryBarrier(gl.SHADER_IMAGE_ACCESS_BARRIER_BIT)
        lw, lh := max(w0 >> u32(l), 1), max(h0 >> u32(l), 1)
        gl.BindImageTexture(0, H.tex, l - 1, false, 0, gl.READ_ONLY, gl.R32F)
        gl.BindImageTexture(1, H.tex, l, false, 0, gl.WRITE_ONLY, gl.R32F)
        gl.DispatchCompute(u32(lw + 7) / 8, u32(lh + 7) / 8, 1)
    }
    gl.MemoryBarrier(gl.SHADER_IMAGE_ACCESS_BARRIER_BIT | gl.TEXTURE_FETCH_BARRIER_BIT)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.UseProgram(0)
    aspect := f32(r.width) / f32(max(r.height, 1))
    H.vp = r3d_camera_view_proj(&r.camera, aspect, false)
    H.cam_pos = r.camera.position
    H.valid = true
}

// Read one pyramid level back (debug and tests only: stalls the GPU).
gl3d_hiz_read_level :: proc(r: ^GL3D_Renderer, level: i32, allocator := context.allocator) -> (px: []f32, w, h: i32) {
    H := &r.hiz
    if !H.valid || level < 0 || level >= H.levels { return }
    w, h = max(H.size.x >> u32(level), 1), max(H.size.y >> u32(level), 1)
    px = make([]f32, int(w * h), allocator)
    gl.MemoryBarrier(gl.TEXTURE_UPDATE_BARRIER_BIT)
    prev_pack: i32
    gl.GetIntegerv(gl.PIXEL_PACK_BUFFER_BINDING, &prev_pack)
    gl.BindBuffer(gl.PIXEL_PACK_BUFFER, 0) // read into client memory, not a bound pack buffer
    defer gl.BindBuffer(gl.PIXEL_PACK_BUFFER, u32(prev_pack))
    gl.BindTexture(gl.TEXTURE_2D, H.tex)
    gl.GetTexImage(gl.TEXTURE_2D, level, gl.RED, gl.FLOAT, raw_data(px))
    gl.BindTexture(gl.TEXTURE_2D, 0)
    return
}

@(private)
gl3d_hiz_free :: proc(r: ^GL3D_Renderer) {
    H := &r.hiz
    if H.tex != 0 { gl.DeleteTextures(1, &H.tex) }
    if H.init_prog != 0 { gl.DeleteProgram(H.init_prog) }
    if H.reduce_prog != 0 { gl.DeleteProgram(H.reduce_prog) }
    H^ = {}
}
