package voidengine

// ============================================================================
// Baked impostors: the far LOD level of a heavy static model (scanned trees
// with hundreds of thousands of twig triangles, where vertex clustering
// erases the foliage). The model is rendered once, at load time, from
// `views` directions around its vertical axis into one RGBA atlas (albedo
// with alpha, sRGB, edge-dilated); the impostor is `views` vertical quads
// crossed through the model's axis, each showing its own view, as one more
// primitive at a new LOD level with an alpha-tested, double-sided material.
// It then draws, casts and receives through the ordinary PBR paths (instanced,
// shadows, fog, wind), so a forest of impostors costs a few quads per tree.
//
//   lods := r3d_model_build_lods(&model, cells)                  // optional
//   if gl3d_impostor_bake(&model, 3, 256, u8(lods + 1)) { lods += 1 }
//   gm := gl3d_model_upload(&model)
//
// The bake also writes each view's foliage normals (MRT, in the quad's
// frame) as the impostor's normal map (roadmap Phase 8a), so the cards light
// from the real crown shape; the quad normals face each view, leaning out
// from the axis a little so the crossed planes still read as one volume.
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:strings"
import gl "vendor:OpenGL"

// Crossed impostor quads for a model with bounds bmin..bmax (model space,
// y up): `views` vertical planes through the axis at k * 180 / views
// degrees, quad k mapped to atlas tile k of `views` tiles side by side.
r3d_impostor_quads :: proc(bmin, bmax: [3]f32, views: int, allocator := context.allocator) -> (verts: [dynamic]R3D_Skin_Vertex, indices: [dynamic]u32) {
    verts = make([dynamic]R3D_Skin_Vertex, allocator)
    indices = make([dynamic]u32, allocator)
    if views <= 0 { return }
    c := (bmin + bmax) * 0.5
    half := 0.5 * max(bmax.x - bmin.x, bmax.z - bmin.z)
    h := bmax.y - bmin.y
    for k in 0 ..< views {
        a := f32(k) * math.PI / f32(views)
        // the plane faces the bake camera of view k (looking along -dir)
        dir := [3]f32{math.sin(a), 0, math.cos(a)}
        right := [3]f32{dir.z, 0, -dir.x}
        u0 := f32(k) / f32(views)
        u1 := f32(k + 1) / f32(views)
        base := u32(len(verts))
        corners := [4][2]f32{{-1, 0}, {1, 0}, {1, 1}, {-1, 1}}
        for q in corners {
            v: R3D_Skin_Vertex
            v.pos = {c.x, bmin.y, c.z} + right * (q.x * half) + {0, q.y * h, 0}
            // round-crown normal: out from the axis, up toward the top
            out := right * q.x * 0.8 + dir * 0.6 + {0, (q.y - 0.35) * 1.2, 0}
            v.normal = linalg.normalize(out)
            v.uv = {q.x < 0 ? u0 : u1, 1 - q.y}
            v.tangent = {right.x, right.y, right.z, 1}
            v.weights = {1, 0, 0, 0}
            append(&verts, v)
        }
        append(&indices, base, base + 1, base + 2, base, base + 2, base + 3)
    }
    return
}

