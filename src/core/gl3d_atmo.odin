package voidengine

// ============================================================================
// gl3d_atmo: physically based sky (rendering roadmap Phase 3b), after Hillaire,
// "A Scalable and Production Ready Sky and Atmosphere Rendering Technique"
// (EGSR 2020). Earth-like atmosphere in kilometres: Rayleigh, Mie and an
// ozone tent layer.
//   transmittance LUT (256 x 64, once)   optical depth to the top of the
//                                        atmosphere, Bruneton parametrisation
//   multiscatter LUT (32 x 32, once)     Psi = L2 / (1 - f_ms): the infinite
//                                        series of isotropic bounces
//   sky-view LUT (192 x 108, per frame)  in-scattered radiance per unit solar
//                                        illuminance around the camera, latitude
//                                        packed towards the horizon
// All three are fragment passes, so the sky also runs on the GL 3.3 path.
// env_sky (gl3d_env.odin) blends the art-directed gradient towards it with
// R3D_Env_Settings.atmo_blend; the height fog takes its colour from env_sky,
// so the haze follows the sky. The sun disc stays art-directed.
// ============================================================================

import "core:fmt"
import "core:math"
import gl "vendor:OpenGL"

GL3D_ENV_SKYVIEW_UNIT :: 12

R3D_ATMO_GROUND_KM :: f32(6360)
R3D_ATMO_TOP_KM :: f32(6460)
R3D_ATMO_RAYLEIGH :: [3]f32{5.802e-3, 13.558e-3, 33.1e-3} // scattering per km at sea level
R3D_ATMO_RAYLEIGH_H :: f32(8)
R3D_ATMO_MIE_SCAT :: f32(3.996e-3)
R3D_ATMO_MIE_EXT :: f32(4.44e-3)
R3D_ATMO_MIE_H :: f32(1.2)
R3D_ATMO_OZONE :: [3]f32{0.650e-3, 1.881e-3, 0.085e-3} // absorption at the 25 km peak

GL3D_ATMO_TRANS_W :: 256
GL3D_ATMO_TRANS_H :: 64
GL3D_ATMO_MS :: 32
GL3D_ATMO_SKY_W :: 192
GL3D_ATMO_SKY_H :: 108

GL3D_Atmo :: struct {
    trans_tex, ms_tex, sky_tex: u32,
    fbo:                        u32,
    trans_prog, ms_prog, sky_prog: u32,
    ready, failed:              bool,
}

GL3D_ATMO_COMMON :: `
const float AT_PI = 3.14159265;
const float AT_RG = 6360.0;
const float AT_RT = 6460.0;
const vec3 AT_RAY = vec3(5.802e-3, 13.558e-3, 33.1e-3);
const float AT_MIE_S = 3.996e-3;
const float AT_MIE_E = 4.44e-3;
const vec3 AT_OZONE = vec3(0.650e-3, 1.881e-3, 0.085e-3);
void at_medium(float h, out vec3 sr, out float sm, out vec3 ext) {
    float dr = exp(-h / 8.0);
    float dm = exp(-h / 1.2);
    float doz = max(0.0, 1.0 - abs(h - 25.0) / 15.0);
    sr = AT_RAY * dr;
    sm = AT_MIE_S * dm;
    ext = sr + AT_MIE_E * dm + AT_OZONE * doz;
}
// distance along rd from ro to the sphere of radius R (largest root when inside), -1 on a miss
float at_sphere(vec3 ro, vec3 rd, float R) {
    float b = dot(ro, rd);
    float c = dot(ro, ro) - R * R;
    float d = b * b - c;
    if (d < 0.0) return -1.0;
    float s = sqrt(d);
    float t0 = -b - s, t1 = -b + s;
    if (t0 > 0.0) return t0;
    return t1 > 0.0 ? t1 : -1.0;
}
vec2 at_trans_uv(float r, float mu) {
    float H = sqrt(AT_RT * AT_RT - AT_RG * AT_RG);
    float rho = sqrt(max(r * r - AT_RG * AT_RG, 0.0));
    float disc = r * r * (mu * mu - 1.0) + AT_RT * AT_RT;
    float d = max(0.0, -r * mu + sqrt(max(disc, 0.0)));
    float dmin = AT_RT - r, dmax = rho + H;
    return vec2((d - dmin) / max(dmax - dmin, 1e-4), rho / H);
}
`

