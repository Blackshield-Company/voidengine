package voidengine_test

// Import settings of assets: typed values that are edited, undone, saved and
// brought back like the properties of a node.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import engine "../src/core"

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
