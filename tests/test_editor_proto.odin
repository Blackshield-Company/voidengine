package voidengine_test

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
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
snapshot_nodes :: proc(t: ^testing.T, p: ^engine.Ed_Proto) -> json.Array {
    resp, _ := proto_send(t, p, `{"id":900,"op":"snapshot"}`)
    n, _ := result_of(resp)["nodes"].(json.Array)
    return n
}

@(test)
test_editor_proto_apply_undo_redo_events :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, "."))
    defer engine.ed_proto_destroy(&p)

    resp, events := proto_send(t, &p, `{"id":1,"op":"hello","protocol":1}`)
    testing.expect(t, ok_of(resp))
    testing.expect_value(t, result_of(resp)["protocol"].(json.Integer), engine.ED_PROTO_VERSION)

    resp, events = proto_send(t, &p, `{"id":2,"op":"apply","cmd":{"op":"create_node","name":"Keep","pos":[1,0,2]},"label":"Create Keep"}`)
    testing.expect(t, ok_of(resp))
    testing.expect_value(t, resp["id"].(json.Integer), 2)
    testing.expect_value(t, result_of(resp)["target"].(json.Integer), 1)
    testing.expect_value(t, len(events), 1)
    testing.expect_value(t, events[0]["event"].(json.String), "apply")
    testing.expect_value(t, events[0]["issuer"].(json.String), "ui")
    testing.expect_value(t, history_of(resp)["undo_label"].(json.String), "Create Keep")

    // missing scale on the wire means unit scale
    nodes := snapshot_nodes(t, &p)
    tf := nodes[0].(json.Object)["transform"].(json.Object)
    testing.expect_value(t, tf["scale"].(json.Array)[1].(json.Integer), 1)

    resp, events = proto_send(t, &p, `{"id":3,"op":"apply","issuer":"script","cmd":{"op":"rename","target":1,"name":"Preceptory"}}`)
    testing.expect_value(t, events[0]["issuer"].(json.String), "script")
    testing.expect_value(t, history_of(resp)["undo_issuer"].(json.String), "script")
    resp, events = proto_send(t, &p, `{"id":4,"op":"undo"}`)
    testing.expect(t, ok_of(resp))
    testing.expect_value(t, len(events), 1)
    testing.expect_value(t, events[0]["event"].(json.String), "undo")
    testing.expect_value(t, history_of(resp)["redo_label"].(json.String), "Rename")
    testing.expect_value(t, history_of(resp)["redo_issuer"].(json.String), "script")
    testing.expect_value(t, history_of(resp)["undo_issuer"].(json.String), "ui")
    testing.expect_value(t, snapshot_nodes(t, &p)[0].(json.Object)["name"].(json.String), "Keep")
    resp, events = proto_send(t, &p, `{"id":5,"op":"redo"}`)
    testing.expect_value(t, events[0]["event"].(json.String), "redo")
    testing.expect_value(t, snapshot_nodes(t, &p)[0].(json.Object)["name"].(json.String), "Preceptory")

    // nothing left to redo
    resp, _ = proto_send(t, &p, `{"id":6,"op":"redo"}`)
    testing.expect(t, !ok_of(resp))
    testing.expect_value(t, err_code(resp), "empty_history")
}

