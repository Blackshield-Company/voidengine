package voidengine

// ============================================================================
// gl3d_decals: projected box decals (rendering roadmap Phase 7c) for the
// forward renderer. Each decal is an oriented box; after the opaque scene,
// its back faces are drawn, every covered pixel rebuilds its world position
// from the depth buffer, and pixels inside the box get a procedural mask
// (fbm blobs; no textures) that multiplies the lit colour by the kind's tint:
//   Mud    dark wet earth on the ground (doorways, trails)
//   Moss   green growth rising from the bottom of the box (wall bases)
//   Damp   darker, slightly green rising damp (wall bases)
//   Soot   grey-black (hearths, torch brackets)
//   Blood  dark red splashes
// Multiplying the lit colour (no G-buffer to edit) suits these darkening
// decals; they cannot add light or change the specular. gl3d_decals_submit
// queues decals for the frame being drawn.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import gl "vendor:OpenGL"

R3D_Decal_Kind :: enum { Mud, Moss, Damp, Soot, Blood }

R3D_Decal :: struct {
    center:  [3]f32,
    half:    [3]f32, // half extents in metres (x, z across, y the projection axis: up)
    yaw:     f32,    // radians about +y
    kind:    R3D_Decal_Kind,
    opacity: f32,    // 0..1 (0 -> 1)
    seed:    f32,    // varies the noise
}

GL3D_Decals :: struct {
    queue:   [dynamic]R3D_Decal,
    prog:    u32,
    vao, vbo: u32,
    failed:  bool,
    loc_vp, loc_inv_vp, loc_model, loc_to_local, loc_tint, loc_kind, loc_screen: i32,
}

// Linear multiplicative tint per kind.
r3d_decal_tint :: proc "contextless" (k: R3D_Decal_Kind) -> [3]f32 {
    switch k {
    case .Mud:   return {0.42, 0.33, 0.24}
    case .Moss:  return {0.38, 0.55, 0.22}
    case .Damp:  return {0.45, 0.48, 0.38}
    case .Soot:  return {0.22, 0.21, 0.20}
    case .Blood: return {0.32, 0.04, 0.03}
    }
    return {1, 1, 1}
}

// World -> unit-cube local transform of a decal box ([-1, 1] inside).
r3d_decal_to_local :: proc "contextless" (d: R3D_Decal) -> linalg.Matrix4f32 {
    c, s := math.cos(d.yaw), math.sin(d.yaw)
    hx, hy, hz := max(d.half.x, 1e-3), max(d.half.y, 1e-3), max(d.half.z, 1e-3)
    // inverse of T(center) * R_y(yaw) * S(half)
    m: linalg.Matrix4f32
    m[0] = {c / hx, 0, s / hz, 0}
    m[1] = {0, 1 / hy, 0, 0}
    m[2] = {-s / hx, 0, c / hz, 0}
    dx, dy, dz := d.center.x, d.center.y, d.center.z
    m[3] = {-(c * dx - s * dz) / hx, -dy / hy, -(s * dx + c * dz) / hz, 1}
    return m
}

GL3D_DECAL_VERT :: `#version 330 core
layout(location=0) in vec3 a_pos;
uniform mat4 u_vp;
uniform mat4 u_model;
void main() { gl_Position = u_vp * (u_model * vec4(a_pos, 1.0)); }
`

