package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:testing"
import engine "../src/core"

// The mannequin: three LODs (two skinned, one rigid), one skin, five clips;
// the bake has a row per joint per frame and its rows match a pose sampled
// the usual way (r3d_anim_clip_sample + r3d_skin_matrices).
@(test)
test_inst_mannequin_bake :: proc(t: ^testing.T) {
    m: engine.R3D_Model
    engine.r3d_mannequin_build(&m)
    defer engine.r3d_model_destroy(&m)
    testing.expect_value(t, len(m.skins), 1)
    testing.expect_value(t, len(m.clips), len(engine.R3D_Mannequin_Clip))
    testing.expect(t, engine.r3d_model_lod_tris_exact(&m, 0) > engine.r3d_model_lod_tris_exact(&m, 1))
    testing.expect_value(t, engine.r3d_model_lod_tris_exact(&m, 2), 12)
    b: engine.R3D_Anim_Bake
    engine.r3d_anim_bake(&b, &m, 30)
    defer engine.r3d_anim_bake_destroy(&b)
    testing.expect_value(t, b.joints, len(engine.R3D_Mannequin_Joint))
    testing.expect_value(t, len(b.rows), engine.r3d_anim_bake_frames(&b) * b.joints)
    // walk at 0.5 s is frame 15 exactly
    clip := int(engine.R3D_Mannequin_Clip.Walk)
    row := engine.r3d_anim_bake_row(&b, clip, 0.5)
    pose: engine.R3D_Model_Pose
    engine.r3d_model_pose_init(&pose, &m)
    defer engine.r3d_model_pose_destroy(&pose)
    engine.r3d_anim_clip_sample(&m.skeleton, &m.clips[clip], 0.5, true, pose.local[:])
    engine.r3d_model_pose_finish(&pose, &m)
    worst: f32
    for j in 0 ..< b.joints {
        a, e := b.rows[row + j], pose.joints[0][j]
        for c in 0 ..< 4 { for r in 0 ..< 4 { worst = max(worst, abs(a[r, c] - e[r, c])) } }
    }
    testing.expect(t, worst < 1e-4, "baked rows differ from the sampled pose")
    // the walk swings the legs: the left leg's matrix at frame 0 is not the bind pose
    l0 := b.rows[engine.r3d_anim_bake_row(&b, clip, 0) + int(engine.R3D_Mannequin_Joint.Leg_L)]
    testing.expect(t, abs(l0[1, 2]) > 0.1, "walk does not move the leg")
}

// Frame picking: loops wrap, one-shot clips hold the last frame, pose LOD
// steps snap down to multiples of the step.
@(test)
test_inst_bake_frames :: proc(t: ^testing.T) {
    m: engine.R3D_Model
    engine.r3d_mannequin_build(&m)
    defer engine.r3d_model_destroy(&m)
    b: engine.R3D_Anim_Bake
    engine.r3d_anim_bake(&b, &m, 30)
    defer engine.r3d_anim_bake_destroy(&b)
    walk := int(engine.R3D_Mannequin_Clip.Walk) // 1 s: 31 frames, loop period 30
    first := b.clip_first[walk]
    testing.expect_value(t, engine.r3d_anim_bake_frame(&b, walk, 0), first)
    testing.expect_value(t, engine.r3d_anim_bake_frame(&b, walk, 1.0), first) // wraps
    testing.expect_value(t, engine.r3d_anim_bake_frame(&b, walk, 2.5), first + 15)
    testing.expect_value(t, engine.r3d_anim_bake_frame(&b, walk, -0.5), first + 15)
    testing.expect_value(t, engine.r3d_anim_bake_frame(&b, walk, 0.5, true, 4), first + 12)
    testing.expect_value(t, engine.r3d_anim_bake_frame(&b, walk, 0.5, true, 2), first + 14)
    die := int(engine.R3D_Mannequin_Clip.Die)
    last := b.clip_first[die] + b.clip_count[die] - 1
    testing.expect_value(t, engine.r3d_anim_bake_frame(&b, die, 50, false), last)
    testing.expect_value(t, engine.r3d_anim_bake_frame(&b, die, 0, false), b.clip_first[die])
}

@(private = "file")
scale_scene :: proc(s: ^engine.Inst_Set, m: ^engine.R3D_Model, b: ^engine.R3D_Anim_Bake, n: int) -> (unit, hut: int) {
    engine.inst_set_init(s)
    unit = engine.inst_kind_from_model(s, "unit", m, b)
    hut = engine.inst_kind_add(s, {name = "hut", radius = 2, mesh_lod = {0, 0, 0, 0}, tris = {200, 200, 200, 200}, prims = {3, 3, 3, 3}})
    side := int(math.sqrt(f32(n)))
    for i in 0 ..< n {
        x, z := f32(i % side) * 2 - f32(side), f32(i / side) * 2
        xf := linalg.matrix4_translate_f32({x, 0, -z}) * linalg.matrix4_rotate_f32(f32(i) * 0.1, {0, 1, 0})
        engine.inst_set_add(s, i % 10 == 0 ? hut : unit, xf, {1, f32(i % 3) / 2, 0.5, 1}, i % 5, f32(i) * 0.013)
    }
    return
}

