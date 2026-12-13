package voidengine

// Draws R3D_Emitter particles (r3d_particles.odin) into the HDR scene after
// the opaque geometry and decals: camera-facing quads (streaks along the
// velocity when the emitter's def.stretch > 0), premultiplied so alpha and
// additive particles share one blend and one draw, sorted back to front.
// Each quad reads the scene depth: hidden parts are dropped and the quad
// fades where it nears a surface (soft particles), so smoke has no hard
// seams on the ground. Lit by nothing but its own colour (HDR, so bloom and
// exposure apply). gl3d_particles_submit queues an emitter for the frame;
// gl3d_end_frame draws and empties the queue.

import "core:fmt"
import "core:math/linalg"
import "core:slice"
import gl "vendor:OpenGL"

GL3D_PARTICLE_FLOATS :: 12 // pos 3, size 1, colour 4 (premultiplied), streak 3, additive 1

GL3D_Particles :: struct {
    queue:     [dynamic][GL3D_PARTICLE_FLOATS]f32,
    prog:      u32,
    vao:       u32,
    quad, inst: u32,
    failed:    bool,
    loc_vp, loc_right, loc_up, loc_cam, loc_screen, loc_near_far, loc_soft: i32,
}

GL3D_PARTICLE_VERT :: `#version 330 core
layout(location = 0) in vec2 a_corner;
layout(location = 1) in vec4 i_pos_size;
layout(location = 2) in vec4 i_color;
layout(location = 3) in vec4 i_streak_add;
uniform mat4 u_vp;
uniform vec3 u_right;
uniform vec3 u_up;
uniform vec3 u_cam;
out vec2 v_uv;
out vec4 v_color;
out float v_add;
out float v_streak;
void main() {
    vec3 p = i_pos_size.xyz;
    float s = i_pos_size.w;
    vec3 right = u_right;
    vec3 up = u_up;
    float len = length(i_streak_add.xyz);
    float half_h = s;
    v_streak = 0.0;
    if (len > 1e-4) {
        vec3 d = i_streak_add.xyz / len;
        vec3 side = cross(d, normalize(p - u_cam));
        if (dot(side, side) > 1e-8) {
            right = normalize(side);
            up = d;
            half_h = s + 0.5 * len;
            v_streak = 1.0;
        }
    }
    vec3 world = p + right * a_corner.x * s + up * a_corner.y * half_h;
    v_uv = a_corner;
    v_color = i_color;
    v_add = i_streak_add.w;
    gl_Position = u_vp * vec4(world, 1.0);
}
`

GL3D_PARTICLE_FRAG :: `#version 330 core
in vec2 v_uv;
in vec4 v_color;
in float v_add;
in float v_streak;
uniform sampler2D u_depth;
uniform vec2 u_screen;
uniform vec2 u_near_far;
uniform float u_soft;
out vec4 frag;
float linear_depth(float d) {
    float n = u_near_far.x, f = u_near_far.y;
    float z = d * 2.0 - 1.0;
    return 2.0 * n * f / (f + n - z * (f - n));
}
void main() {
    float m;
    if (v_streak > 0.5) {
        m = (1.0 - v_uv.x * v_uv.x) * (1.0 - pow(abs(v_uv.y), 4.0));
    } else {
        m = clamp(1.0 - dot(v_uv, v_uv), 0.0, 1.0);
        m *= m;
    }
    float scene = linear_depth(texture(u_depth, gl_FragCoord.xy / u_screen).r);
    float self = linear_depth(gl_FragCoord.z);
    float fade = clamp((scene - self) / u_soft, 0.0, 1.0);
    float a = v_color.a * m * fade;
    if (a <= 0.0005) discard;
    frag = vec4(v_color.rgb * a, v_add > 0.5 ? 0.0 : a);
}
`

@(private = "file")
gl3d_particles_init :: proc(P: ^GL3D_Particles) -> bool {
    if P.prog != 0 { return true }
    if P.failed { return false }
    ok: bool
    P.prog, ok = gl3d_build_program(GL3D_PARTICLE_VERT, GL3D_PARTICLE_FRAG)
    if !ok { report_eprintln("gl3d_particles: program failed"); P.failed = true; return false }
    P.loc_vp = gl.GetUniformLocation(P.prog, "u_vp")
    P.loc_right = gl.GetUniformLocation(P.prog, "u_right")
    P.loc_up = gl.GetUniformLocation(P.prog, "u_up")
    P.loc_cam = gl.GetUniformLocation(P.prog, "u_cam")
    P.loc_screen = gl.GetUniformLocation(P.prog, "u_screen")
    P.loc_near_far = gl.GetUniformLocation(P.prog, "u_near_far")
    P.loc_soft = gl.GetUniformLocation(P.prog, "u_soft")
    gl.UseProgram(P.prog)
    gl.Uniform1i(gl.GetUniformLocation(P.prog, "u_depth"), 0)
    gl.UseProgram(0)
    corners := [6][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, -1}, {1, 1}, {-1, 1}}
    gl.GenVertexArrays(1, &P.vao)
    gl.GenBuffers(1, &P.quad)
    gl.GenBuffers(1, &P.inst)
    gl.BindVertexArray(P.vao)
    gl.BindBuffer(gl.ARRAY_BUFFER, P.quad)
    gl.BufferData(gl.ARRAY_BUFFER, size_of(corners), &corners, gl.STATIC_DRAW)
    gl.EnableVertexAttribArray(0)
    gl.VertexAttribPointer(0, 2, gl.FLOAT, false, 8, 0)
    gl.BindBuffer(gl.ARRAY_BUFFER, P.inst)
    stride := i32(GL3D_PARTICLE_FLOATS * 4)
    for k in 0 ..< 3 {
        loc := u32(1 + k)
        gl.EnableVertexAttribArray(loc)
        gl.VertexAttribPointer(loc, 4, gl.FLOAT, false, stride, uintptr(k * 16))
        gl.VertexAttribDivisor(loc, 1)
    }
    gl.BindVertexArray(0)
    return true
}

