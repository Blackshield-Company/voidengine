package voidengine

// ============================================================================
// gl3d_cine: cinematic post (rendering roadmap Phase 5a). Off in gameplay;
// cutscenes and photo mode turn it on with gl3d_set_cinematic.
//   depth of field  physical thin-lens circle of confusion from the camera
//                   (focal length from the field of view on a 24 mm-tall
//                   sensor unless given, f-number, focus distance):
//                   half-res CoC + downsample, a 48-tap golden-spiral
//                   scatter-as-gather bokeh (a sample counts where its own disc
//                   covers the pixel; far samples cannot bleed over sharper,
//                   nearer pixels), a full-res blend by the pixel's own CoC
//   motion blur     per pixel along the screen velocity: object motion vectors
//                   where present (the followed rider stays sharp), camera
//                   reprojection elsewhere; scaled by the shutter fraction,
//                   12 jittered taps, clamped to 40 px
//   lens            flare ghosts and a halo from the bloom chain, radial
//                   chromatic aberration (in the composite)
// The pass runs on the TAA resolve before bloom and auto exposure see it.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import gl "vendor:OpenGL"

R3D_Cinematic :: struct {
    enabled:        bool,
    focus_distance: f32, // metres from the camera (0 = no depth of field)
    f_stop:         f32, // aperture f-number (0 -> 2.0)
    focal_mm:       f32, // lens focal length (0 = from the camera's vertical field of view, 24 mm sensor)
    max_coc_px:     f32, // largest blur radius in output pixels (0 -> 24)
    shutter:        f32, // motion blur: fraction of the frame the shutter is open (0 = off, 0.5 = 180 degrees)
    chromatic:      f32, // chromatic aberration at the frame corners, output pixels (0 = off)
    flare:          f32, // lens flare ghosts and halo strength (0 = off)
}

GL3D_Cine :: struct {
    settings:                  R3D_Cinematic,
    coc_prog, bokeh_prog, blend_prog, mb_prog: u32,
    half_fbo, half_tex:        [2]u32, // [0] CoC + colour, [1] bokeh
    full_fbo, full_tex:        [2]u32, // [0] after depth of field, [1] after motion blur
    hw, hh, fw, fh:            i32,
    prev_vp:                   linalg.Matrix4f32,
    have_prev:                 bool,
    failed:                    bool,
    frame:                     u32,
}

// Circle of confusion diameter on the sensor (mm) for an object at depth z
// (metres) with the lens focused at s (metres): thin lens, aperture f / N.
r3d_coc_mm :: proc "contextless" (z, s, focal_mm, f_stop: f32) -> f32 {
    if z <= 0 || s <= 0 || f_stop <= 0 { return 0 }
    zm, sm := z * 1000, s * 1000
    a := focal_mm / f_stop
    return a * focal_mm * abs(zm - sm) / (zm * max(sm - focal_mm, 1e-3))
}

// Focal length (mm) giving the vertical field of view fov_y on a 24 mm-tall sensor.
r3d_focal_from_fov :: proc "contextless" (fov_y: f32) -> f32 {
    return 12 / math.tan(max(fov_y, 0.01) * 0.5)
}

GL3D_CINE_COMMON :: `
in vec2 v_uv;
uniform sampler2D u_depth;
uniform vec4 u_lens;  // near, far, coc scale (px * m), focus (m)
uniform float u_max_coc;
out vec4 frag_color;
float cine_z(float d) {
    if (d >= 0.99999) return 1e5;
    return 2.0 * u_lens.x * u_lens.y / (u_lens.y + u_lens.x - (2.0 * d - 1.0) * (u_lens.y - u_lens.x));
}
// signed CoC radius in output pixels: < 0 in front of the focus plane
float cine_coc(float d) {
    float z = cine_z(d);
    float c = u_lens.z * (z - u_lens.w) / z;
    return clamp(c, -u_max_coc, u_max_coc);
}
`

GL3D_CINE_COC_FRAG :: "#version 330 core\n" + GL3D_CINE_COMMON + `
uniform sampler2D u_src;
void main() {
    vec2 px = 1.0 / vec2(textureSize(u_depth, 0));
    // the nearest of the 4 covered texels keeps foreground edges in the near field
    float d = min(min(texture(u_depth, v_uv + vec2(-0.5, -0.5) * px).r, texture(u_depth, v_uv + vec2(0.5, -0.5) * px).r),
                  min(texture(u_depth, v_uv + vec2(-0.5, 0.5) * px).r, texture(u_depth, v_uv + vec2(0.5, 0.5) * px).r));
    frag_color = vec4(texture(u_src, v_uv).rgb, cine_coc(d) * 0.5); // half-res pixels
}
`

