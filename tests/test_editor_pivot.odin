package voidengine_test

// Turning and scaling a selection around a shared point (editor_pivot.odin).
// The checks compare world transforms with the plain formula, so they do not
// depend on which angles a rotation is written with.

import "core:fmt"
import "core:math/linalg"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(private="file")
near :: proc(a, b: [3]f32, eps: f32 = 1e-3) -> bool { return linalg.distance(a, b) <= eps }

// after = the world of a node before, turned by `rot` and scaled by `s` around `pivot`?
@(private="file")
moved_rigidly :: proc(before, after: engine.Ed_Affine, rot: [3]f32, s: f32, pivot: [3]f32) -> bool {
    r := engine.ed_transform_affine({rot_deg = rot, scale = {1, 1, 1}}).m
    want := r * before.m
    for i in 0 ..< 3 { if !near(after.m[i], want[i] * s, 2e-3 * max(1, s * linalg.length(before.m[i]))) { return false } }
    return near(after.t, pivot + s * (r * (before.t - pivot)), 5e-3)
}

@(test)
test_editor_transform_about_simple :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    a, _ := engine.ed_create_node(&e, 0, "A", {pos = {1, 5, 0}, rot_deg = {0, 350, 0}, scale = {1, 2, 3}})
    b, _ := engine.ed_create_node(&e, 0, "B", {pos = {3, 5, 0}, scale = {1, 1, 1}})
    depth := len(e.history)

    // a quarter turn around the middle (2, 5, 0): +X goes to -Z
    testing.expect(t, engine.ed_transform_about(&e, {a, b}, {0, 90, 0}))
    na, nb := engine.ed_node(&e, a), engine.ed_node(&e, b)
    testing.expectf(t, near(na.transform.pos, {2, 5, 1}) && near(nb.transform.pos, {2, 5, -1}), "%v %v", na.transform, nb.transform)
    testing.expectf(t, near(na.transform.rot_deg, {0, 440, 0}) && near(nb.transform.rot_deg, {0, 90, 0}), "%v %v", na.transform, nb.transform)
    testing.expect(t, na.transform.scale == {1, 2, 3})
    testing.expect_value(t, len(e.history), depth + 1)
    testing.expect_value(t, engine.ed_undo_label(&e), "Rotate")

    // twice the size around a given point, then undo and redo of both steps
    testing.expect(t, engine.ed_transform_about(&e, {a, b}, {}, 2, [3]f32{2, 0, 0}))
    testing.expect_value(t, engine.ed_undo_label(&e), "Scale")
    last := [2]engine.Ed_Transform{na.transform, nb.transform}
    testing.expect(t, near(last[0].pos, {2, 10, 2}) && near(last[1].pos, {2, 10, -2}) && last[0].scale == {2, 4, 6})
    testing.expect(t, engine.ed_undo(&e) && engine.ed_undo(&e))
    testing.expect(t, na.transform == {pos = {1, 5, 0}, rot_deg = {0, 350, 0}, scale = {1, 2, 3}} && nb.transform.pos == {3, 5, 0})
    testing.expect(t, engine.ed_redo(&e) && engine.ed_redo(&e))
    testing.expect(t, na.transform == last[0] && nb.transform == last[1])
}

