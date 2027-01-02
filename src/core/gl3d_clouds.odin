package voidengine

// ============================================================================
// gl3d_clouds: volumetric clouds (rendering roadmap Phase 3c), in the spirit
// of Schneider, "The Real-time Volumetric Cloudscapes of Horizon Zero Dawn"
// (2015):
//   noise    a tileable 64^3 3D texture generated once on the CPU: R = Perlin-
//            Worley (billowy base shape), G = Worley fbm (detail erosion), and a
//            tileable 256^2 weather map (coverage) over 24 km
//   march    a fragment pass at half width x half height: 48 steps through the
//            cloud slab with a 6-step light march towards the sun (Beer plus
//            powder), dual-lobe HG phase, sky ambient from env_sky, a per-frame
//            jitter and temporal accumulation reprojected by view direction
//   apply    over sky pixels of the scene target: scene * T + in-scatter
//   shadows  env_shadow multiplies the cascades by the cloud transmittance
//            along the sun ray from the weather map (env_cloud_shadow), so
//            terrain, props and characters darken under clouds
// Settings live in R3D_Env_Settings.cloud_* (cloud_coverage 0 = off). A
// fragment pipeline, so the GL 3.3 path gets clouds too.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import gl "vendor:OpenGL"

GL3D_ENV_CLOUD_UNIT :: 13
GL3D_CLOUD_NOISE :: 64
GL3D_CLOUD_WEATHER :: 256
GL3D_CLOUD_NOISE_SCALE :: f32(3000) // metres per base-noise tile
GL3D_CLOUD_WEATHER_SCALE :: f32(24000) // metres per weather tile

GL3D_Clouds :: struct {
    noise_tex, weather_tex: u32,
    hist:                   [2]u32,
    fbo:                    u32,
    w, h:                   i32,
    cur:                    int,
    prog, apply_prog:       u32,
    failed, valid:          bool,
    frame:                  u32,
    prev_vp:                linalg.Matrix4f32,
    // copied from R3D_Env_Settings by gl3d_env_update
    coverage, density, base, thickness, wind_x, wind_z: f32,
}

GL3D_CLOUD_COMMON :: `
uniform sampler2D u_cloud_weather;
float cl_remap(float v, float a, float b, float c, float d) { return c + (v - a) * (d - c) / max(b - a, 1e-5); }
// the weather map remapped by the coverage setting: 0..1
float cl_cover(float wm) { return clamp(cl_remap(wm, 1.0 - e_cloud.x, 1.0, 0.0, 1.0), 0.0, 1.0); }
// coverage at world xz
float cl_coverage(vec2 xz) { return cl_cover(texture(u_cloud_weather, (xz + e_cloud2.xy) / 24000.0).r); }
`

// Cloud shadow (inside GL3D_ENV_FUNCS): transmittance along the sun ray
// through the middle of the slab, from the coverage alone.
GL3D_CLOUD_SHADOW_GLSL :: GL3D_CLOUD_COMMON + `
float env_cloud_shadow(vec3 p) {
    if (e_cloud.x <= 0.0) return 1.0;
    vec3 L = normalize(-u_sun_dir.xyz);
    if (L.y <= 0.02) return 1.0;
    float mid = e_cloud.z + e_cloud.w * 0.5;
    vec3 q = p + L * ((mid - p.y) / L.y);
    float c = cl_coverage(q.xz);
    // optical depth through the slab at this coverage, softened (no detail noise)
    return mix(1.0, exp(-c * e_cloud.y * e_cloud.w * 0.004 / L.y), e_cloud2.z);
}
`

