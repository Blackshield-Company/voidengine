package voidengine

// ============================================================================
// gl3d_froxel: froxel volumetric fog (rendering roadmap Phase 3a). Replaces
// the quarter-resolution 16-step god-ray march when the context has compute
// (GL 4.3+, EngineConfig.gl_prefer_46).
//
// A 160 x 90 x 64 froxel grid covers the view frustum out to 150 m with
// exponential depth slices. Each frame:
//   inject     (compute) per froxel: mist density (R3D_Env_Settings.vol_density,
//              thinning with height like the height fog), sun in-scatter with
//              the Henyey-Greenstein phase shadowed through the cascades, and
//              the clustered point/spot lights (isotropic phase): torches light
//              the mist. A per-frame jitter in depth, rotated every frame,
//              becomes smooth under TAA.
//   integrate  (compute) per column: front-to-back energy-conserving
//              integration (Hillaire 2015) of in-scatter and transmittance.
//   apply      (fragment) adds the in-scatter up to each pixel's depth (sky
//              pixels: the full 150 m, so shafts show against the sky too).
// The analytic height fog keeps the extinction and the far aerial
// perspective; the froxels add what it cannot: shadowed shafts and lit mist.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import gl "vendor:OpenGL"

GL3D_FROXEL_X :: 160
GL3D_FROXEL_Y :: 90
GL3D_FROXEL_Z :: 64
GL3D_FROXEL_NEAR :: f32(0.5)
GL3D_FROXEL_FAR :: f32(150)

GL3D_Froxel :: struct {
    inject_prog, integrate_prog, apply_prog: u32,
    vol, acc:  u32, // RGBA16F 3D textures: per-froxel (scatter, extinction), integrated (in-scatter, transmittance)
    failed:    bool,
    frame:     u32,
    light_scale: f32, // in-scatter weight of the clustered lights (R3D_Env_Settings.vol_light, set by gl3d_env_update)
}

GL3D_FROXEL_COMMON :: `
const float FX_NEAR = 0.5;
const float FX_FAR = 150.0;
const float FX_SLICES = 64.0;
float fx_slice_depth(float s) { return FX_NEAR * pow(FX_FAR / FX_NEAR, s / FX_SLICES); }
float fx_depth_slice(float z) { return log(z / FX_NEAR) / log(FX_FAR / FX_NEAR) * FX_SLICES; }
`

