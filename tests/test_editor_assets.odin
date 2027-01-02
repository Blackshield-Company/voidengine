package voidengine_test

// Import settings of assets: typed values that are edited, undone, saved and
// brought back like the properties of a node.

import "base:runtime"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import engine "../src/core"
import vp "../src/plugin_sdk"

@(private="file")
as_open :: proc(t: ^testing.T, p: ^engine.Ed_Proto, dir: string) {
    testing.expect(t, engine.ed_proto_init(p, dir))
    p.persist_history = true
}

// One request (without "id"); returns the response line.
@(private="file")
as_send :: proc(t: ^testing.T, p: ^engine.Ed_Proto, body: string, ok := true, loc := #caller_location) -> string {
    lines := engine.ed_proto_handle(p, strings.concatenate({`{"id":1,`, body, "}"}, context.temp_allocator))
    resp := lines[len(lines) - 1]
    testing.expectf(t, strings.contains(resp, `"ok":true`) == ok, "%s -> %s", body, resp, loc = loc)
    return resp
}

@(private="file")
as_doc :: proc(t: ^testing.T, p: ^engine.Ed_Proto) -> string {
    line := as_send(t, p, `"op":"snapshot"`)
    return line[strings.index(line, `"nodes":`):strings.index(line, `,"selection":`)]
}

@(private="file")
as_file :: proc(dir: string) -> string {
    data, _ := os.read_entire_file_from_path(fmt.tprintf("%s/scenes/main.vscene.json", dir), context.temp_allocator)
    return string(data)
}

@(test)
test_editor_asset_settings_survive :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "asset_settings")
    p, q: engine.Ed_Proto
    as_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_add","name":"keep.glb","key":"model"}`)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_add","name":"gone.glb","key":"model"}`)
    as_send(t, &p, `"op":"save","path":"scenes/main.vscene.json"`)

    // no setting: the file as it always was, and loading and saving it changes nothing
    plain := as_file(dir)
    testing.expect(t, strings.contains(plain, `"version":1,`) && !strings.contains(plain, "settings"))
    testing.expect(t, strings.contains(plain, `"assets":[{"id":1,"path":"keep.glb","kind":"model"},{"id":2,"path":"gone.glb","kind":"model"}]`))
    as_send(t, &p, `"op":"load","path":"scenes/main.vscene.json"`)
    as_send(t, &p, `"op":"save"`)
    testing.expect_value(t, as_file(dir), plain)

    before := as_doc(t, &p)
    steps := len(p.ed.history)
    for x in 1 ..= 5 { as_send(t, &p, fmt.tprintf(`"op":"apply","cmd":{{"op":"asset_prop","target":1,"key":"scale","vtype":"float","f":%d.5,"merge_key":3}}`, x)) }
    testing.expect_value(t, len(p.ed.history), steps + 1) // a drag on a slider is one step
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_prop","target":1,"key":"up","vtype":"string","s":"z"}`)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_prop","target":1,"key":"lods","vtype":"int","i":3}`)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_prop","target":1,"key":"lods","vtype":""}`)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_prop","target":2,"key":"weld","vtype":"bool","b":true}`)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_prop","target":2,"key":"pivot","vtype":"vec3","v":[0,1.5,0]}`)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_remove","target":2}`)
    after := as_doc(t, &p)
    testing.expectf(t, strings.contains(after, `{"id":1,"path":"keep.glb","kind":"model","settings":[{"key":"scale","type":"float","value":5.5},{"key":"up","type":"string","value":"z"}]}`), "%s", after)

    // a removed asset, a removed setting and all the steps come back after a reopen
    as_send(t, &p, `"op":"save"`)
    testing.expect(t, strings.contains(as_file(dir), `"version":3,`))
    as_open(t, &q, dir)
    defer engine.ed_proto_destroy(&q)
    as_send(t, &q, `"op":"load","path":"scenes/main.vscene.json"`)
    testing.expect_value(t, as_doc(t, &q), after)
    testing.expect_value(t, len(q.ed.history), len(p.ed.history))
    for q.ed.cursor > steps {
        as_send(t, &q, `"op":"undo"`)
        as_send(t, &p, `"op":"undo"`)
        testing.expect_value(t, as_doc(t, &q), as_doc(t, &p))
    }
    testing.expect_value(t, as_doc(t, &q), before)
    for engine.ed_can_redo(&q.ed) { as_send(t, &q, `"op":"redo"`) }
    testing.expect_value(t, as_doc(t, &q), after)
    // with all of it undone, the saved file is the old one again
    for q.ed.cursor > steps { as_send(t, &q, `"op":"undo"`) }
    as_send(t, &q, `"op":"save"`)
    testing.expect_value(t, as_file(dir), plain)

    // a game reads them too
    for engine.ed_can_redo(&p.ed) { as_send(t, &p, `"op":"redo"`) }
    as_send(t, &p, `"op":"save"`)
    doc, err := engine.scene_doc_load_in(dir, "scenes/main.vscene.json")
    defer engine.scene_doc_destroy(&doc)
    if testing.expect_value(t, err, "") && testing.expect_value(t, len(doc.assets), 1) {
        testing.expect_value(t, doc.assets[0].settings["scale"].(f64), 5.5)
    }
}

@(test)
test_editor_asset_settings_refused :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    as_open(t, &p, test_tmpdir(t, "asset_settings_bad"))
    defer engine.ed_proto_destroy(&p)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_add","name":"a.glb","key":"model"}`)
    before := as_doc(t, &p)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_prop","target":9,"key":"scale","vtype":"int","i":1}`, false)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_prop","target":1,"key":"","vtype":"int","i":1}`, false)
    testing.expect_value(t, as_doc(t, &p), before)
    for bad in ([][2]string{
        {`{}`, "assets[0]: settings must be an array"},
        {`[1]`, "assets[0].settings[0] must be an object"},
        {`[{"key":"","type":"int","value":1}]`, "assets[0].settings[0]: empty key"},
        {`[{"key":"a","type":"int","value":"1"}]`, "assets[0].settings[0]: value must be an integer"},
        {`[{"key":"a","type":"mesh","value":1}]`, "must be bool, int, float, string or vec3"},
        {`[{"key":"a","type":"int","value":1},{"key":"a","type":"int","value":2}]`, "duplicate key"},
    }) {
        err := engine.ed_proto_load_document(&p, fmt.tprintf(`{{"format":"void.scene","version":3,"nodes":[],"assets":[{{"id":1,"path":"a.glb","kind":"model","settings":%s}}]}}`, bad[0]))
        testing.expectf(t, strings.contains(err, bad[1]), "%s -> %s", bad[0], err)
    }
    testing.expect_value(t, as_doc(t, &p), before)
}

// A history file from before import settings (version 1) still opens.
@(test)
test_editor_history_version_1 :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "history_v1")
    p, q: engine.Ed_Proto
    as_open(t, &p, dir)
    defer engine.ed_proto_destroy(&p)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_add","name":"a.glb","key":"model"}`)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_remove","target":1}`)
    as_send(t, &p, `"op":"save","path":"scenes/main.vscene.json"`)
    path := fmt.tprintf("%s/%s", dir, engine.ed_history_path("scenes/main.vscene.json"))
    blob, _ := os.read_entire_file_from_path(path, context.temp_allocator)
    body, version, err := engine.ser_container_open(blob, engine.ED_HISTORY_MAGIC)
    testing.expect(t, err == .None && version == 2)
    // it ends with the removed asset, its number of settings (0) and the number of prefabs (0)
    testing.expect(t, body[len(body) - 1] == 0 && body[len(body) - 2] == 0)
    old := engine.ser_container_pack(engine.ED_HISTORY_MAGIC, 1, body[:len(body) - 1], context.temp_allocator)
    testing.expect(t, os.write_entire_file(path, old) == nil)
    as_open(t, &q, dir)
    defer engine.ed_proto_destroy(&q)
    as_send(t, &q, `"op":"load","path":"scenes/main.vscene.json"`)
    testing.expect_value(t, len(q.ed.history), 2)
    as_send(t, &q, `"op":"undo"`)
    testing.expect(t, engine.ed_asset(&q.ed, 1) != nil && engine.ed_asset(&q.ed, 1).path == "a.glb")
}