GL3D_CINE_BOKEH_FRAG :: "#version 330 core\n" + `
in vec2 v_uv;
uniform sampler2D u_half;
uniform float u_max_coc; // half-res pixels
out vec4 frag_color;
void main() {
    vec2 px = 1.0 / vec2(textureSize(u_half, 0));
    vec4 c = texture(u_half, v_uv);
    float cc = abs(c.a);
    float wc = 1.0 / max(cc * cc, 1.0);
    vec3 acc = c.rgb * wc;
    float wsum = wc;
    const int N = 48;
    for (int i = 0; i < N; i++) {
        float rr = sqrt((float(i) + 0.5) / float(N)) * u_max_coc;
        float th = float(i) * 2.39996323;
        vec2 o = vec2(cos(th), sin(th)) * rr;
        vec4 s = texture(u_half, v_uv + o * px);
        float sc = abs(s.a);
        // behind a sharper (nearer) pixel: limited to that pixel's own blur
        if (s.a > c.a) sc = min(sc, cc);
        float w = clamp(sc - rr + 1.0, 0.0, 1.0) / max(sc * sc, 1.0);
        acc += s.rgb * w;
        wsum += w;
    }
    frag_color = vec4(acc / max(wsum, 1e-5), cc);
}
`

GL3D_CINE_BLEND_FRAG :: "#version 330 core\n" + GL3D_CINE_COMMON + `
uniform sampler2D u_src;
uniform sampler2D u_bokeh;
void main() {
    vec3 sharp = texture(u_src, v_uv).rgb;
    float coc = abs(cine_coc(texture(u_depth, v_uv).r));
    vec4 b = texture(u_bokeh, v_uv);
    float t = smoothstep(0.6, 2.0, coc);
    frag_color = vec4(mix(sharp, b.rgb, t), t); // a: how blurred (the composite fades AO there)
}
`

GL3D_CINE_MB_FRAG :: "#version 330 core\n" + `
in vec2 v_uv;
uniform sampler2D u_src;
uniform sampler2D u_depth;
uniform sampler2D u_motion;
uniform float u_has_motion;
uniform mat4 u_reproj;   // previous view-proj * inverse(current view-proj)
uniform float u_shutter;
uniform float u_frame;
out vec4 frag_color;
void main() {
    vec2 px = 1.0 / vec2(textureSize(u_src, 0));
    vec4 c = texture(u_src, v_uv);
    float d = texture(u_depth, v_uv).r;
    vec4 p = u_reproj * vec4(v_uv * 2.0 - 1.0, d * 2.0 - 1.0, 1.0);
    vec2 v = v_uv - (p.xy / p.w * 0.5 + 0.5); // uv moved since last frame
    if (u_has_motion > 0.5) {
        vec4 m = texture(u_motion, v_uv);
        if (m.a > 0.5) v = m.xy;
    }
    v *= u_shutter;
    float lpx = length(v / px);
    if (lpx < 0.5) { frag_color = c; return; }
    v *= min(lpx, 40.0) / lpx;
    float ign = fract(52.9829189 * fract(dot(gl_FragCoord.xy + u_frame * 5.588238, vec2(0.06711056, 0.00583715))));
    vec3 acc = c.rgb;
    float wsum = 1.0;
    const int N = 12;
    for (int i = 0; i < N; i++) {
        float t = (float(i) + ign) / float(N) - 0.5;
        vec2 uv = v_uv + v * t;
        // a sharper foreground sample does not smear over the blurred pixel
        float sd = texture(u_depth, uv).r;
        float w = sd < d - 0.0005 ? 0.3 : 1.0;
        acc += texture(u_src, uv).rgb * w;
        wsum += w;
    }
    frag_color = vec4(acc / wsum, c.a);
}
`

// Turn the cinematic post on or off and set its lens; call per frame to move
// the focus.
gl3d_set_cinematic :: proc(r: ^GL3D_Renderer, c: R3D_Cinematic) {
    r.cine.settings = c
    if !c.enabled { r.cine.have_prev = false }
}

