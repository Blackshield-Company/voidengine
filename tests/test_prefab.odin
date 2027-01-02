package voidengine_test

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(private="file")
pf_send :: proc(t: ^testing.T, p: ^engine.Ed_Proto, line: string, ok := true, loc := #caller_location) -> json.Object {
    lines := engine.ed_proto_handle(p, line)
    testing.expect(t, len(lines) >= 1, loc = loc)
    if len(lines) == 0 { return nil }
    last := lines[len(lines) - 1]
    testing.expectf(t, strings.contains(last, `"ok":true`) == ok, "%s -> %s", line, last, loc = loc)
    v, _ := json.parse_string(last, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    o, _ := v.(json.Object)
    r, _ := o["result"].(json.Object)
    return r
}

@(private="file")
pf_target :: proc(r: json.Object) -> engine.Ed_Id { v, _ := r["target"].(json.Integer); return engine.Ed_Id(v) }

// A lamp: root "Lamp" (kind=light) with children "Flame" (color) and "Base".
@(private="file")
pf_build_lamp :: proc(t: ^testing.T, p: ^engine.Ed_Proto) {
    pf_send(t, p, `{"id":1,"op":"apply","cmd":{"op":"create_node","name":"Lamp","pos":[1,0,2]}}`)
    pf_send(t, p, `{"id":2,"op":"apply","cmd":{"op":"set_prop","target":1,"key":"kind","vtype":"string","s":"light"}}`)
    pf_send(t, p, `{"id":3,"op":"apply","cmd":{"op":"create_node","name":"Flame","parent":1,"pos":[0,2,0]}}`)
    pf_send(t, p, `{"id":4,"op":"apply","cmd":{"op":"set_prop","target":2,"key":"color","vtype":"vec3","v":[1,0.5,0]}}`)
    pf_send(t, p, `{"id":5,"op":"apply","cmd":{"op":"create_node","name":"Base","parent":1}}`)
}

@(private="file")
pf_alive :: proc(e: ^engine.Ed_Editor) -> int {
    c := 0
    for &n in e.nodes { if n.alive { c += 1 } }
    return c
}

// Create a prefab from a subtree, place a second instance, save: the prefab file
// and a version 2 scene are written; a game expands both instances; reloading
// and saving again is byte-identical.
@(test)
test_prefab_create_place_round_trip :: proc(t: ^testing.T) {
    dir, derr := os.make_directory_temp("", "prefab-*", context.temp_allocator)
    testing.expect(t, derr == nil)
    defer os.remove_all(dir)
    p: engine.Ed_Proto
    engine.ed_proto_init(&p, dir)
    defer engine.ed_proto_destroy(&p)
    pf_build_lamp(t, &p)

    r := pf_send(t, &p, `{"id":6,"op":"prefab_create","ids":[1],"path":"prefabs/lamp.vprefab.json"}`)
    a := pf_target(r)
    testing.expect_value(t, engine.ed_prefab_of(&p.ed, a), "prefabs/lamp.vprefab.json")
    testing.expect_value(t, pf_alive(&p.ed), 1) // the subtree became one instance node
    testing.expect_value(t, engine.ed_node(&p.ed, a).transform.pos, [3]f32{1, 0, 2})
    testing.expect_value(t, engine.ed_undo_label(&p.ed), "Create prefab Lamp")
    r = pf_send(t, &p, `{"id":7,"op":"prefab_place","path":"prefabs/lamp.vprefab.json","pos":[5,0,0],"rot_deg":[0,90,0]}`)
    b := pf_target(r)
    testing.expect_value(t, engine.ed_node(&p.ed, b).name, "Lamp")
    // inside an open group a prefab op joins the group's step
    depth := len(p.ed.history)
    pf_send(t, &p, `{"id":70,"op":"begin_group","label":"Two lamps"}`)
    pf_send(t, &p, `{"id":71,"op":"prefab_place","path":"prefabs/lamp.vprefab.json","pos":[9,0,0]}`)
    pf_send(t, &p, `{"id":72,"op":"prefab_place","path":"prefabs/lamp.vprefab.json","pos":[12,0,0]}`)
    pf_send(t, &p, `{"id":73,"op":"end_group"}`)
    testing.expect_value(t, len(p.ed.history), depth + 1)
    pf_send(t, &p, `{"id":74,"op":"undo"}`)
    // refusals: bad path, existing file, place of a missing prefab
    pf_send(t, &p, `{"id":8,"op":"prefab_create","ids":[1],"path":"../x.vprefab.json"}`, ok = false)
    pf_send(t, &p, `{"id":9,"op":"prefab_place","path":"prefabs/none.vprefab.json"}`, ok = false)

    snap := pf_send(t, &p, `{"id":10,"op":"snapshot"}`)
    insts, _ := snap["instances"].(json.Array)
    testing.expect_value(t, len(insts), 2)
    if len(insts) == 2 {
        i0, _ := insts[0].(json.Object)
        nodes, _ := i0["nodes"].(json.Array)
        paths, _ := i0["paths"].(json.Array)
        testing.expect_value(t, len(nodes), 2)
        testing.expect_value(t, len(paths), 2)
        if len(paths) == 2 { testing.expect_value(t, paths[0].(json.String), "Flame") }
        // root: the instance with the prefab root's props merged in
        root, _ := i0["root"].(json.Object)
        rprops, _ := root["props"].(json.Array)
        has_kind := false
        for rp in rprops { if o, _ := rp.(json.Object); o["key"].(json.String) == "kind" && o["value"].(json.String) == "light" { has_kind = true } }
        testing.expect(t, has_kind)
    }

    pf_send(t, &p, `{"id":11,"op":"save","path":"level.vscene.json"}`)
    prefab_text, perr := os.read_entire_file_from_path(fmt.tprintf("%s/prefabs/lamp.vprefab.json", dir), context.temp_allocator)
    testing.expect(t, perr == nil)
    testing.expect(t, strings.contains(string(prefab_text), `"format":"void.prefab"`))
    scene_text, _ := os.read_entire_file_from_path(fmt.tprintf("%s/level.vscene.json", dir), context.temp_allocator)
    testing.expect(t, strings.contains(string(scene_text), `"version":2`))
    testing.expect(t, !strings.contains(string(scene_text), `"Flame"`)) // children live in the prefab only

    doc, err := engine.scene_doc_load_in(dir, "level.vscene.json")
    testing.expectf(t, len(err) == 0, "load: %s", err)
    defer engine.scene_doc_destroy(&doc)
    testing.expect_value(t, len(doc.nodes), 6)
    flames := 0
    for &n in doc.nodes {
        if n.name != "Flame" { continue }
        flames += 1
        testing.expect(t, n.instance == a || n.instance == b)
        testing.expect_value(t, engine.scene_doc_vec3(&n, "color"), [3]f32{1, 0.5, 0})
        pos := engine.scene_doc_pos(&n)
        want := n.instance == a ? [3]f32{1, 2, 2} : [3]f32{5, 2, 0}
        testing.expectf(t, abs(pos.x - want.x) < 1e-4 && abs(pos.y - want.y) < 1e-4 && abs(pos.z - want.z) < 1e-4, "flame at %v want %v", pos, want)
    }
    testing.expect_value(t, flames, 2)
    inst := engine.scene_doc_find(&doc, "Lamp")
    testing.expect_value(t, engine.scene_doc_string(inst, "kind"), "light")
    testing.expect_value(t, engine.scene_doc_string(inst, "prefab"), "prefabs/lamp.vprefab.json")

    // reload into a fresh document and save again: identical files
    q: engine.Ed_Proto
    engine.ed_proto_init(&q, dir)
    defer engine.ed_proto_destroy(&q)
    pf_send(t, &q, `{"id":1,"op":"load","path":"level.vscene.json"}`)
    pf_send(t, &q, `{"id":2,"op":"save","path":"again.vscene.json"}`)
    again, _ := os.read_entire_file_from_path(fmt.tprintf("%s/again.vscene.json", dir), context.temp_allocator)
    testing.expect_value(t, string(again), string(scene_text))

    // a scene without instances still saves as version 1; unknown versions are refused
    engine.ed_proto_handle(&q, `{"id":3,"op":"new"}`)
    pf_send(t, &q, `{"id":4,"op":"apply","cmd":{"op":"create_node","name":"Plain"}}`)
    pf_send(t, &q, `{"id":5,"op":"save","path":"plain.vscene.json"}`)
    plain, _ := os.read_entire_file_from_path(fmt.tprintf("%s/plain.vscene.json", dir), context.temp_allocator)
    testing.expect(t, strings.contains(string(plain), `"version":1`))
    _, verr := engine.scene_doc_parse(`{"format":"void.scene","version":3,"nodes":[]}`)
    testing.expect(t, len(verr) > 0)
}

// Overrides: root and child props merge over the prefab; revert removes one;
// apply writes them into the prefab (every instance follows); each is one undo step.
@(test)
test_prefab_override_merge_apply_revert :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    root, _ := engine.ed_create_node(&e, 0, "Lamp")
    engine.ed_set_prop(&e, root, "kind", "light")
    flame, _ := engine.ed_create_node(&e, root, "Flame")
    engine.ed_set_prop(&e, flame, "color", [3]f32{1, 0.5, 0})
    a, ok := engine.ed_prefab_create(&e, root, "lamp.vprefab.json")
    testing.expect(t, ok)
    b, _ := engine.ed_prefab_place(&e, "lamp.vprefab.json", 0)

    testing.expect(t, engine.ed_prefab_set_override(&e, a, "", "kind", "torch"))
    testing.expect(t, engine.ed_prefab_set_override(&e, a, "Flame", "color", [3]f32{0, 0, 1}))
    testing.expect(t, !engine.ed_prefab_set_override(&e, a, "Flame", "bad/key", i64(1)))
    keys := engine.ed_prefab_overrides(&e, a)
    testing.expect_value(t, len(keys), 2)

    view :: proc(e: ^engine.Ed_Editor, id: engine.Ed_Id) -> (root: map[string]engine.Ed_Value, flame: map[string]engine.Ed_Value) {
        out := make([dynamic]engine.Ed_Prefab_Node, context.temp_allocator)
        next := engine.Ed_Id(engine.ED_SCENE_MAX_ID + 1)
        root, _ = engine.ed_prefab_expand_view(e, id, engine.ed_prefab_read_loaded, e, &next, &out)
        for &o in out { if o.path == "Flame" { flame = o.props } }
        return
    }
    ra, fa := view(&e, a)
    testing.expect_value(t, ra["kind"].(string), "torch")
    testing.expect_value(t, fa["color"].([3]f32), [3]f32{0, 0, 1})
    rb, fb := view(&e, b)
    testing.expect_value(t, rb["kind"].(string), "light")
    testing.expect_value(t, fb["color"].([3]f32), [3]f32{1, 0.5, 0})

    // revert one override: one step, undoable
    testing.expect(t, engine.ed_prefab_revert(&e, a, "kind"))
    ra, _ = view(&e, a)
    testing.expect_value(t, ra["kind"].(string), "light")
    engine.ed_undo(&e)
    ra, _ = view(&e, a)
    testing.expect_value(t, ra["kind"].(string), "torch")

    // apply: the prefab takes both overrides, the instance is clean, b follows
    body_before := e.prefabs["lamp.vprefab.json"]
    testing.expect(t, engine.ed_prefab_apply(&e, a))
    testing.expect_value(t, len(engine.ed_prefab_overrides(&e, a)), 0)
    rb, fb = view(&e, b)
    testing.expect_value(t, rb["kind"].(string), "torch")
    testing.expect_value(t, fb["color"].([3]f32), [3]f32{0, 0, 1})
    // one undo restores both the prefab body and the overrides
    engine.ed_undo(&e)
    testing.expect_value(t, e.prefabs["lamp.vprefab.json"], body_before)
    testing.expect_value(t, len(engine.ed_prefab_overrides(&e, a)), 2)
    engine.ed_redo(&e)
    testing.expect_value(t, len(engine.ed_prefab_overrides(&e, a)), 0)

    // undoing everything back to the create removes the prefab and revives the subtree
    for engine.ed_can_undo(&e) && engine.ed_undo_label(&e) != "Create prefab Lamp" { engine.ed_undo(&e) }
    engine.ed_undo(&e)
    testing.expect(t, !("lamp.vprefab.json" in e.prefabs))
    testing.expect(t, engine.ed_node(&e, root) != nil && engine.ed_node(&e, flame) != nil)
}