// Any turn and scale, nodes below turned, mirrored and scaled parents: every
// node moves as one rigid body, and undo is exact.
@(test)
test_editor_transform_about_any :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    rng := engine.rng_make(77)
    f :: proc(r: ^engine.Rng, lo, hi: f32) -> f32 { return lo + (hi - lo) * f32(engine.rng_next(r) % 10001) / 10000 }
    v :: proc(r: ^engine.Rng, lo, hi: f32) -> [3]f32 { return {f(r, lo, hi), f(r, lo, hi), f(r, lo, hi)} }
    for round in 0 ..< 300 {
        up := f(&rng, 0.3, 3) * (round % 5 == 0 ? -1 : 1)
        room, _ := engine.ed_create_node(&e, 0, "Room", {pos = v(&rng, -9, 9), rot_deg = v(&rng, -200, 200), scale = {up, up, up}})
        a, _ := engine.ed_create_node(&e, room, "A", {pos = v(&rng, -9, 9), rot_deg = v(&rng, -400, 400), scale = v(&rng, 0.2, 4)})
        b, _ := engine.ed_create_node(&e, 0, "B", {pos = v(&rng, -9, 9), rot_deg = {round % 2 == 0 ? 90 : -90, f(&rng, -180, 180), f(&rng, -180, 180)}, scale = v(&rng, 0.2, 4)})
        under, _ := engine.ed_create_node(&e, a, "Under A", {pos = v(&rng, -3, 3), scale = {1, 1, 1}})
        ids := [4]engine.Ed_Id{under, a, room, b}
        was: [4]engine.Ed_Affine
        local: [4]engine.Ed_Transform
        for id, i in ids { was[i], local[i] = engine.ed_node_world_affine(&e, id), engine.ed_node(&e, id).transform }
        rot, s, pivot := v(&rng, -360, 360), f(&rng, 0.2, 3), v(&rng, -9, 9)
        with_child := round % 3 == 0
        picked := with_child ? []engine.Ed_Id{under, a, b} : []engine.Ed_Id{a, b}
        testing.expectf(t, engine.ed_transform_about(&e, picked, rot, s, pivot), "%s", e.error)
        testing.expect_value(t, len(e.history[e.cursor - 1].cmds), 2) // the child of A follows it
        for id, i in ids {
            now := engine.ed_node_world_affine(&e, id)
            if id == room { testing.expect(t, now == was[i]); continue }
            testing.expectf(t, moved_rigidly(was[i], now, rot, s, pivot), "round %d node %d: rot %v scale %v pivot %v\n%v\n%v", round, i, rot, s, pivot, was[i], now)
        }
        for d in engine.ed_node(&e, a).transform.rot_deg - local[1].rot_deg { testing.expect(t, abs(d) <= 361) } // no jumps
        testing.expect(t, engine.ed_undo(&e))
        for id, i in ids { testing.expect(t, engine.ed_node(&e, id).transform == local[i]) }
    }
}

// One drag is one step that counts from where it began: back at zero, every
// node is exactly where it was.
@(test)
test_editor_transform_about_drag :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    a, _ := engine.ed_create_node(&e, 0, "A", {pos = {1.1, 0, 0.3}, rot_deg = {10, 20, 30}, scale = {1, 2, 1}})
    b, _ := engine.ed_create_node(&e, 0, "B", {pos = {-3.7, 0, 2}, scale = {1, 1, 1}})
    ta, tb := engine.ed_node(&e, a).transform, engine.ed_node(&e, b).transform
    depth := len(e.history)
    yaw: f32
    for i in 1 ..= 200 {
        testing.expect(t, engine.ed_transform_about(&e, {a, b}, {0, f32(i) * 2, 0}, 1 + f32(i) / 100, nil, "Spin", 9))
        now := engine.ed_node(&e, b).transform.rot_deg.y
        yaw = now
    }
    testing.expect_value(t, len(e.history), depth + 1)
    drag := engine.ed_node(&e, b).transform
    testing.expect(t, near(drag.scale, {3, 3, 3}))
    testing.expect(t, engine.ed_transform_about(&e, {a, b}, {}, 1, nil, "Spin", 9))
    testing.expect(t, engine.ed_node(&e, a).transform == ta && engine.ed_node(&e, b).transform == tb)
    testing.expect_value(t, len(e.history), depth + 1)

    // the same as one call with the whole turn
    testing.expect(t, engine.ed_transform_about(&e, {a, b}, {0, 400, 0}, 3, nil, "Spin", 9))
    testing.expect(t, engine.ed_node(&e, b).transform == drag)
    engine.ed_commit_merge(&e)
    testing.expect(t, engine.ed_transform_about(&e, {a, b}, {0, 10, 0}, 1, nil, "Spin", 9))
    testing.expect_value(t, len(e.history), depth + 2)
    testing.expect(t, engine.ed_undo(&e) && engine.ed_undo(&e))
    testing.expect(t, engine.ed_node(&e, a).transform == ta && engine.ed_node(&e, b).transform == tb)

    // a single node, and calls inside a group, which count on from each other
    testing.expect(t, engine.ed_transform_about(&e, {b}, {0, 10, 0}, merge_key = 4) && engine.ed_transform_about(&e, {b}, {0, 20, 0}, merge_key = 4))
    testing.expect_value(t, len(e.history), depth + 1)
    testing.expect(t, near(engine.ed_node(&e, b).transform.rot_deg, {0, 20, 0}) && near(engine.ed_node(&e, b).transform.pos, tb.pos))
    engine.ed_begin_group(&e, "Both")
    for _ in 0 ..< 2 { testing.expect(t, engine.ed_transform_about(&e, {b}, {0, 10, 0}, merge_key = 4)) }
    engine.ed_end_group(&e)
    testing.expect(t, near(engine.ed_node(&e, b).transform.rot_deg, {0, 40, 0}))
}

