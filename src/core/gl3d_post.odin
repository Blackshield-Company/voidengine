package voidengine

// ============================================================================
// gl3d_post: camera and image pipeline for the GL 3D path (rendering roadmap
// Phase 1).
//
// - Physical camera: EV100 from aperture, shutter and ISO, and histogram auto
//   exposure (a 64x32 log-luminance pass read back through two pixel-pack
//   buffers, one frame late; a synchronous read on camera cuts so shots and
//   the first frame are exposed correctly).
// - AgX tonemapping (base and "punchy" look) next to the older curves.
// - The colour grade (saturation, split toning, lift/gamma/gain) baked into a
//   32^3 LUT; r3d_grade_apply stays the CPU oracle the LUT is tested against.
// - Six-level energy-conserving bloom (13-tap downsample with a Karis average
//   on the first level, tent upsample), mixed into the scene instead of added
//   above a threshold.
//
// Everything is opt-in per look: a zero R3D_Auto_Exposure and bloom_mix = 0
// keep the fixed exposure and the threshold bloom.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:time"
import gl "vendor:OpenGL"

// Engine light units to photometric units (cd/m^2 or lux per unit): the
// default looks put a sun of about 2.4 units where a real sun gives about
// 100 000 lux. Only used to report and clamp in EV100.
R3D_PHOTOMETRIC_SCALE :: f32(40000)

// EV100 of a physical camera: aperture (f-number), shutter (seconds), ISO.
r3d_ev100_from_camera :: proc "contextless" (aperture, shutter, iso: f32) -> f32 {
    return math.log2(max(aperture * aperture, 1e-6) / max(shutter, 1e-9) * 100 / max(iso, 1e-3))
}

// EV100 that puts an average scene luminance (engine units) at middle grey
// (reflected-light meter, K = 12.5).
r3d_ev100_from_luminance :: proc "contextless" (avg_lum: f32) -> f32 {
    return math.log2(max(avg_lum * R3D_PHOTOMETRIC_SCALE, 1e-9) * 100 / 12.5)
}

// Exposure multiplier (engine units) for an EV100 (saturation-based, the
// maximum luminance before clipping is 1.2 * 2^EV100).
r3d_exposure_from_ev100 :: proc "contextless" (ev100: f32) -> f32 {
    return R3D_PHOTOMETRIC_SCALE / (1.2 * math.pow(2, ev100))
}

// Histogram auto exposure. The metered average is the centre-weighted mean of
// the log-luminance histogram between the low and high percentiles, so sky
// and sun or deep shadow do not drive it alone.
R3D_Auto_Exposure :: struct {
    enabled:      bool,
    key:          f32, // display value the metered average maps to (0.18 = middle grey; 0 -> 0.18)
    ev_min:       f32, // EV100 clamps (0, 0 -> 6, 18)
    ev_max:       f32,
    speed_up:     f32, // adaptation speed toward a brighter scene (1/s; 0 -> 3)
    speed_down:   f32, // ... toward a darker scene (0 -> 1.5)
    low_percent:  f32, // histogram range used (0, 0 -> 0.5, 0.95)
    high_percent: f32,
    center:       f32, // centre weighting (0 = flat, 1 = strong)
}

// Defaults for the zero fields of an enabled R3D_Auto_Exposure.
r3d_auto_exposure_resolved :: proc "contextless" (a: R3D_Auto_Exposure) -> R3D_Auto_Exposure {
    o := a
    if o.key <= 0 { o.key = 0.18 }
    if o.ev_min == 0 && o.ev_max == 0 { o.ev_min, o.ev_max = 6, 18 }
    if o.speed_up <= 0 { o.speed_up = 3 }
    if o.speed_down <= 0 { o.speed_down = 1.5 }
    if o.low_percent <= 0 && o.high_percent <= 0 { o.low_percent, o.high_percent = 0.5, 0.95 }
    return o
}

GL3D_AE_W :: 64
GL3D_AE_H :: 32
GL3D_AE_BINS :: 128
GL3D_AE_LOG_MIN :: f32(-14) // log2 engine luminance covered by the histogram
GL3D_AE_LOG_MAX :: f32(6)
GL3D_BLOOM_LEVELS :: 6
GL3D_LUT_SIZE :: 32

