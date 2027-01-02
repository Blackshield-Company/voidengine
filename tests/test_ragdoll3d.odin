package voidengine_test

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import engine "../src/core"

@(private = "file")
rag_test_pose :: proc(s: ^engine.R3D_Skeleton, local: []engine.R3D_Trs) {
    append(&s.parents, -1, 0, 1, 1, 3, 0, 5)
    append(&s.rest,
        engine.R3D_Trs{t = {0, 0.9, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, 0.45, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, 0.4, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, 0, 0.3}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.35, 0.2}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, 0, 0.15}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}},
        engine.R3D_Trs{t = {0, -0.75, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}})
    copy(local, s.rest[:])
}

@(private = "file")
RAG_TEST_DEFS := [5]engine.R3D_Ragdoll_Bone_Def{
        {node = 0, end = 1, parent = -1, radius = 0.18, mass = 10, shape = .Capsule},
        {node = 1, end = 2, parent = 0, radius = 0.16, mass = 8, shape = .Capsule, cone_deg = 55, twist_deg = 25},
        {node = 2, end = -1, parent = 1, radius = 0.13, mass = 2, shape = .Sphere, cone_deg = 35, twist_deg = 30},
        {node = 3, end = 4, parent = 1, radius = 0.08, mass = 2, shape = .Capsule, joint = .Hinge},
        {node = 5, end = 6, parent = 0, radius = 0.11, mass = 5, shape = .Capsule, cone_deg = 60, twist_deg = 20},
}

@(private = "file")
rag_test_floor :: proc(w: ^engine.R3D_Collision_World) {
    tris: [dynamic]engine.R3D_Tri
    append(&tris, engine.r3d_tri_make({-20, 0, -20}, {-20, 0, 20}, {20, 0, 20}, 0xffffffff),
        engine.r3d_tri_make({-20, 0, -20}, {20, 0, 20}, {20, 0, -20}, 0xffffffff))
    engine.r3d_world_add_mesh(w, tris)
}

@(private = "file")
rag_test_hash :: proc(bw: ^engine.R3D_Body_World) -> u64 {
    bytes: [dynamic]u8
    defer delete(bytes)
    for &b in bw.bodies {
        append(&bytes, ..mem.ptr_to_bytes(&b.pos))
        append(&bytes, ..mem.ptr_to_bytes(&b.rot))
        append(&bytes, ..mem.ptr_to_bytes(&b.sleeping))
    }
    return engine.ser_hash(bytes[:])
}

@(test)
test_ragdoll_rest_socket_and_pose :: proc(t: ^testing.T) {
    s: engine.R3D_Skeleton
    defer { delete(s.parents); delete(s.rest) }
    trs: [7]engine.R3D_Trs
    rag_test_pose(&s, trs[:])
    global: [7]linalg.Matrix4f32
    engine.r3d_pose_global(&s, trs[:], global[:])
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    bw.gravity = {}
    defer engine.r3d_bodies_destroy(&bw)
    r: engine.R3D_Ragdoll
    engine.r3d_ragdoll_init(&r, &bw, global[:], RAG_TEST_DEFS[:], 1)
    defer engine.r3d_ragdoll_destroy(&r)
    testing.expect(t, !r.active)
    engine.r3d_ragdoll_activate(&r, global[:])
    initial_socket, initial_angular := engine.r3d_ragdoll_joint_error(&r)
    testing.expectf(t, initial_socket < 0.0001 && initial_angular < 0.0001, "activation errors %g %g", initial_socket, initial_angular)
    engine.r3d_bodies_step(&bw, nil, 1.0 / 60)
    for _ in 0 ..< 119 { engine.r3d_bodies_step(&bw, nil, 1.0 / 60) }
    socket, angular := engine.r3d_ragdoll_joint_error(&r)
    testing.expectf(t, socket < 0.002 && angular < 0.002, "rest errors socket=%g angular=%g", socket, angular)
    testing.expect(t, engine.r3d_ragdoll_settled(&r))
    before := rag_test_hash(&bw)
    for _ in 0 ..< 30 { engine.r3d_bodies_step(&bw, nil, 1.0 / 60) }
    testing.expect_value(t, rag_test_hash(&bw), before)

    // Full physics mapped back to local TRS agrees with each body node.
    out: [7]engine.R3D_Trs
    engine.r3d_ragdoll_apply(&r, &s, trs[:], 1, out[:])
    mapped: [7]linalg.Matrix4f32
    engine.r3d_pose_global(&s, out[:], mapped[:])
    for rb, i in r.bones {
        want := engine.r3d_ragdoll_node_matrix(&r, i)
        got := mapped[rb.node]
        testing.expect(t, linalg.length(rag_test_matrix_pos(got) - rag_test_matrix_pos(want)) < 0.0001)
    }
    // Zero weight is exactly the animation (within normalised quaternion math).
    engine.r3d_ragdoll_apply(&r, &s, trs[:], 0, out[:])
    for i in 0 ..< 7 {
        testing.expect(t, linalg.length(out[i].t - trs[i].t) < 0.00001)
        testing.expect(t, abs(abs(engine.r3d_quat_dot(out[i].r, trs[i].r)) - 1) < 0.00001)
    }
}

