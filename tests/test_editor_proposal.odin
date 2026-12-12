package voidengine_test

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "core:time"
import engine "../src/core"

// Sends one request; returns the parsed response object and the event lines.
@(private="file")
proto_send :: proc(t: ^testing.T, p: ^engine.Ed_Proto, line: string) -> (resp: json.Object, events: []json.Object) {
    lines := engine.ed_proto_handle(p, line)
    testing.expect(t, len(lines) >= 1, "no response line")
    evs := make([dynamic]json.Object, context.temp_allocator)
    for l, i in lines {
        testing.expectf(t, !strings.contains(l, "\n"), "line contains a newline: %s", l)
        v, err := json.parse_string(l, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
        testing.expectf(t, err == nil, "unparseable output %q (%v)", l, err)
        o, _ := v.(json.Object)
        if i == len(lines) - 1 {
            testing.expectf(t, "id" in o, "last line is not a response: %s", l)
            resp = o
        } else {
            testing.expectf(t, "event" in o, "non-last line is not an event: %s", l)
            append(&evs, o)
        }
    }
    return resp, evs[:]
}

@(private="file")
ok_of :: proc(o: json.Object) -> bool { b, _ := o["ok"].(json.Boolean); return b }

@(private="file")
result_of :: proc(o: json.Object) -> json.Object { r, _ := o["result"].(json.Object); return r }

@(private="file")
err_code :: proc(o: json.Object) -> string {
    e, _ := o["error"].(json.Object)
    c, _ := e["code"].(json.String)
    return c
}

@(private="file")
history_of :: proc(o: json.Object) -> json.Object { h, _ := result_of(o)["history"].(json.Object); return h }

@(private="file")
snapshot :: proc(t: ^testing.T, p: ^engine.Ed_Proto) -> json.Object {
    resp, _ := proto_send(t, p, `{"id":900,"op":"snapshot"}`)
    return result_of(resp)
}

@(private="file")
is_null :: proc(v: json.Value) -> bool { _, n := v.(json.Null); return n }

@(private="file")
num :: proc(v: json.Value) -> f64 {
    #partial switch x in v {
    case json.Integer: return f64(x)
    case json.Float: return x
    }
    return 0
}

@(private="file")
node_pos_x :: proc(snap: json.Object, index: int) -> f64 {
    nodes, _ := snap["nodes"].(json.Array)
    return num(nodes[index].(json.Object)["transform"].(json.Object)["pos"].(json.Array)[0])
}

@(private="file")
oracle_of :: proc(resp: json.Object) -> json.Object { o, _ := result_of(resp)["oracle"].(json.Object); return o }