@(private="file")
gl3d_cine_init :: proc(r: ^GL3D_Renderer) -> bool {
    C := &r.cine
    if C.coc_prog != 0 { return true }
    if C.failed { return false }
    ok: [4]bool
    C.coc_prog, ok[0] = gl3d_build_program(GL3D_POST_VERT, GL3D_CINE_COC_FRAG)
    C.bokeh_prog, ok[1] = gl3d_build_program(GL3D_POST_VERT, GL3D_CINE_BOKEH_FRAG)
    C.blend_prog, ok[2] = gl3d_build_program(GL3D_POST_VERT, GL3D_CINE_BLEND_FRAG)
    C.mb_prog, ok[3] = gl3d_build_program(GL3D_POST_VERT, GL3D_CINE_MB_FRAG)
    if !ok[0] || !ok[1] || !ok[2] || !ok[3] { report_eprintln("gl3d_cine: programs failed"); C.failed = true; return false }
    set :: proc(p: u32, name: cstring, unit: i32) { gl.UseProgram(p); gl.Uniform1i(gl.GetUniformLocation(p, name), unit) }
    set(C.coc_prog, "u_src", 0); set(C.coc_prog, "u_depth", 1)
    set(C.bokeh_prog, "u_half", 0)
    set(C.blend_prog, "u_src", 0); set(C.blend_prog, "u_depth", 1); set(C.blend_prog, "u_bokeh", 2)
    set(C.mb_prog, "u_src", 0); set(C.mb_prog, "u_depth", 1); set(C.mb_prog, "u_motion", 2)
    gl.UseProgram(0)
    return true
}

@(private="file")
gl3d_cine_targets :: proc(C: ^GL3D_Cine, fw, fh: i32) {
    hw, hh := max(fw / 2, 1), max(fh / 2, 1)
    if C.full_fbo[0] != 0 && C.fw == fw && C.fh == fh { return }
    for i in 0 ..< 2 {
        if C.full_fbo[i] != 0 { gl.DeleteFramebuffers(1, &C.full_fbo[i]); gl.DeleteTextures(1, &C.full_tex[i]) }
        if C.half_fbo[i] != 0 { gl.DeleteFramebuffers(1, &C.half_fbo[i]); gl.DeleteTextures(1, &C.half_tex[i]) }
        C.full_fbo[i], C.full_tex[i] = gl3d_make_hdr_target(fw, fh)
        C.half_fbo[i], C.half_tex[i] = gl3d_make_hdr_target(hw, hh)
        for t in ([]u32{C.full_tex[i], C.half_tex[i]}) {
            gl.BindTexture(gl.TEXTURE_2D, t)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        }
    }
    gl.BindTexture(gl.TEXTURE_2D, 0)
    C.fw, C.fh, C.hw, C.hh = fw, fh, hw, hh
}

