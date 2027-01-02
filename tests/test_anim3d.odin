package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

Anim3d_Fixture :: struct {
    skeleton: engine.R3D_Skeleton,
    clips: [4]engine.R3D_Anim_Clip,
}

@(private="file")
anim3d_near :: proc(a, b: f32, eps: f32 = 1e-4) -> bool {
    return math.abs(a - b) <= eps
}

@(private="file")
anim3d_near3 :: proc(a, b: [3]f32, eps: f32 = 1e-4) -> bool {
    return anim3d_near(a.x, b.x, eps) && anim3d_near(a.y, b.y, eps) && anim3d_near(a.z, b.z, eps)
}

@(private="file")
anim3d_quat_near :: proc(a, b: engine.R3D_Quat, eps: f32 = 1e-4) -> bool {
    return math.abs(math.abs(engine.r3d_quat_dot(a, b)) - 1) <= eps
}

@(private="file")
anim3d_track :: proc(c: ^engine.R3D_Anim_Clip, node: int, path: engine.R3D_Anim_Path, times, values: []f32) {
    tr := engine.R3D_Anim_Track{
        node = node,
        path = path,
        interp = .Linear,
        times = make([]f32, len(times)),
        values = make([]f32, len(values)),
    }
    copy(tr.times, times)
    copy(tr.values, values)
    append(&c.tracks, tr)
}

@(private="file")
anim3d_make_fixture :: proc() -> (f: Anim3d_Fixture) {
    append(&f.skeleton.names, "root", "arm")
    append(&f.skeleton.parents, -1, 0)
    append(&f.skeleton.rest,
        engine.R3D_TRS_IDENTITY,
        engine.R3D_Trs{t = {0, 1, 0}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}})
    f.clips[0].name = "idle"
    f.clips[0].duration = 1
    anim3d_track(&f.clips[0], 1, .Translation, []f32{0, 1}, []f32{0, 0, 0, 0, 0, 0})
    f.clips[1].name = "walk"
    f.clips[1].duration = 1
    anim3d_track(&f.clips[1], 0, .Translation, []f32{0, 1}, []f32{0, 0, 0, 2, 0, 0})
    anim3d_track(&f.clips[1], 1, .Translation, []f32{0, 1}, []f32{2, 0, 0, 2, 0, 0})
    f.clips[2].name = "run"
    f.clips[2].duration = 2
    anim3d_track(&f.clips[2], 0, .Translation, []f32{0, 2}, []f32{0, 0, 0, 12, 0, 0})
    anim3d_track(&f.clips[2], 1, .Translation, []f32{0, 2}, []f32{4, 0, 0, 4, 0, 0})
    f.clips[3].name = "turn"
    f.clips[3].duration = 1
    q := engine.r3d_quat_axis_angle({0, 1, 0}, math.PI / 2)
    anim3d_track(&f.clips[3], 0, .Translation, []f32{0, 1}, []f32{0, 0, 0, 2, 0, 1})
    anim3d_track(&f.clips[3], 0, .Rotation, []f32{0, 1}, []f32{0, 0, 0, 1, q.x, q.y, q.z, q.w})
    anim3d_track(&f.clips[3], 1, .Translation, []f32{0, 1}, []f32{8, 0, 0, 8, 0, 0})
    return
}

@(private="file")
anim3d_destroy_fixture :: proc(f: ^Anim3d_Fixture) {
    delete(f.skeleton.names)
    delete(f.skeleton.parents)
    delete(f.skeleton.rest)
    for &c in f.clips {
        for &tr in c.tracks {
            delete(tr.times)
            delete(tr.values)
        }
        delete(c.tracks)
    }
}

