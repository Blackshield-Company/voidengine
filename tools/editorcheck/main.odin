package editorcheck

// editorcheck: the editor side of every project kind, headless. For each game
// folder made by `make new` (templates-check passes them all):
//
//   editorcheck DIR...
//
// opens the folder as a project the way Studio's document server does
// (Ed_Proto rooted at DIR, the code tools/edserver runs), loads the kind's
// scene (scenes/main.vscene.json) and checks it is that kind's scene; then for
// every component kind (src/core/editor_components.odin) places a node with
// it, edits every field, checks a refused value, moves the node, undoes the
// edits and the placement and redoes them; edits a component the scene
// already has; saves to scenes/editor-check.vscene.json, loads it back and
// compares; opens that scene in a second document server, as after closing the
// editor, undoes and redoes the whole history there, and checks that a scene
// changed outside the editor opens without it; finally reloads the main scene
// unchanged. Prints one line a kind:
//
//   EDITORCHECK k_voxel kind=voxel nodes=9 scene_components=13 placed=42 fields=227 undo=ok save=ok history=311 reload=ok OK
//
// and exits 1 on any failure (each printed).

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import ve "../../src/core"

fails := 0

check :: proc(name: string, ok: bool, format: string, args: ..any) -> bool {
    if ok { return true }
    fmt.printf("EDITORCHECK %s failed: ", name)
    fmt.printfln(format, ..args)
    fails += 1
    return false
}

