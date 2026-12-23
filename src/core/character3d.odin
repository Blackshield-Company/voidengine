package voidengine

import "core:math"
import "core:math/linalg"

// ============================================================================
// character3d: one walking, running, jumping figure from a glTF model, for
// games that just want a character on their capsule controller. It joins the
// pieces that already exist: the model pose (r3d_model.odin), the humanoid
// controller (humanoid3d.odin: idle / walk / run blended by speed without
// foot skating, jump, strafe) and its ground IK. Several characters can share
// one loaded model; each has its own pose.
//
//   model, ok := ve.r3d_model_load("assets/character.glb")
//   ok = ve.r3d_character_init(&hero, &model, &kcc)
//   ve.r3d_character_step(&hero, &kcc, &world, heading, dt)  // after r3d_kcc_step
//   ve.gl3d_pbr_draw_model(r, &pbr, &model_gl, &hero.pose, hero.world)
//
// It only reads the controller, so it stays outside the simulation: a
// headless run needs no model.
// ============================================================================

R3D_Character :: struct {
    model:   ^R3D_Model, // not owned
    motion:  R3D_Humanoid3d,
    pose:    R3D_Model_Pose,
    world:   linalg.Matrix4f32, // draw the model with this
    heading: f32, // radians, 0 = +Z: eases toward the one asked for
    scale:   f32, // model units to metres
    turn:    f32, // how fast it eases (1/s)
    placed:  bool, // false: the next step snaps to the heading (start, respawn)
    hold:    int,  // its layer in motion.graph.layers (r3d_character_hold), -1: none yet
}

// The model must outlive the character. It is scaled to the controller's
// height; `rig` names its bones and its idle, walk and run clips. False when
// a clip is missing.
r3d_character_init :: proc(c: ^R3D_Character, model: ^R3D_Model, kcc: ^R3D_Kcc, rig := R3D_HUMANOID_RIG_DEFAULT) -> bool {
    c^ = {model = model, scale = 1, turn = 14, hold = -1, world = linalg.MATRIX4F32_IDENTITY}
    top: f32
    for &p in model.prims { if p.skin >= 0 && p.lod == 0 && !p.gear { top = max(top, p.bounds_max.y) } }
    if top > 0 { c.scale = kcc.height / top }
    r3d_model_pose_init(&c.pose, model)
    return r3d_humanoid3d_init(&c.motion, model, kcc, c.scale, rig)
}

r3d_character_destroy :: proc(c: ^R3D_Character) {
    r3d_humanoid3d_destroy(&c.motion)
    r3d_model_pose_destroy(&c.pose)
    c^ = {}
}

// Pose the character for where the controller is now. `heading` is where it
// should face (0 = +Z, atan2(dir.x, dir.z)). strafe: it keeps that facing
// while moving any way (needs the rig's back / left / right clips).
r3d_character_step :: proc(c: ^R3D_Character, kcc: ^R3D_Kcc, world: ^R3D_Collision_World, heading, dt: f32, strafe := false) {
    if c.model == nil || dt <= 0 { return }
    turned: f32
    if c.placed {
        turned = math.angle_diff(c.heading, heading) * (1 - math.exp(-c.turn * dt))
    } else {
        c.heading = heading
        c.placed = true
        r3d_humanoid3d_release_feet(&c.motion)
    }
    c.heading = math.wrap(c.heading + turned, math.TAU)
    r3d_humanoid3d_set_strafe(&c.motion, strafe, {math.sin(c.heading), math.cos(c.heading)})
    r3d_humanoid3d_update(&c.motion, c.model, kcc, dt, turned / dt)
    r3d_humanoid3d_evaluate(&c.motion, &c.pose, c.model)
    c.world = r3d_trs_matrix({t = kcc.pos, r = r3d_quat_axis_angle({0, 1, 0}, c.heading), s = c.scale})
    if world != nil {
        options := r3d_humanoid3d_ground_options(c.world)
        options.mask = kcc.mask
        r3d_humanoid3d_ground_ik(&c.motion, &c.pose, c.model, world, options)
    }
}

r3d_character_joint_index :: proc(c: ^R3D_Character, name: string) -> int {
    for n, i in c.model.skeleton.names { if n == name { return i } }
    return -1
}

// World matrix of a joint of the current pose without the model's scale, to
// draw a prop in a hand; false when the model has no such joint.
r3d_character_joint :: proc(c: ^R3D_Character, name: string) -> (m: linalg.Matrix4f32, ok: bool) {
    i := r3d_character_joint_index(c, name)
    if i < 0 { return linalg.MATRIX4F32_IDENTITY, false }
    t := r3d_trs_from_matrix(c.world * c.pose.global[i])
    t.s = 1
    return r3d_trs_matrix(t), true
}

// Hold bone `from` and everything below it as in `clip` while the legs keep
// walking: a weapon aimed on the move. It holds the clip's first frame, or the
// one at `t` seconds: call it every frame with a running t to play a strike
// once. weight 0..1 blends it over the walk. "" lets go.
r3d_character_hold :: proc(c: ^R3D_Character, clip, from: string, t: f32 = 0, weight: f32 = 1) -> bool {
    g := &c.motion.graph
    s := &c.model.skeleton
    if c.hold < 0 { c.hold = r3d_anim3d_add_layer(g, "hold", .Override, len(s.parents)) }
    layer := &g.layers[c.hold]
    layer.enabled = false
    if len(clip) == 0 { return true }
    ci, root := r3d_anim_find_clip(c.model.clips[:], clip), r3d_character_joint_index(c, from)
    if ci < 0 || root < 0 { return false }
    r3d_anim_clip_sample(s, &c.model.clips[ci], t, false, layer.pose[:])
    for i in 0 ..< len(s.parents) {
        j := i
        for j >= 0 && j != root { j = s.parents[j] }
        layer.mask[i] = j == root ? 1 : 0
    }
    layer.weight = clamp(weight, 0, 1)
    layer.enabled = true
    return true
}