// What position, rotation and scale cannot say is refused, and changes nothing.
@(test)
test_editor_transform_about_refused :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    wide, _ := engine.ed_create_node(&e, 0, "Wide", {scale = {3, 1, 1}})
    in_wide, _ := engine.ed_create_node(&e, wide, "In wide", {pos = {1, 0, 0}, scale = {1, 1, 1}})
    flat, _ := engine.ed_create_node(&e, 0, "Flat", {scale = {1, 0, 1}})
    in_flat, _ := engine.ed_create_node(&e, flat, "In flat", {pos = {1, 0, 0}, scale = {1, 1, 1}})
    free, _ := engine.ed_create_node(&e, 0, "Free", {pos = {9, 0, 0}, scale = {1, 1, 1}})
    depth := len(e.history)
    inf := max(f32) * 2
    no :: proc(t: ^testing.T, e: ^engine.Ed_Editor, ids: []engine.Ed_Id, rot: [3]f32 = {}, s: f32 = 1, pivot: [3]f32 = {}, loc := #caller_location) {
        testing.expect(t, !engine.ed_transform_about(e, ids, rot, s, pivot) && len(e.error) > 0, loc = loc)
    }
    no(t, &e, {free, in_wide}, {0, 45, 0})
    no(t, &e, {free, in_flat}, {0, 45, 0})
    no(t, &e, {free, in_flat}, s = 2)
    no(t, &e, {})
    no(t, &e, {free, 99}, {0, 45, 0})
    no(t, &e, {free, free}, {0, 45, 0})
    for s in ([]f32{0, -1, inf, inf - inf}) { no(t, &e, {free}, s = s) }
    no(t, &e, {free}, {0, inf, 0})
    no(t, &e, {free}, {0, 5, 0}, pivot = {inf, 0, 0})
    no(t, &e, {free}, s = 1e38, pivot = {-1e38, 0, 0})
    testing.expect_value(t, len(e.history), depth)
    testing.expect(t, engine.ed_node(&e, free).transform.pos == {9, 0, 0})
    // around the long axis the uneven parent does no harm, nor does scaling
    testing.expect(t, engine.ed_transform_about(&e, {in_wide}, {45, 0, 0}, 1, [3]f32{}))
    testing.expect(t, engine.ed_transform_about(&e, {in_wide}, {}, 2, [3]f32{}))
    testing.expect(t, near(engine.ed_node_world_affine(&e, in_wide).t, {6, 0, 0}))
    // together with its parent it follows, whatever the scale
    testing.expect(t, engine.ed_transform_about(&e, {in_wide, wide}, {0, 45, 0}))
}

