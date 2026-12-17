package voidengine_test

// Editor components and project kinds (src/core/editor_components.odin):
// the kinds table matches the Makefile, every kind's committed editor scene
// is what the engine builds, and every component can be placed, edited,
// validated, undone, removed, saved and loaded through the protocol.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(private="file")
cp_send :: proc(t: ^testing.T, p: ^engine.Ed_Proto, line: string, loc := #caller_location) -> json.Object {
    lines := engine.ed_proto_handle(p, line)
    testing.expect(t, len(lines) >= 1, "no response line", loc = loc)
    v, err := json.parse_string(lines[len(lines) - 1], json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    testing.expectf(t, err == nil, "unparseable response %q", lines[len(lines) - 1], loc = loc)
    o, _ := v.(json.Object)
    return o
}

@(private="file")
cp_ok :: proc(o: json.Object) -> bool { b, _ := o["ok"].(json.Boolean); return b }

@(private="file")
cp_code :: proc(o: json.Object) -> string {
    e, _ := o["error"].(json.Object)
    c, _ := e["code"].(json.String)
    return c
}

@(private="file")
cp_result :: proc(o: json.Object) -> json.Object { r, _ := o["result"].(json.Object); return r }

// The value a field is set to in the round trip: valid and not the default.
@(private="file")
cp_other_value :: proc(f: ^engine.Ed_Field) -> string {
    switch f.kind {
    case .Bool: return f.b ? "false" : "true"
    case .Int:
        x := f.i + 1
        if f.lo != f.hi && f64(x) > f.hi { x = f.i - 1 }
        return fmt.tprintf("%d", x)
    case .Float:
        x := f.f + 0.5
        if f.lo != f.hi && x > f.hi { x = (f.f + f.lo) * 0.5 }
        return fmt.tprintf("%v", x)
    case .String: return `"changed"`
    case .Choice: return fmt.tprintf("%q", f.choices[len(f.choices) - 1] == f.s ? f.choices[0] : f.choices[len(f.choices) - 1])
    case .Vec3: return "[1.5,-2,3]"
    }
    return "null"
}

@(test)
test_editor_kinds_match_makefile :: proc(t: ^testing.T) {
    data, err := os.read_entire_file_from_path("Makefile", context.temp_allocator)
    testing.expect(t, err == nil, "cannot read the Makefile")
    want := make([dynamic]string, context.temp_allocator)
    append(&want, "3d", "2d", "tutorial2d")
    for line in strings.split_lines(string(data), context.temp_allocator) {
        for prefix in ([]string{"STARTERS2D := ", "STARTERS3D := "}) {
            if strings.has_prefix(line, prefix) {
                append(&want, ..strings.fields(line[len(prefix):], context.temp_allocator))
            }
        }
    }
    testing.expectf(t, len(want) == len(engine.ED_KINDS), "Makefile KINDS has %d kinds, ED_KINDS %d", len(want), len(engine.ED_KINDS))
    for k, i in engine.ED_KINDS {
        if i < len(want) { testing.expectf(t, k.kind == want[i], "kind %d: ED_KINDS %q, Makefile %q", i, k.kind, want[i]) }
        for c in k.player { testing.expectf(t, engine.ed_component_find(c) != nil, "%s: unknown component %q", k.kind, c) }
        for c in k.enemy { testing.expectf(t, engine.ed_component_find(c) != nil, "%s: unknown component %q", k.kind, c) }
        for c in k.systems { testing.expectf(t, engine.ed_component_find(c) != nil, "%s: unknown component %q", k.kind, c) }
        if len(k.sample) > 0 {
            testing.expectf(t, os.is_dir(fmt.tprintf("examples/%s", k.sample)), "%s: no examples/%s", k.kind, k.sample)
        }
    }
}

@(test)
test_editor_component_schemas_valid :: proc(t: ^testing.T) {
    seen := make(map[string]bool, context.temp_allocator)
    for &c in engine.ED_COMPONENTS {
        testing.expectf(t, !(c.id in seen), "duplicate component %q", c.id)
        seen[c.id] = true
        testing.expectf(t, slice.contains(engine.ED_COMPONENT_CATEGORIES[:], c.category), "%s: unknown category %q", c.id, c.category)
        testing.expectf(t, len(c.fields) > 0, "%s: no fields", c.id)
        testing.expectf(t, os.exists(c.doc), "%s: doc %s missing", c.id, c.doc)
        fields := make(map[string]bool, context.temp_allocator)
        for &f in c.fields {
            testing.expectf(t, !(f.name in fields), "%s: duplicate field %q", c.id, f.name)
            fields[f.name] = true
            _, prob := engine.ed_field_check(&f, engine.ed_field_default(&f))
            testing.expectf(t, prob == "", "%s.%s: default refused (%s)", c.id, f.name, prob)
        }
    }
}

// The committed templates/scenes/<kind>.vscene.json files are exactly what
// ed_kind_scene builds (make kind-scenes refreshes them).
@(test)
test_editor_kind_scenes_up_to_date :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "kindscenes")
    for k in engine.ED_KINDS {
        p: engine.Ed_Proto
        testing.expect(t, engine.ed_proto_init(&p, dir))
        r := cp_send(t, &p, fmt.tprintf(`{{"id":1,"op":"kind_scene","kind":"%s"}}`, k.kind))
        testing.expectf(t, cp_ok(r), "kind_scene %s refused", k.kind)
        r = cp_send(t, &p, fmt.tprintf(`{{"id":2,"op":"save","path":"%s.vscene.json"}}`, k.kind))
        testing.expect(t, cp_ok(r))
        built, _ := os.read_entire_file_from_path(test_tmpfile(dir, fmt.tprintf("%s.vscene.json", k.kind)), context.temp_allocator)
        file, err := os.read_entire_file_from_path(fmt.tprintf("templates/scenes/%s.vscene.json", k.kind), context.temp_allocator)
        testing.expectf(t, err == nil, "templates/scenes/%s.vscene.json missing (make kind-scenes)", k.kind)
        testing.expectf(t, string(file) == string(built) && len(built) > 0, "templates/scenes/%s.vscene.json is stale (make kind-scenes)", k.kind)
        // the scene loads back
        doc, derr := engine.scene_doc_parse(string(file))
        testing.expectf(t, derr == "", "%s scene: %s", k.kind, derr)
        testing.expect(t, engine.scene_doc_find(&doc, "Game") != nil)
        if k.dims == 3 { testing.expectf(t, engine.scene_doc_find(&doc, "Render") != nil, "%s: no Render node", k.kind) }
        engine.scene_doc_destroy(&doc)
        engine.ed_proto_destroy(&p)
        free_all(context.temp_allocator)
    }
}