@(test)
test_anim3d_blend_weights_rates_and_shared_phase :: proc(t: ^testing.T) {
    f := anim3d_make_fixture()
    defer anim3d_destroy_fixture(&f)
    g: engine.R3D_Anim3d_Graph
    engine.r3d_anim3d_init(&g)
    defer engine.r3d_anim3d_destroy(&g)
    state := engine.r3d_anim3d_add_blend_state(&g, "move")
    engine.r3d_anim3d_add_blend_point(&g, state, {clip = 2, speed = 6, stride = 12})
    engine.r3d_anim3d_add_blend_point(&g, state, {clip = 1, speed = 2, stride = 2})
    testing.expect(t, g.states[state].points[0].clip == 1)
    r := engine.r3d_anim3d_blend1d(&g.states[state], f.clips[:], 4)
    testing.expect(t, r.lo == 0 && r.hi == 1)
    testing.expect(t, anim3d_near(r.weight, 0.5))
    testing.expect(t, anim3d_near(r.stride, 7))
    testing.expect(t, anim3d_near(r.rate, 4.0 / 7.0))
    walk := engine.r3d_anim3d_blend1d(&g.states[state], f.clips[:], 2)
    testing.expect(t, walk.lo == 0 && walk.hi == 0 && anim3d_near(walk.rate, 1))
    run := engine.r3d_anim3d_blend1d(&g.states[state], f.clips[:], 6)
    testing.expect(t, run.lo == 1 && run.hi == 1 && anim3d_near(run.rate, 0.5))
    testing.expect(t, anim3d_near(run.rate * f.clips[2].duration, 1))
    stopped := engine.r3d_anim3d_blend1d(&g.states[state], f.clips[:], 0)
    testing.expect(t, anim3d_near(stopped.rate, 0))
    engine.r3d_anim3d_set_state(&g, state)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.35, 4)
    testing.expect(t, anim3d_near(g.current.phase, 0.2))
    out: [2]engine.R3D_Trs
    engine.r3d_anim3d_evaluate(&g, &f.skeleton, f.clips[:], out[:])
    testing.expect(t, anim3d_near3(out[0].t, {1.4, 0, 0}))
    testing.expect(t, anim3d_near3(out[1].t, {3, 0, 0}))
}

@(test)
test_anim3d_transition_syncs_normalized_phase :: proc(t: ^testing.T) {
    f := anim3d_make_fixture()
    defer anim3d_destroy_fixture(&f)
    g: engine.R3D_Anim3d_Graph
    engine.r3d_anim3d_init(&g)
    defer engine.r3d_anim3d_destroy(&g)
    walk := engine.r3d_anim3d_add_clip_state(&g, "walk", 1)
    run := engine.r3d_anim3d_add_clip_state(&g, "run", 2)
    tr := engine.r3d_anim3d_add_transition(&g, "walk", "run", 0.2, true)
    engine.r3d_anim3d_add_condition(&g, tr, "go", .Equal, 1)
    engine.r3d_anim3d_set_state(&g, walk)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.25, 0)
    engine.r3d_anim3d_set_param(&g, "go", 1)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0, 0)
    testing.expect(t, g.current.state == run && g.previous.state == walk)
    testing.expect(t, anim3d_near(g.current.phase, 0.25))
    testing.expect(t, anim3d_near(g.previous.phase, 0.25))
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.1, 0)
    testing.expect(t, anim3d_near(engine.r3d_anim3d_fade_weight(&g), 0.5))
    testing.expect(t, anim3d_near(g.current.phase, 0.3))
    testing.expect(t, anim3d_near(g.previous.phase, 0.35))
    out: [2]engine.R3D_Trs
    engine.r3d_anim3d_evaluate(&g, &f.skeleton, f.clips[:], out[:])
    testing.expect(t, anim3d_near(out[0].t.x, 2.15))
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.1, 0)
    testing.expect(t, !g.fading && g.current.state == run)
    engine.r3d_anim3d_evaluate(&g, &f.skeleton, f.clips[:], out[:])
    testing.expect(t, anim3d_near(out[0].t.x, 4.2))
}