// The manifest of the tests' importer plugin, in <project>/plugins.
AS_MANIFEST :: `{"format": 1, "name": "as_tools", "version": "1", "entry": "as_tools.so",
  "commands": [{"id": "as.import", "label": "Import model"}, {"id": "as.fail", "label": "Fail"}],
  "asset_types": [
    {"kind": "model", "extensions": [".glb", ".gltf", ".obj"], "importer": "as.import", "settings": [
      {"name": "scale", "type": "float", "default": 1, "min": 0.01, "max": 100, "help": "size factor"},
      {"name": "up", "type": "choice", "default": "y", "choices": ["y", "z"]},
      {"name": "lods", "type": "int", "default": 2, "min": 0, "max": 4},
      {"name": "collide", "type": "bool", "default": false},
      {"name": "tag", "type": "string", "default": ""},
      {"name": "pivot", "type": "vec3", "default": [0, 0.5, 0]}]},
    {"kind": "sound", "extensions": [".wav"]},
    {"kind": "broken", "extensions": [".txt"], "importer": "as.fail"}]}`

@(private="file")
as_project :: proc(t: ^testing.T, p: ^engine.Ed_Proto, name: string) -> string {
    dir := test_tmpdir(t, name)
    os.make_directory_all(fmt.tprintf("%s/plugins", dir))
    testing.expect(t, os.write_entire_file(fmt.tprintf("%s/plugins/as_tools.plugin.json", dir), AS_MANIFEST) == nil)
    as_open(t, p, dir)
    return dir
}

@(private="file")
AS_DIRS :: `,"dirs":["plugins"]`

