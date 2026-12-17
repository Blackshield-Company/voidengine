package voidengine

// ============================================================================
// gl3d_water: the GL view of a Water_World (water3d.odin).
//
// The surface: an ocean is a ring grid round the camera (fine near, coarse
// far, snapped to its own step so it does not swim), lakes and rivers a grid
// over their rectangle; the vertex shader raises it with the same sines as
// the CPU query (per-wave base phases from water_wave_phase0, so the drawn
// surface is the one boats float on). The fragment shader:
//   - reads a copy of the scene's colour and depth taken just before (the
//     water's own pass; no feedback): the water's thickness along the view
//     ray tints and fogs what is under it (Beer-Lambert to the body's tint
//     over its clarity), the refraction is offset by the surface normal;
//   - foam on the shoreline where the water is thin, broken by noise;
//   - the surface lit by the shared env path (env_light: the sky / IBL and
//     the local reflection probes, the sun's glint, shadows and fog), mixed
//     over the refraction by Fresnel.
// Underwater (the camera below the surface), gl3d_water_underwater tints and
// fogs the whole frame toward the deep colour over the clarity distance, and
// the surface seen from below is drawn as a bright, wavy ceiling.
//
//   gl3d_water_init(&gwt)
//   after the opaque scene, before gl3d_end_frame:
//   gl3d_water_draw(r, &gwt, &ww, &env)
//   if under: gl3d_water_underwater(r, &gwt, &ww, body)
// ============================================================================

import "core:math"
import gl "vendor:OpenGL"

GL3D_WATER_SCENE_UNIT :: 28
GL3D_WATER_DEPTH_UNIT :: 29

GL3D_WATER_VERT :: "#version 330 core\n" + GL3D_PBR_FRAME_BLOCK + `
layout(location=0) in vec2 a_xz;  // ocean: offset from the snapped centre; volumes: 0..1 over the rect
uniform vec4 u_wave[4];   // dir.x, dir.z, k, amplitude
uniform vec4 u_phase0;    // per wave: phase at local (0, 0)
uniform int  u_nwaves;
uniform float u_level;
uniform vec4 u_place;     // ocean: centre x, z, 0, 0; volume: x0, z0, x1, z1
uniform int  u_volume;
out vec3 v_world;
out vec2 v_slope;
void main() {
    vec2 xz = u_volume == 1 ? mix(u_place.xy, u_place.zw, a_xz) : u_place.xy + a_xz;
    float h = u_level;
    vec2 sl = vec2(0.0);
    for (int i = 0; i < 4; ++i) {
        if (i >= u_nwaves) break;
        vec4 w = u_wave[i];
        float ph = u_phase0[i] + w.z * dot(w.xy, xz);
        h += w.w * sin(ph);
        float c = w.w * w.z * cos(ph);
        sl += c * w.xy;
    }
    v_world = vec3(xz.x, h, xz.y);
    v_slope = sl;
    gl_Position = u_view_proj * vec4(v_world, 1.0);
}
`

