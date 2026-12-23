package voidengine

// ============================================================================
// gl3d_ibl: image-based lighting from an HDRI for the outdoor environment
// (rendering roadmap Phase 1).
//
// gl3d_env_load_hdri(env, path, sun_direction) loads a Radiance .hdr
// equirect, clamps the sun disc (the analytic sun already lights the scene),
// yaws the image so its sun sits at the look's sun azimuth, projects SH9
// irradiance on the CPU and prefilters a GGX specular cube (128^2, 6 mips,
// importance-sampled in a fragment shader at load). env_light (gl3d_env.odin)
// then blends the HDRI's diffuse and specular with the analytic sky probe by
// R3D_Env_Settings.ibl_blend, scaled so its upward irradiance matches the
// look's sky ambient: the look keeps the level, the HDRI brings direction,
// colour variation, the ground bounce and real reflections. The visible sky
// stays analytic.
// ============================================================================

import "core:fmt"
import "core:math"
import gl "vendor:OpenGL"

GL3D_ENV_IBL_UNIT :: 10
GL3D_IBL_CUBE :: 128
GL3D_IBL_MIPS :: 6

GL3D_Ibl :: struct {
    ok:        bool,
    cube:      u32,
    sh:        R3D_SH9,
    rot:       f32, // yaw, world -> image
    sun_img:   [3]f32,
    clamp_lum: f32,
}