GL3D_DECAL_FRAG :: `#version 330 core
uniform sampler2D u_depth;
uniform mat4 u_inv_vp;
uniform mat4 u_to_local;
uniform vec4 u_tint;   // rgb multiplier, a opacity
uniform vec2 u_kind;   // kind, seed
uniform vec2 u_screen;
out vec4 frag_color;
float hash12(vec2 p) { vec3 p3 = fract(vec3(p.xyx) * 0.1031); p3 += dot(p3, p3.yzx + 33.33); return fract((p3.x + p3.y) * p3.z); }
float vnoise(vec2 p) {
    vec2 i = floor(p), f = fract(p);
    vec2 u = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash12(i), hash12(i + vec2(1, 0)), u.x), mix(hash12(i + vec2(0, 1)), hash12(i + vec2(1, 1)), u.x), u.y);
}
float fbm(vec2 p) { return vnoise(p) * 0.5 + vnoise(p * 2.1 + 3.1) * 0.3 + vnoise(p * 4.7 + 7.7) * 0.2; }
void main() {
    vec2 uv = gl_FragCoord.xy / u_screen;
    float d = texture(u_depth, uv).r;
    if (d >= 0.99999) discard;
    vec4 w = u_inv_vp * vec4(uv * 2.0 - 1.0, d * 2.0 - 1.0, 1.0);
    vec3 P = w.xyz / w.w;
    vec3 l = (u_to_local * vec4(P, 1.0)).xyz;
    if (any(greaterThan(abs(l), vec3(1.0)))) discard;
    int kind = int(u_kind.x + 0.5);
    vec2 q = l.xz * 2.2 + u_kind.y * 17.0;
    float n = fbm(q);
    float edge = 1.0 - smoothstep(0.65, 1.0, max(abs(l.x), abs(l.z)));
    float h = l.y * 0.5 + 0.5; // 0 at the bottom of the box, 1 at the top
    float mask;
    if (kind == 1 || kind == 2) {
        // rising from the ground: dense at the bottom, ragged upper edge
        // across the box (z) it is uniform: the wall can sit anywhere inside it
        float v = fbm(vec2(l.x * 2.2 + l.z * 0.7 + u_kind.y * 17.0, h * 3.0) * 1.3);
        mask = smoothstep(0.4, 0.56, (1.0 - h) * 0.95 + v * 0.5 - 0.22) * (1.0 - smoothstep(0.8, 1.0, abs(l.x)));
    } else if (kind == 4) {
        mask = smoothstep(0.62, 0.7, n + 0.25 * (1.0 - length(l.xz))) * (1.0 - smoothstep(0.4, 1.0, abs(l.y)));
    } else {
        mask = smoothstep(0.45, 0.6, n + 0.3 * (1.0 - length(l.xz))) * edge * (1.0 - smoothstep(0.4, 1.0, abs(l.y)));
    }
    float a = clamp(mask * u_tint.a, 0.0, 1.0);
    frag_color = vec4(mix(vec3(1.0), u_tint.rgb, a), 1.0); // blend DST_COLOR, ZERO: multiplies the lit scene
}
`

// Queue decals for the frame being drawn (cleared after it is drawn).
gl3d_decals_submit :: proc(r: ^GL3D_Renderer, decals: []R3D_Decal) {
    append(&r.decals.queue, ..decals)
}

@(private="file")
gl3d_decals_init :: proc(D: ^GL3D_Decals) -> bool {
    if D.prog != 0 { return true }
    if D.failed { return false }
    ok: bool
    D.prog, ok = gl3d_build_program(GL3D_DECAL_VERT, GL3D_DECAL_FRAG)
    if !ok { report_eprintln("gl3d_decals: program failed"); D.failed = true; return false }
    D.loc_vp = gl.GetUniformLocation(D.prog, "u_vp")
    D.loc_inv_vp = gl.GetUniformLocation(D.prog, "u_inv_vp")
    D.loc_model = gl.GetUniformLocation(D.prog, "u_model")
    D.loc_to_local = gl.GetUniformLocation(D.prog, "u_to_local")
    D.loc_tint = gl.GetUniformLocation(D.prog, "u_tint")
    D.loc_kind = gl.GetUniformLocation(D.prog, "u_kind")
    D.loc_screen = gl.GetUniformLocation(D.prog, "u_screen")
    gl.UseProgram(D.prog)
    gl.Uniform1i(gl.GetUniformLocation(D.prog, "u_depth"), 0)
    gl.UseProgram(0)
    // unit cube, 12 triangles
    P :: [8][3]f32{{-1, -1, -1}, {1, -1, -1}, {1, 1, -1}, {-1, 1, -1}, {-1, -1, 1}, {1, -1, 1}, {1, 1, 1}, {-1, 1, 1}}
    I :: [36]int{0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7, 0, 1, 5, 0, 5, 4, 3, 7, 6, 3, 6, 2, 0, 4, 7, 0, 7, 3, 1, 2, 6, 1, 6, 5}
    verts: [36][3]f32
    pts := P
    idx := I
    for k in 0 ..< 36 { verts[k] = pts[idx[k]] }
    gl.GenVertexArrays(1, &D.vao)
    gl.GenBuffers(1, &D.vbo)
    gl.BindVertexArray(D.vao)
    gl.BindBuffer(gl.ARRAY_BUFFER, D.vbo)
    gl.BufferData(gl.ARRAY_BUFFER, size_of(verts), &verts, gl.STATIC_DRAW)
    gl.EnableVertexAttribArray(0)
    gl.VertexAttribPointer(0, 3, gl.FLOAT, false, 12, 0)
    gl.BindVertexArray(0)
    return true
}

