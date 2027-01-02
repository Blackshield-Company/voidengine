package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(private="file")
make_skel :: proc(names: []string, parents: []int, rest: []engine.R3D_Trs) -> engine.R3D_Skeleton {
    s: engine.R3D_Skeleton
    for n, i in names {
        append(&s.names, n)
        append(&s.parents, parents[i])
        append(&s.rest, rest[i])
    }
    return s
}

@(private="file")
free_skel :: proc(s: ^engine.R3D_Skeleton) {
    delete(s.names)
    delete(s.parents)
    delete(s.rest)
}

@(private="file")
quat_near :: proc(a, b: engine.R3D_Quat) -> bool {
    return abs(abs(engine.r3d_quat_dot(a, b)) - 1) < 1e-4
}

// Mixamo names normalise to the plain bone names.
@(test)
test_retarget_norm :: proc(t: ^testing.T) {
    testing.expect_value(t, engine.r3d_retarget_norm("mixamorig:LeftArm"), "leftarm")
    testing.expect_value(t, engine.r3d_retarget_norm("mixamorig_LeftArm"), "leftarm")
    testing.expect_value(t, engine.r3d_retarget_norm("UpperArm.L"), "upperarml")
    testing.expect_value(t, engine.r3d_retarget_norm("left_arm"), "leftarm")
}

// A T-pose source drives an A-pose target: the arm's world-space change from
// rest carries over, the hips translation scales with the rest height.
@(test)
test_retarget_clip :: proc(t: ^testing.T) {
    I := engine.R3D_TRS_IDENTITY
    hips_s := I; hips_s.t = {0, 1, 0}
    arm_s := I; arm_s.t = {0.2, 0.4, 0}
    src := make_skel({"mixamorig:Hips", "mixamorig:LeftArm", "mixamorig:LeftToeBase"}, {-1, 0, 0}, {hips_s, arm_s, I})
    defer free_skel(&src)

    // target: hips turned 90 degrees about y at rest, arm 45 degrees down (A pose)
    hips_d := I; hips_d.t = {0, 0.5, 0}; hips_d.r = engine.r3d_quat_axis_angle({0, 1, 0}, math.PI / 2)
    arm_d := I; arm_d.t = {0.1, 0.2, 0}; arm_d.r = engine.r3d_quat_axis_angle({0, 0, 1}, -math.PI / 4)
    dst := make_skel({"Root", "Hips", "UpperArm.L"}, {-1, 0, 1}, {I, hips_d, arm_d})
    defer free_skel(&dst)

    key := engine.r3d_quat_axis_angle({0, 1, 0}, math.PI / 2) // arm swings forward 90 degrees
    clip: engine.R3D_Anim_Clip
    clip.name = strings.clone("swing")
    clip.duration = 1
    {
        tr := engine.R3D_Anim_Track{node = 1, path = .Rotation, interp = .Linear}
        tr.times = make([]f32, 2)
        tr.values = make([]f32, 8)
        tr.times[0], tr.times[1] = 0, 1
        q0 := arm_s.r
        tr.values[0], tr.values[1], tr.values[2], tr.values[3] = q0.x, q0.y, q0.z, q0.w
        tr.values[4], tr.values[5], tr.values[6], tr.values[7] = key.x, key.y, key.z, key.w
        append(&clip.tracks, tr)
        tt := engine.R3D_Anim_Track{node = 0, path = .Translation, interp = .Linear}
        tt.times = make([]f32, 1)
        tt.values = make([]f32, 3)
        tt.values[0], tt.values[1], tt.values[2] = 0, 1.2, 0
        append(&clip.tracks, tt)
        // toe track: no counterpart, dropped
        tz := engine.R3D_Anim_Track{node = 2, path = .Rotation, interp = .Linear}
        tz.times = make([]f32, 1)
        tz.values = make([]f32, 4)
        tz.values[3] = 1
        append(&clip.tracks, tz)
    }
    defer engine.r3d_anim_clip_destroy(&clip)

    out := engine.r3d_retarget_clip(&src, &clip, &dst, engine.R3D_RETARGET_MIXAMO_QUATERNIUS[:])
    defer engine.r3d_anim_clip_destroy(&out)
    testing.expect_value(t, len(out.tracks), 2)
    for tr in out.tracks {
        switch tr.path {
        case .Rotation:
            testing.expect_value(t, tr.node, 2)
            // key 0 is the source rest: the target rest comes out
            q0 := engine.R3D_Quat{tr.values[0], tr.values[1], tr.values[2], tr.values[3]}
            testing.expect(t, quat_near(q0, arm_d.r))
            // key 1: global target arm = hips rest * local; its change from the
            // global rest must equal the source's world change (90 deg about y)
            q1 := engine.R3D_Quat{tr.values[4], tr.values[5], tr.values[6], tr.values[7]}
            g1 := engine.r3d_quat_mul(hips_d.r, q1)
            g0 := engine.r3d_quat_mul(hips_d.r, arm_d.r)
            delta := engine.r3d_quat_mul(g1, engine.r3d_quat_conj(g0))
            testing.expectf(t, quat_near(delta, key), "world change %v, want %v", delta, key)
        case .Translation:
            testing.expect_value(t, tr.node, 1)
            // +0.2 m on a 1 m hips becomes +0.1 m on a 0.5 m hips (Root is identity)
            testing.expectf(t, abs(tr.values[1] - 0.6) < 1e-4 && abs(tr.values[0]) < 1e-4, "hips %v", tr.values[:3])
        case .Scale:
            testing.fail(t)
        }
    }
}