GL3D_ATMO_TRANS_FRAG :: "#version 330 core\n" + GL3D_ATMO_COMMON + `
in vec2 v_uv;
out vec4 frag_color;
void main() {
    float H = sqrt(AT_RT * AT_RT - AT_RG * AT_RG);
    float rho = H * v_uv.y;
    float r = sqrt(rho * rho + AT_RG * AT_RG);
    float dmin = AT_RT - r, dmax = rho + H;
    float d = dmin + v_uv.x * (dmax - dmin);
    float mu = d == 0.0 ? 1.0 : clamp((H * H - rho * rho - d * d) / (2.0 * r * d), -1.0, 1.0);
    vec3 ro = vec3(0.0, r, 0.0);
    vec3 rd = vec3(sqrt(max(1.0 - mu * mu, 0.0)), mu, 0.0);
    float len = at_sphere(ro, rd, AT_RT);
    vec3 od = vec3(0.0);
    const int N = 40;
    for (int i = 0; i < N; i++) {
        vec3 p = ro + rd * (len * (float(i) + 0.5) / float(N));
        vec3 sr, ext; float sm;
        at_medium(length(p) - AT_RG, sr, sm, ext);
        od += ext;
    }
    frag_color = vec4(exp(-od * len / float(N)), 1.0);
}
`

// sun transmittance from point p (|p| = r) towards the sun; 0 in the earth's shadow
GL3D_ATMO_SUN_T :: `
uniform sampler2D u_trans;
vec3 at_sun_t(vec3 p, vec3 sun) {
    float r = length(p);
    vec3 up = p / r;
    float mu = dot(up, sun);
    if (at_sphere(p, sun, AT_RG) > 0.0) return vec3(0.0);
    return texture(u_trans, at_trans_uv(r, mu)).rgb;
}
`

GL3D_ATMO_MS_FRAG :: "#version 330 core\n" + GL3D_ATMO_COMMON + GL3D_ATMO_SUN_T + `
in vec2 v_uv;
out vec4 frag_color;
const float GROUND_ALBEDO = 0.3;
void main() {
    float smu = v_uv.x * 2.0 - 1.0;
    float r = AT_RG + max(v_uv.y, 1e-3) * (AT_RT - AT_RG);
    vec3 ro = vec3(0.0, r, 0.0);
    vec3 sun = vec3(sqrt(max(1.0 - smu * smu, 0.0)), smu, 0.0);
    vec3 L2 = vec3(0.0), fms = vec3(0.0);
    const int NT = 8, NP = 8, NS = 20;
    for (int i = 0; i < NT; i++) {
        float th = AT_PI * (float(i) + 0.5) / float(NT);
        for (int j = 0; j < NP; j++) {
            float ph = 2.0 * AT_PI * (float(j) + 0.5) / float(NP);
            vec3 rd = vec3(sin(th) * cos(ph), cos(th), sin(th) * sin(ph));
            float w = sin(th) * (AT_PI / float(NT)) * (2.0 * AT_PI / float(NP)) / (4.0 * AT_PI);
            float tg = at_sphere(ro, rd, AT_RG);
            float tmax = tg > 0.0 ? tg : at_sphere(ro, rd, AT_RT);
            float dt = tmax / float(NS);
            vec3 T = vec3(1.0), Lc = vec3(0.0), fc = vec3(0.0);
            for (int k = 0; k < NS; k++) {
                vec3 p = ro + rd * (dt * (float(k) + 0.5));
                vec3 sr, ext; float sm;
                at_medium(length(p) - AT_RG, sr, sm, ext);
                vec3 S = sr + vec3(sm);
                vec3 st = exp(-ext * dt);
                vec3 e = max(ext, vec3(1e-7));
                Lc += T * (S * at_sun_t(p, sun) / (4.0 * AT_PI)) * (1.0 - st) / e;
                fc += T * S * (1.0 - st) / e;
                T *= st;
            }
            if (tg > 0.0) {
                vec3 pg = ro + rd * tg;
                vec3 n = normalize(pg);
                Lc += T * at_sun_t(pg + n * 1e-3, sun) * max(dot(n, sun), 0.0) * GROUND_ALBEDO / AT_PI;
            }
            L2 += Lc * w;
            fms += fc * w;
        }
    }
    frag_color = vec4(L2 / max(1.0 - fms, vec3(1e-3)), 1.0);
}
`