@(test)
test_anim3d_transition_conditions_and_timing :: proc(t: ^testing.T) {
    f := anim3d_make_fixture()
    defer anim3d_destroy_fixture(&f)
    g: engine.R3D_Anim3d_Graph
    engine.r3d_anim3d_init(&g)
    defer engine.r3d_anim3d_destroy(&g)
    idle := engine.r3d_anim3d_add_clip_state(&g, "idle", 0)
    walk := engine.r3d_anim3d_add_clip_state(&g, "walk", 1)
    tr := engine.r3d_anim3d_add_transition(&g, "idle", "walk", 0.2, false)
    engine.r3d_anim3d_add_condition(&g, tr, "speed", .Greater_Equal, 1)
    engine.r3d_anim3d_add_condition(&g, tr, "enabled", .Equal, 1)
    engine.r3d_anim3d_set_state(&g, idle)
    engine.r3d_anim3d_set_param(&g, "speed", 2)
    engine.r3d_anim3d_set_param(&g, "enabled", 0)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.1, 2)
    testing.expect(t, g.current.state == idle && !g.fading)
    engine.r3d_anim3d_set_param(&g, "enabled", 1)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0, 2)
    testing.expect(t, g.current.state == walk && g.fading)
    testing.expect(t, len(g.events) == 1 && g.events[0].kind == .Enter && g.events[0].name == "walk")
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.05, 2)
    testing.expect(t, anim3d_near(engine.r3d_anim3d_fade_weight(&g), 0.15625))
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.05, 2)
    testing.expect(t, anim3d_near(engine.r3d_anim3d_fade_weight(&g), 0.5))
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.1, 2)
    testing.expect(t, !g.fading && anim3d_near(engine.r3d_anim3d_fade_weight(&g), 1))
}

@(test)
test_anim3d_interrupted_transition_preserves_pose :: proc(t: ^testing.T) {
    f := anim3d_make_fixture()
    defer anim3d_destroy_fixture(&f)
    g: engine.R3D_Anim3d_Graph
    engine.r3d_anim3d_init(&g)
    defer engine.r3d_anim3d_destroy(&g)
    idle := engine.r3d_anim3d_add_clip_state(&g, "idle", 0)
    walk := engine.r3d_anim3d_add_clip_state(&g, "walk", 1)
    run := engine.r3d_anim3d_add_clip_state(&g, "run", 2)
    a := engine.r3d_anim3d_add_transition(&g, "idle", "walk", 1, false)
    engine.r3d_anim3d_add_condition(&g, a, "a", .Equal, 1)
    b := engine.r3d_anim3d_add_transition(&g, "walk", "run", 0.5, false)
    engine.r3d_anim3d_add_condition(&g, b, "b", .Equal, 1)
    engine.r3d_anim3d_set_state(&g, idle)
    engine.r3d_anim3d_set_param(&g, "a", 1)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.25, 0)
    before, after: [2]engine.R3D_Trs
    engine.r3d_anim3d_evaluate(&g, &f.skeleton, f.clips[:], before[:])
    testing.expect(t, anim3d_near(before[1].t.x, 0.3125))
    engine.r3d_anim3d_set_param(&g, "b", 1)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0, 0)
    testing.expect(t, g.current.state == run && g.fading && g.frozen)
    engine.r3d_anim3d_evaluate(&g, &f.skeleton, f.clips[:], after[:])
    testing.expect(t, anim3d_near3(before[0].t, after[0].t))
    testing.expect(t, anim3d_near3(before[1].t, after[1].t))
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.25, 0)
    testing.expect(t, anim3d_near(engine.r3d_anim3d_fade_weight(&g), 0.5))
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.25, 0)
    testing.expect(t, !g.fading && !g.frozen && g.current.state == run)
    engine.r3d_anim3d_evaluate(&g, &f.skeleton, f.clips[:], after[:])
    testing.expect(t, anim3d_near3(after[1].t, {4, 0, 0}))
}