// After r3d_character_step: bend the arm (0 left, 1 right) so its wrist is at
// `target` (world), the elbow down: the second hand on a long gun.
r3d_character_reach :: proc(c: ^R3D_Character, side: int, target: [3]f32) -> bool {
    upper, lower := c.motion.bones.upper_arm[side], c.motion.bones.lower_arm[side]
    if upper < 0 || lower < 0 { return false }
    wrist := -1
    for p, i in c.model.skeleton.parents { if p == lower { wrist = i; break } }
    if wrist < 0 { return false }
    m := c.pose.global[upper]
    pole := [3]f32{m[0, 3], m[1, 3], m[2, 3]} + [3]f32{side == 0 ? 0.3 : -0.3, -1, 0} / c.scale
    return r3d_ik3d_model_two_bone(&c.pose, c.model, upper, lower, wrist, r3d_mat4_transform_point(linalg.inverse(c.world), target), pole, 1).ok
}

// Pose the character by a fallen body of the generic humanoid ragdoll
// (R3D_RAGDOLL_HUMANOID_DEFS) that was started upright at feet / yaw
// (r3d_ragdoll_humanoid_pose) where the character stood. Each part of the
// model turns with its ragdoll bone and keeps its own proportions; the pose
// it died in relaxes to standing in the first quarter second. Call it instead
// of r3d_character_step while the ragdoll is active.
r3d_character_fall :: proc(c: ^R3D_Character, r: ^R3D_Ragdoll, rig: ^R3D_Skeleton, feet: [3]f32, yaw: f32) {
    b := &c.motion.bones
    s := &c.model.skeleton
    n := len(s.parents)
    if !r.active || len(r.bones) < len(R3D_RAGDOLL_HUMANOID_DEFS) || b.pelvis < 0 || b.head < 0 { return }

    // the standing pose the ragdoll's bones turn, in the world
    from := make([]R3D_Trs, n, context.temp_allocator)
    start := make([]linalg.Matrix4f32, n, context.temp_allocator)
    r3d_anim_clip_sample(s, &c.model.clips[c.motion.clips[0]], 0, true, from)
    r3d_pose_blend(c.pose.local[:], from, clamp(r.age * 4, 0, 1), from)
    r3d_pose_global(s, from, start)
    c.world = r3d_trs_matrix({t = feet, r = r3d_quat_axis_angle({0, 1, 0}, math.PI / 2 - yaw), s = c.scale})
    for &m in start { m = c.world * m }

    // how far each ragdoll bone has moved from upright
    upright_local: [R3D_RAGDOLL_HUMANOID_NODES]R3D_Trs
    upright: [R3D_RAGDOLL_HUMANOID_NODES]linalg.Matrix4f32
    r3d_ragdoll_humanoid_pose(rig, feet, yaw, upright_local[:], upright[:])
    moved: [len(R3D_RAGDOLL_HUMANOID_DEFS)]linalg.Matrix4f32
    for &m, i in moved { m = r3d_ragdoll_node_matrix(r, i) * linalg.inverse(upright[r.bones[i].node]) }

    // which one carries each joint: its own, else its parent's (the ragdoll's
    // bones: pelvis, spine, head, arms, legs, the first of each pair at the
    // character's right)
    by := make([]int, n, context.temp_allocator)
    for &x in by { x = -1 }
    chest := b.head
    for s.parents[chest] >= 0 && s.parents[chest] != b.pelvis { chest = s.parents[chest] }
    by[chest], by[b.head], by[b.pelvis] = 1, 2, 0
    for side in 0 ..< 2 {
        if b.upper_arm[side] >= 0 { by[b.upper_arm[side]] = 4 - side }
        if b.upper_leg[side] >= 0 { by[b.upper_leg[side]] = 6 - side }
        if b.foot[side] >= 0 { by[b.foot[side]] = 6 - side } // rigs may keep the feet out of the legs' chain
    }
    for i in 0 ..< n { if by[i] < 0 { by[i] = s.parents[i] >= 0 ? by[s.parents[i]] : 0 } }

    at := proc(m: linalg.Matrix4f32) -> [3]f32 { return {m[0, 3], m[1, 3], m[2, 3]} }
    out := c.pose.global[:]
    place :: proc(turn, start: linalg.Matrix4f32, pos: [3]f32) -> linalg.Matrix4f32 {
        m := turn * start
        m[0, 3], m[1, 3], m[2, 3] = pos.x, pos.y, pos.z
        return m
    }
    vec := proc(m: linalg.Matrix4f32, v: [3]f32) -> [3]f32 { return (m * [4]f32{v.x, v.y, v.z, 0}).xyz }
    for i in 0 ..< n {
        p := s.parents[i]
        pos := p < 0 ? r3d_mat4_transform_point(moved[0], at(start[i])) : at(out[p]) + vec(moved[by[p]], at(start[i]) - at(start[p]))
        out[i] = place(moved[by[i]], start[i], pos)
    }
    for side in 0 ..< 2 { // the feet stay on the shins
        foot, shin := b.foot[side], b.lower_leg[side]
        if foot < 0 || shin < 0 || s.parents[foot] == shin { continue }
        out[foot] = place(moved[by[foot]], start[foot], at(out[shin]) + vec(moved[by[shin]], at(start[foot]) - at(start[shin])))
    }
    inverse := linalg.inverse(c.world)
    for &m in out { m = inverse * m }
    for &sk, i in c.model.skins { r3d_skin_matrices(&sk, out, c.pose.joints[i][:]) }
    c.placed = false // standing up again starts fresh
}