// The real King rig: rename it to Mixamo bone names, retarget its Walk clip
// back through the Mixamo -> Quaternius table; every table bone samples the
// same rotation as the original clip (identical rests: an exact round trip).
@(test)
test_retarget_king_roundtrip :: proc(t: ^testing.T) {
    path := "examples/templar3d/assets/quaternius_king.glb"
    if !os.exists(path) { return }
    model, ok := engine.r3d_model_load(path)
    if !testing.expect(t, ok) { return }
    defer engine.r3d_model_destroy(&model)
    walk := -1
    for c, i in model.clips { if c.name == "Walk" { walk = i } }
    if !testing.expect(t, walk >= 0) { return }

    src: engine.R3D_Skeleton
    defer free_skel(&src)
    mapped := 0
    for n, i in model.skeleton.names {
        name := strings.concatenate({"king:", n}, context.temp_allocator) // a bone outside the table must not match by chance
        for p in engine.R3D_RETARGET_MIXAMO_QUATERNIUS { if p.dst == n { name = strings.concatenate({"mixamorig:", p.src}, context.temp_allocator); mapped += 1 } }
        append(&src.names, name)
        append(&src.parents, model.skeleton.parents[i])
        append(&src.rest, model.skeleton.rest[i])
    }
    testing.expectf(t, mapped == len(engine.R3D_RETARGET_MIXAMO_QUATERNIUS), "%d of %d table bones on the King", mapped, len(engine.R3D_RETARGET_MIXAMO_QUATERNIUS))

    out := engine.r3d_retarget_clip(&src, &model.clips[walk], &model.skeleton, engine.R3D_RETARGET_MIXAMO_QUATERNIUS[:], aim = engine.R3D_RETARGET_MIXAMO_AIM[:])
    defer engine.r3d_anim_clip_destroy(&out)
    n := len(model.skeleton.names)
    a := make([]engine.R3D_Trs, n, context.temp_allocator)
    b := make([]engine.R3D_Trs, n, context.temp_allocator)
    worst, moved := f32(0), f32(0)
    for k in 0 ..< 8 {
        tt := f32(k) / 8 * model.clips[walk].duration
        engine.r3d_anim_clip_sample(&model.skeleton, &model.clips[walk], tt, true, a)
        engine.r3d_anim_clip_sample(&model.skeleton, &out, tt, true, b)
        for p in engine.R3D_RETARGET_MIXAMO_QUATERNIUS {
            i := engine.r3d_skeleton_find(&model.skeleton, p.dst)
            if i < 0 { continue }
            worst = max(worst, 1 - abs(engine.r3d_quat_dot(a[i].r, b[i].r)))
        }
        for name in ([?]string{"Body", "Head", "Foot.L", "Foot.R"}) { moved = max(moved, linalg.length(bone_at(&model.skeleton, a, name) - bone_at(&model.skeleton, b, name))) }
    }
    testing.expectf(t, worst < 1e-4, "worst rotation mismatch %v", worst)
    testing.expectf(t, moved < 0.002, "a bone ends up %.3f m from where the original clip has it", moved)
}

