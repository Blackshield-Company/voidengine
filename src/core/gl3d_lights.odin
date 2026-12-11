package voidengine

// ============================================================================
// gl3d_lights: clustered forward+ point and spot lights for the outdoor
// environment path (rendering roadmap Phase 2). Needs a GL 4.3+ context
// (EngineConfig.gl_prefer_46); on 3.3 the lights are ignored and the scene
// keeps the sun and sky.
//
// The view frustum is split into 16 x 9 x 24 clusters (exponential depth
// slices between near and far). Each frame a compute shader tests every light's
// sphere against every cluster's view-space box and writes up to 31 light
// indices per cluster into an SSBO; env_light reads the fragment's cluster
// and shades those lights with the same GGX as the sun (windowed inverse-
// square falloff, smooth spot cones). No per-light shadows yet (shadow atlas:
// Phase 2c).
//
//   gl3d_env_lights_clear(&env)
//   gl3d_env_light_add(&env, {position = p, radius = 9, color = {3, 1.5, 0.5}})
//   gl3d_env_update(r, &env, &cam)   // culls the lights for this camera
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import gl "vendor:OpenGL"

R3D_Point_Light :: struct {
    position:  [3]f32,
    radius:    f32,    // influence range (m); the light fades smoothly to 0 here
    color:     [3]f32, // linear HDR intensity (engine units; the sun is ~2.4)
    spot_dir:  [3]f32, // direction the spot points (zero = point light)
    spot_outer: f32,   // cone half-angles in radians (spot only)
    spot_inner: f32,
}

GL3D_CLUSTER_X :: 16
GL3D_CLUSTER_Y :: 9
GL3D_CLUSTER_Z :: 24
GL3D_CLUSTER_COUNT :: GL3D_CLUSTER_X * GL3D_CLUSTER_Y * GL3D_CLUSTER_Z
GL3D_CLUSTER_STRIDE :: 32 // count + 31 indices
GL3D_MAX_LIGHTS :: 1024
GL3D_LIGHTS_BINDING :: 3
GL3D_GRID_BINDING :: 4

GL3D_Lights :: struct {
    lights:    [dynamic]R3D_Point_Light,
    prog:      u32,
    ssbo:      u32, // 4 vec4 per light
    grid:      u32,
    failed:    bool,
    far:       f32, // cluster range (m; 0 -> 300)
    culled:    int, // lights uploaded this frame
}

GL3D_CLUSTER_COMP :: `#version 430 core
layout(local_size_x = 64) in;
layout(std430, binding = 3) readonly buffer VeLights { vec4 ve_lights[]; };
layout(std430, binding = 4) writeonly buffer VeGrid { uint ve_grid[]; };
uniform mat4 u_view;
uniform vec4 u_proj; // tan(fov/2), aspect, near, far
uniform int u_count;
void main() {
    uint id = gl_GlobalInvocationID.x;
    if (id >= uint(16 * 9 * 24)) return;
    uint cx = id % 16u, cy = (id / 16u) % 9u, cz = id / 144u;
    float n = u_proj.z, f = u_proj.w;
    float z0 = n * pow(f / n, float(cz) / 24.0);
    float z1 = n * pow(f / n, float(cz + 1u) / 24.0);
    vec2 a = vec2(float(cx) / 16.0, float(cy) / 9.0) * 2.0 - 1.0;
    vec2 b = vec2(float(cx + 1u) / 16.0, float(cy + 1u) / 9.0) * 2.0 - 1.0;
    vec2 s = vec2(u_proj.x * u_proj.y, u_proj.x);
    vec3 lo = vec3(min(min(a * s * z0, a * s * z1), min(b * s * z0, b * s * z1)), -z1);
    vec3 hi = vec3(max(max(a * s * z0, a * s * z1), max(b * s * z0, b * s * z1)), -z0);
    uint base = id * 32u;
    uint k = 0u;
    for (int i = 0; i < u_count && k < 31u; i++) {
        vec4 pr = ve_lights[i * 4];
        vec3 p = (u_view * vec4(pr.xyz, 1.0)).xyz;
        vec3 q = clamp(p, lo, hi);
        vec3 d = p - q;
        if (dot(d, d) <= pr.w * pr.w) { ve_grid[base + 1u + k] = uint(i); k++; }
    }
    ve_grid[base] = k;
}
`