@(private="file")
pf_set_body :: proc(e: ^engine.Ed_Editor, path, body: string) {
    _, ok := engine.ed_apply(e, {kind = .Prefab_Set, name = path, value = body})
    assert(ok)
}

// Nested prefabs and variants expand (with overrides handed down through the
// nesting); a cycle is found and refused.
@(test)
test_prefab_nesting_variants_cycles :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    pf_set_body(&e, "b.vprefab.json", `{"format":"void.prefab","version":1,"nodes":[
        {"id":1,"parent":0,"name":"B"},
        {"id":2,"parent":1,"name":"X","transform":{"pos":[0,1,0],"rot_deg":[0,0,0],"scale":[1,1,1]},"props":[{"key":"size","type":"float","value":1}]}]}`)
    pf_set_body(&e, "a.vprefab.json", `{"format":"void.prefab","version":1,"nodes":[
        {"id":1,"parent":0,"name":"A"},
        {"id":2,"parent":1,"name":"Inner","transform":{"pos":[2,0,0],"rot_deg":[0,0,0],"scale":[1,1,1]},"props":[{"key":"prefab","type":"string","value":"b.vprefab.json"}]}]}`)
    pf_set_body(&e, "v.vprefab.json", `{"format":"void.prefab","version":1,"nodes":[
        {"id":1,"parent":0,"name":"V","props":[{"key":"prefab","type":"string","value":"b.vprefab.json"},{"key":"X/size","type":"float","value":3}]}]}`)

    a, ok := engine.ed_prefab_place(&e, "a.vprefab.json", 0)
    testing.expect(t, ok)
    testing.expect(t, engine.ed_prefab_set_override(&e, a, "Inner/X", "size", f64(2)))
    v, vok := engine.ed_prefab_place(&e, "v.vprefab.json", 0)
    testing.expect(t, vok)

    out := make([dynamic]engine.Ed_Prefab_Node, context.temp_allocator)
    next := engine.Ed_Id(engine.ED_SCENE_MAX_ID + 1)
    _, err := engine.ed_prefab_expand_view(&e, a, engine.ed_prefab_read_loaded, &e, &next, &out)
    testing.expectf(t, len(err) == 0, "expand: %s", err)
    testing.expect_value(t, len(out), 2) // Inner, Inner/X
    if len(out) == 2 {
        testing.expect_value(t, out[1].path, "Inner/X")
        testing.expect_value(t, out[1].parent, out[0].id)
        testing.expect_value(t, out[1].props["size"].(f64), 2)
        testing.expect_value(t, out[0].props["prefab"].(string), "b.vprefab.json")
    }
    clear(&out)
    _, err = engine.ed_prefab_expand_view(&e, v, engine.ed_prefab_read_loaded, &e, &next, &out)
    testing.expect_value(t, len(out), 1)
    if len(out) == 1 { testing.expect_value(t, out[0].props["size"].(f64), 3) } // the variant's override

    // b now nests a: a -> b -> a
    pf_set_body(&e, "b.vprefab.json", `{"format":"void.prefab","version":1,"nodes":[
        {"id":1,"parent":0,"name":"B"},
        {"id":2,"parent":1,"name":"Loop","props":[{"key":"prefab","type":"string","value":"a.vprefab.json"}]}]}`)
    clear(&out)
    _, err = engine.ed_prefab_expand_view(&e, a, engine.ed_prefab_read_loaded, &e, &next, &out)
    testing.expectf(t, strings.contains(err, "cycle"), "want a cycle, got %q", err)
    _, ok = engine.ed_prefab_place(&e, "a.vprefab.json", 0)
    testing.expect(t, !ok)
    // a prefab cannot be made from a subtree holding an instance of itself
    holder, _ := engine.ed_create_node(&e, 0, "Holder")
    engine.ed_reparent(&e, a, holder)
    _, ok = engine.ed_prefab_create(&e, holder, "a.vprefab.json")
    testing.expect(t, !ok)
}