// Depth of field and motion blur on the resolved HDR scene; returns the
// texture later passes read (src itself when off).
@(private)
gl3d_cine_pass :: proc(r: ^GL3D_Renderer, src: u32, has_motion: bool) -> u32 {
    C := &r.cine
    s := C.settings
    cam := &r.camera
    aspect := f32(r.width) / f32(max(r.height, 1))
    unjit := cam^
    unjit.jitter = {0, 0}
    vp := r3d_camera_view_proj(&unjit, aspect, false)
    defer { C.prev_vp = vp; C.have_prev = true }
    dof := s.enabled && s.focus_distance > 0 && cam.ortho_height <= 0
    mb := s.enabled && s.shutter > 0 && C.have_prev
    if !dof && !mb { return src }
    if !gl3d_cine_init(r) { return src }
    gl3d_cine_targets(C, r.width, r.height)
    C.frame += 1
    out := src
    if dof {
        focal := s.focal_mm > 0 ? s.focal_mm : r3d_focal_from_fov(cam.fov_y)
        fstop := s.f_stop > 0 ? s.f_stop : 2
        maxc := s.max_coc_px > 0 ? s.max_coc_px : 24
        // CoC radius in output pixels = k * (z - s) / z with k from the thin lens
        sm := s.focus_distance * 1000
        k := (focal / fstop) * focal / max(sm - focal, 1e-3) / 24 * f32(r.height) * 0.5
        lens := [4]f32{cam.near_z, cam.far_z, k, s.focus_distance}
        gl.BindFramebuffer(gl.FRAMEBUFFER, C.half_fbo[0])
        gl.Viewport(0, 0, C.hw, C.hh)
        gl.UseProgram(C.coc_prog)
        gl.Uniform4f(gl.GetUniformLocation(C.coc_prog, "u_lens"), lens[0], lens[1], lens[2], lens[3])
        gl.Uniform1f(gl.GetUniformLocation(C.coc_prog, "u_max_coc"), maxc)
        gl.ActiveTexture(gl.TEXTURE0); gl.BindTexture(gl.TEXTURE_2D, src)
        gl.ActiveTexture(gl.TEXTURE1); gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
        gl3d_draw_fullscreen(r)
        gl.BindFramebuffer(gl.FRAMEBUFFER, C.half_fbo[1])
        gl.UseProgram(C.bokeh_prog)
        gl.Uniform1f(gl.GetUniformLocation(C.bokeh_prog, "u_max_coc"), maxc * 0.5)
        gl.ActiveTexture(gl.TEXTURE0); gl.BindTexture(gl.TEXTURE_2D, C.half_tex[0])
        gl3d_draw_fullscreen(r)
        gl.BindFramebuffer(gl.FRAMEBUFFER, C.full_fbo[0])
        gl.Viewport(0, 0, C.fw, C.fh)
        gl.UseProgram(C.blend_prog)
        gl.Uniform4f(gl.GetUniformLocation(C.blend_prog, "u_lens"), lens[0], lens[1], lens[2], lens[3])
        gl.Uniform1f(gl.GetUniformLocation(C.blend_prog, "u_max_coc"), maxc)
        gl.ActiveTexture(gl.TEXTURE0); gl.BindTexture(gl.TEXTURE_2D, src)
        gl.ActiveTexture(gl.TEXTURE1); gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
        gl.ActiveTexture(gl.TEXTURE2); gl.BindTexture(gl.TEXTURE_2D, C.half_tex[1])
        gl3d_draw_fullscreen(r)
        out = C.full_tex[0]
    }
    if mb {
        reproj := C.prev_vp * linalg.inverse(vp)
        gl.BindFramebuffer(gl.FRAMEBUFFER, C.full_fbo[1])
        gl.Viewport(0, 0, C.fw, C.fh)
        gl.UseProgram(C.mb_prog)
        gl.UniformMatrix4fv(gl.GetUniformLocation(C.mb_prog, "u_reproj"), 1, false, &reproj[0][0])
        gl.Uniform1f(gl.GetUniformLocation(C.mb_prog, "u_shutter"), s.shutter)
        gl.Uniform1f(gl.GetUniformLocation(C.mb_prog, "u_frame"), f32(C.frame & 255))
        gl.Uniform1f(gl.GetUniformLocation(C.mb_prog, "u_has_motion"), has_motion ? 1 : 0)
        gl.ActiveTexture(gl.TEXTURE0); gl.BindTexture(gl.TEXTURE_2D, out)
        gl.ActiveTexture(gl.TEXTURE1); gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
        gl.ActiveTexture(gl.TEXTURE2); gl.BindTexture(gl.TEXTURE_2D, has_motion ? r.motion_tex : 0)
        gl3d_draw_fullscreen(r)
        out = C.full_tex[1]
    }
    gl.ActiveTexture(gl.TEXTURE2); gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.ActiveTexture(gl.TEXTURE1); gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.ActiveTexture(gl.TEXTURE0); gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.UseProgram(0)
    return out
}

@(private)
gl3d_cine_free :: proc(r: ^GL3D_Renderer) {
    C := &r.cine
    for i in 0 ..< 2 {
        if C.full_fbo[i] != 0 { gl.DeleteFramebuffers(1, &C.full_fbo[i]); gl.DeleteTextures(1, &C.full_tex[i]) }
        if C.half_fbo[i] != 0 { gl.DeleteFramebuffers(1, &C.half_fbo[i]); gl.DeleteTextures(1, &C.half_tex[i]) }
    }
    for p in ([]u32{C.coc_prog, C.bokeh_prog, C.blend_prog, C.mb_prog}) { if p != 0 { gl.DeleteProgram(p) } }
    settings := C.settings
    C^ = {}
    C.settings = settings
}
