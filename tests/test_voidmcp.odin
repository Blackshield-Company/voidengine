package voidengine_test

// voidmcp (tools/voidmcp): JSON-RPC / MCP protocol, scene tools through the
// command layer, HTTP transport parsing and guards, image self-checks, and an
// end-to-end scripted session against a fake game serving the live link.

import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import engine "../src/core"
import mcp "../tools/voidmcp/lib"

@(private="file")
rpc :: proc(t: ^testing.T, s: ^mcp.Server, line: string) -> json.Object {
    out := mcp.mcp_handle(s, line, context.temp_allocator)
    if len(out) == 0 { return nil }
    v, err := json.parse_string(out, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    testing.expectf(t, err == nil, "response is not JSON: %s", out)
    o, _ := v.(json.Object)
    testing.expect_value(t, o["jsonrpc"].(json.String), "2.0")
    return o
}

@(private="file")
call_text :: proc(t: ^testing.T, s: ^mcp.Server, tool: string, args: string) -> (string, bool) {
    o := rpc(t, s, strings.concatenate({`{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"`, tool, `","arguments":`, args, `}}`}, context.temp_allocator))
    r, _ := o["result"].(json.Object)
    content, _ := r["content"].(json.Array)
    text: string
    if len(content) > 0 {
        c0, _ := content[0].(json.Object)
        text, _ = c0["text"].(json.String)
    }
    is_err, _ := r["isError"].(json.Boolean)
    return text, is_err
}

@(test)
test_voidmcp_rpc_basics :: proc(t: ^testing.T) {
    s: mcp.Server
    testing.expect(t, mcp.server_init(&s, "."))
    defer mcp.server_destroy(&s)
    s.no_spawn = true
    init := rpc(t, &s, `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}`)
    res, _ := init["result"].(json.Object)
    testing.expect_value(t, res["protocolVersion"].(json.String), mcp.MCP_PROTOCOL_VERSION)
    caps, _ := res["capabilities"].(json.Object)
    testing.expect(t, "tools" in caps)
    // notifications get no answer
    testing.expect_value(t, mcp.mcp_handle(&s, `{"jsonrpc":"2.0","method":"notifications/initialized"}`, context.temp_allocator), "")
    testing.expect(t, s.initialized)
    // string ids are echoed
    p := rpc(t, &s, `{"jsonrpc":"2.0","id":"abc","method":"ping"}`)
    testing.expect_value(t, p["id"].(json.String), "abc")
    // errors
    e := rpc(t, &s, `{"jsonrpc":"2.0","id":3,"method":"resources/list"}`)
    ee, _ := e["error"].(json.Object)
    testing.expect_value(t, ee["code"].(json.Integer), -32601)
    bad := rpc(t, &s, `{"jsonrpc":"2.0","id":4,`)
    be, _ := bad["error"].(json.Object)
    testing.expect_value(t, be["code"].(json.Integer), -32700)
    unk := rpc(t, &s, `{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"rm_rf"}}`)
    ue, _ := unk["error"].(json.Object)
    testing.expect_value(t, ue["code"].(json.Integer), -32602)
    // every tool has a name, a description and an object schema that parses
    l := rpc(t, &s, `{"jsonrpc":"2.0","id":6,"method":"tools/list"}`)
    lr, _ := l["result"].(json.Object)
    tools, _ := lr["tools"].(json.Array)
    testing.expect_value(t, len(tools), len(mcp.TOOLS))
    names := make(map[string]bool, 32, context.temp_allocator)
    for tv in tools {
        to, _ := tv.(json.Object)
        name, _ := to["name"].(json.String)
        names[name] = true
        desc, _ := to["description"].(json.String)
        testing.expect(t, len(desc) > 10)
        sch, _ := to["inputSchema"].(json.Object)
        testing.expectf(t, sch["type"].(json.String) == "object", "%s schema", name)
    }
    for want in ([]string{"scene_summary", "scene_create_node", "build", "run_tests", "screenshot", "bench", "play", "stop", "replay_check", "gate_check", "image_check"}) {
        testing.expectf(t, names[want], "missing tool %s", want)
    }
}

@(test)
test_voidmcp_scene_tools_offline :: proc(t: ^testing.T) {
    s: mcp.Server
    testing.expect(t, mcp.server_init(&s, "."))
    defer mcp.server_destroy(&s)
    s.no_spawn = true
    text, err := call_text(t, &s, "scene_create_node", `{"name":"Crate","pos":[1,2,3],"props":{"asset":"crate","n":3,"w":1.5,"on":true,"tint":[1,0,0]}}`)
    testing.expectf(t, !err, "%s", text)
    // one undo step for node + 5 props
    testing.expect_value(t, s.doc.ed.cursor, 1)
    n := engine.ed_node(&s.doc.ed, 1)
    testing.expect(t, n != nil && n.name == "Crate" && n.transform.pos == {1, 2, 3})
    testing.expect_value(t, len(n.props), 5)
    testing.expect_value(t, n.props["n"].(i64), 3)
    testing.expect_value(t, n.props["tint"].([3]f32), [3]f32{1, 0, 0})
    // issuer recorded as script
    testing.expect_value(t, s.doc.issuers[0], "script")
    // partial transform keeps the rest
    text, err = call_text(t, &s, "scene_set_transform", `{"id":1,"rot_deg":[0,90,0]}`)
    testing.expect(t, !err)
    testing.expect_value(t, n.transform.pos, [3]f32{1, 2, 3})
    testing.expect_value(t, n.transform.rot_deg, [3]f32{0, 90, 0})
    // a bad property type refuses without editing
    _, err = call_text(t, &s, "scene_set_props", `{"id":1,"props":{"x":{"nested":1}}}`)
    testing.expect(t, err)
    // set_look creates Look + values in one step
    before := s.doc.ed.cursor
    _, err = call_text(t, &s, "set_look", `{"values":{"exposure":1.25,"sun_color":[2,1.5,1]}}`)
    testing.expect(t, !err)
    testing.expect_value(t, s.doc.ed.cursor, before + 1)
    // summary lists both; undo/redo
    text, _ = call_text(t, &s, "scene_summary", `{}`)
    testing.expect(t, strings.contains(text, "**Crate**") && strings.contains(text, "exposure=1.25"))
    _, err = call_text(t, &s, "scene_undo", `{}`)
    testing.expect(t, !err)
    text, _ = call_text(t, &s, "scene_query", `{"name":"look"}`)
    testing.expect(t, strings.contains(text, `"total":0`))
    // A failed first property must not undo the preceding, unrelated transform.
    before_cursor := s.doc.ed.cursor
    text, err = call_text(t, &s, "scene_set_props", `{"id":999,"props":{"x":1}}`)
    testing.expect(t, err)
    testing.expect_value(t, s.doc.ed.cursor, before_cursor)
    testing.expect_value(t, engine.ed_node(&s.doc.ed, 1).transform.rot_deg, [3]f32{0, 90, 0})
    // An invalid first-time Look edit creates neither a node nor a history entry.
    redo_label := engine.ed_redo_label(&s.doc.ed)
    text, err = call_text(t, &s, "set_look", `{"values":{"bad":{"nested":true}}}`)
    testing.expectf(t, err, "set_look returned: %s", text)
    text, _ = call_text(t, &s, "scene_query", `{"name":"look"}`)
    testing.expect(t, strings.contains(text, `"total":0`))
    testing.expect_value(t, engine.ed_redo_label(&s.doc.ed), redo_label)
    _, err = call_text(t, &s, "scene_delete_node", `{"id":99}`)
    testing.expect(t, err)
    // prefab: the crate becomes a prefab (unsaved, nothing written), a second instance is placed
    text, err = call_text(t, &s, "scene_prefab", `{"action":"create","id":1,"path":"build/mcp-test-crate.vprefab.json"}`)
    testing.expectf(t, !err, "%s", text)
    text, err = call_text(t, &s, "scene_prefab", `{"action":"place","path":"build/mcp-test-crate.vprefab.json","pos":[4,0,0]}`)
    testing.expectf(t, !err, "%s", text)
    placed := 0
    for &m in s.doc.ed.nodes { if m.alive && engine.ed_prefab_of_node(&m) == "build/mcp-test-crate.vprefab.json" { placed += 1 } }
    testing.expect_value(t, placed, 2)
    _, err = call_text(t, &s, "scene_prefab", `{"action":"explode"}`)
    testing.expect(t, err)
    // play/stats/screenshot need a game
    _, err = call_text(t, &s, "screenshot", `{}`)
    testing.expect(t, err)
    // build refuses unknown targets
    _, err = call_text(t, &s, "build", `{"target":"install; rm -rf /"}`)
    testing.expect(t, err)
}

@(test)
test_voidmcp_http_transport :: proc(t: ^testing.T) {
    s: mcp.Server
    testing.expect(t, mcp.server_init(&s, "."))
    defer mcp.server_destroy(&s)
    body := `{"jsonrpc":"2.0","id":1,"method":"ping"}`
    req := strings.concatenate({"POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: ", "40", "\r\n\r\n", body}, context.temp_allocator)
    // partial: headers only, then complete
    r := mcp.http_parse(req[:len(req) - 10])
    testing.expect(t, !r.complete && len(r.bad) == 0)
    r = mcp.http_parse(req)
    testing.expect(t, r.complete)
    testing.expect_value(t, r.body, body)
    out := mcp.http_respond(&s, r)
    testing.expect(t, strings.has_prefix(out, "HTTP/1.1 200 OK"))
    testing.expect(t, strings.contains(out, `"result":{}`))
    // notification -> 202
    nb := `{"jsonrpc":"2.0","method":"notifications/initialized"}`
    r = mcp.http_parse(strings.concatenate({"POST /mcp HTTP/1.1\r\nContent-Length: 54\r\n\r\n", nb}, context.temp_allocator))
    testing.expect(t, strings.has_prefix(mcp.http_respond(&s, r), "HTTP/1.1 202"))
    // foreign origin refused, localhost allowed
    r = mcp.http_parse(strings.concatenate({"POST /mcp HTTP/1.1\r\nOrigin: https://evil.example\r\nContent-Length: 40\r\n\r\n", body}, context.temp_allocator))
    testing.expect(t, strings.has_prefix(mcp.http_respond(&s, r), "HTTP/1.1 403"))
    testing.expect(t, mcp.http_origin_ok("http://localhost:5173"))
    testing.expect(t, !mcp.http_origin_ok("http://localhost.evil.example"))
    // GET -> 405, wrong path -> 404, chunked -> 400, oversize -> 400
    r = mcp.http_parse("GET /mcp HTTP/1.1\r\n\r\n")
    testing.expect(t, strings.has_prefix(mcp.http_respond(&s, r), "HTTP/1.1 405"))
    r = mcp.http_parse("POST /x HTTP/1.1\r\nContent-Length: 0\r\n\r\n")
    testing.expect(t, strings.has_prefix(mcp.http_respond(&s, r), "HTTP/1.1 404"))
    r = mcp.http_parse("POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")
    testing.expect(t, len(r.bad) > 0)
    r = mcp.http_parse("POST /mcp HTTP/1.1\r\nContent-Length: 99999999999\r\n\r\n")
    testing.expect(t, len(r.bad) > 0)
}

@(test)
test_voidmcp_image_checks :: proc(t: ^testing.T) {
    W :: 32
    mk :: proc(v: u8) -> mcp.Img {
        im := mcp.Img{w = W, h = W, rgb = make([]u8, W * W * 3, context.temp_allocator)}
        for i in 0 ..< W * W {
            g := u8(clamp(int(v) + (i % W), 0, 255))
            im.rgb[i * 3], im.rgb[i * 3 + 1], im.rgb[i * 3 + 2] = g, g, g
        }
        return im
    }
    black := mcp.Img{w = W, h = W, rgb = make([]u8, W * W * 3, context.temp_allocator)}
    st := mcp.lum_stats(black)
    testing.expect(t, st.blank && st.mean == 0 && st.dark_frac == 1)
    a := mk(100)
    st = mcp.lum_stats(a)
    testing.expect(t, !st.blank && st.mean > 100 && st.mean < 132)
    d := mcp.image_diff(a, a)
    testing.expect(t, d.same_size && d.mean_abs == 0 && d.changed_frac == 0)
    b := mk(120)
    d = mcp.image_diff(a, b)
    testing.expect(t, d.changed_frac == 1 && d.max_delta == 20)
    small := mcp.Img{w = 2, h = 2, rgb = make([]u8, 12, context.temp_allocator)}
    testing.expect(t, !mcp.image_diff(a, small).same_size)
    ok, _ := mcp.fade_check({10, 20, 40, 80}, .In)
    testing.expect(t, ok)
    ok, _ = mcp.fade_check({10, 30, 25, 80}, .In) // dips
    testing.expect(t, !ok)
    ok, _ = mcp.fade_check({80, 40, 5}, .Out)
    testing.expect(t, ok)
    ok, _ = mcp.fade_check({50, 51, 52}, .In) // too small a change
    testing.expect(t, !ok)
}

// A fake game: an editor document with a Look node and a `stats` host op,
// served on the live link by a thread that polls it like a frame loop.
@(private="file")
Fake_Game :: struct {
    proto: engine.Ed_Proto,
    link:  engine.Ed_Link,
    stop:  bool,
    mutex: sync.Mutex,
    applied: int,
}

@(private="file")
FAKE_OPS := [?]string{"stats"}

@(test)
test_voidmcp_e2e_live_link :: proc(t: ^testing.T) {
    fg := new(Fake_Game)
    defer free(fg)
    testing.expect(t, engine.ed_proto_init(&fg.proto, "."))
    defer engine.ed_proto_destroy(&fg.proto)
    look, _ := engine.ed_create_node(&fg.proto.ed, 0, "Look")
    engine.ed_set_prop(&fg.proto.ed, look, "exposure", f64(0.8))
    engine.ed_clear_history(&fg.proto.ed)
    fg.proto.on_change_user = fg
    fg.proto.on_change = proc(user: rawptr, ev: engine.Ed_Event, cmd: ^engine.Ed_Cmd) { (^Fake_Game)(user).applied += 1 }
    fg.proto.host_ops = FAKE_OPS[:]
    fg.proto.host_op = proc(user: rawptr, p: ^engine.Ed_Proto, op: string, req: json.Object, out: ^strings.Builder) -> (string, string) {
        strings.write_string(out, `{"frame":42,"fps":60}`)
        return "", ""
    }
    testing.expect(t, engine.ed_link_open(&fg.link, 0))
    defer engine.ed_link_close(&fg.link)
    th := thread.create_and_start_with_poly_data(fg, proc(fg: ^Fake_Game) {
        for !sync.atomic_load(&fg.stop) {
            sync.mutex_lock(&fg.mutex)
            engine.ed_link_poll(&fg.link, &fg.proto)
            sync.mutex_unlock(&fg.mutex)
            free_all(context.temp_allocator)
            time.sleep(time.Millisecond)
        }
    })
    defer { sync.atomic_store(&fg.stop, true); thread.join(th); thread.destroy(th) }

    s: mcp.Server
    testing.expect(t, mcp.server_init(&s, "."))
    defer mcp.server_destroy(&s)
    s.no_spawn = true
    // scripted session: attach, summary, create, look, stats, undo, stop
    text, err := call_text(t, &s, "link_attach", strings.concatenate({`{"port":`, itoa(fg.link.port), `}`}, context.temp_allocator))
    testing.expectf(t, !err, "attach: %s", text)
    testing.expect(t, strings.contains(text, "**Look**"))
    text, err = call_text(t, &s, "scene_create_node", `{"name":"Hay","pos":[3,0,4],"props":{"asset":"hay"}}`)
    testing.expectf(t, !err, "%s", text)
    text, err = call_text(t, &s, "set_look", `{"values":{"exposure":1.1}}`)
    testing.expectf(t, !err, "%s", text)
    text, err = call_text(t, &s, "stats", `{}`)
    testing.expect(t, !err && strings.contains(text, `"frame":42`))
    sync.mutex_lock(&fg.mutex)
    hay := engine.ed_node(&fg.proto.ed, 2)
    testing.expect(t, hay != nil && hay.alive && hay.name == "Hay")
    lk := engine.ed_node(&fg.proto.ed, look)
    testing.expect_value(t, lk.props["exposure"].(f64), 1.1)
    testing.expect(t, fg.applied >= 3) // the game saw every edit
    sync.mutex_unlock(&fg.mutex)
    text, err = call_text(t, &s, "scene_undo", `{}`)
    testing.expectf(t, !err, "%s", text)
    sync.mutex_lock(&fg.mutex)
    testing.expect_value(t, engine.ed_node(&fg.proto.ed, look).props["exposure"].(f64), 0.8)
    sync.mutex_unlock(&fg.mutex)
    text, err = call_text(t, &s, "stop", `{}`)
    testing.expect(t, !err && !s.linked)
}

@(private="file")
itoa :: proc(n: int) -> string {
    buf: [24]u8
    i := len(buf)
    v := n
    if v == 0 { return "0" }
    for v > 0 { i -= 1; buf[i] = u8('0' + v % 10); v /= 10 }
    return strings.clone(string(buf[i:]), context.temp_allocator)
}