GL3D_CLOUD_FRAG :: "#version 330 core\n" + GL3D_PBR_FRAME_BLOCK + GL3D_ENV_BLOCK + GL3D_ENV_FUNCS + `
in vec2 v_uv;
uniform sampler3D u_cloud_noise;
uniform sampler2D u_hist;
uniform mat4 u_inv_vp;
uniform mat4 u_prev_vp;
uniform float u_hist_w;
uniform float u_jitter;
uniform vec3 u_wind3;
out vec4 frag_color;

// gx, gy: how p moves per pixel. The march leaves its loops and returns early
// pixel by pixel, where a texture's own mip choice is undefined.
float cl_density(vec3 p, vec3 gx, vec3 gy, bool detail) {
    float h = (p.y - e_cloud.z) / e_cloud.w;
    if (h <= 0.0 || h >= 1.0) return 0.0;
    float wm = textureGrad(u_cloud_weather, (p.xz + e_cloud2.xy) / 24000.0, gx.xz / 24000.0, gy.xz / 24000.0).r;
    float cov = cl_cover(wm);
    if (cov <= 0.0) return 0.0;
    // cumulus profile: sharp base, rounded top, taller where coverage is high
    float grad = smoothstep(0.0, 0.12, h) * smoothstep(min(0.45 + cov * 0.55, 1.0), 0.3, h);
    vec4 n = textureGrad(u_cloud_noise, (p + u_wind3) / 3000.0, gx / 3000.0, gy / 3000.0);
    float base = cl_remap(n.r * grad, 1.0 - cov, 1.0, 0.0, 1.0);
    if (base <= 0.0) return 0.0;
    if (detail) {
        float dn = textureGrad(u_cloud_noise, (p + u_wind3 * 2.0) / 700.0, gx / 700.0, gy / 700.0).g;
        base = cl_remap(base, mix(dn, 1.0 - dn, clamp(h * 4.0, 0.0, 1.0)) * 0.45, 1.0, 0.0, 1.0);
    }
    return max(base, 0.0) * e_cloud.y;
}

float cl_hg(float mu, float g) {
    return (1.0 - g * g) / (4.0 * ENV_PI * pow(max(1.0 + g * g - 2.0 * g * mu, 1e-4), 1.5));
}

void main() {
    vec4 far_pt = u_inv_vp * vec4(v_uv * 2.0 - 1.0, 1.0, 1.0);
    vec3 ro = u_camera_pos.xyz;
    vec3 rd = normalize(far_pt.xyz / far_pt.w - ro);
    vec4 res = vec4(0.0, 0.0, 0.0, 1.0);
    float b0 = e_cloud.z, b1 = e_cloud.z + e_cloud.w;
    float t0 = -1.0, t1 = -1.0;
    if (ro.y < b0) {
        if (rd.y > 0.01) { t0 = (b0 - ro.y) / rd.y; t1 = (b1 - ro.y) / rd.y; }
    } else if (ro.y > b1) {
        if (rd.y < -0.01) { t0 = (b1 - ro.y) / rd.y; t1 = (b0 - ro.y) / rd.y; }
    } else {
        t0 = 0.0; t1 = rd.y > 0.0 ? (b1 - ro.y) / max(rd.y, 1e-3) : (b0 - ro.y) / min(rd.y, -1e-3);
    }
    t1 = min(t1, t0 + 8000.0);
    // the march's first and last points per pixel, taken where every pixel gets here
    vec3 gx0 = dFdx(rd * t0), gy0 = dFdy(rd * t0), gx1 = dFdx(rd * t1), gy1 = dFdy(rd * t1);
    if (t0 >= 0.0 && t0 < 40000.0) {
        const int N = 48;
        float dt = (t1 - t0) / float(N);
        vec3 L = normalize(-u_sun_dir.xyz);
        float mu = dot(rd, L);
        float phase = mix(cl_hg(mu, 0.6), cl_hg(mu, -0.25), 0.3);
        vec3 amb_top = env_sky(vec3(0.0, 1.0, 0.0), false);
        vec3 amb_bot = env_sky(normalize(vec3(1.0, 0.08, 0.0)), false) * 0.5;
        vec3 sun = u_sun_color.rgb * e_cloud2.w;
        vec3 S = vec3(0.0);
        float T = 1.0;
        for (int i = 0; i < N; i++) {
            vec3 p = ro + rd * (t0 + dt * (float(i) + u_jitter));
            float at = (float(i) + u_jitter) / float(N);
            vec3 gx = mix(gx0, gx1, at), gy = mix(gy0, gy1, at);
            float d = cl_density(p, gx, gy, true);
            if (d <= 0.0) continue;
            // light march towards the sun
            float od = 0.0;
            for (int k = 0; k < 6; k++) {
                float sl = 60.0 * float(k + 1) * float(k + 1);
                od += cl_density(p + L * sl, gx, gy, false) * 60.0 * float(2 * k + 1);
            }
            // multiple scattering as three octaves of softer, weaker extinction (Wrenninge 2013)
            float beer = exp(-od * 0.0025) + 0.5 * exp(-od * 0.0025 * 0.25) + 0.25 * exp(-od * 0.0025 * 0.0625);
            float powder = 1.0 - exp(-od * 0.006);
            float h = clamp((p.y - b0) / (b1 - b0), 0.0, 1.0);
            vec3 lum = sun * phase * beer * mix(1.0, powder, 0.6) * 4.0 + mix(amb_bot, amb_top, h) * 0.8;
            float sig = d * 0.004;
            float st = exp(-sig * dt);
            S += T * lum * (1.0 - st);
            T *= st;
            if (T < 0.01) break;
        }
        // haze the far clouds into the sky
        float fade = exp(-t0 / 22000.0);
        res = vec4(S * fade, mix(1.0, T, fade));
    }
    // temporal accumulation, reprojected by view direction (the clouds are far)
    vec4 pc = u_prev_vp * vec4(ro + rd * 10000.0, 1.0);
    vec2 puv = pc.xy / pc.w * 0.5 + 0.5;
    if (u_hist_w > 0.0 && pc.w > 0.0 && all(greaterThan(puv, vec2(0.0))) && all(lessThan(puv, vec2(1.0)))) {
        res = mix(res, texture(u_hist, puv), u_hist_w);
    }
    frag_color = res;
}
`