// GLSL for env_light (inside GL3D_ENV_FUNCS, VE_GL43 only).
GL3D_CLUSTER_GLSL :: `
#ifdef VE_GL43
layout(std430, binding = 3) readonly buffer VeLights { vec4 ve_lights[]; };
layout(std430, binding = 4) readonly buffer VeGrid { uint ve_grid[]; };
vec3 env_cluster_lights(vec3 N, vec3 V, vec3 albedo, float metal, float rough, vec3 f0, vec3 world) {
    if (e_cluster.x < 0.5) return vec3(0.0);
    float vz = dot(world - u_camera_pos.xyz, e_cam_fwd.xyz);
    if (vz <= e_cluster.y || vz >= e_cluster.z) return vec3(0.0);
    int cz = clamp(int(log(vz / e_cluster.y) / log(e_cluster.z / e_cluster.y) * 24.0), 0, 23);
    ivec2 cxy = clamp(ivec2(gl_FragCoord.xy / e_cluster_screen.xy * vec2(16.0, 9.0)), ivec2(0), ivec2(15, 8));
    uint base = uint((cz * 9 + cxy.y) * 16 + cxy.x) * 32u;
    uint n = ve_grid[base];
    vec3 sum = vec3(0.0);
    float ndv = max(dot(N, V), 1e-4);
    for (uint j = 0u; j < n; j++) {
        int i = int(ve_grid[base + 1u + j]);
        vec4 pr = ve_lights[i * 4];
        vec3 col = ve_lights[i * 4 + 1].rgb;
        vec4 sp = ve_lights[i * 4 + 2];
        vec3 lv = pr.xyz - world;
        float d2 = dot(lv, lv);
        if (d2 >= pr.w * pr.w) continue;
        vec3 L = lv * inversesqrt(max(d2, 1e-6));
        float ndl = dot(N, L);
        if (ndl <= 0.0) continue;
        // windowed inverse square (Karis 2013), 1 m reference distance
        float w = clamp(1.0 - (d2 * d2) / (pr.w * pr.w * pr.w * pr.w), 0.0, 1.0);
        float att = w * w / (d2 + 1.0);
        if (sp.w > 0.0) att *= smoothstep(sp.w, ve_lights[i * 4 + 3].x, dot(-L, sp.xyz));
        vec3 H = normalize(L + V);
        float ndh = max(dot(N, H), 0.0);
        vec3 F = env_F_schlick(clamp(dot(V, H), 0.0, 1.0), f0);
        vec3 spec = env_D_ggx(ndh, rough * rough) * env_G_smith(ndv, ndl, rough) * F / (4.0 * ndv * ndl + 1e-4);
        vec3 kd = (1.0 - F) * (1.0 - metal);
        sum += (kd * albedo / ENV_PI + spec) * ndl * ENV_PI * col * att;
    }
    return sum;
}
#else
vec3 env_cluster_lights(vec3 N, vec3 V, vec3 albedo, float metal, float rough, vec3 f0, vec3 world) { return vec3(0.0); }
#endif
`

// Cluster of a view depth (m) and pixel (CPU mirror of the shader's lookup;
// the compute pass builds slice k over [near*(far/near)^(k/24), ...^((k+1)/24)]).
r3d_cluster_index :: proc(view_z: f32, px, py: f32, w, h: f32, near, far: f32) -> (index: int, ok: bool) {
    if view_z <= near || view_z >= far || w <= 0 || h <= 0 { return 0, false }
    cz := max(min(int(math.ln(view_z / near) / math.ln(far / near) * f32(GL3D_CLUSTER_Z)), GL3D_CLUSTER_Z - 1), 0)
    cx := max(min(int(px / w * f32(GL3D_CLUSTER_X)), GL3D_CLUSTER_X - 1), 0)
    cy := max(min(int(py / h * f32(GL3D_CLUSTER_Y)), GL3D_CLUSTER_Y - 1), 0)
    return (cz * GL3D_CLUSTER_Y + cy) * GL3D_CLUSTER_X + cx, true
}

// Near and far view depth of depth slice k.
r3d_cluster_slice :: proc(k: int, near, far: f32) -> (z0, z1: f32) {
    return near * math.pow(far / near, f32(k) / f32(GL3D_CLUSTER_Z)), near * math.pow(far / near, f32(k + 1) / f32(GL3D_CLUSTER_Z))
}

gl3d_env_lights_clear :: proc(env: ^GL3D_Env) {
    clear(&env.lights.lights)
}

gl3d_env_light_add :: proc(env: ^GL3D_Env, l: R3D_Point_Light) {
    if len(env.lights.lights) < GL3D_MAX_LIGHTS { append(&env.lights.lights, l) }
}

// Whether the clustered lights run on this context.
gl3d_env_lights_supported :: proc() -> bool { return gl3d_has_compute() }

