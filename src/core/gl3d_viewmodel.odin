package voidengine

import gl "vendor:OpenGL"

// ============================================================================
// gl3d_viewmodel: the first-person viewmodel pass (CSH). Between begin and
// end the camera keeps its place and turn but uses the viewmodel's own FOV
// and a short near plane, and the depth buffer is cleared first, so the arms
// and the weapon draw over the world and never clip into a wall the player
// stands against. Draw them with the usual gl3d_pbr_draw_model calls (lit by
// the same env, lights and shadows). Call after the world, before the HUD.
// Vulkan: not yet (docs/KNOWN-GAPS.md); the pass is GL only.
// ============================================================================

@(private = "file")
vm_saved: R3D_Camera

gl3d_viewmodel_begin :: proc(r: ^GL3D_Renderer, cam: ^R3D_Camera, fov_y: f32) {
    gl3d_flush(r)
    vm_saved = cam^
    c := cam^
    c.fov_y = fov_y
    c.near_z = 0.01
    c.far_z = 10
    gl3d_set_camera(r, &c)
    gl.DepthMask(true)
    gl.Clear(gl.DEPTH_BUFFER_BIT)
}

gl3d_viewmodel_end :: proc(r: ^GL3D_Renderer) {
    gl3d_flush(r)
    gl3d_set_camera(r, &vm_saved)
}