GL3D_FROXEL_INJECT_COMP :: "#version 430 core\n#define VE_GL43 1\n#define gl_FragCoord vec4(0.0)\n" + GL3D_PBR_FRAME_BLOCK + GL3D_ENV_BLOCK + GL3D_ENV_FUNCS + GL3D_FROXEL_COMMON + `
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(rgba16f, binding = 0) uniform writeonly image3D u_vol;
uniform vec3 u_cam_right;
uniform vec3 u_cam_up;
uniform vec3 u_cam_fwd;
uniform vec2 u_tan;       // tan(fov/2) * aspect, tan(fov/2)
uniform float u_jitter;   // 0..1 depth jitter this frame
uniform float u_light_scale;
void main() {
    ivec3 id = ivec3(gl_GlobalInvocationID);
    if (id.x >= 160 || id.y >= 90 || id.z >= 64) return;
    // per-froxel jitter (interleaved gradient noise rotated by the frame)
    float ign = fract(52.9829189 * fract(dot(vec2(id.xy), vec2(0.06711056, 0.00583715))));
    float j = fract(ign + u_jitter);
    float z = fx_slice_depth(float(id.z) + j);
    vec2 ndc = (vec2(id.xy) + 0.5) / vec2(160.0, 90.0) * 2.0 - 1.0;
    vec3 p = u_camera_pos.xyz + u_cam_fwd * z + u_cam_right * (ndc.x * u_tan.x * z) + u_cam_up * (ndc.y * u_tan.y * z);
    float dens = e_fog2.w * exp(-e_fog.y * max(p.y - e_fog.z, 0.0) * 0.5);
    if (dens <= 0.0) { imageStore(u_vol, id, vec4(0.0)); return; }
    vec3 rd = normalize(p - u_camera_pos.xyz);
    vec3 L = normalize(-u_sun_dir.xyz);
    float mu = dot(rd, L);
    float g = 0.55;
    float hg = (1.0 - g * g) / (4.0 * ENV_PI * pow(max(1.0 + g * g - 2.0 * g * mu, 1e-4), 1.5));
    float phase = 0.3 / (4.0 * ENV_PI) + 0.7 * hg;
    vec3 sc = u_sun_color.rgb * phase * env_vol_vis(p);
    // clustered lights (isotropic phase), same cluster grid as the surfaces
    if (e_cluster.x > 0.5 && z > e_cluster.y && z < e_cluster.z && u_light_scale > 0.0) {
        int cz = clamp(int(log(z / e_cluster.y) / log(e_cluster.z / e_cluster.y) * 24.0), 0, 23);
        ivec2 cxy = clamp(ivec2((vec2(id.xy) + 0.5) / vec2(160.0, 90.0) * vec2(16.0, 9.0)), ivec2(0), ivec2(15, 8));
        uint base = uint((cz * 9 + cxy.y) * 16 + cxy.x) * 32u;
        uint n = ve_grid[base];
        vec3 ls = vec3(0.0);
        for (uint k = 0u; k < n; k++) {
            int i = int(ve_grid[base + 1u + k]);
            vec4 pr = ve_lights[i * 4];
            vec3 lv = pr.xyz - p;
            float d2 = dot(lv, lv);
            if (d2 >= pr.w * pr.w) continue;
            float w = clamp(1.0 - (d2 * d2) / (pr.w * pr.w * pr.w * pr.w), 0.0, 1.0);
            ls += ve_lights[i * 4 + 1].rgb * (w * w / (d2 + 1.0));
        }
        sc += ls * (u_light_scale / (4.0 * ENV_PI)) * ENV_PI;
    }
    // the analytic height fog already extinguishes the surfaces; inside the
    // froxels extinction only shapes the in-scatter (a quarter of the density)
    imageStore(u_vol, id, vec4(sc * dens, dens * 0.25));
}
`

GL3D_FROXEL_INTEGRATE_COMP :: "#version 430 core\n" + GL3D_FROXEL_COMMON + `
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(rgba16f, binding = 0) uniform readonly image3D u_vol;
layout(rgba16f, binding = 1) uniform writeonly image3D u_acc;
void main() {
    ivec2 id = ivec2(gl_GlobalInvocationID.xy);
    if (id.x >= 160 || id.y >= 90) return;
    vec3 S = vec3(0.0);
    float T = 1.0;
    float z0 = 0.0;
    for (int k = 0; k < 64; k++) {
        float z1 = fx_slice_depth(float(k + 1));
        float dz = z1 - z0;
        vec4 v = imageLoad(u_vol, ivec3(id, k));
        float ext = max(v.a, 1e-6);
        float t = exp(-ext * dz);
        S += T * v.rgb * (1.0 - t) / ext; // energy-conserving slab integral
        T *= t;
        imageStore(u_acc, ivec3(id, k), vec4(S, T));
        z0 = z1;
    }
}
`

GL3D_FROXEL_APPLY_FRAG :: "#version 330 core\n" + GL3D_FROXEL_COMMON + `
in vec2 v_uv;
uniform sampler3D u_acc;
uniform sampler2D u_depth;
uniform vec2 u_near_far;
uniform float u_frame;
out vec4 frag_color;
void main() {
    float d = texture(u_depth, v_uv).r;
    float n = u_near_far.x, f = u_near_far.y;
    float z = d >= 0.99999 ? FX_FAR : 2.0 * n * f / (f + n - (2.0 * d - 1.0) * (f - n));
    // view depth along the ray -> distance: the slices are view depths (planar)
    z = min(z, FX_FAR);
    float ign = fract(52.9829189 * fract(dot(gl_FragCoord.xy + u_frame * 5.588238, vec2(0.06711056, 0.00583715))));
    float s = fx_depth_slice(max(z, FX_NEAR)) + (ign - 0.5) * 0.8;
    float w = clamp((s - 0.5) / FX_SLICES, 0.5 / FX_SLICES, 1.0 - 0.5 / FX_SLICES);
    frag_color = vec4(texture(u_acc, vec3(v_uv, w)).rgb, 0.0);
}
`

