package voidengine

// ============================================================================
// gl3d_upscale: spatial upscaling (rendering roadmap Phase 5b), in the manner
// of AMD FidelityFX Super Resolution 1 (MIT): the frame renders and
// composites at an internal resolution below the output (TAA has already
// accumulated the jittered sub-pixel detail), then
//   upsample  Lanczos-2 over the 4 x 4 input texels around each output pixel,
//             clamped to the nearest 2 x 2 (no ringing at edges)
//   sharpen   robust contrast-adaptive sharpening (RCAS): a negative lobe
//             from the 4 neighbours, limited so it never clips a channel,
//             halved on isolated outliers (grain) by the noise detection
// and the result goes to the window. gl3d_set_upscale turns it on (it uses
// the present path: internal size = gl3d_resize, output = the window);
// gl3d_read_output reads the upscaled frame. Quality modes: render scale
// 0.77 (Ultra Quality), 0.67 (Quality), 0.59 (Balanced), 0.5 (Performance).
// ============================================================================

import "core:fmt"
import "core:math"
import gl "vendor:OpenGL"

R3D_UPSCALE_QUALITY :: f32(1.0 / 1.5)
R3D_UPSCALE_BALANCED :: f32(1.0 / 1.7)
R3D_UPSCALE_PERFORMANCE :: f32(0.5)

GL3D_Upscale :: struct {
    on:          bool,
    sharpness:   f32, // RCAS strength in stops (0 = strongest, 2 = mild)
    up_prog, sharp_prog: u32,
    fbo, tex:    [2]u32, // [0] upsampled, [1] sharpened (output size)
    w, h:        i32,
    failed:      bool,
    temporal:    bool, // Phase 5d: TAA resolves straight to the output size (gl3d_set_upscale_temporal)
}

GL3D_UPSCALE_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_src;
out vec4 frag_color;
float lanczos2(float x) {
    x = abs(x);
    if (x < 1e-4) return 1.0;
    if (x >= 2.0) return 0.0;
    float px = 3.14159265 * x;
    return 2.0 * sin(px) * sin(px * 0.5) / (px * px);
}
void main() {
    ivec2 isz = textureSize(u_src, 0);
    vec2 p = v_uv * vec2(isz) - 0.5;
    vec2 b = floor(p);
    vec2 f = p - b;
    vec3 acc = vec3(0.0);
    float wsum = 0.0;
    vec3 mn = vec3(1e9), mx = vec3(-1e9);
    for (int j = 0; j < 4; j++) {
        float wy = lanczos2(float(j - 1) - f.y);
        for (int i = 0; i < 4; i++) {
            ivec2 tc = clamp(ivec2(b) + ivec2(i - 1, j - 1), ivec2(0), isz - 1);
            vec3 s = texelFetch(u_src, tc, 0).rgb;
            float w = lanczos2(float(i - 1) - f.x) * wy;
            acc += s * w;
            wsum += w;
            if (i >= 1 && i <= 2 && j >= 1 && j <= 2) { mn = min(mn, s); mx = max(mx, s); }
        }
    }
    frag_color = vec4(clamp(acc / max(wsum, 1e-4), mn, mx), 1.0);
}
`

GL3D_RCAS_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_src;
uniform float u_sharp; // exp2(-stops)
out vec4 frag_color;
void main() {
    ivec2 p = ivec2(gl_FragCoord.xy);
    ivec2 mx2 = textureSize(u_src, 0) - 1;
    vec3 c = texelFetch(u_src, p, 0).rgb;
    vec3 n = texelFetch(u_src, clamp(p + ivec2(0, 1), ivec2(0), mx2), 0).rgb;
    vec3 s = texelFetch(u_src, clamp(p - ivec2(0, 1), ivec2(0), mx2), 0).rgb;
    vec3 e = texelFetch(u_src, clamp(p + ivec2(1, 0), ivec2(0), mx2), 0).rgb;
    vec3 w = texelFetch(u_src, clamp(p - ivec2(1, 0), ivec2(0), mx2), 0).rgb;
    vec3 mn4 = min(min(n, s), min(e, w));
    vec3 mx4 = max(max(n, s), max(e, w));
    // the largest negative lobe that keeps every channel inside [0, 1]
    vec3 hit_min = mn4 / max(4.0 * mx4, vec3(1e-5));
    vec3 hit_max = (1.0 - mx4) / min(4.0 * mn4 - 4.0, vec3(-1e-5));
    vec3 lobe3 = max(-hit_min, hit_max);
    float lobe = max(-0.1875, min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0)) * u_sharp;
    // RCAS noise detection: back off where the centre is an isolated outlier (grain, dither)
    const vec3 L = vec3(0.299, 0.587, 0.114);
    float lc = dot(c, L);
    float ln = dot(n, L), ls = dot(s, L), le = dot(e, L), lw = dot(w, L);
    float rng = max(max(max(ln, ls), max(le, lw)), lc) - min(min(min(ln, ls), min(le, lw)), lc);
    float nz = clamp(abs(0.25 * (ln + ls + le + lw) - lc) / max(rng, 1e-5), 0.0, 1.0);
    lobe *= 1.0 - 0.5 * nz;
    frag_color = vec4((lobe * (n + s + e + w) + c) / (4.0 * lobe + 1.0), 1.0);
}
`

