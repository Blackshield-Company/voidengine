package plugincheck

// plugincheck — runs the example editor plugin (examples/plugins/templar_tools,
// built as examples/plugins/templar_tools.so by `make plugin-check`) through
// the editor protocol as Studio does, from the repository root:
//
//   plugincheck
//
// scatter_props around a selected area (one undo step, undone and redone),
// paint_road through two nodes, set_look twice (adds the bake_lighting node,
// then cycles), import_glb, a bad import that must fail and leave the document
// as it was, an asset imported and imported again with another setting, and a
// reload of the library after its file changes. Prints
//
//   PLUGINCHECK scatter=5 road_points=7 look=clear_day import=quaternius_king reimport=ok reload=2 undo=ok OK
//
// and exits 1 on a failure (each one printed).

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import ve "../../src/core"

fails := 0

check :: proc(ok: bool, format: string, args: ..any) {
    if ok { return }
    fmt.printf("PLUGINCHECK failed: ")
    fmt.printfln(format, ..args)
    fails += 1
}

send :: proc(p: ^ve.Ed_Proto, line: string) -> (res: json.Object, code: string, message: string) {
    lines := ve.ed_proto_handle(p, line)
    v, _ := json.parse_string(lines[len(lines) - 1], json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    o, _ := v.(json.Object)
    if ok, _ := o["ok"].(json.Boolean); ok {
        res, _ = o["result"].(json.Object)
        return
    }
    e, _ := o["error"].(json.Object)
    code, _ = e["code"].(json.String)
    message, _ = e["message"].(json.String)
    return
}

count :: proc(p: ^ve.Ed_Proto, kind := "", name_prefix := "") -> int {
    n := 0
    for &x in p.ed.nodes {
        if !x.alive { continue }
        if len(name_prefix) > 0 && !strings.has_prefix(x.name, name_prefix) { continue }
        if len(kind) > 0 {
            k, _ := x.props["kind"].(string)
            if k != kind { continue }
        }
        n += 1
    }
    return n
}

main :: proc() {
    LIB :: "examples/plugins/templar_tools" + ve.ED_PLUGIN_LIB_EXT
    if !os.exists(LIB) { fmt.eprintln("plugincheck: build", LIB, "first (make plugin-check)"); os.exit(2) }
    p: ve.Ed_Proto
    ve.ed_proto_init(&p, ".")
    defer ve.ed_proto_destroy(&p)
    id := 100
    req :: proc(p: ^ve.Ed_Proto, id: ^int, format: string, args: ..any) -> (json.Object, string, string) {
        id^ += 1
        // fmt reads braces in a format: double them, the requests are JSON
        esc, _ := strings.replace_all(format, "{", "{{", context.temp_allocator)
        esc, _ = strings.replace_all(esc, "}", "}}", context.temp_allocator)
        body := fmt.tprintf(esc, ..args)
        return send(p, fmt.tprintf(`{{"id":%d,%s}}`, id^, body))
    }
    run :: proc(p: ^ve.Ed_Proto, id: ^int, command: string, args := "{}") -> (json.Object, string, string) {
        return req(p, id, `"op":"plugin_run","plugin":"templar_tools","command":"%s","args":%s`, command, args)
    }

    // an area to scatter in
    r, c, m := req(&p, &id, `"op":"apply","cmd":{"op":"create_node","parent":0,"name":"Grove","pos":[20,0,-5]}`)
    if len(c) > 0 { fmt.eprintln("plugincheck:", c, m); os.exit(1) }
    grove := r["target"].(json.Integer)
    req(&p, &id, `"op":"apply","cmd":{"op":"set_prop","target":%d,"key":"bounds","vtype":"vec3","v":[6,1,6]}`, grove)
    _, sc, sm := req(&p, &id, `"op":"apply","cmd":{"op":"set_prop","target":%d,"key":"scatter.count","vtype":"int","i":5}`, grove)
    check(len(sc) == 0, "set scatter.count: %s %s", sc, sm)
    req(&p, &id, `"op":"select","ids":[%d]`, grove)
    before := count(&p)
    r, c, m = run(&p, &id, "templar.scatter_props", `{"prefab":"examples/dusk_chapel/prefabs/fir.vprefab.json"}`)
    check(len(c) == 0, "scatter_props: %s %s", c, m)
    scattered := count(&p) - before
    check(scattered == 5, "scattered %d, want 5", scattered)
    _, uc, _ := req(&p, &id, `"op":"undo"`)
    undo_ok := len(uc) == 0 && count(&p) == before
    req(&p, &id, `"op":"redo"`)
    undo_ok = undo_ok && count(&p) == before + 5
    check(undo_ok, "scatter is not one undo step")

    // a road through two nodes 12 m apart: a point every 2 m
    r, _, _ = req(&p, &id, `"op":"apply","cmd":{"op":"create_node","parent":0,"name":"Gate","pos":[0,0,0]}`)
    a := r["target"].(json.Integer)
    r, _, _ = req(&p, &id, `"op":"apply","cmd":{"op":"create_node","parent":0,"name":"Well","pos":[0,0,12]}`)
    b := r["target"].(json.Integer)
    req(&p, &id, `"op":"select","ids":[%d,%d]`, a, b)
    _, c, m = run(&p, &id, "templar.paint_road")
    check(len(c) == 0, "paint_road: %s %s", c, m)
    points := count(&p, "road_point")
    check(points == 7 && count(&p, "road") == 1, "road points %d", points)

    // look: adds a bake_lighting node (first preset), then cycles to the next
    run(&p, &id, "templar.set_look")
    _, c, m = run(&p, &id, "templar.set_look")
    check(len(c) == 0, "set_look: %s %s", c, m)
    look := ""
    for &x in p.ed.nodes { if k, _ := x.props["kind"].(string); x.alive && k == "bake_lighting" { look, _ = x.props["look"].(string) } }
    check(look == "clear_day" && count(&p, "bake_lighting") == 1, "look %q", look)

    // import, and a bad import that changes nothing
    _, c, m = run(&p, &id, "templar.import_glb", `{"path":"examples/templar3d/assets/quaternius_king.glb"}`)
    check(len(c) == 0 && count(&p, "", "quaternius_king") == 1, "import_glb: %s %s", c, m)
    depth, nodes := len(p.ed.history), count(&p)
    _, c, m = run(&p, &id, "templar.import_glb", `{"path":"../outside.glb"}`)
    check(c == "plugin_failed" && len(p.ed.history) == depth && count(&p) == nodes, "bad import: %s %s", c, m)

    // the same importer through the asset table: the setting sizes the node, a
    // reimport with a new setting resizes it where it was moved to, one step each
    failed := fails
    KNIGHT :: "examples/templar3d/assets/knight_k2.glb"
    r, c, m = req(&p, &id, `"op":"asset_import","path":"%s"`, KNIGHT)
    check(len(c) == 0, "asset_import: %s %s", c, m)
    asset, _ := r["target"].(json.Integer)
    knight := &p.ed.nodes[len(p.ed.nodes) - 1]
    check(knight.name == "knight_k2" && knight.transform.scale == 1, "imported node %s %v", knight.name, knight.transform.scale)
    req(&p, &id, `"op":"apply","cmd":{"op":"set_transform","target":%d,"pos":[1,2,3],"scale":[2,2,2]}`, knight.id)
    _, c, m = req(&p, &id, `"op":"asset_set","target":%d,"field":"scale","value":1.5`, asset)
    check(len(c) == 0, "asset_set: %s %s", c, m)
    depth, nodes = len(p.ed.history), count(&p)
    r, c, m = req(&p, &id, `"op":"asset_reimport","target":%d`, asset)
    check(len(c) == 0 && len(p.ed.history) == depth + 1 && count(&p) == nodes, "asset_reimport: %s %s", c, m)
    check(knight.transform.pos == {1, 2, 3} && knight.transform.scale == 3, "reimported node at %v scale %v", knight.transform.pos, knight.transform.scale)
    r, c, m = req(&p, &id, `"op":"asset_reimport","target":%d`, asset)
    changed, _ := r["changed"].(json.Boolean)
    check(len(c) == 0 && !changed && len(p.ed.history) == depth + 1, "a reimport of the same made a step: %s %s", c, m)
    req(&p, &id, `"op":"undo"`)
    check(knight.transform.scale == 2, "undone reimport: scale %v", knight.transform.scale)
    reimport := fails == failed ? "ok" : "FAIL"

    // reload: the file changes (touched), the next run loads it again
    gen := p.plugin_gen
    now := time.now()
    os.change_times(LIB, now, time.time_add(now, time.Second))
    _, c, m = run(&p, &id, "templar.set_look", `{"look":"templar_rain"}`)
    check(len(c) == 0 && p.plugin_gen == gen + 1, "reload: %s %s gen %d -> %d", c, m, gen, p.plugin_gen)

    fmt.printfln("PLUGINCHECK scatter=%d road_points=%d look=%s import=%s reimport=%s reload=%d undo=%s %s",
        scattered, points, look, count(&p, "", "quaternius_king") == 1 ? "quaternius_king" : "-", reimport, p.plugin_gen, undo_ok ? "ok" : "FAIL", fails == 0 ? "OK" : "FAIL")
    if fails > 0 { os.exit(1) }
}
