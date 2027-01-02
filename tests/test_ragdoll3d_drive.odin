package voidengine_test

// ragdoll3d_drive.odin: rest limits, pose-velocity handover, hit reactions
// (partial ragdolls), motors and balance, model-space apply, gear that follows
// a carrier bone, and the biped table on the realistic knight (knight_k2.glb).

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import engine "../src/core"

// A small biped facing +Z: pelvis, spine, head, right arm (upper, fore, hand),
// leg (thigh, shin, foot, toe) and a gear node under the hand.
@(private = "file")
DRV_NODES :: 11

@(private = "file")
drv_skeleton :: proc(s: ^engine.R3D_Skeleton) {
    append(&s.parents, -1, 0, 1, 1, 3, 4, 0, 6, 7, 8, 5)
    I :: engine.R3D_QUAT_IDENTITY
    append(&s.rest,
        engine.R3D_Trs{t = {0, 1.0, 0}, r = I, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, 0.25, 0}, r = I, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, 0.35, 0}, r = I, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0.2, 0.3, 0}, r = I, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.3, 0}, r = I, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.25, 0}, r = I, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0.1, -0.05, 0}, r = I, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.45, 0}, r = I, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.42, 0}, r = I, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.05, 0.15}, r = I, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.1, 0}, r = I, s = {1, 1, 1}})
}

@(private = "file")
DRV_DEFS := [8]engine.R3D_Ragdoll_Bone_Def{
    {node = 0, end = 1, parent = -1, radius = 0.12, mass = 10, shape = .Capsule},
    {node = 1, end = 2, parent = 0, radius = 0.12, mass = 14, shape = .Capsule, cone_deg = 30, twist_deg = 25},
    {node = 2, end = -1, parent = 1, radius = 0.1, mass = 5, shape = .Sphere, cone_deg = 45, twist_deg = 50},
    {node = 3, end = 4, parent = 1, radius = 0.05, mass = 2.5, shape = .Capsule, cone_deg = 100, twist_deg = 70},
    {node = 4, end = 5, parent = 3, radius = 0.045, mass = 1.5, shape = .Capsule, joint = .Hinge, cone_deg = 20, hinge_min_deg = -2, hinge_max_deg = 150, bend = {0, 0, 1}},
    {node = 6, end = 7, parent = 0, radius = 0.07, mass = 8, shape = .Capsule, cone_deg = 80, twist_deg = 40},
    {node = 7, end = 8, parent = 5, radius = 0.055, mass = 4, shape = .Capsule, joint = .Hinge, cone_deg = 10, hinge_min_deg = -6, hinge_max_deg = 145, bend = {0, 0, -1}},
    {node = 8, end = 9, parent = 6, radius = 0.045, mass = 1.2, shape = .Capsule, cone_deg = 45, twist_deg = 30},
}

@(private = "file")
drv_floor :: proc(w: ^engine.R3D_Collision_World) {
    tris: [dynamic]engine.R3D_Tri
    append(&tris, engine.r3d_tri_make({-40, 0, -40}, {-40, 0, 40}, {40, 0, 40}, 0xffffffff),
        engine.r3d_tri_make({-40, 0, -40}, {40, 0, 40}, {40, 0, -40}, 0xffffffff))
    engine.r3d_world_add_mesh(w, tris)
}

@(private = "file")
drv_pos :: proc(m: linalg.Matrix4f32) -> [3]f32 { return {m[0, 3], m[1, 3], m[2, 3]} }

@(private = "file")
drv_joint_of :: proc(r: ^engine.R3D_Ragdoll, def: int) -> int {
    for d, k in r.joint_def { if d == def { return k } }
    return -1
}

// Bodies, joints and a ragdoll with limits measured from the rest pose.
@(private = "file")
Drv :: struct {
    s:      engine.R3D_Skeleton,
    local:  [DRV_NODES]engine.R3D_Trs,
    global: [DRV_NODES]linalg.Matrix4f32,
    bw:     engine.R3D_Body_World,
    r:      engine.R3D_Ragdoll,
}