GL3D_CLOUD_APPLY_FRAG :: "#version 330 core\n" + `
in vec2 v_uv;
uniform sampler2D u_cloud;
uniform sampler2D u_depth;
out vec4 frag_color;
void main() {
    if (texture(u_depth, v_uv).r < 0.99999) discard;
    frag_color = texture(u_cloud, v_uv); // blend ONE, SRC_ALPHA: scene * T + in-scatter
}
`

// ---- CPU noise (tileable) ----

@(private="file")
cl_hash :: proc "contextless" (x, y, z: i32, seed: u32) -> u32 {
    h := u32(x) * 0x8da6b343 ~ u32(y) * 0xd8163841 ~ u32(z) * 0xcb1ab31f ~ seed * 0x165667b1
    h ~= h >> 13
    h *= 0x5bd1e995
    h ~= h >> 15
    return h
}

@(private="file")
cl_rand :: proc "contextless" (x, y, z: i32, seed: u32) -> f32 {
    return f32(cl_hash(x, y, z, seed) & 0xffffff) / f32(0x1000000)
}

@(private="file")
cl_wrap :: proc "contextless" (i, n: i32) -> i32 { return ((i % n) + n) % n }

// Tileable gradient noise in [-1, 1] at p (unit cube), `period` cells per tile.
@(private="file")
cl_perlin :: proc "contextless" (p: [3]f32, period: i32, seed: u32) -> f32 {
    q := p * f32(period)
    i := [3]i32{i32(math.floor(q.x)), i32(math.floor(q.y)), i32(math.floor(q.z))}
    f := q - [3]f32{f32(i.x), f32(i.y), f32(i.z)}
    u := f * f * f * (f * (f * 6 - 15) + 10)
    grad :: proc "contextless" (h: u32, d: [3]f32) -> f32 {
        switch h % 12 {
        case 0: return d.x + d.y
        case 1: return -d.x + d.y
        case 2: return d.x - d.y
        case 3: return -d.x - d.y
        case 4: return d.x + d.z
        case 5: return -d.x + d.z
        case 6: return d.x - d.z
        case 7: return -d.x - d.z
        case 8: return d.y + d.z
        case 9: return -d.y + d.z
        case 10: return d.y - d.z
        }
        return -d.y - d.z
    }
    v: [8]f32
    for c in 0 ..< 8 {
        o := [3]i32{i32(c & 1), i32((c >> 1) & 1), i32((c >> 2) & 1)}
        h := cl_hash(cl_wrap(i.x + o.x, period), cl_wrap(i.y + o.y, period), cl_wrap(i.z + o.z, period), seed)
        v[c] = grad(h, f - [3]f32{f32(o.x), f32(o.y), f32(o.z)})
    }
    x0 := math.lerp(math.lerp(v[0], v[1], u.x), math.lerp(v[2], v[3], u.x), u.y)
    x1 := math.lerp(math.lerp(v[4], v[5], u.x), math.lerp(v[6], v[7], u.x), u.y)
    return math.lerp(x0, x1, u.z)
}