@(private)
gl3d_lights_free :: proc(L: ^GL3D_Lights) {
    if L.prog != 0 { gl.DeleteProgram(L.prog) }
    if L.ssbo != 0 { gl.DeleteBuffers(1, &L.ssbo) }
    if L.grid != 0 { gl.DeleteBuffers(1, &L.grid) }
    delete(L.lights)
    L^ = {}
}

// Packs the lights (world space) and runs the cluster culling for the camera.
// Returns false when there is nothing to shade.
@(private)
gl3d_lights_cull :: proc(L: ^GL3D_Lights, cam: ^R3D_Camera, aspect: f32) -> bool {
    L.culled = 0
    if len(L.lights) == 0 || L.failed || !gl3d_has_compute() { return false }
    if cam.ortho_height > 0 || cam.fov_y <= 0 { return false }
    if L.prog == 0 {
        sh := gl.CreateShader(gl.COMPUTE_SHADER)
        src := cstring(GL3D_CLUSTER_COMP)
        gl.ShaderSource(sh, 1, &src, nil)
        gl.CompileShader(sh)
        st: i32
        gl.GetShaderiv(sh, gl.COMPILE_STATUS, &st)
        if st == 0 {
            buf: [1024]u8; n: i32
            gl.GetShaderInfoLog(sh, 1024, &n, &buf[0])
            fmt.eprintln("gl3d_lights: cluster shader:", string(buf[:n]))
            gl.DeleteShader(sh); L.failed = true; return false
        }
        L.prog = gl.CreateProgram()
        gl.AttachShader(L.prog, sh)
        gl.LinkProgram(L.prog)
        gl.DeleteShader(sh)
        gl.GetProgramiv(L.prog, gl.LINK_STATUS, &st)
        if st == 0 { fmt.eprintln("gl3d_lights: cluster program link failed"); L.failed = true; return false }
        gl.GenBuffers(1, &L.ssbo)
        gl.BindBuffer(gl.SHADER_STORAGE_BUFFER, L.ssbo)
        gl.BufferData(gl.SHADER_STORAGE_BUFFER, GL3D_MAX_LIGHTS * 64, nil, gl.DYNAMIC_DRAW)
        gl.GenBuffers(1, &L.grid)
        gl.BindBuffer(gl.SHADER_STORAGE_BUFFER, L.grid)
        gl.BufferData(gl.SHADER_STORAGE_BUFFER, GL3D_CLUSTER_COUNT * GL3D_CLUSTER_STRIDE * 4, nil, gl.DYNAMIC_COPY)
        gl.BindBuffer(gl.SHADER_STORAGE_BUFFER, 0)
    }
    n := min(len(L.lights), GL3D_MAX_LIGHTS)
    data := make([][4][4]f32, n, context.temp_allocator)
    for l, i in L.lights[:n] {
        spot: f32 = 0
        inner: f32 = 1
        dir := l.spot_dir
        if linalg.length(dir) > 1e-4 && l.spot_outer > 0 {
            dir = linalg.normalize(dir)
            spot = math.cos(l.spot_outer)
            inner = math.cos(min(l.spot_inner, l.spot_outer * 0.999))
        }
        data[i] = {
            {l.position.x, l.position.y, l.position.z, max(l.radius, 0.01)},
            {l.color.x, l.color.y, l.color.z, 0},
            {dir.x, dir.y, dir.z, spot},
            {inner, 0, 0, 0},
        }
    }
    gl.BindBuffer(gl.SHADER_STORAGE_BUFFER, L.ssbo)
    gl.BufferSubData(gl.SHADER_STORAGE_BUFFER, 0, n * 64, raw_data(data))
    gl.BindBuffer(gl.SHADER_STORAGE_BUFFER, 0)
    gl.BindBufferBase(gl.SHADER_STORAGE_BUFFER, GL3D_LIGHTS_BINDING, L.ssbo)
    gl.BindBufferBase(gl.SHADER_STORAGE_BUFFER, GL3D_GRID_BINDING, L.grid)
    view := r3d_camera_view(cam)
    gl.UseProgram(L.prog)
    gl.UniformMatrix4fv(gl.GetUniformLocation(L.prog, "u_view"), 1, false, &view[0][0])
    far := L.far > 0 ? L.far : 300
    gl.Uniform4f(gl.GetUniformLocation(L.prog, "u_proj"), math.tan(cam.fov_y * 0.5), aspect, max(cam.near_z, 0.05), min(far, cam.far_z))
    gl.Uniform1i(gl.GetUniformLocation(L.prog, "u_count"), i32(n))
    gl.DispatchCompute(u32((GL3D_CLUSTER_COUNT + 63) / 64), 1, 1)
    gl.MemoryBarrier(gl.SHADER_STORAGE_BARRIER_BIT)
    gl.UseProgram(0)
    L.culled = n
    return true
}