GL3D_Post :: struct {
    // auto exposure
    ae:           R3D_Auto_Exposure,
    ae_prog:      u32,
    ae_fbo:       u32,
    ae_tex:       u32,
    ae_pbo:       [2]u32,
    ae_frame:     int,
    ae_pending:   bool,  // the other PBO holds last frame's read
    ae_snap:      bool,  // next frame meters synchronously and adapts instantly
    ae_valid:     bool,
    ae_log_avg:   f32,   // adapted log2 average luminance (engine units)
    ae_tick:      time.Tick,
    ae_failed:    bool,
    exposure_eff: f32,   // exposure used by this frame's composite
    // bloom chain
    bloom_mix:    f32,   // > 0: multi-level bloom mixed in at this fraction
    bloom_down:   u32,
    bloom_up:     u32,
    bloom_fbo:    [GL3D_BLOOM_LEVELS]u32,
    bloom_tex:    [GL3D_BLOOM_LEVELS]u32,
    bloom_size:   [GL3D_BLOOM_LEVELS][2]i32,
    bloom_levels: int,
    bloom_w, bloom_h: i32,
    bloom_failed: bool,
    // grade LUT
    lut_tex:      u32,
    lut_grade:    R3D_Grade,
    lut_sat:      f32,
    lut_built:    bool,
}

// ---------------------------------------------------------------------------
// CPU side: AgX (test oracle for the shader) and the grade LUT
// ---------------------------------------------------------------------------

// AgX base (Troy Sobotka's AgX, minimal fit by Benjamin Wrensch): linear
// Rec.709 scene in, display-linear out. punchy = the "punchy" look.
r3d_agx :: proc "contextless" (rgb: [3]f32, punchy := false) -> [3]f32 {
    m := [3][3]f32{ // columns, as GLSL mat3
        {0.842479062253094, 0.0423282422610123, 0.0423756549057051},
        {0.0784335999999992, 0.878468636469772, 0.0784336},
        {0.0792237451477643, 0.0791661274605434, 0.879142973793104},
    }
    mi := [3][3]f32{
        {1.19687900512017, -0.0528968517574562, -0.0529716355144438},
        {-0.0980208811401368, 1.15190312990417, -0.0980434501171241},
        {-0.0990297440797205, -0.0989611768448433, 1.15107367264116},
    }
    MIN_EV :: f32(-12.47393)
    MAX_EV :: f32(4.026069)
    v: [3]f32
    for i in 0 ..< 3 { v[i] = m[0][i] * rgb[0] + m[1][i] * rgb[1] + m[2][i] * rgb[2] }
    for i in 0 ..< 3 {
        x := (math.clamp(math.log2(max(v[i], 1e-10)), MIN_EV, MAX_EV) - MIN_EV) / (MAX_EV - MIN_EV)
        x2 := x * x
        x4 := x2 * x2
        v[i] = 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232
    }
    if punchy {
        luma := 0.2126 * v[0] + 0.7152 * v[1] + 0.0722 * v[2]
        for i in 0 ..< 3 { v[i] = luma + 1.4 * (math.pow(max(v[i], 0), 1.35) - luma) }
    }
    o: [3]f32
    for i in 0 ..< 3 { o[i] = mi[0][i] * v[0] + mi[1][i] * v[1] + mi[2][i] * v[2] }
    for i in 0 ..< 3 { o[i] = math.pow(max(o[i], 0), 2.2) }
    return o
}

// Saturation then r3d_grade_apply: what the composite does to a tonemapped,
// vignetted colour (display-referred linear).
r3d_grade_full :: proc "contextless" (g: R3D_Grade, saturation: f32, rgb: [3]f32) -> [3]f32 {
    lum := rgb.r * 0.299 + rgb.g * 0.587 + rgb.b * 0.114
    c := [3]f32{lum, lum, lum} + (rgb - [3]f32{lum, lum, lum}) * saturation
    return r3d_grade_apply(g, c)
}

// LUT coordinate of a display-linear value (the LUT is indexed in a 1/2.2
// power encoding so the darks get most of the 32 levels).
r3d_lut_encode :: proc "contextless" (v: f32) -> f32 {
    return math.pow(math.clamp(v, 0, 1), 1.0 / 2.2)
}