GL3D_WATER_FRAG :: "#version 330 core\n" + GL3D_PBR_FRAME_BLOCK + GL3D_ENV_BLOCK + GL3D_ENV_FUNCS + `
in vec3 v_world;
in vec2 v_slope;
uniform sampler2D u_scene;   // the scene's colour before the water
uniform sampler2D u_sdepth;  // ... and its depth
uniform vec4 u_tint;         // rgb deep colour, a clarity (m)
uniform vec4 u_view;         // near, far, 1/width, 1/height
uniform float u_time;
uniform int u_below;         // the camera is under this surface
out vec4 frag_color;
float lin_depth(float d) {
    float n = u_view.x, f = u_view.y;
    float z = d * 2.0 - 1.0;
    return 2.0 * n * f / (f + n - z * (f - n));
}
float wnoise(vec2 p) {
    vec2 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = fract(sin(dot(i, vec2(127.1, 311.7))) * 43758.5453);
    float b = fract(sin(dot(i + vec2(1, 0), vec2(127.1, 311.7))) * 43758.5453);
    float c = fract(sin(dot(i + vec2(0, 1), vec2(127.1, 311.7))) * 43758.5453);
    float d = fract(sin(dot(i + vec2(1, 1), vec2(127.1, 311.7))) * 43758.5453);
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}
void main() {
    // small ripples on top of the swell (normal only)
    vec2 rp = v_world.xz * 0.9 + vec2(u_time * 0.35, u_time * 0.21);
    vec2 rip = vec2(wnoise(rp) - wnoise(rp + vec2(0.37, 0.0)), wnoise(rp) - wnoise(rp + vec2(0.0, 0.37))) * 0.35;
    vec3 N = normalize(vec3(-v_slope.x - rip.x, 1.0, -v_slope.y - rip.y));
    vec3 V = normalize(u_camera_pos.xyz - v_world);
    vec2 uv = gl_FragCoord.xy * u_view.zw;
    float surf = lin_depth(gl_FragCoord.z);
    float under = lin_depth(texture(u_sdepth, uv).r);
    float thick = max(under - surf, 0.0);
    // refraction: offset by the normal, kept off things in front of the water
    vec2 ruv = clamp(uv + N.xz * 0.035 * clamp(thick * 0.25, 0.0, 1.0), vec2(0.001), vec2(0.999));
    if (lin_depth(texture(u_sdepth, ruv).r) < surf) ruv = uv;
    vec3 refr = texture(u_scene, ruv).rgb;
    float clarity = max(u_tint.a, 0.5);
    float absorb = exp(-thick / clarity);
    vec3 deep = u_tint.rgb * (0.35 + 0.65 * max(-u_sun_dir.y, 0.0)) * u_sun_color.rgb * 0.6 + u_tint.rgb * 0.15;
    vec3 below = mix(deep, refr * vec3(0.82, 0.95, 0.97), absorb);
    if (u_below == 1) {
        // from under the surface: the bright, wavy ceiling (total internal
        // reflection beyond the window shows the deep colour)
        float win = smoothstep(0.55, 0.75, abs(dot(N, V)));
        vec3 sky = env_sky(normalize(refract(-V, -N, 1.33) + vec3(0.0, 0.001, 0.0)), false);
        frag_color = vec4(mix(deep * 0.6, sky * 0.8 + u_sun_color.rgb * 0.05, win), 1.0);
        return;
    }
    // the shoreline: foam where the water is thin
    float fn = wnoise(v_world.xz * 1.7 + vec2(u_time * 0.4, -u_time * 0.3)) * 0.6 + wnoise(v_world.xz * 4.1 - u_time * 0.5) * 0.4;
    float foam = (1.0 - smoothstep(0.05, 0.9, thick)) * smoothstep(0.35, 0.6, fn + (1.0 - smoothstep(0.0, 0.35, thick)) * 0.5);
    float ndv = max(dot(N, V), 0.0);
    float F = 0.02 + 0.98 * pow(1.0 - ndv, 5.0);
    // the surface through the shared lighting (sky, reflection probes, sun, shadows, fog)
    vec3 lit = e_wet.z < 0.5 ? env_light(N, vec3(0.0, 1.0, 0.0), V, vec3(0.0), 0.0, 0.06, 1.0, v_world) :
        env_light_kind(N, vec3(0.0, 1.0, 0.0), V, vec3(0.0), 0.0, 0.06, 1.0, v_world, 0);
    vec3 rd;
    float fog = env_fog_amount(v_world, rd);
    vec3 col = lit + below * (1.0 - F) * (1.0 - fog);
    vec3 foam_col = e_wet.z < 0.5 ? env_light(vec3(0.0, 1.0, 0.0), vec3(0.0, 1.0, 0.0), V, vec3(0.85), 0.0, 0.8, 1.0, v_world) :
        env_light_kind(vec3(0.0, 1.0, 0.0), vec3(0.0, 1.0, 0.0), V, vec3(0.85), 0.0, 0.8, 1.0, v_world, 0);
    col = mix(col, foam_col, foam * 0.85);
    if (any(isnan(col)) || any(isinf(col))) col = vec3(0.0);
    frag_color = vec4(max(col, vec3(0.0)), 1.0);
}
`

