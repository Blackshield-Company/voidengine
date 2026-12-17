package voidengine

// Per-object motion vectors for TAA (high tier).
//
// The TAA resolve reprojects the history through the depth buffer, which is
// exact for the static world but wrong for anything that moves on its own
// (the rider, the horse). For those, draw them once more into a motion target
// after the scene: each vertex is transformed with this frame's and last
// frame's model matrix and joint palette, and the fragment writes the
// screen-space offset (uv units) to where that surface was a frame ago. The
// pass tests against the scene depth (no depth writes), so only visible
// pixels get object motion; everything else keeps the depth reprojection.
//
//   if gl3d_motion_begin(r, pbr) {
//       gl3d_motion_draw(r, pbr, &horse_gl, &horse_pose, horse_m, &horse_track)
//       gl3d_motion_end(r)
//   }
//
// One R3D_Motion_Track per drawn object keeps its previous model matrix and
// joint palettes (updated by gl3d_motion_draw).
//
// Wind-animated foliage (materials with wind > 0) sways on its own too, so
// inside the pass the static instanced draws can be repeated in foliage mode:
//
//   if gl3d_motion_foliage_begin(r, pbr) {
//       gl3d_pbr_draw_model_instanced(r, pbr, &grass_gl, nil, grass_instances) // or gl3d_pbr_draw_culled
//       gl3d_motion_foliage_end(r, pbr)
//   }
//
// Only the wind primitives are drawn (alpha-tested like the scene pass), each
// vertex displaced by the wind at this frame's time and bodies and at last
// frame's (kept in pbr.wind_prev by gl3d_motion_begin, which every frame should
// call). Non-wind primitives keep the static-world depth reprojection.

import "core:math/linalg"
import gl "vendor:OpenGL"

R3D_Motion_Track :: struct {
    model:  linalg.Matrix4f32,
    joints: [dynamic][dynamic]linalg.Matrix4f32, // per skin
    valid:  bool,
}

r3d_motion_track_destroy :: proc(t: ^R3D_Motion_Track) {
    for &j in t.joints { delete(j) }
    delete(t.joints)
    t^ = {}
}

// Screen-space motion (uv units) of a point between two clip positions: the
// CPU mirror of GL3D_MOTION_FRAG (tested in tests/test_motion.odin).
r3d_motion_uv :: proc "contextless" (cur_clip, prev_clip: [4]f32) -> [2]f32 {
    if cur_clip.w <= 0 || prev_clip.w <= 0 { return {0, 0} }
    c := cur_clip.xy / cur_clip.w
    p := prev_clip.xy / prev_clip.w
    return (c - p) * 0.5
}

// One step of the TAA 3x3 motion dilation (xy uv, w validity). Any valid
// sample beats an invalid one, even when its vector is exactly zero; only
// valid samples compete by magnitude.
r3d_motion_select :: proc "contextless" (best, candidate: [4]f32) -> [4]f32 {
    if candidate.w <= 0.5 { return best }
    if best.w <= 0.5 { return candidate }
    b2 := best.x * best.x + best.y * best.y
    c2 := candidate.x * candidate.x + candidate.y * candidate.y
    return c2 > b2 ? candidate : best
}

// Teleports and the first frame get no motion (history is reset or clamped).
R3D_MOTION_MAX_JUMP :: f32(6)

// Wind time and the bodies pushing plants aside at one frame.
R3D_Wind_State :: struct {
    time:  f32,
    push:  [2][4]f32,
    valid: bool,
}

// A wind clock that jumps more than this between frames (a cut, a pause, a
// fixed shot time) gives no wind motion that frame.
R3D_WIND_MAX_STEP :: f32(0.5)

// Roll the wind history one frame: returns last frame's state (this frame's
// when there is none or the clock jumped) and stores this frame's in `last`.
r3d_wind_state_advance :: proc "contextless" (last: ^R3D_Wind_State, time: f32, push: [2][4]f32) -> R3D_Wind_State {
    prev := last^
    cur := R3D_Wind_State{time, push, true}
    if !prev.valid || abs(time - prev.time) > R3D_WIND_MAX_STEP { prev = cur }
    last^ = cur
    return prev
}

// World-space displacement of a foliage vertex between last frame and this
// one (the CPU mirror of the foliage motion pass; `world` is the unswayed
// position, `origin` its instance origin).
r3d_wind_motion :: proc(world, origin: [3]f32, amp, height: f32, dir: [2]f32, prev, cur: R3D_Wind_State) -> [3]f32 {
    at :: proc(world, origin: [3]f32, amp, height: f32, dir: [2]f32, s: R3D_Wind_State) -> [3]f32 {
        if amp <= 0 { return {} }
        return r3d_wind_offset(world, origin, amp, height, s.time, dir) + r3d_plant_push(world, origin, height, s.push)
    }
    return at(world, origin, amp, height, dir, cur) - at(world, origin, amp, height, dir, prev)
}