// Bakes saturation + grade into an n^3 RGB table (r fastest, then g, then b).
r3d_grade_lut_build :: proc(g: R3D_Grade, saturation: f32, n := GL3D_LUT_SIZE, allocator := context.allocator) -> []f32 {
    out := make([]f32, n * n * n * 3, allocator)
    i := 0
    for b in 0 ..< n {
        for gg in 0 ..< n {
            for r in 0 ..< n {
                c := [3]f32{
                    math.pow(f32(r) / f32(n - 1), 2.2),
                    math.pow(f32(gg) / f32(n - 1), 2.2),
                    math.pow(f32(b) / f32(n - 1), 2.2),
                }
                o := r3d_grade_full(g, saturation, c)
                out[i], out[i + 1], out[i + 2] = o[0], o[1], o[2]
                i += 3
            }
        }
    }
    return out
}

// Trilinear lookup into a table from r3d_grade_lut_build (CPU mirror of the
// shader's sampling; used by the tests).
r3d_grade_lut_sample :: proc "contextless" (lut: []f32, n: int, rgb: [3]f32) -> [3]f32 {
    p: [3]f32
    i0, i1: [3]int
    f: [3]f32
    for k in 0 ..< 3 {
        p[k] = r3d_lut_encode(rgb[k]) * f32(n - 1)
        i0[k] = min(int(p[k]), n - 2)
        i1[k] = i0[k] + 1
        f[k] = p[k] - f32(i0[k])
    }
    at :: proc "contextless" (lut: []f32, n, r, g, b: int) -> [3]f32 {
        j := ((b * n + g) * n + r) * 3
        return {lut[j], lut[j + 1], lut[j + 2]}
    }
    o: [3]f32
    for cb in 0 ..< 2 {
        for cg in 0 ..< 2 {
            for cr in 0 ..< 2 {
                w := (cr == 0 ? 1 - f[0] : f[0]) * (cg == 0 ? 1 - f[1] : f[1]) * (cb == 0 ? 1 - f[2] : f[2])
                o += at(lut, n, cr == 0 ? i0[0] : i1[0], cg == 0 ? i0[1] : i1[1], cb == 0 ? i0[2] : i1[2]) * w
            }
        }
    }
    return o
}

// Metered log2 luminance from a log-luminance sample grid: centre-weighted
// histogram, mean of the bins between the low and high percentiles.
r3d_ae_meter :: proc(samples: []f32, w, h: int, a: R3D_Auto_Exposure) -> f32 {
    hist: [GL3D_AE_BINS]f32
    total: f32 = 0
    span := GL3D_AE_LOG_MAX - GL3D_AE_LOG_MIN
    for y in 0 ..< h {
        for x in 0 ..< w {
            v := samples[y * w + x]
            if math.is_nan(v) { continue }
            dx := (f32(x) + 0.5) / f32(w) - 0.5
            dy := (f32(y) + 0.5) / f32(h) - 0.5
            wt := math.exp(-(dx * dx + dy * dy) * 8 * a.center)
            b := int((math.clamp(v, GL3D_AE_LOG_MIN, GL3D_AE_LOG_MAX) - GL3D_AE_LOG_MIN) / span * f32(GL3D_AE_BINS - 1) + 0.5)
            hist[b] += wt
            total += wt
        }
    }
    if total <= 0 { return -2 }
    lo := a.low_percent * total
    hi := a.high_percent * total
    acc: f32 = 0
    sum: f32 = 0
    wsum: f32 = 0
    for b in 0 ..< GL3D_AE_BINS {
        n := hist[b]
        // the part of this bin inside [lo, hi] of the cumulative weight
        take := max(min(acc + n, hi) - max(acc, lo), 0)
        if take > 0 {
            sum += take * (GL3D_AE_LOG_MIN + f32(b) / f32(GL3D_AE_BINS - 1) * span)
            wsum += take
        }
        acc += n
    }
    if wsum <= 0 { return -2 }
    return sum / wsum
}

// One adaptation step toward the metered value (exponential, separate speeds
// for brightening and darkening).
r3d_ae_adapt :: proc "contextless" (current, target, dt: f32, a: R3D_Auto_Exposure) -> f32 {
    speed := target > current ? a.speed_up : a.speed_down
    return current + (target - current) * (1 - math.exp(-dt * speed))
}

