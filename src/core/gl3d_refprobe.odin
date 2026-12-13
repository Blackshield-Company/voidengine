package voidengine

// Local reflection probes on the GPU (r3d_refprobe.odin bakes them): each
// slot holds a prefiltered RGBA16F cube (rgb radiance, a = surface coverage)
// with GGX mips like the HDRI probe, sampled by env_light (gl3d_env.odin)
// inside the probe's box with a parallax-corrected direction and mixed over
// the sky reflection, the sky-visibility occlusion and the baked bounce:
//
//   p := r3d_refprobe_bake(&jobs, &mesh, &bake_env, &bounce, center, box_min, box_max)
//   gl3d_env_set_reflection_probe(r, &env, 0, &p, model)   // model: probe space -> world, rigid
//   gl3d_env_set_reflection_probe(r, &env, 0, nil)         // clear the slot
//
// Screen-space reflections still win where they find a hit.

import "core:fmt"
import "core:math/linalg"
import gl "vendor:OpenGL"

GL3D_ENV_REFPROBES :: 2
GL3D_ENV_REFPROBE_UNIT :: 19 // 19, 20
GL3D_REFPROBE_MIPS :: 5

GL3D_REFPROBE_PREFILTER_FRAG :: `#version 330 core
in vec2 v_uv;
uniform samplerCube u_src;
uniform int u_face;
uniform float u_rough;
uniform float u_src_size; // face size of the source level 0
out vec4 frag_color;
const float PI = 3.14159265;
vec3 face_dir(int f, vec2 uv) {
    float sc = uv.x * 2.0 - 1.0, tc = uv.y * 2.0 - 1.0;
    if (f == 0) return vec3(1.0, -tc, -sc);
    if (f == 1) return vec3(-1.0, -tc, sc);
    if (f == 2) return vec3(sc, 1.0, tc);
    if (f == 3) return vec3(sc, -1.0, -tc);
    if (f == 4) return vec3(sc, -tc, 1.0);
    return vec3(-sc, -tc, -1.0);
}
vec2 hammersley(uint i, uint n) {
    uint b = i;
    b = (b << 16u) | (b >> 16u);
    b = ((b & 0x55555555u) << 1u) | ((b & 0xAAAAAAAAu) >> 1u);
    b = ((b & 0x33333333u) << 2u) | ((b & 0xCCCCCCCCu) >> 2u);
    b = ((b & 0x0F0F0F0Fu) << 4u) | ((b & 0xF0F0F0F0u) >> 4u);
    b = ((b & 0x00FF00FFu) << 8u) | ((b & 0xFF00FF00u) >> 8u);
    return vec2(float(i) / float(n), float(b) * 2.3283064365386963e-10);
}
void main() {
    vec3 N = normalize(face_dir(u_face, v_uv));
    if (u_rough <= 0.0) { frag_color = textureLod(u_src, N, 0.0); return; }
    vec3 up = abs(N.y) < 0.999 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
    vec3 T = normalize(cross(up, N));
    vec3 B = cross(N, T);
    float a = u_rough * u_rough;
    float a2 = a * a;
    const uint COUNT = 128u;
    float texel_sa = 4.0 * PI / (6.0 * u_src_size * u_src_size);
    vec4 sum = vec4(0.0);
    float wsum = 0.0;
    for (uint i = 0u; i < COUNT; i++) {
        vec2 xi = hammersley(i, COUNT);
        float phi = 2.0 * PI * xi.x;
        float ct = sqrt((1.0 - xi.y) / (1.0 + (a2 - 1.0) * xi.y));
        float st = sqrt(1.0 - ct * ct);
        vec3 H = T * (st * cos(phi)) + B * (st * sin(phi)) + N * ct;
        vec3 L = 2.0 * dot(N, H) * H - N;
        float ndl = dot(N, L);
        if (ndl <= 0.0) continue;
        float d = (ct * ct * (a2 - 1.0) + 1.0);
        float D = a2 / (PI * d * d);
        float sample_sa = 1.0 / (float(COUNT) * D / 4.0 + 1e-5);
        float lod = max(0.5 * log2(sample_sa / texel_sa) + 1.0, 0.0);
        sum += textureLod(u_src, L, lod) * ndl; // alpha too: the coverage of the lobe
        wsum += ndl;
    }
    frag_color = sum / max(wsum, 1e-4);
}
`

