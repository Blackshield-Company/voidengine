package voidengine

// ============================================================================
// gl3d_octimp: hemi-octahedral impostors (rendering roadmap Phases 8c/8d).
// A static model is rendered at load time from grid x grid directions over
// the upper hemisphere (hemi-octahedral layout) into albedo (sRGB, alpha),
// normal (object-space normal, AO) and depth atlases. At draw time each
// instance is one camera-facing quad; the vertex stage finds the four frames
// around the view direction and projects the quad into each frame's virtual
// plane. The fragment stage uses the depth atlas for a parallax correction
// that reduces inter-frame branch ghosting, then lights with the outdoor
// model (sun,
// CSM, sky/IBL, fog). The tree reads correctly from any angle, including
// from above, where crossed quads fall apart.
//
//   imp, ok := gl3d_octimp_bake(&model, 8, 128)       // before or after upload
//   gl3d_octimp_draw(r, &imp, env, instance_matrices)   // in the opaque pass
//   gl3d_octimp_destroy(&imp)
//
// Shadows are not drawn here: keep a cheap caster (the crossed-quad LOD) in
// the shadow pass. Instances are assumed uniformly scaled.
// ============================================================================

import "core:math"
import "core:math/linalg"
import gl "vendor:OpenGL"

GL3D_Octimp :: struct {
    albedo, normal: u32,
    grid:     int,     // frames per side
    tile:     int,     // texels per frame side
    center:   [3]f32,  // model-space bounding sphere
    radius:   f32,
    // shared draw state (built on first draw)
    prog:     u32,
    vao, vbo: u32,
    cap:      int,
    loc_grid, loc_sphere: i32,
    // Phase 8d: R8 normalized orthographic depth and its parallax strength.
    // Zero keeps hand-built pre-depth impostors on the legacy direct-UV blend.
    depth:           u32,
    depth_scale:     f32,
    loc_depth_scale: i32,
    loc_texel:       i32,
    loc_depth_mode:  i32,
}

// Hemi-octahedral encoding of a unit direction with y >= 0 to [-1, 1]^2 and
// back (CPU mirrors of the shader functions).
r3d_hemioct_encode :: proc "contextless" (d: [3]f32) -> [2]f32 {
    s := abs(d.x) + abs(max(d.y, 0)) + abs(d.z)
    if s < 1e-8 { return {0, 0} }
    p := [2]f32{d.x / s, d.z / s}
    return {p.x + p.y, p.x - p.y}
}

r3d_hemioct_decode :: proc "contextless" (e: [2]f32) -> [3]f32 {
    p := [2]f32{e.x + e.y, e.x - e.y} * 0.5
    d := [3]f32{p.x, 1 - abs(p.x) - abs(p.y), p.y}
    return linalg.normalize(d)
}

// Direction of frame (i, j) of a grid x grid hemi-octahedral atlas.
r3d_octimp_frame_dir :: proc "contextless" (i, j, grid: int) -> [3]f32 {
    g := f32(max(grid - 1, 1))
    return r3d_hemioct_decode({f32(i) / g * 2 - 1, f32(j) / g * 2 - 1})
}

// Camera basis used for both the bake and the billboard: right and up of a
// camera looking along -dir with world up y (z when looking straight down).
r3d_octimp_basis :: proc "contextless" (dir: [3]f32) -> (right, up: [3]f32) {
    ref := abs(dir.y) > 0.999 ? [3]f32{0, 0, -1} : [3]f32{0, 1, 0}
    right = linalg.normalize(linalg.cross(ref, dir))
    up = linalg.cross(dir, right)
    return
}