// Queue an emitter's live particles for the frame being drawn.
gl3d_particles_submit :: proc(r: ^GL3D_Renderer, e: ^R3D_Emitter) {
    add := e.def.blend == .Additive ? f32(1) : 0
    for p in e.particles {
        c, s := r3d_particle_look(&e.def, p)
        if c.a <= 0 || s <= 0 { continue }
        st := p.vel * e.def.stretch
        append(&r.particles.queue, [GL3D_PARTICLE_FLOATS]f32{p.pos.x, p.pos.y, p.pos.z, s, c.r, c.g, c.b, c.a, st.x, st.y, st.z, add})
    }
}

// Particles queued this frame (before gl3d_end_frame draws them).
gl3d_particles_queued :: proc(r: ^GL3D_Renderer) -> int { return len(r.particles.queue) }

@(private)
gl3d_particles_draw :: proc(r: ^GL3D_Renderer) {
    P := &r.particles
    defer clear(&P.queue)
    if len(P.queue) == 0 || r.camera.ortho_height > 0 { return }
    if !gl3d_particles_init(P) { return }
    cam := r.camera
    // back to front
    Key :: struct { d: f32, i: int }
    keys := make([]Key, len(P.queue), context.temp_allocator)
    for q, i in P.queue {
        d := [3]f32{q[0], q[1], q[2]} - cam.position
        keys[i] = {linalg.dot(d, d), i}
    }
    slice.sort_by(keys, proc(a, b: Key) -> bool { return a.d > b.d })
    sorted := make([][GL3D_PARTICLE_FLOATS]f32, len(P.queue), context.temp_allocator)
    for k, i in keys { sorted[i] = P.queue[k.i] }

    was_depth := gl.IsEnabled(gl.DEPTH_TEST)
    was_cull := gl.IsEnabled(gl.CULL_FACE)
    was_blend := gl.IsEnabled(gl.BLEND)
    prev_fbo: i32
    gl.GetIntegerv(gl.FRAMEBUFFER_BINDING, &prev_fbo)
    aspect := f32(r.width) / f32(max(r.height, 1))
    vp := r3d_camera_view_proj(&cam, aspect, false)
    right, up, _ := r3d_camera_basis(&cam)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.scene_fbo)
    gl.Viewport(0, 0, r.width, r.height)
    gl.Disable(gl.DEPTH_TEST) // occlusion from the sampled scene depth
    gl.DepthMask(false)
    gl.Disable(gl.CULL_FACE)
    gl.Enable(gl.BLEND)
    gl.BlendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA)
    gl.UseProgram(P.prog)
    gl.UniformMatrix4fv(P.loc_vp, 1, false, &vp[0][0])
    gl.Uniform3f(P.loc_right, right.x, right.y, right.z)
    gl.Uniform3f(P.loc_up, up.x, up.y, up.z)
    gl.Uniform3f(P.loc_cam, cam.position.x, cam.position.y, cam.position.z)
    gl.Uniform2f(P.loc_screen, f32(r.width), f32(r.height))
    near := max(cam.near_z, 1e-4) // as r3d_perspective_gl uses them
    far := max(cam.far_z, near + 1e-3)
    gl.Uniform2f(P.loc_near_far, near, far)
    gl.Uniform1f(P.loc_soft, 0.25)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
    gl.BindVertexArray(P.vao)
    gl.BindBuffer(gl.ARRAY_BUFFER, P.inst)
    gl.BufferData(gl.ARRAY_BUFFER, len(sorted) * GL3D_PARTICLE_FLOATS * 4, raw_data(sorted), gl.STREAM_DRAW)
    gl.DrawArraysInstanced(gl.TRIANGLES, 0, 6, i32(len(sorted)))
    gl.BindVertexArray(0)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.UseProgram(0)
    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA)
    if was_blend { gl.Enable(gl.BLEND) } else { gl.Disable(gl.BLEND) }
    if was_cull { gl.Enable(gl.CULL_FACE) } else { gl.Disable(gl.CULL_FACE) }
    if was_depth { gl.Enable(gl.DEPTH_TEST) } else { gl.Disable(gl.DEPTH_TEST) }
    gl.DepthMask(true)
    gl.BindFramebuffer(gl.FRAMEBUFFER, u32(prev_fbo))
}

@(private)
gl3d_particles_free :: proc(r: ^GL3D_Renderer) {
    P := &r.particles
    if P.prog != 0 { gl.DeleteProgram(P.prog) }
    if P.vao != 0 { gl.DeleteVertexArrays(1, &P.vao) }
    if P.quad != 0 { gl.DeleteBuffers(1, &P.quad) }
    if P.inst != 0 { gl.DeleteBuffers(1, &P.inst) }
    delete(P.queue)
    P^ = {}
}
