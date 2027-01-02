package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"
import engine "../src/core"

@(test)
test_anim_blend2d_weights :: proc(t: ^testing.T) {
    g: engine.R3D_Anim3d_Graph
    engine.r3d_anim3d_init(&g)
    defer engine.r3d_anim3d_destroy(&g)
    st := engine.r3d_anim3d_add_blend2d_state(&g, "move")
    pts := [5][2]f32{{0, 0}, {0, 2}, {0, -2}, {-2, 0}, {2, 0}}
    for p, i in pts { testing.expect_value(t, engine.r3d_anim3d_add_blend2d_point(&g, st, i, p), i) }
    testing.expect_value(t, engine.r3d_anim3d_add_blend2d_point(&g, st, 9, {0, 2}), 1) // same spot: replaced
    testing.expect_value(t, g.states[st].points[1].clip, 9)
    testing.expect_value(t, engine.r3d_anim3d_add_blend_point(&g, st, {clip = 0, speed = 1}), -1) // not a 1D state
    w: [8]f32
    // on a point: all of it
    for p, i in pts {
        n := engine.r3d_anim3d_blend2d_weights(&g.states[st], p, w[:])
        testing.expect_value(t, n, 5)
        for j in 0 ..< n { testing.expectf(t, abs(w[j] - (i == j ? 1 : 0)) < 1e-5, "at point %d weight %d = %v", i, j, w[j]) }
    }
    // halfway to the right: idle and right only, evenly
    engine.r3d_anim3d_blend2d_weights(&g.states[st], {1, 0}, w[:])
    testing.expect(t, abs(w[0] - 0.5) < 1e-5 && abs(w[4] - 0.5) < 1e-5 && w[1] + w[2] + w[3] < 1e-5)
    // anywhere: non-negative, sum 1, mirror symmetric
    for k in 0 ..< 40 {
        a := f32(k) * 0.37
        r := 0.3 + f32(k % 7) * 0.5
        at := [2]f32{r * math.cos(a), r * math.sin(a)}
        engine.r3d_anim3d_blend2d_weights(&g.states[st], at, w[:])
        sum: f32 = 0
        for j in 0 ..< 5 { testing.expect(t, w[j] >= 0); sum += w[j] }
        testing.expectf(t, abs(sum - 1) < 1e-4, "weights at %v sum to %v", at, sum)
        m: [8]f32
        engine.r3d_anim3d_blend2d_weights(&g.states[st], {-at.x, at.y}, m[:])
        testing.expect(t, abs(w[3] - m[4]) < 1e-4 && abs(w[4] - m[3]) < 1e-4 && abs(w[1] - m[1]) < 1e-4)
    }
    // diagonal forward-right: forward and right share it, backward and left get nothing
    engine.r3d_anim3d_blend2d_weights(&g.states[st], {1.2, 1.2}, w[:])
    testing.expect(t, w[1] > 0.2 && w[4] > 0.2 && abs(w[1] - w[4]) < 1e-4 && w[2] < 1e-5 && w[3] < 1e-5)
    // a single point takes everything
    one := engine.r3d_anim3d_add_blend2d_state(&g, "one")
    engine.r3d_anim3d_add_blend2d_point(&g, one, 0, {1, 1})
    testing.expect_value(t, engine.r3d_anim3d_blend2d_weights(&g.states[one], {-5, 3}, w[:]), 1)
    testing.expect_value(t, w[0], 1)
}