@(test)
test_editor_asset_settings_schema :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    as_project(t, &p, "asset_schema")
    defer engine.ed_proto_destroy(&p)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_add","name":"a.GLB","key":"model"}`)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_add","name":"b.wav","key":"sound"}`)

    // the plugin's settings, with their defaults until something is set
    s := as_send(t, &p, `"op":"asset_settings","target":1` + AS_DIRS)
    for want in ([]string{
        `"plugin":"as_tools"`, `"importer":"as.import"`,
        `{"name":"scale","type":"float","default":1,"min":0.01,"max":100,"help":"size factor","value":1,"set":false,"problem":""}`,
        `{"name":"up","type":"choice","default":"y","choices":["y","z"],"value":"y","set":false,"problem":""}`,
        `{"name":"pivot","type":"vec3","default":[0,0.5,0],"value":[0,0.5,0],"set":false,"problem":""}`, `"unknown":[]`,
    }) { testing.expectf(t, strings.contains(s, want), "missing %s in %s", want, s) }

    steps := len(p.ed.history)
    as_send(t, &p, `"op":"asset_set","target":1,"field":"scale","value":2,"merge_key":4` + AS_DIRS)
    as_send(t, &p, `"op":"asset_set","target":1,"field":"scale","value":2.5,"merge_key":4` + AS_DIRS)
    testing.expect_value(t, len(p.ed.history), steps + 1)
    testing.expect_value(t, engine.ed_undo_label(&p.ed), "Set scale of a.GLB")
    testing.expect_value(t, engine.ed_asset(&p.ed, 1).settings["scale"].(f64), 2.5)
    // the value that is there already is no step, and neither is a default that was never changed
    as_send(t, &p, `"op":"asset_set","target":1,"field":"scale","value":2.5` + AS_DIRS)
    as_send(t, &p, `"op":"asset_set","target":1,"field":"up","value":null` + AS_DIRS)
    testing.expect_value(t, len(p.ed.history), steps + 1)
    s = as_send(t, &p, `"op":"asset_settings","target":1` + AS_DIRS)
    testing.expect(t, strings.contains(s, `"help":"size factor","value":2.5,"set":true,"problem":""}`))
    // null: back to the default
    as_send(t, &p, `"op":"asset_set","target":1,"field":"scale","value":null` + AS_DIRS)
    testing.expect_value(t, len(engine.ed_asset(&p.ed, 1).settings), 0)
    as_send(t, &p, `"op":"undo"`)
    testing.expect_value(t, engine.ed_asset(&p.ed, 1).settings["scale"].(f64), 2.5)

    // refused, and nothing changes
    before, depth := as_doc(t, &p), len(p.ed.history)
    for bad in ([][2]string{
        {`"target":1,"field":"scale","value":1000`, "scale must be in 0.01..100"},
        {`"target":1,"field":"scale","value":"big"`, "scale must be a number"},
        {`"target":1,"field":"lods","value":1.5`, "lods must be a whole number"},
        {`"target":1,"field":"up","value":"x"`, "up must be one of y, z"},
        {`"target":1,"field":"pivot","value":[1,2]`, "pivot must be a vec3"},
        {`"target":1,"field":"collide","value":1`, "collide must be a bool"},
        {`"target":1,"field":"size","value":1`, "has no import setting"},
        {`"target":1,"field":"@source","value":"x"`, "has no import setting"},
        {`"target":1,"field":"scale"`, "value"},
        {`"target":2,"field":"scale","value":1`, "has no import setting"},
        {`"target":7,"field":"scale","value":1`, "asset does not exist"},
    }) {
        r := as_send(t, &p, strings.concatenate({`"op":"asset_set",`, bad[0], AS_DIRS}, context.temp_allocator), false)
        testing.expectf(t, strings.contains(r, bad[1]), "%s -> %s", bad[0], r)
    }
    as_send(t, &p, `"op":"asset_set","target":1,"field":"scale","value":1,"dirs":["../x"]`, false)
    testing.expect(t, as_doc(t, &p) == before && len(p.ed.history) == depth)

    // a stored value the plugin no longer takes is shown, not used silently
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_prop","target":1,"key":"lods","vtype":"int","i":9}`)
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_prop","target":1,"key":"old","vtype":"int","i":9}`)
    s = as_send(t, &p, `"op":"asset_settings","target":1` + AS_DIRS)
    testing.expect(t, strings.contains(s, `"value":9,"set":true,"problem":"lods must be in 0..4"}`) && strings.contains(s, `"unknown":["old"]`))
}

@(test)
test_editor_plugin_bad_import_settings :: proc(t: ^testing.T) {
    for bad in ([][2]string{
        {`{"name":"Bad Name","type":"int","default":1}`, "not a valid id"},
        {`{"name":"a","type":"int","default":1},{"name":"a","type":"int","default":1}`, "duplicate setting"},
        {`{"name":"a","type":"mesh","default":1}`, "type \"mesh\" must be bool, int, float, string, vec3 or choice"},
        {`{"name":"a","type":"int"}`, "default: a needs a value"},
        {`{"name":"a","type":"int","default":"x"}`, "default: a must be a whole number"},
        {`{"name":"a","type":"int","default":9,"min":0,"max":4}`, "default: a must be in 0..4"},
        {`{"name":"a","type":"int","default":0,"min":0}`, "give both min and max"},
        {`{"name":"a","type":"int","default":0,"min":4,"max":0}`, "min must be below max"},
        {`{"name":"a","type":"string","default":"","min":0,"max":4}`, "only int and float have a range"},
        {`{"name":"a","type":"choice","default":"x"}`, "needs choices"},
        {`{"name":"a","type":"choice","default":"x","choices":["y"]}`, "default: a must be one of y"},
        {`{"name":"a","type":"float","default":Infinity}`, "default: a must be finite"},
    }) {
        m, err := engine.ed_plugin_parse(strings.concatenate({`{"format":1,"name":"x","version":"1","asset_types":[{"kind":"m","extensions":[".m"],"settings":[`, bad[0], `]}]}`}, context.temp_allocator), context.temp_allocator)
        testing.expect_value(t, err, "")
        joined := strings.join(engine.ed_plugin_validate(&m), "\n", context.temp_allocator)
        testing.expectf(t, strings.contains(joined, bad[1]) && strings.contains(joined, "asset_types[0] (m).settings["), "%s -> %s", bad[0], joined)
    }
}

