package voidengine_test

import "core:math/linalg"
import "core:testing"
import engine "../src/core"

// Screen motion of a point is (current NDC - previous NDC) / 2 in uv units,
// zero behind the camera.
@(test)
test_motion_uv_from_clip :: proc(t: ^testing.T) {
    m := engine.r3d_motion_uv({0.5, 0.0, 0.3, 1}, {0.1, -0.2, 0.3, 1})
    testing.expect(t, abs(m.x - 0.2) < 1e-6 && abs(m.y - 0.1) < 1e-6)
    // perspective divide
    m2 := engine.r3d_motion_uv({1.0, 0.0, 0.5, 2}, {0.0, 0.0, 0.5, 1})
    testing.expect(t, abs(m2.x - 0.25) < 1e-6)
    testing.expect(t, engine.r3d_motion_uv({1, 1, 1, -1}, {0, 0, 0, 1}) == [2]f32{0, 0})
}

// The previous model matrix: none before the first frame, the stored one
// after, and none across a teleport (> R3D_MOTION_MAX_JUMP).
@(test)
test_motion_track_prev_model :: proc(t: ^testing.T) {
    tr: engine.R3D_Motion_Track
    a := linalg.matrix4_translate_f32({1, 0, 0})
    b := linalg.matrix4_translate_f32({1.5, 0, 0})
    far := linalg.matrix4_translate_f32({50, 0, 0})
    testing.expect(t, engine.r3d_motion_track_prev_model(&tr, a) == a)
    tr.model = a; tr.valid = true
    testing.expect(t, engine.r3d_motion_track_prev_model(&tr, b) == a)
    testing.expect(t, engine.r3d_motion_track_prev_model(&tr, far) == far)
    engine.r3d_motion_track_destroy(&tr)
}