@(private)
gl3d_froxel_build_compute :: proc(src: string) -> (u32, bool) {
    sh := gl.CreateShader(gl.COMPUTE_SHADER)
    cs := cstring(raw_data(src))
    l := i32(len(src))
    gl.ShaderSource(sh, 1, &cs, &l)
    gl.CompileShader(sh)
    st: i32
    gl.GetShaderiv(sh, gl.COMPILE_STATUS, &st)
    if st == 0 {
        buf: [2048]u8; n: i32
        gl.GetShaderInfoLog(sh, 2048, &n, &buf[0])
        report_eprintln("gl3d_froxel: compute shader:", string(buf[:n]))
        gl.DeleteShader(sh)
        return 0, false
    }
    prog := gl.CreateProgram()
    gl.AttachShader(prog, sh)
    gl.LinkProgram(prog)
    gl.DeleteShader(sh)
    gl.GetProgramiv(prog, gl.LINK_STATUS, &st)
    if st == 0 { report_eprintln("gl3d_froxel: link failed"); gl.DeleteProgram(prog); return 0, false }
    return prog, true
}

@(private)
gl3d_froxel_init :: proc(r: ^GL3D_Renderer) -> bool {
    F := &r.froxel
    if F.failed { return false }
    if F.inject_prog != 0 { return true }
    ok1, ok2, ok3: bool
    F.inject_prog, ok1 = gl3d_froxel_build_compute(GL3D_FROXEL_INJECT_COMP)
    F.integrate_prog, ok2 = gl3d_froxel_build_compute(GL3D_FROXEL_INTEGRATE_COMP)
    F.apply_prog, ok3 = gl3d_build_program(GL3D_POST_VERT, GL3D_FROXEL_APPLY_FRAG)
    if !ok1 || !ok2 || !ok3 { report_eprintln("gl3d_froxel: off (god-ray fallback)"); F.failed = true; return false }
    gl3d_env_bind_program(F.inject_prog)
    gl.UseProgram(F.apply_prog)
    gl.Uniform1i(gl.GetUniformLocation(F.apply_prog, "u_acc"), 0)
    gl.Uniform1i(gl.GetUniformLocation(F.apply_prog, "u_depth"), 1)
    gl.UseProgram(0)
    for t in ([]^u32{&F.vol, &F.acc}) {
        gl.GenTextures(1, t)
        gl.BindTexture(gl.TEXTURE_3D, t^)
        gl.TexImage3D(gl.TEXTURE_3D, 0, gl.RGBA16F, GL3D_FROXEL_X, GL3D_FROXEL_Y, GL3D_FROXEL_Z, 0, gl.RGBA, gl.FLOAT, nil)
        gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
        gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
        gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_R, gl.CLAMP_TO_EDGE)
    }
    gl.BindTexture(gl.TEXTURE_3D, 0)
    return true
}

@(private)
gl3d_froxel_free :: proc(r: ^GL3D_Renderer) {
    F := &r.froxel
    if F.inject_prog != 0 { gl.DeleteProgram(F.inject_prog) }
    if F.integrate_prog != 0 { gl.DeleteProgram(F.integrate_prog) }
    if F.apply_prog != 0 { gl.DeleteProgram(F.apply_prog) }
    if F.vol != 0 { gl.DeleteTextures(1, &F.vol) }
    if F.acc != 0 { gl.DeleteTextures(1, &F.acc) }
    F^ = {}
}