// Culling, LOD bins and batches on a scripted scene: every item is counted
// once, batches are contiguous per (kind, LOD), draw calls and triangles add
// up, the LOD picked matches the distance by brute force, and a parallel
// build gives the same streams as a serial one.
@(test)
test_inst_set_batching_and_cull :: proc(t: ^testing.T) {
    m: engine.R3D_Model
    engine.r3d_mannequin_build(&m)
    defer engine.r3d_model_destroy(&m)
    b: engine.R3D_Anim_Bake
    engine.r3d_anim_bake(&b, &m, 30)
    defer engine.r3d_anim_bake_destroy(&b)
    s, p: engine.Inst_Set
    defer engine.inst_set_destroy(&s)
    defer engine.inst_set_destroy(&p)
    unit, hut := scale_scene(&s, &m, &b, 6400)
    scale_scene(&p, &m, &b, 6400)
    cam := engine.R3D_Camera{position = {0, 10, 12}, pitch = -0.35, fov_y = 1.0, near_z = 0.1, far_z = 1000}
    vp := engine.r3d_camera_view_proj(&cam, 16.0 / 9, false)
    fr := engine.r3d_frustum_from_matrix(vp)
    eye: [3]f32 = cam.position
    engine.inst_set_build(&s, eye, &fr, nil)
    js: engine.Job_System
    engine.jobs_init(&js, 4)
    defer engine.jobs_destroy(&js)
    engine.inst_set_build(&p, eye, &fr, &js)
    st := s.stats
    testing.expect_value(t, st.submitted, 6400)
    testing.expect_value(t, st.visible + st.culled_frustum + st.culled_distance, st.submitted)
    testing.expect(t, st.culled_frustum > 0 && st.visible > 0, "the view should cut the field")
    calls, tris, sum := 0, 0, 0
    for bt in s.batches {
        k := &s.kinds[bt.kind]
        calls += k.prims[bt.lod]
        tris += bt.count * k.tris[bt.lod]
        testing.expect_value(t, bt.first, sum)
        sum += bt.count
    }
    testing.expect_value(t, sum, st.visible)
    testing.expect_value(t, calls, st.draw_calls)
    testing.expect_value(t, tris, st.triangles)
    testing.expect(t, st.by_lod[0] > 0 && st.by_lod[1] > 0, "expected near and mid units")
    // LOD by brute force
    bad := 0
    lod_counts: [engine.INST_LODS]int
    for it in s.items {
        k := &s.kinds[it.kind]
        c, _, vis := engine.r3d_cull_instance(it.xform, k.center, k.radius, &fr)
        if !vis { continue }
        d := linalg.length(c - eye)
        for l in 0 ..< engine.INST_LODS { if d <= s.lod.dist[l] { lod_counts[l] += 1; break } }
    }
    testing.expect_value(t, lod_counts, st.by_lod)
    // serial == parallel
    testing.expect_value(t, len(p.mats), len(s.mats))
    for i in 0 ..< min(len(s.mats), len(p.mats)) { if s.mats[i] != p.mats[i] || s.ext[i] != p.ext[i] { bad += 1 } }
    testing.expect_value(t, bad, 0)
    // skinned rows only for the unit kind, and inside the palette
    for bt in s.batches {
        for i in bt.first ..< bt.first + bt.count {
            row := int(s.ext[i].anim.x)
            if bt.kind == hut && row != 0 { bad += 1 }
            if bt.kind == unit && s.kinds[unit].skinned[bt.lod] && (row < 0 || row + b.joints > len(b.rows)) { bad += 1 }
        }
    }
    testing.expect_value(t, bad, 0)
    // the quality knob: a smaller LOD scale moves units to cheaper LODs
    full := st.triangles
    s.lod_scale = 0.5
    engine.inst_set_build(&s, eye, &fr, nil)
    testing.expect(t, s.stats.triangles < full, "lod_scale 0.5 should draw fewer triangles")
    testing.expect(t, s.stats.by_lod[0] < st.by_lod[0])
    // pose_scale coarsens the pose steps: every row on a multiple of the step
    s.lod_scale = 1
    s.pose_scale = 2
    engine.inst_set_build(&s, eye, &fr, nil)
    for bt in s.batches {
        if bt.kind != unit || bt.lod != 0 { continue }
        for i in bt.first ..< bt.first + bt.count {
            f := int(s.ext[i].anim.x) / b.joints
            clip := -1
            for c in 0 ..< len(b.clip_first) { if f >= b.clip_first[c] && f < b.clip_first[c] + b.clip_count[c] { clip = c } }
            if clip < 0 || (f - b.clip_first[clip]) % 2 != 0 { bad += 1 }
        }
    }
    testing.expect_value(t, bad, 0)
    // no frustum: everything inside the far distance is kept
    engine.inst_set_build(&s, eye, nil, nil)
    testing.expect_value(t, s.stats.culled_frustum, 0)
}