GL3D_IBL_PREFILTER_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_equirect;
uniform int u_face;
uniform float u_rough;
uniform float u_rot;
uniform vec2 u_src_size;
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
vec3 rot_y(vec3 d, float a) { float c = cos(a), s = sin(a); return vec3(d.x * c - d.z * s, d.y, d.x * s + d.z * c); }
vec2 eq_uv(vec3 d) { return vec2(0.5 + atan(d.x, -d.z) / (2.0 * PI), acos(clamp(d.y, -1.0, 1.0)) / PI); }
vec3 eq(vec3 d, float lod) { return textureLod(u_equirect, eq_uv(rot_y(d, u_rot)), lod).rgb; }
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
    if (u_rough <= 0.0) { frag_color = vec4(eq(N, 0.0), 1.0); return; }
    vec3 up = abs(N.y) < 0.999 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
    vec3 T = normalize(cross(up, N));
    vec3 B = cross(N, T);
    float a = u_rough * u_rough;
    float a2 = a * a;
    const uint COUNT = 96u;
    float texel_sa = 4.0 * PI / (u_src_size.x * u_src_size.y);
    vec3 sum = vec3(0.0);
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
        // pdf-based source mip (Karis 2013 / GPU Gems 3 ch. 20)
        float d = (ct * ct * (a2 - 1.0) + 1.0);
        float D = a2 / (PI * d * d);
        float pdf = D / 4.0; // N = V: D * ndh / (4 vdh) = D / 4
        float sample_sa = 1.0 / (float(COUNT) * pdf + 1e-5);
        float lod = max(0.5 * log2(sample_sa / texel_sa) + 1.0, 0.0);
        sum += eq(L, lod) * ndl;
        wsum += ndl;
    }
    frag_color = vec4(sum / max(wsum, 1e-4), 1.0);
}
`

// Loads an HDRI into env.ibl (see the file comment). sun_direction is the
// direction sunlight travels (R3D_Look.sun_direction). Returns false and
// leaves the analytic sky as the only probe when the file is missing or bad.
gl3d_env_load_hdri :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, path: string, sun_direction: [3]f32) -> bool {
    img, ok := r3d_hdr_load(path)
    if !ok { return false }
    defer r3d_hdr_destroy(&img)
    return gl3d_env_set_hdri(r, env, &img, sun_direction)
}

// The same from an image already in memory. The image's sun disc is clamped
// in place.
gl3d_env_set_hdri :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, img: ^R3D_Hdr_Image, sun_direction: [3]f32) -> bool {
    gl3d_env_free_hdri(env)
    if img.width <= 0 || img.height <= 0 || len(img.pixels) < img.width * img.height * 3 { return false }
    // yaw so the image's sun lands at the look's sun azimuth
    to_sun := -sun_direction
    sun_img := r3d_hdr_sun_dir(img)
    rot := math.atan2(sun_img.z, sun_img.x) - math.atan2(to_sun.z, to_sun.x)
    lim := r3d_hdr_clamp_hotspots(img, 24)
    ibl := &env.ibl
    ibl.sh = r3d_sh9_from_equirect(img, rot, 4)
    ibl.rot = rot
    ibl.sun_img = sun_img
    ibl.clamp_lum = lim

    prog, pok := gl3d_build_program(GL3D_POST_VERT, GL3D_IBL_PREFILTER_FRAG)
    if !pok { report_eprintln("gl3d_ibl: prefilter program failed"); return false }
    defer gl.DeleteProgram(prog)
    src: u32
    gl.GenTextures(1, &src)
    defer gl.DeleteTextures(1, &src)
    gl.BindTexture(gl.TEXTURE_2D, src)
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 4)
    gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGB16F, i32(img.width), i32(img.height), 0, gl.RGB, gl.FLOAT, raw_data(img.pixels))
    gl.GenerateMipmap(gl.TEXTURE_2D)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.REPEAT)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)

    gl.GenTextures(1, &ibl.cube)
    gl.BindTexture(gl.TEXTURE_CUBE_MAP, ibl.cube)
    for m in 0 ..< GL3D_IBL_MIPS {
        s := i32(GL3D_IBL_CUBE >> uint(m))
        for f in 0 ..< 6 {
            gl.TexImage2D(gl.TEXTURE_CUBE_MAP_POSITIVE_X + u32(f), i32(m), gl.RGB16F, s, s, 0, gl.RGB, gl.FLOAT, nil)
        }
    }
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR)
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_WRAP_R, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_BASE_LEVEL, 0)
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_MAX_LEVEL, GL3D_IBL_MIPS - 1)
    gl.Enable(gl.TEXTURE_CUBE_MAP_SEAMLESS)

    fbo: u32
    gl.GenFramebuffers(1, &fbo)
    defer gl.DeleteFramebuffers(1, &fbo)
    gl.BindFramebuffer(gl.FRAMEBUFFER, fbo)
    gl.Disable(gl.DEPTH_TEST)
    gl.Disable(gl.BLEND)
    gl.UseProgram(prog)
    gl.Uniform1i(gl.GetUniformLocation(prog, "u_equirect"), 0)
    gl.Uniform1f(gl.GetUniformLocation(prog, "u_rot"), rot)
    gl.Uniform2f(gl.GetUniformLocation(prog, "u_src_size"), f32(img.width), f32(img.height))
    loc_face := gl.GetUniformLocation(prog, "u_face")
    loc_rough := gl.GetUniformLocation(prog, "u_rough")
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, src)
    for m in 0 ..< GL3D_IBL_MIPS {
        s := i32(GL3D_IBL_CUBE >> uint(m))
        gl.Viewport(0, 0, s, s)
        gl.Uniform1f(loc_rough, f32(m) / f32(GL3D_IBL_MIPS - 1))
        for f in 0 ..< 6 {
            gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_CUBE_MAP_POSITIVE_X + u32(f), ibl.cube, i32(m))
            gl.Uniform1i(loc_face, i32(f))
            gl3d_draw_fullscreen(r)
        }
    }
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.Viewport(0, 0, r.width, r.height)
    gl.Enable(gl.DEPTH_TEST)
    ibl.ok = true
    return true
}

gl3d_env_free_hdri :: proc(env: ^GL3D_Env) {
    if env.ibl.cube != 0 { gl.DeleteTextures(1, &env.ibl.cube) }
    env.ibl = {}
}

// Scale that brings the HDRI's upward diffuse to the look's sky ambient.
r3d_ibl_level :: proc "contextless" (sh: R3D_SH9, s: ^R3D_Env_Settings, ambient: [3]f32) -> f32 {
    sky := (s.sky_horizon + s.sky_zenith) * 0.5 * s.ambient_sky + ambient
    want := 0.2126 * sky.x + 0.7152 * sky.y + 0.0722 * sky.z
    up := r3d_sh9_eval(sh, {0, 1, 0})
    have := 0.2126 * up.x + 0.7152 * up.y + 0.0722 * up.z
    return have > 1e-6 ? want / have : 0
}