// Tileable inverted Worley noise in [0, 1] (1 at the feature points).
@(private="file")
cl_worley :: proc "contextless" (p: [3]f32, cells: i32, seed: u32) -> f32 {
    q := p * f32(cells)
    i := [3]i32{i32(math.floor(q.x)), i32(math.floor(q.y)), i32(math.floor(q.z))}
    best := f32(1e9)
    for dz in i32(-1) ..= 1 {
        for dy in i32(-1) ..= 1 {
            for dx in i32(-1) ..= 1 {
                c := i + [3]i32{dx, dy, dz}
                w := [3]i32{cl_wrap(c.x, cells), cl_wrap(c.y, cells), cl_wrap(c.z, cells)}
                fp := [3]f32{f32(c.x) + cl_rand(w.x, w.y, w.z, seed), f32(c.y) + cl_rand(w.x, w.y, w.z, seed + 1), f32(c.z) + cl_rand(w.x, w.y, w.z, seed + 2)}
                d := fp - q
                best = min(best, d.x * d.x + d.y * d.y + d.z * d.z)
            }
        }
    }
    return 1 - min(math.sqrt(best), 1)
}

// One texel of the cloud noise (tileable with period n in every axis):
// .x Perlin-Worley base shape, .y Worley fbm detail, both 0..1.
r3d_cloud_noise_texel :: proc "contextless" (x, y, z, n: int) -> [2]f32 {
    p := [3]f32{f32(x) / f32(n), f32(y) / f32(n), f32(z) / f32(n)}
    per := 0.5 * cl_perlin(p, 4, 7) + 0.25 * cl_perlin(p, 8, 8) + 0.125 * cl_perlin(p, 16, 9)
    per = per * 0.5 + 0.5
    wf := 0.625 * cl_worley(p, 4, 11) + 0.25 * cl_worley(p, 8, 12) + 0.125 * cl_worley(p, 16, 13)
    // Perlin-Worley: the Perlin fbm dilated by the Worley fbm (billows)
    pw := max(min((per - (wf - 1)) / (1 - (wf - 1)), 1), 0)
    pw = max(min((pw - 0.45) / 0.4, 1), 0) // stretch to the full range
    det := 0.625 * cl_worley(p, 8, 21) + 0.25 * cl_worley(p, 16, 22) + 0.125 * cl_worley(p, 32, 23)
    det = max(min((det - 0.2) / 0.6, 1), 0)
    return {pw, det}
}

// One texel of the weather (coverage) map, tileable with period n.
r3d_cloud_weather_texel :: proc "contextless" (x, y, n: int) -> f32 {
    p := [3]f32{f32(x) / f32(n), f32(y) / f32(n), 0}
    v := 0.5 * cl_perlin(p, 4, 31) + 0.25 * cl_perlin(p, 8, 32) + 0.125 * cl_perlin(p, 16, 33) + 0.0625 * cl_perlin(p, 32, 34)
    return max(min(v * 1.6 + 0.5, 1), 0)
}

