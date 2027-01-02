package voidengine

// ============================================================================
// gl3d_ssgi: screen-space diffuse GI (rendering roadmap Phase 4b) for the
// forward renderer. Runs from gl3d_env_update, before the lit passes, on last
// frame's TAA resolve (rgb HDR radiance, a = linear view depth):
//   trace  quarter width x quarter height: per pixel the world position and normal
//          come from last frame's depth; 6 cosine-distributed rays (rotated per
//          frame) march 10 growing steps through last frame's view-proj and
//          take the radiance where they hit; output the mean incoming
//          radiance (diffuse = albedo x mean) and the pixel's view depth
//   blur   a 9-tap depth-aware filter
// env_light reprojects each shaded point into last frame (e_prev_vp), checks
// the stored depth (disocclusions get none) and adds kd x albedo x bounce on
// top of the sky ambient. Feeding on the lit image gives further bounces over
// frames. R3D_Env_Settings.gi (0 = off; high quality with TAA only).
// ============================================================================

import "core:fmt"
import "core:math/linalg"
import gl "vendor:OpenGL"

GL3D_ENV_GI_UNIT :: 15

GL3D_Ssgi :: struct {
    prog, blur_prog: u32,
    fbo:             [2]u32,
    tex:             [2]u32, // [0] trace, [1] blurred (sampled by env_light)
    w, h:            i32,
    failed:          bool,
}

GL3D_SSGI_COMMON :: `
in vec2 v_uv;
uniform sampler2D u_prev;      // last frame's resolve: rgb radiance, a = view depth
uniform mat4 u_prev_inv_vp;
uniform vec3 u_prev_cam;
uniform vec3 u_prev_fwd;
out vec4 frag_color;
vec3 gi_world(vec2 uv, float vz) {
    vec4 f = u_prev_inv_vp * vec4(uv * 2.0 - 1.0, 1.0, 1.0);
    vec3 d = normalize(f.xyz / f.w - u_prev_cam);
    return u_prev_cam + d * (vz / max(dot(d, u_prev_fwd), 1e-3));
}
`

GL3D_SSGI_TRACE_FRAG :: "#version 330 core\n" + GL3D_SSGI_COMMON + `
uniform mat4 u_prev_vp;
uniform float u_rot;
void main() {
    vec2 px = 1.0 / vec2(textureSize(u_prev, 0));
    float vz = texture(u_prev, v_uv).a;
    if (vz > 50000.0 || vz > 160.0) { frag_color = vec4(0.0, 0.0, 0.0, vz); return; }
    vec3 P = gi_world(v_uv, vz);
    // normal from the closer neighbours (no smearing across silhouettes)
    vec3 Pr = gi_world(v_uv + vec2(px.x, 0.0), texture(u_prev, v_uv + vec2(px.x, 0.0)).a);
    vec3 Pl = gi_world(v_uv - vec2(px.x, 0.0), texture(u_prev, v_uv - vec2(px.x, 0.0)).a);
    vec3 Pu = gi_world(v_uv + vec2(0.0, px.y), texture(u_prev, v_uv + vec2(0.0, px.y)).a);
    vec3 Pd = gi_world(v_uv - vec2(0.0, px.y), texture(u_prev, v_uv - vec2(0.0, px.y)).a);
    vec3 dx = abs(Pr.z - P.z) + abs(Pr.x - P.x) + abs(Pr.y - P.y) < abs(Pl.z - P.z) + abs(Pl.x - P.x) + abs(Pl.y - P.y) ? Pr - P : P - Pl;
    vec3 dy = abs(Pu.z - P.z) + abs(Pu.x - P.x) + abs(Pu.y - P.y) < abs(Pd.z - P.z) + abs(Pd.x - P.x) + abs(Pd.y - P.y) ? Pu - P : P - Pd;
    vec3 N = normalize(cross(dx, dy));
    if (dot(N, u_prev_cam - P) < 0.0) N = -N;
    vec3 T = normalize(abs(N.y) < 0.99 ? cross(N, vec3(0.0, 1.0, 0.0)) : cross(N, vec3(1.0, 0.0, 0.0)));
    vec3 B = cross(N, T);
    float ign = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
    vec3 sum = vec3(0.0);
    const int RAYS = 6;
    for (int r = 0; r < RAYS; r++) {
        // cosine-weighted directions on a rotated spiral
        float u1 = (float(r) + 0.5) / float(RAYS);
        float phi = 6.2831853 * fract(float(r) * 0.618034 + ign + u_rot);
        float s = sqrt(u1);
        vec3 dir = normalize(T * (s * cos(phi)) + B * (s * sin(phi)) + N * sqrt(max(1.0 - u1, 0.0)));
        vec3 o = P + N * (0.05 + vz * 0.003);
        float t = 0.15 + 0.2 * ign;
        for (int i = 0; i < 10; i++) {
            vec4 c = u_prev_vp * vec4(o + dir * t, 1.0);
            if (c.w <= 0.05) break;
            vec2 uv = c.xy / c.w * 0.5 + 0.5;
            if (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0) break;
            vec4 h = textureLod(u_prev, uv, 0.0);
            float dz = c.w - h.a;
            if (dz > 0.02 && dz < max(0.6, t * 0.3)) {
                sum += min(h.rgb, vec3(8.0)) * (1.0 - float(i) / 12.0);
                break;
            }
            t = t * 1.45 + 0.1;
        }
    }
    frag_color = vec4(sum / float(RAYS), vz);
}
`

