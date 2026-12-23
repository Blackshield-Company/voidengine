package voidengine_test

import "core:encoding/json"
import "core:net"
import "core:strings"
import "core:testing"
import "core:time"
import engine "../src/core"

// Loopback delivery is quick but not instant: waits are bounded by time, not by
// poll count.
@(private="file")
LINK_WAIT :: 10 * time.Second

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
    for start := time.tick_now(); time.tick_since(start) < LINK_WAIT; {
        engine.ed_link_poll(&link, &p)
        read_some(c, &got)
        if strings.count(strings.to_string(got), `"id":4,"ok":true`) > 0 { break }
        time.sleep(time.Millisecond / 4)
    }
    testing.expect(t, link.connected && link.requests == 4)
    node := engine.ed_node(&p.ed, 1)
    testing.expect(t, node != nil && node.name == "Look")
    _, has := node.props["exposure"]
    testing.expect(t, !has) // undone
    send(c, "o\"}\n") // completes {"id":5,"op":"redo"}
    for start := time.tick_now(); time.tick_since(start) < LINK_WAIT; {
        engine.ed_link_poll(&link, &p)
        read_some(c, &got)
        if strings.count(strings.to_string(got), `"id":5,"ok":true`) > 0 { break }
        time.sleep(time.Millisecond / 4)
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
    for start := time.tick_now(); time.tick_since(start) < LINK_WAIT; { engine.ed_link_poll(&link, &p); if !link.connected { break }; time.sleep(time.Millisecond / 4) }
    testing.expect(t, !link.connected)
    c2, err2 := net.dial_tcp(net.Endpoint{net.IP4_Loopback, link.port})
    testing.expect(t, err2 == nil)
    if err2 == nil {
        for start := time.tick_now(); time.tick_since(start) < LINK_WAIT; { engine.ed_link_poll(&link, &p); if link.connected { break }; time.sleep(time.Millisecond / 4) }
        testing.expect(t, link.connected && link.clients == 2)
        net.close(c2)
    }
}

// A snapshot far larger than the socket buffer (a mirrored game scene): the
// non-blocking send is partial; the bytes it reports written must not be sent
// again, so the line arrives intact.
@(test)
test_editor_link_large_snapshot :: proc(t: ^testing.T) {
    p: engine.Ed_Proto
    testing.expect(t, engine.ed_proto_init(&p, "."))
    defer engine.ed_proto_destroy(&p)
    for i in 0 ..< 4000 {
        id, _ := engine.ed_create_node(&p.ed, 0, "Aggregate node with a longish name")
        engine.ed_set_prop(&p.ed, id, "bounds_min", [3]f32{f32(i), -1.5, 2.25})
    }
    link: engine.Ed_Link
    testing.expect(t, engine.ed_link_open(&link, 0))
    defer engine.ed_link_close(&link)
    c, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, link.port})
    testing.expect(t, err == nil)
    if err != nil { return }
    defer net.close(c)
    req := `{"id":1,"op":"snapshot"}` + "\n"
    net.send_tcp(c, transmute([]u8)req)
    net.set_blocking(c, false)
    got := make([dynamic]u8)
    defer delete(got)
    buf: [8192]u8
    // bounded by time, not by poll count: under load (tests run in parallel)
    // the socket drains more slowly than a tight poll loop spins
    deadline := time.tick_now()
    for time.duration_seconds(time.tick_since(deadline)) < 10 {
        engine.ed_link_poll(&link, &p)
        for {
            n, e := net.recv_tcp(c, buf[:])
            if e != nil || n <= 0 { break }
            append(&got, ..buf[:n])
        }
        if len(got) > 0 && got[len(got) - 1] == '\n' { break }
        time.sleep(time.Millisecond / 4)
    }
    testing.expect(t, len(got) > 300_000)
    line := strings.trim_space(string(got[:]))
    testing.expect(t, !strings.contains(line, "\n"))
    v, perr := json.parse_string(line, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    testing.expectf(t, perr == nil, "snapshot line is not valid JSON (%v), %d bytes", perr, len(line))
    o, _ := v.(json.Object)
    r, _ := o["result"].(json.Object)
    nodes, _ := r["nodes"].(json.Array)
    testing.expect_value(t, len(nodes), 4000)
}
