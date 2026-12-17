package voidengine_test

// Scene-view mirror (src/core/editor_mirror.odin) and the protocol ops it
// adds: mirror_sync, query, host ops.

import "core:encoding/json"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(private="file")
send1 :: proc(t: ^testing.T, p: ^engine.Ed_Proto, line: string) -> json.Object {
    lines := engine.ed_proto_handle(p, line)
    testing.expect(t, len(lines) >= 1)
    if len(lines) == 0 { return nil }
    v, err := json.parse_string(lines[len(lines) - 1], json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    testing.expect(t, err == nil)
    o, _ := v.(json.Object)
    return o
}

@(private="file")
near3 :: proc(a, b: [3]f32, eps: f32 = 1e-3) -> bool { return linalg.length(a - b) < eps }

@(test)
test_mirror_delta_identity_and_move :: proc(t: ^testing.T) {
    a := engine.Ed_Transform{pos = {10, 0, 5}, scale = {1, 1, 1}}
    d := engine.ed_mirror_delta(a, a)
    p := d * [4]f32{3, 1, 2, 1}
    testing.expect(t, near3(p.xyz, {3, 1, 2}))
    b := a
    b.pos = {12, 1, 5}
    d = engine.ed_mirror_delta(a, b)
    p = d * [4]f32{11, 0, 5, 1}
    testing.expect(t, near3(p.xyz, {13, 1, 5}))
    // a quarter turn about the pivot: +X offset goes to -Z (yaw toward +X convention: x' = c x + s z, z' = -s x + c z)
    c := a
    c.rot_deg.y = 90
    d = engine.ed_mirror_delta(a, c)
    p = d * [4]f32{11, 0, 5, 1}
    testing.expectf(t, near3(p.xyz, {10, 0, 4}), "turned %v", p.xyz)
    // scale 2 about the pivot, then back is the identity
    s := a
    s.scale = {2, 2, 2}
    d = engine.ed_mirror_delta(a, s)
    p = d * [4]f32{11, 1, 5, 1}
    testing.expect(t, near3(p.xyz, {12, 2, 5}))
    back := engine.ed_mirror_delta(s, a) * d
    q := back * [4]f32{7, 3, -2, 1}
    testing.expect(t, near3(q.xyz, {7, 3, -2}))
}

@(test)
test_mirror_groups_by_cell :: proc(t: ^testing.T) {
    ed: engine.Ed_Editor
    testing.expect(t, engine.ed_init(&ed))
    defer engine.ed_destroy(&ed)
    root, _ := engine.ed_create_node(&ed, 0, "Trees")
    // 30k instances on a 2 km square: a handful of nodes, every instance in exactly one group
    N :: 30_000
    centers := make([][3]f32, N)
    radii := make([]f32, N)
    defer delete(centers)
    defer delete(radii)
    for i in 0 ..< N {
        x := f32(i % 173) * 11.7 - 1000
        z := f32(i / 173) * 11.3 - 1000
        centers[i] = {x, 0, z}
        radii[i] = 2
    }
    groups := engine.ed_mirror_build_groups(&ed, root, "Trees", "tree", centers, radii, 64, {-1024, -1024})
    defer engine.ed_mirror_groups_destroy(&groups)
    testing.expect(t, len(groups) > 100 && len(groups) <= 32 * 32)
    total := 0
    for gr in groups {
        testing.expect(t, gr.node != 0)
        total += len(gr.members)
        n := engine.ed_node(&ed, gr.node)
        testing.expect(t, n != nil && n.parent == root)
        cnt, _ := n.props["instances"].(i64)
        testing.expect_value(t, int(cnt), len(gr.members))
        agg, _ := n.props["aggregate"].(bool)
        testing.expect(t, agg)
        for m in gr.members {
            c := centers[m]
            testing.expect(t, i32(math.floor((c.x + 1024) / 64)) == gr.cell.x && i32(math.floor((c.z + 1024) / 64)) == gr.cell.y)
        }
    }
    testing.expect_value(t, total, N)
    // node count stays small enough for an editor view
    testing.expect(t, len(ed.nodes) < 1100)
}

@(private="file")
Host :: struct { sync_calls: int, cam: engine.Ed_Id, moved: int }

@(test)
test_mirror_sync_and_host_ops :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, "."))
    defer engine.ed_proto_destroy(&p)
    h: Host
    h.cam, _ = engine.ed_create_node(&p.ed, 0, "Camera")
    agg, _ := engine.ed_create_node(&p.ed, 0, "Trees 3,4")
    engine.ed_clear_history(&p.ed)
    p.on_change_user = &h
    p.on_change = proc(user: rawptr, ev: engine.Ed_Event, cmd: ^engine.Ed_Cmd) { (^Host)(user).moved += 1 }
    p.on_sync = proc(user: rawptr, p: ^engine.Ed_Proto) {
        hh := (^Host)(user)
        hh.sync_calls += 1
        engine.ed_mirror_set_transform(p, hh.cam, {pos = {f32(hh.sync_calls), 2, 3}, scale = {1, 1, 1}})
    }
    OPS := [?]string{"stats"}
    p.host_ops = OPS[:]
    p.host_op = proc(user: rawptr, p: ^engine.Ed_Proto, op: string, req: json.Object, out: ^strings.Builder) -> (string, string) {
        if v, ok := req["fail"].(json.Boolean); ok && v { return "io", "asked to fail" }
        strings.write_string(out, `{"fps":60}`)
        return "", ""
    }
    // hello lists the host op
    hello := send1(t, &p, `{"id":1,"op":"hello","protocol":1}`)
    res, _ := hello["result"].(json.Object)
    ops, _ := res["ops"].(json.Array)
    found := 0
    for o in ops { if s, _ := o.(json.String); s == "stats" || s == "mirror_sync" || s == "query" { found += 1 } }
    testing.expect_value(t, found, 3)

    // mirror_sync: the live camera moved, no history entry, the node comes back
    rev0 := p.revision
    r := send1(t, &p, `{"id":2,"op":"mirror_sync"}`)
    rr, _ := r["result"].(json.Object)
    nodes, _ := rr["nodes"].(json.Array)
    testing.expect_value(t, len(nodes), 1)
    testing.expect_value(t, p.revision, rev0)
    testing.expect(t, !engine.ed_can_undo(&p.ed))
    testing.expect_value(t, h.moved, 0) // history-free updates do not reach on_change
    // nothing changed since: an empty list (the hook sets the same pose only if called again with the same count)
    r = send1(t, &p, `{"id":3,"op":"mirror_sync"}`)
    rr, _ = r["result"].(json.Object)
    nodes, _ = rr["nodes"].(json.Array)
    testing.expect_value(t, len(nodes), 1) // sync_calls changed the pose again
    testing.expect(t, engine.ed_mirror_set_prop(&p, h.cam, "mode", "fly"))
    testing.expect(t, engine.ed_mirror_set_prop(&p, h.cam, "mode", "fly")) // same value: no change recorded twice
    testing.expect_value(t, len(p.live_changed), 1)

    // a user edit on the aggregate still goes through history and on_change
    e := send1(t, &p, `{"id":4,"op":"apply","cmd":{"op":"set_transform","target":2,"pos":[5,0,0]}}`)
    testing.expect(t, e["ok"].(json.Boolean))
    testing.expect_value(t, h.moved, 1)
    _ = agg

    // query by name
    q := send1(t, &p, `{"id":5,"op":"query","name":"trees"}`)
    qr, _ := q["result"].(json.Object)
    qn, _ := qr["nodes"].(json.Array)
    testing.expect_value(t, len(qn), 1)
    total, _ := qr["total"].(json.Integer)
    testing.expect_value(t, total, 1)

    // host op ok and error
    s := send1(t, &p, `{"id":6,"op":"stats"}`)
    testing.expect(t, s["ok"].(json.Boolean))
    f := send1(t, &p, `{"id":7,"op":"stats","fail":true}`)
    testing.expect(t, !f["ok"].(json.Boolean))
    // an op neither built in nor hosted
    u := send1(t, &p, `{"id":8,"op":"warp"}`)
    ue, _ := u["error"].(json.Object)
    testing.expect_value(t, ue["code"].(json.String), "unknown_op")
}

@(test)
test_mirror_reset_discards_pending_live_changes :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, "."))
    defer engine.ed_proto_destroy(&p)
    id, _ := engine.ed_create_node(&p.ed, 0, "Old")
    testing.expect(t, engine.ed_mirror_set_prop(&p, id, "mode", "fly"))
    testing.expect(t, len(p.live_changed) == 1 && p.live_revision == 1)
    _ = send1(t, &p, `{"id":1,"op":"new"}`)
    testing.expect(t, len(p.live_changed) == 0 && p.live_revision == 0)
    engine.ed_create_node(&p.ed, 0, "Replacement")
    r := send1(t, &p, `{"id":2,"op":"mirror_sync"}`)
    result, _ := r["result"].(json.Object)
    nodes, _ := result["nodes"].(json.Array)
    testing.expect_value(t, len(nodes), 0)
    testing.expect(t, !engine.ed_mirror_set_transform(&p, id, {pos = {math.inf_f32(1), 0, 0}}))
    testing.expect(t, !engine.ed_mirror_set_prop(&p, id, "bad", math.nan_f64()))
}
