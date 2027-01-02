package voidengine

// Local reflection probes on the GPU. Each of the GL3D_ENV_REFPROBES slots
// holds a prefiltered RGBA16F cube (rgb radiance, a = surface coverage) with
// GGX mips like the HDRI probe, sampled by env_light (gl3d_env.odin) inside
// the probe's box with a parallax-corrected direction. Overlapping probes
// blend by influence (normalised past 1, r3d_refprobe_blend); outside every
// box, and through the openings a probe saw (coverage 0), the sky reflection,
// the sky-visibility occlusion and the baked bounce show.
//
// Baked (r3d_refprobe.odin traces them on the CPU):
//
//   p := r3d_refprobe_bake(&jobs, &mesh, &bake_env, &bounce, center, box_min, box_max)
//   gl3d_env_set_reflection_probe(r, &env, 0, &p, model)   // model: probe space -> world, rigid
//   gl3d_env_set_reflection_probe(r, &env, 0, nil)         // clear the slot
//
// Live (captured on the GPU, time-sliced): the game draws its scene into one
// cube face at a time from the probe's centre (a forward pass with the env
// lighting: no post, no screen-space effects, no clustered lights), the face
// is resampled into a capture cube and, when all six are in, the same GGX
// prefilter fills the slot:
//
//   gl3d_refprobe_live_add(&live, 0, center, box_min, box_max)
//   gl3d_refprobe_live_set_quality(&live, face_size, interval, &env)  // per tier; 0 stops and clears
//   each frame, after the shadow passes and before gl3d_begin_frame:
//   if gl3d_refprobe_live_begin(r, &env, &live) { draw_scene(); gl3d_refprobe_live_end(r, &env, &live) }
//
// Screen-space reflections still win where they find a hit.

import "core:math"
import "core:math/linalg"
import gl "vendor:OpenGL"

GL3D_ENV_REFPROBES :: 4
GL3D_ENV_REFPROBE_UNIT :: 19 // slots 0 and 1 (19, 20); slots 2 and 3 use 23, 24
GL3D_ENV_REFPROBE_UNITS := [GL3D_ENV_REFPROBES]i32{19, 20, 23, 24}
GL3D_ENV_PGRID_UNIT :: 22 // the probe grid (gl3d_probegrid.odin)
GL3D_ENV_PGRID3_UNIT :: 25 // its trilinear SH slabs (the filtered mode)
GL3D_REFPROBE_MIPS :: 5
GL3D_ENV_UNITS_NEEDED :: 26 // texture image units the env lighting samples from (0 ..= 25)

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