GL3D_ATMO_SKY_FRAG :: "#version 330 core\n" + GL3D_ATMO_COMMON + GL3D_ATMO_SUN_T + `
in vec2 v_uv;
uniform sampler2D u_ms;
uniform float u_cam_km;  // camera altitude above the ground sphere
uniform float u_sun_el;  // sun elevation (radians)
out vec4 frag_color;
void main() {
    float c = v_uv.y * 2.0 - 1.0;
    float lat = sign(c) * c * c * AT_PI * 0.5;
    float az = v_uv.x * AT_PI;
    vec3 rd = vec3(cos(lat) * cos(az), sin(lat), cos(lat) * sin(az));
    vec3 sun = vec3(cos(u_sun_el), sin(u_sun_el), 0.0);
    vec3 ro = vec3(0.0, AT_RG + max(u_cam_km, 0.01), 0.0);
    float tg = at_sphere(ro, rd, AT_RG);
    float tmax = tg > 0.0 ? tg : at_sphere(ro, rd, AT_RT);
    float mu = dot(rd, sun);
    float pr = 3.0 / (16.0 * AT_PI) * (1.0 + mu * mu);
    const float g = 0.8;
    float pm = 3.0 / (8.0 * AT_PI) * (1.0 - g * g) * (1.0 + mu * mu) / ((2.0 + g * g) * pow(max(1.0 + g * g - 2.0 * g * mu, 1e-4), 1.5));
    const int N = 32;
    vec3 T = vec3(1.0), L = vec3(0.0);
    float t0 = 0.0;
    for (int i = 0; i < N; i++) {
        float f = (float(i) + 1.0) / float(N);
        float t1 = tmax * f * f;
        float dt = t1 - t0;
        vec3 p = ro + rd * (0.5 * (t0 + t1));
        float h = length(p) - AT_RG;
        vec3 sr, ext; float sm;
        at_medium(h, sr, sm, ext);
        vec3 st = at_sun_t(p, sun);
        float szen = dot(normalize(p), sun);
        vec3 ms = texture(u_ms, vec2(szen * 0.5 + 0.5, clamp(h / (AT_RT - AT_RG), 0.0, 1.0))).rgb;
        vec3 S = sr * (st * pr + ms) + sm * (st * pm + ms);
        vec3 tr = exp(-ext * dt);
        L += T * S * (1.0 - tr) / max(ext, vec3(1e-7));
        T *= tr;
        t0 = t1;
    }
    frag_color = vec4(L, 1.0);
}
`

// Sampling the sky-view LUT (part of GL3D_ENV_FUNCS): radiance per unit solar
// illuminance towards dir for a sun towards L.
GL3D_ATMO_LOOKUP_GLSL :: `
vec3 env_atmo_sky(vec3 dir, vec3 L) {
    vec2 dh = dir.xz, sh = L.xz;
    float dl = length(dh), sl = length(sh);
    float caz = (dl > 1e-4 && sl > 1e-4) ? dot(dh / dl, sh / sl) : 1.0;
    float az = acos(clamp(caz, -1.0, 1.0));
    float lat = asin(clamp(dir.y, -1.0, 1.0));
    float c = sign(lat) * sqrt(abs(lat) / (ENV_PI * 0.5));
    // half-texel inset keeps the bilinear lookup inside the hemisphere halves
    vec2 uv = vec2(az / ENV_PI, c * 0.5 + 0.5);
    uv = clamp(uv, vec2(0.5 / 192.0, 0.5 / 108.0), vec2(1.0 - 0.5 / 192.0, 1.0 - 0.5 / 108.0));
    return texture(u_skyview, uv).rgb;
}
`

@(private="file")
gl3d_atmo_target :: proc(w, h: i32) -> u32 {
    t: u32
    gl.GenTextures(1, &t)
    gl.BindTexture(gl.TEXTURE_2D, t)
    gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA16F, w, h, 0, gl.RGBA, gl.FLOAT, nil)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    return t
}