// Project a billboard vertex into a bake frame's virtual plane. The returned
// xy is the view ray in that plane, used by r3d_octimp_parallax_uv. Distances
// are model-space metres; keeping the unnormalised pivot preserves the
// perspective ray-plane intersection even though the bake is orthographic.
r3d_octimp_frame_projection :: proc "contextless" (pivot_to_camera, vertex_to_camera, frame_dir: [3]f32, radius: f32) -> (uv, ray_xy: [2]f32) {
    dir := linalg.normalize(frame_dir)
    right, up := r3d_octimp_basis(dir)
    // The read-back atlas is bottom-up and runs left-to-right in the bake
    // camera's frame, opposite both billboard tangent axes.
    right = -right
    up = -up
    denom := linalg.dot(dir, vertex_to_camera)
    if abs(denom) < 1e-8 { denom = 1e-8 }
    t := linalg.dot(dir, pivot_to_camera) / denom
    offset := vertex_to_camera * t - pivot_to_camera
    inv_size := 1 / max(2 * radius, 1e-8)
    uv = {linalg.dot(right, offset) * inv_size + 0.5, linalg.dot(up, offset) * inv_size + 0.5}
    ray := -linalg.normalize(vertex_to_camera)
    ray_xy = {linalg.dot(right, ray), linalg.dot(up, ray)}
    return
}

// Single depth-aware parallax offset. Centre depth (0.5) is neutral; a near
// surface has depth < 0.5. This original helper retains its 0.002 margin;
// r3d_octimp_parallax_uv_tile is the exact half-texel shader mirror.
r3d_octimp_parallax_uv :: proc "contextless" (uv, ray_xy: [2]f32, depth, scale: f32) -> [2]f32 {
    return r3d_octimp_parallax_uv_tile(uv, ray_xy, depth, scale, 250)
}

// Half-texel-clamped variant used by the draw shader; tile is texels per frame.
r3d_octimp_parallax_uv_tile :: proc "contextless" (uv, ray_xy: [2]f32, depth, scale: f32, tile: int) -> [2]f32 {
    p := uv + ray_xy * (0.5 - depth) * scale
    margin := 0.5 / max(f32(tile), 1)
    return {min(max(p.x, margin), 1 - margin), min(max(p.y, margin), 1 - margin)}
}