@(test)
test_anim3d_loop_aware_root_motion_and_in_place :: proc(t: ^testing.T) {
    f := anim3d_make_fixture()
    defer anim3d_destroy_fixture(&f)
    g: engine.R3D_Anim3d_Graph
    engine.r3d_anim3d_init(&g)
    defer engine.r3d_anim3d_destroy(&g)
    extracted := engine.r3d_anim3d_add_clip_state(&g, "extracted", 3, true, .Extract)
    in_place := engine.r3d_anim3d_add_clip_state(&g, "in_place", 3, true, .In_Place)
    once := engine.r3d_anim3d_add_clip_state(&g, "once", 3, false, .Extract)
    engine.r3d_anim3d_set_state(&g, extracted)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 1.25, 0)
    testing.expect(t, anim3d_near3(g.root_delta.translation, {2.5, 0, 1.25}))
    testing.expect(t, anim3d_near(g.root_delta.yaw, 5 * math.PI / 8))
    out: [2]engine.R3D_Trs
    engine.r3d_anim3d_evaluate(&g, &f.skeleton, f.clips[:], out[:])
    testing.expect(t, anim3d_near3(out[0].t, f.skeleton.rest[0].t))
    testing.expect(t, anim3d_quat_near(out[0].r, f.skeleton.rest[0].r))
    testing.expect(t, anim3d_near3(out[1].t, {8, 0, 0}))
    engine.r3d_anim3d_set_state(&g, in_place)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 1.25, 0)
    testing.expect(t, anim3d_near3(g.root_delta.translation, {}))
    testing.expect(t, anim3d_near(g.root_delta.yaw, 0))
    engine.r3d_anim3d_evaluate(&g, &f.skeleton, f.clips[:], out[:])
    testing.expect(t, anim3d_near3(out[0].t, {0.5, 0, 0.25}))
    testing.expect(t, anim3d_quat_near(out[0].r, engine.r3d_quat_axis_angle({0, 1, 0}, math.PI / 8)))
    engine.r3d_anim3d_set_state(&g, once)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 2, 0)
    testing.expect(t, anim3d_near(g.current.phase, 1))
    testing.expect(t, anim3d_near3(g.root_delta.translation, {2, 0, 1}))
    testing.expect(t, anim3d_near(g.root_delta.yaw, math.PI / 2))
}

@(test)
test_anim3d_normalized_markers_and_enter_events :: proc(t: ^testing.T) {
    f := anim3d_make_fixture()
    defer anim3d_destroy_fixture(&f)
    g: engine.R3D_Anim3d_Graph
    engine.r3d_anim3d_init(&g)
    defer engine.r3d_anim3d_destroy(&g)
    walk := engine.r3d_anim3d_add_clip_state(&g, "walk", 1)
    once := engine.r3d_anim3d_add_clip_state(&g, "land", 3, false)
    engine.r3d_anim3d_add_marker(&g, walk, "step", 0.25)
    engine.r3d_anim3d_add_marker(&g, walk, "foot_plant", 0.75)
    engine.r3d_anim3d_add_marker(&g, walk, "loop", 0)
    engine.r3d_anim3d_add_marker(&g, once, "land", 0.9)
    engine.r3d_anim3d_set_state(&g, walk)
    testing.expect(t, len(g.events) == 1 && g.events[0].kind == .Enter && g.events[0].name == "walk")
    engine.r3d_anim3d_events_clear(&g)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.3, 0)
    testing.expect(t, len(g.events) == 1 && g.events[0].name == "step")
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.5, 0)
    testing.expect(t, len(g.events) == 1 && g.events[0].name == "foot_plant")
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.7, 0)
    testing.expect(t, len(g.events) == 2)
    testing.expect(t, g.events[0].name == "loop" && g.events[1].name == "step")
    engine.r3d_anim3d_set_state(&g, once)
    engine.r3d_anim3d_events_clear(&g)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 2, 0)
    testing.expect(t, len(g.events) == 1 && g.events[0].name == "land")
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 1, 0)
    testing.expect(t, len(g.events) == 0)
    engine.r3d_anim3d_set_state(&g, walk)
    engine.r3d_anim3d_events_clear(&g)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 2.2, 0)
    testing.expect(t, len(g.events) == 6)
    testing.expect(t, g.events[0].name == "step" && g.events[1].name == "foot_plant")
    testing.expect(t, g.events[2].name == "loop" && g.events[5].name == "loop")
}