// Over the protocol: one step, one event per moved node, kept by the history on disk.
@(test)
test_editor_proto_transform_about :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "editor_pivot")
    p, q: engine.Ed_Proto
    engine.ed_proto_init(&p, dir)
    defer engine.ed_proto_destroy(&p)
    p.persist_history = true
    send :: proc(p: ^engine.Ed_Proto, line: string) -> []string { return engine.ed_proto_handle(p, line) }
    send(&p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"A","pos":[1,0,0]}}`)
    send(&p, `{"id":2,"op":"apply","cmd":{"op":"create_node","name":"B","pos":[3,0,0]}}`)
    send(&p, `{"id":3,"op":"apply","cmd":{"op":"create_node","name":"C","parent":2,"pos":[1,0,0]}}`)
    steps := len(p.ed.history)
    for yaw in ([]int{30, 60, 90}) {
        out := send(&p, fmt.tprintf(`{{"id":4,"op":"transform_about","issuer":"script","ids":[1,2,3],"rot_deg":[0,%d,0],"scale":2,"merge_key":3,"label":"Turn"}}`, yaw))
        testing.expectf(t, len(out) == 3 && strings.contains(out[2], `"ok":true`) && strings.contains(out[2], `"undo_label":"Turn"`) && strings.contains(out[0], `"set_transform"`), "%v", out)
    }
    testing.expect_value(t, len(p.ed.history), steps + 1)
    testing.expect_value(t, len(p.issuers), steps + 1)
    testing.expect(t, near(engine.ed_node(&p.ed, 1).transform.pos, {2, 0, 2}) && near(engine.ed_node(&p.ed, 2).transform.pos, {2, 0, -2}))
    testing.expect(t, engine.ed_node(&p.ed, 3).transform.pos == {1, 0, 0})
    out := send(&p, `{"id":5,"op":"transform_about","ids":[1],"scale":3,"pivot":[0,0,0]}`)
    testing.expect(t, len(out) == 2 && near(engine.ed_node(&p.ed, 1).transform.pos, {6, 0, 6}))
    steps = len(p.ed.history)
    for bad in ([][2]string{
        {`"rot_deg":[0,1,0]`, "refused"},
        {`"ids":[],"rot_deg":[0,1,0]`, "refused"},
        {`"ids":[1,9],"rot_deg":[0,1,0]`, "refused"},
        {`"ids":[1],"scale":0`, "refused"},
        {`"ids":[1],"scale":[2,2,2]`, "bad_request"},
        {`"ids":[1],"scale":1e999`, "refused"},
    }) {
        o := send(&p, strings.concatenate({`{"id":6,"op":"transform_about",`, bad[0], "}"}, context.temp_allocator))
        testing.expectf(t, len(o) == 1 && strings.contains(o[0], bad[1]), "%s -> %v", bad[0], o)
    }
    testing.expect_value(t, len(p.ed.history), steps)

    send(&p, `{"id":7,"op":"save","path":"scenes/main.vscene.json"}`)
    engine.ed_proto_init(&q, dir)
    defer engine.ed_proto_destroy(&q)
    q.persist_history = true
    send(&q, `{"id":1,"op":"load","path":"scenes/main.vscene.json"}`)
    testing.expect_value(t, len(q.ed.history), steps)
    testing.expect(t, engine.ed_node(&q.ed, 1).transform == engine.ed_node(&p.ed, 1).transform)
    send(&q, `{"id":2,"op":"undo"}`)
    testing.expect(t, strings.contains(send(&q, `{"id":3,"op":"undo"}`)[2], `"redo_issuer":"script"`))
    testing.expect(t, engine.ed_node(&q.ed, 1).transform.pos == {1, 0, 0} && engine.ed_node(&q.ed, 2).transform.pos == {3, 0, 0})
}