// A joint for the rigs below: name, parent, position in the rest pose (metres,
// +y up, facing +z). Bones turn so their y runs along them, as Blender's do.
@(private="file")
Joint :: struct { name, parent: string, pos: [3]f32 }

@(private="file")
rig :: proc(joints: []Joint) -> (s: engine.R3D_Skeleton) {
    rot := make([]engine.R3D_Quat, len(joints), context.temp_allocator)
    for j, i in joints {
        parent := -1
        for k, n in joints { if k.name == j.parent { parent = n } }
        axis := [3]f32{0, 1, 0}
        for k in joints { if k.parent == j.name { axis = linalg.normalize(k.pos - j.pos); break } }
        c := linalg.cross([3]f32{0, 1, 0}, axis)
        rot[i] = axis.y < -0.999 ? {1, 0, 0, 0} : engine.r3d_quat_normalize({c.x, c.y, c.z, 1 + axis.y})
        trs := engine.R3D_TRS_IDENTITY
        trs.t, trs.r = j.pos, rot[i]
        if parent >= 0 {
            inv := engine.r3d_quat_conj(rot[parent])
            trs.t = engine.r3d_quat_rotate(inv, j.pos - joints[parent].pos)
            trs.r = engine.r3d_quat_mul(inv, rot[i])
        }
        append(&s.names, j.name)
        append(&s.parents, parent)
        append(&s.rest, trs)
    }
    return
}

// Where a bone points in a pose: from bone a to bone b.
@(private="file")
points :: proc(s: ^engine.R3D_Skeleton, pose: []engine.R3D_Trs, a, b: string) -> [3]f32 {
    n := len(s.names)
    posed := engine.R3D_Skeleton{names = s.names, parents = s.parents}
    for p in pose { append(&posed.rest, p) }
    defer delete(posed.rest)
    rot := make([][4]f32, n, context.temp_allocator)
    pos := make([][3]f32, n, context.temp_allocator)
    engine.r3d_skeleton_rest_globals(&posed, rot, pos)
    return linalg.normalize(pos[engine.r3d_skeleton_find(s, b)] - pos[engine.r3d_skeleton_find(s, a)])
}

@(private="file")
degrees_between :: proc(a, b: [3]f32) -> f32 { return math.to_degrees(math.acos(clamp(linalg.dot(a, b), -1, 1))) }

// Left half of a Mixamo rig in its T-pose.
@(private="file")
MIXAMO_HALF := [?]Joint{
    {"mixamorig:Hips", "", {0, 1, 0}}, {"mixamorig:Spine", "mixamorig:Hips", {0, 1.1, 0}},
    {"mixamorig:Spine1", "mixamorig:Spine", {0, 1.2, 0}}, {"mixamorig:Spine2", "mixamorig:Spine1", {0, 1.3, 0}},
    {"mixamorig:Neck", "mixamorig:Spine2", {0, 1.5, 0}}, {"mixamorig:Head", "mixamorig:Neck", {0, 1.6, 0}},
    {"mixamorig:LeftShoulder", "mixamorig:Spine2", {0.06, 1.44, 0}}, {"mixamorig:LeftArm", "mixamorig:LeftShoulder", {0.18, 1.44, 0}},
    {"mixamorig:LeftForeArm", "mixamorig:LeftArm", {0.45, 1.44, 0}}, {"mixamorig:LeftHand", "mixamorig:LeftForeArm", {0.72, 1.44, 0}},
    {"mixamorig:LeftHandMiddle1", "mixamorig:LeftHand", {0.82, 1.44, 0}}, {"mixamorig:LeftHandMiddle2", "mixamorig:LeftHandMiddle1", {0.86, 1.44, 0}},
    {"mixamorig:LeftHandMiddle3", "mixamorig:LeftHandMiddle2", {0.89, 1.44, 0}},
    {"mixamorig:LeftHandIndex1", "mixamorig:LeftHand", {0.82, 1.44, 0.03}}, {"mixamorig:LeftHandPinky1", "mixamorig:LeftHand", {0.8, 1.44, -0.04}},
    {"mixamorig:LeftUpLeg", "mixamorig:Hips", {0.09, 0.95, 0}}, {"mixamorig:LeftLeg", "mixamorig:LeftUpLeg", {0.09, 0.52, 0}},
    {"mixamorig:LeftFoot", "mixamorig:LeftLeg", {0.09, 0.1, 0}}, {"mixamorig:LeftToeBase", "mixamorig:LeftFoot", {0.09, 0.02, 0.12}},
}