@(private = "file")
rag_test_matrix_pos :: proc(m: linalg.Matrix4f32) -> [3]f32 { return {m[0, 3], m[1, 3], m[2, 3]} }

@(test)
test_ragdoll_cone_twist_hinge_limits :: proc(t: ^testing.T) {
    s: engine.R3D_Skeleton
    defer { delete(s.parents); delete(s.rest) }
    trs: [7]engine.R3D_Trs
    rag_test_pose(&s, trs[:])
    global: [7]linalg.Matrix4f32
    engine.r3d_pose_global(&s, trs[:], global[:])
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    bw.gravity = {}
    defer engine.r3d_bodies_destroy(&bw)
    r: engine.R3D_Ragdoll
    engine.r3d_ragdoll_init(&r, &bw, global[:], RAG_TEST_DEFS[:], 1)
    defer engine.r3d_ragdoll_destroy(&r)
    engine.r3d_ragdoll_activate(&r, global[:])

    // Force the spine 100 degrees off its parent: the 55 degree cone holds.
    child := &bw.bodies[r.bones[1].body]
    child.rot = engine.r3d_quat_normalize(engine.r3d_quat_mul(engine.r3d_quat_axis_angle({1, 0, 0}, math.to_radians(f32(100))), child.rot))
    engine.r3d_bodies_step(&bw, nil, 1.0 / 60)
    _, angular := engine.r3d_ragdoll_joint_error(&r)
    testing.expectf(t, angular < 0.01, "cone excess %g rad", angular)

    // Excess twist about the spine's own axis is clamped to 25 degrees.
    engine.r3d_ragdoll_activate(&r, global[:])
    child = &bw.bodies[r.bones[1].body]
    child.rot = engine.r3d_quat_normalize(engine.r3d_quat_mul(child.rot, engine.r3d_quat_axis_angle({0, 1, 0}, math.to_radians(f32(120)))))
    engine.r3d_bodies_step(&bw, nil, 1.0 / 60)
    _, angular = engine.r3d_ragdoll_joint_error(&r)
    testing.expectf(t, angular < 0.01, "twist excess %g rad", angular)

    // A hinge permits rotation about its x axis but the axes remain parallel.
    engine.r3d_ragdoll_activate(&r, global[:])
    arm := &bw.bodies[r.bones[3].body]
    arm.rot = engine.r3d_quat_normalize(engine.r3d_quat_mul(engine.r3d_quat_axis_angle({1, 0, 0}, math.to_radians(f32(70))), arm.rot))
    engine.r3d_bodies_step(&bw, nil, 1.0 / 60)
    _, angular = engine.r3d_ragdoll_joint_error(&r)
    testing.expectf(t, angular < 0.01, "hinge excess %g rad", angular)
}

