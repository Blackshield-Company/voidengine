package voidmcp

// Void Engine MCP server core: JSON-RPC 2.0 over newline-delimited JSON
// (stdio) or HTTP POST (loopback), Model Context Protocol methods
// initialize / tools/list / tools/call / ping. Every scene edit goes through
// the editor protocol (docs/EDITOR-PROTOCOL.md), either an in-process document
// (the same Ed_Proto that tools/edserver serves on stdio) or a running game's
// live link, so agent edits share the editor's command layer and undo.
//
// Transport-free: mcp_handle takes one request line and returns the response
// line ("" for notifications). tools/voidmcp/main.odin wires stdio and HTTP.
// Spec and tool list: docs/ai/MCP.md.

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import ve "../../../src/core"

MCP_PROTOCOL_VERSION :: "2025-06-18"
MCP_SERVER_NAME :: "voidengine"
MCP_SERVER_VERSION :: "0.1.0"

Server :: struct {
    root:        string,      // project directory (engine repo or a game project)
    doc:         ve.Ed_Proto, // offline document (no game attached)
    // live link to a running game (play / link_attach)
    linked:      bool,
    link:        net.TCP_Socket,
    link_port:   int,
    link_buf:    [dynamic]u8,
    next_id:     i64,
    // a game started by `play`
    game:        os.Process,
    game_on:     bool,
    // window launcher prefix for GPU runs (play, bench); env VOIDMCP_LAUNCHER, split on spaces ("..." keeps a part together).
    // Empty: run the binary directly. The launcher gets the full command as its arguments.
    launcher:    []string,
    // tests: skip tools that spawn builds or windows
    no_spawn:    bool,
    initialized: bool,
    calls:       int,
}

server_init :: proc(s: ^Server, root: string) -> bool {
    s.root = strings.clone(path_slashes(root, HOST_WINDOWS))
    if !ve.ed_proto_init(&s.doc, s.root) { return false }
    s.doc.persist_history = true // as edserver: a save from here keeps the editor's undo steps
    s.next_id = 1
    if l := os.get_env("VOIDMCP_LAUNCHER", context.temp_allocator); len(l) > 0 {
        s.launcher = split_command(l)
    }
    return true
}

server_destroy :: proc(s: ^Server) {
    link_close(s)
    game_stop(s)
    ve.ed_proto_destroy(&s.doc)
    delete(s.link_buf)
    delete(s.root)
}

// One JSON-RPC message in, the response line out ("" when none is due).
mcp_handle :: proc(s: ^Server, line: string, allocator := context.allocator) -> string {
    if !ve.json_depth_ok(line) { return rpc_error_line(nil, -32700, "parse error", allocator) }
    v, err := json.parse_string(line, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    if err != nil { return rpc_error_line(nil, -32700, "parse error", allocator) }
    obj, ok := v.(json.Object)
    if !ok { return rpc_error_line(nil, -32600, "request must be an object", allocator) }
    id, has_id := obj["id"]
    method, _ := obj["method"].(json.String)
    params, _ := obj["params"].(json.Object)
    if !has_id {
        // notification (notifications/initialized, cancelled ...): no answer
        if method == "notifications/initialized" { s.initialized = true }
        return ""
    }
    b := strings.builder_make(context.temp_allocator)
    switch method {
    case "initialize":
        fmt.sbprintf(&b, `{{"protocolVersion":%s,"capabilities":{{"tools":{{"listChanged":false}}}},"serverInfo":{{"name":%s,"version":%s}},"instructions":%s}}`,
            jstr(MCP_PROTOCOL_VERSION), jstr(MCP_SERVER_NAME), jstr(MCP_SERVER_VERSION),
            jstr("Void Engine: edit scenes through the editor command layer (every edit is undoable), build, test, play, screenshot and bench the engine. Read AGENTS.md first. Start with scene_summary; use play or link_attach to work on a running game."))
    case "ping":
        strings.write_string(&b, "{}")
    case "tools/list":
        tools_write_list(&b)
    case "tools/call":
        name, _ := params["name"].(json.String)
        args, _ := params["arguments"].(json.Object)
        if args == nil { args = make(json.Object, 0, context.temp_allocator) }
        if !tool_exists(name) { return rpc_error_line(id, -32602, fmt.tprintf("unknown tool %q", name), allocator) }
        s.calls += 1
        r := tool_call(s, name, args)
        write_tool_result(&b, r)
    case:
        return rpc_error_line(id, -32601, fmt.tprintf("method %q not found", method), allocator)
    }
    return rpc_result_line(id, strings.to_string(b), allocator)
}

Tool_Result :: struct {
    text:     string,
    is_error: bool,
    image:    string, // base64 PNG, optional
}

write_tool_result :: proc(b: ^strings.Builder, r: Tool_Result) {
    strings.write_string(b, `{"content":[{"type":"text","text":`)
    strings.write_string(b, jstr(r.text))
    strings.write_string(b, "}")
    if len(r.image) > 0 {
        strings.write_string(b, `,{"type":"image","mimeType":"image/png","data":"`)
        strings.write_string(b, r.image)
        strings.write_string(b, `"}`)
    }
    fmt.sbprintf(b, `],"isError":%v}}`, r.is_error)
}

// ---------------------------------------------------------------------------
// JSON helpers
// ---------------------------------------------------------------------------

rpc_id_text :: proc(id: json.Value) -> string {
    #partial switch x in id {
    case json.Integer: return fmt.tprintf("%d", x)
    case json.Float: return fmt.tprintf("%v", x)
    case json.String: return jstr(x)
    }
    return "null"
}

rpc_result_line :: proc(id: json.Value, result: string, allocator := context.allocator) -> string {
    return fmt.aprintf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}`, rpc_id_text(id), result, allocator = allocator)
}

rpc_error_line :: proc(id: json.Value, code: int, message: string, allocator := context.allocator) -> string {
    return fmt.aprintf(`{{"jsonrpc":"2.0","id":%s,"error":{{"code":%d,"message":%s}}}}`, rpc_id_text(id), code, jstr(message), allocator = allocator)
}

// A JSON string literal (temp allocator).
jstr :: proc(s: string) -> string {
    b := strings.builder_make(context.temp_allocator)
    strings.write_byte(&b, '"')
    for r in s {
        switch r {
        case '"': strings.write_string(&b, `\"`)
        case '\\': strings.write_string(&b, `\\`)
        case '\n': strings.write_string(&b, `\n`)
        case '\r': strings.write_string(&b, `\r`)
        case '\t': strings.write_string(&b, `\t`)
        case:
            if r < 0x20 || r == 0x2028 || r == 0x2029 { fmt.sbprintf(&b, `\u%04x`, int(r)) } else { strings.write_rune(&b, r) }
        }
    }
    strings.write_byte(&b, '"')
    return strings.to_string(b)
}

jnum :: proc(v: json.Value) -> (f64, bool) {
    #partial switch x in v {
    case json.Integer: return f64(x), true
    case json.Float: return x, true
    }
    return 0, false
}

jvec3 :: proc(v: json.Value) -> ([3]f32, bool) {
    a, ok := v.(json.Array)
    if !ok || len(a) != 3 { return {}, false }
    out: [3]f32
    for e, i in a {
        f, isn := jnum(e)
        if !isn { return {}, false }
        out[i] = f32(f)
    }
    return out, true
}

jvec3_text :: proc(v: [3]f32) -> string { return fmt.tprintf("[%v,%v,%v]", v.x, v.y, v.z) }