@(private = "file")
drv_make :: proc(d: ^Drv, gravity := false) {
    drv_skeleton(&d.s)
    copy(d.local[:], d.s.rest[:])
    engine.r3d_pose_global(&d.s, d.local[:], d.global[:])
    engine.r3d_bodies_init(&d.bw)
    if !gravity { d.bw.gravity = {} }
    engine.r3d_ragdoll_init(&d.r, &d.bw, d.global[:], DRV_DEFS[:], 5, limits_from_init = true)
}

@(private = "file")
drv_destroy :: proc(d: ^Drv) {
    engine.r3d_ragdoll_destroy(&d.r)
    engine.r3d_bodies_destroy(&d.bw)
    delete(d.s.parents); delete(d.s.rest)
}

@(test)
test_ragdoll_rest_limits_knee_bends_one_way :: proc(t: ^testing.T) {
    d: Drv
    drv_make(&d)
    defer drv_destroy(&d)
    testing.expect(t, d.r.rest_limits)
    engine.r3d_ragdoll_activate(&d.r, d.global[:])
    k := drv_joint_of(&d.r, 6)
    _, bend0 := engine.r3d_ragdoll_joint_angles(&d.r, k)
    testing.expectf(t, abs(bend0) < 0.001, "straight knee reads %g rad", bend0)
    shin := &d.bw.bodies[d.r.bones[6].body]
    // hyperextend 40 degrees (the shin swings forward): held at -6 degrees
    shin.rot = engine.r3d_quat_normalize(engine.r3d_quat_mul(engine.r3d_quat_axis_angle({1, 0, 0}, math.to_radians(f32(-40))), shin.rot))
    engine.r3d_bodies_step(&d.bw, nil, 1.0 / 60)
    _, bend := engine.r3d_ragdoll_joint_angles(&d.r, k)
    testing.expectf(t, math.to_degrees(bend) > -6.5, "hyperextended knee at %g deg", math.to_degrees(bend))
    // flex 100 degrees (the shin swings back): free
    engine.r3d_ragdoll_activate(&d.r, d.global[:])
    shin = &d.bw.bodies[d.r.bones[6].body]
    shin.rot = engine.r3d_quat_normalize(engine.r3d_quat_mul(engine.r3d_quat_axis_angle({1, 0, 0}, math.to_radians(f32(100))), shin.rot))
    engine.r3d_bodies_step(&d.bw, nil, 1.0 / 60)
    _, bend = engine.r3d_ragdoll_joint_angles(&d.r, k)
    testing.expectf(t, abs(math.to_degrees(bend) - 100) < 2, "flexed knee at %g deg", math.to_degrees(bend))
    // the same limits whatever pose the body was activated in
    d.local[7].r = engine.r3d_quat_axis_angle({1, 0, 0}, math.to_radians(f32(70)))
    engine.r3d_pose_global(&d.s, d.local[:], d.global[:])
    engine.r3d_ragdoll_activate(&d.r, d.global[:])
    _, bend = engine.r3d_ragdoll_joint_angles(&d.r, k)
    testing.expectf(t, abs(math.to_degrees(bend) - 70) < 0.5, "activated bent knee reads %g deg", math.to_degrees(bend))
}

