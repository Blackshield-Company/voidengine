package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

// Phase 8h: the CPU mirror of the GPU instance cull. The world sphere follows
// the instance matrix and its largest axis scale (plus the sway pad); spheres
// ahead survive, spheres behind the eye or past the far plane do not.
@(test)
test_cull_instance :: proc(t: ^testing.T) {
    cam: engine.R3D_Camera
    cam.fov_y = math.PI / 2
    cam.near_z = 0.1
    cam.far_z = 100
    fr := engine.r3d_frustum_from_matrix(engine.r3d_camera_view_proj(&cam, 1, false))

    ahead := linalg.matrix4_translate_f32({0, 0, -10}) * linalg.matrix4_scale_f32({1, 3, 2})
    c, r, vis := engine.r3d_cull_instance(ahead, {0, 1, 0}, 1, &fr)
    testing.expect(t, vis)
    testing.expect(t, abs(c.x) < 1e-4 && abs(c.y - 3) < 1e-4 && abs(c.z + 10) < 1e-4)
    testing.expect(t, abs(r - (3 + engine.GL3D_CULL_PAD)) < 1e-4)

    _, _, behind := engine.r3d_cull_instance(linalg.matrix4_translate_f32({0, 0, 10}), {}, 1, &fr)
    testing.expect(t, !behind)
    _, _, far := engine.r3d_cull_instance(linalg.matrix4_translate_f32({0, 0, -200}), {}, 1, &fr)
    testing.expect(t, !far)
    // Just outside the side plane, but the padded radius still reaches in.
    _, _, edge := engine.r3d_cull_instance(linalg.matrix4_translate_f32({10.3, 0, -10}), {}, 0.01, &fr)
    testing.expect(t, edge)
}
