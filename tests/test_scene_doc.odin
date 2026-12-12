package voidengine_test

import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import engine "../src/core"

// A level saved through the editor protocol (what Studio does) loads in a
// game: hierarchy order, world transforms with the editor's rotation
// convention, typed props and assets.
@(test)
test_scene_doc_load_from_editor_save :: proc(t: ^testing.T) {
    dir, derr := os.make_directory_temp("", "scenedoc-*", context.temp_allocator)
    testing.expect(t, derr == nil)
    defer os.remove_all(dir)
    p: engine.Ed_Proto
    engine.ed_proto_init(&p, dir)
    defer engine.ed_proto_destroy(&p)
    send(t, &p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"Chapel","pos":[10,0,-5],"rot_deg":[0,90,0],"scale":[2,2,2]}}`)
    send(t, &p, `{"id":2,"op":"apply","cmd":{"op":"create_node","name":"Altar","parent":1,"pos":[0,1,3]}}`)
    send(t, &p, `{"id":3,"op":"apply","cmd":{"op":"create_node","name":"Relic","pos":[1,2,3]}}`)
    send(t, &p, `{"id":4,"op":"apply","cmd":{"op":"set_prop","target":3,"key":"kind","vtype":"string","s":"pickup"}}`)
    send(t, &p, `{"id":5,"op":"apply","cmd":{"op":"set_prop","target":3,"key":"value","vtype":"int","i":5}}`)
    send(t, &p, `{"id":6,"op":"apply","cmd":{"op":"set_prop","target":3,"key":"spin","vtype":"float","f":1.5}}`)
    send(t, &p, `{"id":7,"op":"apply","cmd":{"op":"set_prop","target":3,"key":"glow","vtype":"vec3","v":[1,0.5,0]}}`)
    send(t, &p, `{"id":8,"op":"apply","cmd":{"op":"set_prop","target":3,"key":"once","vtype":"bool","b":true}}`)
    send(t, &p, `{"id":9,"op":"apply","cmd":{"op":"asset_add","name":"assets/chapel.glb","key":"model"}}`)
    send(t, &p, `{"id":10,"op":"save","path":"level.vscene.json"}`)

    path, _ := filepath.join({dir, "level.vscene.json"}, context.temp_allocator)
    doc, err := engine.scene_doc_load(path)
    testing.expectf(t, len(err) == 0, "load: %s", err)
    defer engine.scene_doc_destroy(&doc)
    testing.expect_value(t, len(doc.nodes), 3)
    testing.expect_value(t, doc.nodes[0].name, "Chapel")
    testing.expect_value(t, doc.nodes[1].name, "Altar") // child right after its parent
    testing.expect_value(t, doc.nodes[1].depth, 1)
    // Altar: local (0,1,3) under yaw 90 (+Z -> +X), scale 2, at (10,0,-5) -> (16, 2, -5)
    alt := engine.scene_doc_pos(&doc.nodes[1])
    testing.expectf(t, abs(alt.x - 16) < 1e-4 && abs(alt.y - 2) < 1e-4 && abs(alt.z + 5) < 1e-4, "altar at %v", alt)
    testing.expect(t, abs(engine.scene_doc_yaw(&doc.nodes[1]) - math.PI / 2) < 1e-4)
    relic := engine.scene_doc_find(&doc, "Relic")
    testing.expect(t, relic != nil)
    testing.expect_value(t, engine.scene_doc_string(relic, "kind"), "pickup")
    testing.expect_value(t, engine.scene_doc_int(relic, "value"), 5)
    testing.expect_value(t, engine.scene_doc_f32(relic, "spin"), 1.5)
    testing.expect_value(t, engine.scene_doc_vec3(relic, "glow"), [3]f32{1, 0.5, 0})
    testing.expect(t, engine.scene_doc_bool(relic, "once"))
    testing.expect_value(t, engine.scene_doc_f32(relic, "missing", 7), 7)
    testing.expect_value(t, len(doc.assets), 1)
    testing.expect_value(t, doc.assets[0].path, "assets/chapel.glb")

    _, err = engine.scene_doc_parse(`{"format":"void.scene","version":1,"nodes":[{"id":1,"parent":5,"name":"x"}]}`)
    testing.expect(t, len(err) > 0)
    _, err = engine.scene_doc_load("/nonexistent/level.vscene.json")
    testing.expect(t, len(err) > 0)
}


@(private="file")
send :: proc(t: ^testing.T, p: ^engine.Ed_Proto, line: string) {
    lines := engine.ed_proto_handle(p, line)
    testing.expectf(t, len(lines) >= 1 && strings.contains(lines[len(lines) - 1], `"ok":true`), "request failed: %s -> %v", line, lines)
}
