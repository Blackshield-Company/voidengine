package edserver

// edserver: headless editor document server for Void Engine Studio.
// Reads one JSON request per line on stdin, writes event lines and one
// response line per request on stdout (flushed per line). The protocol lives in
// src/core/editor_proto.odin and is specified in docs/EDITOR-PROTOCOL.md.
//
// Usage: edserver [--root DIR]   (DIR = project directory, default ".")
//        edserver --kind-scenes DIR: writes DIR/<kind>.vscene.json, the editor
//        scene of every project kind (src/core/editor_components.odin), and
//        exits; `make kind-scenes` refreshes templates/scenes with it.
// Exits on EOF or a "shutdown" request. Diagnostics go to stderr only.

import "core:bufio"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import ve "../../src/core"

MAX_LINE :: 64 * 1024 * 1024

main :: proc() {
    root := "."
    args := os.args
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--root" && i + 1 < len(args):
            i += 1; root = args[i]
        case args[i] == "--kind-scenes" && i + 1 < len(args):
            os.exit(write_kind_scenes(args[i + 1]))
        case args[i] == "--version":
            fmt.printfln("edserver protocol %d", ve.ED_PROTO_VERSION)
            return
        case:
            fmt.eprintfln("edserver: unknown argument %q (usage: edserver [--root DIR])", args[i])
            os.exit(2)
        }
    }
    if !os.is_directory(root) {
        fmt.eprintfln("edserver: root %q is not a directory", root)
        os.exit(2)
    }

    p: ve.Ed_Proto
    if !ve.ed_proto_init(&p, root) {
        fmt.eprintln("edserver: cannot allocate the editor")
        os.exit(1)
    }
    defer ve.ed_proto_destroy(&p)
    p.persist_history = true // undo and redo survive a restart of the editor

    r: bufio.Reader
    bufio.reader_init(&r, os.to_reader(os.stdin), 64 * 1024)
    defer bufio.reader_destroy(&r)
    w: bufio.Writer
    bufio.writer_init(&w, os.to_writer(os.stdout))
    defer bufio.writer_destroy(&w)

    for !p.quit {
        line, err := bufio.reader_read_string(&r, '\n', context.temp_allocator)
        if err != nil && err != .EOF {
            fmt.eprintfln("edserver: stdin: %v", err)
            break
        }
        text := strings.trim_space(line)
        if len(text) > MAX_LINE {
            text = "[]" // answered as a bad request without parsing megabytes
        }
        if len(text) > 0 {
            for out in ve.ed_proto_handle(&p, text) {
                bufio.writer_write_string(&w, out)
                bufio.writer_write_byte(&w, '\n')
            }
            if bufio.writer_flush(&w) != nil { return }
        }
        free_all(context.temp_allocator)
        if err == io.Error.EOF { break }
    }
}

// Every kind's editor scene, as `save` writes it, into dir.
write_kind_scenes :: proc(dir: string) -> int {
    os.make_directory_all(dir)
    for k in ve.ED_KINDS {
        p: ve.Ed_Proto
        if !ve.ed_proto_init(&p, dir) { return 1 }
        defer ve.ed_proto_destroy(&p)
        lines := []string{
            fmt.tprintf(`{{"id":1,"op":"kind_scene","kind":"%s"}}`, k.kind),
            fmt.tprintf(`{{"id":2,"op":"save","path":"%s.vscene.json"}}`, k.kind),
        }
        for line in lines {
            out := ve.ed_proto_handle(&p, line)
            if len(out) == 0 || !strings.contains(out[len(out) - 1], `"ok":true`) {
                fmt.eprintfln("edserver: kind %s: %s", k.kind, len(out) > 0 ? out[len(out) - 1] : "no answer")
                return 1
            }
        }
        free_all(context.temp_allocator)
    }
    fmt.printfln("edserver: %d kind scenes in %s", len(ve.ED_KINDS), dir)
    return 0
}