send :: proc(p: ^ve.Ed_Proto, line: string) -> (res: json.Object, code: string) {
    lines := ve.ed_proto_handle(p, line)
    v, _ := json.parse_string(lines[len(lines) - 1], json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    o, _ := v.(json.Object)
    if ok, _ := o["ok"].(json.Boolean); ok {
        res, _ = o["result"].(json.Object)
        return res, ""
    }
    e, _ := o["error"].(json.Object)
    c, _ := e["code"].(json.String)
    return nil, len(c) > 0 ? c : "?"
}

// A valid value other than the default.
other :: proc(f: ^ve.Ed_Field) -> string {
    switch f.kind {
    case .Bool: return f.b ? "false" : "true"
    case .Int: return fmt.tprintf("%d", f.lo != f.hi && f64(f.i + 1) > f.hi ? f.i - 1 : f.i + 1)
    case .Float: return fmt.tprintf("%v", f.lo != f.hi && f.f + 0.25 > f.hi ? (f.f + f.lo) * 0.5 : f.f + 0.25)
    case .String: return `"edited"`
    case .Choice: return fmt.tprintf("%q", f.choices[0] == f.s ? f.choices[len(f.choices) - 1] : f.choices[0])
    case .Vec3: return "[0.5,1.5,-2]"
    }
    return "null"
}

doc_summary :: proc(p: ^ve.Ed_Proto) -> (nodes, comps, props: int) {
    for &n in p.ed.nodes {
        if !n.alive { continue }
        nodes += 1
        comps += len(ve.ed_node_components(&n))
        props += len(n.props)
    }
    return
}

// The nodes and assets as the snapshot writes them.
doc_text :: proc(p: ^ve.Ed_Proto) -> string {
    lines := ve.ed_proto_handle(p, `{"id":1,"op":"snapshot"}`)
    line := lines[len(lines) - 1]
    a, b := strings.index(line, `"nodes":`), strings.index(line, `,"selection":`)
    return a >= 0 && b > a ? line[a:b] : ""
}

// Closing and reopening the editor on SCENE_PATH, which `p` has just saved.
// Returns the number of steps that came back (0 after a failure).
SCENE_PATH :: "scenes/editor-check.vscene.json"
check_reopen :: proc(name, dir: string, p: ^ve.Ed_Proto, before_edits: string) -> int {
    load :: `{"id":1,"op":"load","path":"scenes/editor-check.vscene.json"}`
    steps := len(p.ed.history)
    saved := doc_text(p)
    q: ve.Ed_Proto
    if !check(name, ve.ed_proto_init(&q, dir), "cannot start a second document") { return 0 }
    defer ve.ed_proto_destroy(&q)
    q.persist_history = true
    if _, c := send(&q, load); !check(name, c == "", "reopen: %s", c) { return 0 }
    if !check(name, len(q.ed.history) == steps && q.ed.cursor == p.ed.cursor, "reopened with %d undo steps at %d, saved %d at %d", len(q.ed.history), q.ed.cursor, steps, p.ed.cursor) { return 0 }
    check(name, ve.ed_undo_issuer(&q.ed) == "ui", "reopened: last step issued by %q", ve.ed_undo_issuer(&q.ed))
    for ve.ed_can_undo(&q.ed) { send(&q, `{"id":1,"op":"undo"}`) }
    if !check(name, doc_text(&q) == before_edits, "undoing everything after a reopen does not give the scene from before the edits") { return 0 }
    for ve.ed_can_redo(&q.ed) { send(&q, `{"id":1,"op":"redo"}`) }
    if !check(name, doc_text(&q) == saved, "redoing everything after a reopen does not give the saved scene") { return 0 }
    // changed in a text editor: opens as it is, without the history
    full := fmt.tprintf("%s/%s", dir, SCENE_PATH)
    text, _ := os.read_entire_file(full, context.temp_allocator)
    changed, _ := strings.replace(string(text), `"name":"Game"`, `"name":"Game2"`, 1, context.temp_allocator)
    check(name, os.write_entire_file(full, changed) == nil, "cannot write %s", full)
    _, c := send(&q, load)
    check(name, c == "" && len(q.ed.history) == 0, "a scene changed outside the editor kept %d undo steps (%s)", len(q.ed.history), c)
    check(name, os.write_entire_file(full, text) == nil, "cannot write %s", full)
    return steps
}

check_project :: proc(dir: string) {
    name := filepath.base(dir)
    start := fails
    p: ve.Ed_Proto
    if !check(name, ve.ed_proto_init(&p, dir), "cannot start the document") { return }
    defer ve.ed_proto_destroy(&p)
    p.persist_history = true // as tools/edserver
    id := 1
    req :: proc(p: ^ve.Ed_Proto, id: ^int, format: string, args: ..any) -> (json.Object, string) {
        id^ += 1
        line := fmt.tprintf(format, ..args)
        return send(p, strings.concatenate({`{"id":`, fmt.tprint(id^), ",", line[1:]}, context.temp_allocator)) // formats escape braces as {{ }}
    }
    if _, c := req(&p, &id, `{{"op":"hello","protocol":1}}`); !check(name, c == "", "hello: %s", c) { return }
    if _, c := req(&p, &id, `{{"op":"load","path":"%s"}}`, ve.ED_KIND_SCENE_PATH); !check(name, c == "", "load %s: %s", ve.ED_KIND_SCENE_PATH, c) { return }
    check(name, len(p.ed.history) == 0 && !os.exists(fmt.tprintf("%s/%s", dir, ve.ED_HISTORY_DIR)), "a new project has an undo history")
    nodes0, comps0, props0 := doc_summary(&p)
    text0 := doc_text(&p)
    // the scene is this kind's
    kind := ""
    for &n in p.ed.nodes {
        if n.alive && n.name == "Game" { kind, _ = n.props["kind"].(string) }
    }
    k := ve.ed_kind_find(kind)
    if !check(name, k != nil, "scene has no known kind (Game.kind %q)", kind) { return }
    check(name, strings.has_suffix(name, kind), "folder %s holds the scene of kind %s", name, kind)
    check(name, comps0 >= 2, "scene has %d components", comps0)

    // edit a component the scene already has (the first one found), undo it
    for &n in p.ed.nodes {
        if !n.alive { continue }
        cs := ve.ed_node_components(&n)
        if len(cs) == 0 { continue }
        c := ve.ed_component_find(cs[0])
        f := &c.fields[0]
        nid := n.id
        before := n.props[ve.ed_component_key(c.id, f.name)]
        _, code := req(&p, &id, `{{"op":"component_set","target":%d,"component":"%s","field":"%s","value":%s}}`, nid, c.id, f.name, other(f))
        check(name, code == "", "set %s.%s on %s: %s", c.id, f.name, n.name, code)
        req(&p, &id, `{{"op":"undo"}}`)
        check(name, ve.ed_node(&p.ed, nid).props[ve.ed_component_key(c.id, f.name)] == before, "undo of %s.%s", c.id, f.name)
        break
    }

    placed, fields := 0, 0
    undo_ok := true
    for &c, ci in ve.ED_COMPONENTS {
        depth := p.ed.cursor
        res, code := req(&p, &id, `{{"op":"component_add","component":"%s","name":"Check %s","pos":[%d,0,12]}}`, c.id, c.label, ci * 2)
        if !check(name, code == "", "place %s: %s", c.id, code) { continue }
        nid := ve.Ed_Id(res["target"].(json.Integer))
        placed += 1
        for &f in c.fields {
            _, code = req(&p, &id, `{{"op":"component_set","target":%d,"component":"%s","field":"%s","value":%s}}`, nid, c.id, f.name, other(&f))
            if check(name, code == "", "set %s.%s: %s", c.id, f.name, code) { fields += 1 }
        }
        // a value of the wrong type is refused
        _, code = req(&p, &id, `{{"op":"component_set","target":%d,"component":"%s","field":"%s","value":{{"x":1}}}}`, nid, c.id, c.fields[0].name)
        check(name, code == "refused", "%s.%s took an object", c.id, c.fields[0].name)
        _, code = req(&p, &id, `{{"op":"apply","cmd":{{"op":"set_transform","target":%d,"pos":[%d,0,14],"rot_deg":[0,30,0]}}}}`, nid, ci * 2)
        check(name, code == "", "move %s: %s", c.id, code)
        steps := p.ed.cursor - depth
        check(name, steps == len(c.fields) + 2, "%s: %d undo steps for 1 place + %d sets + 1 move", c.id, steps, len(c.fields))
        for _ in 0 ..< steps { req(&p, &id, `{{"op":"undo"}}`) }
        if !check(name, ve.ed_node(&p.ed, nid) == nil && p.ed.cursor == depth, "%s: undo did not remove the node", c.id) { undo_ok = false }
        for _ in 0 ..< steps { req(&p, &id, `{{"op":"redo"}}`) }
        n := ve.ed_node(&p.ed, nid)
        if !check(name, n != nil && ve.ed_node_has_component(n, c.id) && n.transform.pos.z == 14, "%s: redo did not restore the node", c.id) { undo_ok = false }
    }
    nodes1, comps1, props1 := doc_summary(&p)
    check(name, comps1 == comps0 + len(ve.ED_COMPONENTS), "components %d, want %d", comps1, comps0 + len(ve.ED_COMPONENTS))

    // save, load, compare
    save_ok := true
    if _, code := req(&p, &id, `{{"op":"save","path":"scenes/editor-check.vscene.json"}}`); !check(name, code == "", "save: %s", code) { save_ok = false }
    history := check_reopen(name, dir, &p, text0)
    if _, code := req(&p, &id, `{{"op":"load","path":"scenes/editor-check.vscene.json"}}`); !check(name, code == "", "load the save: %s", code) { save_ok = false }
    nodes2, comps2, props2 := doc_summary(&p)
    if !check(name, nodes2 == nodes1 && comps2 == comps1 && props2 == props1, "reload: %d/%d/%d, saved %d/%d/%d", nodes2, comps2, props2, nodes1, comps1, props1) { save_ok = false }
    // the game side reads it (scene_doc_load expands it as a game would)
    doc, derr := ve.scene_doc_load(fmt.tprintf("%s/scenes/editor-check.vscene.json", dir))
    if !check(name, derr == "" && len(doc.nodes) == nodes1, "scene_doc_load: %s (%d nodes)", derr, len(doc.nodes)) { save_ok = false }
    ve.scene_doc_destroy(&doc)
    os.remove(fmt.tprintf("%s/scenes/editor-check.vscene.json", dir))
    os.remove(fmt.tprintf("%s/%s", dir, ve.ed_history_path(SCENE_PATH)))
    // the main scene is untouched
    req(&p, &id, `{{"op":"load","path":"%s"}}`, ve.ED_KIND_SCENE_PATH)
    nodes3, comps3, props3 := doc_summary(&p)
    reload_ok := check(name, nodes3 == nodes0 && comps3 == comps0 && props3 == props0, "main scene changed on disk")
    if fails == start {
        fmt.printfln("EDITORCHECK %s kind=%s nodes=%d scene_components=%d placed=%d fields=%d undo=%s save=%s history=%d reload=%s OK",
            name, kind, nodes0, comps0, placed, fields, undo_ok ? "ok" : "FAIL", save_ok ? "ok" : "FAIL", history, reload_ok ? "ok" : "FAIL")
    }
    free_all(context.temp_allocator)
}

main :: proc() {
    if len(os.args) < 2 {
        fmt.eprintln("usage: editorcheck GAME_DIR...")
        os.exit(2)
    }
    for dir in os.args[1:] {
        before := fails
        check_project(dir)
        if fails > before { fmt.printfln("EDITORCHECK %s FAIL", filepath.base(dir)) }
    }
    if fails > 0 { os.exit(1) }
}