@(test)
test_ragdoll_activation_slack_no_snap :: proc(t: ^testing.T) {
    d: Drv
    drv_make(&d)
    defer drv_destroy(&d)
    // spine bent 60 degrees, past its 30 degree cone
    d.local[1].r = engine.r3d_quat_axis_angle({1, 0, 0}, math.to_radians(f32(60)))
    engine.r3d_pose_global(&d.s, d.local[:], d.global[:])
    engine.r3d_ragdoll_activate(&d.r, d.global[:])
    k := drv_joint_of(&d.r, 1)
    engine.r3d_bodies_step(&d.bw, nil, 1.0 / 60)
    _ = engine.r3d_ragdoll_update(&d.r, 1.0 / 60)
    cone, _ := engine.r3d_ragdoll_joint_angles(&d.r, k)
    testing.expectf(t, math.to_degrees(cone) > 57, "spine snapped to %g deg in one step", math.to_degrees(cone))
    // nothing forces it back (no gravity, no motors): it stays where it was
    for _ in 0 ..< 60 { engine.r3d_bodies_step(&d.bw, nil, 1.0 / 60); _ = engine.r3d_ragdoll_update(&d.r, 1.0 / 60); free_all(context.temp_allocator) }
    cone, _ = engine.r3d_ragdoll_joint_angles(&d.r, k)
    testing.expectf(t, math.to_degrees(cone) > 57, "spine pushed back to %g deg", math.to_degrees(cone))
    // motors bring it home (rest pose) and the range ratchets closed behind it
    copy(d.local[:], d.s.rest[:])
    engine.r3d_pose_global(&d.s, d.local[:], d.global[:])
    engine.r3d_ragdoll_set_motors(&d.r, 10, 0)
    for _ in 0 ..< 120 {
        engine.r3d_ragdoll_drive(&d.r, d.global[:], 1.0 / 60)
        engine.r3d_bodies_step(&d.bw, nil, 1.0 / 60)
        _ = engine.r3d_ragdoll_update(&d.r, 1.0 / 60)
        free_all(context.temp_allocator)
    }
    cone, _ = engine.r3d_ragdoll_joint_angles(&d.r, k)
    testing.expectf(t, math.to_degrees(cone) < 5, "motors left the spine at %g deg", math.to_degrees(cone))
    // limp again, a hard bend is now held by the 30 degree cone
    engine.r3d_ragdoll_set_motors(&d.r, 0, 0)
    d.bw.bodies[d.r.bones[1].body].ang_vel = {12, 0, 0}
    worst: f32
    for _ in 0 ..< 30 {
        engine.r3d_bodies_step(&d.bw, nil, 1.0 / 60)
        _ = engine.r3d_ragdoll_update(&d.r, 1.0 / 60)
        cone, _ = engine.r3d_ragdoll_joint_angles(&d.r, k)
        worst = max(worst, math.to_degrees(cone))
        free_all(context.temp_allocator)
    }
    testing.expectf(t, worst < 31.5, "spine bent to %g deg past its ratcheted 30 degree cone", worst)
}

@(test)
test_ragdoll_pose_velocity_handover :: proc(t: ^testing.T) {
    DT :: f32(1.0 / 60)
    pose_at :: proc(d: ^Drv, time: f32, out: []linalg.Matrix4f32) {
        copy(d.local[:], d.s.rest[:])
        d.local[0].t += {0, 0, 2.0 * time}                                       // walking forward at 2 m/s
        d.local[3].r = engine.r3d_quat_axis_angle({1, 0, 0}, 4 * time)          // arm swinging at 4 rad/s
        d.local[6].r = engine.r3d_quat_axis_angle({1, 0, 0}, -3 * time)
        engine.r3d_pose_global(&d.s, d.local[:], out)
    }
    errs: [2]f32
    for mode in 0 ..< 2 {
        d: Drv
        drv_make(&d)
        prev, cur, next: [DRV_NODES]linalg.Matrix4f32
        pose_at(&d, 0.2 - DT, prev[:])
        pose_at(&d, 0.2, cur[:])
        pose_at(&d, 0.2 + DT, next[:])
        if mode == 0 {
            engine.r3d_ragdoll_activate_pose(&d.r, cur[:], prev[:], DT)
            // every bone carries its own animated velocity
            hand := &d.bw.bodies[d.r.bones[4].body]
            pelvis := &d.bw.bodies[d.r.bones[0].body]
            testing.expectf(t, abs(pelvis.vel.z - 2) < 0.01, "pelvis vel %v", pelvis.vel)
            testing.expectf(t, linalg.length(hand.vel - pelvis.vel) > 0.5, "forearm moves like the pelvis %v", hand.vel)
        } else {
            engine.r3d_ragdoll_activate(&d.r, cur[:], {0, 0, 2}) // old way: one velocity for every bone
        }
        engine.r3d_bodies_step(&d.bw, nil, DT)
        // after one step the bodies sit where the animation would have been
        for rb, i in d.r.bones {
            if rb.body < 0 { continue }
            want := drv_pos(next[DRV_DEFS[i].node])
            got := drv_pos(engine.r3d_ragdoll_node_matrix(&d.r, i))
            errs[mode] = max(errs[mode], linalg.length(got - want))
        }
        drv_destroy(&d)
        free_all(context.temp_allocator)
    }
    testing.expectf(t, errs[0] < 0.006, "handover pop %g m", errs[0])
    testing.expectf(t, errs[0] < errs[1] * 0.5, "pose velocities %g m vs root velocity %g m", errs[0], errs[1])
}

