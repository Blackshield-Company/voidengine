package voidengine_test

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import engine "../src/core"
import vp "../src/plugin_sdk"

// A built-in stand-in for templar_tools (its manifest in examples/plugins):
// paint_road makes a Road with a point per selected node; set_look applies one
// node, then fails; scatter_props tries a refused request.
@(private="file")
test_plugin_run :: proc "c" (host: ^vp.Host, command, args: cstring) -> cstring {
    context = runtime.default_context()
    switch string(command) {
    case "templar.paint_road":
        nodes, sel, err := vp.snapshot(host)
        if len(err) > 0 { return "snapshot failed" }
        road, aerr := vp.apply(host, `"op":"create_node","parent":0,"name":"Road"`)
        if len(aerr) > 0 { return "create failed" }
        for id in sel {
            for &n in nodes {
                if n.id != id { continue }
                _, e := vp.apply(host, fmt.tprintf(`"op":"create_node","parent":%d,"name":"P %s","pos":[%f,%f,%f]`, road, n.name, n.pos.x, n.pos.y, n.pos.z))
                if len(e) > 0 { return "point failed" }
            }
        }
        vp.log(host, "road with %d points", len(sel))
        return nil
    case "templar.set_look":
        vp.apply(host, `"op":"create_node","parent":0,"name":"Half done"`)
        return "no bake_lighting node to set"
    case "templar.scatter_props":
        _, err := vp.request(host, `{"op":"undo"}`)
        return strings.clone_to_cstring(err == "" ? "undo was allowed" : fmt.tprintf("refused: %s", err), context.temp_allocator)
    }
    return "unknown"
}

@(test)
test_editor_plugin_run :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, "."), "init")
    defer engine.ed_proto_destroy(&p)
    engine.ed_plugin_register(&p, "templar_tools", test_plugin_run)
    send :: proc(p: ^engine.Ed_Proto, line: string) -> (resp: json.Object, events: int) {
        lines := engine.ed_proto_handle(p, line)
        v, _ := json.parse_string(lines[len(lines) - 1], json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
        resp, _ = v.(json.Object)
        return resp, len(lines) - 1
    }
    ok :: proc(o: json.Object) -> bool { b, _ := o["ok"].(json.Boolean); return b }
    code :: proc(o: json.Object) -> string { e, _ := o["error"].(json.Object); c, _ := e["code"].(json.String); return c }
    alive :: proc(p: ^engine.Ed_Proto) -> int { n := 0; for &x in p.ed.nodes { if x.alive { n += 1 } }; return n }

    a, _ := send(&p, `{"id":1,"op":"apply","cmd":{"op":"create_node","parent":0,"name":"A","pos":[0,0,0]}}`)
    b, _ := send(&p, `{"id":2,"op":"apply","cmd":{"op":"create_node","parent":0,"name":"B","pos":[10,0,4]}}`)
    ida := (a["result"].(json.Object))["target"].(json.Integer)
    idb := (b["result"].(json.Object))["target"].(json.Integer)
    send(&p, fmt.tprintf(`{{"id":3,"op":"select","ids":[%d,%d]}}`, ida, idb))
    depth := len(p.ed.history)

    // success: three creates, one undo step issued by the plugin, events passed on
    r, events := send(&p, `{"id":4,"op":"plugin_run","plugin":"templar_tools","command":"templar.paint_road"}`)
    testing.expectf(t, ok(r), "paint_road: %v", r)
    testing.expect_value(t, events, 3)
    testing.expect_value(t, alive(&p), 5)
    testing.expect_value(t, len(p.ed.history), depth + 1)
    testing.expect_value(t, engine.ed_undo_label(&p.ed), "Paint road")
    testing.expect_value(t, p.issuers[len(p.issuers) - 1], "plugin")
    res := r["result"].(json.Object)
    log := res["log"].(json.Array)
    testing.expect(t, len(log) == 1 && log[0].(json.String) == "road with 2 points", "plugin log")
    for &n in p.ed.nodes {
        if n.alive && n.name == "P B" { testing.expect(t, n.transform.pos == {10, 0, 4}, "point at B") }
    }
    u, _ := send(&p, `{"id":5,"op":"undo"}`)
    testing.expect(t, ok(u) && alive(&p) == 2, "one undo removes the whole run")
    send(&p, `{"id":6,"op":"redo"}`)
    testing.expect_value(t, alive(&p), 5)

    // failure: the half-done edit is undone, and there is nothing to redo
    depth = len(p.ed.history)
    f, _ := send(&p, `{"id":7,"op":"plugin_run","plugin":"templar_tools","command":"templar.set_look"}`)
    testing.expect_value(t, code(f), "plugin_failed")
    testing.expect_value(t, alive(&p), 5)
    testing.expect_value(t, len(p.ed.history), depth)
    testing.expect(t, !engine.ed_can_redo(&p.ed), "no redo of a failed run")

    // a plugin cannot undo (or load, save, nest runs) from inside its run
    s, _ := send(&p, `{"id":8,"op":"plugin_run","plugin":"templar_tools","command":"templar.scatter_props"}`)
    testing.expect_value(t, code(s), "plugin_failed")
    e := (s["error"].(json.Object))["message"].(json.String)
    testing.expectf(t, strings.has_prefix(e, "refused: undo is not available"), "message %q", e)
    testing.expect_value(t, alive(&p), 5)

    // unknown plugin, unknown command, bad args
    x, _ := send(&p, `{"id":9,"op":"plugin_run","plugin":"nope","command":"templar.paint_road"}`)
    testing.expect_value(t, code(x), "not_found")
    y, _ := send(&p, `{"id":10,"op":"plugin_run","plugin":"templar_tools","command":"templar.fly"}`)
    testing.expect_value(t, code(y), "not_found")
    z, _ := send(&p, `{"id":11,"op":"plugin_run","plugin":"templar_tools","command":"templar.paint_road","args":[1]}`)
    testing.expect_value(t, code(z), "bad_request")
}
