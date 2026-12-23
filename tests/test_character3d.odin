package voidengine_test

// character3d.odin on the CC0 character that tools/new-game.sh copies into new games.

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

@(test)
test_character3d_walks :: proc(t: ^testing.T) {
    DT :: f32(1.0 / 60)
    model, ok := engine.r3d_model_load("examples/templar3d/assets/quaternius_king.glb")
    testing.expect(t, ok, "the character loads")
    if !ok { return }
    defer engine.r3d_model_destroy(&model)
    world: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&world)
    tris: [dynamic]engine.R3D_Tri
    a, b, c, d := [3]f32{-50, 0, -50}, [3]f32{-50, 0, 50}, [3]f32{50, 0, 50}, [3]f32{50, 0, -50}
    append(&tris, engine.r3d_tri_make(a, b, c, engine.R3D_COL_PLAYER), engine.r3d_tri_make(a, c, d, engine.R3D_COL_PLAYER))
    engine.r3d_world_add_mesh(&world, tris)
    kcc := engine.r3d_kcc_default()
    engine.r3d_kcc_place(&kcc, &world, {0, 0.2, 0})

    ch: engine.R3D_Character
    defer engine.r3d_character_destroy(&ch)
    testing.expect(t, engine.r3d_character_init(&ch, &model, &kcc), "idle, walk and run clips")
    own := engine.r3d_anim3d_add_layer(&ch.motion.graph, "the game's own", .Override, len(model.skeleton.parents))
    ch.motion.graph.layers[own].enabled = false

    // standing: snapped to the heading it starts with
    for _ in 0 ..< 60 {
        engine.r3d_kcc_step(&kcc, &world, {}, DT)
        engine.r3d_character_step(&ch, &kcc, &world, 1, DT)
    }
    testing.expect(t, abs(ch.heading - 1) < 1e-4, "starts facing the heading")
    testing.expect_value(t, ch.motion.state, engine.R3D_Humanoid3d_State.Idle)
    head, has_head := engine.r3d_character_joint(&ch, "Head")
    testing.expect(t, has_head && head[1, 3] > 1.4 && head[1, 3] < 1.8, "the head is inside the 1.8 m capsule")
    _, none := engine.r3d_character_joint(&ch, "no such joint")
    testing.expect(t, !none, "an unknown joint is refused")
    hand := ch.pose.global[engine.r3d_character_joint_index(&ch, "Wrist.L")]
    shoulder := ch.pose.global[engine.r3d_character_joint_index(&ch, "UpperArm.L")]
    testing.expect(t, shoulder[1, 3] - hand[1, 3] > 0.25, "the arms hang (no T-pose)")

    // walking then running along +X: turns there, legs move, soles stay near the floor
    left := ch.motion.bones.foot[0]
    for run in ([]bool{false, true}) {
        lo, hi := f32(10), f32(-10)
        for i in 0 ..< 180 {
            speed := run ? kcc.run_speed : kcc.walk_speed
            engine.r3d_kcc_step(&kcc, &world, {speed, 0, 0}, DT)
            engine.r3d_character_step(&ch, &kcc, &world, math.PI / 2, DT)
            if i < 60 { continue }
            swing := ch.pose.global[left][2, 3] // the left foot, front to back (model space)
            lo, hi = min(lo, swing), max(hi, swing)
            for side in 0 ..< 2 {
                foot := ch.world * ch.pose.global[ch.motion.bones.foot[side]]
                testing.expect(t, foot[1, 3] > -0.02, "a foot is through the floor")
            }
        }
        testing.expect_value(t, ch.motion.state, run ? engine.R3D_Humanoid3d_State.Run : engine.R3D_Humanoid3d_State.Walk)
        testing.expect(t, hi - lo > 0.4, "the legs swing")
    }
    testing.expect(t, abs(ch.heading - math.PI / 2) < 1e-2, "turned to where it goes")
    at := [3]f32{ch.world[0, 3], ch.world[1, 3], ch.world[2, 3]}
    testing.expect(t, linalg.length(at - kcc.pos) < 1e-4, "drawn at the controller")

    // a weapon pose over the run, the other hand brought to it
    testing.expect(t, engine.r3d_character_hold(&ch, "Idle_Gun_Pointing", "Abdomen"), "the hold clip and bone")
    testing.expect(t, !engine.r3d_character_hold(&ch, "no such clip", "Abdomen"), "an unknown clip is refused")
    engine.r3d_character_hold(&ch, "Idle_Gun_Pointing", "Abdomen")
    engine.r3d_character_step(&ch, &kcc, &world, math.PI / 2, DT)
    right, _ := engine.r3d_character_joint(&ch, "Wrist.R")
    testing.expect(t, right[1, 3] - kcc.pos.y > 1.1 && right[0, 3] - kcc.pos.x > 0.3, "the gun hand is up and ahead")
    testing.expect(t, ch.hold != own && !ch.motion.graph.layers[own].enabled, "a hold leaves the game's own layers alone")
    // the same hold run through a clip: the fist travels
    lo, hi := f32(10), f32(-10)
    for i in 0 ..< 60 {
        engine.r3d_character_hold(&ch, "Sword_Slash", "Abdomen", f32(i) * DT)
        engine.r3d_character_step(&ch, &kcc, &world, math.PI / 2, DT)
        fist, _ := engine.r3d_character_joint(&ch, "Wrist.R")
        lo, hi = min(lo, fist[1, 3]), max(hi, fist[1, 3])
    }
    testing.expect(t, hi - lo > 0.3, "the strike plays")
    engine.r3d_character_hold(&ch, "Idle_Gun_Pointing", "Abdomen")
    engine.r3d_character_step(&ch, &kcc, &world, math.PI / 2, DT)
    want := kcc.pos + {0.35, 1.2, 0}
    testing.expect(t, engine.r3d_character_reach(&ch, 0, want), "the left arm reaches")
    left_hand, _ := engine.r3d_character_joint(&ch, "Wrist.L")
    testing.expect(t, linalg.length([3]f32{left_hand[0, 3], left_hand[1, 3], left_hand[2, 3]} - want) < 0.02, "the left hand is there")

    // shot from the front: the model lies where its ragdoll does
    bodies: engine.R3D_Body_World
    engine.r3d_bodies_init(&bodies)
    defer engine.r3d_bodies_destroy(&bodies)
    rig: engine.R3D_Skeleton
    engine.r3d_ragdoll_humanoid_skeleton(&rig)
    defer engine.r3d_ragdoll_humanoid_skeleton_destroy(&rig)
    locals: [engine.R3D_RAGDOLL_HUMANOID_NODES]engine.R3D_Trs
    globals: [engine.R3D_RAGDOLL_HUMANOID_NODES]linalg.Matrix4f32
    rag: engine.R3D_Ragdoll
    engine.r3d_ragdoll_humanoid_pose(&rig, kcc.pos, 0, locals[:], globals[:])
    engine.r3d_ragdoll_init(&rag, &bodies, globals[:], engine.R3D_RAGDOLL_HUMANOID_DEFS[:], 1)
    defer engine.r3d_ragdoll_destroy(&rag)
    engine.r3d_ragdoll_activate(&rag, globals[:], {-2, 0, 0}, {-6, 0, 0}, 1)
    for _ in 0 ..< 180 {
        engine.r3d_bodies_step(&bodies, &world, DT)
        rag.age += DT
        engine.r3d_character_fall(&ch, &rag, &rig, kcc.pos, 0)
    }
    fallen, _ := engine.r3d_character_joint(&ch, "Head")
    body := engine.r3d_ragdoll_node_matrix(&rag, 2)
    testing.expect(t, fallen[1, 3] - kcc.pos.y < 0.6, "the head is down")
    apart := [3]f32{fallen[0, 3] - body[0, 3], fallen[1, 3] - body[1, 3], fallen[2, 3] - body[2, 3]}
    testing.expect(t, linalg.length(apart) < 0.35, "the head follows the ragdoll's")
}