GL3D_REFPROBE_RESOLVE_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_src;  // the face as drawn by the face camera
uniform mat4 u_vp;        // that camera's view-projection
uniform vec3 u_center;
uniform int u_face;
out vec4 frag_color;
vec3 face_dir(int f, vec2 uv) {
    float sc = uv.x * 2.0 - 1.0, tc = uv.y * 2.0 - 1.0;
    if (f == 0) return vec3(1.0, -tc, -sc);
    if (f == 1) return vec3(-1.0, -tc, sc);
    if (f == 2) return vec3(sc, 1.0, tc);
    if (f == 3) return vec3(sc, -1.0, -tc);
    if (f == 4) return vec3(sc, -tc, 1.0);
    return vec3(-sc, -tc, -1.0);
}
void main() {
    vec3 d = normalize(face_dir(u_face, v_uv));
    vec4 c = u_vp * vec4(u_center + d, 1.0);
    frag_color = texture(u_src, c.xy / c.w * 0.5 + 0.5);
}
`

@(private="file")
cube_params :: proc(levels: i32) {
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR)
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_WRAP_R, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_BASE_LEVEL, 0)
    gl.TexParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_MAX_LEVEL, levels - 1)
}

// Mip levels of a source cube of face size n (down to 1 x 1).
@(private="file")
cube_levels :: proc(n: i32) -> i32 {
    l := i32(1)
    for (n >> uint(l)) > 0 { l += 1 }
    return l
}

// Whether this GL context has the texture units the env lighting samples
// from (GL3D_ENV_UNITS_NEEDED); without them the extra reflection slots and
// the probe grid stay off.
gl3d_env_units_ok :: proc() -> bool {
    @(static) units: i32 = -1
    if units < 0 { gl.GetIntegerv(gl.MAX_TEXTURE_IMAGE_UNITS, &units) }
    return units >= GL3D_ENV_UNITS_NEEDED
}

// GGX-prefilter the cube `src` (face size n, with a mip chain) into slot's
// cube: level m holds roughness m / (mips - 1). Reuses the slot's storage
// while the size stays. Returns the mip count.
@(private="file")
refprobe_prefilter :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, slot: int, src: u32, n: i32) -> (mips: i32, ok: bool) {
    if env.refp_prog == 0 {
        env.refp_prog, ok = gl3d_build_program(GL3D_POST_VERT, GL3D_REFPROBE_PREFILTER_FRAG)
        if !ok { report_eprintln("gl3d_refprobe: prefilter program failed"); return }
    }
    prog := env.refp_prog
    mips = i32(GL3D_REFPROBE_MIPS)
    for (n >> uint(mips - 1)) < 4 && mips > 1 { mips -= 1 }
    if env.refp_tex[slot] == 0 { gl.GenTextures(1, &env.refp_tex[slot]) }
    dst := env.refp_tex[slot]
    gl.BindTexture(gl.TEXTURE_CUBE_MAP, dst)
    if env.refp_size[slot] != n {
        for m in 0 ..< mips {
            s := n >> uint(m)
            for f in 0 ..< 6 {
                gl.TexImage2D(gl.TEXTURE_CUBE_MAP_POSITIVE_X + u32(f), m, gl.RGBA16F, s, s, 0, gl.RGBA, gl.FLOAT, nil)
            }
        }
        cube_params(mips)
        env.refp_size[slot] = n
    }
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
    return mips, true
}

@(private="file")
refprobe_set_uniforms :: proc(env: ^GL3D_Env, slot: int, model: linalg.Matrix4f32, center, box_min, box_max: [3]f32, fade, intensity: f32, mips: i32) {
    u := &env.uniforms
    u.refp[slot] = linalg.matrix4_inverse(model)
    u.refp_min[slot] = {box_min.x, box_min.y, box_min.z, 1}
    u.refp_max[slot] = {box_max.x, box_max.y, box_max.z, fade}
    u.refp_c[slot] = {center.x, center.y, center.z, intensity}
    u.refp_p = {f32(mips - 1), 0, 0, 0}
}

// Upload probe p into slot (0 ..< GL3D_ENV_REFPROBES), placed in the world by
// `model` (probe space -> world, rigid). fade: metres outside the box over
// which the influence falls to 0; intensity scales the probe's radiance. nil
// clears the slot. Uploads the Env block on the next gl3d_env_update.
gl3d_env_set_reflection_probe :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, slot: int, p: ^R3D_Reflection_Probe, model := linalg.MATRIX4F32_IDENTITY, fade: f32 = 0.3, intensity: f32 = 1) -> bool {
    if slot < 0 || slot >= GL3D_ENV_REFPROBES { return false }
    if slot >= 2 && !gl3d_env_units_ok() { return false }
    u := &env.uniforms
    if p == nil || p.size <= 0 || len(p.data[0]) < p.size * p.size * 4 {
        if env.refp_tex[slot] != 0 { gl.DeleteTextures(1, &env.refp_tex[slot]); env.refp_tex[slot] = 0 }
        env.refp_size[slot] = 0
        u.refp_min[slot] = {}
        return p == nil
    }
    n := i32(p.size)
    // source: the traced faces with a box-filtered mip chain (the prefilter's
    // pdf-based source level)
    src: u32
    gl.GenTextures(1, &src)
    defer gl.DeleteTextures(1, &src)
    gl.BindTexture(gl.TEXTURE_CUBE_MAP, src)
    for f in 0 ..< 6 {
        gl.TexImage2D(gl.TEXTURE_CUBE_MAP_POSITIVE_X + u32(f), 0, gl.RGBA16F, n, n, 0, gl.RGBA, gl.FLOAT, raw_data(p.data[f]))
    }
    cube_params(cube_levels(n))
    gl.GenerateMipmap(gl.TEXTURE_CUBE_MAP)
    mips, ok := refprobe_prefilter(r, env, slot, src, n)
    if !ok { return false }
    refprobe_set_uniforms(env, slot, model, p.center, p.box_min, p.box_max, fade, intensity, mips)
    return true
}

// ---------------------------------------------------------------------------
// Live probes

GL3D_Live_Probe :: struct {
    on:               bool,
    center:           [3]f32, // capture point, world
    box_min, box_max: [3]f32, // influence and parallax box, world
    fade, intensity:  f32,
    cube:             u32,    // the raw capture (level 0 drawn, mips generated for the prefilter)
    cube_size:        i32,
    ready:            bool,   // a full cube has been prefiltered into the slot
}

GL3D_Refprobe_Live :: struct {
    probes:     [GL3D_ENV_REFPROBES]GL3D_Live_Probe, // index = the env slot
    sched:      R3D_Refprobe_Schedule,
    size:       i32, // face size (0: no capture; the slots keep their last cube)
    far_z:      f32, // capture camera far plane (m; 0: 200)
    fbo:        u32,
    color:      u32, // the face being drawn (2D, size x size)
    depth:      u32,
    alloc:      i32, // size of color and depth
    resolve:    u32,
    // a face in progress
    active:     bool,
    slot, face: int,
    saved_cam:  R3D_Camera,
    saved_w:    i32,
    saved_h:    i32,
    saved_u:    GL3D_Env_Uniforms,
    face_vp:    linalg.Matrix4f32,
    faces:      int, // faces captured (stats)
    cubes:      int, // cubes completed
}

// Put a live probe in env slot `slot` (world-space box, unrotated). Slots
// from 0 up are captured in turn.
gl3d_refprobe_live_add :: proc(live: ^GL3D_Refprobe_Live, slot: int, center, box_min, box_max: [3]f32, fade: f32 = 0.5, intensity: f32 = 1) -> bool {
    if slot < 0 || slot >= GL3D_ENV_REFPROBES { return false }
    if slot >= 2 && !gl3d_env_units_ok() { return false }
    p := &live.probes[slot]
    p.on, p.center, p.box_min, p.box_max, p.fade, p.intensity = true, center, box_min, box_max, fade, intensity
    live.sched.count = max(live.sched.count, slot + 1)
    return true
}

// The tier: face size and frames between faces. A new size restarts the cube
// (the slot keeps showing the old one until the new one is in); size 0 frees
// the capture targets and, given the env, clears the live probes' slots (a
// tier without reflections shows the sky, not a stale cube).
gl3d_refprobe_live_set_quality :: proc(live: ^GL3D_Refprobe_Live, size, interval: int, env: ^GL3D_Env = nil) {
    n := i32(max(size, 0))
    live.sched.interval = n > 0 ? max(interval, 1) : 0
    if n == 0 && env != nil {
        for &p, slot in live.probes {
            if !p.on || !p.ready { continue }
            gl3d_env_set_reflection_probe(nil, env, slot, nil)
            p.ready = false
        }
    }
    if n == live.size { return }
    live.size = n
    live.sched.slot, live.sched.face = 0, 0
    refprobe_live_free_targets(live)
    for &p in live.probes {
        if p.cube != 0 { gl.DeleteTextures(1, &p.cube); p.cube = 0; p.cube_size = 0 }
    }
}

@(private="file")
refprobe_live_free_targets :: proc(live: ^GL3D_Refprobe_Live) {
    if live.color != 0 { gl.DeleteTextures(1, &live.color); live.color = 0 }
    if live.depth != 0 { gl.DeleteRenderbuffers(1, &live.depth); live.depth = 0 }
    if live.fbo != 0 { gl.DeleteFramebuffers(1, &live.fbo); live.fbo = 0 }
    live.alloc = 0
}

// Free the capture targets (the slots' prefiltered cubes belong to the env).
gl3d_refprobe_live_destroy :: proc(live: ^GL3D_Refprobe_Live) {
    refprobe_live_free_targets(live)
    for &p in live.probes { if p.cube != 0 { gl.DeleteTextures(1, &p.cube) } }
    if live.resolve != 0 { gl.DeleteProgram(live.resolve) }
    live^ = {}
}

// The face camera: yaw / pitch toward cube face f, a little wider than 90
// degrees (the resolve maps each cube texel back through it).
gl3d_refprobe_face_camera :: proc "contextless" (center: [3]f32, face: int, far_z: f32) -> R3D_Camera {
    yaw, pitch: f32
    switch face {
    case 0: yaw = math.PI / 2
    case 1: yaw = -math.PI / 2
    case 2: pitch = math.to_radians(f32(89.9))
    case 3: pitch = -math.to_radians(f32(89.9))
    case 4: yaw = math.PI
    }
    return {position = center, yaw = yaw, pitch = pitch, fov_y = 2 * math.atan(f32(1.06)), near_z = 0.05, far_z = far_z}
}

@(private="file")
refprobe_live_targets :: proc(live: ^GL3D_Refprobe_Live, p: ^GL3D_Live_Probe) -> bool {
    n := live.size
    if live.alloc != n {
        refprobe_live_free_targets(live)
        gl.GenFramebuffers(1, &live.fbo)
        gl.GenTextures(1, &live.color)
        gl.BindTexture(gl.TEXTURE_2D, live.color)
        gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA16F, n, n, 0, gl.RGBA, gl.FLOAT, nil)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        gl.BindTexture(gl.TEXTURE_2D, 0)
        gl.GenRenderbuffers(1, &live.depth)
        gl.BindRenderbuffer(gl.RENDERBUFFER, live.depth)
        gl.RenderbufferStorage(gl.RENDERBUFFER, gl.DEPTH_COMPONENT24, n, n)
        gl.BindRenderbuffer(gl.RENDERBUFFER, 0)
        live.alloc = n
    }
    if p.cube_size != n {
        if p.cube == 0 { gl.GenTextures(1, &p.cube) }
        gl.BindTexture(gl.TEXTURE_CUBE_MAP, p.cube)
        levels := cube_levels(n)
        for m in 0 ..< levels {
            s := n >> uint(m)
            for f in 0 ..< 6 {
                gl.TexImage2D(gl.TEXTURE_CUBE_MAP_POSITIVE_X + u32(f), m, gl.RGBA16F, s, s, 0, gl.RGBA, gl.FLOAT, nil)
            }
        }
        cube_params(levels)
        gl.BindTexture(gl.TEXTURE_CUBE_MAP, 0)
        p.cube_size = n
    }
    if live.resolve == 0 {
        ok: bool
        live.resolve, ok = gl3d_build_program(GL3D_POST_VERT, GL3D_REFPROBE_RESOLVE_FRAG)
        if !ok { report_eprintln("gl3d_refprobe: resolve program failed"); return false }
    }
    return true
}

// Set up face `face` of slot `slot`: the renderer's camera becomes the face
// camera, the target the face texture, the Env block loses its screen-space
// terms (reflections, GI, clustered lights) until the matching end.
@(private="file")
refprobe_live_begin_face :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, live: ^GL3D_Refprobe_Live, slot, face: int) -> bool {
    p := &live.probes[slot]
    if !p.on || live.size <= 0 || !refprobe_live_targets(live, p) { return false }
    live.active, live.slot, live.face = true, slot, face
    live.saved_cam, live.saved_w, live.saved_h = r.camera, r.width, r.height
    live.saved_u = env.uniforms
    far := live.far_z > 0 ? live.far_z : 200
    r.camera = gl3d_refprobe_face_camera(p.center, face, far)
    r.width, r.height = live.size, live.size
    live.face_vp = r3d_camera_view_proj(&r.camera, 1, false)
    u := &env.uniforms
    u.ssr.x, u.gi.x, u.cluster.x, u.hiz_p.w = 0, 0, 0, 0
    u.cluster_screen = {f32(live.size), f32(live.size), 0, 0}
    gl3d_env_upload_uniforms(env)
    gl3d_env_upload_frame(r)
    gl.BindFramebuffer(gl.FRAMEBUFFER, live.fbo)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, live.color, 0)
    gl.FramebufferRenderbuffer(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.RENDERBUFFER, live.depth)
    gl.Viewport(0, 0, live.size, live.size)
    gl.Enable(gl.DEPTH_TEST)
    gl.DepthFunc(gl.LESS)
    gl.DepthMask(true)
    gl.Enable(gl.BLEND)
    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA)
    gl.Disable(gl.CULL_FACE)
    gl.ClearColor(0, 0, 0, 0) // alpha 0 where nothing is drawn: the sky shows through (coverage)
    gl.Clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT)
    return true
}

// If a face is due this frame (the schedule), set it up and return true:
// draw the scene's opaque geometry (no sky, no UI), then call
// gl3d_refprobe_live_end. Call between the shadow passes and gl3d_begin_frame.
gl3d_refprobe_live_begin :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, live: ^GL3D_Refprobe_Live) -> bool {
    if live.active || live.size <= 0 { return false }
    slot, face, due := r3d_refprobe_schedule_next(&live.sched)
    if !due { return false }
    return refprobe_live_begin_face(r, env, live, slot, face)
}

// Resample the drawn face into the capture cube, prefilter the cube into the
// slot when it is complete, and restore the renderer and the Env block.
gl3d_refprobe_live_end :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, live: ^GL3D_Refprobe_Live) {
    if !live.active { return }
    live.active = false
    p := &live.probes[live.slot]
    n := live.size
    gl3d_flush(r)
    gl.FramebufferRenderbuffer(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.RENDERBUFFER, 0)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_CUBE_MAP_POSITIVE_X + u32(live.face), p.cube, 0)
    gl.Viewport(0, 0, n, n)
    gl.Disable(gl.DEPTH_TEST)
    gl.Disable(gl.BLEND)
    gl.UseProgram(live.resolve)
    gl.Uniform1i(gl.GetUniformLocation(live.resolve, "u_src"), 0)
    gl.Uniform1i(gl.GetUniformLocation(live.resolve, "u_face"), i32(live.face))
    gl.Uniform3f(gl.GetUniformLocation(live.resolve, "u_center"), p.center.x, p.center.y, p.center.z)
    gl.UniformMatrix4fv(gl.GetUniformLocation(live.resolve, "u_vp"), 1, false, &live.face_vp[0][0])
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, live.color)
    gl3d_draw_fullscreen(r)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, 0, 0)
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    live.faces += 1
    r.camera, r.width, r.height = live.saved_cam, live.saved_w, live.saved_h
    env.uniforms = live.saved_u
    if live.face == 5 {
        gl.BindTexture(gl.TEXTURE_CUBE_MAP, p.cube)
        gl.GenerateMipmap(gl.TEXTURE_CUBE_MAP)
        gl.BindTexture(gl.TEXTURE_CUBE_MAP, 0)
        if mips, ok := refprobe_prefilter(r, env, live.slot, p.cube, n); ok {
            refprobe_set_uniforms(env, live.slot, linalg.MATRIX4F32_IDENTITY, p.center, p.box_min, p.box_max, p.fade, p.intensity, mips)
            p.ready = true
            live.cubes += 1
        }
    }
    gl3d_env_upload_uniforms(env)
    gl3d_env_upload_frame(r)
    gl.Viewport(0, 0, r.width, r.height)
    gl.Enable(gl.DEPTH_TEST)
    gl.Enable(gl.BLEND)
}

// Capture all six faces of slot now (at load, or after a teleport): draw is
// called once per face between the begin and end.
gl3d_refprobe_live_capture_now :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, live: ^GL3D_Refprobe_Live, slot: int, draw: proc(user: rawptr), user: rawptr) -> bool {
    if live.active || slot < 0 || slot >= GL3D_ENV_REFPROBES { return false }
    for face in 0 ..< 6 {
        if !refprobe_live_begin_face(r, env, live, slot, face) { return false }
        draw(user)
        gl3d_refprobe_live_end(r, env, live)
    }
    return live.probes[slot].ready
}
