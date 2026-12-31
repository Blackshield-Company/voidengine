package voidengine_test

import "core:testing"
import engine "../src/core"

@(test)
test_editor_create_delete_undo_redo :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    testing.expect(t, engine.ed_init(&e))
    defer engine.ed_destroy(&e)
    root, ok := engine.ed_create_node(&e, 0, "Keep")
    testing.expect(t, ok)
    child, _ := engine.ed_create_node(&e, root, "Gate")
    grand, _ := engine.ed_create_node(&e, child, "Torch")
    testing.expect(t, engine.ed_delete_node(&e, child))
    testing.expect(t, engine.ed_node(&e, child) == nil && engine.ed_node(&e, grand) == nil)
    testing.expect(t, engine.ed_node(&e, root) != nil)
    testing.expect_value(t, engine.ed_undo_label(&e), "Delete")
    testing.expect(t, engine.ed_undo(&e))
    testing.expect(t, engine.ed_node(&e, child) != nil && engine.ed_node(&e, grand) != nil)
    testing.expect(t, engine.ed_undo(&e)) // undo create Torch
    testing.expect(t, engine.ed_node(&e, grand) == nil)
    testing.expect(t, engine.ed_redo(&e))
    testing.expect(t, engine.ed_node(&e, grand) != nil)
    testing.expect_value(t, engine.ed_node(&e, grand).parent, child)
    // a new edit drops the redo branch
    testing.expect(t, engine.ed_rename(&e, root, "Preceptory"))
    testing.expect(t, !engine.ed_can_redo(&e))
    testing.expect_value(t, engine.ed_node(&e, root).name, "Preceptory")
    testing.expect(t, engine.ed_undo(&e))
    testing.expect_value(t, engine.ed_node(&e, root).name, "Keep")
}

@(test)
test_editor_props_and_refusals :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    n, _ := engine.ed_create_node(&e, 0, "Banner")
    testing.expect(t, engine.ed_set_prop(&e, n, "color", "#C1121F"))
    testing.expect(t, engine.ed_set_prop(&e, n, "color", "#D8D3C8"))
    testing.expect(t, engine.ed_set_prop(&e, n, "hp", i64(40)))
    testing.expect_value(t, engine.ed_node(&e, n).props["color"].(string), "#D8D3C8")
    engine.ed_undo(&e)
    _, has_hp := engine.ed_node(&e, n).props["hp"]
    testing.expect(t, !has_hp)
    engine.ed_undo(&e)
    testing.expect_value(t, engine.ed_node(&e, n).props["color"].(string), "#C1121F")
    engine.ed_undo(&e)
    _, has_color := engine.ed_node(&e, n).props["color"]
    testing.expect(t, !has_color)
    // refusals are not recorded
    depth := e.cursor
    testing.expect(t, !engine.ed_set_prop(&e, 99, "x", true))
    testing.expect(t, len(e.error) > 0)
    a, _ := engine.ed_create_node(&e, 0, "A")
    b, _ := engine.ed_create_node(&e, a, "B")
    testing.expect(t, !engine.ed_reparent(&e, a, b)) // cycle
    testing.expect_value(t, e.cursor, depth + 2)
    testing.expect(t, engine.ed_reparent(&e, b, 0))
    engine.ed_undo(&e)
    testing.expect_value(t, engine.ed_node(&e, b).parent, a)
}

@(test)
test_editor_drag_merges_into_one_step :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    n, _ := engine.ed_create_node(&e, 0, "Knight")
    steps := e.cursor
    for i in 1 ..= 30 {
        tf := engine.ED_TRANSFORM_IDENTITY
        tf.pos = {f32(i), 0, 0}
        testing.expect(t, engine.ed_set_transform(&e, n, tf, 7))
    }
    testing.expect_value(t, e.cursor, steps + 1)
    testing.expect_value(t, engine.ed_node(&e, n).transform.pos.x, 30)
    engine.ed_commit_merge(&e)
    tf := engine.ED_TRANSFORM_IDENTITY
    tf.pos = {50, 0, 0}
    engine.ed_set_transform(&e, n, tf, 7) // new drag after release: new step
    testing.expect_value(t, e.cursor, steps + 2)
    engine.ed_undo(&e)
    testing.expect_value(t, engine.ed_node(&e, n).transform.pos.x, 30)
    engine.ed_undo(&e)
    testing.expect_value(t, engine.ed_node(&e, n).transform.pos.x, 0) // pre-drag value
    engine.ed_redo(&e)
    testing.expect_value(t, engine.ed_node(&e, n).transform.pos.x, 30)
    engine.ed_undo(&e)
    testing.expect_value(t, engine.ed_node(&e, n).transform.pos.x, 0)
}