// Unpack turns an instance into plain nodes (overrides kept as props), as one
// undo step; undo brings the instance back.
@(test)
test_prefab_unpack_undo :: proc(t: ^testing.T) {
    e: engine.Ed_Editor
    engine.ed_init(&e)
    defer engine.ed_destroy(&e)
    root, _ := engine.ed_create_node(&e, 0, "Lamp")
    engine.ed_set_prop(&e, root, "kind", "light")
    flame, _ := engine.ed_create_node(&e, root, "Flame")
    engine.ed_set_prop(&e, flame, "color", [3]f32{1, 0.5, 0})
    a, _ := engine.ed_prefab_create(&e, root, "lamp.vprefab.json")
    engine.ed_prefab_set_override(&e, a, "Flame", "color", [3]f32{0, 1, 0})
    alive := pf_alive(&e)
    depth := len(e.history)
    testing.expect(t, engine.ed_prefab_unpack(&e, a))
    testing.expect_value(t, len(e.history), depth + 1)
    testing.expect_value(t, engine.ed_prefab_of(&e, a), "")
    testing.expect_value(t, pf_alive(&e), alive + 1)
    kids := engine.ed_children(&e, a)
    testing.expect_value(t, len(kids), 1)
    if len(kids) == 1 {
        f := engine.ed_node(&e, kids[0])
        testing.expect_value(t, f.name, "Flame")
        testing.expect_value(t, f.props["color"].([3]f32), [3]f32{0, 1, 0})
    }
    testing.expect_value(t, engine.ed_node(&e, a).props["kind"].(string), "light")
    testing.expect(t, !("Flame/color" in engine.ed_node(&e, a).props))
    engine.ed_undo(&e)
    testing.expect_value(t, engine.ed_prefab_of(&e, a), "lamp.vprefab.json")
    testing.expect_value(t, pf_alive(&e), alive)
    testing.expect_value(t, len(engine.ed_prefab_overrides(&e, a)), 1)
    // a wire round trip of the prefab command
    line, _ := engine.ed_cmd_to_json(engine.Ed_Cmd{kind = .Prefab_Set, name = "x.vprefab.json", value = "{}"}, context.temp_allocator)
    c, cok := engine.ed_cmd_from_json(line)
    testing.expect(t, cok && c.kind == .Prefab_Set && c.name == "x.vprefab.json")
}
