package voidmcp

import "core:fmt"
import "core:net"
import "core:os"
import "core:time"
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
host_no_inherit_socket :: proc(sock: net.TCP_Socket) {
    win32.SetHandleInformation(win32.HANDLE(uintptr(sock)), win32.HANDLE_FLAG_INHERIT, 0)
}

// Runs a command and returns when it exits or its time is up. The output goes
// through files, not pipes: the linker leaves a helper (mspdbsrv.exe) running
// that would hold a pipe open long after the build is done.
@(private)
host_run :: proc(root: string, cmd: []string, timeout_s, kill_after_s: int) -> (code: int, out: string, timed_out: bool, err: os.Error) {
    @(static) seq: int
    seq += 1
    base := fmt.tprintf("%s/voidmcp-run-%d-%d", host_tmp(), os.get_pid(), seq)
    paths := [2]string{fmt.tprintf("%s.out", base), fmt.tprintf("%s.err", base)}
    defer for p in paths { os.remove(p) }
    p: os.Process
    {
        fo := os.open(paths[0], CHILD_OUT, os.Permissions_Default_File) or_return
        defer os.close(fo)
        fe := os.open(paths[1], CHILD_OUT, os.Permissions_Default_File) or_return
        defer os.close(fe)
        p = os.process_start({working_dir = root, command = cmd, stdout = fo, stderr = fe}) or_return
    }
    state, werr := os.process_wait(p, time.Duration(timeout_s) * time.Second)
    code = state.exit_code
    if werr != nil {
        host_kill(p)
        timed_out = true
    }
    o, _ := os.read_entire_file_from_path(paths[0], context.temp_allocator)
    e, _ := os.read_entire_file_from_path(paths[1], context.temp_allocator)
    out = fmt.tprintf("%s%s", string(o), string(e))
    return
}