@(private="file")
gl3d_atmo_draw_into :: proc(r: ^GL3D_Renderer, A: ^GL3D_Atmo, tex: u32, w, h: i32) {
    gl.BindFramebuffer(gl.FRAMEBUFFER, A.fbo)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0)
    gl.Viewport(0, 0, w, h)
    gl3d_draw_fullscreen(r)
}

// Build the programs and the two static LUTs. False (sky stays analytic) on failure.
@(private)
gl3d_atmo_init :: proc(r: ^GL3D_Renderer, A: ^GL3D_Atmo) -> bool {
    if A.ready { return true }
    if A.failed { return false }
    ok1, ok2, ok3: bool
    A.trans_prog, ok1 = gl3d_build_program(GL3D_POST_VERT, GL3D_ATMO_TRANS_FRAG)
    A.ms_prog, ok2 = gl3d_build_program(GL3D_POST_VERT, GL3D_ATMO_MS_FRAG)
    A.sky_prog, ok3 = gl3d_build_program(GL3D_POST_VERT, GL3D_ATMO_SKY_FRAG)
    if !ok1 || !ok2 || !ok3 {
        report_eprintln("gl3d_atmo: programs failed, analytic sky")
        A.failed = true
        return false
    }
    A.trans_tex = gl3d_atmo_target(GL3D_ATMO_TRANS_W, GL3D_ATMO_TRANS_H)
    A.ms_tex = gl3d_atmo_target(GL3D_ATMO_MS, GL3D_ATMO_MS)
    A.sky_tex = gl3d_atmo_target(GL3D_ATMO_SKY_W, GL3D_ATMO_SKY_H)
    gl.GenFramebuffers(1, &A.fbo)

    prev_fbo: i32
    vp: [4]i32
    gl.GetIntegerv(gl.FRAMEBUFFER_BINDING, &prev_fbo)
    gl.GetIntegerv(gl.VIEWPORT, &vp[0])
    gl.Disable(gl.DEPTH_TEST)
    gl.Disable(gl.BLEND)
    gl.UseProgram(A.trans_prog)
    gl3d_atmo_draw_into(r, A, A.trans_tex, GL3D_ATMO_TRANS_W, GL3D_ATMO_TRANS_H)
    gl.UseProgram(A.ms_prog)
    gl.Uniform1i(gl.GetUniformLocation(A.ms_prog, "u_trans"), 0)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, A.trans_tex)
    gl3d_atmo_draw_into(r, A, A.ms_tex, GL3D_ATMO_MS, GL3D_ATMO_MS)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.UseProgram(A.sky_prog)
    gl.Uniform1i(gl.GetUniformLocation(A.sky_prog, "u_trans"), 0)
    gl.Uniform1i(gl.GetUniformLocation(A.sky_prog, "u_ms"), 1)
    gl.UseProgram(0)
    gl.BindFramebuffer(gl.FRAMEBUFFER, u32(prev_fbo))
    gl.Viewport(vp[0], vp[1], vp[2], vp[3])
    gl.Enable(gl.DEPTH_TEST)
    A.ready = true
    return true
}

// Re-render the sky-view LUT for the camera altitude (km) and the sun direction
// (towards the sun, world space, y up) and bind it on GL3D_ENV_SKYVIEW_UNIT.
@(private)
gl3d_atmo_update :: proc(r: ^GL3D_Renderer, A: ^GL3D_Atmo, cam_km: f32, to_sun: [3]f32) -> bool {
    if !gl3d_atmo_init(r, A) { return false }
    prev_fbo: i32
    vp: [4]i32
    gl.GetIntegerv(gl.FRAMEBUFFER_BINDING, &prev_fbo)
    gl.GetIntegerv(gl.VIEWPORT, &vp[0])
    depth_on := gl.IsEnabled(gl.DEPTH_TEST)
    blend_on := gl.IsEnabled(gl.BLEND)
    gl.Disable(gl.DEPTH_TEST)
    gl.Disable(gl.BLEND)
    l := math.sqrt(to_sun.x * to_sun.x + to_sun.y * to_sun.y + to_sun.z * to_sun.z)
    el := l > 0 ? math.asin(max(min(to_sun.y / l, 1), -1)) : 0
    gl.UseProgram(A.sky_prog)
    gl.Uniform1f(gl.GetUniformLocation(A.sky_prog, "u_cam_km"), cam_km)
    gl.Uniform1f(gl.GetUniformLocation(A.sky_prog, "u_sun_el"), el)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, A.trans_tex)
    gl.ActiveTexture(gl.TEXTURE1)
    gl.BindTexture(gl.TEXTURE_2D, A.ms_tex)
    gl3d_atmo_draw_into(r, A, A.sky_tex, GL3D_ATMO_SKY_W, GL3D_ATMO_SKY_H)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.UseProgram(0)
    gl.BindFramebuffer(gl.FRAMEBUFFER, u32(prev_fbo))
    gl.Viewport(vp[0], vp[1], vp[2], vp[3])
    if depth_on { gl.Enable(gl.DEPTH_TEST) }
    if blend_on { gl.Enable(gl.BLEND) }
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_SKYVIEW_UNIT)
    gl.BindTexture(gl.TEXTURE_2D, A.sky_tex)
    gl.ActiveTexture(gl.TEXTURE0)
    return true
}