// ---- source files, import and reimport --------------------------------------

// The importer of AS_MANIFEST: a node per file (prop "model"), found again on a
// reimport, with the settings it was given as props. The setting "tag" makes it
// misbehave: "fail" stops it after its edits, "write:FILE" changes FILE meanwhile.
@(private="file")
as_importer :: proc "c" (host: ^vp.Host, command, args: cstring) -> cstring {
    context = runtime.default_context()
    if command != "as.import" { return "this importer always fails" }
    v, _ := json.parse_string(string(args), json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    o, _ := v.(json.Object)
    set, _ := o["settings"].(json.Object)
    path, _ := o["path"].(json.String)
    tag, _ := set["tag"].(json.String)
    node: i64
    nodes, _, _ := vp.snapshot(host)
    for &n in nodes { if vp.prop_string(&n, "model") == path { node = n.id } }
    if node == 0 {
        node, _ = vp.apply(host, fmt.tprintf(`"op":"create_node","name":%q`, path))
        vp.apply(host, fmt.tprintf(`"op":"set_prop","target":%d,"key":"model","vtype":"string","s":%q`, node, path))
    }
    scale: f64
    #partial switch x in set["scale"] {
    case json.Float: scale = x
    case json.Integer: scale = f64(x)
    }
    for &n in nodes { if n.id == node && vp.prop_f32(&n, "scale") == f32(scale) { scale = 0 } }
    if scale != 0 { vp.apply(host, fmt.tprintf(`"op":"set_prop","target":%d,"key":"scale","vtype":"float","f":%f`, node, scale)) }
    vp.log(host, "asset %d reimport %v pivot %v", vp.int_of(o["asset"]), o["reimport"], vp.vec3_of(set["pivot"]))
    if tag == "fail" { return "no such mesh" }
    if strings.has_prefix(tag, "write:") { _ = os.write_entire_file(tag[6:], as_glb("changed meanwhile")) }
    return nil
}

// A small valid .glb; note makes its bytes differ.
@(private="file")
as_glb :: proc(note: string) -> []u8 {
    text := fmt.tprintf(`{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":8}}],"extras":%q}}`, note)
    for len(text) % 4 != 0 { text = strings.concatenate({text, " "}, context.temp_allocator) }
    out := make([]u8, 12 + 8 + len(text) + 8 + 8, context.temp_allocator)
    copy(out, "glTF")
    endian.put_u32(out[4:], .Little, 2)
    endian.put_u32(out[8:], .Little, u32(len(out)))
    endian.put_u32(out[12:], .Little, u32(len(text)))
    copy(out[16:], "JSON")
    copy(out[20:], text)
    endian.put_u32(out[20 + len(text):], .Little, 8)
    copy(out[24 + len(text):], "BIN\x00")
    return out
}

@(private="file")
as_png :: proc() -> []u8 {
    out := make([dynamic]u8, context.temp_allocator)
    append(&out, "\x89PNG\r\n\x1a\n")
    for c in ([]string{"IHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x00\x00\x00\x00", "IDATxx", "IEND"}) {
        n: [4]u8
        endian.put_u32(n[:], .Big, u32(len(c) - 4))
        append(&out, ..n[:])
        append(&out, c)
        endian.put_u32(n[:], .Big, hash.crc32(transmute([]u8)c))
        append(&out, ..n[:])
    }
    return out[:]
}

@(private="file")
as_write :: proc(t: ^testing.T, dir, rel: string, data: []u8, age := 10 * time.Second) {
    path := fmt.tprintf("%s/%s", dir, rel)
    testing.expect(t, os.write_entire_file(path, data) == nil)
    at := time.time_add(time.now(), -age)
    testing.expect(t, os.change_times(path, at, at) == nil)
}