// Upload probe p into slot (0 ..< GL3D_ENV_REFPROBES), placed in the world by
// `model` (probe space -> world, rigid). fade: metres outside the box over
// which the influence falls to 0; intensity scales the probe's radiance. nil
// clears the slot. Uploads the Env block on the next gl3d_env_update.
gl3d_env_set_reflection_probe :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, slot: int, p: ^R3D_Reflection_Probe, model := linalg.MATRIX4F32_IDENTITY, fade: f32 = 0.3, intensity: f32 = 1) -> bool {
    if slot < 0 || slot >= GL3D_ENV_REFPROBES { return false }
    u := &env.uniforms
    if p == nil || p.size <= 0 || len(p.data[0]) < p.size * p.size * 4 {
        if env.refp_tex[slot] != 0 { gl.DeleteTextures(1, &env.refp_tex[slot]); env.refp_tex[slot] = 0 }
        u.refp_min[slot] = {}
        return p == nil
    }
    prog, ok := gl3d_build_program(GL3D_POST_VERT, GL3D_REFPROBE_PREFILTER_FRAG)
    if !ok { report_eprintln("gl3d_refprobe: prefilter program failed"); return false }
    defer gl.DeleteProgram(prog)
    n := i32(p.size)
    cube_params :: proc(levels: i32) {
        gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR)
        gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
        gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_WRAP_R, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_BASE_LEVEL, 0)
        gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_MAX_LEVEL, levels - 1)
    }
    // source: the traced faces with a box-filtered mip chain (the prefilter's
    // pdf-based source level)
    src: u32
    gl.GenTextures(1, &src)
    defer gl.DeleteTextures(1, &src)
    gl.BindTexture(gl.TEXTURE_CUBE_MAP, src)
    for f in 0 ..< 6 {
        gl.TexImage2D(gl.TEXTURE_CUBE_MAP_POSITIVE_X + u32(f), 0, gl.RGBA16F, n, n, 0, gl.RGBA, gl.FLOAT, raw_data(p.data[f]))
    }
    src_levels := i32(1)
    for (n >> uint(src_levels)) > 0 { src_levels += 1 }
    cube_params(src_levels)
    gl.GenerateMipmap(gl.TEXTURE_CUBE_MAP)

    mips := i32(GL3D_REFPROBE_MIPS)
    for (n >> uint(mips - 1)) < 4 && mips > 1 { mips -= 1 }
    if env.refp_tex[slot] == 0 { gl.GenTextures(1, &env.refp_tex[slot]) }
    dst := env.refp_tex[slot]
    gl.BindTexture(gl.TEXTURE_CUBE_MAP, dst)
    for m in 0 ..< mips {
        s := n >> uint(m)
        for f in 0 ..< 6 {
            gl.TexImage2D(gl.TEXTURE_CUBE_MAP_POSITIVE_X + u32(f), m, gl.RGBA16F, s, s, 0, gl.RGBA, gl.FLOAT, nil)
        }
    }
    cube_params(mips)
    gl.Enable(gl.TEXTURE_CUBE_MAP_SEAMLESS)

    fbo: u32
    gl.GenFramebuffers(1, &fbo)
    defer gl.DeleteFramebuffers(1, &fbo)
    gl.BindFramebuffer(gl.FRAMEBUFFER, fbo)
    gl.Disable(gl.DEPTH_TEST)
    gl.Disable(gl.BLEND)
    gl.UseProgram(prog)
    gl.Uniform1i(gl.GetUniformLocation(prog, "u_src"), 0)
    gl.Uniform1f(gl.GetUniformLocation(prog, "u_src_size"), f32(n))
    loc_face := gl.GetUniformLocation(prog, "u_face")
    loc_rough := gl.GetUniformLocation(prog, "u_rough")
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_CUBE_MAP, src)
    for m in 0 ..< mips {
        s := n >> uint(m)
        gl.Viewport(0, 0, s, s)
        gl.Uniform1f(loc_rough, mips > 1 ? f32(m) / f32(mips - 1) : 0)
        for f in 0 ..< 6 {
            gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_CUBE_MAP_POSITIVE_X + u32(f), dst, m)
            gl.Uniform1i(loc_face, i32(f))
            gl3d_draw_fullscreen(r)
        }
    }
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    gl.BindTexture(gl.TEXTURE_CUBE_MAP, 0)
    gl.Viewport(0, 0, r.width, r.height)
    gl.Enable(gl.DEPTH_TEST)

    u.refp[slot] = linalg.matrix4_inverse(model)
    u.refp_min[slot] = {p.box_min.x, p.box_min.y, p.box_min.z, 1}
    u.refp_max[slot] = {p.box_max.x, p.box_max.y, p.box_max.z, fade}
    u.refp_c[slot] = {p.center.x, p.center.y, p.center.z, intensity}
    u.refp_p = {f32(mips - 1), 0, 0, 0}
    return true
}