GL3D_WATER_UNDER_FRAG :: "#version 330 core\n" + GL3D_PBR_FRAME_BLOCK + `
in vec2 v_uv;
uniform sampler2D u_scene;
uniform sampler2D u_sdepth;
uniform vec4 u_tint;   // rgb deep colour, a clarity
uniform vec4 u_view;   // near, far, depth below the surface (m), 0
out vec4 frag_color;
void main() {
    float n = u_view.x, f = u_view.y;
    float z = texture(u_sdepth, v_uv).r * 2.0 - 1.0;
    float d = 2.0 * n * f / (f + n - z * (f - n));
    vec3 c = texture(u_scene, v_uv).rgb;
    float clarity = max(u_tint.a, 0.5);
    float k = 1.0 - exp(-d / clarity);
    // light fades with depth under the surface
    float dim = exp(-u_view.z / (clarity * 3.0));
    vec3 deep = u_tint.rgb * (0.4 + 0.6 * dim) * u_sun_color.rgb * 0.7 + u_tint.rgb * 0.1;
    vec3 col = mix(c * vec3(0.55, 0.85, 0.9) * (0.5 + 0.5 * dim), deep, k);
    frag_color = vec4(col, 1.0);
}
`

GL3D_WATER_FS_VERT :: `#version 330 core
layout(location=0) in vec2 a_pos;
out vec2 v_uv;
void main() { v_uv = a_pos * 0.5 + 0.5; gl_Position = vec4(a_pos, 0.0, 1.0); }
`

GL3D_Water :: struct {
    prog, under_prog, fs_prog_vao: u32,
    ocean_vao, ocean_vbo, ocean_ebo: u32,
    ocean_count: i32,
    ocean_step:  f32, // snap step of the ring grid
    patch_vao, patch_vbo, patch_ebo: u32,
    patch_count: i32,
    fs_vao, fs_vbo: u32,
    copy_fbo, copy_tex, copy_depth: u32,
    copy_w, copy_h: i32,
    loc: struct { wave, phase0, nwaves, level, place, volume, tint, view, time, below: i32 },
    uloc: struct { tint, view: i32 },
    ready: bool,
    radius: f32, // the ocean's reach (m)
}