r3d_motion_track_prev_model :: proc "contextless" (t: ^R3D_Motion_Track, model: linalg.Matrix4f32) -> linalg.Matrix4f32 {
    if !t.valid { return model }
    d := linalg.Vector3f32{model[3][0] - t.model[3][0], model[3][1] - t.model[3][1], model[3][2] - t.model[3][2]}
    if linalg.length(d) > R3D_MOTION_MAX_JUMP { return model }
    return t.model
}

GL3D_MOTION_VERT :: "#version 330 core\n" + `
layout(location=0) in vec3  a_pos;
layout(location=4) in uvec4 a_joints;
layout(location=5) in vec4  a_weights;
layout(std140) uniform Joints { mat4 u_joint[128]; };
layout(std140) uniform PrevJoints { mat4 u_prev_joint[128]; };
uniform mat4 u_model;
uniform mat4 u_prev_model;
uniform int  u_skinned;
uniform mat4 u_vp_jit;   // this frame, jittered (matches the scene depth)
uniform mat4 u_vp;       // this frame, unjittered
uniform mat4 u_prev_vp;  // last frame, unjittered
out vec4 v_cur;
out vec4 v_prev;
void main() {
    mat4 m = u_model, pm = u_prev_model;
    if (u_skinned == 1) {
        m = u_model * (a_weights.x * u_joint[a_joints.x] + a_weights.y * u_joint[a_joints.y]
                     + a_weights.z * u_joint[a_joints.z] + a_weights.w * u_joint[a_joints.w]);
        pm = u_prev_model * (a_weights.x * u_prev_joint[a_joints.x] + a_weights.y * u_prev_joint[a_joints.y]
                     + a_weights.z * u_prev_joint[a_joints.z] + a_weights.w * u_prev_joint[a_joints.w]);
    }
    vec4 w = m * vec4(a_pos, 1.0);
    v_cur = u_vp * w;
    v_prev = u_prev_vp * (pm * vec4(a_pos, 1.0));
    gl_Position = u_vp_jit * w;
}
`

GL3D_MOTION_FRAG :: `#version 330 core
in vec4 v_cur;
in vec4 v_prev;
out vec4 frag_color;
void main() {
    vec2 c = v_cur.xy / v_cur.w;
    vec2 p = v_prev.xy / max(v_prev.w, 1e-5);
    frag_color = vec4((c - p) * 0.5, 0.0, 1.0); // a = 1: object motion present
}
`

GL3D_MOTION_WIND_VERT :: "#version 330 core\n" + GL3D_PBR_SKIN_BLOCK + `
uniform vec2 u_uv_scale;
uniform float u_wind_prev_t;  // last frame's wind time
uniform vec4  u_push_prev[2]; // last frame's bodies
uniform mat4 u_vp_jit;
uniform mat4 u_vp;
uniform mat4 u_prev_vp;
out vec4 v_cur;
out vec4 v_prev;
out vec2 v_uv;
out vec4 v_color;
void main() {
    mat4 m = skin_matrix();
    vec4 base = m * vec4(a_pos, 1.0);
    vec4 cur = base, prev = base;
    cur.xyz += wind_offset(base.xyz, m[3].xyz);
    prev.xyz += wind_offset_at(base.xyz, m[3].xyz, u_wind_prev_t, u_push_prev[0], u_push_prev[1]);
    v_uv = a_uv * u_uv_scale;
    v_color = a_color;
    v_cur = u_vp * cur;
    v_prev = u_prev_vp * prev;
    gl_Position = u_vp_jit * cur;
}
`

GL3D_MOTION_WIND_FRAG :: `#version 330 core
in vec4 v_cur;
in vec4 v_prev;
in vec2 v_uv;
in vec4 v_color;
uniform sampler2D u_base_tex;
uniform vec4 u_base_color;
uniform float u_alpha_cutoff; // < 0: opaque
uniform int u_vertex_color;
out vec4 frag_color;
void main() {
    float a = u_base_color.a * texture(u_base_tex, v_uv).a;
    if (u_vertex_color == 1) a *= v_color.a;
    if (u_alpha_cutoff >= 0.0 && a < u_alpha_cutoff) discard;
    vec2 c = v_cur.xy / v_cur.w;
    vec2 p = v_prev.xy / max(v_prev.w, 1e-5);
    frag_color = vec4((c - p) * 0.5, 0.0, 1.0);
}
`