// The King strafes: back / left / right clips sit where their planted feet
// say, the controller picks the 2D state when strafing, and the stance foot
// slides little while the body moves left, right, back or diagonally.
@(test)
test_humanoid3d_strafe :: proc(t: ^testing.T) {
    path := "examples/templar3d/assets/quaternius_king.glb"
    if !os.exists(path) { return }
    model, ok := engine.r3d_model_load(path)
    if !testing.expect(t, ok) { return }
    defer engine.r3d_model_destroy(&model)
    kcc := engine.r3d_kcc_default()
    kcc.on_floor = true
    kcc.floor_n = {0, 1, 0}
    h: engine.R3D_Humanoid3d
    testing.expect(t, engine.r3d_humanoid3d_init(&h, &model, &kcc))
    defer engine.r3d_humanoid3d_destroy(&h)
    if !testing.expect(t, h.graph_strafe >= 0) { return }
    st := &h.graph.states[h.graph_strafe]
    testing.expect_value(t, len(st.points), 6)
    back, left, right := st.points[3].pos, st.points[4].pos, st.points[5].pos
    testing.expectf(t, back.y < -1 && abs(back.x) < 0.5 * abs(back.y), "back clip at %v", back)
    testing.expectf(t, left.x < -1 && abs(left.y) < 0.5 * abs(left.x), "left clip at %v", left)
    testing.expectf(t, right.x > 1 && abs(right.y) < 0.5 * abs(right.x), "right clip at %v", right)

    // without strafing the 1D move state plays; with it, the 2D one
    kcc.vel = {2.5, 0, 0}
    engine.r3d_humanoid3d_update(&h, &model, &kcc, 1.0 / 60, 0)
    engine.r3d_humanoid3d_update(&h, &model, &kcc, 0.5, 0)
    testing.expect_value(t, h.graph.current.state, h.graph_move)
    engine.r3d_humanoid3d_set_strafe(&h, true, {0, 1})
    engine.r3d_humanoid3d_update(&h, &model, &kcc, 0.5, 0)
    testing.expect_value(t, h.graph.current.state, h.graph_strafe)
    testing.expect(t, abs(h.local_velocity.x + 2.5) < 1e-4) // world +X is the left of a +Z facing

    n := len(model.skeleton.names)
    local := make([]engine.R3D_Trs, n)
    global := make([]linalg.Matrix4f32, n)
    defer delete(local)
    defer delete(global)
    // limits: one clip ~0.16-0.26 of the travel (the clips' own contact), two
    // clips blended on a diagonal ~0.35 (a cartesian blend without phase
    // alignment slid 0.66-0.73); ground IK's foot lock takes the rest in play
    Case :: struct { name: string, local: [2]f32, limit: f32 }
    cases := [?]Case{{"left", {-2.5, 0}, 0.3}, {"right", {2.5, 0}, 0.3}, {"back", {0, -2.5}, 0.3}, {"fwd-left", {-1.8, 1.8}, 0.42}, {"back-right", {1.6, -1.6}, 0.42}}
    for c in cases {
        // facing +Z: world velocity = local.x * right(-X) + local.y * forward(+Z)
        kcc.vel = {-c.local.x, 0, c.local.y}
        dt: f32 = 1.0 / 60
        for _ in 0 ..< 30 { engine.r3d_humanoid3d_update(&h, &model, &kcc, dt, 0) } // settle the fade
        body: [3]f32
        prev: [2][3]f32
        low: [2]f32 = {max(f32), max(f32)}
        // pass 1: lowest foot height over a second
        foot := h.bones.foot
        for i in 0 ..< 60 {
            engine.r3d_humanoid3d_update(&h, &model, &kcc, dt, 0)
            engine.r3d_anim3d_evaluate(&h.graph, &model.skeleton, model.clips[:], local)
            engine.r3d_pose_global(&model.skeleton, local, global)
            for s in 0 ..< 2 { low[s] = min(low[s], global[foot[s]][3].y) }
            _ = i
        }
        slip, moved: f32
        for i in 0 ..< 90 {
            engine.r3d_humanoid3d_update(&h, &model, &kcc, dt, 0)
            body += kcc.vel * dt
            engine.r3d_anim3d_evaluate(&h.graph, &model.skeleton, model.clips[:], local)
            engine.r3d_pose_global(&model.skeleton, local, global)
            for s in 0 ..< 2 {
                p := body + global[foot[s]][3].xyz // facing +Z: model space = world space
                if i > 0 && global[foot[s]][3].y - low[s] < 0.015 {
                    slip += linalg.length((p - prev[s]).xz)
                    moved += linalg.length(kcc.vel.xz) * dt
                }
                prev[s] = p
            }
        }
        testing.expectf(t, moved > 0 && slip / moved < c.limit, "%s: stance foot slides %.0f%% of the body's travel", c.name, 100 * slip / max(moved, 1e-6))
    }
}