@(test)
test_anim3d_loop_phase_root_motion_and_markers_stay_bounded :: proc(t: ^testing.T) {
    f := anim3d_make_fixture()
    defer anim3d_destroy_fixture(&f)
    g: engine.R3D_Anim3d_Graph
    engine.r3d_anim3d_init(&g)
    defer engine.r3d_anim3d_destroy(&g)
    state := engine.r3d_anim3d_add_clip_state(&g, "turn", 3, true, .Extract)
    g.states[state].rate = 60
    engine.r3d_anim3d_add_marker(&g, state, "step", 0.25)
    engine.r3d_anim3d_set_state(&g, state)
    bounded := true
    markers := 0
    root: [3]f32
    ticks :: 1_000_000
    for _ in 0 ..< ticks {
        engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 1.0 / 60.0, 0)
        bounded = bounded && g.current.phase >= 0 && g.current.phase < 1
        root += g.root_delta.translation
        for event in g.events {
            if event.kind == .Marker && event.name == "step" { markers += 1 }
        }
    }
    testing.expect(t, bounded)
    testing.expect_value(t, markers, ticks)
    testing.expect(t, anim3d_near3(root, {2 * ticks, 0, ticks}))
}

@(test)
test_anim3d_masked_override_layer :: proc(t: ^testing.T) {
    f := anim3d_make_fixture()
    defer anim3d_destroy_fixture(&f)
    g: engine.R3D_Anim3d_Graph
    engine.r3d_anim3d_init(&g)
    defer engine.r3d_anim3d_destroy(&g)
    idle := engine.r3d_anim3d_add_clip_state(&g, "idle", 0)
    engine.r3d_anim3d_set_state(&g, idle)
    layer := engine.r3d_anim3d_add_layer(&g, "aim", .Override, 2)
    q := engine.r3d_quat_axis_angle({0, 1, 0}, math.PI / 2)
    pose := []engine.R3D_Trs{
        {t = {10, 0, 0}, r = q, s = {3, 3, 3}},
        {t = {20, 0, 0}, r = q, s = {3, 3, 3}},
    }
    engine.r3d_anim3d_set_layer_pose(&g, layer, pose)
    g.layers[layer].weight = 0.5
    g.layers[layer].mask[0] = 1
    g.layers[layer].mask[1] = 0
    out: [2]engine.R3D_Trs
    engine.r3d_anim3d_evaluate(&g, &f.skeleton, f.clips[:], out[:])
    testing.expect(t, anim3d_near3(out[0].t, {5, 0, 0}))
    testing.expect(t, anim3d_near3(out[0].s, {2, 2, 2}))
    testing.expect(t, anim3d_quat_near(out[0].r, engine.r3d_quat_axis_angle({0, 1, 0}, math.PI / 4)))
    testing.expect(t, anim3d_near3(out[1].t, {0, 0, 0}))
    testing.expect(t, anim3d_quat_near(out[1].r, engine.R3D_QUAT_IDENTITY))
}

