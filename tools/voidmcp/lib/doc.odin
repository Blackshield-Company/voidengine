package voidmcp

// The document connection: editor-protocol requests go to the running game's
// live link when one is attached, else to the in-process document (the same
// Ed_Proto tools/edserver serves). Both return the response object; events
// are skipped (agents re-read state with scene_query / scene_summary).

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:time"
import ve "../../../src/core"

LINK_TIMEOUT :: 20 * time.Second

// Sends one editor-protocol request (a JSON object without "id"; the id is
// added here). Returns the response object, or an error text.
doc_request :: proc(s: ^Server, body: string) -> (resp: json.Object, problem: string) {
    id := s.next_id
    s.next_id += 1
    inner := strings.trim_space(body)
    if !strings.has_prefix(inner, "{") { return nil, "request body must be a JSON object" }
    line := fmt.tprintf(`{{"id":%d,%s`, id, inner[1:])
    if len(inner) == 2 { line = fmt.tprintf(`{{"id":%d}}`, id) }
    out: string
    if s.linked {
        ok: bool
        out, ok = link_roundtrip(s, line, id)
        if !ok { return nil, "the live link closed (game stopped?)" }
    } else {
        lines := ve.ed_proto_handle(&s.doc, line)
        if len(lines) == 0 { return nil, "no response" }
        out = lines[len(lines) - 1]
    }
    v, err := json.parse_string(out, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    if err != nil { return nil, fmt.tprintf("bad response (%v)", err) }
    o, _ := v.(json.Object)
    if ok, _ := o["ok"].(json.Boolean); !ok {
        e, _ := o["error"].(json.Object)
        code, _ := e["code"].(json.String)
        msg, _ := e["message"].(json.String)
        return o, fmt.tprintf("%s: %s", code, msg)
    }
    return o, ""
}

doc_result :: proc(resp: json.Object) -> json.Object {
    r, _ := resp["result"].(json.Object)
    return r
}

link_open :: proc(s: ^Server, port: int, tries := 1) -> bool {
    link_close(s)
    for i in 0 ..< max(tries, 1) {
        sock, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, port})
        if err == nil {
            net.set_option(sock, .Receive_Timeout, LINK_TIMEOUT)
            s.link = sock
            s.linked = true
            s.link_port = port
            clear(&s.link_buf)
            return true
        }
        if i + 1 < tries { time.sleep(500 * time.Millisecond) }
    }
    return false
}

link_close :: proc(s: ^Server) {
    if s.linked { net.close(s.link) }
    s.linked = false
    s.link_port = 0
}

// Writes the line, reads lines until the response with this id (events skipped).
link_roundtrip :: proc(s: ^Server, line: string, id: i64) -> (string, bool) {
    payload := fmt.tprintf("%s\n", line)
    if _, err := net.send_tcp(s.link, transmute([]u8)payload); err != nil { link_close(s); return "", false }
    want := fmt.tprintf(`{{"id":%d,`, id)
    buf: [64 * 1024]u8
    for {
        // complete lines already buffered
        for {
            nl := -1
            for c, i in s.link_buf { if c == '\n' { nl = i; break } }
            if nl < 0 { break }
            got := strings.clone(string(s.link_buf[:nl]), context.temp_allocator)
            remove_range(&s.link_buf, 0, nl + 1)
            if strings.has_prefix(got, want) { return got, true }
        }
        n, err := net.recv_tcp(s.link, buf[:])
        if err != nil || n <= 0 { link_close(s); return "", false }
        append(&s.link_buf, ..buf[:n])
    }
}