// Dilate RGB into transparent texels without crossing frame-tile boundaries.
// Alpha stays the caller's coverage marker, as in r3d_impostor_dilate.
r3d_octimp_dilate_tiles :: proc(px: []u8, size, tile, rings: int) {
    if tile <= 0 || size <= 0 { return }
    src := make([]u8, len(px), context.temp_allocator)
    for _ in 0 ..< rings {
        copy(src, px)
        for y in 0 ..< size {
            for x in 0 ..< size {
                o := (y * size + x) * 4
                if src[o + 3] != 0 { continue }
                acc: [3]int
                n := 0
                for d in ([4][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) {
                    nx, ny := x + d.x, y + d.y
                    if nx < 0 || ny < 0 || nx >= size || ny >= size { continue }
                    if nx / tile != x / tile || ny / tile != y / tile { continue }
                    q := (ny * size + nx) * 4
                    if src[q + 3] == 0 && src[q] == 0 && src[q + 1] == 0 && src[q + 2] == 0 { continue }
                    acc += {int(src[q]), int(src[q + 1]), int(src[q + 2])}
                    n += 1
                }
                if n > 0 {
                    px[o], px[o + 1], px[o + 2] = u8(acc[0] / n), u8(acc[1] / n), u8(acc[2] / n)
                }
            }
        }
    }
}

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
OCTIMP_BAKE_VERT :: `#version 330 core
layout(location = 0) in vec3 a_pos;
layout(location = 1) in vec3 a_normal;
layout(location = 2) in vec2 a_uv;
layout(location = 10) in vec4 a_color;
uniform mat4 u_mvp;
uniform mat4 u_node;
uniform vec2 u_uv_scale;
out vec2 v_uv;
out vec4 v_color;
out vec3 v_n;
out float v_y;
void main() {
    v_uv = a_uv * u_uv_scale;
    v_color = a_color;
    v_n = mat3(u_node) * a_normal;
    v_y = (u_node * vec4(a_pos, 1.0)).y;
    gl_Position = u_mvp * vec4(a_pos, 1.0);
}
`

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
OCTIMP_BAKE_FRAG :: `#version 330 core
in vec2 v_uv;
in vec4 v_color;
in vec3 v_n;
in float v_y;
uniform sampler2D u_base_tex;
uniform vec4 u_base_color;
uniform float u_cutoff;
uniform int u_vertex_color;
uniform vec3 u_view_dir;  // object space, toward the bake camera
uniform vec2 u_y_range;   // model min / max y (crown AO)
layout(location = 0) out vec4 frag;
layout(location = 1) out vec4 frag_n;
layout(location = 2) out vec4 frag_d;
void main() {
    vec4 b = u_base_color * texture(u_base_tex, v_uv);
    if (u_vertex_color == 1) b *= v_color;
    if (b.a < u_cutoff) discard;
    frag = vec4(pow(clamp(b.rgb, 0.0, 1.0), vec3(1.0 / 2.2)), 1.0);
    vec3 n = normalize(v_n);
    if (!gl_FrontFacing) n = -n;
    if (dot(n, u_view_dir) < 0.0) n = normalize(n - u_view_dir * dot(n, u_view_dir) * 1.2); // face the viewer
    // the self-shadow a single unlit bake does not see: darker low in the crown
    float ao = mix(0.55, 1.0, clamp((v_y - u_y_range.x) / max(u_y_range.y - u_y_range.x, 1e-3), 0.0, 1.0));
    frag_n = vec4(n * 0.5 + 0.5, ao);
    // Orthographic NDC depth is linear: 0.5 is the bounding-sphere centre.
    frag_d = vec4(vec3(gl_FragCoord.z), 1.0);
}
`

// The CPU half of the bake, shared by both backends. px (albedo, coverage in
// alpha), npx (normal, AO) and dpx (depth) are the S x S targets as rendered,
// bottom row first. Dilates px in place and returns the normal atlas (RGBA)
// and the depth atlas (one byte a texel), both from the temp allocator.
r3d_octimp_atlases :: proc(px, npx, dpx: []u8, S, tile: int) -> (cov: []u8, depth_px: []u8) {
    n := S * S * 4
    // coverage lives in the albedo alpha; the normal target's alpha is AO,
    // so dilate the normals by the albedo coverage
    cov = make([]u8, n, context.temp_allocator)
    covd := make([]u8, n, context.temp_allocator)
    copy(cov, npx)
    copy(covd, dpx)
    for k := 0; k < n; k += 4 {
        cov[k + 3] = px[k + 3]
        covd[k + 3] = px[k + 3]
    }
    r3d_impostor_dilate(px, S, S, 4)
    r3d_impostor_dilate(cov, S, S, 4)
    r3d_octimp_dilate_tiles(covd, S, tile, 4)
    depth_px = make([]u8, S * S, context.temp_allocator)
    for k := 0; k < n; k += 4 {
        if px[k + 3] == 0 && cov[k] == 0 && cov[k + 1] == 0 && cov[k + 2] == 0 { cov[k], cov[k + 1], cov[k + 2] = 128, 255, 128 }
        cov[k + 3] = px[k + 3] != 0 ? npx[k + 3] : 200
        d := covd[k]
        // Empty space must not acquire a full parallax shift before the
        // alpha test; dilated silhouette texels retain their borrowed depth.
        if px[k + 3] == 0 && covd[k] == 0 && covd[k + 1] == 0 && covd[k + 2] == 0 { d = 128 }
        depth_px[k / 4] = d
    }
    return
}

// Bake the hemi-octahedral atlases of m's LOD 0 static primitives (rest
// pose). Needs a GL context.
gl3d_octimp_bake :: proc(m: ^R3D_Model, grid := 8, tile := 128) -> (imp: GL3D_Octimp, ok: bool) {
    if grid < 2 || tile <= 0 { return }
    pose: R3D_Model_Pose
    r3d_model_pose_init(&pose, m)
    defer r3d_model_pose_destroy(&pose)
    bmin := [3]f32{max(f32), max(f32), max(f32)}
    bmax := -bmin
    for &p in m.prims {
        if p.lod != 0 || p.skin >= 0 { continue }
        g := p.node >= 0 && p.node < len(pose.global) ? pose.global[p.node] : linalg.MATRIX4F32_IDENTITY
        for c in 0 ..< 8 {
            q := [3]f32{c & 1 != 0 ? p.bounds_max.x : p.bounds_min.x, c & 2 != 0 ? p.bounds_max.y : p.bounds_min.y, c & 4 != 0 ? p.bounds_max.z : p.bounds_min.z}
            w := r3d_mat4_transform_point(g, q)
            bmin = linalg.min(bmin, w)
            bmax = linalg.max(bmax, w)
        }
    }
    if bmin.x > bmax.x { return }
    imp.grid, imp.tile = grid, tile
    imp.center = (bmin + bmax) * 0.5
    imp.radius = linalg.length(bmax - bmin) * 0.5
    imp.depth_scale = 1

    prog, pok := gl3d_build_program(OCTIMP_BAKE_VERT, OCTIMP_BAKE_FRAG)
    if !pok { return }
    defer gl.DeleteProgram(prog)
    gm := gl3d_model_upload(m)
    defer gl3d_model_destroy(&gm)
    white: u32
    {
        wpx := [4]u8{255, 255, 255, 255}
        white = gl3d_upload_texture(wpx[:], 1, 1, false, false, true)
    }
    defer gl.DeleteTextures(1, &white)

    S := i32(grid * tile)
    mk :: proc(S: i32, srgb: bool) -> u32 {
        t: u32
        gl.GenTextures(1, &t)
        gl.BindTexture(gl.TEXTURE_2D, t)
        gl.TexImage2D(gl.TEXTURE_2D, 0, srgb ? gl.SRGB8_ALPHA8 : gl.RGBA8, S, S, 0, gl.RGBA, gl.UNSIGNED_BYTE, nil)
        return t
    }
    // Albedo/normal become mipmapped RGBA8 atlases; depth becomes a mipless R8 atlas.
    ct, nt, dt := mk(S, false), mk(S, false), mk(S, false)
    depth, fbo: u32
    gl.GenRenderbuffers(1, &depth)
    gl.BindRenderbuffer(gl.RENDERBUFFER, depth)
    gl.RenderbufferStorage(gl.RENDERBUFFER, gl.DEPTH_COMPONENT24, S, S)
    gl.GenFramebuffers(1, &fbo)
    gl.BindFramebuffer(gl.FRAMEBUFFER, fbo)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, ct, 0)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT1, gl.TEXTURE_2D, nt, 0)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT2, gl.TEXTURE_2D, dt, 0)
    gl.FramebufferRenderbuffer(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.RENDERBUFFER, depth)
    bufs := [3]u32{gl.COLOR_ATTACHMENT0, gl.COLOR_ATTACHMENT1, gl.COLOR_ATTACHMENT2}
    gl.DrawBuffers(3, &bufs[0])
    defer {
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
        gl.DeleteFramebuffers(1, &fbo)
        gl.DeleteRenderbuffers(1, &depth)
        gl.DeleteTextures(1, &ct)
        gl.DeleteTextures(1, &nt)
        gl.DeleteTextures(1, &dt)
    }
    if gl.CheckFramebufferStatus(gl.FRAMEBUFFER) != gl.FRAMEBUFFER_COMPLETE { return }

    prev_vp: [4]i32
    gl.GetIntegerv(gl.VIEWPORT, &prev_vp[0])
    gl.ClearColor(0, 0, 0, 0)
    gl.Clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT)
    gl.Enable(gl.DEPTH_TEST)
    gl.DepthMask(true)
    gl.Disable(gl.BLEND)
    gl.Disable(gl.CULL_FACE)
    gl.UseProgram(prog)
    loc_mvp := gl.GetUniformLocation(prog, "u_mvp")
    loc_node := gl.GetUniformLocation(prog, "u_node")
    loc_uvs := gl.GetUniformLocation(prog, "u_uv_scale")
    loc_bc := gl.GetUniformLocation(prog, "u_base_color")
    loc_cut := gl.GetUniformLocation(prog, "u_cutoff")
    loc_vc := gl.GetUniformLocation(prog, "u_vertex_color")
    loc_vd := gl.GetUniformLocation(prog, "u_view_dir")
    gl.Uniform2f(gl.GetUniformLocation(prog, "u_y_range"), bmin.y, bmax.y)
    gl.Uniform1i(gl.GetUniformLocation(prog, "u_base_tex"), 0)
    gl.VertexAttrib4f(10, 1, 1, 1, 1)
    R := imp.radius
    c := imp.center
    def := r3d_default_material()
    for j in 0 ..< grid {
        for i in 0 ..< grid {
            gl.Viewport(i32(i * tile), i32(j * tile), i32(tile), i32(tile))
            dir := r3d_octimp_frame_dir(i, j, grid)
            _, up := r3d_octimp_basis(dir)
            eye := c + dir * (R * 2 + 1)
            view := linalg.matrix4_look_at_f32(eye, c, up)
            proj := linalg.matrix_ortho3d_f32(-R, R, -R, R, 0.01, R * 4 + 2)
            vp := proj * view
            gl.Uniform3f(loc_vd, dir.x, dir.y, dir.z)
            for pi in 0 ..< len(m.prims) {
                p := &m.prims[pi]
                if p.lod != 0 || p.skin >= 0 || gm.prims[pi].index_count == 0 { continue }
                mt := &def
                if p.material >= 0 && p.material < len(m.materials) { mt = &m.materials[p.material] }
                g := p.node >= 0 && p.node < len(pose.global) ? pose.global[p.node] : linalg.MATRIX4F32_IDENTITY
                mvp := vp * g
                gl.UniformMatrix4fv(loc_mvp, 1, false, &mvp[0][0])
                gl.UniformMatrix4fv(loc_node, 1, false, &g[0][0])
                gl.Uniform2f(loc_uvs, mt.uv_scale.x, mt.uv_scale.y)
                gl.Uniform4f(loc_bc, mt.base_color.x, mt.base_color.y, mt.base_color.z, 1)
                gl.Uniform1f(loc_cut, mt.alpha_mode == .Opaque ? -1 : max(mt.alpha_cutoff, 0.3))
                gl.Uniform1i(loc_vc, mt.vertex_color && gm.prims[pi].cbo != 0 ? 1 : 0)
                gl.ActiveTexture(gl.TEXTURE0)
                t := white
                if mt.base_color_tex >= 0 && mt.base_color_tex < len(gm.tex_srgb) && gm.tex_srgb[mt.base_color_tex] != 0 { t = gm.tex_srgb[mt.base_color_tex] }
                gl.BindTexture(gl.TEXTURE_2D, t)
                gl.BindVertexArray(gm.prims[pi].vao)
                gl.DrawElements(gl.TRIANGLES, gm.prims[pi].index_count, gl.UNSIGNED_INT, nil)
            }
        }
    }
    gl.BindVertexArray(0)
    n := int(S) * int(S) * 4
    px := make([]u8, n, context.temp_allocator)
    npx := make([]u8, n, context.temp_allocator)
    dpx := make([]u8, n, context.temp_allocator)
    gl.ReadBuffer(gl.COLOR_ATTACHMENT0)
    gl.ReadPixels(0, 0, S, S, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(px))
    gl.ReadBuffer(gl.COLOR_ATTACHMENT1)
    gl.ReadPixels(0, 0, S, S, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(npx))
    gl.ReadBuffer(gl.COLOR_ATTACHMENT2)
    gl.ReadPixels(0, 0, S, S, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(dpx))
    gl.ReadBuffer(gl.COLOR_ATTACHMENT0)
    gl.Viewport(prev_vp[0], prev_vp[1], prev_vp[2], prev_vp[3])
    cov, depth_px := r3d_octimp_atlases(px, npx, dpx, int(S), tile)
    // rows stay bottom-up: frame (i, j) sits at texel (i * tile, j * tile) from the bottom
    imp.albedo = gl3d_upload_texture(px, S, S, true, false, true)
    imp.normal = gl3d_upload_texture(cov, S, S, true, false, false)
    gl.GenTextures(1, &imp.depth)
    gl.BindTexture(gl.TEXTURE_2D, imp.depth)
    previous_unpack: i32
    gl.GetIntegerv(gl.UNPACK_ALIGNMENT, &previous_unpack)
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
    gl.TexImage2D(gl.TEXTURE_2D, 0, gl.R8, S, S, 0, gl.RED, gl.UNSIGNED_BYTE, raw_data(depth_px))
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, previous_unpack)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    // keep frames from bleeding into each other through the mip chain
    for t in ([]u32{imp.albedo, imp.normal}) {
        gl.BindTexture(gl.TEXTURE_2D, t)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAX_LEVEL, i32(math.log2(f32(tile))) - 3)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    }
    gl.BindTexture(gl.TEXTURE_2D, 0)
    ok = imp.albedo != 0 && imp.normal != 0 && imp.depth != 0
    return
}

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
OCTIMP_VERT :: "#version 330 core\n" + GL3D_PBR_FRAME_BLOCK + `
layout(location = 6) in mat4 a_inst;
uniform vec2 u_grid;     // frames per side, 1 / frames per side
uniform vec4 u_sphere;   // model-space centre, radius
out vec2 v_uv;           // legacy direct billboard uv when no depth atlas exists
out vec3 v_world;
flat out vec4 v_frames;  // two frame ids (i0, j0) and (i1, j1) of the 2x2 block
out vec2 v_w;            // bilinear weights inside the block
out vec4 v_proj[4];      // virtual-plane uv and view ray xy per frame
flat out vec3 v_m0;
flat out vec3 v_m1;
flat out vec3 v_m2;
flat out float v_r;
vec2 hemioct(vec3 d) {
    d.y = max(d.y, 0.0);
    vec2 p = d.xz / (abs(d.x) + d.y + abs(d.z));
    return vec2(p.x + p.y, p.x - p.y);
}
vec3 hemioct_decode(vec2 e) {
    vec2 p = vec2(e.x + e.y, e.x - e.y) * 0.5;
    return normalize(vec3(p.x, 1.0 - abs(p.x) - abs(p.y), p.y));
}
vec4 frame_projection(vec3 pivot, vec3 vertex, vec3 dir, float radius) {
    vec3 ref = abs(dir.y) > 0.999 ? vec3(0.0, 0.0, -1.0) : vec3(0.0, 1.0, 0.0);
    vec3 right = normalize(cross(dir, ref)); // atlas tangents oppose the billboard
    vec3 up = cross(dir, right);
    float denom = dot(dir, vertex);
    if (abs(denom) < 1e-8) denom = 1e-8;
    vec3 offset = vertex * (dot(dir, pivot) / denom) - pivot;
    vec2 uv = vec2(dot(right, offset), dot(up, offset)) / (2.0 * radius) + 0.5;
    vec3 ray = -normalize(vertex);
    return vec4(uv, dot(right, ray), dot(up, ray));
}
void main() {
    vec2 corner = vec2(gl_VertexID & 1, gl_VertexID >> 1); // triangle strip 0..3
    v_uv = corner;
    mat3 m3 = mat3(a_inst);
    float s = length(m3[0]);
    mat3 rot = m3 / s;
    vec3 C = (a_inst * vec4(u_sphere.xyz, 1.0)).xyz;
    float R = u_sphere.w * s;
    vec3 pivot = transpose(rot) * (u_camera_pos.xyz - C) / s;
    vec3 Vo = normalize(pivot);
    vec3 dir = normalize(vec3(Vo.x, max(Vo.y, 0.0), Vo.z));
    vec2 g = (hemioct(dir) * 0.5 + 0.5) * (u_grid.x - 1.0);
    vec2 g0 = clamp(floor(g), vec2(0.0), vec2(u_grid.x - 2.0));
    v_frames = vec4(g0, g0 + 1.0);
    v_w = clamp(g - g0, 0.0, 1.0);
    // Billboard facing the camera in the frame basis (world up, object yaw).
    vec3 ref = abs(dir.y) > 0.999 ? vec3(0.0, 0.0, -1.0) : vec3(0.0, 1.0, 0.0);
    vec3 right = normalize(cross(ref, dir));
    vec3 up = cross(dir, right);
    vec2 q = corner * 2.0 - 1.0;
    vec3 projected = (right * q.x + up * q.y) * u_sphere.w;
    vec3 vertex = pivot - projected;
    vec2 f[4] = vec2[4](v_frames.xy, vec2(v_frames.z, v_frames.y), vec2(v_frames.x, v_frames.w), v_frames.zw);
    for (int k = 0; k < 4; k++) {
        vec2 e = f[k] / max(u_grid.x - 1.0, 1.0) * 2.0 - 1.0;
        v_proj[k] = frame_projection(pivot, vertex, hemioct_decode(e), u_sphere.w);
    }
    vec3 world = C + rot * projected * s;
    v_world = world;
    v_m0 = rot[0]; v_m1 = rot[1]; v_m2 = rot[2];
    v_r = R;
    gl_Position = u_view_proj * vec4(world, 1.0);
}
`

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
OCTIMP_FRAG :: "#version 330 core\n" + GL3D_PBR_FRAME_BLOCK + GL3D_ENV_BLOCK + GL3D_ENV_FUNCS + `
in vec2 v_uv;
in vec3 v_world;
flat in vec4 v_frames;
in vec2 v_w;
in vec4 v_proj[4];
flat in vec3 v_m0;
flat in vec3 v_m1;
flat in vec3 v_m2;
flat in float v_r;
uniform sampler2D u_albedo;
uniform sampler2D u_normal;
uniform sampler2D u_depth;
uniform vec2 u_grid;
uniform float u_texel;
uniform float u_depth_scale;
uniform int u_depth_mode;  // 0 legacy uv, 1 virtual plane, 2 virtual plane + depth
out vec4 frag_color;
void main() {
    // Reproject and depth-shift only when the atlas exists; a single offset
    // reduces inter-frame ghosting without claiming a ray-traced surface.
    vec2 f[4] = vec2[4](v_frames.xy, vec2(v_frames.z, v_frames.y), vec2(v_frames.x, v_frames.w), v_frames.zw);
    float w[4] = float[4]((1.0 - v_w.x) * (1.0 - v_w.y), v_w.x * (1.0 - v_w.y), (1.0 - v_w.x) * v_w.y, v_w.x * v_w.y);
    vec4 a = vec4(0.0);
    vec4 n = vec4(0.0);
    for (int k = 0; k < 4; k++) {
        if (w[k] < 0.01) continue;
        vec2 uv = clamp(v_uv, 0.002, 0.998);
        if (u_depth_mode > 0) {
            vec2 margin = vec2(0.5 * u_texel);
            uv = clamp(v_proj[k].xy, margin, vec2(1.0) - margin);
            if (u_depth_mode > 1) {
                float depth = textureLod(u_depth, (f[k] + uv) * u_grid.y, 0.0).r;
                uv = clamp(uv + v_proj[k].zw * (0.5 - depth) * u_depth_scale, margin, vec2(1.0) - margin);
            }
        }
        vec2 t = (f[k] + uv) * u_grid.y;
        a += texture(u_albedo, t) * w[k];
        n += texture(u_normal, t) * w[k];
    }
    if (a.a < 0.5) discard;
    vec3 albedo = a.rgb;
    vec3 No = normalize(n.xyz * 2.0 - 1.0);
    vec3 N = normalize(mat3(v_m0, v_m1, v_m2) * No);
    vec3 V = normalize(u_camera_pos.xyz - v_world);
    // light at the crown's near surface, not the billboard plane through its centre
    vec3 P = v_world + V * v_r * 0.35;
    vec3 lit = env_light(N, N, V, albedo, 0.0, 0.9, n.a, P);
    if (any(isnan(lit)) || any(isinf(lit))) lit = vec3(0.0);
    frag_color = vec4(max(lit, vec3(0.0)), 1.0);
}
`