GL3D_SSGI_BLUR_FRAG :: "#version 330 core\n" + `
in vec2 v_uv;
uniform sampler2D u_src;
out vec4 frag_color;
void main() {
    vec2 px = 1.0 / vec2(textureSize(u_src, 0));
    vec4 c = texture(u_src, v_uv);
    vec3 sum = c.rgb;
    float wsum = 1.0;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
        if (x == 0 && y == 0) continue;
        vec4 s = texture(u_src, v_uv + vec2(x, y) * px);
        float w = exp(-abs(s.a - c.a) / max(c.a * 0.03, 0.05));
        sum += s.rgb * w;
        wsum += w;
    }
    frag_color = vec4(sum / wsum, c.a);
}
`

@(private="file")
gl3d_ssgi_init :: proc(r: ^GL3D_Renderer) -> bool {
    G := &r.ssgi
    if G.prog != 0 { return true }
    if G.failed { return false }
    ok1, ok2: bool
    G.prog, ok1 = gl3d_build_program(GL3D_POST_VERT, GL3D_SSGI_TRACE_FRAG)
    G.blur_prog, ok2 = gl3d_build_program(GL3D_POST_VERT, GL3D_SSGI_BLUR_FRAG)
    if !ok1 || !ok2 { report_eprintln("gl3d_ssgi: programs failed, no GI"); G.failed = true; return false }
    gl.UseProgram(G.prog)
    gl.Uniform1i(gl.GetUniformLocation(G.prog, "u_prev"), 0)
    gl.UseProgram(G.blur_prog)
    gl.Uniform1i(gl.GetUniformLocation(G.blur_prog, "u_src"), 0)
    gl.UseProgram(0)
    return true
}