// rings: the ocean grid's rings of quads outward; radius: its reach.
gl3d_water_init :: proc(gw: ^GL3D_Water, radius: f32 = 1800, rings := 96, segments := 128) -> bool {
    gw^ = {}
    ok: bool
    gw.prog, ok = gl3d_build_program(GL3D_WATER_VERT, GL3D_WATER_FRAG)
    if !ok { report_eprintln("gl3d_water: program failed"); return false }
    gw.under_prog, ok = gl3d_build_program(GL3D_WATER_FS_VERT, GL3D_WATER_UNDER_FRAG)
    if !ok { report_eprintln("gl3d_water: underwater program failed"); return false }
    gl3d_env_bind_program(gw.prog)
    p := gw.prog
    gl.UseProgram(p)
    gl.Uniform1i(gl.GetUniformLocation(p, "u_scene"), GL3D_WATER_SCENE_UNIT)
    gl.Uniform1i(gl.GetUniformLocation(p, "u_sdepth"), GL3D_WATER_DEPTH_UNIT)
    gw.loc.wave = gl.GetUniformLocation(p, "u_wave")
    gw.loc.phase0 = gl.GetUniformLocation(p, "u_phase0")
    gw.loc.nwaves = gl.GetUniformLocation(p, "u_nwaves")
    gw.loc.level = gl.GetUniformLocation(p, "u_level")
    gw.loc.place = gl.GetUniformLocation(p, "u_place")
    gw.loc.volume = gl.GetUniformLocation(p, "u_volume")
    gw.loc.tint = gl.GetUniformLocation(p, "u_tint")
    gw.loc.view = gl.GetUniformLocation(p, "u_view")
    gw.loc.time = gl.GetUniformLocation(p, "u_time")
    gw.loc.below = gl.GetUniformLocation(p, "u_below")
    up := gw.under_prog
    gl.UseProgram(up)
    gl.Uniform1i(gl.GetUniformLocation(up, "u_scene"), GL3D_WATER_SCENE_UNIT)
    gl.Uniform1i(gl.GetUniformLocation(up, "u_sdepth"), GL3D_WATER_DEPTH_UNIT)
    blk := gl.GetUniformBlockIndex(up, "Frame")
    if blk != gl.INVALID_INDEX { gl.UniformBlockBinding(up, blk, 0) }
    gw.uloc.tint = gl.GetUniformLocation(up, "u_tint")
    gw.uloc.view = gl.GetUniformLocation(up, "u_view")
    gl.UseProgram(0)

    // the ocean: rings whose radius grows quadratically (fine near the eye)
    verts := make([dynamic][2]f32, context.temp_allocator)
    idx := make([dynamic]u32, context.temp_allocator)
    append(&verts, [2]f32{0, 0})
    for r in 1 ..= rings {
        t := f32(r) / f32(rings)
        rr := radius * (0.012 * t + 0.988 * t * t)
        for s in 0 ..< segments {
            a := f32(s) / f32(segments) * math.TAU
            append(&verts, [2]f32{math.cos(a) * rr, math.sin(a) * rr})
        }
    }
    seg := u32(segments)
    for s in 0 ..< seg { append(&idx, 0, 1 + (s + 1) % seg, 1 + s) }
    for r in 0 ..< u32(rings - 1) {
        a0 := 1 + r * seg
        b0 := 1 + (r + 1) * seg
        for s in 0 ..< seg {
            s1 := (s + 1) % seg
            append(&idx, a0 + s, a0 + s1, b0 + s, b0 + s, a0 + s1, b0 + s1)
        }
    }
    gw.ocean_step = radius * 0.012 / f32(rings) * 2
    gw.radius = radius
    gw.ocean_vao, gw.ocean_vbo, gw.ocean_ebo, gw.ocean_count = water_mesh(verts[:], idx[:])
    // volumes: a 64 x 64 grid over 0..1
    clear(&verts); clear(&idx)
    G :: 64
    for j in 0 ..= G { for i in 0 ..= G { append(&verts, [2]f32{f32(i) / G, f32(j) / G}) } }
    for j in 0 ..< u32(G) {
        for i in 0 ..< u32(G) {
            a := j * (G + 1) + i
            append(&idx, a, a + G + 1, a + 1, a + 1, a + G + 1, a + G + 2)
        }
    }
    gw.patch_vao, gw.patch_vbo, gw.patch_ebo, gw.patch_count = water_mesh(verts[:], idx[:])
    fs := [6][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, -1}, {1, 1}, {-1, 1}}
    gl.GenVertexArrays(1, &gw.fs_vao)
    gl.BindVertexArray(gw.fs_vao)
    gl.GenBuffers(1, &gw.fs_vbo)
    gl.BindBuffer(gl.ARRAY_BUFFER, gw.fs_vbo)
    gl.BufferData(gl.ARRAY_BUFFER, size_of(fs), &fs, gl.STATIC_DRAW)
    gl.EnableVertexAttribArray(0)
    gl.VertexAttribPointer(0, 2, gl.FLOAT, false, size_of([2]f32), 0)
    gl.BindVertexArray(0)
    gw.ready = true
    return true
}

@(private="file")
water_mesh :: proc(verts: [][2]f32, idx: []u32) -> (vao, vbo, ebo: u32, count: i32) {
    gl.GenVertexArrays(1, &vao)
    gl.BindVertexArray(vao)
    gl.GenBuffers(1, &vbo)
    gl.BindBuffer(gl.ARRAY_BUFFER, vbo)
    gl.BufferData(gl.ARRAY_BUFFER, len(verts) * size_of([2]f32), raw_data(verts), gl.STATIC_DRAW)
    gl.EnableVertexAttribArray(0)
    gl.VertexAttribPointer(0, 2, gl.FLOAT, false, size_of([2]f32), 0)
    gl.GenBuffers(1, &ebo)
    gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, ebo)
    gl.BufferData(gl.ELEMENT_ARRAY_BUFFER, len(idx) * size_of(u32), raw_data(idx), gl.STATIC_DRAW)
    gl.BindVertexArray(0)
    return vao, vbo, ebo, i32(len(idx))
}