GL3D_MOTION_PREV_BINDING :: 5 // own binding: 2 is the Env block (GL3D_ENV_BINDING), read later by the volumetric passes

@(private="file")
gl3d_motion_init :: proc(r: ^GL3D_Renderer) -> bool {
    if r.motion_failed { return false }
    if r.motion_prog == 0 {
        ok: bool
        r.motion_prog, ok = gl3d_build_program(GL3D_MOTION_VERT, GL3D_MOTION_FRAG)
        if !ok { r.motion_failed = true; return false }
        if bi := gl.GetUniformBlockIndex(r.motion_prog, "Joints"); bi != gl.INVALID_INDEX { gl.UniformBlockBinding(r.motion_prog, bi, 1) }
        if bi := gl.GetUniformBlockIndex(r.motion_prog, "PrevJoints"); bi != gl.INVALID_INDEX { gl.UniformBlockBinding(r.motion_prog, bi, GL3D_MOTION_PREV_BINDING) }
    }
    if r.motion_fbo == 0 || r.motion_w != r.width || r.motion_h != r.height {
        gl3d_motion_free_target(r)
        r.motion_w, r.motion_h = r.width, r.height
        r.motion_fbo, r.motion_tex = gl3d_make_hdr_target(r.width, r.height)
        gl.BindTexture(gl.TEXTURE_2D, r.motion_tex)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
        gl.BindTexture(gl.TEXTURE_2D, 0)
        gl.BindFramebuffer(gl.FRAMEBUFFER, r.motion_fbo)
        gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, r.scene_depth_tex, 0)
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    }
    return true
}

@(private)
gl3d_motion_free_target :: proc(r: ^GL3D_Renderer) {
    if r.motion_fbo != 0 {
        gl.DeleteFramebuffers(1, &r.motion_fbo)
        gl.DeleteTextures(1, &r.motion_tex)
        r.motion_fbo, r.motion_tex = 0, 0
    }
}

// Start the motion pass (after the scene is drawn, before gl3d_end_frame).
// False when TAA is off or there is no history to reproject into. Call it
// every frame: it also rolls the foliage wind history.
gl3d_motion_begin :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr) -> bool {
    if pbr != nil { pbr.wind_prev = r3d_wind_state_advance(&pbr.wind_last, pbr.wind_time, pbr.push) }
    if !r.taa || !r.taa_valid || !gl3d_motion_init(r) { return false }
    gl3d_flush(r)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.motion_fbo)
    gl.Viewport(0, 0, r.width, r.height)
    gl.ClearColor(0, 0, 0, 0)
    gl.Clear(gl.COLOR_BUFFER_BIT)
    gl.Enable(gl.DEPTH_TEST)
    gl.DepthFunc(gl.LEQUAL)
    gl.DepthMask(false)
    gl.Disable(gl.BLEND)
    gl.Disable(gl.CULL_FACE)
    // the same surfaces as the scene pass: pull them a hair forward so the
    // LEQUAL test does not lose pixels to rounding
    gl.Enable(gl.POLYGON_OFFSET_FILL)
    gl.PolygonOffset(-1, -4)
    gl.UseProgram(r.motion_prog)
    aspect := gl3d_aspect(r)
    vp_jit := r3d_camera_view_proj(&r.camera, aspect, false)
    unjit := r.camera
    unjit.jitter = {0, 0}
    vp := r3d_camera_view_proj(&unjit, aspect, false)
    prev := r.taa_prev_vp
    gl.UniformMatrix4fv(gl.GetUniformLocation(r.motion_prog, "u_vp_jit"), 1, false, &vp_jit[0][0])
    gl.UniformMatrix4fv(gl.GetUniformLocation(r.motion_prog, "u_vp"), 1, false, &vp[0][0])
    gl.UniformMatrix4fv(gl.GetUniformLocation(r.motion_prog, "u_prev_vp"), 1, false, &prev[0][0])
    r.motion_drawn = true
    return true
}