@(test)
test_editor_proto_merge_group_and_selection :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    engine.ed_proto_init(&p, ".")
    defer engine.ed_proto_destroy(&p)
    proto_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"Banner"}}`)
    // one drag gesture: three moves, one merge key, then commit
    for x in 1 ..= 3 {
        resp, _ := proto_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"apply","cmd":{{"op":"set_transform","target":1,"pos":[%d,0,0],"merge_key":42}}}}`, 10 + x, x))
        testing.expect(t, ok_of(resp))
    }
    resp, _ := proto_send(t, &p, `{"id":20,"op":"commit_merge"}`)
    testing.expect_value(t, history_of(resp)["depth"].(json.Integer), 2)
    proto_send(t, &p, `{"id":21,"op":"undo"}`)
    pos := snapshot_nodes(t, &p)[0].(json.Object)["transform"].(json.Object)["pos"].(json.Array)
    testing.expect_value(t, pos[0].(json.Integer), 0)

    // group: two creates, one step
    proto_send(t, &p, `{"id":30,"op":"begin_group","label":"Build camp"}`)
    resp, _ = proto_send(t, &p, `{"id":31,"op":"undo"}`)
    testing.expect_value(t, err_code(resp), "group_open")
    proto_send(t, &p, `{"id":32,"op":"apply","cmd":{"op":"create_node","name":"Tent"}}`)
    proto_send(t, &p, `{"id":33,"op":"apply","cmd":{"op":"create_node","name":"Fire"}}`)
    resp, _ = proto_send(t, &p, `{"id":34,"op":"end_group"}`)
    testing.expect_value(t, history_of(resp)["undo_label"].(json.String), "Build camp")
    resp, _ = proto_send(t, &p, `{"id":35,"op":"end_group"}`)
    testing.expect_value(t, err_code(resp), "no_group")

    // selection is editor state: not undoable, unknown ids dropped, pruned when nodes go away
    events: []json.Object
    resp, events = proto_send(t, &p, `{"id":40,"op":"select","ids":[2,3,99]}`)
    testing.expect_value(t, len(result_of(resp)["selection"].(json.Array)), 2)
    testing.expect_value(t, events[0]["event"].(json.String), "selection")
    resp, _ = proto_send(t, &p, `{"id":41,"op":"snapshot"}`)
    testing.expect_value(t, history_of(resp)["undo_label"].(json.String), "Build camp")
    resp, events = proto_send(t, &p, `{"id":42,"op":"undo"}`)
    testing.expect_value(t, len(events), 2)
    resp, _ = proto_send(t, &p, `{"id":43,"op":"snapshot"}`)
    testing.expect_value(t, len(result_of(resp)["selection"].(json.Array)), 0)
    testing.expect_value(t, len(result_of(resp)["nodes"].(json.Array)), 1)
}

@(test)
test_editor_proto_errors :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    engine.ed_proto_init(&p, ".")
    defer engine.ed_proto_destroy(&p)
    resp, _ := proto_send(t, &p, `{"id":1,"op":`)
    testing.expect_value(t, err_code(resp), "bad_json")
    testing.expect(t, resp["id"].(json.Null) == nil)
    resp, _ = proto_send(t, &p, `[1,2]`)
    testing.expect_value(t, err_code(resp), "bad_request")
    resp, _ = proto_send(t, &p, `{"op":"snapshot"}`)
    testing.expect_value(t, err_code(resp), "bad_request")
    resp, _ = proto_send(t, &p, `{"id":2,"op":"fly"}`)
    testing.expect_value(t, err_code(resp), "unknown_op")
    testing.expect_value(t, resp["id"].(json.Integer), 2)
    resp, _ = proto_send(t, &p, `{"id":3,"op":"apply","cmd":{"op":"teleport"}}`)
    testing.expect_value(t, err_code(resp), "bad_request")
    resp, _ = proto_send(t, &p, `{"id":4,"op":"apply","issuer":"mallory","cmd":{"op":"create_node"}}`)
    testing.expect_value(t, err_code(resp), "bad_request")
    resp, _ = proto_send(t, &p, `{"id":5,"op":"apply","cmd":{"op":"create_node","name":7}}`)
    testing.expect_value(t, err_code(resp), "bad_request")
    resp, _ = proto_send(t, &p, `{"id":6,"op":"undo"}`)
    testing.expect_value(t, err_code(resp), "empty_history")

    // refused edits: no event, nothing recorded
    proto_send(t, &p, `{"id":7,"op":"apply","cmd":{"op":"create_node","name":"A"}}`)
    proto_send(t, &p, `{"id":8,"op":"apply","cmd":{"op":"create_node","name":"B","parent":1}}`)
    events: []json.Object
    resp, events = proto_send(t, &p, `{"id":9,"op":"apply","cmd":{"op":"reparent","target":1,"parent":2}}`)
    testing.expect_value(t, err_code(resp), "refused")
    testing.expect_value(t, len(events), 0)
    msg := resp["error"].(json.Object)["message"].(json.String)
    testing.expect(t, strings.contains(msg, "under itself"))
    resp, _ = proto_send(t, &p, `{"id":10,"op":"snapshot"}`)
    testing.expect_value(t, history_of(resp)["depth"].(json.Integer), 2)

    // paths must stay inside the project and be scene files
    for bad in ([]string{"/etc/x.vscene.json", "../x.vscene.json", "a/../../x.vscene.json", "scene.txt", ""}) {
        resp, _ = proto_send(t, &p, fmt.tprintf(`{{"id":11,"op":"save","path":%q}}`, bad))
        testing.expectf(t, err_code(resp) == "bad_path", "save %q: %v", bad, err_code(resp))
    }
    resp, _ = proto_send(t, &p, `{"id":12,"op":"load","path":"missing/none.vscene.json"}`)
    testing.expect_value(t, err_code(resp), "io")
}