// The noise volume as RG8 texels, z slices one after another.
@(private)
gl3d_cloud_noise_bytes :: proc(allocator := context.allocator) -> []u8 {
    N :: GL3D_CLOUD_NOISE
    vox := make([]u8, N * N * N * 2, allocator)
    for z in 0 ..< N { for y in 0 ..< N { for x in 0 ..< N {
        t := r3d_cloud_noise_texel(x, y, z, N)
        i := ((z * N + y) * N + x) * 2
        vox[i] = u8(t.x * 255 + 0.5)
        vox[i + 1] = u8(t.y * 255 + 0.5)
    } } }
    return vox
}

// The weather map as R8 texels.
@(private)
gl3d_cloud_weather_bytes :: proc(allocator := context.allocator) -> []u8 {
    W :: GL3D_CLOUD_WEATHER
    wm := make([]u8, W * W, allocator)
    for y in 0 ..< W { for x in 0 ..< W { wm[y * W + x] = u8(r3d_cloud_weather_texel(x, y, W) * 255 + 0.5) } }
    return wm
}

// ---- GL ----

@(private="file")
gl3d_clouds_init :: proc(r: ^GL3D_Renderer) -> bool {
    C := &r.cloud
    if C.prog != 0 { return true }
    if C.failed { return false }
    ok1, ok2: bool
    C.prog, ok1 = gl3d_build_program(GL3D_POST_VERT, GL3D_CLOUD_FRAG)
    C.apply_prog, ok2 = gl3d_build_program(GL3D_POST_VERT, GL3D_CLOUD_APPLY_FRAG)
    if !ok1 || !ok2 { report_eprintln("gl3d_clouds: programs failed, no clouds"); C.failed = true; return false }
    gl3d_env_bind_program(C.prog)
    gl.UseProgram(C.prog)
    gl.Uniform1i(gl.GetUniformLocation(C.prog, "u_cloud_noise"), 0)
    gl.Uniform1i(gl.GetUniformLocation(C.prog, "u_hist"), 1)
    gl.UseProgram(C.apply_prog)
    gl.Uniform1i(gl.GetUniformLocation(C.apply_prog, "u_cloud"), 0)
    gl.Uniform1i(gl.GetUniformLocation(C.apply_prog, "u_depth"), 1)
    gl.UseProgram(0)

    N :: GL3D_CLOUD_NOISE
    vox := gl3d_cloud_noise_bytes(context.temp_allocator)
    gl.GenTextures(1, &C.noise_tex)
    gl.BindTexture(gl.TEXTURE_3D, C.noise_tex)
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
    gl.TexImage3D(gl.TEXTURE_3D, 0, gl.RG8, N, N, N, 0, gl.RG, gl.UNSIGNED_BYTE, raw_data(vox))
    gl.GenerateMipmap(gl.TEXTURE_3D)
    gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR)
    gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    for p in ([]u32{gl.TEXTURE_WRAP_S, gl.TEXTURE_WRAP_T, gl.TEXTURE_WRAP_R}) { gl.TexParameteri(gl.TEXTURE_3D, p, gl.REPEAT) }
    gl.BindTexture(gl.TEXTURE_3D, 0)

    W :: GL3D_CLOUD_WEATHER
    wm := gl3d_cloud_weather_bytes(context.temp_allocator)
    gl.GenTextures(1, &C.weather_tex)
    gl.BindTexture(gl.TEXTURE_2D, C.weather_tex)
    gl.TexImage2D(gl.TEXTURE_2D, 0, gl.R8, W, W, 0, gl.RED, gl.UNSIGNED_BYTE, raw_data(wm))
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 4)
    gl.GenerateMipmap(gl.TEXTURE_2D)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.REPEAT)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.REPEAT)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    return true
}

// Build the noise (first call) and bind the weather map for the cloud shadows.
@(private)
gl3d_clouds_prepare :: proc(r: ^GL3D_Renderer) -> bool {
    if !gl3d_clouds_init(r) { return false }
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_CLOUD_UNIT)
    gl.BindTexture(gl.TEXTURE_2D, r.cloud.weather_tex)
    gl.ActiveTexture(gl.TEXTURE0)
    return true
}