// The state of asset `id` as asset_sources tells it, and the problem.
@(private="file")
as_state :: proc(t: ^testing.T, p: ^engine.Ed_Proto, id: i64, loc := #caller_location) -> (state, problem: string) {
    v, _ := json.parse_string(as_send(t, p, `"op":"asset_sources"`, loc = loc), json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    list := v.(json.Object)["result"].(json.Object)["assets"].(json.Array)
    for a in list { if o := a.(json.Object); o["id"].(json.Integer) == id { return o["state"].(json.String), o["problem"].(json.String) } }
    return "", ""
}

@(private="file")
as_refused :: proc(t: ^testing.T, p: ^engine.Ed_Proto, body, code, message: string, loc := #caller_location) {
    before, depth, cursor := as_doc(t, p), len(p.ed.history), p.ed.cursor
    r := as_send(t, p, body, false, loc)
    testing.expectf(t, strings.contains(r, fmt.tprintf(`"code":"%s"`, code)) && strings.contains(r, message), "%s -> %s", body, r, loc = loc)
    testing.expect(t, as_doc(t, p) == before && len(p.ed.history) == depth && p.ed.cursor == cursor, "a refused import changed the document", loc = loc)
}

@(test)
test_editor_asset_reimport :: proc(t: ^testing.T) {
    p, q: engine.Ed_Proto
    dir := as_project(t, &p, "asset_reimport")
    defer engine.ed_proto_destroy(&p)
    engine.ed_plugin_register(&p, "as_tools", as_importer)
    as_write(t, dir, "a.glb", as_glb("one"))
    empty := as_doc(t, &p)

    // the first import: asset, importer and fingerprint are one step
    r := as_send(t, &p, `"op":"asset_import","path":"./a.glb"` + AS_DIRS)
    testing.expectf(t, strings.contains(r, `"target":1,"plugin":"as_tools","changed":true,"log":["asset 1 reimport false pivot [0, 0.5, 0]"]`), "%s", r)
    testing.expect_value(t, len(p.ed.history), 1)
    testing.expect_value(t, engine.ed_undo_label(&p.ed), "Import a.glb")
    testing.expect_value(t, engine.ed_undo_issuer(&p.ed), "ui")
    testing.expect_value(t, engine.ed_asset(&p.ed, 1).path, "a.glb")
    state, problem := as_state(t, &p, 1)
    testing.expect(t, state == "same" && problem == "")
    imported := as_doc(t, &p)
    as_send(t, &p, `"op":"undo"`)
    testing.expect_value(t, as_doc(t, &p), empty)
    as_send(t, &p, `"op":"redo"`)
    testing.expect_value(t, as_doc(t, &p), imported)
    as_refused(t, &p, `"op":"asset_import","path":"a.glb"` + AS_DIRS, "refused", "already asset 1")

    // nothing changed: no step. A new setting: one step, on the same node
    r = as_send(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS)
    testing.expect(t, strings.contains(r, `"changed":false`) && len(p.ed.history) == 1)
    as_send(t, &p, `"op":"asset_set","target":1,"field":"scale","value":3` + AS_DIRS)
    r = as_send(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS)
    testing.expectf(t, strings.contains(r, `"changed":true,"log":["asset 1 reimport true`), "%s", r)
    testing.expect_value(t, len(p.ed.history), 3)
    testing.expect_value(t, len(p.ed.nodes), 1)
    testing.expect_value(t, p.ed.nodes[0].props["scale"].(f64), 3)

    // the file changes: reported, imported again with the same settings, one step
    as_write(t, dir, "a.glb", as_glb("two"), 5 * time.Second)
    state, _ = as_state(t, &p, 1)
    testing.expect_value(t, state, "changed")
    as_send(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS)
    testing.expect_value(t, len(p.ed.history), 4)
    testing.expect_value(t, engine.ed_undo_label(&p.ed), "Reimport a.glb")
    testing.expect_value(t, engine.ed_asset(&p.ed, 1).settings["scale"].(f64), 3)
    state, _ = as_state(t, &p, 1)
    testing.expect_value(t, state, "same")
    as_send(t, &p, `"op":"undo"`) // back to the import of the old file
    state, _ = as_state(t, &p, 1)
    testing.expect_value(t, state, "changed")
    as_send(t, &p, `"op":"redo"`)

    // half written and gone: reported, refused, the document stays
    good := as_glb("three")
    as_write(t, dir, "a.glb", good[:len(good) - 5], 4 * time.Second)
    state, problem = as_state(t, &p, 1)
    testing.expect(t, state == "broken" && strings.contains(problem, "a.glb is damaged or cut short"))
    as_refused(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS, "source_broken", "a.glb is damaged or cut short")
    os.remove(fmt.tprintf("%s/a.glb", dir))
    state, _ = as_state(t, &p, 1)
    testing.expect_value(t, state, "missing")
    as_refused(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS, "source_missing", "a.glb does not exist")
    as_write(t, dir, "a.glb", as_glb("two"), 3 * time.Second)
    state, _ = as_state(t, &p, 1)
    testing.expect_value(t, state, "same")

    // a stored setting the importer does not take, an open group
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_prop","target":1,"key":"lods","vtype":"int","i":9}`)
    as_refused(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS, "refused", "import settings of a.glb: lods must be in 0..4")
    as_send(t, &p, `"op":"undo"`)
    as_send(t, &p, `"op":"begin_group","label":"G"`)
    as_send(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS, false)
    as_send(t, &p, `"op":"end_group"`)

    // an importer that fails halfway, and a file that changes under it, leave nothing
    as_send(t, &p, `"op":"asset_set","target":1,"field":"scale","value":7` + AS_DIRS)
    as_send(t, &p, `"op":"asset_set","target":1,"field":"tag","value":"fail"` + AS_DIRS)
    as_refused(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS, "plugin_failed", "a.glb: no such mesh")
    as_send(t, &p, fmt.tprintf(`"op":"asset_set","target":1,"field":"tag","value":"write:%s/a.glb","dirs":["plugins"]`, dir))
    as_refused(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS, "plugin_failed", "changed while it was imported")
    as_send(t, &p, `"op":"undo"`)
    as_send(t, &p, `"op":"undo"`)
    as_send(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS)

    // all of it survives a reopen
    as_send(t, &p, `"op":"save","path":"scenes/main.vscene.json"`)
    as_open(t, &q, dir)
    defer engine.ed_proto_destroy(&q)
    as_send(t, &q, `"op":"load","path":"scenes/main.vscene.json"`)
    testing.expect_value(t, len(q.ed.history), len(p.ed.history))
    state, _ = as_state(t, &q, 1)
    testing.expect_value(t, state, "same")
    for engine.ed_can_undo(&q.ed) { as_send(t, &q, `"op":"undo"`) }
    testing.expect_value(t, as_doc(t, &q), empty)
}

// An asset type without importer is only recorded; a file no plugin takes and a
// failing first import leave no asset.
@(test)
test_editor_asset_import_kinds :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    dir := as_project(t, &p, "asset_kinds")
    defer engine.ed_proto_destroy(&p)
    engine.ed_plugin_register(&p, "as_tools", as_importer)
    as_write(t, dir, "s.wav", as_wav())
    as_write(t, dir, "n.txt", transmute([]u8)string("note"))
    r := as_send(t, &p, `"op":"asset_import","path":"s.wav"` + AS_DIRS)
    testing.expect(t, strings.contains(r, `"changed":true,"log":[]`) && engine.ed_asset(&p.ed, 1).kind == "sound" && len(p.ed.nodes) == 0)
    as_refused(t, &p, `"op":"asset_import","path":"n.txt"` + AS_DIRS, "plugin_failed", "n.txt: this importer always fails")
    as_refused(t, &p, `"op":"asset_import","path":"n.xyz"` + AS_DIRS, "not_found", "no plugin")
    as_refused(t, &p, `"op":"asset_import","path":"s.wav","kind":"model"` + AS_DIRS, "refused", "already asset")
    as_refused(t, &p, `"op":"asset_reimport","target":5` + AS_DIRS, "refused", "asset does not exist")

    // added by hand: untracked until its first import
    as_write(t, dir, "b.glb", as_glb("b"))
    r = as_send(t, &p, `"op":"apply","cmd":{"op":"asset_add","name":"b.glb","key":"model"}`)
    id := p.ed.assets[len(p.ed.assets) - 1].id
    state, _ := as_state(t, &p, i64(id))
    testing.expect_value(t, state, "untracked")
    r = as_send(t, &p, fmt.tprintf(`"op":"asset_reimport","target":%d,"dirs":["plugins"]`, id))
    testing.expect(t, strings.contains(r, "reimport false"))
    state, _ = as_state(t, &p, i64(id))
    testing.expect_value(t, state, "same")
}