// Draw one object's motion and remember this frame's transform in `track`.
// Static (non-skinned) primitives use the node transforms like the PBR path.
gl3d_motion_draw :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pose: ^R3D_Model_Pose, model: linalg.Matrix4f32, track: ^R3D_Motion_Track) {
    defer gl3d_motion_remember(track, pose, model)
    if r.motion_prog == 0 || !r.motion_drawn { return }
    prog := r.motion_prog
    loc_model := gl.GetUniformLocation(prog, "u_model")
    loc_prev := gl.GetUniformLocation(prog, "u_prev_model")
    loc_skin := gl.GetUniformLocation(prog, "u_skinned")
    prev_model := r3d_motion_track_prev_model(track, model)
    snap := prev_model == model && track.valid // teleport: no motion this frame
    for pi in 0 ..< len(gm.prims) {
        if gm.hidden[pi] || gm.prims[pi].index_count == 0 || gm.src.prims[pi].lod != gm.lod { continue }
        p := &gm.src.prims[pi]
        if p.skin >= 0 && pose != nil && p.skin < len(pose.joints) {
            cur := pose.joints[p.skin][:]
            n := min(len(cur), GL3D_PBR_MAX_JOINTS)
            prevj := cur[:n]
            if track.valid && !snap && p.skin < len(track.joints) && len(track.joints[p.skin]) >= n {
                prevj = track.joints[p.skin][:n]
            }
            gl3d_pbr_upload_joints(pbr, prevj, GL3D_MOTION_PREV_BINDING)
            gl3d_pbr_upload_joints(pbr, cur[:n])
            m, pm := model, prev_model
            gl.UniformMatrix4fv(loc_model, 1, false, &m[0][0])
            gl.UniformMatrix4fv(loc_prev, 1, false, &pm[0][0])
            gl.Uniform1i(loc_skin, 1)
        } else {
            m, pm := model, prev_model
            if pose != nil && p.node >= 0 && p.node < len(pose.global) {
                m = model * pose.global[p.node]
                pm = prev_model * pose.global[p.node]
            }
            gl.UniformMatrix4fv(loc_model, 1, false, &m[0][0])
            gl.UniformMatrix4fv(loc_prev, 1, false, &pm[0][0])
            gl.Uniform1i(loc_skin, 0)
        }
        gl.BindVertexArray(gm.prims[pi].vao)
        gl.DrawElements(gl.TRIANGLES, gm.prims[pi].index_count, gl.UNSIGNED_INT, nil)
    }
    gl.BindVertexArray(0)
}

// Keep this frame's transform for the next frame's motion (also when the
// pass is off, so it never starts from a stale pose).
@(private="file")
gl3d_motion_remember :: proc(track: ^R3D_Motion_Track, pose: ^R3D_Model_Pose, model: linalg.Matrix4f32) {
    track.model = model
    if pose != nil {
        if len(track.joints) < len(pose.joints) { resize(&track.joints, len(pose.joints)) }
        for j, si in pose.joints {
            resize(&track.joints[si], len(j))
            copy(track.joints[si][:], j[:])
        }
    }
    track.valid = true
}

gl3d_motion_end :: proc(r: ^GL3D_Renderer) {
    gl.Disable(gl.POLYGON_OFFSET_FILL)
    gl.DepthMask(true)
    gl.DepthFunc(gl.LESS)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.scene_fbo)
    gl.Viewport(0, 0, r.width, r.height)
}

// Switch the motion pass to foliage mode (inside gl3d_motion_begin/end): the
// instanced and culled PBR draws until gl3d_motion_foliage_end write the wind
// motion of their wind primitives instead of shading.
gl3d_motion_foliage_begin :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr) -> bool {
    if !r.motion_drawn || pbr == nil || r.motion_wind_failed { return false }
    if r.motion_wind_prog == 0 {
        ok: bool
        r.motion_wind_prog, ok = gl3d_build_program(GL3D_MOTION_WIND_VERT, GL3D_MOTION_WIND_FRAG)
        if !ok { r.motion_wind_failed = true; return false }
        if bi := gl.GetUniformBlockIndex(r.motion_wind_prog, "Joints"); bi != gl.INVALID_INDEX { gl.UniformBlockBinding(r.motion_wind_prog, bi, 1) }
    }
    prog := r.motion_wind_prog
    gl.UseProgram(prog)
    // the shared skin block declares the blend shape buffer: keep it off unit 0
    if l := gl.GetUniformLocation(prog, "u_morph_tex"); l >= 0 { gl.Uniform1i(l, GL3D_MORPH_UNIT) }
    if l := gl.GetUniformLocation(prog, "u_morph_n"); l >= 0 { gl.Uniform1i(l, 0) }
    if l := gl.GetUniformLocation(prog, "u_pal_tex"); l >= 0 { gl.Uniform1i(l, GL3D_PAL_UNIT) }
    if l := gl.GetUniformLocation(prog, "u_inst_ext"); l >= 0 { gl.Uniform1i(l, 0) }
    aspect := gl3d_aspect(r)
    vp_jit := r3d_camera_view_proj(&r.camera, aspect, false)
    unjit := r.camera
    unjit.jitter = {0, 0}
    vp := r3d_camera_view_proj(&unjit, aspect, false)
    prev := r.taa_prev_vp
    gl.UniformMatrix4fv(gl.GetUniformLocation(prog, "u_vp_jit"), 1, false, &vp_jit[0][0])
    gl.UniformMatrix4fv(gl.GetUniformLocation(prog, "u_vp"), 1, false, &vp[0][0])
    gl.UniformMatrix4fv(gl.GetUniformLocation(prog, "u_prev_vp"), 1, false, &prev[0][0])
    gl.Uniform1f(gl.GetUniformLocation(prog, "u_wind_prev_t"), pbr.wind_prev.time)
    gl.Uniform4fv(gl.GetUniformLocation(prog, "u_push_prev"), 2, &pbr.wind_prev.push[0][0])
    gl.Uniform4fv(gl.GetUniformLocation(prog, "u_push"), 2, &pbr.push[0][0])
    gl.Uniform2f(gl.GetUniformLocation(prog, "u_wind_dir"), pbr.wind_dir.x, pbr.wind_dir.y)
    gl.Uniform1i(gl.GetUniformLocation(prog, "u_base_tex"), 0)
    gl.VertexAttrib4f(10, 1, 1, 1, 1) // vertex color for meshes without COLOR_0
    pbr.motion_mode = true
    return true
}

