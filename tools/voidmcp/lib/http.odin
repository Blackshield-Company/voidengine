package voidmcp

// MCP over loopback HTTP (the "streamable HTTP" transport, JSON responses
// only): POST /mcp with one JSON-RPC message; the answer is application/json
// (202 for notifications). Binds 127.0.0.1 only; requests that carry an
// Origin header must come from localhost (DNS-rebinding guard); bodies are
// capped. One connection at a time, Connection: close.

import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"

HTTP_MAX_BODY :: 8 * 1024 * 1024

Http_Request :: struct {
    method, path, origin, content_type: string,
    body:     string,
    complete: bool, // headers and the whole body are in
    bad:      string, // a parse problem (answer 400)
}

// Parses a request from what has been read so far (temp allocator).
http_parse :: proc(data: string) -> Http_Request {
    r: Http_Request
    hend := strings.index(data, "\r\n\r\n")
    if hend < 0 {
        if len(data) > 64 * 1024 { r.bad = "headers too large" }
        return r
    }
    lines := strings.split(data[:hend], "\r\n", context.temp_allocator)
    first := strings.fields(lines[0], context.temp_allocator)
    if len(first) < 3 { r.bad = "bad request line"; return r }
    r.method, r.path = first[0], first[1]
    clen := 0
    for l in lines[1:] {
        c := strings.index_byte(l, ':')
        if c < 0 { continue }
        k := strings.to_lower(strings.trim_space(l[:c]), context.temp_allocator)
        v := strings.trim_space(l[c + 1:])
        switch k {
        case "content-length":
            n, ok := strconv.parse_int(v)
            if !ok || n < 0 { r.bad = "bad content-length"; return r }
            clen = n
        case "origin": r.origin = v
        case "content-type": r.content_type = v
        case "transfer-encoding": r.bad = "chunked bodies are not supported"; return r
        }
    }
    if clen > HTTP_MAX_BODY { r.bad = "body too large"; return r }
    if len(data) - (hend + 4) < clen { return r }
    r.body = data[hend + 4:][:clen]
    r.complete = true
    return r
}

http_origin_ok :: proc(origin: string) -> bool {
    if len(origin) == 0 || origin == "null" { return true }
    for p in ([]string{"http://127.0.0.1", "http://localhost", "https://127.0.0.1", "https://localhost", "tauri://localhost", "http://tauri.localhost"}) {
        if origin == p || strings.has_prefix(origin, fmt.tprintf("%s:", p)) { return true }
    }
    return false
}

// Status line + headers + body for one request (temp allocator).
http_respond :: proc(s: ^Server, r: Http_Request) -> string {
    reply :: proc(status: string, ctype: string, body: string) -> string {
        return fmt.tprintf("HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n%s", status, ctype, len(body), body)
    }
    if len(r.bad) > 0 { return reply("400 Bad Request", "text/plain", r.bad) }
    if !http_origin_ok(r.origin) { return reply("403 Forbidden", "text/plain", "origin not allowed") }
    if r.path != "/mcp" { return reply("404 Not Found", "text/plain", "POST JSON-RPC to /mcp") }
    if r.method == "GET" || r.method == "DELETE" { return reply("405 Method Not Allowed", "text/plain", "this server answers POST only (no SSE stream)") }
    if r.method != "POST" { return reply("405 Method Not Allowed", "text/plain", "POST only") }
    out := mcp_handle(s, strings.trim_space(r.body), context.temp_allocator)
    if len(out) == 0 { return reply("202 Accepted", "text/plain", "") }
    return reply("200 OK", "application/json", out)
}

http_serve :: proc(s: ^Server, port: int) -> bool {
    sock, err := net.listen_tcp({net.IP4_Loopback, port}, 8)
    if err != nil { fmt.eprintfln("voidmcp: cannot listen on 127.0.0.1:%d (%v)", port, err); return false }
    defer net.close(sock)
    host_no_inherit_socket(sock)
    bound := port
    if ep, e := net.bound_endpoint(sock); e == nil { bound = ep.port }
    fmt.eprintfln("voidmcp: MCP over HTTP on http://127.0.0.1:%d/mcp", bound)
    for {
        c, _, aerr := net.accept_tcp(sock)
        if aerr != nil { continue }
        host_no_inherit_socket(c)
        http_serve_one(s, c)
        net.close(c)
        free_all(context.temp_allocator)
    }
}

http_serve_one :: proc(s: ^Server, c: net.TCP_Socket) {
    buf := make([dynamic]u8, context.temp_allocator)
    chunk: [16 * 1024]u8
    for {
        n, err := net.recv_tcp(c, chunk[:])
        if err != nil || n <= 0 { return }
        append(&buf, ..chunk[:n])
        r := http_parse(string(buf[:]))
        if len(r.bad) > 0 || r.complete {
            out := http_respond(s, r)
            net.send_tcp(c, transmute([]u8)out)
            return
        }
    }
}