@(test)
test_ragdoll_hit_reaction_partial :: proc(t: ^testing.T) {
    DT :: f32(1.0 / 60)
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    drv_floor(&w)
    d: Drv
    drv_make(&d, gravity = true)
    defer drv_destroy(&d)
    prev, cur: [DRV_NODES]linalg.Matrix4f32
    out: [DRV_NODES]engine.R3D_Trs
    mapped: [DRV_NODES]linalg.Matrix4f32
    anim_at :: proc(d: ^Drv, time: f32, g: []linalg.Matrix4f32) {
        copy(d.local[:], d.s.rest[:])
        d.local[0].t += {0, 0, 1.2 * time}
        d.local[3].r = engine.r3d_quat_axis_angle({1, 0, 0}, 0.5 * math.sin(4 * time))
        engine.r3d_pose_global(&d.s, d.local[:], g)
    }
    anim_at(&d, -DT, prev[:])
    anim_at(&d, 0, cur[:])
    engine.r3d_ragdoll_hit(&d.r, cur[:], prev[:], DT, 3, {0.4, 0, 4}, hold_s = 0.2, fade_s = 0.5)
    testing.expect(t, engine.r3d_ragdoll_reacting(&d.r))
    testing.expect(t, !d.r.bones[3].kinematic && !d.r.bones[4].kinematic && d.r.bones[1].kinematic && d.r.bones[0].kinematic)
    worst_rest, worst_hand: f32
    ended := -1
    for f in 1 ..< 90 {
        time := f32(f) * DT
        prev = cur
        anim_at(&d, time, cur[:])
        engine.r3d_ragdoll_drive(&d.r, cur[:], DT)
        engine.r3d_bodies_step(&d.bw, &w, DT)
        wgt := engine.r3d_ragdoll_update(&d.r, DT)
        engine.r3d_ragdoll_apply(&d.r, &d.s, d.local[:], wgt, out[:])
        engine.r3d_pose_global(&d.s, out[:], mapped[:])
        // the spine, head and leg keep animating exactly
        for n in ([]int{0, 1, 2, 6, 7, 8}) { worst_rest = max(worst_rest, linalg.length(drv_pos(mapped[n]) - drv_pos(cur[n]))) }
        worst_hand = max(worst_hand, linalg.length(drv_pos(mapped[5]) - drv_pos(cur[5])))
        if !d.r.active && ended < 0 { ended = f }
        free_all(context.temp_allocator)
    }
    testing.expectf(t, worst_rest < 0.0005, "unhit bones left the animation by %g m", worst_rest)
    testing.expectf(t, worst_hand > 0.05, "the struck arm only moved %g m off the animation", worst_hand)
    testing.expectf(t, ended > 0 && f32(ended) * DT < 0.75, "reaction ended at frame %d", ended)
    // back on the animation, bodies switched off
    hand_err := linalg.length(drv_pos(mapped[5]) - drv_pos(cur[5]))
    testing.expectf(t, hand_err < 0.0005, "hand %g m off the animation after the reaction", hand_err)
    for rb in d.r.bones { testing.expect(t, d.bw.bodies[rb.body].disabled) }
}