// Two unit nodes (AABB half-extent 0.4): A (id 1) at the origin, B (id 2) at x = 3.
@(private="file")
two_nodes :: proc(t: ^testing.T, p: ^engine.Ed_Proto) {
    testing.expect(t, engine.ed_proto_init(p, "."))
    r, _ := proto_send(t, p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"A"}}`)
    testing.expect(t, ok_of(r))
    r, _ = proto_send(t, p, `{"id":2,"op":"apply","cmd":{"op":"create_node","name":"B","pos":[3,0,0]}}`)
    testing.expect(t, ok_of(r))
}

@(test)
test_editor_proposal_quarantine :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    two_nodes(t, &p)
    defer engine.ed_proto_destroy(&p)

    before := snapshot(t, &p)
    rev := before["revision"].(json.Integer)
    depth := before["history"].(json.Object)["depth"].(json.Integer)
    testing.expect(t, is_null(before["proposal"]), "proposal should be null")

    resp, events := proto_send(t, &p, `{"id":3,"op":"proposal_stage","issuer":"partner","label":"Move A","cmds":[{"op":"set_transform","target":1,"pos":[-6,0,0]}]}`)
    testing.expect(t, ok_of(resp))
    testing.expect_value(t, len(events), 1) // no apply events: only the proposal notice
    testing.expect_value(t, events[0]["event"].(json.String), "proposal")
    testing.expect_value(t, events[0]["active"].(json.Boolean), true)
    res := result_of(resp)
    testing.expect_value(t, res["label"].(json.String), "Move A")
    testing.expect_value(t, res["issuer"].(json.String), "partner")
    previews := res["previews"].(json.Array)
    testing.expect_value(t, len(previews), 1)
    pv := previews[0].(json.Object)
    testing.expect_value(t, pv["kind"].(json.String), "set_transform")
    testing.expect_value(t, num(pv["before"].(json.Object)["pos"].(json.Array)[0]), 0)
    testing.expect_value(t, num(pv["after"].(json.Object)["pos"].(json.Array)[0]), -6)
    // missing scale on the wire means unit scale, as for apply
    testing.expect_value(t, num(pv["after"].(json.Object)["scale"].(json.Array)[1]), 1)

    after := snapshot(t, &p)
    testing.expect_value(t, after["revision"].(json.Integer), rev)
    testing.expect_value(t, after["history"].(json.Object)["depth"].(json.Integer), depth)
    testing.expect_value(t, node_pos_x(after, 0), 0)
    _, has_proposal := after["proposal"].(json.Object)
    testing.expect(t, has_proposal, "snapshot.proposal should be an object while staged")

    // a refused command stages nothing and keeps the earlier proposal
    resp, _ = proto_send(t, &p, `{"id":4,"op":"proposal_stage","cmds":[{"op":"rename","target":99,"name":"x"}]}`)
    testing.expect_value(t, err_code(resp), "refused")
    _, still := snapshot(t, &p)["proposal"].(json.Object)
    testing.expect(t, still, "a refused stage must not drop the active proposal")
    resp, _ = proto_send(t, &p, `{"id":5,"op":"proposal_stage","cmds":[]}`)
    testing.expect_value(t, err_code(resp), "bad_request")
}

@(test)
test_editor_proposal_oracle_overlap_and_clearance :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    two_nodes(t, &p)
    defer engine.ed_proto_destroy(&p)

    // A onto B: one overlap, full 0.8 m penetration
    resp, _ := proto_send(t, &p, `{"id":3,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"pos":[3,0,0]}]}`)
    testing.expect(t, ok_of(resp))
    o := oracle_of(resp)
    testing.expect_value(t, o["ok"].(json.Boolean), false)
    overlaps := o["overlaps"].(json.Array)
    testing.expect_value(t, len(overlaps), 1)
    ov := overlaps[0].(json.Object)
    testing.expect_value(t, ov["a"].(json.Integer), 1)
    testing.expect_value(t, ov["b"].(json.Integer), 2)
    testing.expect(t, num(ov["penetration_m"]) > 0, "penetration must be positive")

    // A to x = 0.2: gap to B is 3 - 0.2 - 0.8 = 2.0 m, below the 5 m asked for
    resp, _ = proto_send(t, &p, `{"id":4,"op":"proposal_stage","min_clearance_m":5,"cmds":[{"op":"set_transform","target":1,"pos":[0.2,0,0]}]}`)
    o = oracle_of(resp)
    testing.expect_value(t, len(o["overlaps"].(json.Array)), 0)
    testing.expectf(t, abs(num(o["min_clearance_m"]) - 2.0) < 1e-3, "clearance %v, want 2.0", num(o["min_clearance_m"]))
    testing.expect_value(t, o["ok"].(json.Boolean), false)

    // A to x = -3: gap 6 - 0.8 = 5.2 m >= 5 m
    resp, _ = proto_send(t, &p, `{"id":5,"op":"proposal_stage","min_clearance_m":5,"cmds":[{"op":"set_transform","target":1,"pos":[-3,0,0]}]}`)
    o = oracle_of(resp)
    testing.expect(t, num(o["min_clearance_m"]) >= 5, "clearance should be at least 5 m")
    testing.expect_value(t, o["ok"].(json.Boolean), true)
    summary := o["summary"].(json.String)
    testing.expectf(t, strings.has_prefix(summary, "Preview ready"), "summary %q", summary)
}

@(test)
test_editor_proposal_apply_is_one_undo_step :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    two_nodes(t, &p)
    defer engine.ed_proto_destroy(&p)

    depth := snapshot(t, &p)["history"].(json.Object)["depth"].(json.Integer)
    resp, _ := proto_send(t, &p, `{"id":3,"op":"proposal_stage","issuer":"partner","label":"Build camp","cmds":[` +
        `{"op":"create_node","name":"Tent","pos":[0,0,9]},` +
        `{"op":"set_transform","target":1,"pos":[-5,0,0]},` +
        `{"op":"rename","target":2,"name":"Watchtower"}]}`)
    testing.expect(t, ok_of(resp))
    previews := result_of(resp)["previews"].(json.Array)
    testing.expect_value(t, len(previews), 3)
    testing.expect_value(t, previews[0].(json.Object)["kind"].(json.String), "create_node")
    testing.expect_value(t, previews[0].(json.Object)["id"].(json.Integer), 3) // the id it will get

    // applied by a ui request, but recorded under the proposal's issuer
    events: []json.Object
    resp, events = proto_send(t, &p, `{"id":4,"op":"proposal_apply"}`)
    testing.expect(t, ok_of(resp))
    applies := 0
    for e in events {
        if e["event"].(json.String) == "apply" {
            applies += 1
            testing.expect_value(t, e["issuer"].(json.String), "partner")
        }
    }
    testing.expect_value(t, applies, 3)
    testing.expect_value(t, events[len(events) - 1]["event"].(json.String), "proposal")
    h := history_of(resp)
    testing.expect_value(t, h["depth"].(json.Integer), depth + 1)
    testing.expect_value(t, h["undo_label"].(json.String), "Build camp")
    testing.expect_value(t, h["undo_issuer"].(json.String), "partner")

    snap := snapshot(t, &p)
    testing.expect(t, is_null(snap["proposal"]), "proposal should be null")
    nodes := snap["nodes"].(json.Array)
    testing.expect_value(t, len(nodes), 3)
    testing.expect_value(t, node_pos_x(snap, 0), -5)
    testing.expect_value(t, nodes[1].(json.Object)["name"].(json.String), "Watchtower")

    // one undo reverts all three
    resp, events = proto_send(t, &p, `{"id":5,"op":"undo"}`)
    testing.expect(t, ok_of(resp))
    testing.expect_value(t, len(events), 3)
    snap = snapshot(t, &p)
    nodes = snap["nodes"].(json.Array)
    testing.expect_value(t, len(nodes), 2)
    testing.expect_value(t, node_pos_x(snap, 0), 0)
    testing.expect_value(t, nodes[1].(json.Object)["name"].(json.String), "B")

    // nothing staged any more
    resp, _ = proto_send(t, &p, `{"id":6,"op":"proposal_apply"}`)
    testing.expect_value(t, err_code(resp), "refused")
}

@(test)
test_editor_proposal_discard_and_stale :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    two_nodes(t, &p)
    defer engine.ed_proto_destroy(&p)

    before := snapshot(t, &p)
    proto_send(t, &p, `{"id":3,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"pos":[1,0,0]}]}`)
    resp, events := proto_send(t, &p, `{"id":4,"op":"proposal_discard"}`)
    testing.expect(t, ok_of(resp))
    testing.expect_value(t, len(events), 1)
    testing.expect_value(t, events[0]["active"].(json.Boolean), false)
    after := snapshot(t, &p)
    testing.expect(t, is_null(after["proposal"]), "proposal should be null")
    testing.expect_value(t, after["revision"].(json.Integer), before["revision"].(json.Integer))
    testing.expect_value(t, after["history"].(json.Object)["depth"].(json.Integer), before["history"].(json.Object)["depth"].(json.Integer))
    testing.expect_value(t, after["history"].(json.Object)["cursor"].(json.Integer), before["history"].(json.Object)["cursor"].(json.Integer))

    // a document change after staging makes the proposal stale
    proto_send(t, &p, `{"id":5,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"pos":[1,0,0]}]}`)
    proto_send(t, &p, `{"id":6,"op":"undo"}`)
    resp, _ = proto_send(t, &p, `{"id":7,"op":"proposal_apply"}`)
    testing.expect_value(t, err_code(resp), "refused")

    // new drops it
    proto_send(t, &p, `{"id":8,"op":"proposal_stage","cmds":[{"op":"create_node","name":"X"}]}`)
    proto_send(t, &p, `{"id":9,"op":"new"}`)
    testing.expect(t, is_null(snapshot(t, &p)["proposal"]), "proposal should be null")

    // hello lists the new ops
    resp, _ = proto_send(t, &p, `{"id":10,"op":"hello","protocol":1}`)
    ops := result_of(resp)["ops"].(json.Array)
    found := 0
    for op in ops {
        switch op.(json.String) {
        case "proposal_stage", "proposal_apply", "proposal_discard": found += 1
        }
    }
    testing.expect_value(t, found, 3)
}

@(private="file")
has_pair :: proc(overlaps: json.Array, a, b: i64) -> bool {
    for v in overlaps {
        o := v.(json.Object)
        x := o["a"].(json.Integer)
        y := o["b"].(json.Integer)
        if (x == a && y == b) || (x == b && y == a) { return true }
    }
    return false
}

// Moving a parent moves its children: they are checked too, but children that
// move together are not judged against each other.
@(test)
test_editor_proposal_oracle_checks_children :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    two_nodes(t, &p)
    defer engine.ed_proto_destroy(&p)

    // C (id 3) and D (id 4) under A: world x = 2, gap 0.2 m to B; they overlap each other already
    r, _ := proto_send(t, &p, `{"id":3,"op":"apply","cmd":{"op":"create_node","name":"C","parent":1,"pos":[2,0,0]}}`)
    testing.expect(t, ok_of(r))
    r, _ = proto_send(t, &p, `{"id":4,"op":"apply","cmd":{"op":"create_node","name":"D","parent":1,"pos":[2,0,0.5]}}`)
    testing.expect(t, ok_of(r))

    // A to x = 0.5: A itself stays clear of B, its children are pushed into it
    resp, _ := proto_send(t, &p, `{"id":5,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"pos":[0.5,0,0]}]}`)
    testing.expect(t, ok_of(resp))
    o := oracle_of(resp)
    testing.expect_value(t, o["ok"].(json.Boolean), false)
    overlaps := o["overlaps"].(json.Array)
    testing.expect_value(t, len(overlaps), 2)
    testing.expect(t, has_pair(overlaps, 3, 2), "child C should overlap B")
    testing.expect(t, has_pair(overlaps, 4, 2), "child D should overlap B")
    testing.expect(t, !has_pair(overlaps, 3, 4), "children that move together are not compared")

    // moving A away keeps everything clear
    resp, _ = proto_send(t, &p, `{"id":6,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"pos":[-4,0,0]}]}`)
    testing.expect_value(t, oracle_of(resp)["ok"].(json.Boolean), true)

    // previews carry the parent: a node created under A
    resp, _ = proto_send(t, &p, `{"id":7,"op":"proposal_stage","cmds":[{"op":"create_node","name":"E","parent":1,"pos":[0,5,0]}]}`)
    pv := result_of(resp)["previews"].(json.Array)[0].(json.Object)
    testing.expect_value(t, pv["parent"].(json.Integer), 1)
}

// A proposal that fails the oracle is refused unless the request forces it.
@(test)
test_editor_proposal_apply_refuses_failed_oracle :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    two_nodes(t, &p)
    defer engine.ed_proto_destroy(&p)

    depth := snapshot(t, &p)["history"].(json.Object)["depth"].(json.Integer)
    resp, _ := proto_send(t, &p, `{"id":3,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"pos":[3,0,0]}]}`)
    testing.expect_value(t, oracle_of(resp)["ok"].(json.Boolean), false)

    resp, _ = proto_send(t, &p, `{"id":4,"op":"proposal_apply"}`)
    testing.expect_value(t, err_code(resp), "oracle_failed")
    snap := snapshot(t, &p)
    _, still := snap["proposal"].(json.Object)
    testing.expect(t, still, "a refused apply keeps the proposal")
    testing.expect_value(t, node_pos_x(snap, 0), 0)
    testing.expect_value(t, snap["history"].(json.Object)["depth"].(json.Integer), depth)

    resp, _ = proto_send(t, &p, `{"id":5,"op":"proposal_apply","force":true}`)
    testing.expect(t, ok_of(resp))
    snap = snapshot(t, &p)
    testing.expect(t, is_null(snap["proposal"]), "proposal should be null")
    testing.expect_value(t, node_pos_x(snap, 0), 3)
}

// bounds_min / bounds_max boxes (the ones Studio and the live link use) are
// honoured; aggregate and oracle_ignore nodes are never judged.
@(test)
test_editor_proposal_oracle_bounds_and_ignored :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    two_nodes(t, &p)
    defer engine.ed_proto_destroy(&p)

    // B (id 2, x = 3) becomes a 5 m tall pole: node-local box y 0..5
    r, _ := proto_send(t, &p, `{"id":3,"op":"apply","cmd":{"op":"set_prop","target":2,"key":"bounds_min","vtype":"vec3","v":[-0.1,0,-0.1]}}`)
    testing.expect(t, ok_of(r))
    r, _ = proto_send(t, &p, `{"id":4,"op":"apply","cmd":{"op":"set_prop","target":2,"key":"bounds_max","vtype":"vec3","v":[0.1,5,0.1]}}`)
    testing.expect(t, ok_of(r))

    // A at (3, 4, 0) hits the pole's top (the default cube would end at y = 0.4)
    resp, _ := proto_send(t, &p, `{"id":5,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"pos":[3,4,0]}]}`)
    o := oracle_of(resp)
    testing.expect_value(t, o["ok"].(json.Boolean), false)
    testing.expect(t, has_pair(o["overlaps"].(json.Array), 1, 2), "A should overlap the pole")
    // the box is node-local: A at (3, -1, 0) is under the pole, 0.6 m clear of it
    resp, _ = proto_send(t, &p, `{"id":6,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"pos":[3,-1,0]}]}`)
    o = oracle_of(resp)
    testing.expect_value(t, o["ok"].(json.Boolean), true)
    testing.expectf(t, abs(num(o["min_clearance_m"]) - 0.6) < 1e-3, "clearance %v, want 0.6", num(o["min_clearance_m"]))

    // terrain-like (oracle_ignore) and aggregate nodes are not judged
    r, _ = proto_send(t, &p, `{"id":7,"op":"apply","cmd":{"op":"set_prop","target":2,"key":"oracle_ignore","vtype":"bool","b":true}}`)
    testing.expect(t, ok_of(r))
    resp, _ = proto_send(t, &p, `{"id":8,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"pos":[3,4,0]}]}`)
    testing.expect_value(t, oracle_of(resp)["ok"].(json.Boolean), true)
    resp, _ = proto_send(t, &p, `{"id":9,"op":"proposal_stage","cmds":[` +
        `{"op":"create_node","name":"Trees 0,0","pos":[3,4,0]},` +
        `{"op":"set_prop","target":3,"key":"aggregate","vtype":"bool","b":true},` +
        `{"op":"set_prop","target":3,"key":"bounds_min","vtype":"vec3","v":[-30,0,-30]},` +
        `{"op":"set_prop","target":3,"key":"bounds_max","vtype":"vec3","v":[30,20,30]}]}`)
    testing.expect_value(t, len(oracle_of(resp)["overlaps"].(json.Array)), 0)
}

// Rotation follows Studio's convention (R = Ry * Rx * Rz, rot_deg = [pitch, yaw, roll]);
// cameras and lights are not judged.
@(test)
test_editor_proposal_oracle_rotation_and_non_solid :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    two_nodes(t, &p)
    defer engine.ed_proto_destroy(&p)

    // A (id 1) becomes a pole: node-local box y 0..5
    r, _ := proto_send(t, &p, `{"id":3,"op":"apply","cmd":{"op":"set_prop","target":1,"key":"bounds_min","vtype":"vec3","v":[-0.1,0,-0.1]}}`)
    testing.expect(t, ok_of(r))
    r, _ = proto_send(t, &p, `{"id":4,"op":"apply","cmd":{"op":"set_prop","target":1,"key":"bounds_max","vtype":"vec3","v":[0.1,5,0.1]}}`)
    testing.expect(t, ok_of(r))
    // B (id 2) moves to z = +3 on the ground
    r, _ = proto_send(t, &p, `{"id":5,"op":"apply","cmd":{"op":"set_transform","target":2,"pos":[0,0,3]}}`)
    testing.expect(t, ok_of(r))

    // upright the pole misses B: clearance = 3 - 0.1 - 0.4
    resp, _ := proto_send(t, &p, `{"id":6,"op":"proposal_stage","cmds":[{"op":"rename","target":1,"name":"Pole"}]}`)
    o := oracle_of(resp)
    testing.expect_value(t, o["ok"].(json.Boolean), true)
    testing.expectf(t, abs(num(o["min_clearance_m"]) - 2.5) < 1e-3, "clearance %v, want 2.5", num(o["min_clearance_m"]))

    // pitched 90 degrees it lies along +z (y -> +z) and runs into B
    resp, _ = proto_send(t, &p, `{"id":7,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"rot_deg":[90,0,0]}]}`)
    o = oracle_of(resp)
    testing.expect_value(t, o["ok"].(json.Boolean), false)
    testing.expect(t, has_pair(o["overlaps"].(json.Array), 1, 2), "the pitched pole should hit B")
    // pitched -90 it lies along -z, away from B
    resp, _ = proto_send(t, &p, `{"id":8,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"rot_deg":[-90,0,0]}]}`)
    testing.expect_value(t, oracle_of(resp)["ok"].(json.Boolean), true)
    // yaw 90 then pitch 90: Ry(90) * (0,0,1) = (1,0,0), so it lies along +x, away from B
    resp, _ = proto_send(t, &p, `{"id":9,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"rot_deg":[90,90,0]}]}`)
    testing.expect_value(t, oracle_of(resp)["ok"].(json.Boolean), true)

    // a rotated parent carries its child: C under a parent yawed 90 at local x = 3 ends up at z = -3
    r, _ = proto_send(t, &p, `{"id":10,"op":"apply","cmd":{"op":"create_node","name":"Rig","pos":[0,0,6]}}`)
    testing.expect(t, ok_of(r))
    r, _ = proto_send(t, &p, `{"id":11,"op":"apply","cmd":{"op":"create_node","name":"C","parent":3,"pos":[3,0,0]}}`)
    testing.expect(t, ok_of(r))
    resp, _ = proto_send(t, &p, `{"id":12,"op":"proposal_stage","cmds":[{"op":"set_transform","target":3,"pos":[0,0,6],"rot_deg":[0,90,0]}]}`)
    o = oracle_of(resp)
    testing.expect_value(t, o["ok"].(json.Boolean), false)
    testing.expect(t, has_pair(o["overlaps"].(json.Array), 4, 2), "the child at (0,0,3) should hit B")

    // cameras and lights are not solid
    resp, _ = proto_send(t, &p, `{"id":13,"op":"proposal_stage","cmds":[` +
        `{"op":"create_node","name":"Camera","pos":[0,0,3]},` +
        `{"op":"set_prop","target":5,"key":"fov_y_deg","vtype":"float","f":60},` +
        `{"op":"create_node","name":"Lamp","pos":[0,0,3]},` +
        `{"op":"set_prop","target":6,"key":"light","vtype":"string","s":"point"}]}`)
    testing.expect_value(t, len(oracle_of(resp)["overlaps"].(json.Array)), 0)
}

// Previews carry the node-local box the oracle used, including bounds set by the proposal itself.
@(test)
test_editor_proposal_preview_box :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    two_nodes(t, &p)
    defer engine.ed_proto_destroy(&p)

    resp, _ := proto_send(t, &p, `{"id":3,"op":"proposal_stage","cmds":[` +
        `{"op":"create_node","name":"Hut","pos":[0,0,9]},` +
        `{"op":"set_prop","target":3,"key":"bounds","vtype":"vec3","v":[2,1.5,-3]},` +
        `{"op":"rename","target":1,"name":"A2"}]}`)
    testing.expect(t, ok_of(resp))
    previews := result_of(resp)["previews"].(json.Array)
    hut := previews[0].(json.Object)
    testing.expect_value(t, num(hut["box_min"].(json.Array)[2]), -3)
    testing.expect_value(t, num(hut["box_max"].(json.Array)[1]), 1.5)
    a := previews[1].(json.Object)
    testing.expectf(t, abs(num(a["box_max"].(json.Array)[0]) - 0.4) < 1e-6, "default box half %v, want 0.4", num(a["box_max"].(json.Array)[0]))
}

// An overlap that already existed is only reported when the change makes it deeper.
@(test)
test_editor_proposal_oracle_existing_overlap :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    two_nodes(t, &p)
    defer engine.ed_proto_destroy(&p)

    // a rider (A) sitting in its horse (B): already 0.5 m deep
    r, _ := proto_send(t, &p, `{"id":3,"op":"apply","cmd":{"op":"set_transform","target":1,"pos":[2.7,0,0]}}`)
    testing.expect(t, ok_of(r))

    // sliding out a little keeps it overlapping but shallower: not this change's fault
    resp, _ := proto_send(t, &p, `{"id":4,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"pos":[2.5,0,0]}]}`)
    testing.expect_value(t, oracle_of(resp)["ok"].(json.Boolean), true)
    // renaming it does not change the overlap either
    resp, _ = proto_send(t, &p, `{"id":5,"op":"proposal_stage","cmds":[{"op":"rename","target":1,"name":"Rider"}]}`)
    testing.expect_value(t, oracle_of(resp)["ok"].(json.Boolean), true)
    // pushing it deeper is reported
    resp, _ = proto_send(t, &p, `{"id":6,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"pos":[3,0,0]}]}`)
    o := oracle_of(resp)
    testing.expect_value(t, o["ok"].(json.Boolean), false)
    testing.expect(t, has_pair(o["overlaps"].(json.Array), 1, 2), "a deeper overlap should be reported")
}

// Moving a folder of thousands of nodes stays fast (boxes are computed once per node).
@(test)
test_editor_proposal_oracle_large_folder :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, "."))
    defer engine.ed_proto_destroy(&p)
    folder, _ := engine.ed_create_node(&p.ed, 0, "Buildings")
    for i in 0 ..< 3000 {
        engine.ed_create_node(&p.ed, folder, "House", {pos = {f32(i % 60) * 3, 0, f32(i / 60) * 3}, scale = {1, 1, 1}})
    }
    for i in 0 ..< 400 {
        engine.ed_create_node(&p.ed, 0, "Tree", {pos = {f32(i % 20) * 9 + 1.5, 0, -10 - f32(i / 20) * 3}, scale = {1, 1, 1}})
    }
    start := time.tick_now()
    resp, _ := proto_send(t, &p, `{"id":1,"op":"proposal_stage","cmds":[{"op":"set_transform","target":1,"pos":[0,0,-1]}]}`)
    took := time.tick_since(start)
    testing.expect(t, ok_of(resp))
    testing.expect_value(t, oracle_of(resp)["ok"].(json.Boolean), true)
    testing.expectf(t, time.duration_seconds(took) < 5, "staging took %v", took)
}