gl3d_water_destroy :: proc(gw: ^GL3D_Water) {
    if !gw.ready { return }
    gl.DeleteProgram(gw.prog)
    gl.DeleteProgram(gw.under_prog)
    vaos := [?]u32{gw.ocean_vao, gw.patch_vao, gw.fs_vao}
    bufs := [?]u32{gw.ocean_vbo, gw.ocean_ebo, gw.patch_vbo, gw.patch_ebo, gw.fs_vbo}
    for v in vaos { vv := v; gl.DeleteVertexArrays(1, &vv) }
    for b in bufs { bb := b; gl.DeleteBuffers(1, &bb) }
    if gw.copy_fbo != 0 {
        gl.DeleteFramebuffers(1, &gw.copy_fbo)
        gl.DeleteTextures(1, &gw.copy_tex)
        gl.DeleteTextures(1, &gw.copy_depth)
    }
    gw^ = {}
}

// Copy the scene's colour and depth (the water samples them; it cannot read
// the targets it draws into).
@(private="file")
water_copy_scene :: proc(r: ^GL3D_Renderer, gw: ^GL3D_Water) {
    w, h := r.width, r.height
    if gw.copy_fbo == 0 || gw.copy_w != w || gw.copy_h != h {
        if gw.copy_fbo != 0 {
            gl.DeleteFramebuffers(1, &gw.copy_fbo)
            gl.DeleteTextures(1, &gw.copy_tex)
            gl.DeleteTextures(1, &gw.copy_depth)
        }
        gl.GenTextures(1, &gw.copy_tex)
        gl.BindTexture(gl.TEXTURE_2D, gw.copy_tex)
        gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA16F, w, h, 0, gl.RGBA, gl.FLOAT, nil)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        gl.GenTextures(1, &gw.copy_depth)
        gl.BindTexture(gl.TEXTURE_2D, gw.copy_depth)
        gl.TexImage2D(gl.TEXTURE_2D, 0, gl.DEPTH_COMPONENT24, w, h, 0, gl.DEPTH_COMPONENT, gl.UNSIGNED_INT, nil)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        gl.BindTexture(gl.TEXTURE_2D, 0)
        gl.GenFramebuffers(1, &gw.copy_fbo)
        gl.BindFramebuffer(gl.FRAMEBUFFER, gw.copy_fbo)
        gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, gw.copy_tex, 0)
        gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, gw.copy_depth, 0)
        if gl.CheckFramebufferStatus(gl.FRAMEBUFFER) != gl.FRAMEBUFFER_COMPLETE { report_eprintln("gl3d_water: copy target incomplete") }
        gw.copy_w, gw.copy_h = w, h
    }
    gl.BindFramebuffer(gl.READ_FRAMEBUFFER, r.scene_fbo)
    gl.BindFramebuffer(gl.DRAW_FRAMEBUFFER, gw.copy_fbo)
    gl.BlitFramebuffer(0, 0, w, h, 0, 0, w, h, gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT, gl.NEAREST)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.scene_fbo)
    gl.Viewport(0, 0, w, h)
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_WATER_SCENE_UNIT)
    gl.BindTexture(gl.TEXTURE_2D, gw.copy_tex)
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_WATER_DEPTH_UNIT)
    gl.BindTexture(gl.TEXTURE_2D, gw.copy_depth)
    gl.ActiveTexture(gl.TEXTURE0)
}