// Draw the queued decals into the scene target now and empty the queue. Call
// it after the world and before the characters so the decals land on the
// ground and walls only; gl3d_end_frame flushes whatever is still queued.
gl3d_decals_flush :: proc(r: ^GL3D_Renderer) {
    gl3d_flush(r)
    gl3d_decals_draw(r)
}

@(private)
gl3d_decals_draw :: proc(r: ^GL3D_Renderer) {
    D := &r.decals
    defer clear(&D.queue)
    if len(D.queue) == 0 || r.camera.ortho_height > 0 { return }
    if !gl3d_decals_init(D) { return }
    was_depth := gl.IsEnabled(gl.DEPTH_TEST)
    was_cull := gl.IsEnabled(gl.CULL_FACE)
    was_blend := gl.IsEnabled(gl.BLEND)
    prev_fbo: i32
    gl.GetIntegerv(gl.FRAMEBUFFER_BINDING, &prev_fbo)
    aspect := f32(r.width) / f32(max(r.height, 1))
    vp := r3d_camera_view_proj(&r.camera, aspect, false)
    inv := linalg.inverse(vp)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.scene_fbo)
    gl.Viewport(0, 0, r.width, r.height)
    gl.Disable(gl.DEPTH_TEST)
    gl.DepthMask(false)
    gl.Enable(gl.CULL_FACE)
    gl.CullFace(gl.FRONT) // back faces: covers the box even with the camera inside it
    gl.Enable(gl.BLEND)
    gl.BlendFunc(gl.DST_COLOR, gl.ZERO)
    gl.UseProgram(D.prog)
    gl.UniformMatrix4fv(D.loc_vp, 1, false, &vp[0][0])
    gl.UniformMatrix4fv(D.loc_inv_vp, 1, false, &inv[0][0])
    gl.Uniform2f(D.loc_screen, f32(r.width), f32(r.height))
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
    gl.BindVertexArray(D.vao)
    for d in D.queue {
        to_local := r3d_decal_to_local(d)
        model := linalg.inverse(to_local)
        tint := r3d_decal_tint(d.kind)
        op := d.opacity > 0 ? d.opacity : 1
        gl.UniformMatrix4fv(D.loc_model, 1, false, &model[0][0])
        gl.UniformMatrix4fv(D.loc_to_local, 1, false, &to_local[0][0])
        gl.Uniform4f(D.loc_tint, tint.x, tint.y, tint.z, op)
        gl.Uniform2f(D.loc_kind, f32(d.kind), d.seed)
        gl.DrawArrays(gl.TRIANGLES, 0, 36)
    }
    gl.BindVertexArray(0)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.UseProgram(0)
    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA)
    gl.CullFace(gl.BACK)
    if was_blend { gl.Enable(gl.BLEND) } else { gl.Disable(gl.BLEND) }
    if was_cull { gl.Enable(gl.CULL_FACE) } else { gl.Disable(gl.CULL_FACE) }
    if was_depth { gl.Enable(gl.DEPTH_TEST) } else { gl.Disable(gl.DEPTH_TEST) }
    gl.DepthMask(true)
    gl.BindFramebuffer(gl.FRAMEBUFFER, u32(prev_fbo))
}

@(private)
gl3d_decals_free :: proc(r: ^GL3D_Renderer) {
    D := &r.decals
    if D.prog != 0 { gl.DeleteProgram(D.prog) }
    if D.vao != 0 { gl.DeleteVertexArrays(1, &D.vao) }
    if D.vbo != 0 { gl.DeleteBuffers(1, &D.vbo) }
    delete(D.queue)
    D^ = {}
}