// Left half of MPFB's game_engine rig as it rests on the default body: arms
// 48 degrees below level, elbows bent, legs apart.
@(private="file")
MAKEHUMAN_HALF := [?]Joint{
    {"Root", "", {0, 0, 0}}, {"pelvis", "Root", {0, 0.87, 0.01}}, {"spine_01", "pelvis", {0, 0.95, -0.03}},
    {"spine_02", "spine_01", {0, 1.02, -0.01}}, {"spine_03", "spine_02", {0, 1.1, -0.01}},
    {"neck_01", "spine_03", {0, 1.41, 0}}, {"head", "neck_01", {0, 1.52, 0.04}},
    {"clavicle_l", "spine_03", {0.02, 1.34, 0.02}}, {"upperarm_l", "clavicle_l", {0.17, 1.32, 0.02}},
    {"lowerarm_l", "upperarm_l", {0.33, 1.14, 0.02}}, {"hand_l", "lowerarm_l", {0.45, 1.02, 0.18}},
    {"middle_01_l", "hand_l", {0.497, 0.964, 0.26}}, {"middle_02_l", "middle_01_l", {0.505, 0.938, 0.28}},
    {"middle_03_l", "middle_02_l", {0.507, 0.916, 0.297}},
    {"index_01_l", "hand_l", {0.481, 0.975, 0.278}}, {"pinky_01_l", "hand_l", {0.506, 0.948, 0.223}},
    {"thigh_l", "pelvis", {0.1, 0.87, 0}}, {"calf_l", "thigh_l", {0.14, 0.48, 0.04}},
    {"foot_l", "calf_l", {0.18, 0.07, 0.02}}, {"ball_l", "foot_l", {0.19, 0.01, 0.14}},
}

// Add a one-key rotation: the bone turned from its rest about a world axis.
@(private="file")
turn_bone :: proc(clip: ^engine.R3D_Anim_Clip, s: ^engine.R3D_Skeleton, bone: string, axis: [3]f32, degrees: f32) {
    n := len(s.names)
    rot := make([][4]f32, n, context.temp_allocator)
    pos := make([][3]f32, n, context.temp_allocator)
    engine.r3d_skeleton_rest_globals(s, rot, pos)
    i := engine.r3d_skeleton_find(s, bone)
    p := rot[s.parents[i]]
    w := engine.r3d_quat_axis_angle(axis, math.to_radians(degrees))
    q := engine.r3d_quat_mul(engine.r3d_quat_mul(engine.r3d_quat_conj(p), engine.r3d_quat_mul(w, p)), s.rest[i].r)
    tr := engine.R3D_Anim_Track{node = i, path = .Rotation, interp = .Linear}
    tr.times = make([]f32, 1)
    tr.values = make([]f32, 4)
    tr.values[0], tr.values[1], tr.values[2], tr.values[3] = q.x, q.y, q.z, q.w
    append(&clip.tracks, tr)
}

