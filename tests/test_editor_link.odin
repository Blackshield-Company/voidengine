package voidengine_test

import "core:net"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(private="file")
Mirror :: struct { changes: int }

// The live link over a real loopback socket: a client creates a node, sets a
// property, undoes it; the host's on_change mirror follows every step, and
// responses come back as protocol lines.
@(test)
test_editor_link_loopback :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, "."))
    defer engine.ed_proto_destroy(&p)
    m: Mirror
    p.on_change_user = &m
    p.on_change = proc(user: rawptr, ev: engine.Ed_Event, cmd: ^engine.Ed_Cmd) {
        mm := (^Mirror)(user)
        mm.changes += 1
    }
    link: engine.Ed_Link
    testing.expect(t, engine.ed_link_open(&link, 0))
    defer engine.ed_link_close(&link)
    testing.expect(t, link.port > 0)
    c, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, link.port})
    testing.expect(t, err == nil)
    if err != nil { return }
    defer net.close(c)
    send :: proc(c: net.TCP_Socket, s: string) { net.send_tcp(c, transmute([]u8)s) }
    send(c, `{"id":1,"op":"hello","protocol":1}` + "\n")
    send(c, `{"id":2,"op":"apply","cmd":{"op":"create_node","name":"Look"}}` + "\n")
    send(c, `{"id":3,"op":"apply","cmd":{"op":"set_prop","target":1,"key":"exposure","vtype":"float","f":1.75}}` + "\n")
    send(c, `{"id":4,"op":"undo"}` + "\n{\"id\":5,\"op\":\"red") // a split line: finished in the next send
    got: strings.Builder
    defer strings.builder_destroy(&got)
    net.set_blocking(c, false)
    read_some :: proc(c: net.TCP_Socket, b: ^strings.Builder) {
        buf: [4096]u8
        for {
            n, e := net.recv_tcp(c, buf[:])
            if e != nil || n <= 0 { return }
            strings.write_bytes(b, buf[:n])
        }
    }
    for _ in 0 ..< 200 {
        engine.ed_link_poll(&link, &p)
        read_some(c, &got)
        if strings.count(strings.to_string(got), `"id":4,"ok":true`) > 0 { break }
    }
    testing.expect(t, link.connected && link.requests == 4)
    node := engine.ed_node(&p.ed, 1)
    testing.expect(t, node != nil && node.name == "Look")
    _, has := node.props["exposure"]
    testing.expect(t, !has) // undone
    send(c, "o\"}\n") // completes {"id":5,"op":"redo"}
    for _ in 0 ..< 200 {
        engine.ed_link_poll(&link, &p)
        read_some(c, &got)
        if strings.count(strings.to_string(got), `"id":5,"ok":true`) > 0 { break }
    }
    v, ok := engine.ed_node(&p.ed, 1).props["exposure"]
    testing.expect(t, ok && v.(f64) == 1.75)
    out := strings.to_string(got)
    for id in ([]string{`"id":1,"ok":true`, `"id":2,"ok":true`, `"id":3,"ok":true`, `"id":4,"ok":true`, `"id":5,"ok":true`}) {
        testing.expectf(t, strings.contains(out, id), "missing %s in %q", id, out)
    }
    testing.expect(t, strings.contains(out, `"event":"undo"`) && strings.contains(out, `"event":"redo"`))
    testing.expectf(t, m.changes == 4, "on_change calls %d", m.changes) // create, set, undo, redo
    // a client that disconnects is dropped and a new one can connect
    net.close(c)
    for _ in 0 ..< 50 { engine.ed_link_poll(&link, &p); if !link.connected { break } }
    testing.expect(t, !link.connected)
    c2, err2 := net.dial_tcp(net.Endpoint{net.IP4_Loopback, link.port})
    testing.expect(t, err2 == nil)
    if err2 == nil {
        for _ in 0 ..< 50 { engine.ed_link_poll(&link, &p); if link.connected { break } }
        testing.expect(t, link.connected && link.clients == 2)
        net.close(c2)
    }
}
