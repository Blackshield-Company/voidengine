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

// Foliage wind history: the first frame and a clock jump give no motion
// (previous = current); otherwise the previous frame's time and bodies.
@(test)
test_wind_state_advance :: proc(t: ^testing.T) {
    last: engine.R3D_Wind_State
    push := [2][4]f32{{1, 0, 2, 1.6}, {}}
    p0 := engine.r3d_wind_state_advance(&last, 1.0, push)
    testing.expect(t, p0.valid && p0.time == 1.0 && p0.push == push)
    push2 := [2][4]f32{{1.2, 0, 2, 1.6}, {}}
    p1 := engine.r3d_wind_state_advance(&last, 1.016, push2)
    testing.expect(t, p1.time == 1.0 && p1.push == push)
    testing.expect(t, last.time == 1.016 && last.push == push2)
    p2 := engine.r3d_wind_state_advance(&last, 9.0, {})
    testing.expect(t, p2.time == 9.0) // jumped: no wind motion
}

// The wind motion of a vertex is the difference of the swayed positions at the
// two frames: zero at the root and for the same state, growing up the plant.
@(test)
test_wind_motion :: proc(t: ^testing.T) {
    dir := [2]f32{0.8, 0.6}
    a := engine.R3D_Wind_State{time = 2.0, valid = true}
    b := engine.R3D_Wind_State{time = 2.0 + 1.0 / 60, valid = true}
    origin := [3]f32{3, 0, -4}
    tip := [3]f32{3, 0.6, -4}
    testing.expect(t, engine.r3d_wind_motion(tip, origin, 0.07, 0.6, dir, a, a) == [3]f32{})
    testing.expect(t, engine.r3d_wind_motion(origin, origin, 0.07, 0.6, dir, a, b) == [3]f32{})
    m := engine.r3d_wind_motion(tip, origin, 0.07, 0.6, dir, a, b)
    want := engine.r3d_wind_offset(tip, origin, 0.07, 0.6, b.time, dir) - engine.r3d_wind_offset(tip, origin, 0.07, 0.6, a.time, dir)
    testing.expect(t, linalg.length(m - want) < 1e-6 && linalg.length(m) > 0)
    testing.expect(t, engine.r3d_wind_motion(tip, origin, 0, 0.6, dir, a, b) == [3]f32{}) // no wind material
    // a body walking past pushes the tuft: motion even with the wind clock still
    c := engine.R3D_Wind_State{time = 2.0, push = {{3.3, 0, -4, 1.6}, {}}, valid = true}
    testing.expect(t, linalg.length(engine.r3d_wind_motion(tip, origin, 0.07, 0.6, dir, a, c)) > 0.01)
}