@(private="file")
as_wav :: proc() -> []u8 {
    out := make([]u8, 52, context.temp_allocator)
    copy(out, "RIFF"); endian.put_u32(out[4:], .Little, 44); copy(out[8:], "WAVEfmt ")
    endian.put_u32(out[16:], .Little, 16)
    copy(out[36:], "data"); endian.put_u32(out[40:], .Little, 8)
    return out
}

@(private="file")
as_check :: proc(dir, rel: string) -> (problem: engine.Ed_Source_Problem, message: string) {
    s := engine.ed_source_check(dir, rel)
    defer engine.ed_source_destroy(&s)
    return s.problem, strings.clone(s.message, context.temp_allocator)
}

// Every format that can prove it is whole: taken whole, refused at every shorter length.
@(test)
test_editor_asset_source_cut_files :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "asset_cut")
    jpg := []u8{0xff, 0xd8, 0xff, 0xe0, 0, 4, 0xff, 0xd9, 0xff, 0xda, 0, 3, 1, 7, 0xff, 0, 8, 0xff, 0xd0, 9, 0xff, 0xd9}
    gltf := `{"asset":{"version":"2.0"},"buffers":[{"byteLength":8,"uri":"d%20a.bin"}],"images":[{"uri":"i.png"},{"uri":"data:image/png;base64,AA=="}]}`
    as_write(t, dir, "d a.bin", make([]u8, 8, context.temp_allocator))
    as_write(t, dir, "i.png", as_png())
    for f in ([]struct{name: string, data: []u8}{{"m.glb", as_glb("x")}, {"p.png", as_png()}, {"j.jpg", jpg}, {"w.wav", as_wav()}, {"g.gltf", transmute([]u8)gltf}}) {
        as_write(t, dir, f.name, f.data, 0)
        problem, message := as_check(dir, f.name)
        testing.expectf(t, problem == .None, "%s: %s", f.name, message)
        for n in 0 ..< len(f.data) {
            as_write(t, dir, f.name, f.data[:n])
            problem, message = as_check(dir, f.name)
            testing.expectf(t, problem == .Broken, "%s cut to %d bytes: %v %s", f.name, n, problem, message)
        }
        as_write(t, dir, f.name, f.data)
    }
    // one wrong byte in a png
    bad := as_png()
    bad[20] ~= 1
    as_write(t, dir, "p.png", bad)
    problem, _ := as_check(dir, "p.png")
    testing.expect_value(t, problem, engine.Ed_Source_Problem.Broken)

    // the files a model names count as part of it
    before := engine.ed_source_check(dir, "g.gltf")
    defer engine.ed_source_destroy(&before)
    testing.expect_value(t, len(before.files), 3)
    as_write(t, dir, "d a.bin", {1, 2, 3, 4, 5, 6, 7, 8})
    after := engine.ed_source_check(dir, "g.gltf")
    defer engine.ed_source_destroy(&after)
    testing.expect(t, after.problem == .None && after.print != before.print)
    message: string
    as_write(t, dir, "d a.bin", {1, 2, 3})
    problem, message = as_check(dir, "g.gltf")
    testing.expectf(t, problem == .Broken && strings.contains(message, "3 bytes of 8"), "%v %s", problem, message)
    os.remove(fmt.tprintf("%s/d a.bin", dir))
    problem, message = as_check(dir, "g.gltf")
    testing.expectf(t, problem == .Missing && strings.contains(message, "d a.bin does not exist"), "%v %s", problem, message)
}

