package voidengine_test

// Left / right symmetry of the realistic knight's locomotion loops (a limp
// shows up as one step longer or slower than the other) and the walk / run
// phase alignment of the locomotion blend.

import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"
import engine "../src/core"

@(private="file")
GAIT_N :: 240

@(private="file")
Gait_Track :: struct {
    heel: [2][GAIT_N][3]f32, // [left, right][sample] model space
    duration: f32,
}

@(private="file")
gait_track :: proc(model: ^engine.R3D_Model, clip_name: string) -> (g: Gait_Track, ok: bool) {
    s := &model.skeleton
    c := engine.r3d_anim_find_clip(model.clips[:], clip_name)
    hl := engine.r3d_skeleton_find(s, "heel.02.L")
    hr := engine.r3d_skeleton_find(s, "heel.02.R")
    if c < 0 || hl < 0 || hr < 0 { return }
    clip := &model.clips[c]
    g.duration = clip.duration
    n := len(s.parents)
    local := make([]engine.R3D_Trs, n)
    defer delete(local)
    global := make([]linalg.Matrix4f32, n)
    defer delete(global)
    for i in 0 ..< GAIT_N {
        engine.r3d_anim_clip_sample(s, clip, clip.duration * f32(i) / GAIT_N, true, local)
        engine.r3d_pose_global(s, local, global)
        for j, f in ([2]int{hl, hr}) { g.heel[f][i] = {global[j][0, 3], global[j][1, 3], global[j][2, 3]} }
    }
    return g, true
}

// Strike = the heel's most forward point (+Z) in an in-place loop, with a
// parabolic fit; returns the phase (0..1) and the step length (lead minus
// trailing heel) there.
@(private="file")
gait_strike :: proc(g: ^Gait_Track, f: int) -> (phase, step: f32) {
    best := 0
    for i in 1 ..< GAIT_N { if g.heel[f][i].z > g.heel[f][best].z { best = i } }
    a := g.heel[f][(best + GAIT_N - 1) % GAIT_N].z
    b := g.heel[f][best].z
    c := g.heel[f][(best + 1) % GAIT_N].z
    den := a - 2 * b + c
    u := abs(den) > 1e-9 ? 0.5 * (a - c) / den : 0
    phase = (f32(best) + u) / GAIT_N
    phase -= math.floor(phase)
    lead := b - 0.25 * (a - c) * u
    o := 1 - f
    x := phase * GAIT_N
    k := int(x) % GAIT_N
    w := x - math.floor(x)
    trail := g.heel[o][k].z * (1 - w) + g.heel[o][(k + 1) % GAIT_N].z * w
    return phase, lead - trail
}

@(test)
test_knight_walk_run_left_right_symmetry :: proc(t: ^testing.T) {
    path := "examples/templar3d/assets/knight_k2.glb"
    if !os.exists(path) { return }
    model, ok := engine.r3d_model_load(path, decode_images = false)
    testing.expect(t, ok)
    if !ok { return }
    defer engine.r3d_model_destroy(&model)
    for name in ([]string{"Walk", "Run"}) {
        g, found := gait_track(&model, name)
        testing.expectf(t, found, "%s clip and heel joints", name)
        if !found { continue }
        pl, sl := gait_strike(&g, 0)
        pr, sr := gait_strike(&g, 1)
        lr := pr - pl
        lr -= math.floor(lr)
        rl := 1 - lr
        time_asym := abs(lr - rl) / (0.5 * (lr + rl))
        len_asym := abs(sl - sr) / (0.5 * (sl + sr))
        testing.expectf(t, time_asym < 0.03, "%s step time L->R %.3f R->L %.3f of the cycle", name, lr, rl)
        testing.expectf(t, len_asym < 0.03, "%s step length L %.3f R %.3f m", name, sl, sr)
        // the left heel's path is the right heel's, mirrored, half a cycle later
        cx: f32
        for i in 0 ..< GAIT_N { cx += g.heel[0][i].x + g.heel[1][i].x }
        cx /= 2 * GAIT_N
        worst: f32
        for i in 0 ..< GAIT_N {
            m := g.heel[1][(i + GAIT_N / 2) % GAIT_N]
            m.x = 2 * cx - m.x
            worst = max(worst, linalg.length(g.heel[0][i] - m))
        }
        testing.expectf(t, worst < 0.03, "%s mirrored heel paths differ by %.3f m", name, worst)
    }
}

@(test)
test_king3d_run_phase_aligned_to_walk :: proc(t: ^testing.T) {
    path := "examples/templar3d/assets/knight_k2.glb"
    if !os.exists(path) { return }
    model, ok := engine.r3d_model_load(path, decode_images = false)
    if !ok { return }
    defer engine.r3d_model_destroy(&model)
    kcc := engine.r3d_kcc_default()
    k: engine.R3D_King3d
    testing.expect(t, engine.r3d_king3d_init(&k, &model, &kcc))
    defer engine.r3d_king3d_destroy(&k)
    pts := k.graph.states[k.graph_move].points
    testing.expect(t, len(pts) == 3)
    off := pts[2].phase_offset
    testing.expect(t, off >= 0 && off < 1)
    // the left heel's lowest point: same shared phase in walk and in run (+ offset)
    low :: proc(model: ^engine.R3D_Model, name: string) -> f32 {
        g, _ := gait_track(model, name)
        sx, sy: f32
        m := max(f32)
        for i in 0 ..< GAIT_N { m = min(m, g.heel[0][i].y) }
        for i in 0 ..< GAIT_N {
            if g.heel[0][i].y - m > 0.015 { continue }
            a := f32(i) / GAIT_N * math.TAU
            sx += math.cos(a); sy += math.sin(a)
        }
        p := math.atan2(sy, sx) / math.TAU
        return p - math.floor(p)
    }
    d := low(&model, "Run") - off - low(&model, "Walk")
    d -= math.round(d)
    testing.expectf(t, abs(d) < 0.05, "run stance %.3f off the walk's after the offset %.3f", d, off)
}

@(test)
test_king3d_median_strides_match_mocap_travel :: proc(t: ^testing.T) {
    path := "examples/templar3d/assets/knight_k2.glb"
    if !os.exists(path) { return }
    model, ok := engine.r3d_model_load(path, decode_images = false)
    if !ok { return }
    defer engine.r3d_model_destroy(&model)
    kcc := engine.r3d_kcc_default()
    k: engine.R3D_King3d
    testing.expect(t, engine.r3d_king3d_init(&k, &model, &kcc))
    defer engine.r3d_king3d_destroy(&k)
    mean_walk := k.config.walk_stride_speed
    engine.r3d_king3d_use_median_strides(&k, &model)
    // the build's in-place travel: Walk 1.237 m in 1.267 s, Run 2.409 m in 0.867 s
    testing.expectf(t, abs(k.config.walk_stride_speed - 0.977) < 0.03, "walk stride speed %.3f", k.config.walk_stride_speed)
    testing.expectf(t, abs(k.config.run_stride_speed - 2.78) < 0.25, "run stride speed %.3f", k.config.run_stride_speed)
    testing.expectf(t, mean_walk < k.config.walk_stride_speed - 0.1, "the mean read the walk slow (%.3f)", mean_walk)
    pts := k.graph.states[k.graph_move].points
    walk_clip := &model.clips[k.clips[1]]
    testing.expect(t, abs(pts[1].stride - k.config.walk_stride_speed * walk_clip.duration) < 1e-4)
}