// Clouds composited over the sky pixels of the scene target (after the
// opaque scene, before the fog in-scatter and TAA).
@(private)
gl3d_clouds_pass :: proc(r: ^GL3D_Renderer) {
    C := &r.cloud
    if C.coverage <= 0 || C.prog == 0 { C.valid = false; return }
    cam := &r.camera
    if cam.ortho_height > 0 { return }
    w, h := max(r.width / 2, 1), max(r.height / 2, 1)
    if C.fbo == 0 || C.w != w || C.h != h {
        for t in ([]^u32{&C.hist[0], &C.hist[1]}) {
            if t^ != 0 { gl.DeleteTextures(1, t) }
            gl.GenTextures(1, t)
            gl.BindTexture(gl.TEXTURE_2D, t^)
            gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA16F, w, h, 0, gl.RGBA, gl.FLOAT, nil)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        }
        gl.BindTexture(gl.TEXTURE_2D, 0)
        if C.fbo == 0 { gl.GenFramebuffers(1, &C.fbo) }
        C.w, C.h = w, h
        C.valid = false
    }
    aspect := gl3d_aspect(r)
    vp := r3d_camera_view_proj(cam, aspect, false)
    inv := linalg.inverse(vp)
    C.frame += 1
    tsec := f32(C.frame) / 60
    nxt := 1 - C.cur
    gl.BindFramebuffer(gl.FRAMEBUFFER, C.fbo)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, C.hist[nxt], 0)
    gl.Viewport(0, 0, w, h)
    gl.UseProgram(C.prog)
    gl.UniformMatrix4fv(gl.GetUniformLocation(C.prog, "u_inv_vp"), 1, false, &inv[0][0])
    gl.UniformMatrix4fv(gl.GetUniformLocation(C.prog, "u_prev_vp"), 1, false, &C.prev_vp[0][0])
    gl.Uniform1f(gl.GetUniformLocation(C.prog, "u_hist_w"), C.valid && r.taa ? 0.85 : 0)
    gl.Uniform1f(gl.GetUniformLocation(C.prog, "u_jitter"), r.taa ? fract_f32(f32(C.frame) * 0.618034) : 0.5)
    gl.Uniform3f(gl.GetUniformLocation(C.prog, "u_wind3"), C.wind_x * tsec, 0, C.wind_z * tsec)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_3D, C.noise_tex)
    gl.ActiveTexture(gl.TEXTURE1)
    gl.BindTexture(gl.TEXTURE_2D, C.hist[C.cur])
    gl3d_draw_fullscreen(r)
    C.cur = nxt
    C.valid = true
    C.prev_vp = vp

    gl.BindFramebuffer(gl.FRAMEBUFFER, r.scene_fbo)
    gl.Viewport(0, 0, r.width, r.height)
    gl.UseProgram(C.apply_prog)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_3D, 0)
    gl.BindTexture(gl.TEXTURE_2D, C.hist[C.cur])
    gl.ActiveTexture(gl.TEXTURE1)
    gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
    gl.Enable(gl.BLEND)
    gl.BlendFunc(gl.ONE, gl.SRC_ALPHA)
    gl3d_draw_fullscreen(r)
    gl.Disable(gl.BLEND)
    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, 0)
}

// Forget the accumulated history (camera cut / teleport).
gl3d_clouds_reset :: proc(r: ^GL3D_Renderer) { r.cloud.valid = false }

@(private)
gl3d_clouds_free :: proc(r: ^GL3D_Renderer) {
    C := &r.cloud
    for t in ([]^u32{&C.noise_tex, &C.weather_tex, &C.hist[0], &C.hist[1]}) { if t^ != 0 { gl.DeleteTextures(1, t) } }
    if C.fbo != 0 { gl.DeleteFramebuffers(1, &C.fbo) }
    if C.prog != 0 { gl.DeleteProgram(C.prog) }
    if C.apply_prog != 0 { gl.DeleteProgram(C.apply_prog) }
    C^ = {}
}
