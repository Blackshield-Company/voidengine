package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

// Squad camera: glides to a new focus without overshooting and at the same
// pace at 30 and 144 fps, rides the floor height, turns in quarter turns the
// short way round, zooms within its limits, pans without lag, and the
// over-the-shoulder view puts the target near the screen centre with the
// shooter off to the side.
@(test)
test_squad_cam_glide_rotate_shoulder :: proc(t: ^testing.T) {
    run :: proc(fps: int, seconds: f32) -> engine.R3D_Squad_Cam {
        c := engine.r3d_squad_cam_make({0, 0, 0})
        engine.r3d_squad_cam_focus(&c, {20, 0, 10})
        engine.r3d_squad_cam_rotate(&c, 1)
        dt := 1 / f32(fps)
        prev := f32(1e9)
        for _ in 0 ..< int(seconds * f32(fps)) {
            engine.r3d_squad_cam_update(&c, dt, 1.2)
            d := linalg.length(c.rig.focus.xz - [2]f32{20, 10})
            assert(d <= prev + 1e-4) // never moves away (no overshoot)
            prev = d
        }
        return c
    }
    a := run(30, 0.5)
    b := run(144, 0.5)
    testing.expect(t, abs(linalg.length(a.rig.focus - b.rig.focus)) < 0.05) // frame-rate independent
    c := run(60, 2)
    testing.expect(t, linalg.length(c.rig.focus - [3]f32{20, 1.2, 10}) < 0.01)
    testing.expect(t, abs(c.rig.yaw - (math.PI / 4 + math.PI / 2)) < 1e-3)
    // the short way round: from just below 2 pi to just above 0
    d := engine.r3d_squad_cam_make({}, 2 * math.PI - 0.1)
    d.goal_yaw = 0.1 + 2 * math.PI
    engine.r3d_squad_cam_update(&d, 0.016, 0)
    testing.expect(t, d.rig.yaw > 2 * math.PI - 0.1) // turned forward, not back through pi
    // zoom limits
    for _ in 0 ..< 50 { engine.r3d_squad_cam_zoom(&d, 1) }
    testing.expect_value(t, d.goal_height, d.rig.min_height)
    // pan moves the view now, and the goal with it
    e := engine.r3d_squad_cam_make({5, 0, 5})
    engine.r3d_squad_cam_pan(&e, {1, 0}, 0.1)
    testing.expect(t, e.rig.focus == e.goal_focus && e.rig.focus != [3]f32{5, 0, 5})
    // shoulder view
    eye, target := [3]f32{0, 1.5, 0}, [3]f32{12, 1.1, -8}
    cam := engine.r3d_squad_cam_shoulder(eye, target)
    s, ok := engine.r3d_project_to_screen(&cam, target, 1600, 900)
    testing.expect(t, ok && abs(s.x - 800) < 160 && abs(s.y - 450) < 120)
    se, ok2 := engine.r3d_project_to_screen(&cam, eye, 1600, 900)
    testing.expect(t, !ok2 || abs(se.x - 800) > 100) // the shooter does not block the centre
    // the action view takes over for its duration, then hands back
    engine.r3d_squad_cam_action(&e, eye, target, 0.5)
    view: engine.R3D_Camera
    engine.r3d_squad_cam_apply(&e, &view)
    testing.expect(t, linalg.length(view.position - cam.position) < 1e-3)
    engine.r3d_squad_cam_update(&e, 0.6, 0)
    engine.r3d_squad_cam_apply(&e, &view)
    testing.expect(t, linalg.length(view.position - cam.position) > 1)
}