// Exposure for an adapted log2 luminance under the auto-exposure settings
// (r.exposure is an extra multiplier: exposure compensation, 1 = none).
r3d_ae_exposure :: proc "contextless" (log_avg: f32, a: R3D_Auto_Exposure) -> f32 {
    ev := r3d_ev100_from_luminance(math.pow(2, log_avg))
    ev = math.clamp(ev, a.ev_min, a.ev_max)
    // r3d_exposure_from_ev100 maps the metered average to 1/9.6; scale to the key
    return r3d_exposure_from_ev100(ev) * a.key * 9.6
}

// ---------------------------------------------------------------------------
// Shaders
// ---------------------------------------------------------------------------

GL3D_AE_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_scene;
uniform vec2 u_cell; // one AE cell in uv
out float frag_lum;
void main() {
    float s = 0.0;
    for (int j = 0; j < 2; j++) {
        for (int i = 0; i < 2; i++) {
            vec2 o = (vec2(i, j) - 0.5) * 0.5 * u_cell;
            vec3 c = texture(u_scene, v_uv + o).rgb;
            float l = dot(c, vec3(0.2126, 0.7152, 0.0722));
            s += log2(max(l, 1e-5));
        }
    }
    frag_lum = s * 0.25;
}
`

// Call of Duty: Advanced Warfare style 13-tap downsample; Karis average on
// the first level (kills single-pixel fireflies from the sun and specular).
GL3D_BLOOM_DOWN_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_tex;
uniform vec2 u_texel; // source texel
uniform float u_karis;
out vec4 frag_color;
vec3 s(float x, float y) { return min(texture(u_tex, v_uv + vec2(x, y) * u_texel).rgb, vec3(64000.0)); }
float kw(vec3 c) { return 1.0 / (1.0 + dot(c, vec3(0.2126, 0.7152, 0.0722))); }
void main() {
    vec3 a = s(-2.0, 2.0), b = s(0.0, 2.0), c = s(2.0, 2.0);
    vec3 d = s(-2.0, 0.0), e = s(0.0, 0.0), f = s(2.0, 0.0);
    vec3 g = s(-2.0, -2.0), h = s(0.0, -2.0), i = s(2.0, -2.0);
    vec3 j = s(-1.0, 1.0), k = s(1.0, 1.0), l = s(-1.0, -1.0), m = s(1.0, -1.0);
    vec3 o;
    if (u_karis > 0.5) {
        vec3 g0 = (j + k + l + m) * 0.25;
        vec3 g1 = (a + b + d + e) * 0.25;
        vec3 g2 = (b + c + e + f) * 0.25;
        vec3 g3 = (d + e + g + h) * 0.25;
        vec3 g4 = (e + f + h + i) * 0.25;
        float w0 = kw(g0) * 0.5, w1 = kw(g1) * 0.125, w2 = kw(g2) * 0.125, w3 = kw(g3) * 0.125, w4 = kw(g4) * 0.125;
        o = (g0 * w0 + g1 * w1 + g2 * w2 + g3 * w3 + g4 * w4) / (w0 + w1 + w2 + w3 + w4);
    } else {
        o = e * 0.125 + (a + c + g + i) * 0.03125 + (b + d + f + h) * 0.0625 + (j + k + l + m) * 0.125;
    }
    frag_color = vec4(max(o, vec3(0.0)), 1.0);
}
`