// Every component: place it on a new node, set every field, undo / redo,
// remove, save and load; one undo step per add and per remove.
@(test)
test_editor_component_ops_round_trip :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "edcomp")
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, dir))
    defer engine.ed_proto_destroy(&p)
    r := cp_send(t, &p, `{"id":1,"op":"hello","protocol":1}`)
    ops, _ := cp_result(r)["ops"].(json.Array)
    for want in ([]string{"components", "component_add", "component_set", "component_remove", "kinds", "kind_scene"}) {
        found := false
        for o in ops { if s, _ := o.(json.String); s == want { found = true } }
        testing.expectf(t, found, "hello does not list %s", want)
    }
    r = cp_send(t, &p, `{"id":2,"op":"components"}`)
    comps, _ := cp_result(r)["components"].(json.Array)
    testing.expect_value(t, len(comps), len(engine.ED_COMPONENTS))
    r = cp_send(t, &p, `{"id":3,"op":"kinds"}`)
    kinds, _ := cp_result(r)["kinds"].(json.Array)
    testing.expect_value(t, len(kinds), len(engine.ED_KINDS))

    id := 10
    for &c in engine.ED_COMPONENTS {
        depth := p.ed.cursor
        r = cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"component_add","component":"%s","pos":[1,0,2]}}`, id, c.id)); id += 1
        testing.expectf(t, cp_ok(r), "place %s refused: %v", c.id, r)
        node := engine.Ed_Id(cp_result(r)["target"].(json.Integer))
        testing.expect_value(t, p.ed.cursor, depth + 1)
        n := engine.ed_node(&p.ed, node)
        testing.expect(t, n != nil && n.name == c.label)
        testing.expect(t, n != nil && engine.ed_node_has_component(n, c.id))
        // adding it again is refused and changes nothing
        r = cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"component_add","component":"%s","target":%d}}`, id, c.id, node)); id += 1
        testing.expect_value(t, cp_code(r), "refused")
        testing.expect_value(t, p.ed.cursor, depth + 1)
        for &f in c.fields {
            r = cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"component_set","target":%d,"component":"%s","field":"%s","value":%s}}`, id, node, c.id, f.name, cp_other_value(&f))); id += 1
            testing.expectf(t, cp_ok(r), "%s.%s set refused: %v", c.id, f.name, r)
            got := engine.ed_node(&p.ed, node).props[engine.ed_component_key(c.id, f.name)]
            testing.expectf(t, got != engine.ed_field_default(&f), "%s.%s did not change", c.id, f.name)
            // a wrong type is refused
            bad := f.kind == .String || f.kind == .Choice ? "12" : `"text"`
            r = cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"component_set","target":%d,"component":"%s","field":"%s","value":%s}}`, id, node, c.id, f.name, bad)); id += 1
            testing.expectf(t, cp_code(r) == "refused", "%s.%s took a wrong type", c.id, f.name)
            if (f.kind == .Int || f.kind == .Float) && f.lo != f.hi {
                r = cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"component_set","target":%d,"component":"%s","field":"%s","value":%v}}`, id, node, c.id, f.name, f.hi + 1)); id += 1
                testing.expectf(t, cp_code(r) == "refused", "%s.%s took a value above its range", c.id, f.name)
            }
            // undo the set: back to the default
            cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"undo"}}`, id)); id += 1
            testing.expectf(t, engine.ed_node(&p.ed, node).props[engine.ed_component_key(c.id, f.name)] == engine.ed_field_default(&f), "%s.%s undo", c.id, f.name)
            cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"redo"}}`, id)); id += 1
        }
        // remove is one step; undo brings every edited field back
        before := len(engine.ed_node(&p.ed, node).props)
        r = cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"component_remove","target":%d,"component":"%s"}}`, id, node, c.id)); id += 1
        testing.expectf(t, cp_ok(r), "remove %s refused", c.id)
        testing.expect_value(t, len(engine.ed_node(&p.ed, node).props), 0)
        cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"undo"}}`, id)); id += 1
        testing.expect_value(t, len(engine.ed_node(&p.ed, node).props), before)
        // undo past the sets and the add: the node is gone
        for _ in 0 ..< len(c.fields) { cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"undo"}}`, id)); id += 1 }
        cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"undo"}}`, id)); id += 1
        testing.expectf(t, engine.ed_node(&p.ed, node) == nil, "%s: undo of the add left the node", c.id)
        // redo all: node, fields and the removal back; then undo the removal for the save
        for _ in 0 ..< len(c.fields) + 2 { cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"redo"}}`, id)); id += 1 }
        testing.expect(t, engine.ed_node(&p.ed, node) != nil && len(engine.ed_node(&p.ed, node).props) == 0)
        cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"undo"}}`, id)); id += 1
        testing.expect(t, engine.ed_node_has_component(engine.ed_node(&p.ed, node), c.id))
    }
    // unknown component and node
    r = cp_send(t, &p, `{"id":5000,"op":"component_add","component":"nope"}`)
    testing.expect_value(t, cp_code(r), "not_found")
    r = cp_send(t, &p, `{"id":5001,"op":"component_set","target":99999,"component":"health","field":"hp","value":3}`)
    testing.expect_value(t, cp_code(r), "refused")
    // save, load: every component and value survives
    r = cp_send(t, &p, `{"id":5002,"op":"save","path":"scenes/all.vscene.json"}`)
    testing.expect(t, cp_ok(r))
    count := 0
    for &n in p.ed.nodes { if n.alive { count += len(engine.ed_node_components(&n)) } }
    testing.expect_value(t, count, len(engine.ED_COMPONENTS))
    r = cp_send(t, &p, `{"id":5003,"op":"load","path":"scenes/all.vscene.json"}`)
    testing.expect(t, cp_ok(r))
    count2 := 0
    for &n in p.ed.nodes { if n.alive { count2 += len(engine.ed_node_components(&n)) } }
    testing.expect_value(t, count2, count)
    // the game side reads the values back
    doc, derr := engine.scene_doc_load(test_tmpfile(dir, "scenes/all.vscene.json"))
    testing.expect_value(t, derr, "")
    rs := engine.scene_doc_find(&doc, "Render settings")
    testing.expect(t, rs != nil && engine.scene_doc_string(rs, "render.quality") == "ultra") // the round trip set it
    engine.scene_doc_destroy(&doc)
}

// A component added inside an open group joins it; a refused add inside a
// request leaves no half step behind.
@(test)
test_editor_component_group_and_refusal :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, "."))
    defer engine.ed_proto_destroy(&p)
    cp_send(t, &p, `{"id":1,"op":"begin_group","label":"Build"}`)
    r := cp_send(t, &p, `{"id":2,"op":"component_add","component":"water","name":"Lake"}`)
    testing.expect(t, cp_ok(r))
    lake := cp_result(r)["target"].(json.Integer)
    r = cp_send(t, &p, fmt.tprintf(`{{"id":3,"op":"component_add","component":"light","target":%d}}`, lake))
    testing.expect(t, cp_ok(r))
    cp_send(t, &p, `{"id":4,"op":"end_group"}`)
    testing.expect_value(t, p.ed.cursor, 1)
    testing.expect_value(t, engine.ed_undo_label(&p.ed), "Build")
    // scrubs with one merge key are one step
    for i in 0 ..< 5 {
        r = cp_send(t, &p, fmt.tprintf(`{{"id":%d,"op":"component_set","target":%d,"component":"water","field":"level","value":%d,"merge_key":77}}`, 10 + i, lake, i + 1))
        testing.expect(t, cp_ok(r))
    }
    cp_send(t, &p, `{"id":20,"op":"commit_merge"}`)
    testing.expect_value(t, p.ed.cursor, 2)
    // a choice outside its list is refused, the document unchanged
    r = cp_send(t, &p, fmt.tprintf(`{{"id":21,"op":"component_set","target":%d,"component":"light","field":"type","value":"laser"}}`, lake))
    testing.expect_value(t, cp_code(r), "refused")
    testing.expect_value(t, p.ed.cursor, 2)
    // removing a component the node does not have is refused without a step
    r = cp_send(t, &p, fmt.tprintf(`{{"id":22,"op":"component_remove","target":%d,"component":"voxel_world"}}`, lake))
    testing.expect_value(t, cp_code(r), "refused")
    testing.expect_value(t, p.ed.cursor, 2)
    testing.expect_value(t, len(p.ed.history), 2)
}

@(test)
test_component_removal_has_stable_command_order :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    testing.expect(t, engine.ed_init(&e))
    defer engine.ed_destroy(&e)
    id, _ := engine.ed_create_node(&e, 0, "Lake")
    testing.expect_value(t, engine.ed_component_add(&e, id, "water"), "")
    testing.expect(t, engine.ed_set_prop(&e, id, "water.zz_extra", i64(1)))
    testing.expect(t, engine.ed_set_prop(&e, id, "water.aa_extra", i64(2)))
    engine.ed_begin_group(&e, "Remove")
    testing.expect_value(t, engine.ed_component_remove(&e, id, "water"), "")
    engine.ed_end_group(&e)
    cmds := e.history[len(e.history) - 1].cmds
    c := engine.ed_component_find("water")
    testing.expect_value(t, len(cmds), len(c.fields) + 3)
    at := 0
    for f in c.fields {
        testing.expect_value(t, cmds[at].key, engine.ed_component_key("water", f.name))
        at += 1
    }
    testing.expect_value(t, cmds[at].key, "water.aa_extra")
    testing.expect_value(t, cmds[at + 1].key, "water.zz_extra")
    testing.expect_value(t, cmds[at + 2].key, engine.ed_component_mark("water"))
}
