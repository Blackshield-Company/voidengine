package voidmcp

import "core:net"
import win32 "core:sys/windows"

@(private)
host_no_inherit_stdio :: proc() {
    for which in ([]win32.DWORD{win32.STD_INPUT_HANDLE, win32.STD_OUTPUT_HANDLE, win32.STD_ERROR_HANDLE}) {
        h := win32.GetStdHandle(which)
        if h != nil && h != win32.INVALID_HANDLE_VALUE { win32.SetHandleInformation(h, win32.HANDLE_FLAG_INHERIT, 0) }
    }
}

// Sockets are inheritable on Windows: a game started from the HTTP transport
// would keep the port and the client's connection open.
@(private)
host_no_inherit_socket :: proc(sock: net.TCP_Socket) {
    win32.SetHandleInformation(win32.HANDLE(uintptr(sock)), win32.HANDLE_FLAG_INHERIT, 0)
}