// Every bone of the MakeHuman table is a bone of MPFB's rig, once, and the
// table is picked by the skeleton's names.
@(test)
test_retarget_makehuman_table :: proc(t: ^testing.T) {
    testing.expect_value(t, len(engine.R3D_RETARGET_MIXAMO_MAKEHUMAN), 52)
    for a, i in engine.R3D_RETARGET_MIXAMO_MAKEHUMAN {
        for b in engine.R3D_RETARGET_MIXAMO_MAKEHUMAN[i + 1:] { testing.expectf(t, a.src != b.src && a.dst != b.dst, "%v twice", a) }
    }
    paired :: proc(name: string) -> bool {
        for p in engine.R3D_RETARGET_MIXAMO_MAKEHUMAN { if p.src == name { return true } }
        return false
    }
    for a in engine.R3D_RETARGET_MIXAMO_AIM { testing.expectf(t, paired(a.bone) && (a.toward == "" || paired(a.toward)), "aim %v", a) }
    mh := rig(MAKEHUMAN_HALF[:])
    defer free_skel(&mh)
    testing.expect_value(t, raw_data(engine.r3d_retarget_mixamo_pairs(&mh)), raw_data(engine.R3D_RETARGET_MIXAMO_MAKEHUMAN[:]))
    king := make_skel({"Hips", "Abdomen", "UpperArm.L"}, {-1, 0, 1}, {engine.R3D_TRS_IDENTITY, engine.R3D_TRS_IDENTITY, engine.R3D_TRS_IDENTITY})
    defer free_skel(&king)
    testing.expect_value(t, raw_data(engine.r3d_retarget_mixamo_pairs(&king)), raw_data(engine.R3D_RETARGET_MIXAMO_QUATERNIUS[:]))
}

// A T-pose clip on a body that rests with lowered arms: every limb points
// where the source's does, moved by the clip or not.
@(test)
test_retarget_makehuman_pose :: proc(t: ^testing.T) {
    src, dst := rig(MIXAMO_HALF[:]), rig(MAKEHUMAN_HALF[:])
    defer free_skel(&src)
    defer free_skel(&dst)
    clip: engine.R3D_Anim_Clip
    clip.name = strings.clone("stand")
    clip.duration = 1
    defer engine.r3d_anim_clip_destroy(&clip)
    turn_bone(&clip, &src, "mixamorig:LeftArm", {0, 0, 1}, -80) // arm to the side; the forearm has no track
    turn_bone(&clip, &src, "mixamorig:LeftUpLeg", {1, 0, 0}, -30) // knee forward
    turn_bone(&clip, &src, "mixamorig:LeftLeg", {1, 0, 0}, 40)

    LIMBS := [?][4]string{
        {"mixamorig:LeftArm", "mixamorig:LeftForeArm", "upperarm_l", "lowerarm_l"},
        {"mixamorig:LeftForeArm", "mixamorig:LeftHand", "lowerarm_l", "hand_l"},
        {"mixamorig:LeftHand", "mixamorig:LeftHandMiddle1", "hand_l", "middle_01_l"},
        {"mixamorig:LeftHandMiddle1", "mixamorig:LeftHandMiddle2", "middle_01_l", "middle_02_l"},
        {"mixamorig:LeftUpLeg", "mixamorig:LeftLeg", "thigh_l", "calf_l"},
        {"mixamorig:LeftLeg", "mixamorig:LeftFoot", "calf_l", "foot_l"},
    }
    ps := make([]engine.R3D_Trs, len(src.names), context.temp_allocator)
    pd := make([]engine.R3D_Trs, len(dst.names), context.temp_allocator)
    engine.r3d_anim_clip_sample(&src, &clip, 0, true, ps)
    out := engine.r3d_retarget_clip(&src, &clip, &dst, engine.R3D_RETARGET_MIXAMO_MAKEHUMAN[:], aim = engine.R3D_RETARGET_MIXAMO_AIM[:])
    defer engine.r3d_anim_clip_destroy(&out)
    engine.r3d_anim_clip_sample(&dst, &out, 0, true, pd)
    for l in LIMBS {
        off := degrees_between(points(&src, ps, l[0], l[1]), points(&dst, pd, l[2], l[3]))
        testing.expectf(t, off < 0.5, "%s points %.1f degrees off the source", l[2], off)
    }
    // the palm keeps facing the thigh: the hand did not roll on the way
    palm_s := linalg.cross(points(&src, ps, "mixamorig:LeftHand", "mixamorig:LeftHandMiddle1"), points(&src, ps, "mixamorig:LeftHandPinky1", "mixamorig:LeftHandIndex1"))
    palm_d := linalg.cross(points(&dst, pd, "hand_l", "middle_01_l"), points(&dst, pd, "pinky_01_l", "index_01_l"))
    roll := degrees_between(linalg.normalize(palm_s), linalg.normalize(palm_d))
    testing.expectf(t, roll < 5, "palm rolled %.1f degrees", roll)

    // without the aim the arm goes down twice: why it is there
    raw := engine.r3d_retarget_clip(&src, &clip, &dst, engine.R3D_RETARGET_MIXAMO_MAKEHUMAN[:])
    defer engine.r3d_anim_clip_destroy(&raw)
    engine.r3d_anim_clip_sample(&dst, &raw, 0, true, pd)
    off := degrees_between(points(&src, ps, LIMBS[0][0], LIMBS[0][1]), points(&dst, pd, LIMBS[0][2], LIMBS[0][3]))
    testing.expectf(t, off > 40, "expected the arm 48 degrees too low, got %.1f", off)
}

