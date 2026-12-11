package voidengine

// Editor live link (E-2): a running game serves the editor protocol
// (editor_proto.odin, docs/EDITOR-PROTOCOL.md) over a localhost TCP socket,
// one JSON request per line, exactly like tools/edserver does over stdio.
// The game polls it once per frame (non-blocking), binds the document to its
// live state through Ed_Proto.on_change, and every edit is undoable through
// the same command layer.
//
// Security: binds 127.0.0.1 only, one client at a time, line and buffer
// caps; it is a development link, off unless the game opts in.
//
//   link: Ed_Link
//   ed_link_open(&link, 47800)                 // 0 = any free port (link.port)
//   ... each frame: ed_link_poll(&link, &proto)
//   ed_link_close(&link)

import "core:net"
import "core:strings"

ED_LINK_MAX_BUFFER :: 4 * 1024 * 1024 // a client that sends more without a newline is dropped
ED_LINK_MAX_LINES_PER_POLL :: 256

Ed_Link :: struct {
    listen:     net.TCP_Socket,
    client:     net.TCP_Socket,
    open:       bool,
    connected:  bool,
    port:       int,
    inbuf:      [dynamic]u8,
    outbuf:     [dynamic]u8,
    requests:   int, // handled so far (stats)
    clients:    int, // accepted so far
}

ed_link_open :: proc(l: ^Ed_Link, port: int) -> bool {
    sock, err := net.listen_tcp({net.IP4_Loopback, port}, 4)
    if err != nil { return false }
    if net.set_blocking(sock, false) != nil { net.close(sock); return false }
    l.listen = sock
    l.open = true
    l.port = port
    if ep, e := net.bound_endpoint(sock); e == nil { l.port = ep.port }
    return true
}

ed_link_close :: proc(l: ^Ed_Link) {
    if l.connected { net.close(l.client) }
    if l.open { net.close(l.listen) }
    delete(l.inbuf)
    delete(l.outbuf)
    l^ = {}
}

@(private="file")
ed_link_drop :: proc(l: ^Ed_Link) {
    if l.connected { net.close(l.client) }
    l.connected = false
    clear(&l.inbuf)
    clear(&l.outbuf)
}

// Accepts a client, reads complete lines, answers them through the protocol
// and flushes as much output as the socket takes. Never blocks.
ed_link_poll :: proc(l: ^Ed_Link, p: ^Ed_Proto) {
    if !l.open { return }
    if !l.connected {
        c, _, err := net.accept_tcp(l.listen)
        if err != nil { return }
        if net.set_blocking(c, false) != nil { net.close(c); return }
        l.client = c
        l.connected = true
        l.clients += 1
    }
    buf: [16 * 1024]u8
    for {
        n, err := net.recv_tcp(l.client, buf[:])
        if err != nil {
            if err == .Would_Block || err == .Timeout { break }
            ed_link_drop(l)
            return
        }
        if n == 0 { ed_link_drop(l); return } // peer closed
        append(&l.inbuf, ..buf[:n])
        if len(l.inbuf) > ED_LINK_MAX_BUFFER { ed_link_drop(l); return }
    }
    handled := 0
    for handled < ED_LINK_MAX_LINES_PER_POLL {
        nl := -1
        for b, i in l.inbuf { if b == '\n' { nl = i; break } }
        if nl < 0 { break }
        line := strings.trim_space(string(l.inbuf[:nl]))
        if len(line) > 0 {
            for out in ed_proto_handle(p, line) {
                append(&l.outbuf, ..transmute([]u8)out)
                append(&l.outbuf, '\n')
            }
            l.requests += 1
        }
        remove_range(&l.inbuf, 0, nl + 1)
        handled += 1
    }
    for len(l.outbuf) > 0 {
        n, err := net.send_tcp(l.client, l.outbuf[:])
        // a partial send reports the bytes it wrote together with Would_Block:
        // drop those first or they go out twice (large snapshots)
        if n > 0 { remove_range(&l.outbuf, 0, n) }
        if err != nil {
            if err == .Would_Block || err == .Timeout { break }
            ed_link_drop(l)
            return
        }
        if n <= 0 { break }
    }
    if len(l.outbuf) > ED_LINK_MAX_BUFFER { ed_link_drop(l) } // client stopped reading
}