@(test)
test_anim3d_additive_layer_and_mask :: proc(t: ^testing.T) {
    f := anim3d_make_fixture()
    defer anim3d_destroy_fixture(&f)
    g: engine.R3D_Anim3d_Graph
    engine.r3d_anim3d_init(&g)
    defer engine.r3d_anim3d_destroy(&g)
    idle := engine.r3d_anim3d_add_clip_state(&g, "idle", 0)
    engine.r3d_anim3d_set_state(&g, idle)
    layer := engine.r3d_anim3d_add_layer(&g, "recoil", .Additive, 2)
    q := engine.r3d_quat_axis_angle({0, 1, 0}, math.PI / 2)
    pose := []engine.R3D_Trs{
        {t = {2, 0, 0}, r = q, s = {2, 2, 2}},
        {t = {20, 0, 0}, r = q, s = {2, 2, 2}},
    }
    engine.r3d_anim3d_set_layer_pose(&g, layer, pose)
    g.layers[layer].weight = 0.5
    g.layers[layer].mask[0] = 1
    g.layers[layer].mask[1] = 0
    out: [2]engine.R3D_Trs
    engine.r3d_anim3d_evaluate(&g, &f.skeleton, f.clips[:], out[:])
    testing.expect(t, anim3d_near3(out[0].t, {1, 0, 0}))
    testing.expect(t, anim3d_near3(out[0].s, {1.5, 1.5, 1.5}))
    testing.expect(t, anim3d_quat_near(out[0].r, engine.r3d_quat_axis_angle({0, 1, 0}, math.PI / 4)))
    testing.expect(t, anim3d_near3(out[1].t, {0, 0, 0}))
    base := []engine.R3D_Trs{{t = {1, 0, 0}, r = q, s = {3, 3, 3}}}
    reference := []engine.R3D_Trs{engine.R3D_TRS_IDENTITY}
    additive := []engine.R3D_Trs{{t = {2, 0, 0}, r = q, s = {2, 2, 2}}}
    direct: [1]engine.R3D_Trs
    engine.r3d_anim3d_additive_pose(base, reference, additive, []f32{1}, 0.5, direct[:])
    testing.expect(t, anim3d_near3(direct[0].t, {2, 0, 0}))
    testing.expect(t, anim3d_near3(direct[0].s, {4.5, 4.5, 4.5}))
    testing.expect(t, anim3d_quat_near(direct[0].r, engine.r3d_quat_axis_angle({0, 1, 0}, 3 * math.PI / 4)))
}

@(private="file")
anim3d_make_deterministic_graph :: proc(g: ^engine.R3D_Anim3d_Graph) {
    engine.r3d_anim3d_init(g)
    idle := engine.r3d_anim3d_add_clip_state(g, "idle", 0)
    move := engine.r3d_anim3d_add_blend_state(g, "move")
    land := engine.r3d_anim3d_add_clip_state(g, "land", 3, false)
    engine.r3d_anim3d_add_blend_point(g, move, {clip = 1, speed = 2, stride = 2})
    engine.r3d_anim3d_add_blend_point(g, move, {clip = 2, speed = 6, stride = 12})
    engine.r3d_anim3d_add_marker(g, move, "step", 0.25)
    engine.r3d_anim3d_add_marker(g, move, "plant", 0.75)
    a := engine.r3d_anim3d_add_transition(g, "idle", "move", 0.3, true)
    engine.r3d_anim3d_add_condition(g, a, "go", .Equal, 1)
    b := engine.r3d_anim3d_add_transition(g, "move", "land", 0.4, false)
    engine.r3d_anim3d_add_condition(g, b, "land", .Greater_Equal, 1)
    c := engine.r3d_anim3d_add_transition(g, "land", "idle", 0.5, false)
    engine.r3d_anim3d_add_condition(g, c, "recover", .Equal, 1)
    layer := engine.r3d_anim3d_add_layer(g, "posture", .Override, 2)
    pose := []engine.R3D_Trs{engine.R3D_TRS_IDENTITY, {t = {1, 2, 3}, r = engine.R3D_QUAT_IDENTITY, s = {1, 1, 1}}}
    engine.r3d_anim3d_set_layer_pose(g, layer, pose)
    g.layers[layer].weight = 0.25
    g.layers[layer].mask[0] = 0
    engine.r3d_anim3d_set_state(g, idle)
    engine.r3d_anim3d_events_clear(g)
}