@(private)
gl3d_atmo_free :: proc(A: ^GL3D_Atmo) {
    for t in ([]^u32{&A.trans_tex, &A.ms_tex, &A.sky_tex}) { if t^ != 0 { gl.DeleteTextures(1, t) } }
    if A.fbo != 0 { gl.DeleteFramebuffers(1, &A.fbo) }
    for p in ([]u32{A.trans_prog, A.ms_prog, A.sky_prog}) { if p != 0 { gl.DeleteProgram(p) } }
    A^ = {}
}

// ---- CPU mirrors (tests, tools) ----

// Transmittance LUT coordinates for radius r (km) and view zenith cosine mu.
r3d_atmo_trans_uv :: proc "contextless" (r, mu: f32) -> [2]f32 {
    RG, RT := R3D_ATMO_GROUND_KM, R3D_ATMO_TOP_KM
    H := math.sqrt(RT * RT - RG * RG)
    rho := math.sqrt(max(r * r - RG * RG, 0))
    disc := r * r * (mu * mu - 1) + RT * RT
    d := max(0, -r * mu + math.sqrt(max(disc, 0)))
    dmin, dmax := RT - r, rho + H
    return {(d - dmin) / max(dmax - dmin, 1e-4), rho / H}
}

// Inverse of r3d_atmo_trans_uv: (r km, mu).
r3d_atmo_trans_params :: proc "contextless" (uv: [2]f32) -> (r, mu: f32) {
    RG, RT := R3D_ATMO_GROUND_KM, R3D_ATMO_TOP_KM
    H := math.sqrt(RT * RT - RG * RG)
    rho := H * uv.y
    r = math.sqrt(rho * rho + RG * RG)
    dmin, dmax := RT - r, rho + H
    d := dmin + uv.x * (dmax - dmin)
    mu = d == 0 ? 1 : max(min((H * H - rho * rho - d * d) / (2 * r * d), 1), -1)
    return
}

// Transmittance from altitude h (km) along zenith cosine mu to the top of the
// atmosphere (the same 40-step midpoint march as the LUT shader).
r3d_atmo_transmittance :: proc "contextless" (h, mu: f32) -> [3]f32 {
    r := R3D_ATMO_GROUND_KM + h
    s := math.sqrt(max(1 - mu * mu, 0))
    // distance to the top sphere from (0, r, 0) along (s, mu, 0)
    b := r * mu
    c := r * r - R3D_ATMO_TOP_KM * R3D_ATMO_TOP_KM
    l := -b + math.sqrt(max(b * b - c, 0))
    N :: 40
    od: [3]f32
    ray, oz := R3D_ATMO_RAYLEIGH, R3D_ATMO_OZONE
    for i in 0 ..< N {
        t := l * (f32(i) + 0.5) / N
        px, py := s * t, r + mu * t
        hh := math.sqrt(px * px + py * py) - R3D_ATMO_GROUND_KM
        dr := math.exp(-hh / R3D_ATMO_RAYLEIGH_H)
        dm := math.exp(-hh / R3D_ATMO_MIE_H)
        doz := max(0, 1 - abs(hh - 25) / 15)
        for k in 0 ..< 3 { od[k] += ray[k] * dr + R3D_ATMO_MIE_EXT * dm + oz[k] * doz }
    }
    return {math.exp(-od[0] * l / N), math.exp(-od[1] * l / N), math.exp(-od[2] * l / N)}
}
