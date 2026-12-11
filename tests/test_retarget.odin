package voidengine_test

import "core:math"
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
        name := n
        for p in engine.R3D_RETARGET_MIXAMO_QUATERNIUS { if p.dst == n { name = strings.concatenate({"mixamorig:", p.src}, context.temp_allocator); mapped += 1 } }
        append(&src.names, name)
        append(&src.parents, model.skeleton.parents[i])
        append(&src.rest, model.skeleton.rest[i])
    }
    testing.expectf(t, mapped == len(engine.R3D_RETARGET_MIXAMO_QUATERNIUS), "%d of %d table bones on the King", mapped, len(engine.R3D_RETARGET_MIXAMO_QUATERNIUS))

    out := engine.r3d_retarget_clip(&src, &model.clips[walk], &model.skeleton, engine.R3D_RETARGET_MIXAMO_QUATERNIUS[:])
    defer engine.r3d_anim_clip_destroy(&out)
    n := len(model.skeleton.names)
    a := make([]engine.R3D_Trs, n, context.temp_allocator)
    b := make([]engine.R3D_Trs, n, context.temp_allocator)
    worst := f32(0)
    for k in 0 ..< 8 {
        tt := f32(k) / 8 * model.clips[walk].duration
        engine.r3d_anim_clip_sample(&model.skeleton, &model.clips[walk], tt, true, a)
        engine.r3d_anim_clip_sample(&model.skeleton, &out, tt, true, b)
        for p in engine.R3D_RETARGET_MIXAMO_QUATERNIUS {
            i := engine.r3d_skeleton_find(&model.skeleton, p.dst)
            if i < 0 { continue }
            worst = max(worst, 1 - abs(engine.r3d_quat_dot(a[i].r, b[i].r)))
        }
    }
    testing.expectf(t, worst < 1e-4, "worst rotation mismatch %v", worst)
}
