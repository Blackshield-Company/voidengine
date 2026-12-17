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

// Static-depth and object-motion history addresses describe the same rigid
// surface. Native TAA compensates the jittered sample after reprojection;
// temporal upscaling already includes the offset in its internal fetch.
@(test)
test_taa_static_and_motion_history_uv_agree :: proc(t: ^testing.T) {
    W, H :: i32(1920), i32(1080)
    cur: engine.R3D_Camera
    cur.fov_y = 1.1
    cur.near_z = 0.1
    cur.far_z = 100
    prev := cur
    prev.position = {0.12, -0.03, 0.2}
    prev.yaw = 0.04
    prev.pitch = -0.02
    prev_vp := engine.r3d_camera_view_proj(&prev, f32(W) / f32(H), false)
    points := [][3]f32{{0, 0, -5}, {0.7, 0.2, -9}, {-1, -0.3, -20}}
    for phases in ([]int{8, 18, 32}) {
        for i in 0 ..< phases {
            jitter := engine.r3d_taa_jitter_phases(i, W, H, phases)
            cur.jitter = jitter
            unjit := cur
            unjit.jitter = {0, 0}
            vp_jit := engine.r3d_camera_view_proj(&cur, f32(W) / f32(H), false)
            vp := engine.r3d_camera_view_proj(&unjit, f32(W) / f32(H), false)
            reproj := prev_vp * linalg.inverse(vp_jit)
            for world in points {
                cj := vp_jit * [4]f32{world.x, world.y, world.z, 1}
                c := vp * [4]f32{world.x, world.y, world.z, 1}
                p := prev_vp * [4]f32{world.x, world.y, world.z, 1}
                raster := cj.xy / cj.w * 0.5 + 0.5
                depth := cj.z / cj.w * 0.5 + 0.5
                motion := engine.r3d_motion_uv(c, p)
                if phases == 8 {
                    got, w := engine.r3d_taa_reproject_uv(raster, depth, reproj, jitter * 0.5, false)
                    want := raster - motion
                    testing.expectf(t, w > 0 && linalg.length(got - want) < 3e-4,
                        "native phase %d point %v: got %v want %v w %v", i, world, got, want, w)
                }
                output_uv := raster - jitter * 0.5
                got, w := engine.r3d_taa_reproject_uv(output_uv, depth, reproj, jitter * 0.5, true)
                want := output_uv - motion
                testing.expectf(t, w > 0 && linalg.length(got - want) < 3e-4,
                    "upscale phases %d index %d point %v: got %v want %v w %v", phases, i, world, got, want, w)
            }
        }
    }
}

// The coverage predicate mirrors the shader's influence volume, not the root
// displacement (which is zero by construction). Previous bodies cover release.
@(test)
test_plant_push_influence_predicate :: proc(t: ^testing.T) {
    empty: [2][4]f32
    origin := [3]f32{14, 0, -4}
    near := [2][4]f32{{14.5, 0, -4, 1.6}, {}}
    testing.expect(t, !engine.r3d_plant_push_influenced(origin, 0.07, 0.6, empty))
    testing.expect(t, engine.r3d_plant_push_influenced(origin, 0.07, 0.6, near))
    testing.expect(t, !engine.r3d_plant_push_influenced(origin, 0, 0.6, near))
    testing.expect(t, !engine.r3d_plant_push_influenced(origin, 0.07, 1.5, near))
    // A removed body leaves no current influence, but the previous state still
    // selects the plant whose spring-back needs a vector this frame.
    current := empty
    previous := near
    covered := engine.r3d_plant_push_influenced(origin, 0.07, 0.6, current) ||
        engine.r3d_plant_push_influenced(origin, 0.07, 0.6, previous)
    testing.expect(t, covered)

    root := [3]f32{0, 0, 0}
    testing.expect(t, engine.r3d_plant_push_influenced(root, 0.07, 0.6, {{0, 0, 0, 1}, {}}))
    testing.expect(t, !engine.r3d_plant_push_influenced(root, 0.07, 0.6, {{1, 0, 0, 1}, {}})) // horizontal boundary excluded
    testing.expect(t, engine.r3d_plant_push_influenced(root, 0.07, 0.6, {{0, 2.5, 0, 1}, {}})) // vertical boundary included
    testing.expect(t, !engine.r3d_plant_push_influenced(root, 0.07, 0.6, {{0, 2.5001, 0, 1}, {}}))
    testing.expect(t, !engine.r3d_plant_push_influenced(root, 0.07, 0.6, {{0, 0, 0, 0}, {}}))

    // Effective instance * node origin, as used by the foliage vertex shader.
    instance := linalg.matrix4_translate_f32({14, 0, -4})
    node := linalg.matrix4_translate_f32({2, 0, 0})
    world := instance * node
    effective := [3]f32{world[3].x, world[3].y, world[3].z}
    node_push := [2][4]f32{{16, 0, -4, 0.7}, {}}
    testing.expect(t, linalg.length(effective - origin) > 1.99)
    testing.expect(t, !engine.r3d_plant_push_influenced(origin, 0.07, 0.6, node_push))
    testing.expect(t, engine.r3d_plant_push_influenced(effective, 0.07, 0.6, node_push))
}

// Validity precedes magnitude during motion dilation. In particular, a valid
// zero vector must cover an empty or stale center just like any other vector.
@(test)
test_motion_dilation_accepts_valid_zero :: proc(t: ^testing.T) {
    empty: [4]f32
    zero := [4]f32{0, 0, 0, 1}
    small := [4]f32{0.01, -0.005, 0, 1}
    large := [4]f32{0.2, -0.1, 0, 1}
    stale := [4]f32{9, 9, 0, 0}
    testing.expect(t, engine.r3d_motion_select(empty, zero) == zero)
    testing.expect(t, engine.r3d_motion_select(stale, zero) == zero)
    testing.expect(t, engine.r3d_motion_select(zero, small) == small)
    testing.expect(t, engine.r3d_motion_select(small, large) == large)
    testing.expect(t, engine.r3d_motion_select(large, small) == large)
    testing.expect(t, engine.r3d_motion_select(small, stale) == small)
    testing.expect(t, engine.r3d_motion_select(large, empty) == large)
}