@(test)
test_ragdoll_death_settles_deterministically :: proc(t: ^testing.T) {
    hashes: [2]u64
    settle: [2]int
    for pass in 0 ..< 2 {
        w: engine.R3D_Collision_World
        rag_test_floor(&w)
        s: engine.R3D_Skeleton
        trs: [7]engine.R3D_Trs
        rag_test_pose(&s, trs[:])
        global: [7]linalg.Matrix4f32
        engine.r3d_pose_global(&s, trs[:], global[:])
        bw: engine.R3D_Body_World
        engine.r3d_bodies_init(&bw)
        r: engine.R3D_Ragdoll
        engine.r3d_ragdoll_init(&r, &bw, global[:], RAG_TEST_DEFS[:], 1)
        engine.r3d_ragdoll_activate(&r, global[:], {1.5, 0, 0}, {0.4, 0, 0.2}, 3)
        // Velocity carry-over happens before constraints and contacts.
        for rb in r.bones { testing.expect(t, linalg.length(bw.bodies[rb.body].vel) > 0.1) }
        initial := engine.r3d_ragdoll_kinetic_energy(&r)
        peak := initial
        worst_socket, worst_angle: f32
        settle[pass] = -1
        for frame in 0 ..< 720 {
            engine.r3d_bodies_step(&bw, &w, 1.0 / 60)
            e := engine.r3d_ragdoll_kinetic_energy(&r)
            peak = max(peak, e)
            socket, angular := engine.r3d_ragdoll_joint_error(&r)
            worst_socket, worst_angle = max(worst_socket, socket), max(worst_angle, angular)
            bad := false
            for b, bi in bw.bodies {
                if b.pos.y <= -0.5 || linalg.length(b.vel) >= 35 || linalg.length(b.ang_vel) >= 60 {
                    testing.expectf(t, false, "frame %d body %d pos=%v vel=%v ang=%v", frame, bi, b.pos, b.vel, b.ang_vel)
                    bad = true
                    break
                }
            }
            if bad { break }
            if engine.r3d_ragdoll_settled(&r) && settle[pass] < 0 { settle[pass] = frame }
            free_all(context.temp_allocator)
        }
        testing.expectf(t, peak < initial + 250, "energy %g -> %g", initial, peak)
        if worst_socket >= 0.08 || worst_angle >= 0.08 || settle[pass] < 0 {
            fmt.printfln("RAG final pass=%d settle=%d energy=%g", pass, settle[pass], engine.r3d_ragdoll_kinetic_energy(&r))
            for rb in r.bones { b := &bw.bodies[rb.body]; fmt.printfln("RAG body=%d pos=%v vel=%v ang=%v rest=%g sleep=%v inv=%g", rb.body, b.pos, b.vel, b.ang_vel, b.rest_s, b.sleeping, b.inv_mass) }
            for ix in r.joints {
                j := &bw.angular_joints[ix]
                qa, qb := bw.bodies[j.a].rot, bw.bodies[j.b].rot
                wa := engine.r3d_quat_rotate(qa, j.axis_a)
                wb := engine.r3d_quat_rotate(qb, j.axis_b)
                fmt.printfln("RAG joint=%d hinge=%v cone_angle=%g limit=%g", ix, j.hinge, math.acos(clamp(linalg.dot(wa, wb), -1, 1)), j.cone)
            }
        }
        testing.expectf(t, worst_socket < 0.08 && worst_angle < 0.08, "worst errors %g m %g rad", worst_socket, worst_angle)
        testing.expectf(t, settle[pass] >= 0 && settle[pass] < 600, "not settled (frame %d)", settle[pass])
        hashes[pass] = rag_test_hash(&bw)
        engine.r3d_ragdoll_destroy(&r)
        engine.r3d_bodies_destroy(&bw)
        delete(s.parents); delete(s.rest)
        engine.r3d_world_destroy(&w)
    }
    testing.expect_value(t, hashes[1], hashes[0])
    testing.expect_value(t, settle[1], settle[0])
}

@(test)
test_ragdoll_pile_groups_and_reuse :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    rag_test_floor(&w)
    s: engine.R3D_Skeleton
    defer { delete(s.parents); delete(s.rest) }
    trs: [7]engine.R3D_Trs
    rag_test_pose(&s, trs[:])
    global: [7]linalg.Matrix4f32
    engine.r3d_pose_global(&s, trs[:], global[:])
    bw: engine.R3D_Body_World
    engine.r3d_bodies_init(&bw)
    defer engine.r3d_bodies_destroy(&bw)
    a, b: engine.R3D_Ragdoll
    engine.r3d_ragdoll_init(&a, &bw, global[:], RAG_TEST_DEFS[:], 11)
    defer engine.r3d_ragdoll_destroy(&a)
    engine.r3d_ragdoll_init(&b, &bw, global[:], RAG_TEST_DEFS[:], 12)
    defer engine.r3d_ragdoll_destroy(&b)
    engine.r3d_ragdoll_activate(&a, global[:], {0.5, 0, 0})
    moved: [7]linalg.Matrix4f32
    for i in 0 ..< 7 { moved[i] = linalg.matrix4_translate_f32({0.35, 0.5, 0}) * global[i] }
    engine.r3d_ragdoll_activate(&b, moved[:], {-0.5, 0, 0})
    for _ in 0 ..< 720 {
        engine.r3d_bodies_step(&bw, &w, 1.0 / 60)
        free_all(context.temp_allocator)
    }
    if !engine.r3d_ragdoll_settled(&a) || !engine.r3d_ragdoll_settled(&b) {
        for body, i in bw.bodies { fmt.printfln("RAG pile body=%d pos=%v vel=%v ang=%v rest=%g sleep=%v", i, body.pos, body.vel, body.ang_vel, body.rest_s, body.sleeping) }
    }
    testing.expect(t, engine.r3d_ragdoll_settled(&a) && engine.r3d_ragdoll_settled(&b))
    testing.expect_value(t, len(bw.bodies), 10)
    // Reactivation resets the same bodies instead of growing the world.
    engine.r3d_ragdoll_activate(&a, global[:], {1, 0, 0})
    testing.expect_value(t, len(bw.bodies), 10)
    testing.expect(t, a.active && !engine.r3d_ragdoll_settled(&a))
    engine.r3d_ragdoll_deactivate(&a)
    testing.expect(t, !a.active && bw.bodies[a.bones[0].body].inv_mass == 0)
    testing.expect(t, bw.bodies[a.bones[0].body].disabled) // no invisible obstacle where it stood
}