@(test)
test_ragdoll_motors_and_balance :: proc(t: ^testing.T) {
    DT :: f32(1.0 / 60)
    // motors pull a shoved arm back to the animated pose (no gravity)
    {
        d: Drv
        drv_make(&d)
        defer drv_destroy(&d)
        engine.r3d_ragdoll_activate(&d.r, d.global[:])
        engine.r3d_ragdoll_set_motors(&d.r, 12, 200)
        d.bw.bodies[d.r.bones[3].body].ang_vel = {6, 0, 3}
        for _ in 0 ..< 120 {
            engine.r3d_ragdoll_drive(&d.r, d.global[:], DT)
            engine.r3d_bodies_step(&d.bw, nil, DT)
            _ = engine.r3d_ragdoll_update(&d.r, DT)
            free_all(context.temp_allocator)
        }
        // compare the hand relative to the pelvis (motors are internal: the whole body may drift)
        rel := drv_pos(engine.r3d_ragdoll_node_matrix(&d.r, 4)) - drv_pos(engine.r3d_ragdoll_node_matrix(&d.r, 0))
        want := drv_pos(d.global[4]) - drv_pos(d.global[0])
        testing.expectf(t, linalg.length(rel - want) < 0.04, "powered forearm %g m off its pose", linalg.length(rel - want))
    }
    // with gravity on a floor: balance keeps a powered body standing, a limp one falls
    heads: [2]f32
    for mode in 0 ..< 2 {
        w: engine.R3D_Collision_World
        drv_floor(&w)
        d: Drv
        drv_make(&d, gravity = true)
        // stand on the floor: the toe nub's capsule bottom at y = 0
        feet := linalg.matrix4_translate_f32({0, 0.1, 0})
        for i in 0 ..< DRV_NODES { d.global[i] = feet * d.global[i] }
        engine.r3d_ragdoll_activate(&d.r, d.global[:])
        if mode == 0 { engine.r3d_ragdoll_set_motors(&d.r, 10, 300, balance = 1) }
        d.bw.bodies[d.r.bones[1].body].vel = {0.6, 0, 0} // a shove at the chest
        for _ in 0 ..< 180 {
            engine.r3d_ragdoll_drive(&d.r, d.global[:], DT)
            engine.r3d_bodies_step(&d.bw, &w, DT)
            _ = engine.r3d_ragdoll_update(&d.r, DT)
            free_all(context.temp_allocator)
        }
        heads[mode] = drv_pos(engine.r3d_ragdoll_node_matrix(&d.r, 2)).y
        drv_destroy(&d)
        engine.r3d_world_destroy(&w)
    }
    testing.expectf(t, heads[0] > 1.6, "balanced head at %g m", heads[0])
    testing.expectf(t, heads[1] < 1.0, "limp head at %g m", heads[1])
}

@(test)
test_ragdoll_apply_model_matrix_and_follow :: proc(t: ^testing.T) {
    d: Drv
    drv_make(&d)
    defer drv_destroy(&d)
    model := linalg.matrix4_translate_f32({5, 0, 2}) * linalg.matrix4_rotate_f32(math.PI / 2, {0, 1, 0})
    world: [DRV_NODES]linalg.Matrix4f32
    for i in 0 ..< DRV_NODES { world[i] = model * d.global[i] }
    engine.r3d_ragdoll_activate(&d.r, world[:])
    engine.r3d_ragdoll_follow(&d.r, 10, 0) // the gear under the hand rides on the pelvis
    // knock the arm about so hand and pelvis part from the animation
    d.bw.bodies[d.r.bones[3].body].ang_vel = {0, 0, 8}
    for _ in 0 ..< 30 { engine.r3d_bodies_step(&d.bw, nil, 1.0 / 60) }
    out: [DRV_NODES]engine.R3D_Trs
    g: [DRV_NODES]linalg.Matrix4f32
    engine.r3d_ragdoll_apply(&d.r, &d.s, d.local[:], 1, out[:], model)
    engine.r3d_pose_global(&d.s, out[:], g[:])
    for rb, i in d.r.bones {
        got := drv_pos(model * g[rb.node])
        want := drv_pos(engine.r3d_ragdoll_node_matrix(&d.r, i))
        testing.expectf(t, linalg.length(got - want) < 0.0005, "bone %d drawn %v, body %v", i, got, want)
    }
    // the gear kept its animated offset from the pelvis, not from the hand
    gear := model * g[10]
    pelvis := model * g[0]
    off := linalg.inverse(pelvis) * gear
    want_off := linalg.inverse(d.global[0]) * d.global[10]
    testing.expectf(t, linalg.length(drv_pos(off) - drv_pos(want_off)) < 0.0005, "gear offset %v, animated %v", drv_pos(off), drv_pos(want_off))
}