// Formats without a sure end wait until the file rests; paths stay inside the project.
@(test)
test_editor_asset_source_refused :: proc(t: ^testing.T) {
    top := test_tmpdir(t, "asset_paths")
    dir := fmt.tprintf("%s/project", top)
    os.make_directory_all(fmt.tprintf("%s/sub.glb", dir))
    note := transmute([]u8)string("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n")
    as_write(t, dir, "m.obj", note, 0)
    problem, _ := as_check(dir, "m.obj")
    testing.expect_value(t, problem, engine.Ed_Source_Problem.Busy)
    as_write(t, dir, "m.obj", note)
    problem, _ = as_check(dir, "m.obj")
    testing.expect_value(t, problem, engine.Ed_Source_Problem.None)

    as_write(t, top, "out.glb", as_glb("secret"))
    as_write(t, top, "out.bin", make([]u8, 8, context.temp_allocator))
    for bad in ([]string{"../out.glb", fmt.tprintf("%s/out.glb", top), "", "sub.glb"}) {
        p, message := as_check(dir, bad)
        testing.expectf(t, p == .Broken, "%q: %v %s", bad, p, message)
    }
    for uri in ([]string{"../out.bin", "%2e%2e/out.bin", "/etc/hostname", "file:///etc/hostname", "http://x.y/a.bin", "..\\\\out.bin"}) {
        as_write(t, dir, "g.gltf", transmute([]u8)fmt.tprintf(`{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":8,"uri":"%s"}}]}}`, uri))
        p, message := as_check(dir, "g.gltf")
        testing.expectf(t, p == .Broken && strings.contains(message, "project"), "%q: %v %s", uri, p, message)
    }
    // a link that leads out, and one that stays inside
    if os.symlink(fmt.tprintf("%s/out.glb", top), fmt.tprintf("%s/link.glb", dir)) == nil {
        p, message := as_check(dir, "link.glb")
        testing.expectf(t, p == .Broken && strings.contains(message, "leads out of the project"), "%v %s", p, message)
        as_write(t, dir, "in.glb", as_glb("x"))
        testing.expect(t, os.symlink("in.glb", fmt.tprintf("%s/link2.glb", dir)) == nil)
        p, message = as_check(dir, "link2.glb")
        testing.expectf(t, p == .None, "%v %s", p, message)
    }
}