// 3x3 tent upsample, added onto the next larger level (blend ONE, ONE).
GL3D_BLOOM_UP_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_tex;
uniform vec2 u_texel; // source texel
out vec4 frag_color;
void main() {
    vec2 t = u_texel;
    vec3 c = texture(u_tex, v_uv).rgb * 4.0;
    c += (texture(u_tex, v_uv + vec2(-t.x, 0.0)).rgb + texture(u_tex, v_uv + vec2(t.x, 0.0)).rgb +
          texture(u_tex, v_uv + vec2(0.0, -t.y)).rgb + texture(u_tex, v_uv + vec2(0.0, t.y)).rgb) * 2.0;
    c += texture(u_tex, v_uv + vec2(-t.x, -t.y)).rgb + texture(u_tex, v_uv + vec2(t.x, -t.y)).rgb +
         texture(u_tex, v_uv + vec2(-t.x, t.y)).rgb + texture(u_tex, v_uv + vec2(t.x, t.y)).rgb;
    frag_color = vec4(c / 16.0, 1.0);
}
`

// ---------------------------------------------------------------------------
// GL side
// ---------------------------------------------------------------------------

// Physical camera: fixed exposure from aperture (f-number), shutter (s) and
// ISO; turns auto exposure off.
gl3d_set_camera_exposure :: proc(r: ^GL3D_Renderer, aperture, shutter, iso: f32) {
    r.post.ae.enabled = false
    r.exposure = r3d_exposure_from_ev100(r3d_ev100_from_camera(aperture, shutter, iso))
}

// Auto exposure settings (enabled = false: r.exposure is used as is).
gl3d_set_auto_exposure :: proc(r: ^GL3D_Renderer, a: R3D_Auto_Exposure) {
    was := r.post.ae.enabled
    r.post.ae = r3d_auto_exposure_resolved(a)
    r.post.ae.enabled = a.enabled
    if a.enabled && !was { r.post.ae_snap = true }
}

// Adapt instantly on the next frame (camera cuts, shots). gl3d_taa_reset and
// teleports do this too.
gl3d_exposure_reset :: proc(r: ^GL3D_Renderer) {
    r.post.ae_snap = true
}

// Current metered EV100 (auto exposure) or the EV100 matching r.exposure.
gl3d_current_ev100 :: proc(r: ^GL3D_Renderer) -> f32 {
    if r.post.ae.enabled && r.post.ae_valid { return r3d_ev100_from_luminance(math.pow(2, r.post.ae_log_avg)) }
    return math.log2(R3D_PHOTOMETRIC_SCALE / (1.2 * max(r.exposure, 1e-6)))
}

@(private)
gl3d_post_free_targets :: proc(r: ^GL3D_Renderer) {
    p := &r.post
    for i in 0 ..< GL3D_BLOOM_LEVELS {
        if p.bloom_fbo[i] != 0 { gl.DeleteFramebuffers(1, &p.bloom_fbo[i]) }
        if p.bloom_tex[i] != 0 { gl.DeleteTextures(1, &p.bloom_tex[i]) }
        p.bloom_fbo[i], p.bloom_tex[i] = 0, 0
    }
    p.bloom_levels = 0
    p.bloom_w, p.bloom_h = 0, 0
}

@(private)
gl3d_post_shutdown :: proc(r: ^GL3D_Renderer) {
    p := &r.post
    gl3d_post_free_targets(r)
    if p.ae_fbo != 0 { gl.DeleteFramebuffers(1, &p.ae_fbo) }
    if p.ae_tex != 0 { gl.DeleteTextures(1, &p.ae_tex) }
    if p.ae_pbo[0] != 0 { gl.DeleteBuffers(2, &p.ae_pbo[0]) }
    if p.lut_tex != 0 { gl.DeleteTextures(1, &p.lut_tex) }
    if p.ae_prog != 0 { gl.DeleteProgram(p.ae_prog) }
    if p.bloom_down != 0 { gl.DeleteProgram(p.bloom_down) }
    if p.bloom_up != 0 { gl.DeleteProgram(p.bloom_up) }
    p^ = {}
}

// Six-level bloom from the HDR scene; returns the level-0 texture (half
// resolution) holding the sum of all levels, and the normalisation.
@(private)
gl3d_bloom_chain :: proc(r: ^GL3D_Renderer, scene: u32) -> (tex: u32, norm: f32, ok: bool) {
    p := &r.post
    if p.bloom_failed { return 0, 0, false }
    if p.bloom_down == 0 {
        okd, oku: bool
        p.bloom_down, okd = gl3d_build_program(GL3D_POST_VERT, GL3D_BLOOM_DOWN_FRAG)
        p.bloom_up, oku = gl3d_build_program(GL3D_POST_VERT, GL3D_BLOOM_UP_FRAG)
        if !okd || !oku { report_eprintln("gl3d: bloom chain programs failed; threshold bloom"); p.bloom_failed = true; return 0, 0, false }
        gl.UseProgram(p.bloom_down)
        gl.Uniform1i(gl.GetUniformLocation(p.bloom_down, "u_tex"), 0)
        gl.UseProgram(p.bloom_up)
        gl.Uniform1i(gl.GetUniformLocation(p.bloom_up, "u_tex"), 0)
    }
    if p.bloom_w != r.post_w || p.bloom_h != r.post_h || p.bloom_levels == 0 {
        gl3d_post_free_targets(r)
        w, h := r.post_w, r.post_h
        for i in 0 ..< GL3D_BLOOM_LEVELS {
            if w < 2 || h < 2 { break }
            gl.GenTextures(1, &p.bloom_tex[i])
            gl.BindTexture(gl.TEXTURE_2D, p.bloom_tex[i])
            gl.TexImage2D(gl.TEXTURE_2D, 0, gl.R11F_G11F_B10F, w, h, 0, gl.RGB, gl.FLOAT, nil)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
            gl.GenFramebuffers(1, &p.bloom_fbo[i])
            gl.BindFramebuffer(gl.FRAMEBUFFER, p.bloom_fbo[i])
            gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, p.bloom_tex[i], 0)
            p.bloom_size[i] = {w, h}
            p.bloom_levels = i + 1
            w, h = max(w / 2, 1), max(h / 2, 1)
        }
        gl.BindTexture(gl.TEXTURE_2D, 0)
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
        p.bloom_w, p.bloom_h = r.post_w, r.post_h
        if p.bloom_levels == 0 { p.bloom_failed = true; return 0, 0, false }
    }
    // downsample chain
    gl.UseProgram(p.bloom_down)
    loc_texel := gl.GetUniformLocation(p.bloom_down, "u_texel")
    loc_karis := gl.GetUniformLocation(p.bloom_down, "u_karis")
    gl.ActiveTexture(gl.TEXTURE0)
    src := scene
    src_w, src_h := r.width, r.height
    for i in 0 ..< p.bloom_levels {
        gl.BindFramebuffer(gl.FRAMEBUFFER, p.bloom_fbo[i])
        gl.Viewport(0, 0, p.bloom_size[i].x, p.bloom_size[i].y)
        gl.Uniform2f(loc_texel, 1 / f32(src_w), 1 / f32(src_h))
        gl.Uniform1f(loc_karis, i == 0 ? 1 : 0)
        gl.BindTexture(gl.TEXTURE_2D, src)
        gl3d_draw_fullscreen(r)
        src = p.bloom_tex[i]
        src_w, src_h = p.bloom_size[i].x, p.bloom_size[i].y
    }
    // upsample: level i += tent(level i + 1)
    gl.UseProgram(p.bloom_up)
    loc_up := gl.GetUniformLocation(p.bloom_up, "u_texel")
    gl.Enable(gl.BLEND)
    gl.BlendFunc(gl.ONE, gl.ONE)
    for i := p.bloom_levels - 2; i >= 0; i -= 1 {
        gl.BindFramebuffer(gl.FRAMEBUFFER, p.bloom_fbo[i])
        gl.Viewport(0, 0, p.bloom_size[i].x, p.bloom_size[i].y)
        s := p.bloom_size[i + 1]
        gl.Uniform2f(loc_up, 1 / f32(s.x), 1 / f32(s.y))
        gl.BindTexture(gl.TEXTURE_2D, p.bloom_tex[i + 1])
        gl3d_draw_fullscreen(r)
    }
    gl.Disable(gl.BLEND)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    return p.bloom_tex[0], 1 / f32(p.bloom_levels), true
}

// Meters the HDR scene and updates the exposure for this frame's composite.
@(private)
gl3d_auto_exposure :: proc(r: ^GL3D_Renderer, scene: u32) {
    p := &r.post
    p.exposure_eff = r.exposure
    if !p.ae.enabled || p.ae_failed { return }
    if p.ae_prog == 0 {
        ok: bool
        p.ae_prog, ok = gl3d_build_program(GL3D_POST_VERT, GL3D_AE_FRAG)
        if !ok { report_eprintln("gl3d: auto exposure program failed; fixed exposure"); p.ae_failed = true; return }
        gl.UseProgram(p.ae_prog)
        gl.Uniform1i(gl.GetUniformLocation(p.ae_prog, "u_scene"), 0)
        gl.GenTextures(1, &p.ae_tex)
        gl.BindTexture(gl.TEXTURE_2D, p.ae_tex)
        gl.TexImage2D(gl.TEXTURE_2D, 0, gl.R32F, GL3D_AE_W, GL3D_AE_H, 0, gl.RED, gl.FLOAT, nil)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
        gl.BindTexture(gl.TEXTURE_2D, 0)
        gl.GenFramebuffers(1, &p.ae_fbo)
        gl.BindFramebuffer(gl.FRAMEBUFFER, p.ae_fbo)
        gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, p.ae_tex, 0)
        gl.GenBuffers(2, &p.ae_pbo[0])
        for i in 0 ..< 2 {
            gl.BindBuffer(gl.PIXEL_PACK_BUFFER, p.ae_pbo[i])
            gl.BufferData(gl.PIXEL_PACK_BUFFER, GL3D_AE_W * GL3D_AE_H * 4, nil, gl.STREAM_READ)
        }
        gl.BindBuffer(gl.PIXEL_PACK_BUFFER, 0)
        p.ae_snap = true
    }
    gl.BindFramebuffer(gl.FRAMEBUFFER, p.ae_fbo)
    gl.Viewport(0, 0, GL3D_AE_W, GL3D_AE_H)
    gl.UseProgram(p.ae_prog)
    gl.Uniform2f(gl.GetUniformLocation(p.ae_prog, "u_cell"), 1.0 / GL3D_AE_W, 1.0 / GL3D_AE_H)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, scene)
    gl3d_draw_fullscreen(r)

    now := time.tick_now()
    dt := p.ae_tick == {} ? f32(0) : f32(time.duration_seconds(time.tick_diff(p.ae_tick, now)))
    p.ae_tick = now
    dt = math.clamp(dt, 0, 0.1)

    samples: [GL3D_AE_W * GL3D_AE_H]f32
    have := false
    gl.ReadBuffer(gl.COLOR_ATTACHMENT0)
    if p.ae_snap || !p.ae_valid {
        gl.PixelStorei(gl.PACK_ALIGNMENT, 4)
        gl.ReadPixels(0, 0, GL3D_AE_W, GL3D_AE_H, gl.RED, gl.FLOAT, &samples[0])
        have = true
        p.ae_pending = false
    } else {
        cur := p.ae_frame & 1
        gl.BindBuffer(gl.PIXEL_PACK_BUFFER, p.ae_pbo[cur])
        gl.ReadPixels(0, 0, GL3D_AE_W, GL3D_AE_H, gl.RED, gl.FLOAT, nil)
        if p.ae_pending {
            gl.BindBuffer(gl.PIXEL_PACK_BUFFER, p.ae_pbo[1 - cur])
            ptr := gl.MapBufferRange(gl.PIXEL_PACK_BUFFER, 0, GL3D_AE_W * GL3D_AE_H * 4, gl.MAP_READ_BIT)
            if ptr != nil {
                src := ([^]f32)(ptr)
                for i in 0 ..< GL3D_AE_W * GL3D_AE_H { samples[i] = src[i] }
                gl.UnmapBuffer(gl.PIXEL_PACK_BUFFER)
                have = true
            }
        }
        gl.BindBuffer(gl.PIXEL_PACK_BUFFER, 0)
        p.ae_pending = true
        p.ae_frame += 1
    }
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    if have {
        target := r3d_ae_meter(samples[:], GL3D_AE_W, GL3D_AE_H, p.ae)
        p.ae_log_avg = (p.ae_snap || !p.ae_valid) ? target : r3d_ae_adapt(p.ae_log_avg, target, dt, p.ae)
        p.ae_valid = true
        p.ae_snap = false
    }
    if p.ae_valid { p.exposure_eff = r3d_ae_exposure(p.ae_log_avg, p.ae) * r.exposure }
}

// (Re)builds the 3D grade LUT when the grade or saturation changed.
@(private)
gl3d_grade_lut :: proc(r: ^GL3D_Renderer) -> u32 {
    p := &r.post
    if p.lut_built && p.lut_grade == r.grade && p.lut_sat == r.saturation { return p.lut_tex }
    data := r3d_grade_lut_build(r.grade, r.saturation, GL3D_LUT_SIZE, context.temp_allocator)
    if p.lut_tex == 0 { gl.GenTextures(1, &p.lut_tex) }
    gl.BindTexture(gl.TEXTURE_3D, p.lut_tex)
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 4)
    gl.TexImage3D(gl.TEXTURE_3D, 0, gl.RGB16F, GL3D_LUT_SIZE, GL3D_LUT_SIZE, GL3D_LUT_SIZE, 0, gl.RGB, gl.FLOAT, raw_data(data))
    gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_R, gl.CLAMP_TO_EDGE)
    gl.BindTexture(gl.TEXTURE_3D, 0)
    p.lut_grade = r.grade
    p.lut_sat = r.saturation
    p.lut_built = true
    return p.lut_tex
}