// Both feet flat at rest stay flat: the foot keeps its own rest direction.
@(test)
test_retarget_makehuman_feet :: proc(t: ^testing.T) {
    src, dst := rig(MIXAMO_HALF[:]), rig(MAKEHUMAN_HALF[:])
    defer free_skel(&src)
    defer free_skel(&dst)
    clip: engine.R3D_Anim_Clip
    clip.name = strings.clone("still")
    clip.duration = 1
    defer engine.r3d_anim_clip_destroy(&clip)
    turn_bone(&clip, &src, "mixamorig:LeftFoot", {1, 0, 0}, 0)
    out := engine.r3d_retarget_clip(&src, &clip, &dst, engine.R3D_RETARGET_MIXAMO_MAKEHUMAN[:], aim = engine.R3D_RETARGET_MIXAMO_AIM[:])
    defer engine.r3d_anim_clip_destroy(&out)
    pd := make([]engine.R3D_Trs, len(dst.names), context.temp_allocator)
    engine.r3d_anim_clip_sample(&dst, &out, 0, true, pd)
    off := degrees_between(points(&dst, dst.rest[:], "foot_l", "ball_l"), points(&dst, pd, "foot_l", "ball_l"))
    testing.expectf(t, off < 0.5, "foot turned %.1f degrees", off)
}

// Where a named bone is in a pose, model space.
@(private="file")
bone_at :: proc(s: ^engine.R3D_Skeleton, pose: []engine.R3D_Trs, name: string) -> [3]f32 {
    g := make([]linalg.Matrix4f32, len(s.names), context.temp_allocator)
    engine.r3d_pose_global(s, pose, g)
    return g[engine.r3d_skeleton_find(s, name)][3].xyz
}

// The King under Mixamo's bone names, as a source of clips.
@(private="file")
king_as_mixamo :: proc(king: ^engine.R3D_Skeleton) -> (src: engine.R3D_Skeleton) {
    for n, i in king.names {
        name := strings.concatenate({"king:", n}, context.temp_allocator)
        for p in engine.R3D_RETARGET_MIXAMO_QUATERNIUS { if p.dst == n { name = strings.concatenate({"mixamorig:", p.src}, context.temp_allocator) } }
        append(&src.names, name)
        append(&src.parents, king.parents[i])
        append(&src.rest, king.rest[i])
    }
    return
}