@(test)
test_ragdoll_knight_k2_death :: proc(t: ^testing.T) {
    DT :: f32(1.0 / 60)
    m, ok := engine.r3d_model_load("examples/templar3d/assets/knight_k2.glb", decode_images = false)
    if !testing.expect(t, ok, "knight_k2.glb") { return }
    defer engine.r3d_model_destroy(&m)
    defs: [dynamic]engine.R3D_Ragdoll_Bone_Def
    defer delete(defs)
    dok, missing := engine.r3d_ragdoll_biped_defs(&m.skeleton, &defs, 1.67, {kg = 25, standoff_m = 0.03})
    testing.expectf(t, dok, "missing joint %s", missing)
    testing.expect_value(t, len(defs), 16)
    total: f32
    for d in defs { total += d.mass }
    testing.expectf(t, total > 85 && total < 115, "knight with harness weighs %g kg", total)
    clip := engine.r3d_anim_find_clip(m.clips[:], "Death")
    if !testing.expect(t, clip >= 0, "Death clip") { return }
    pose: engine.R3D_Model_Pose
    engine.r3d_model_pose_init(&pose, &m)
    defer engine.r3d_model_pose_destroy(&pose)
    rest := make([]linalg.Matrix4f32, len(pose.global))
    defer delete(rest)
    copy(rest, pose.global[:])
    model := linalg.matrix4_translate_f32({3, 0, -2}) * linalg.matrix4_rotate_f32(0.7, {0, 1, 0})
    world_at :: proc(m: ^engine.R3D_Model, pose: ^engine.R3D_Model_Pose, clip: int, time: f32, model: linalg.Matrix4f32, out: []linalg.Matrix4f32) {
        engine.r3d_anim_clip_sample(&m.skeleton, &m.clips[clip], time, false, pose.local[:])
        engine.r3d_model_pose_finish(pose, m)
        for g, i in pose.global { out[i] = model * g }
    }
    hashes: [2]u64
    for pass in 0 ..< 2 {
        w: engine.R3D_Collision_World
        drv_floor(&w)
        bw: engine.R3D_Body_World
        engine.r3d_bodies_init(&bw)
        r: engine.R3D_Ragdoll
        engine.r3d_ragdoll_init(&r, &bw, rest, defs[:], 9, limits_from_init = true)
        prev := make([]linalg.Matrix4f32, len(pose.global), context.temp_allocator)
        cur := make([]linalg.Matrix4f32, len(pose.global), context.temp_allocator)
        world_at(&m, &pose, clip, 0.35 - DT, model, prev)
        world_at(&m, &pose, clip, 0.35, model, cur)
        engine.r3d_ragdoll_activate_pose(&r, cur, prev, DT, blend_s = 0.15)
        worst_socket: f32
        lowest: f32 = 99
        settled := -1
        for f in 0 ..< 600 {
            engine.r3d_bodies_step(&bw, &w, DT)
            _ = engine.r3d_ragdoll_update(&r, DT)
            s, _ := engine.r3d_ragdoll_joint_error(&r)
            worst_socket = max(worst_socket, s)
            for rb in r.bones { b := &bw.bodies[rb.body]; lowest = min(lowest, b.pos.y - b.radius) }
            if settled < 0 && engine.r3d_ragdoll_settled(&r) { settled = f }
        }
        testing.expectf(t, worst_socket < 0.05, "worst socket gap %g m", worst_socket)
        testing.expectf(t, lowest > -0.06, "a bone sank to %g m", lowest)
        testing.expectf(t, settled > 0 && settled < 540, "settled at frame %d", settled)
        // knees and elbows ended inside their ranges, measured from the bind pose
        for k in 0 ..< len(r.joints) {
            d := defs[r.joint_def[k]]
            if d.joint != .Hinge { continue }
            _, bend := engine.r3d_ragdoll_joint_angles(&r, k)
            deg := math.to_degrees(bend)
            testing.expectf(t, deg > d.hinge_min_deg - 3 && deg < d.hinge_max_deg + 3, "%s bent %g deg", m.skeleton.names[d.node], deg)
        }
        bytes: [dynamic]u8
        for &b in bw.bodies { append(&bytes, ..mem.ptr_to_bytes(&b.pos)); append(&bytes, ..mem.ptr_to_bytes(&b.rot)) }
        hashes[pass] = engine.ser_hash(bytes[:])
        delete(bytes)
        engine.r3d_ragdoll_destroy(&r)
        engine.r3d_bodies_destroy(&bw)
        engine.r3d_world_destroy(&w)
        free_all(context.temp_allocator)
    }
    testing.expect_value(t, hashes[1], hashes[0])
}