// Upscale the internal-resolution frame to out_w x out_h (the window) with
// Lanczos-2 + RCAS. Set the internal size first (gl3d_resize); pass the
// internal size (or 0, 0) as the output to turn it off. sharpness: RCAS in
// stops (0 = strongest; 0.25 is a good default).
gl3d_set_upscale :: proc(r: ^GL3D_Renderer, out_w, out_h: i32, sharpness: f32 = 0.25) {
    U := &r.upscale
    U.sharpness = sharpness
    U.on = out_w > 0 && out_h > 0 && (out_w != r.width || out_h != r.height)
    gl3d_set_present(r, out_w > 0 ? out_w : r.width, out_h > 0 ? out_h : r.height)
    if !U.on { if U.temporal { gl3d_taa_targets(r) }; return }
    if U.up_prog == 0 && !U.failed {
        ok1, ok2: bool
        U.up_prog, ok1 = gl3d_build_program(GL3D_POST_VERT, GL3D_UPSCALE_FRAG)
        U.sharp_prog, ok2 = gl3d_build_program(GL3D_POST_VERT, GL3D_RCAS_FRAG)
        if !ok1 || !ok2 { report_eprintln("gl3d_upscale: programs failed, nearest present"); U.failed = true }
        else {
            gl.UseProgram(U.up_prog); gl.Uniform1i(gl.GetUniformLocation(U.up_prog, "u_src"), 0)
            gl.UseProgram(U.sharp_prog); gl.Uniform1i(gl.GetUniformLocation(U.sharp_prog, "u_src"), 0)
            gl.UseProgram(0)
        }
    }
    if U.failed { U.on = false; return }
    defer if U.temporal { gl3d_taa_targets(r) } // the history follows the output size
    if U.fbo[0] == 0 || U.w != out_w || U.h != out_h {
        for i in 0 ..< 2 {
            if U.fbo[i] != 0 { gl.DeleteFramebuffers(1, &U.fbo[i]); gl.DeleteTextures(1, &U.tex[i]) }
            gl.GenTextures(1, &U.tex[i])
            gl.BindTexture(gl.TEXTURE_2D, U.tex[i])
            gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, out_w, out_h, 0, gl.RGBA, gl.UNSIGNED_BYTE, nil)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
            gl.GenFramebuffers(1, &U.fbo[i])
            gl.BindFramebuffer(gl.FRAMEBUFFER, U.fbo[i])
            gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, U.tex[i], 0)
        }
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
        gl.BindTexture(gl.TEXTURE_2D, 0)
        U.w, U.h = out_w, out_h
    }
    // the ldr present target samples linearly into the upsampler
    gl.BindTexture(gl.TEXTURE_2D, r.ldr_tex)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.BindTexture(gl.TEXTURE_2D, 0)
}

