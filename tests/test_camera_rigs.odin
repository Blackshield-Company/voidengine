package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(test)
test_fps_rig_look_move_and_hitscan :: proc(t: ^testing.T) {
    r := engine.r3d_fps_rig_default()
    engine.r3d_fps_rig_look(&r, 0, -100000) // flick up: clamped
    testing.expect(t, abs(r.pitch - r.pitch_limit) < 1e-5)
    engine.r3d_fps_rig_look(&r, 0, 100000 / 2)
    // yaw wraps to [-pi, pi)
    engine.r3d_fps_rig_look(&r, 10 * math.PI / r.sensitivity, 0)
    testing.expect(t, r.yaw >= -math.PI && r.yaw < math.PI)
    r.yaw, r.pitch = 0, 0
    cam: engine.R3D_Camera
    engine.r3d_fps_rig_apply(&r, &cam, {1, 2, 3})
    testing.expect(t, cam.position == [3]f32{1, 2 + r.eye_height, 3})
    // forward on the ground is -Z at yaw 0, and pitch does not slow you down
    r.pitch = 1.2
    wv := engine.r3d_fps_rig_wish(&r, {0, 1})
    testing.expect(t, abs(wv.z + 1) < 1e-5 && abs(wv.y) < 1e-6)
    d := engine.r3d_fps_rig_wish(&r, {1, 1})
    testing.expect(t, abs(linalg.length(d) - 1) < 1e-5)
    // hitscan: nearest target wins; a wall in front hides the one behind it
    targets := []engine.R3D_Hit_Target{{center = {0, 0, -20}, radius = 0.5}, {center = {0, 0, -10}, radius = 0.5}}
    h := engine.r3d_hitscan(nil, {0, 0, 0}, {0, 0, -1}, 100, 1, targets)
    testing.expect(t, h.hit && h.target == 1 && abs(h.t - 9.5) < 1e-4)
    tris: [dynamic]engine.R3D_Tri
    append(&tris, engine.r3d_tri_make({-5, -5, -5}, {5, -5, -5}, {5, 5, -5}, 1), engine.r3d_tri_make({-5, -5, -5}, {5, 5, -5}, {-5, 5, -5}, 1))
    w: engine.R3D_Collision_World
    engine.r3d_world_add_mesh(&w, tris)
    defer engine.r3d_world_destroy(&w)
    h2 := engine.r3d_hitscan(&w, {0, 0, 0}, {0, 0, -1}, 100, 1, targets)
    testing.expect(t, h2.hit && h2.target == -1 && abs(h2.t - 5) < 1e-4)
}

// Lag compensation: rewinding a moving target to the shooter's fire time
// turns a miss against the current position into the hit the shooter saw.
@(test)
test_lag_track_rewind :: proc(t: ^testing.T) {
    l: engine.R3D_Lag_Track
    for i in 0 ..< 100 { engine.r3d_lag_record(&l, f64(i) / 60, {f32(i) * 0.1, 0, -10}) } // moving +x at 6 m/s
    testing.expect(t, l.count == engine.R3D_LAG_SAMPLES)
    p := engine.r3d_lag_sample(&l, 90.5 / 60)
    testing.expect(t, abs(p.x - 9.05) < 1e-4)
    testing.expect(t, engine.r3d_lag_sample(&l, 0).x == f32(100 - engine.R3D_LAG_SAMPLES) * 0.1) // clamped to oldest
    testing.expect(t, engine.r3d_lag_sample(&l, 99).x == f32(99) * 0.1)
    // shooter aimed at where the target was 100 ms ago (x = 9.3)
    fire_t := f64(99) / 60 - 0.1
    aim := [3]f32{9.3, 0, -10}
    now := []engine.R3D_Hit_Target{{center = engine.r3d_lag_sample(&l, 99), radius = 0.4}}
    then := []engine.R3D_Hit_Target{{center = engine.r3d_lag_sample(&l, fire_t), radius = 0.4}}
    testing.expect(t, !engine.r3d_hitscan(nil, {0, 0, 0}, aim, 100, 1, now).hit)
    testing.expect(t, engine.r3d_hitscan(nil, {0, 0, 0}, aim, 100, 1, then).hit)
}

@(test)
test_rts_rig_pick_select_orders :: proc(t: ^testing.T) {
    r := engine.r3d_rts_rig_default()
    r.focus = {50, 0, 50}
    cam: engine.R3D_Camera
    engine.r3d_rts_rig_apply(&r, &cam)
    W, H :: f32(1280), f32(720)
    // the screen centre picks the focus point on the ground
    g, ok := engine.r3d_pick_ground(&cam, W / 2, H / 2, W, H)
    testing.expectf(t, ok && linalg.length(g - r.focus) < 0.05, "picked %v", g)
    // pan forward moves the focus along -Z at yaw 0; zoom clamps
    engine.r3d_rts_rig_input(&r, {0, 1}, 0, 0, 0.5)
    testing.expect(t, r.focus.z < 50 && abs(r.focus.x - 50) < 1e-4)
    engine.r3d_rts_rig_input(&r, {}, 100, 0, 0.016)
    testing.expect(t, r.height == r.min_height)
    testing.expect(t, engine.r3d_rts_edge_pan(2, 715, W, H, 8) == [2]f32{-1, -1})
    // box select: units near the focus are inside a centred box, a far one is not
    r = engine.r3d_rts_rig_default()
    engine.r3d_rts_rig_apply(&r, &cam)
    units := [][3]f32{{0, 0, 0}, {2, 0, 1}, {-3, 0, -2}, {200, 0, 0}, {0, 0, 80}}
    sel: [dynamic]int
    defer delete(sel)
    engine.r3d_select_in_rect(&cam, W, H, {W * 0.25, H * 0.25}, {W * 0.75, H * 0.75}, units, &sel)
    testing.expectf(t, len(sel) == 3 && sel[0] == 0 && sel[1] == 1 && sel[2] == 2, "selected %v", sel[:])
    // orders: click replaces, shift appends, complete advances, stop clears
    q: engine.R3D_Order_Queue
    engine.r3d_order_issue(&q, {kind = .Move, point = {1, 0, 1}, target = -1}, false)
    engine.r3d_order_issue(&q, {kind = .Attack, target = 7}, true)
    engine.r3d_order_issue(&q, {kind = .Move, point = {5, 0, 5}, target = -1}, true)
    testing.expect(t, q.count == 3)
    engine.r3d_order_complete(&q)
    cur, has := engine.r3d_order_current(&q)
    testing.expect(t, has && cur.kind == .Attack && cur.target == 7)
    engine.r3d_order_issue(&q, {kind = .Move, point = {9, 0, 9}, target = -1}, false)
    testing.expect(t, q.count == 1)
    engine.r3d_order_issue(&q, {kind = .Stop}, false)
    _, has = engine.r3d_order_current(&q)
    testing.expect(t, !has)
}
