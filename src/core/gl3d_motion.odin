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

// Teleports and the first frame get no motion (history is reset or clamped).
R3D_MOTION_MAX_JUMP :: f32(6)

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
// False when TAA is off or there is no history to reproject into.
gl3d_motion_begin :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr) -> bool {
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
    aspect := f32(r.width) / f32(max(r.height, 1))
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