// Temporal upscaling (rendering roadmap Phase 5d, FSR 2 class): with TAA on,
// the resolve reconstructs the output-size frame from the jittered internal
// frames (each output pixel takes the current frame at its un-jittered
// position, weighted by how close an internal sample landed, against an
// output-size history), the post chain and the UI then run at the output
// size, and only RCAS remains of the spatial path. Needs gl3d_set_upscale on;
// falls back to the spatial upscaler without TAA.
gl3d_set_upscale_temporal :: proc(r: ^GL3D_Renderer, on: bool) {
    if r.upscale.temporal == on { return }
    r.upscale.temporal = on
    gl3d_taa_targets(r) // history at the output size (or back to the internal size)
}

// Whether this frame resolves TAA at the output size.
gl3d_taau_active :: proc(r: ^GL3D_Renderer) -> bool {
    return r.upscale.on && r.upscale.temporal && r.taa && r.taa_prog != 0 && r.upscale.fbo[0] != 0
}

// Present step when upscaling: ldr (internal) -> upsample -> RCAS -> window
// (temporal: the composite already wrote fbo[0] at the output size).
@(private)
gl3d_upscale_present :: proc(r: ^GL3D_Renderer) {
    U := &r.upscale
    gl.Disable(gl.BLEND)
    gl.Disable(gl.DEPTH_TEST)
    gl.Viewport(0, 0, U.w, U.h)
    gl.ActiveTexture(gl.TEXTURE0)
    if !gl3d_taau_active(r) {
        gl.BindFramebuffer(gl.FRAMEBUFFER, U.fbo[0])
        gl.UseProgram(U.up_prog)
        gl.BindTexture(gl.TEXTURE_2D, r.ldr_tex)
        gl3d_draw_fullscreen(r)
    }
    gl.BindFramebuffer(gl.FRAMEBUFFER, U.fbo[1])
    gl.UseProgram(U.sharp_prog)
    stops := max(U.sharpness, 0)
    gl.Uniform1f(gl.GetUniformLocation(U.sharp_prog, "u_sharp"), math.pow(2, -stops))
    gl.BindTexture(gl.TEXTURE_2D, U.tex[0])
    gl3d_draw_fullscreen(r)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.UseProgram(0)
    gl.BindFramebuffer(gl.READ_FRAMEBUFFER, U.fbo[1])
    gl.BindFramebuffer(gl.DRAW_FRAMEBUFFER, 0)
    gl.BlitFramebuffer(0, 0, U.w, U.h, 0, 0, r.present_w, r.present_h, gl.COLOR_BUFFER_BIT, gl.LINEAR)
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
}

// Size of the frame gl3d_read_output returns.
gl3d_output_size :: proc(r: ^GL3D_Renderer) -> (w, h: i32) {
    if r.upscale.on { return r.upscale.w, r.upscale.h }
    return r.width, r.height
}

// Read the output frame (upscaled when on, else the internal frame), bottom
// row first; pixels must hold gl3d_output_size w x h x 4 bytes.
gl3d_read_output :: proc(r: ^GL3D_Renderer, pixels: []u8) {
    if !r.upscale.on { gl3d_read_internal(r, pixels); return }
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.upscale.fbo[1])
    gl.ReadPixels(0, 0, r.upscale.w, r.upscale.h, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(pixels))
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
}

@(private)
gl3d_upscale_free :: proc(r: ^GL3D_Renderer) {
    U := &r.upscale
    for i in 0 ..< 2 {
        if U.fbo[i] != 0 { gl.DeleteFramebuffers(1, &U.fbo[i]) }
        if U.tex[i] != 0 { gl.DeleteTextures(1, &U.tex[i]) }
    }
    if U.up_prog != 0 { gl.DeleteProgram(U.up_prog) }
    if U.sharp_prog != 0 { gl.DeleteProgram(U.sharp_prog) }
    U^ = {}
}
