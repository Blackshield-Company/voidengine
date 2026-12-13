package void_plugin

// ============================================================================
// Editor plugin SDK (E6). An editor plugin is a shared library named by its
// manifest's "entry" (*.plugin.json, src/core/editor_plugin.odin). edserver
// loads it on the first command and calls
//
//   @(export) void_plugin_run :: proc "c" (host: ^Host, command, args: cstring) -> cstring
//
// once per command the user runs. `args` is a JSON object as text ("{}" when
// none). Return nil or "" on success, or an error message; on error every edit
// the command made is undone. All edits of one run are one undo step, with the
// plugin as the issuer.
//
// The host gives the plugin the editor protocol itself (docs/EDITOR-PROTOCOL.md):
// `host.request` takes one request line and returns the response line, so a
// plugin reads the document ("snapshot", "query"), edits it ("apply",
// "prefab_place", ...) and selects ("select") with the same requests Studio
// sends. The helpers below wrap the common ones. Strings returned by the host
// stay valid until the next request.
//
// This package has no dependencies besides Odin's core library, so a plugin
// can import it without linking the engine:
//
//   odin build my_plugin -build-mode:shared -out:my_plugin.so
//
// The entry's extension is replaced with the platform's (.so, .dll, .dylib).
// edserver reloads the library when the file changes, so a plugin can be
// rebuilt while Studio is open.
// ============================================================================

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

ABI_VERSION :: 1
RUN_SYMBOL :: "void_plugin_run"

Host :: struct {
    version: i32,    // ABI_VERSION of the host
    user:    rawptr, // the host's
    request: proc "c" (host: ^Host, line: cstring) -> cstring,
    log:     proc "c" (host: ^Host, message: cstring),
}

Run_Proc :: #type proc "c" (host: ^Host, command: cstring, args: cstring) -> cstring

// A node as the protocol describes it (positions in the parent's frame).
Node :: struct {
    id, parent: i64,
    name:       string,
    pos, rot_deg, scale: [3]f32,
    props:      json.Array, // [{key, type, value}]
}

// Sends one request (an object without "id"; one is added) and returns the
// parsed "result", or the error message.
request :: proc(host: ^Host, req: string, allocator := context.temp_allocator) -> (result: json.Value, err: string) {
    @(static) next_id: i64 = 1
    line := fmt.tprintf(`{{"id":%d,%s`, next_id, strings.trim_prefix(strings.trim_space(req), "{"))
    next_id += 1
    out := string(host.request(host, strings.clone_to_cstring(line, context.temp_allocator)))
    v, perr := json.parse_string(out, json.DEFAULT_SPECIFICATION, true, allocator)
    if perr != nil { return nil, fmt.tprintf("bad response (%v)", perr) }
    o, _ := v.(json.Object)
    if ok, _ := o["ok"].(json.Boolean); !ok {
        e, _ := o["error"].(json.Object)
        msg, _ := e["message"].(json.String)
        return nil, len(msg) > 0 ? msg : "request failed"
    }
    return o["result"], ""
}

log :: proc(host: ^Host, format: string, args: ..any) {
    host.log(host, strings.clone_to_cstring(fmt.tprintf(format, ..args), context.temp_allocator))
}

// The document's nodes and the selection.
snapshot :: proc(host: ^Host, allocator := context.temp_allocator) -> (nodes: [dynamic]Node, selection: [dynamic]i64, err: string) {
    res: json.Value
    res, err = request(host, `{"op":"snapshot"}`, allocator)
    if len(err) > 0 { return }
    o, _ := res.(json.Object)
    nodes = make([dynamic]Node, allocator)
    selection = make([dynamic]i64, allocator)
    arr, _ := o["nodes"].(json.Array)
    for nv in arr {
        n, _ := nv.(json.Object)
        node := Node{id = int_of(n["id"]), parent = int_of(n["parent"])}
        node.name, _ = n["name"].(json.String)
        t, _ := n["transform"].(json.Object)
        node.pos, node.rot_deg, node.scale = vec3_of(t["pos"]), vec3_of(t["rot_deg"]), vec3_of(t["scale"])
        node.props, _ = n["props"].(json.Array)
        append(&nodes, node)
    }
    sel, _ := o["selection"].(json.Array)
    for s in sel { append(&selection, int_of(s)) }
    return
}

// One editor command ("create_node", "set_prop", "set_transform", "delete_node",
// ...), the fields of its "cmd" object as JSON text; returns its target node.
apply :: proc(host: ^Host, cmd_fields: string, label := "") -> (target: i64, err: string) {
    res: json.Value
    res, err = request(host, fmt.tprintf(`{{"op":"apply","label":%q,"cmd":{{%s}}}}`, label, cmd_fields))
    if len(err) > 0 { return }
    o, _ := res.(json.Object)
    return int_of(o["target"]), ""
}

// A prop of a node from a snapshot (nil when absent).
prop :: proc(n: ^Node, key: string) -> json.Value {
    for pv in n.props {
        p, _ := pv.(json.Object)
        if k, _ := p["key"].(json.String); k == key { return p["value"] }
    }
    return nil
}

prop_string :: proc(n: ^Node, key: string, default := "") -> string {
    if s, ok := prop(n, key).(json.String); ok { return s }
    return default
}

prop_f32 :: proc(n: ^Node, key: string, default: f32 = 0) -> f32 {
    #partial switch v in prop(n, key) {
    case json.Float: return f32(v)
    case json.Integer: return f32(v)
    }
    return default
}

prop_vec3 :: proc(n: ^Node, key: string, default := [3]f32{}) -> [3]f32 {
    if _, ok := prop(n, key).(json.Array); ok { return vec3_of(prop(n, key)) }
    return default
}

int_of :: proc(v: json.Value) -> i64 {
    #partial switch x in v {
    case json.Integer: return x
    case json.Float: return i64(x)
    }
    return 0
}

vec3_of :: proc(v: json.Value) -> (out: [3]f32) {
    a, _ := v.(json.Array)
    for i in 0 ..< min(len(a), 3) {
        #partial switch x in a[i] {
        case json.Float: out[i] = f32(x)
        case json.Integer: out[i] = f32(x)
        }
    }
    return
}

// For void_plugin_run: an Odin context inside the "c" entry point.
plugin_context :: proc "contextless" () -> runtime.Context {
    return runtime.default_context()
}