// Every water body, after the opaque scene (gl3d_begin_frame .. here); the
// env must be updated this frame.
gl3d_water_draw :: proc(r: ^GL3D_Renderer, gw: ^GL3D_Water, ww: ^Water_World, env: ^GL3D_Env) {
    if !gw.ready || len(ww.bodies) == 0 { return }
    gl3d_flush(r)
    water_copy_scene(r, gw)
    gl3d_env_upload_frame(r)
    gl3d_env_bind(env)
    gl.UseProgram(gw.prog)
    cam := &r.camera
    gl.Uniform4f(gw.loc.view, cam.near_z, cam.far_z, 1 / f32(r.width), 1 / f32(r.height))
    gl.Uniform1f(gw.loc.time, f32(math.mod(ww.time, 1000)))
    gl.Enable(gl.DEPTH_TEST)
    gl.DepthMask(true)
    gl.Disable(gl.BLEND)
    gl.Disable(gl.CULL_FACE)
    eye := cam.position
    for &b, bi in ww.bodies {
        waves: [4][4]f32
        ph: [4]f32
        for i in 0 ..< b.n_waves {
            w := b.waves[i]
            waves[i] = {w.dir.x, w.dir.y, math.TAU / w.wavelength, w.amplitude}
            ph[i] = water_wave_phase0(ww, &b, i)
        }
        gl.Uniform4fv(gw.loc.wave, 4, &waves[0][0])
        gl.Uniform4f(gw.loc.phase0, ph[0], ph[1], ph[2], ph[3])
        gl.Uniform1i(gw.loc.nwaves, i32(b.n_waves))
        gl.Uniform1f(gw.loc.level, b.level)
        gl.Uniform4f(gw.loc.tint, b.tint.r, b.tint.g, b.tint.b, b.clarity)
        s := water_sample(ww, eye.x, eye.z)
        below := s.ok && s.body == bi && eye.y < s.height
        gl.Uniform1i(gw.loc.below, below ? 1 : 0)
        if b.kind == .Ocean {
            st := gw.ocean_step
            cx := f32(math.round(f64(eye.x / st))) * st
            cz := f32(math.round(f64(eye.z / st))) * st
            gl.Uniform4f(gw.loc.place, cx, cz, 0, 0)
            gl.Uniform1i(gw.loc.volume, 0)
            gl.BindVertexArray(gw.ocean_vao)
            gl.DrawElements(gl.TRIANGLES, gw.ocean_count, gl.UNSIGNED_INT, nil)
        } else {
            gl.Uniform4f(gw.loc.place, b.rect[0], b.rect[1], b.rect[2], b.rect[3])
            gl.Uniform1i(gw.loc.volume, 1)
            gl.BindVertexArray(gw.patch_vao)
            gl.DrawElements(gl.TRIANGLES, gw.patch_count, gl.UNSIGNED_INT, nil)
        }
    }
    gl.BindVertexArray(0)
    gl.Enable(gl.BLEND)
    gl.UseProgram(0)
}

// The camera is `depth` metres under body `bi`: tint and fog the frame
// (after gl3d_water_draw, before gl3d_end_frame).
gl3d_water_underwater :: proc(r: ^GL3D_Renderer, gw: ^GL3D_Water, ww: ^Water_World, bi: int, depth: f32) {
    if !gw.ready || bi < 0 || bi >= len(ww.bodies) { return }
    gl3d_flush(r)
    water_copy_scene(r, gw)
    b := &ww.bodies[bi]
    gl.UseProgram(gw.under_prog)
    gl.Uniform4f(gw.uloc.tint, b.tint.r, b.tint.g, b.tint.b, b.clarity)
    gl.Uniform4f(gw.uloc.view, r.camera.near_z, r.camera.far_z, max(depth, 0), 0)
    gl.Disable(gl.DEPTH_TEST)
    gl.DepthMask(false)
    gl.Disable(gl.BLEND)
    gl.BindVertexArray(gw.fs_vao)
    gl.DrawArrays(gl.TRIANGLES, 0, 6)
    gl.BindVertexArray(0)
    gl.Enable(gl.DEPTH_TEST)
    gl.DepthMask(true)
    gl.Enable(gl.BLEND)
    gl.UseProgram(0)
}