@(test)
test_editor_group_is_one_undo_step :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    engine.ed_begin_group(&e, "Build camp")
    tent, _ := engine.ed_create_node(&e, 0, "Tent")
    fire, _ := engine.ed_create_node(&e, tent, "Fire")
    engine.ed_set_prop(&e, fire, "lit", true)
    testing.expect(t, !engine.ed_can_undo(&e)) // inside an open group
    engine.ed_end_group(&e)
    testing.expect_value(t, e.cursor, 1)
    testing.expect_value(t, engine.ed_undo_label(&e), "Build camp")
    engine.ed_undo(&e)
    testing.expect(t, engine.ed_node(&e, tent) == nil && engine.ed_node(&e, fire) == nil)
    engine.ed_redo(&e)
    testing.expect(t, engine.ed_node(&e, fire) != nil)
    testing.expect(t, engine.ed_node(&e, fire).props["lit"].(bool))
}

@(test)
test_editor_assets :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    id, ok := engine.ed_asset_add(&e, "assets/horse.glb", "model")
    testing.expect(t, ok)
    _, ok = engine.ed_apply(&e, {kind = .Asset_Rename, target = id, name = "assets/destrier.glb"})
    testing.expect(t, ok)
    _, ok = engine.ed_apply(&e, {kind = .Asset_Remove, target = id})
    testing.expect(t, ok && engine.ed_asset(&e, id) == nil)
    engine.ed_undo(&e)
    testing.expect_value(t, engine.ed_asset(&e, id).path, "assets/destrier.glb")
    engine.ed_undo(&e)
    testing.expect_value(t, engine.ed_asset(&e, id).path, "assets/horse.glb")
}

Ed_Log :: struct { lines: [dynamic]string }

@(private="file")
log_listener :: proc(user: rawptr, event: engine.Ed_Event, cmd: ^engine.Ed_Cmd) {
    l := cast(^Ed_Log)user
    if event != .Apply { return }
    s, ok := engine.ed_cmd_to_json(cmd^, context.temp_allocator)
    if ok { append(&l.lines, s) }
}

@(test)
test_editor_log_replays_to_same_document :: proc(t: ^testing.T) {
    a: engine.Ed_Editor
    engine.ed_init(&a)
    defer engine.ed_destroy(&a)
    log: Ed_Log
    log.lines = make([dynamic]string, context.temp_allocator)
    a.listener = log_listener
    a.listener_user = &log
    keep, _ := engine.ed_create_node(&a, 0, "Keep")
    gate, _ := engine.ed_create_node(&a, keep, "Gate")
    engine.ed_set_prop(&a, gate, "open", false)
    engine.ed_set_prop(&a, gate, "height", 4.5)
    engine.ed_set_prop(&a, gate, "tint", [3]f32{0.75, 0.1, 0.1})
    engine.ed_rename(&a, keep, "Preceptory")
    tf := engine.ED_TRANSFORM_IDENTITY
    tf.pos = {3, 0, -2}
    engine.ed_set_transform(&a, gate, tf)
    testing.expect_value(t, len(log.lines), 7)

    b: engine.Ed_Editor
    engine.ed_init(&b)
    defer engine.ed_destroy(&b)
    n, ok := engine.ed_replay(&b, log.lines[:])
    testing.expect(t, ok)
    testing.expect_value(t, n, 7)
    g := engine.ed_node(&b, gate)
    testing.expect(t, g != nil)
    if g == nil { return }
    testing.expect_value(t, g.parent, keep)
    testing.expect_value(t, engine.ed_node(&b, keep).name, "Preceptory")
    testing.expect_value(t, g.transform.pos, [3]f32{3, 0, -2})
    testing.expect_value(t, g.props["height"].(f64), 4.5)
    testing.expect_value(t, g.props["tint"].([3]f32), [3]f32{0.75, 0.1, 0.1})
    testing.expect(t, !g.props["open"].(bool))
    _, bad := engine.ed_cmd_from_json(`{"op":"explode"}`)
    testing.expect(t, !bad)
}

// A cleared history makes the current document the baseline: nothing to
// undo past it, later edits undo back to it.
@(test)
test_editor_clear_history :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    testing.expect(t, engine.ed_init(&e))
    defer engine.ed_destroy(&e)
    engine.ed_begin_group(&e, "Bind")
    a, _ := engine.ed_create_node(&e, 0, "Look")
    engine.ed_set_prop(&e, a, "exposure", f64(1))
    engine.ed_clear_history(&e) // inside a group: ignored
    engine.ed_end_group(&e)
    testing.expect(t, engine.ed_can_undo(&e))
    engine.ed_clear_history(&e)
    testing.expect(t, !engine.ed_can_undo(&e) && !engine.ed_can_redo(&e))
    testing.expect(t, engine.ed_node(&e, a) != nil)
    testing.expect(t, engine.ed_set_prop(&e, a, "exposure", f64(0.5)))
    testing.expect(t, engine.ed_undo(&e))
    v, _ := engine.ed_node(&e, a).props["exposure"].(f64)
    testing.expect_value(t, v, 1)
    testing.expect(t, !engine.ed_undo(&e))
    testing.expect(t, engine.ed_node(&e, a) != nil)
}