@(test)
test_ragdoll_character_states :: proc(t: ^testing.T) {
    DT :: f32(1.0 / 60)
    m, ok := engine.r3d_model_load("examples/templar3d/assets/knight_k2.glb", decode_images = false)
    if !testing.expect(t, ok, "knight_k2.glb") { return }
    defer engine.r3d_model_destroy(&m)
    defs: [dynamic]engine.R3D_Ragdoll_Bone_Def
    defer delete(defs)
    engine.r3d_ragdoll_biped_defs(&m.skeleton, &defs, 1.67, {kg = 25, standoff_m = 0.03})
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    drv_floor(&w)
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    c: engine.R3D_Char_Ragdoll
    engine.r3d_char_ragdoll_init(&c, &bw, &m, defs[:], 4)
    defer engine.r3d_char_ragdoll_destroy(&c)
    n := len(m.skeleton.parents)
    anim := make([]engine.R3D_Trs, n)
    defer delete(anim)
    out := make([]engine.R3D_Trs, n)
    defer delete(out)
    walk := engine.r3d_anim_find_clip(m.clips[:], "Walk")
    time: f32
    pos: [3]f32
    frame :: proc(c: ^engine.R3D_Char_Ragdoll, m: ^engine.R3D_Model, bw: ^engine.R3D_Body_World, w: ^engine.R3D_Collision_World, anim, out: []engine.R3D_Trs, walk: int, time: ^f32, pos: ^[3]f32, moving: bool) {
        time^ += DT
        if moving { pos^ += {0, 0, 1.3 * DT} }
        engine.r3d_anim_clip_sample(&m.skeleton, &m.clips[walk], time^, true, anim)
        model := linalg.matrix4_translate_f32(pos^)
        engine.r3d_char_ragdoll_pre(c, m, anim, model, DT)
        engine.r3d_bodies_step(bw, w, DT)
        engine.r3d_char_ragdoll_post(c, m, anim, model, DT, out)
        free_all(context.temp_allocator)
    }
    for _ in 0 ..< 10 { frame(&c, &m, &bw, &w, anim, out, walk, &time, &pos, true) }
    testing.expect_value(t, c.state, engine.R3D_Char_Ragdoll_State.Animated)
    // a hit on the left forearm reacts and is over within a second, back on the animation
    engine.r3d_char_ragdoll_hit(&c, engine.r3d_char_ragdoll_bone(&c, &m, "LowerArm.L"), {3, 1, 0}, DT)
    testing.expect_value(t, c.state, engine.R3D_Char_Ragdoll_State.Reacting)
    for _ in 0 ..< 60 { frame(&c, &m, &bw, &w, anim, out, walk, &time, &pos, true) }
    testing.expect_value(t, c.state, engine.R3D_Char_Ragdoll_State.Animated)
    worst: f32
    for i in 0 ..< n { worst = max(worst, linalg.length(out[i].t - anim[i].t)) }
    testing.expectf(t, worst < 1e-4, "after the reaction the pose is %g m off the animation", worst)
    // a light shove is caught, a heavy one is not
    engine.r3d_char_ragdoll_stumble(&c, {12, 0, 0}, engine.r3d_char_ragdoll_bone(&c, &m, "Chest"), DT, 1, 0.8)
    for _ in 0 ..< 90 { frame(&c, &m, &bw, &w, anim, out, walk, &time, &pos, true) }
    testing.expect_value(t, c.state, engine.R3D_Char_Ragdoll_State.Animated)
    engine.r3d_char_ragdoll_stumble(&c, {400, 0, 0}, engine.r3d_char_ragdoll_bone(&c, &m, "Chest"), DT, 0.2, 1.5)
    for _ in 0 ..< 90 { frame(&c, &m, &bw, &w, anim, out, walk, &time, &pos, false) }
    testing.expect_value(t, c.state, engine.R3D_Char_Ragdoll_State.Ragdoll)
    // down for good, then back up: the get-up blends from the lying pose into the animation
    for _ in 0 ..< 360 { frame(&c, &m, &bw, &w, anim, out, walk, &time, &pos, false) }
    testing.expect(t, engine.r3d_ragdoll_settled(&c.rag))
    hips := engine.r3d_skeleton_find(&m.skeleton, "Hips")
    lying := c.drawn[hips][1, 3]
    testing.expectf(t, lying < 0.45, "the fallen hips are %g m up", lying)
    // a get-up clip placed by r3d_char_ragdoll_get_up_place starts with its hips over the body's,
    // its hips->head line along the body's
    gu := engine.r3d_anim_find_clip(m.clips[:], "GetUp_Back")
    if testing.expect(t, gu >= 0, "GetUp_Back clip") {
        head := engine.r3d_skeleton_find(&m.skeleton, "Head")
        gp, gyaw := engine.r3d_char_ragdoll_get_up_place(&c, &m, &m.clips[gu], 1, 0, hips, head)
        gl := make([]engine.R3D_Trs, n); defer delete(gl)
        gg := make([]linalg.Matrix4f32, n); defer delete(gg)
        engine.r3d_anim_clip_sample(&m.skeleton, &m.clips[gu], 0, false, gl)
        engine.r3d_pose_global(&m.skeleton, gl, gg)
        gm := linalg.matrix4_translate_f32(gp) * linalg.matrix4_rotate_f32(gyaw, {0, 1, 0})
        ph := gm * gg[hips]; pd := gm * gg[head]
        dh := [2]f32{ph[0, 3] - c.drawn[hips][0, 3], ph[2, 3] - c.drawn[hips][2, 3]}
        testing.expectf(t, linalg.length(dh) < 0.01, "placed clip hips %g m off the body", linalg.length(dh))
        a := linalg.normalize([2]f32{pd[0, 3] - ph[0, 3], pd[2, 3] - ph[2, 3]})
        b := linalg.normalize([2]f32{c.drawn[head][0, 3] - c.drawn[hips][0, 3], c.drawn[head][2, 3] - c.drawn[hips][2, 3]})
        testing.expectf(t, linalg.dot(a, b) > 0.999, "placed clip lies %g off the body's line", linalg.dot(a, b))
    }
    pelvis, _, _ := engine.r3d_char_ragdoll_lying(&c)
    pos = {pelvis.x, 0, pelvis.z}
    engine.r3d_char_ragdoll_get_up(&c, &m, linalg.matrix4_translate_f32(pos), 0.5)
    frame(&c, &m, &bw, &w, anim, out, walk, &time, &pos, false)
    testing.expect_value(t, c.state, engine.R3D_Char_Ragdoll_State.Getting_Up)
    testing.expectf(t, c.drawn[hips][1, 3] < lying + 0.1, "the get-up popped the hips to %g m", c.drawn[hips][1, 3])
    for _ in 0 ..< 40 { frame(&c, &m, &bw, &w, anim, out, walk, &time, &pos, false) }
    testing.expect_value(t, c.state, engine.R3D_Char_Ragdoll_State.Animated)
    for rb in c.rag.bones { testing.expect(t, bw.bodies[rb.body].disabled) }
}
