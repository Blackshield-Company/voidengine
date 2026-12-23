package testutil

import "core:net"
import "core:time"

// Waits until the datagrams this thread has sent to 127.0.0.1 so far can be
// read. Tests that step a virtual clock over real sockets call it before each
// poll: Linux delivers a loopback datagram inside the send call, but nothing
// promises that (a busy Windows machine or a traffic filter hands it over a
// little later), and a tight loop runs through seconds of virtual time in that
// little while. The loopback queue is in order, so once a datagram sent now
// has come back, the earlier ones have been delivered too.
loopback_settle :: proc() {
    sock, err := net.make_bound_udp_socket(net.IP4_Loopback, 0)
    if err != nil { return }
    defer net.close(sock)
    ep, eerr := net.bound_endpoint(sock)
    if eerr != nil { return }
    if net.set_option(sock, .Receive_Timeout, time.Second) != nil { return }
    b := [1]u8{1}
    if _, serr := net.send_udp(sock, b[:], ep); serr != nil { return }
    net.recv_udp(sock, b[:])
}