// Several nodes moved, turned or scaled as one undo step; a drag with one
// merge key stays one step; a refused call changes nothing.
@(test)
test_editor_set_transforms :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    a, _ := engine.ed_create_node(&e, 0, "A")
    b, _ := engine.ed_create_node(&e, 0, "B")
    c, _ := engine.ed_create_node(&e, 0, "C")
    T :: proc(x: f32) -> engine.Ed_Transform { return {pos = {x, 0, 0}, rot_deg = {0, x * 10, 0}, scale = {x, 1, 1}} }
    x_of :: proc(e: ^engine.Ed_Editor, id: engine.Ed_Id) -> f32 { return engine.ed_node(e, id).transform.pos.x }
    depth := len(e.history)

    for x in 1 ..= 4 { testing.expect(t, engine.ed_set_transforms(&e, {a, b}, {T(f32(x)), T(f32(x + 10))}, "Drag", 5)) }
    testing.expect_value(t, len(e.history), depth + 1)
    testing.expect(t, engine.ed_node(&e, a).transform == T(4) && engine.ed_node(&e, b).transform == T(14))
    testing.expect(t, engine.ed_undo(&e))
    testing.expect(t, engine.ed_node(&e, a).transform == engine.ED_TRANSFORM_IDENTITY && engine.ed_node(&e, b).transform == engine.ED_TRANSFORM_IDENTITY)
    testing.expect(t, engine.ed_redo(&e))
    testing.expect(t, engine.ed_node(&e, a).transform == T(4) && engine.ed_node(&e, b).transform == T(14))

    // new steps: after an undo or redo, another selection, another key, no key, a finished drag
    n := len(e.history)
    step :: proc(t: ^testing.T, e: ^engine.Ed_Editor, n: ^int, ids: []engine.Ed_Id, key: u64, loc := #caller_location) {
        to := make([]engine.Ed_Transform, len(ids), context.temp_allocator)
        for &v, i in to { v = {pos = {f32(n^), f32(i), 0}, scale = {1, 1, 1}} }
        testing.expect(t, engine.ed_set_transforms(e, ids, to, "", key), loc = loc)
        n^ += 1
        testing.expect_value(t, len(e.history), n^, loc = loc)
    }
    step(t, &e, &n, {a, b}, 5)
    step(t, &e, &n, {a, b, c}, 5)
    step(t, &e, &n, {b, a, c}, 5)
    step(t, &e, &n, {b, a, c}, 6)
    step(t, &e, &n, {b, a, c}, 0)
    step(t, &e, &n, {b, a, c}, 0)
    step(t, &e, &n, {b, c}, 8)
    engine.ed_commit_merge(&e)
    step(t, &e, &n, {b, c}, 8)
    testing.expect_value(t, engine.ed_undo_label(&e), "Transform")

    // one node behaves as set_transform does
    step(t, &e, &n, {c}, 9)
    testing.expect(t, engine.ed_set_transform(&e, c, T(3), 9))
    testing.expect_value(t, len(e.history), n)

    // refused: nothing changes, the redo tail stays
    testing.expect(t, engine.ed_undo(&e))
    was := x_of(&e, a)
    testing.expect(t, !engine.ed_set_transforms(&e, {a, 99}, {T(50), T(50)}))
    testing.expect(t, !engine.ed_set_transforms(&e, {a, a}, {T(50), T(51)}))
    testing.expect(t, !engine.ed_set_transforms(&e, {a, b}, {T(50)}))
    testing.expect(t, !engine.ed_set_transforms(&e, {}, {}))
    testing.expect(t, len(e.error) > 0 && x_of(&e, a) == was && engine.ed_can_redo(&e))

    // inside an open group it joins the group's step
    engine.ed_begin_group(&e, "Both")
    testing.expect(t, engine.ed_set_transforms(&e, {a, b}, {T(1), T(2)}, "", 5))
    testing.expect(t, engine.ed_set_transforms(&e, {a, b}, {T(3), T(4)}, "", 5))
    testing.expect(t, e.group_open)
    engine.ed_end_group(&e)
    testing.expect_value(t, len(e.history), n)
    testing.expect_value(t, engine.ed_undo_label(&e), "Both")
    testing.expect(t, engine.ed_undo(&e) && x_of(&e, a) == was)
}
