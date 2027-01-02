package main

// voidmcp: the Void Engine MCP server (docs/ai/MCP.md).
//
//   voidmcp [--root DIR] [--link PORT]               MCP over stdio (newline-delimited JSON-RPC)
//   voidmcp [--root DIR] [--link PORT] --http PORT   MCP over HTTP POST on 127.0.0.1:PORT/mcp
//   voidmcp [--root DIR] --summary [FILE.vscene.json | --link PORT]   print the generated scene summary
//
// --link attaches to a game already running with --editor-link PORT. Env
// VOIDMCP_LAUNCHER: a command prefix for GPU runs (play, bench), e.g. a
// script that opens the game window on a given workspace ("..." keeps a path
// with spaces together). stdout carries
// only protocol lines in stdio mode; diagnostics go to stderr.

import "core:bufio"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import mcp "lib"

main :: proc() {
    mcp.host_init()
    root := "."
    http_port := -1
    link_port := -1
    summary := false
    summary_file := ""
    args := os.args[1:]
    for i := 0; i < len(args); i += 1 {
        a := args[i]
        switch a {
        case "--root": i += 1; if i < len(args) { root = args[i] }
        case "--http": i += 1; if i < len(args) { http_port, _ = strconv.parse_int(args[i]) }
        case "--link": i += 1; if i < len(args) { link_port, _ = strconv.parse_int(args[i]) }
        case "--summary": summary = true
        case "--version":
            fmt.printfln("voidmcp %s (MCP %s)", mcp.MCP_SERVER_VERSION, mcp.MCP_PROTOCOL_VERSION)
            return
        case:
            if summary && strings.has_suffix(a, ".vscene.json") { summary_file = a; continue }
            fmt.eprintfln("voidmcp: unknown argument %q (see docs/ai/MCP.md)", a)
            os.exit(2)
        }
    }
    s: mcp.Server
    if !mcp.server_init(&s, root) { fmt.eprintln("voidmcp: cannot init"); os.exit(1) }
    defer mcp.server_destroy(&s)
    if link_port > 0 && !mcp.link_open(&s, link_port, 10 * time.Second) {
        fmt.eprintfln("voidmcp: no live link on 127.0.0.1:%d", link_port)
        os.exit(1)
    }
    if summary {
        if len(summary_file) > 0 {
            if _, p := mcp.doc_request(&s, fmt.tprintf(`{{"op":"load","path":%s}}`, mcp.jstr(summary_file))); len(p) > 0 {
                fmt.eprintfln("voidmcp: %s", p)
                os.exit(1)
            }
        }
        fmt.print(mcp.summary_text(&s, 60))
        return
    }
    if http_port >= 0 {
        if !mcp.http_serve(&s, http_port) { os.exit(1) }
        return
    }
    // stdio
    r: bufio.Reader
    bufio.reader_init(&r, os.to_stream(os.stdin), 1 << 16)
    defer bufio.reader_destroy(&r)
    for {
        line, err := bufio.reader_read_string(&r, '\n', context.temp_allocator)
        t := mcp.clean_line(line)
        if len(t) > 0 {
            out := mcp.mcp_handle(&s, t, context.temp_allocator)
            if len(out) > 0 {
                os.write_string(os.stdout, out)
                os.write_string(os.stdout, "\n") // unbuffered: no flush, which waits for the reader on a Windows pipe
            }
        }
        free_all(context.temp_allocator)
        if err == io.Error.EOF || err != nil { break }
    }
}