// Trace and blur the bounce for this frame from last frame's resolve, and bind
// it on GL3D_ENV_GI_UNIT. False when off (no TAA history yet, or failed).
@(private)
gl3d_ssgi_update :: proc(r: ^GL3D_Renderer) -> bool {
    if !r.taa || !r.taa_valid || r.taa_tex[0] == 0 { return false }
    if !gl3d_ssgi_init(r) { return false }
    G := &r.ssgi
    w, h := max(r.width / 4, 1), max(r.height / 4, 1)
    if G.fbo[0] == 0 || G.w != w || G.h != h {
        for i in 0 ..< 2 {
            if G.fbo[i] != 0 { gl.DeleteFramebuffers(1, &G.fbo[i]); gl.DeleteTextures(1, &G.tex[i]) }
            G.fbo[i], G.tex[i] = gl3d_make_hdr_target(w, h)
            gl.BindTexture(gl.TEXTURE_2D, G.tex[i])
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        }
        gl.BindTexture(gl.TEXTURE_2D, 0)
        G.w, G.h = w, h
    }
    prev_fbo: i32
    vp: [4]i32
    gl.GetIntegerv(gl.FRAMEBUFFER_BINDING, &prev_fbo)
    gl.GetIntegerv(gl.VIEWPORT, &vp[0])
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_GI_UNIT) // about to render into the sampled texture
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.ActiveTexture(gl.TEXTURE0)
    depth_on := gl.IsEnabled(gl.DEPTH_TEST)
    blend_on := gl.IsEnabled(gl.BLEND)
    gl.Disable(gl.DEPTH_TEST)
    gl.Disable(gl.BLEND)

    pvp := r.taa_prev_vp
    inv := linalg.inverse(pvp)
    // previous camera forward from the inverse view-proj (centre of the far plane)
    fc := inv * linalg.Vector4f32{0, 0, 1, 1}
    nc := inv * linalg.Vector4f32{0, 0, -1, 1}
    fwd := linalg.normalize(fc.xyz / fc.w - nc.xyz / nc.w)
    cam := r.taa_prev_pos
    gl.BindFramebuffer(gl.FRAMEBUFFER, G.fbo[0])
    gl.Viewport(0, 0, w, h)
    gl.UseProgram(G.prog)
    gl.UniformMatrix4fv(gl.GetUniformLocation(G.prog, "u_prev_vp"), 1, false, &pvp[0][0])
    gl.UniformMatrix4fv(gl.GetUniformLocation(G.prog, "u_prev_inv_vp"), 1, false, &inv[0][0])
    gl.Uniform3f(gl.GetUniformLocation(G.prog, "u_prev_cam"), cam.x, cam.y, cam.z)
    gl.Uniform3f(gl.GetUniformLocation(G.prog, "u_prev_fwd"), fwd.x, fwd.y, fwd.z)
    gl.Uniform1f(gl.GetUniformLocation(G.prog, "u_rot"), fract_f32(f32(r.taa_index) * 0.381966))
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, r.taa_tex[1 - r.taa_cur])
    gl3d_draw_fullscreen(r)
    gl.BindFramebuffer(gl.FRAMEBUFFER, G.fbo[1])
    gl.UseProgram(G.blur_prog)
    gl.BindTexture(gl.TEXTURE_2D, G.tex[0])
    gl3d_draw_fullscreen(r)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.UseProgram(0)

    gl.BindFramebuffer(gl.FRAMEBUFFER, u32(prev_fbo))
    gl.Viewport(vp[0], vp[1], vp[2], vp[3])
    if depth_on { gl.Enable(gl.DEPTH_TEST) }
    if blend_on { gl.Enable(gl.BLEND) }
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_GI_UNIT)
    gl.BindTexture(gl.TEXTURE_2D, G.tex[1])
    gl.ActiveTexture(gl.TEXTURE0)
    return true
}

@(private)
gl3d_ssgi_free :: proc(r: ^GL3D_Renderer) {
    G := &r.ssgi
    for i in 0 ..< 2 {
        if G.fbo[i] != 0 { gl.DeleteFramebuffers(1, &G.fbo[i]) }
        if G.tex[i] != 0 { gl.DeleteTextures(1, &G.tex[i]) }
    }
    if G.prog != 0 { gl.DeleteProgram(G.prog) }
    if G.blur_prog != 0 { gl.DeleteProgram(G.blur_prog) }
    G^ = {}
}