@(test)
test_anim3d_determinism :: proc(t: ^testing.T) {
    f := anim3d_make_fixture()
    defer anim3d_destroy_fixture(&f)
    a, b: engine.R3D_Anim3d_Graph
    anim3d_make_deterministic_graph(&a)
    anim3d_make_deterministic_graph(&b)
    defer engine.r3d_anim3d_destroy(&a)
    defer engine.r3d_anim3d_destroy(&b)
    pa, pb: [2]engine.R3D_Trs
    for i in 0 ..< 90 {
        if i == 5 {
            engine.r3d_anim3d_set_param(&a, "go", 1)
            engine.r3d_anim3d_set_param(&b, "go", 1)
        }
        if i == 25 {
            engine.r3d_anim3d_set_param(&a, "land", 1)
            engine.r3d_anim3d_set_param(&b, "land", 1)
        }
        if i == 35 {
            engine.r3d_anim3d_set_param(&a, "recover", 1)
            engine.r3d_anim3d_set_param(&b, "recover", 1)
        }
        speed := f32(2 + i % 5)
        engine.r3d_anim3d_update(&a, &f.skeleton, f.clips[:], 1.0 / 60.0, speed)
        engine.r3d_anim3d_update(&b, &f.skeleton, f.clips[:], 1.0 / 60.0, speed)
        engine.r3d_anim3d_evaluate(&a, &f.skeleton, f.clips[:], pa[:])
        engine.r3d_anim3d_evaluate(&b, &f.skeleton, f.clips[:], pb[:])
        testing.expect(t, a.current.state == b.current.state)
        testing.expect(t, a.current.phase == b.current.phase)
        testing.expect(t, a.previous.phase == b.previous.phase)
        testing.expect(t, a.fading == b.fading && a.frozen == b.frozen)
        testing.expect(t, a.fade_time == b.fade_time)
        testing.expect(t, a.root_delta.translation == b.root_delta.translation)
        testing.expect(t, a.root_delta.yaw == b.root_delta.yaw)
        testing.expect(t, len(a.events) == len(b.events))
        for j in 0 ..< len(a.events) {
            testing.expect(t, a.events[j].kind == b.events[j].kind)
            testing.expect(t, a.events[j].state == b.events[j].state)
            testing.expect(t, a.events[j].name == b.events[j].name)
            testing.expect(t, a.events[j].phase == b.events[j].phase)
        }
        for j in 0 ..< 2 {
            testing.expect(t, pa[j].t == pb[j].t)
            testing.expect(t, pa[j].r == pb[j].r)
            testing.expect(t, pa[j].s == pb[j].s)
        }
    }
}

@(test)
test_anim3d_blend1d_phase_offset :: proc(t: ^testing.T) {
    f := anim3d_make_fixture()
    defer anim3d_destroy_fixture(&f)
    g: engine.R3D_Anim3d_Graph
    engine.r3d_anim3d_init(&g)
    defer engine.r3d_anim3d_destroy(&g)
    state := engine.r3d_anim3d_add_blend_state(&g, "move")
    engine.r3d_anim3d_add_blend_point(&g, state, {clip = 1, speed = 2, stride = 2})
    engine.r3d_anim3d_add_blend_point(&g, state, {clip = 2, speed = 6, stride = 12, phase_offset = 0.5})
    engine.r3d_anim3d_set_state(&g, state)
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.35, 4)
    testing.expect(t, anim3d_near(g.current.phase, 0.2))
    out: [2]engine.R3D_Trs
    engine.r3d_anim3d_evaluate(&g, &f.skeleton, f.clips[:], out[:])
    // walk at phase 0.2 (root x 0.4), run at 0.2 + 0.5 (root x 8.4), half each
    testing.expect(t, anim3d_near3(out[0].t, {4.4, 0, 0}))
    // the offset wraps: run alone at phase 0.7 + 0.5 = 0.2 of its cycle
    engine.r3d_anim3d_update(&g, &f.skeleton, f.clips[:], 0.5 / (6.0 / 12.0) * 1.0, 6)
    engine.r3d_anim3d_evaluate(&g, &f.skeleton, f.clips[:], out[:])
    p := g.current.phase - math.floor(g.current.phase)
    want := p + 0.5
    want -= math.floor(want)
    testing.expect(t, anim3d_near(out[0].t.x, 12 * want, 1e-3))
}