// Draw instances of an impostor (model matrices of the original model).
gl3d_octimp_draw :: proc(r: ^GL3D_Renderer, imp: ^GL3D_Octimp, env: ^GL3D_Env, instances: []linalg.Matrix4f32) {
    if len(instances) == 0 || imp.albedo == 0 { return }
    gl3d_flush(r)
    if imp.prog == 0 {
        ok: bool
        imp.prog, ok = gl3d_build_program(OCTIMP_VERT, OCTIMP_FRAG)
        if !ok { imp.albedo = 0; return }
        fi := gl.GetUniformBlockIndex(imp.prog, "Frame")
        if fi != gl.INVALID_INDEX { gl.UniformBlockBinding(imp.prog, fi, 0) }
        gl3d_env_bind_program(imp.prog)
        gl.UseProgram(imp.prog)
        gl.Uniform1i(gl.GetUniformLocation(imp.prog, "u_albedo"), 0)
        gl.Uniform1i(gl.GetUniformLocation(imp.prog, "u_normal"), 1)
        gl.Uniform1i(gl.GetUniformLocation(imp.prog, "u_depth"), 2)
        imp.loc_grid = gl.GetUniformLocation(imp.prog, "u_grid")
        imp.loc_sphere = gl.GetUniformLocation(imp.prog, "u_sphere")
        imp.loc_depth_scale = gl.GetUniformLocation(imp.prog, "u_depth_scale")
        imp.loc_texel = gl.GetUniformLocation(imp.prog, "u_texel")
        imp.loc_depth_mode = gl.GetUniformLocation(imp.prog, "u_depth_mode")
        gl.GenVertexArrays(1, &imp.vao)
        gl.GenBuffers(1, &imp.vbo)
        gl.BindVertexArray(imp.vao)
        gl.BindBuffer(gl.ARRAY_BUFFER, imp.vbo)
        for c in 0 ..< 4 {
            loc := u32(6 + c)
            gl.EnableVertexAttribArray(loc)
            gl.VertexAttribPointer(loc, 4, gl.FLOAT, false, size_of(linalg.Matrix4f32), uintptr(c * 16))
            gl.VertexAttribDivisor(loc, 1)
        }
        gl.BindVertexArray(0)
    }
    gl.UseProgram(imp.prog)
    aspect := gl3d_aspect(r)
    uniforms := r3d_make_frame_uniforms(&r.camera, aspect, false, r.ambient, r.lights[:], &r.sun, &r.atmosphere)
    gl.BindBuffer(gl.UNIFORM_BUFFER, r.ubo)
    gl.BufferSubData(gl.UNIFORM_BUFFER, 0, size_of(R3D_Frame_Uniforms), &uniforms)
    gl.BindBufferBase(gl.UNIFORM_BUFFER, 0, r.ubo)
    if env != nil { gl3d_env_bind(env) }
    gl.Uniform2f(imp.loc_grid, f32(imp.grid), 1 / f32(imp.grid))
    gl.Uniform4f(imp.loc_sphere, imp.center.x, imp.center.y, imp.center.z, imp.radius)
    gl.Uniform1f(imp.loc_texel, 1 / f32(max(imp.tile, 1)))
    depth_mode := imp.depth == 0 ? 0 : (imp.depth_scale != 0 ? 2 : 1)
    depth_scale := imp.depth != 0 ? imp.depth_scale : 0
    gl.Uniform1i(imp.loc_depth_mode, i32(depth_mode))
    gl.Uniform1f(imp.loc_depth_scale, depth_scale)
    gl.BindBuffer(gl.ARRAY_BUFFER, imp.vbo)
    bytes := len(instances) * size_of(linalg.Matrix4f32)
    if len(instances) > imp.cap {
        imp.cap = max(len(instances), 64)
        gl.BufferData(gl.ARRAY_BUFFER, imp.cap * size_of(linalg.Matrix4f32), nil, gl.STREAM_DRAW)
    } else {
        gl.BufferData(gl.ARRAY_BUFFER, imp.cap * size_of(linalg.Matrix4f32), nil, gl.STREAM_DRAW) // orphan
    }
    gl.BufferSubData(gl.ARRAY_BUFFER, 0, bytes, raw_data(instances))
    gl.BindBuffer(gl.ARRAY_BUFFER, 0)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, imp.albedo)
    gl.ActiveTexture(gl.TEXTURE1)
    gl.BindTexture(gl.TEXTURE_2D, imp.normal)
    gl.ActiveTexture(gl.TEXTURE2)
    gl.BindTexture(gl.TEXTURE_2D, imp.depth)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.Enable(gl.DEPTH_TEST)
    gl.DepthMask(true)
    gl.Disable(gl.CULL_FACE)
    gl.Disable(gl.BLEND)
    gl.BindVertexArray(imp.vao)
    gl.DrawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, i32(len(instances)))
    gl.BindVertexArray(0)
}

gl3d_octimp_destroy :: proc(imp: ^GL3D_Octimp) {
    if imp.albedo != 0 { gl.DeleteTextures(1, &imp.albedo) }
    if imp.normal != 0 { gl.DeleteTextures(1, &imp.normal) }
    if imp.depth != 0 { gl.DeleteTextures(1, &imp.depth) }
    if imp.prog != 0 { gl.DeleteProgram(imp.prog) }
    if imp.vao != 0 { gl.DeleteVertexArrays(1, &imp.vao) }
    if imp.vbo != 0 { gl.DeleteBuffers(1, &imp.vbo) }
    imp^ = {}
}
