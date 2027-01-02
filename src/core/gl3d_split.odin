package voidengine

// Split screen on the GL renderer: 2 to 4 cameras drawn into sub-rectangles
// of one frame, then one shared post pass (exposure, bloom, grade, tonemap)
// and the game's UI over the whole frame, each player's HUD in its own
// rectangle (split_view_rects gives them in UI pixels).
//
//   ve.gl3d_begin_frame(r)
//   rects, n := ve.split_view_rects(players, layout, {sw, sh}, gap = 4)
//   for i in 0 ..< n {
//       (per-view shadows: gl3d_env_update(r, &env, &cams[i]) and the cascade passes)
//       ve.gl3d_view_begin(r, rects[i], {sw, sh}, &cams[i])
//       ve.gl3d_env_draw_sky(r, &env); draw the world ...
//       ve.gl3d_view_end(r)
//   }
//   ve.gl3d_end_frame(r)
//
// Inside a view the projection uses the view's aspect (gl3d_aspect), the
// draw is clipped to it, and gl3d_view_end draws that view's debug lines,
// decals and particles. A frame with more than one view skips the passes that
// need one camera for the whole frame: TAA (its history restarts after the
// split), SSAO and contact shadows, volumetric light and clouds, depth of
// field / motion blur and the Hi-Z pyramid (FXAA covers edges instead).
// Shadows: the cascades are fitted to one camera, so redraw them per view
// (between views is fine) or fit them to the player you care most about.
// One view (gl3d_view_begin once) behaves like a normal frame in a
// sub-rectangle (letterboxed cinematics, a picture in picture).

import gl "vendor:OpenGL"

// The aspect ratio the projection uses now: the view's inside
// gl3d_view_begin / _end, else the whole frame's.
gl3d_aspect :: proc "contextless" (r: ^GL3D_Renderer) -> f32 {
    if r.view_on { return f32(r.view_px[2]) / f32(max(r.view_px[3], 1)) }
    return f32(r.width) / f32(max(r.height, 1))
}

// Set the GL viewport to the current view (or the whole frame).
gl3d_view_viewport :: proc(r: ^GL3D_Renderer) {
    if r.view_on {
        gl.Viewport(r.view_px[0], r.view_px[1], r.view_px[2], r.view_px[3])
    } else {
        gl.Viewport(0, 0, r.width, r.height)
    }
}

// A UI rectangle (top-left origin, in screen pixels of a screen of `screen`
// size) as internal frame pixels with the origin at the bottom-left.
gl3d_view_px :: proc "contextless" (r: ^GL3D_Renderer, rect: Ui_Rect, screen: [2]f32) -> [4]i32 {
    sx := f32(r.width) / max(screen.x, 1)
    sy := f32(r.height) / max(screen.y, 1)
    x0 := i32(rect.x * sx + 0.5)
    x1 := i32((rect.x + rect.w) * sx + 0.5)
    y0 := i32(rect.y * sy + 0.5)
    y1 := i32((rect.y + rect.h) * sy + 0.5)
    x0, x1 = clampv(x0, 0, r.width), clampv(x1, 0, r.width)
    y0, y1 = clampv(y0, 0, r.height), clampv(y1, 0, r.height)
    return {x0, r.height - y1, max(x1 - x0, 1), max(y1 - y0, 1)}
}

// Start drawing one view: rect in screen pixels (screen = the UI's size, so
// the same rects place the HUD), cam the view's camera. Call between
// gl3d_begin_frame and gl3d_end_frame; shadow passes may run between views.
gl3d_view_begin :: proc(r: ^GL3D_Renderer, rect: Ui_Rect, screen: [2]f32, cam: ^R3D_Camera) {
    gl3d_flush(r) // the previous view's sprites
    r.view_px = gl3d_view_px(r, rect, screen)
    r.view_on = true
    r.views_frame += 1
    r.camera = cam^
    r.camera.jitter = {0, 0} // no TAA in split frames (see the header)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.scene_fbo)
    gl3d_view_viewport(r)
    gl.Enable(gl.SCISSOR_TEST)
    gl.Scissor(r.view_px[0], r.view_px[1], r.view_px[2], r.view_px[3])
    gl.Enable(gl.DEPTH_TEST)
    gl.DepthFunc(gl.LESS)
    gl.DepthMask(true)
    gl.Enable(gl.BLEND)
    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA)
    gl.Disable(gl.CULL_FACE)
    gl.ClearColor(0.02, 0.01, 0.05, 1.0)
    gl.Clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT)
    gl3d_env_upload_frame(r) // the Frame block for this camera and aspect
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.scene_fbo)
    gl3d_view_viewport(r)
}

// Finish the view: its sprites, debug lines, decals and particles, then the
// clip is lifted.
gl3d_view_end :: proc(r: ^GL3D_Renderer) {
    if !r.view_on { return }
    gl3d_flush(r)
    if len(r.lines) > 0 {
        gl.UseProgram(r.line_prog)
        uniforms := r3d_make_frame_uniforms(&r.camera, gl3d_aspect(r), false, r.ambient, r.lights[:], &r.sun, &r.atmosphere)
        gl.BindBuffer(gl.UNIFORM_BUFFER, r.ubo)
        gl.BufferSubData(gl.UNIFORM_BUFFER, 0, size_of(R3D_Frame_Uniforms), &uniforms)
        gl.BindBuffer(gl.ARRAY_BUFFER, r.line_vbo)
        n := len(r.lines)
        gl.BufferData(gl.ARRAY_BUFFER, n * R3D_DEBUG_VERTEX_STRIDE, nil, gl.STREAM_DRAW)
        gl.BufferSubData(gl.ARRAY_BUFFER, 0, n * R3D_DEBUG_VERTEX_STRIDE, raw_data(r.lines))
        gl.BindVertexArray(r.line_vao)
        gl.DrawArrays(gl.LINES, 0, i32(n))
        gl.BindVertexArray(0)
        clear(&r.lines)
    }
    gl3d_decals_draw(r)
    gl3d_particles_draw(r)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.scene_fbo)
    gl.Disable(gl.SCISSOR_TEST)
    r.view_on = false
    gl.Viewport(0, 0, r.width, r.height)
}

// gl3d_env_update for a view that is about to be drawn: the cascades fit the
// camera with the view's aspect (call before the view's shadow passes and
// gl3d_view_begin).
gl3d_env_update_view :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, cam: ^R3D_Camera, rect: Ui_Rect, screen: [2]f32) {
    was_on, was_px := r.view_on, r.view_px
    r.view_on, r.view_px = true, gl3d_view_px(r, rect, screen)
    gl3d_env_update(r, env, cam)
    r.view_on, r.view_px = was_on, was_px
}