// The King's clips on a normal skeleton: his legs hang from Body, his feet from
// Root, and his file rests in a frame of Idle, not in the pose he was made in.
// Hips, chest, limbs and feet must still point where his do.
@(test)
test_retarget_king_to_makehuman :: proc(t: ^testing.T) {
    path := "examples/templar3d/assets/quaternius_king.glb"
    if !os.exists(path) { return }
    model, ok := engine.r3d_model_load(path)
    if !testing.expect(t, ok) { return }
    defer engine.r3d_model_destroy(&model)
    src := king_as_mixamo(&model.skeleton)
    defer free_skel(&src)
    dst := rig(MAKEHUMAN_HALF[:])
    defer free_skel(&dst)
    ref := engine.r3d_model_bind_pose(&model)
    defer delete(ref)
    LIMBS := [?][4]string{
        {"mixamorig:LeftArm", "mixamorig:LeftForeArm", "upperarm_l", "lowerarm_l"},
        {"mixamorig:LeftForeArm", "mixamorig:LeftHand", "lowerarm_l", "hand_l"},
        {"mixamorig:LeftUpLeg", "mixamorig:LeftLeg", "thigh_l", "calf_l"},
        {"mixamorig:LeftLeg", "mixamorig:LeftFoot", "calf_l", "foot_l"},
    }
    n := len(src.names)
    ps, pd := make([]engine.R3D_Trs, n, context.temp_allocator), make([]engine.R3D_Trs, len(dst.names), context.temp_allocator)
    gs, gr := make([]linalg.Matrix4f32, n, context.temp_allocator), make([]linalg.Matrix4f32, n, context.temp_allocator)
    gd, ge := make([]linalg.Matrix4f32, len(dst.names), context.temp_allocator), make([]linalg.Matrix4f32, len(dst.names), context.temp_allocator)
    engine.r3d_pose_global(&src, ref, gr)
    engine.r3d_pose_global(&dst, dst.rest[:], ge)
    for name in ([?]string{"Idle", "Walk", "Run"}) {
        ci := engine.r3d_anim_find_clip(model.clips[:], name)
        if !testing.expectf(t, ci >= 0, "no clip %s", name) { continue }
        out := engine.r3d_retarget_clip(&src, &model.clips[ci], &dst, engine.R3D_RETARGET_MIXAMO_MAKEHUMAN[:], aim = engine.R3D_RETARGET_MIXAMO_AIM[:], src_ref = ref)
        defer engine.r3d_anim_clip_destroy(&out)
        for k in 0 ..< 8 {
            tt := f32(k) / 8 * model.clips[ci].duration
            engine.r3d_anim_clip_sample(&src, &model.clips[ci], tt, true, ps)
            engine.r3d_anim_clip_sample(&dst, &out, tt, true, pd)
            for l in LIMBS {
                off := degrees_between(points(&src, ps, l[0], l[1]), points(&dst, pd, l[2], l[3]))
                testing.expectf(t, off < 1.5, "%s %d: %s points %.1f degrees off the King's", name, k, l[2], off)
            }
            // how far each has turned from the pose it was made in
            engine.r3d_pose_global(&src, ps, gs)
            engine.r3d_pose_global(&dst, pd, gd)
            for b in ([?][2]string{{"mixamorig:Hips", "pelvis"}, {"mixamorig:Spine2", "spine_03"}, {"mixamorig:LeftFoot", "foot_l"}}) {
                i, j := engine.r3d_skeleton_find(&src, b[0]), engine.r3d_skeleton_find(&dst, b[1])
                a := turned(gs[i], gr[i])
                c := turned(gd[j], ge[j])
                testing.expectf(t, abs(engine.r3d_quat_dot(a, c)) > 0.9998, "%s %d: %s turned %v, the King %v", name, k, b[1], c, a)
            }
        }
    }
}

@(private="file")
turned :: proc(now, rest: linalg.Matrix4f32) -> engine.R3D_Quat {
    r :: proc(m: linalg.Matrix4f32) -> linalg.Matrix3f32 {
        o: linalg.Matrix3f32
        for c in 0 ..< 3 { o[c] = linalg.normalize(m[c].xyz) }
        return o
    }
    q := linalg.quaternion_from_matrix3_f32(r(now) * linalg.transpose(r(rest)))
    return {q.x, q.y, q.z, q.w}
}

