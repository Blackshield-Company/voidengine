#+build !windows
package voidmcp

import "core:net"

@(private)
host_no_inherit_stdio :: proc() {}

@(private)
host_no_inherit_socket :: proc(sock: net.TCP_Socket) {}