// Dilate colour into fully transparent texels (a few rings) so mip levels
// and bilinear filtering do not pull a dark fringe into the cut-out edge.
r3d_impostor_dilate :: proc(px: []u8, w, h: int, rings: int) {
    src := make([]u8, len(px), context.temp_allocator)
    for _ in 0 ..< rings {
        copy(src, px)
        for y in 0 ..< h {
            for x in 0 ..< w {
                o := (y * w + x) * 4
                if src[o + 3] != 0 { continue }
                acc: [3]int
                n := 0
                for d in ([4][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) {
                    nx, ny := x + d.x, y + d.y
                    if nx < 0 || ny < 0 || nx >= w || ny >= h { continue }
                    q := (ny * w + nx) * 4
                    // colour-only marker: alpha stays 0, rgb borrowed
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
IMPOSTOR_VERT :: `#version 330 core
layout(location = 0) in vec3 a_pos;
layout(location = 1) in vec3 a_normal;
layout(location = 2) in vec2 a_uv;
layout(location = 10) in vec4 a_color;
uniform mat4 u_mvp;
uniform vec2 u_uv_scale;
uniform mat3 u_nrm;   // model -> view frame (right, up, toward the camera)
out vec2 v_uv;
out vec4 v_color;
out vec3 v_n;
void main() {
    v_uv = a_uv * u_uv_scale;
    v_n = u_nrm * a_normal;
    v_color = a_color;
    gl_Position = u_mvp * vec4(a_pos, 1.0);
}
`

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
IMPOSTOR_FRAG :: `#version 330 core
in vec2 v_uv;
in vec4 v_color;
in vec3 v_n;
uniform sampler2D u_base_tex;
uniform vec4 u_base_color;
uniform float u_cutoff;
uniform int u_vertex_color;
layout(location = 0) out vec4 frag;
layout(location = 1) out vec4 frag_n; // tangent-space normal of the quad (x right, y up, z toward the camera)
void main() {
    vec4 b = u_base_color * texture(u_base_tex, v_uv);
    if (u_vertex_color == 1) b *= v_color;
    if (b.a < u_cutoff) discard;
    // stored as sRGB (the impostor material samples it as a colour texture)
    frag = vec4(pow(clamp(b.rgb, 0.0, 1.0), vec3(1.0 / 2.2)), 1.0);
    vec3 n = normalize(v_n);
    if (!gl_FrontFacing) n = -n;   // leaf cards: the side the camera sees
    if (n.z < 0.0) n = normalize(vec3(n.xy, 0.15)); // keep it facing the viewer
    frag_n = vec4(n * 0.5 + 0.5, 1.0);
}
`

// Model-space bounds of a model's full-detail static primitives in `pose`
// (what an impostor stands for); ok false when it has none.
r3d_impostor_bounds :: proc(m: ^R3D_Model, pose: ^R3D_Model_Pose) -> (bmin, bmax: [3]f32, ok: bool) {
    bmin = [3]f32{max(f32), max(f32), max(f32)}
    bmax = -bmin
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
    return bmin, bmax, bmin.x <= bmax.x
}

// The CPU half of the bake, shared by both backends: `raw` (albedo, alpha)
// and `nraw` (normals) are the W x H atlas as rendered, bottom row first.
// Appends the two images, the material and the crossed-quad primitive at LOD
// `lod` to the model.
r3d_impostor_append :: proc(m: ^R3D_Model, raw, nraw: []u8, W, H: int, bmin, bmax: [3]f32, views: int, lod: u8) {
    n := W * H * 4
    px := make([]u8, n)
    row := int(W) * 4
    for y in 0 ..< int(H) {
        // darken toward the bottom of the crown: the self-shadow a single
        // unlit bake does not see (top row 1.0, bottom 0.6)
        f := 0.6 + 0.4 * (1 - f32(y) / f32(H - 1))
        src := raw[(int(H) - 1 - y) * row:][:row]
        dst := px[y * row:][:row]
        for x := 0; x < row; x += 4 {
            dst[x] = u8(f32(src[x]) * f)
            dst[x + 1] = u8(f32(src[x + 1]) * f)
            dst[x + 2] = u8(f32(src[x + 2]) * f)
            dst[x + 3] = src[x + 3]
        }
    }
    r3d_impostor_dilate(px, int(W), int(H), 6)
    npx := make([]u8, n)
    for y in 0 ..< int(H) { copy(npx[y * row:][:row], nraw[(int(H) - 1 - y) * row:][:row]) }
    r3d_impostor_dilate(npx, int(W), int(H), 6)
    for i := 0; i < n; i += 4 { // the rest: flat (+z) so mips do not tilt the edges
        if npx[i + 3] == 0 && npx[i] == 0 && npx[i + 1] == 0 && npx[i + 2] == 0 { npx[i], npx[i + 1], npx[i + 2] = 128, 128, 255 }
    }

    img := len(m.images)
    append(&m.images, R3D_Image{name = strings.clone("impostor"), width = int(W), height = int(H), pixels = px})
    mat := r3d_default_material()
    mat.name = strings.clone("impostor")
    mat.base_color_tex = img
    append(&m.images, R3D_Image{name = strings.clone("impostor_normal"), width = int(W), height = int(H), pixels = npx})
    mat.normal_tex = img + 1 // the foliage's own normals per view (roadmap Phase 8a)
    mat.normal_scale = 1
    mat.alpha_mode = .Mask
    mat.alpha_cutoff = 0.5
    mat.double_sided = true
    mat.roughness = 0.9
    mat.wrap = 0.4
    mi := len(m.materials)
    append(&m.materials, mat)
    verts, idx := r3d_impostor_quads(bmin, bmax, views)
    // with baked normals the quads carry the flat view frame (the normal map
    // is expressed in it), leaning out slightly so the crown stays rounded
    for &v in verts {
        out := v.normal
        d := linalg.normalize([3]f32{-v.tangent.z, 0, v.tangent.x}) // right = (dir.z, 0, -dir.x) -> dir
        v.normal = linalg.normalize(d * 0.85 + out * 0.15)
    }
    q: R3D_Model_Prim
    q.name = strings.clone("impostor")
    q.node = -1
    q.skin = -1
    q.material = mi
    q.vertices = verts
    q.indices = idx
    q.bounds_min = bmin
    q.bounds_max = bmax
    q.lod = lod
    append(&m.prims, q)
}

// Render `m` (its LOD 0 static primitives in the rest pose) from `views`
// directions into a views*tile x tile atlas and append the impostor (image,
// material, crossed-quad primitive at LOD `lod`) to the model. Needs a GL
// context; call before gl3d_model_upload. The interior of the crown is
// darkened toward the bottom (self-shadowing the bake cannot see).
// textures: colour textures by image index, for a model whose pictures are
// uploaded elsewhere (a shared atlas); nil uses the model's own images.
gl3d_impostor_bake :: proc(m: ^R3D_Model, views: int, tile: int, lod: u8, textures: []u32 = nil) -> bool {
    if views <= 0 || tile <= 0 { return false }
    pose: R3D_Model_Pose
    r3d_model_pose_init(&pose, m)
    defer r3d_model_pose_destroy(&pose)
    bmin, bmax, has := r3d_impostor_bounds(m, &pose)
    if !has { return false }

    prog, ok := gl3d_build_program(IMPOSTOR_VERT, IMPOSTOR_FRAG)
    if !ok { return false }
    defer gl.DeleteProgram(prog)
    gm := gl3d_model_upload(m)
    defer gl3d_model_destroy(&gm)
    white: u32
    {
        wpx := [4]u8{255, 255, 255, 255}
        white = gl3d_upload_texture(wpx[:], 1, 1, false, false, true)
    }
    defer gl.DeleteTextures(1, &white)

    W, H := i32(views * tile), i32(tile)
    tex, ntex, depth, fbo: u32
    gl.GenTextures(1, &tex)
    gl.BindTexture(gl.TEXTURE_2D, tex)
    gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, W, H, 0, gl.RGBA, gl.UNSIGNED_BYTE, nil)
    gl.GenTextures(1, &ntex)
    gl.BindTexture(gl.TEXTURE_2D, ntex)
    gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, W, H, 0, gl.RGBA, gl.UNSIGNED_BYTE, nil)
    gl.GenRenderbuffers(1, &depth)
    gl.BindRenderbuffer(gl.RENDERBUFFER, depth)
    gl.RenderbufferStorage(gl.RENDERBUFFER, gl.DEPTH_COMPONENT24, W, H)
    gl.GenFramebuffers(1, &fbo)
    gl.BindFramebuffer(gl.FRAMEBUFFER, fbo)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT1, gl.TEXTURE_2D, ntex, 0)
    bufs := [2]u32{gl.COLOR_ATTACHMENT0, gl.COLOR_ATTACHMENT1}
    gl.DrawBuffers(2, &bufs[0])
    gl.FramebufferRenderbuffer(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.RENDERBUFFER, depth)
    defer {
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
        gl.DeleteFramebuffers(1, &fbo)
        gl.DeleteRenderbuffers(1, &depth)
        gl.DeleteTextures(1, &tex)
        gl.DeleteTextures(1, &ntex)
    }
    if gl.CheckFramebufferStatus(gl.FRAMEBUFFER) != gl.FRAMEBUFFER_COMPLETE { return false }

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
    loc_uvs := gl.GetUniformLocation(prog, "u_uv_scale")
    loc_bc := gl.GetUniformLocation(prog, "u_base_color")
    loc_cut := gl.GetUniformLocation(prog, "u_cutoff")
    loc_vc := gl.GetUniformLocation(prog, "u_vertex_color")
    loc_nrm := gl.GetUniformLocation(prog, "u_nrm")
    gl.Uniform1i(gl.GetUniformLocation(prog, "u_base_tex"), 0)
    gl.VertexAttrib4f(10, 1, 1, 1, 1)

    c := (bmin + bmax) * 0.5
    half := 0.5 * max(bmax.x - bmin.x, bmax.z - bmin.z)
    h := bmax.y - bmin.y
    reach := linalg.length(bmax - bmin) + 1
    def := r3d_default_material()
    for k in 0 ..< views {
        gl.Viewport(i32(k * tile), 0, i32(tile), i32(tile))
        a := f32(k) * math.PI / f32(views)
        dir := [3]f32{math.sin(a), 0, math.cos(a)}
        eye := c + dir * reach
        view := linalg.matrix4_look_at_f32(eye, c, {0, 1, 0})
        // ortho box matching the quad: x across the plane, y = full height
        proj := linalg.matrix_ortho3d_f32(-half, half, bmin.y - c.y, bmax.y - c.y, 0.01, reach * 2)
        vp := proj * view
        right := [3]f32{dir.z, 0, -dir.x}
        for pi in 0 ..< len(m.prims) {
            p := &m.prims[pi]
            if p.lod != 0 || p.skin >= 0 || gm.prims[pi].index_count == 0 { continue }
            mt := &def
            if p.material >= 0 && p.material < len(m.materials) { mt = &m.materials[p.material] }
            g := p.node >= 0 && p.node < len(pose.global) ? pose.global[p.node] : linalg.MATRIX4F32_IDENTITY
            mvp := vp * g
            gl.UniformMatrix4fv(loc_mvp, 1, false, &mvp[0][0])
            // model normal -> (right, up, dir) frame; rows of the frame times
            // the node's rotation (uniform scale assumed; renormalised in the shader)
            frame := linalg.Matrix3f32{
                right.x, right.y, right.z,
                0, 1, 0,
                dir.x, dir.y, dir.z,
            }
            nrm := frame * linalg.Matrix3f32(g)
            gl.UniformMatrix3fv(loc_nrm, 1, false, &nrm[0][0])
            gl.Uniform2f(loc_uvs, mt.uv_scale.x, mt.uv_scale.y)
            gl.Uniform4f(loc_bc, mt.base_color.x, mt.base_color.y, mt.base_color.z, 1)
            gl.Uniform1f(loc_cut, mt.alpha_mode == .Opaque ? -1 : max(mt.alpha_cutoff, 0.3))
            gl.Uniform1i(loc_vc, mt.vertex_color && gm.prims[pi].cbo != 0 ? 1 : 0)
            gl.ActiveTexture(gl.TEXTURE0)
            t := white
            if mt.base_color_tex >= 0 && mt.base_color_tex < len(gm.tex_srgb) && gm.tex_srgb[mt.base_color_tex] != 0 { t = gm.tex_srgb[mt.base_color_tex] }
            if mt.base_color_tex >= 0 && mt.base_color_tex < len(textures) && textures[mt.base_color_tex] != 0 { t = textures[mt.base_color_tex] }
            gl.BindTexture(gl.TEXTURE_2D, t)
            gl.BindVertexArray(gm.prims[pi].vao)
            gl.DrawElements(gl.TRIANGLES, gm.prims[pi].index_count, gl.UNSIGNED_INT, nil)
        }
    }
    gl.BindVertexArray(0)

    // read back (GL rows bottom-up -> R3D_Image top row first)
    n := int(W) * int(H) * 4
    raw := make([]u8, n, context.temp_allocator)
    gl.ReadBuffer(gl.COLOR_ATTACHMENT0)
    gl.ReadPixels(0, 0, W, H, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(raw))
    nraw := make([]u8, n, context.temp_allocator)
    gl.ReadBuffer(gl.COLOR_ATTACHMENT1)
    gl.ReadPixels(0, 0, W, H, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(nraw))
    gl.ReadBuffer(gl.COLOR_ATTACHMENT0)
    gl.Viewport(prev_vp[0], prev_vp[1], prev_vp[2], prev_vp[3])
    r3d_impostor_append(m, raw, nraw, int(W), int(H), bmin, bmax, views, lod)
    return true
}