gl3d_motion_foliage_end :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr) {
    pbr.motion_mode = false
    gl.BindVertexArray(0)
    gl.Disable(gl.CULL_FACE)
    gl.UseProgram(r.motion_prog)
}

// One model's wind primitives in foliage mode (gl3d_pbr_draw_impl routes here).
// Non-instanced models are treated as standing still apart from the wind.
@(private)
gl3d_motion_foliage_impl :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pose: ^R3D_Model_Pose, model: linalg.Matrix4f32, instances: []linalg.Matrix4f32) {
    if !r.motion_drawn || r.motion_wind_prog == 0 { return }
    prog := r.motion_wind_prog
    loc_model := gl.GetUniformLocation(prog, "u_model")
    loc_skin := gl.GetUniformLocation(prog, "u_skinned")
    loc_inst := gl.GetUniformLocation(prog, "u_instanced")
    loc_uv := gl.GetUniformLocation(prog, "u_uv_scale")
    loc_base := gl.GetUniformLocation(prog, "u_base_color")
    loc_cut := gl.GetUniformLocation(prog, "u_alpha_cutoff")
    loc_wind := gl.GetUniformLocation(prog, "u_wind")
    loc_vc := gl.GetUniformLocation(prog, "u_vertex_color")
    instanced := instances != nil
    gl.Uniform1i(loc_inst, instanced ? 1 : 0)
    def := r3d_default_material()
    for pi in 0 ..< len(gm.prims) {
        if gm.hidden[pi] || gm.prims[pi].index_count == 0 || gm.src.prims[pi].lod != gm.lod { continue }
        p := &gm.src.prims[pi]
        mt := &def
        if p.material >= 0 && p.material < len(gm.src.materials) { mt = &gm.src.materials[p.material] }
        if mt.wind <= 0 || mt.alpha_mode == .Blend { continue }
        if instanced {
            m := linalg.MATRIX4F32_IDENTITY
            if pose != nil && p.node >= 0 && p.node < len(pose.global) { m = pose.global[p.node] }
            gl.UniformMatrix4fv(loc_model, 1, false, &m[0][0])
            gl.Uniform1i(loc_skin, 0)
        } else {
            gl3d_pbr_prim_matrix(pbr, gm, pi, pose, model, loc_skin, loc_model)
        }
        gl.Uniform2f(loc_uv, mt.uv_scale.x, mt.uv_scale.y)
        gl.Uniform4f(loc_base, mt.base_color.x, mt.base_color.y, mt.base_color.z, mt.base_color.w)
        gl.Uniform1f(loc_cut, mt.alpha_mode == .Mask ? mt.alpha_cutoff : -1)
        gl.Uniform4f(loc_wind, mt.wind, mt.wind_height, pbr.wind_time, 0)
        gl.Uniform1i(loc_vc, mt.vertex_color && gm.prims[pi].cbo != 0 ? 1 : 0)
        gl.ActiveTexture(gl.TEXTURE0)
        bt := pbr.white_tex
        if mt.base_color_tex >= 0 && mt.base_color_tex < len(gm.tex_srgb) && gm.tex_srgb[mt.base_color_tex] != 0 { bt = gm.tex_srgb[mt.base_color_tex] }
        gl.BindTexture(gl.TEXTURE_2D, bt)
        gl3d_pbr_issue_draw(pbr, gm, pi, instanced, len(instances))
    }
    gl.BindVertexArray(0)
}