// What asset_sources says about the settings of asset `id` since its last import.
@(private="file")
as_settings_state :: proc(t: ^testing.T, p: ^engine.Ed_Proto, id: i64, loc := #caller_location) -> string {
    v, _ := json.parse_string(as_send(t, p, `"op":"asset_sources"`, loc = loc), json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    for a in v.(json.Object)["result"].(json.Object)["assets"].(json.Array) {
        if o := a.(json.Object); o["id"].(json.Integer) == id { s, _ := o["settings"].(json.String); return s }
    }
    return ""
}

@(test)
test_editor_asset_settings_since_import :: proc(t: ^testing.T) {
    p, q: engine.Ed_Proto
    dir := as_project(t, &p, "asset_settings_since")
    defer engine.ed_proto_destroy(&p)
    engine.ed_plugin_register(&p, "as_tools", as_importer)
    as_write(t, dir, "a.glb", as_glb("one"))
    as_send(t, &p, `"op":"apply","cmd":{"op":"asset_add","name":"a.glb","key":"model"}`)
    testing.expect_value(t, as_settings_state(t, &p, 1), "unknown") // never imported
    as_send(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS)
    testing.expect_value(t, as_settings_state(t, &p, 1), "same")

    // a change, the same change taken back, undo and redo; the file's own state is apart from it
    as_send(t, &p, `"op":"asset_set","target":1,"field":"scale","value":3` + AS_DIRS)
    testing.expect_value(t, as_settings_state(t, &p, 1), "changed")
    state, _ := as_state(t, &p, 1)
    testing.expect_value(t, state, "same")
    as_send(t, &p, `"op":"asset_set","target":1,"field":"scale","value":null` + AS_DIRS)
    testing.expect_value(t, as_settings_state(t, &p, 1), "same")
    as_send(t, &p, `"op":"undo"`)
    testing.expect_value(t, as_settings_state(t, &p, 1), "changed")
    depth := len(p.ed.history) - 1 // the redo tail goes with the next step
    as_send(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS)
    testing.expect_value(t, as_settings_state(t, &p, 1), "same")
    testing.expect_value(t, len(p.ed.history), depth + 1)
    as_send(t, &p, `"op":"undo"`)
    testing.expect_value(t, as_settings_state(t, &p, 1), "changed")
    as_send(t, &p, `"op":"redo"`)
    // another value of the same setting, and another setting
    as_send(t, &p, `"op":"asset_set","target":1,"field":"scale","value":4` + AS_DIRS)
    testing.expect_value(t, as_settings_state(t, &p, 1), "changed")
    as_send(t, &p, `"op":"undo"`)
    as_send(t, &p, `"op":"asset_set","target":1,"field":"pivot","value":[0.1,0.2,0.3]` + AS_DIRS)
    testing.expect_value(t, as_settings_state(t, &p, 1), "changed")
    as_send(t, &p, `"op":"asset_reimport","target":1` + AS_DIRS)

    // it holds across a reopen
    as_send(t, &p, `"op":"save","path":"scenes/main.vscene.json"`)
    as_open(t, &q, dir)
    defer engine.ed_proto_destroy(&q)
    engine.ed_plugin_register(&q, "as_tools", as_importer)
    as_send(t, &q, `"op":"load","path":"scenes/main.vscene.json"`)
    testing.expect_value(t, as_settings_state(t, &q, 1), "same")

    // a scene imported before this was kept: unknown until the next import
    as_send(t, &q, `"op":"apply","cmd":{"op":"asset_prop","target":1,"key":"@settings","vtype":""}`)
    testing.expect_value(t, as_settings_state(t, &q, 1), "unknown")
    state, _ = as_state(t, &q, 1)
    testing.expect_value(t, state, "same")
    as_send(t, &q, `"op":"asset_reimport","target":1` + AS_DIRS)
    testing.expect_value(t, as_settings_state(t, &q, 1), "same")
}

// What is refused although the file ends where it should: the message names it.
@(test)
test_editor_asset_source_damaged :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "asset_damaged")
    as_write(t, dir, "d.bin", make([]u8, 8, context.temp_allocator))
    // a chunk after the data that says it is longer than the file
    long := make([]u8, len(as_glb("x")) + 8, context.temp_allocator)
    copy(long, as_glb("x"))
    endian.put_u32(long[8:], .Little, u32(len(long)))
    endian.put_u32(long[len(long) - 8:], .Little, 100)
    copy(long[len(long) - 4:], "MORE")
    for f in ([]struct{name: string, data: []u8, message: string}{
        {"long.glb", long, "damaged or cut short"},
        {"empty.txt", nil, "is empty"},
        {"points.obj", transmute([]u8)string("v 0 0 0\nv 1 0 0\n"), "damaged or cut short"}, // no face
        {"range.gltf", transmute([]u8)string(`{"asset":{"version":"2.0"},"buffers":[{"byteLength":8,"uri":"d.bin"}],"bufferViews":[{"buffer":0,"byteLength":8}],"accessors":[{"bufferView":0,"componentType":5126,"count":100,"type":"SCALAR"}]}`), "not a valid glTF file"},
        // outside the project, whether it is there or not
        {"out.gltf", transmute([]u8)string(`{"asset":{"version":"2.0"},"buffers":[{"byteLength":8,"uri":"../not_there.bin"}]}`), "outside the project"},
    }) {
        as_write(t, dir, f.name, f.data)
        problem, message := as_check(dir, f.name)
        testing.expectf(t, problem == .Broken && strings.contains(message, f.message), "%s: %v %s", f.name, problem, message)
    }
    // more than is ever read: refused by its size alone
    big, err := os.create(fmt.tprintf("%s/big.bin", dir))
    testing.expect(t, err == nil)
    testing.expect(t, os.truncate(big, engine.ED_SOURCE_MAX_BYTES + 1) == nil)
    os.close(big)
    problem, message := as_check(dir, "big.bin")
    testing.expectf(t, problem == .Broken && strings.contains(message, "MiB"), "%v %s", problem, message)
}

// Time stamps: when a file counts as resting, and when it is looked at again.
@(test)
test_editor_asset_source_times :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    dir := as_project(t, &p, "asset_times")
    defer engine.ed_proto_destroy(&p)
    engine.ed_plugin_register(&p, "as_tools", as_importer)
    mesh := transmute([]u8)string("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n")

    // a clock that was ahead does not block a file, one just written is not imported
    as_write(t, dir, "m.obj", mesh, -time.Hour)
    problem, message := as_check(dir, "m.obj")
    testing.expectf(t, problem == .None, "%v %s", problem, message)
    as_write(t, dir, "m.obj", mesh, 0)
    as_refused(t, &p, `"op":"asset_import","path":"m.obj"` + AS_DIRS, "source_busy", "may still be being written")

    // written again within one tick of its time stamp: same size, same stamp
    now := time.now()
    path := fmt.tprintf("%s/a.glb", dir)
    prints: [2]string
    for note, i in ([2]string{"one", "two"}) {
        testing.expect(t, os.write_entire_file(path, as_glb(note)) == nil)
        testing.expect(t, os.change_times(path, now, now) == nil)
        prints[i] = strings.clone(engine.ed_proto_source(&p, "a.glb").print, context.temp_allocator)
    }
    testing.expect(t, prints[0] != "" && prints[1] != "" && prints[0] != prints[1])

    // a file the model names was missing: no fingerprint, and it is seen when it comes
    as_write(t, dir, "g.gltf", transmute([]u8)string(`{"asset":{"version":"2.0"},"buffers":[{"byteLength":8,"uri":"d.bin"}]}`))
    s := engine.ed_proto_source(&p, "g.gltf")
    testing.expect(t, s.problem == .Missing && s.print == "")
    as_write(t, dir, "d.bin", make([]u8, 8, context.temp_allocator))
    s = engine.ed_proto_source(&p, "g.gltf")
    testing.expectf(t, s.problem == .None && s.print != "", "%v %s", s.problem, s.message)
}