// A normal skeleton's clip on the King: his feet hang from Root, so they need
// moving with the shins; the ankle stays a shin's length from the knee.
@(test)
test_retarget_mixamo_to_king_feet :: proc(t: ^testing.T) {
    path := "examples/templar3d/assets/quaternius_king.glb"
    if !os.exists(path) { return }
    model, ok := engine.r3d_model_load(path)
    if !testing.expect(t, ok) { return }
    defer engine.r3d_model_destroy(&model)
    src := rig(MIXAMO_HALF[:])
    defer free_skel(&src)
    ref := engine.r3d_model_bind_pose(&model)
    defer delete(ref)
    clip: engine.R3D_Anim_Clip
    clip.name = strings.clone("kick")
    clip.duration = 1
    defer engine.r3d_anim_clip_destroy(&clip)
    turn_bone(&clip, &src, "mixamorig:LeftUpLeg", {1, 0, 0}, -60)
    turn_bone(&clip, &src, "mixamorig:LeftLeg", {1, 0, 0}, 30)
    out := engine.r3d_retarget_clip(&src, &clip, &model.skeleton, engine.R3D_RETARGET_MIXAMO_QUATERNIUS[:], aim = engine.R3D_RETARGET_MIXAMO_AIM[:], dst_ref = ref)
    defer engine.r3d_anim_clip_destroy(&out)
    ps, pd := make([]engine.R3D_Trs, len(src.names), context.temp_allocator), make([]engine.R3D_Trs, len(model.skeleton.names), context.temp_allocator)
    engine.r3d_anim_clip_sample(&src, &clip, 0, true, ps)
    engine.r3d_anim_clip_sample(&model.skeleton, &out, 0, true, pd)
    shin := linalg.length(bone_at(&model.skeleton, ref, "Foot.L") - bone_at(&model.skeleton, ref, "LowerLeg.L"))
    now := linalg.length(bone_at(&model.skeleton, pd, "Foot.L") - bone_at(&model.skeleton, pd, "LowerLeg.L"))
    testing.expectf(t, abs(now - shin) < 0.002, "the ankle is %.3f m from the knee, %.3f at rest", now, shin)
    off := degrees_between(points(&src, ps, "mixamorig:LeftLeg", "mixamorig:LeftFoot"), points(&model.skeleton, pd, "LowerLeg.L", "Foot.L"))
    testing.expectf(t, off < 1, "the shin points %.1f degrees off the source", off)
}

// Two copies of one rig, paired by name: the clip comes out as it went in, the
// bob of the hips and the steps of the feet included.
@(test)
test_retarget_same_rig :: proc(t: ^testing.T) {
    path := "examples/templar3d/assets/quaternius_king.glb"
    if !os.exists(path) { return }
    model, ok := engine.r3d_model_load(path)
    if !testing.expect(t, ok) { return }
    defer engine.r3d_model_destroy(&model)
    ci := engine.r3d_anim_find_clip(model.clips[:], "Run")
    if !testing.expect(t, ci >= 0) { return }
    out := engine.r3d_retarget_clip(&model.skeleton, &model.clips[ci], &model.skeleton)
    defer engine.r3d_anim_clip_destroy(&out)
    a := make([]engine.R3D_Trs, len(model.skeleton.names), context.temp_allocator)
    b := make([]engine.R3D_Trs, len(model.skeleton.names), context.temp_allocator)
    for k in 0 ..< 8 {
        tt := f32(k) / 8 * model.clips[ci].duration
        engine.r3d_anim_clip_sample(&model.skeleton, &model.clips[ci], tt, true, a)
        engine.r3d_anim_clip_sample(&model.skeleton, &out, tt, true, b)
        for name in ([?]string{"Body", "Head", "Foot.L", "Foot.R", "LowerArm.L"}) {
            off := linalg.length(bone_at(&model.skeleton, a, name) - bone_at(&model.skeleton, b, name))
            testing.expectf(t, off < 0.002, "%s is %.3f m off at %.2f s", name, off, tt)
        }
    }
}