// The nodes+assets text of a snapshot, byte for byte.
@(private="file")
raw_document :: proc(p: ^engine.Ed_Proto) -> string {
    lines := engine.ed_proto_handle(p, `{"id":901,"op":"snapshot"}`)
    line := lines[len(lines) - 1]
    start := strings.index(line, `"nodes":`)
    end := strings.index(line, `,"selection":`)
    if start < 0 || end < start { return "" }
    return line[start:end]
}

@(test)
test_editor_proto_save_load_roundtrip :: proc(t: ^testing.T) {
    dir, derr := os.make_directory_temp("", "edproto-*", context.temp_allocator)
    testing.expect(t, derr == nil)
    defer os.remove_all(dir)
    p: engine.Ed_Proto
    engine.ed_proto_init(&p, dir)
    defer engine.ed_proto_destroy(&p)
    proto_send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"Keep","pos":[1.25,0,-3],"rot_deg":[0,90,0],"scale":[2,2,2]}}`)
    proto_send(t, &p, `{"id":2,"op":"apply","cmd":{"op":"create_node","name":"Scrap"}}`)
    proto_send(t, &p, `{"id":3,"op":"apply","cmd":{"op":"create_node","name":"Gate \"east\"","parent":1}}`)
    proto_send(t, &p, `{"id":4,"op":"apply","cmd":{"op":"delete_node","target":2}}`) // leaves an id gap
    proto_send(t, &p, `{"id":5,"op":"apply","cmd":{"op":"set_prop","target":3,"key":"open","vtype":"bool","b":true}}`)
    proto_send(t, &p, `{"id":6,"op":"apply","cmd":{"op":"set_prop","target":3,"key":"guards","vtype":"int","i":4}}`)
    proto_send(t, &p, `{"id":7,"op":"apply","cmd":{"op":"set_prop","target":3,"key":"height","vtype":"float","f":3.5}}`)
    proto_send(t, &p, `{"id":8,"op":"apply","cmd":{"op":"set_prop","target":3,"key":"banner","vtype":"string","s":"oath\nred"}}`)
    proto_send(t, &p, `{"id":9,"op":"apply","cmd":{"op":"set_prop","target":3,"key":"tint","vtype":"vec3","v":[0.75,0.07,0.12]}}`)
    proto_send(t, &p, `{"id":10,"op":"apply","cmd":{"op":"asset_add","name":"assets/keep.glb","key":"model"}}`)
    before := raw_document(&p)

    resp, events := proto_send(t, &p, `{"id":12,"op":"save","path":"scenes/main.vscene.json"}`)
    testing.expectf(t, ok_of(resp), "save failed: %v", resp)
    testing.expect_value(t, events[0]["event"].(json.String), "saved")
    resp, _ = proto_send(t, &p, `{"id":13,"op":"snapshot"}`)
    testing.expect(t, !result_of(resp)["dirty"].(json.Boolean))

    proto_send(t, &p, `{"id":14,"op":"new"}`)
    testing.expect_value(t, len(snapshot_nodes(t, &p)), 0)
    resp, events = proto_send(t, &p, `{"id":15,"op":"load","path":"scenes/main.vscene.json"}`)
    testing.expectf(t, ok_of(resp), "load failed: %v", resp)
    testing.expect_value(t, events[0]["event"].(json.String), "reset")
    testing.expect_value(t, raw_document(&p), before)
    testing.expect_value(t, result_of(resp)["path"].(json.String), "scenes/main.vscene.json")
    testing.expect(t, !history_of(resp)["can_undo"].(json.Boolean))

    // ids survive: the next create gets a fresh id, the gap stays dead, edits resolve
    resp, _ = proto_send(t, &p, `{"id":16,"op":"apply","cmd":{"op":"create_node","name":"Well"}}`)
    testing.expect_value(t, result_of(resp)["target"].(json.Integer), 4)
    resp, _ = proto_send(t, &p, `{"id":17,"op":"apply","cmd":{"op":"rename","target":2,"name":"ghost"}}`)
    testing.expect_value(t, err_code(resp), "refused")
    // a plain save writes to the current path and keeps it (Ctrl+S, twice)
    for _ in 0 ..< 2 {
        resp, events = proto_send(t, &p, `{"id":18,"op":"save"}`)
        testing.expectf(t, ok_of(resp), "plain save failed: %v", resp)
        testing.expect_value(t, result_of(resp)["path"].(json.String), "scenes/main.vscene.json")
        testing.expect_value(t, events[0]["path"].(json.String), "scenes/main.vscene.json")
        resp, _ = proto_send(t, &p, `{"id":13,"op":"snapshot"}`)
        testing.expect_value(t, result_of(resp)["path"].(json.String), "scenes/main.vscene.json")
        testing.expect(t, !result_of(resp)["dirty"].(json.Boolean))
    }

    // a broken file is refused and leaves the document alone
    bad := []string{
        `{"format":"void.scene","version":1,"nodes":[{"id":1,"parent":2,"name":"a"},{"id":2,"parent":1,"name":"b"}]}`,
        `{"format":"void.scene","version":1,"nodes":[{"id":1,"parent":5,"name":"a"}]}`,
        `{"format":"void.scene","version":99,"nodes":[]}`,
        `{"format":"void.scene","version":1,"nodes":[{"id":1,"parent":0,"name":"a","props":[{"key":"x","type":"int","value":"7"}]}]}`,
        `{"format":"void.scene","version":1,"nodes":[{"id":1,"parent":0,"name":"a"},{"id":1,"parent":0,"name":"b"}]}`,
        `not json`,
    }
    for text, i in bad {
        path := fmt.tprintf("%s/bad%d.vscene.json", dir, i)
        testing.expect(t, os.write_entire_file(path, text) == nil)
        resp, _ = proto_send(t, &p, fmt.tprintf(`{{"id":19,"op":"load","path":"bad%d.vscene.json"}}`, i))
        testing.expectf(t, err_code(resp) == "bad_file", "bad file %d loaded: %v", i, resp)
    }
    testing.expect_value(t, len(snapshot_nodes(t, &p)), 3)
}

@(test)
test_editor_proto_plugins :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    engine.ed_proto_init(&p, ".")
    defer engine.ed_proto_destroy(&p)
    resp, _ := proto_send(t, &p, `{"id":1,"op":"plugins","dirs":["examples/plugins","no/such/dir","../outside"]}`)
    testing.expect(t, ok_of(resp))
    plugins := result_of(resp)["plugins"].(json.Array)
    testing.expectf(t, len(plugins) >= 1, "no plugins listed; problems %v", result_of(resp)["problems"])
    if len(plugins) < 1 { return }
    first := plugins[0].(json.Object)
    testing.expect_value(t, first["path"].(json.String), "examples/plugins/templar_tools.plugin.json")
    testing.expect_value(t, len(first["problems"].(json.Array)), 0)
    m := first["manifest"].(json.Object)
    testing.expect_value(t, m["name"].(json.String), "templar_tools")
    testing.expect_value(t, len(m["commands"].(json.Array)), 4)
    testing.expect_value(t, len(result_of(resp)["problems"].(json.Array)), 2)

    // a broken manifest reports its problems instead of failing the request
    dir, _ := os.make_directory_temp("", "edplug-*", context.temp_allocator)
    defer os.remove_all(dir)
    testing.expect(t, os.write_entire_file(fmt.tprintf("%s/bad.plugin.json", dir), `{"format": 1, "name": "Bad Name", "version": ""}`) == nil)
    testing.expect(t, os.write_entire_file(fmt.tprintf("%s/ignored.json", dir), `{}`) == nil)
    q: engine.Ed_Proto
    engine.ed_proto_init(&q, dir)
    defer engine.ed_proto_destroy(&q)
    resp, _ = proto_send(t, &q, `{"id":2,"op":"plugins","dirs":["."]}`)
    plugins = result_of(resp)["plugins"].(json.Array)
    testing.expectf(t, len(plugins) == 1, "expected 1 plugin in %s, got %d (problems %v)", dir, len(plugins), result_of(resp)["problems"])
    if len(plugins) == 1 { testing.expect(t, len(plugins[0].(json.Object)["problems"].(json.Array)) >= 2) }
}

// set_transforms: one step and one event per node; bad requests change nothing.
@(test)
test_editor_proto_set_transforms :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    engine.ed_proto_init(&p, ".")
    defer engine.ed_proto_destroy(&p)
    engine.ed_proto_handle(&p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"A"}}`)
    engine.ed_proto_handle(&p, `{"id":2,"op":"apply","cmd":{"op":"create_node","name":"B"}}`)
    out := engine.ed_proto_handle(&p, `{"id":3,"op":"set_transforms","label":"Move both","cmds":[{"op":"set_transform","target":1,"pos":[1,0,0]},{"op":"set_transform","target":2,"pos":[2,0,0],"scale":[3,3,3]}]}`)
    testing.expect_value(t, len(out), 3)
    testing.expect(t, strings.contains(out[len(out) - 1], `"undo_label":"Move both"`) && strings.contains(out[len(out) - 1], `"dirty":true`))
    testing.expect_value(t, engine.ed_node(&p.ed, 1).transform.scale, [3]f32{1, 1, 1})
    testing.expect_value(t, engine.ed_node(&p.ed, 2).transform.scale, [3]f32{3, 3, 3})
    steps := len(p.ed.history)
    for bad in ([][2]string{
        {`"cmds":[]`, "bad_request"},
        {`"merge_key":1`, "bad_request"},
        {`"cmds":[{"op":"rename","target":1,"name":"x"}]`, "bad_request"},
        {`"cmds":[{"op":"nonsense","target":1}]`, "bad_request"},
        {`"cmds":[{"op":"set_transform","target":1,"pos":[9,0,0]},{"op":"set_transform","target":7}]`, "refused"},
        {`"cmds":[{"op":"set_transform","target":1,"pos":[9,0,0]},{"op":"set_transform","target":1}]`, "refused"},
    }) {
        o := engine.ed_proto_handle(&p, strings.concatenate({`{"id":4,"op":"set_transforms",`, bad[0], "}"}, context.temp_allocator))
        testing.expectf(t, len(o) == 1 && strings.contains(o[0], bad[1]), "%s", bad[0])
    }
    testing.expect_value(t, len(p.ed.history), steps)
    testing.expect_value(t, engine.ed_node(&p.ed, 1).transform.pos.x, 1)
    engine.ed_proto_handle(&p, `{"id":5,"op":"undo"}`)
    testing.expect(t, engine.ed_node(&p.ed, 1).transform.pos.x == 0 && engine.ed_node(&p.ed, 2).transform.pos.x == 0)
}