// Froxel in-scatter added into the scene target. False when the context has
// no compute or the programs failed (the caller then runs the god-ray march).
@(private)
gl3d_froxel_pass :: proc(r: ^GL3D_Renderer) -> bool {
    if !gl3d_has_compute() || !gl3d_froxel_init(r) { return false }
    F := &r.froxel
    cam := &r.camera
    if cam.ortho_height > 0 || cam.fov_y <= 0 { return false }
    right, up, fwd := r3d_camera_basis(cam)
    aspect := f32(r.width) / f32(max(r.height, 1))
    th := math.tan(cam.fov_y * 0.5)
    F.frame += 1
    gl.UseProgram(F.inject_prog)
    gl.Uniform3f(gl.GetUniformLocation(F.inject_prog, "u_cam_right"), right.x, right.y, right.z)
    gl.Uniform3f(gl.GetUniformLocation(F.inject_prog, "u_cam_up"), up.x, up.y, up.z)
    gl.Uniform3f(gl.GetUniformLocation(F.inject_prog, "u_cam_fwd"), fwd.x, fwd.y, fwd.z)
    gl.Uniform2f(gl.GetUniformLocation(F.inject_prog, "u_tan"), th * aspect, th)
    gl.Uniform1f(gl.GetUniformLocation(F.inject_prog, "u_jitter"), r.taa ? fract_f32(f32(F.frame) * 0.618034) : 0.5)
    gl.Uniform1f(gl.GetUniformLocation(F.inject_prog, "u_light_scale"), F.light_scale)
    gl.BindImageTexture(0, F.vol, 0, true, 0, gl.WRITE_ONLY, gl.RGBA16F)
    gl.DispatchCompute((GL3D_FROXEL_X + 7) / 8, (GL3D_FROXEL_Y + 7) / 8, GL3D_FROXEL_Z)
    gl.MemoryBarrier(gl.SHADER_IMAGE_ACCESS_BARRIER_BIT)
    gl.UseProgram(F.integrate_prog)
    gl.BindImageTexture(0, F.vol, 0, true, 0, gl.READ_ONLY, gl.RGBA16F)
    gl.BindImageTexture(1, F.acc, 0, true, 0, gl.WRITE_ONLY, gl.RGBA16F)
    gl.DispatchCompute((GL3D_FROXEL_X + 7) / 8, (GL3D_FROXEL_Y + 7) / 8, 1)
    gl.MemoryBarrier(gl.TEXTURE_FETCH_BARRIER_BIT)
    gl.BindImageTexture(0, 0, 0, false, 0, gl.READ_ONLY, gl.RGBA16F)
    gl.BindImageTexture(1, 0, 0, false, 0, gl.READ_ONLY, gl.RGBA16F)

    gl.BindFramebuffer(gl.FRAMEBUFFER, r.scene_fbo)
    gl.Viewport(0, 0, r.width, r.height)
    gl.UseProgram(F.apply_prog)
    gl.Uniform2f(gl.GetUniformLocation(F.apply_prog, "u_near_far"), cam.near_z, cam.far_z)
    gl.Uniform1f(gl.GetUniformLocation(F.apply_prog, "u_frame"), r.taa ? f32(F.frame & 255) : 0)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_3D, F.acc)
    gl.ActiveTexture(gl.TEXTURE1)
    gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
    gl.Enable(gl.BLEND)
    gl.BlendFunc(gl.ONE, gl.ONE)
    gl3d_draw_fullscreen(r)
    gl.Disable(gl.BLEND)
    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_3D, 0)
    return true
}

@(private)
fract_f32 :: proc "contextless" (x: f32) -> f32 { return x - math.floor(x) }

// CPU mirrors of the froxel depth slicing (GL3D_FROXEL_COMMON) for tools and tests.
r3d_froxel_slice_depth :: proc "contextless" (s: f32) -> f32 {
    return GL3D_FROXEL_NEAR * math.pow(GL3D_FROXEL_FAR / GL3D_FROXEL_NEAR, s / f32(GL3D_FROXEL_Z))
}
r3d_froxel_depth_slice :: proc "contextless" (z: f32) -> f32 {
    return math.ln(z / GL3D_FROXEL_NEAR) / math.ln(GL3D_FROXEL_FAR / GL3D_FROXEL_NEAR) * f32(GL3D_FROXEL_Z)
}
