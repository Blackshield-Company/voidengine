package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(private="file")
lp_near :: proc(a, b: f32, eps: f32 = 1e-4) -> bool { return math.abs(a - b) <= eps }

@(private="file")
lp_pos :: proc(m: linalg.Matrix4f32) -> [3]f32 { return {m[0, 3], m[1, 3], m[2, 3]} }

// hip (0) at 1 m, knee (1), cannon (2), hoof (3) at 0.05 m above y = 0
@(private="file")
lp_leg :: proc() -> (s: engine.R3D_Skeleton) {
    append(&s.names, "hip", "knee", "cannon", "hoof")
    append(&s.parents, -1, 0, 1, 2)
    append(&s.rest,
        engine.R3D_Trs{t = {0, 1, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.4, 0.08}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.4, -0.08}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.15, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}})
    return
}

@(private="file")
lp_destroy :: proc(s: ^engine.R3D_Skeleton) { delete(s.names); delete(s.parents); delete(s.rest) }

@(private="file")
lp_flat :: proc(user: rawptr, x, z: f32) -> f32 { return 0 }

@(private="file")
lp_step :: proc(user: rawptr, x, z: f32) -> f32 { return x > 0.5 ? 0.1 : 0 }

@(test)
test_legplant_quat_pow :: proc(t: ^testing.T) {
    q := engine.r3d_quat_axis_angle({0, 0, 1}, 0.3)
    p := engine.r3d_quat_pow(q, 2)
    want := engine.r3d_quat_axis_angle({0, 0, 1}, 0.6)
    testing.expect(t, lp_near(abs(engine.r3d_quat_dot(p, want)), 1, 1e-5))
    testing.expect(t, engine.r3d_quat_pow(engine.R3D_QUAT_IDENTITY, 3) == engine.R3D_QUAT_IDENTITY)
    one := engine.r3d_quat_pow(q, 1)
    testing.expect(t, lp_near(abs(engine.r3d_quat_dot(one, q)), 1, 1e-6))
}

@(test)
test_legplant_stretch :: proc(t: ^testing.T) {
    local := []engine.R3D_Trs{{r = engine.r3d_quat_axis_angle({1, 0, 0}, 0.25), s = {1, 1, 1}}}
    mean := []engine.R3D_Quat{engine.r3d_quat_axis_angle({1, 0, 0}, 0.1)}
    joints := []int{0}
    k1 := []f32{1}
    before := local[0].r
    engine.r3d_pose_stretch(local, joints, mean, k1)
    testing.expect(t, local[0].r == before)
    k2 := []f32{2}
    engine.r3d_pose_stretch(local, joints, mean, k2)
    want := engine.r3d_quat_axis_angle({1, 0, 0}, 0.4) // mean 0.1 + 2 * 0.15
    testing.expect(t, lp_near(abs(engine.r3d_quat_dot(local[0].r, want)), 1, 1e-5))
}

@(test)
test_legplant_contacts :: proc(t: ^testing.T) {
    // foot down for the first half (moving back 1 m/s), up in the second
    n :: 40
    h, f: [n]f32
    dur := f32(1)
    for i in 0 ..< n {
        u := f32(i) / n
        if u < 0.5 { h[i] = 0; f[i] = 0.25 - u } else { h[i] = 0.2 * math.sin((u - 0.5) * 2 * math.PI); f[i] = -0.25 + (u - 0.5) }
    }
    c := engine.r3d_leg_contacts(h[:], f[:], dur)
    testing.expectf(t, lp_near(c.stance_speed, 1, 0.02), "stance speed %v", c.stance_speed)
    testing.expect(t, engine.r3d_leg_contact_at(&c, 0.25) > 0.99)
    testing.expect(t, engine.r3d_leg_contact_at(&c, 0.75) < 0.01)
    testing.expect(t, lp_near(c.lift, 0.2, 1e-3))
}

@(test)
test_legplant_lock_and_ground :: proc(t: ^testing.T) {
    s := lp_leg()
    defer lp_destroy(&s)
    leg := engine.R3D_Leg{upper = 0, lower = 1, end = 2, foot = 3, sole = 0.05}
    local := make([]engine.R3D_Trs, 4); defer delete(local)
    global := make([]linalg.Matrix4f32, 4); defer delete(global)
    st: engine.R3D_Leg_State
    // the animated hoof is 3 cm under the ground: planted it sits on it
    copy(local, s.rest[:])
    local[0].t.y = 0.97
    engine.r3d_pose_global(&s, local, global)
    model := linalg.MATRIX4F32_IDENTITY
    opt := engine.R3D_Leg_Plant_Options{model = model, ground = lp_flat, dt = 1.0 / 60}
    first: [3]f32
    for frame in 0 ..< 30 {
        // the body moves forward 1 cm a frame; the animation keeps the hoof under the hip
        model = linalg.matrix4_translate_f32({0, 0, f32(frame) * 0.01})
        opt.model = model
        copy(local, s.rest[:]); local[0].t.y = 0.97
        engine.r3d_pose_global(&s, local, global)
        target, _ := engine.r3d_leg_plant_target(&st, global, leg, 1, opt)
        engine.r3d_leg_plant_apply(&st, &s, local, global, leg, target, model)
        hoof := engine.r3d_mat4_transform_point(model, lp_pos(global[3]))
        testing.expectf(t, hoof.y >= 0.05 - 2e-3, "frame %d hoof under the ground: %v", frame, hoof.y)
        if frame == 0 { first = hoof }
        if frame >= 12 {
            // fully locked: the hoof stays where it touched down
            testing.expectf(t, lp_near(hoof.z, first.z, 3e-3) && lp_near(hoof.x, first.x, 3e-3), "frame %d hoof slid: %v vs %v", frame, hoof, first)
        }
    }
    testing.expect(t, st.locked)
    // lift: contact 0 releases the lock
    _, _ = engine.r3d_leg_plant_target(&st, global, leg, 0, opt)
    testing.expect(t, !st.locked)
}

@(test)
test_legplant_raised_ground :: proc(t: ^testing.T) {
    s := lp_leg()
    defer lp_destroy(&s)
    leg := engine.R3D_Leg{upper = 0, lower = 1, end = 2, foot = 3, sole = 0.05}
    local := make([]engine.R3D_Trs, 4); defer delete(local)
    global := make([]linalg.Matrix4f32, 4); defer delete(global)
    st: engine.R3D_Leg_State
    copy(local, s.rest[:])
    engine.r3d_pose_global(&s, local, global)
    model := linalg.matrix4_translate_f32({1, 0, 0}) // over the 10 cm step
    opt := engine.R3D_Leg_Plant_Options{model = model, ground = lp_step, dt = 1.0 / 60}
    target, deficit := engine.r3d_leg_plant_target(&st, global, leg, 1, opt)
    testing.expect(t, lp_near(target.y, 0.15, 1e-4) && deficit == 0)
    engine.r3d_leg_plant_apply(&st, &s, local, global, leg, target, model)
    hoof := engine.r3d_mat4_transform_point(model, lp_pos(global[3]))
    testing.expectf(t, lp_near(hoof.y, 0.15, 2e-3), "hoof %v", hoof)
    // the cannon keeps its world rotation
    r := engine.r3d_trs_from_matrix(global[2]).r
    testing.expect(t, lp_near(abs(engine.r3d_quat_dot(r, engine.R3D_QUAT_IDENTITY)), 1, 1e-4))
}
