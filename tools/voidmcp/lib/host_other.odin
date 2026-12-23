#+build !windows
package voidmcp

import "core:fmt"
import "core:net"
import "core:os"
import "core:sys/posix"
import "core:time"

@(private)
host_no_inherit_stdio :: proc() {} // children get their own stdio

// A game started from the HTTP transport must not keep the port and the
// client's connection open.
host_no_inherit_socket :: proc(sock: net.TCP_Socket) {
    fd := posix.FD(sock)
    if flags := posix.fcntl(fd, .GETFD); flags >= 0 { posix.fcntl(fd, .SETFD, flags | posix.FD_CLOEXEC) }
}

// Runs a command under `timeout` (host_command) and returns when it has exited
// and its output is closed: a launcher may return at once and leave the
// program it started writing. Both waits end with the time limit, and
// whatever is left of the command's process group is killed then.
@(private)
host_run :: proc(root: string, cmd: []string, timeout_s, kill_after_s: int) -> (code: int, out: string, timed_out: bool, err: os.Error) {
    r: [2]^os.File
    defer for f in r { if f != nil { os.close(f) } }
    p: os.Process
    {
        w: [2]^os.File
        defer for f in w { if f != nil { os.close(f) } } // or the pipes never end
        for i in 0 ..< 2 { r[i], w[i] = os.pipe() or_return }
        p = os.process_start({working_dir = root, command = cmd, stdout = w[0], stderr = w[1]}) or_return
    }
    text: [2][dynamic]u8
    for &t in text { t = make([dynamic]u8, context.temp_allocator) }
    closed: [2]bool
    exited, killed := false, false
    buf: [16 * 1024]u8
    start := time.tick_now()
    limit := time.Duration(timeout_s) * time.Second
    // while it runs `timeout` acts first; this is the backstop
    running_limit := limit + time.Duration(kill_after_s + 5) * time.Second
    kill_time: time.Duration
    for {
        idle := true
        for f, i in r {
            if closed[i] { continue }
            has, e := os.pipe_has_data(f)
            n := 0
            if has { n, e = os.read(f, buf[:]) }
            if e != nil { closed[i] = true; continue }
            if n > 0 { append(&text[i], ..buf[:n]); idle = false }
        }
        if !exited {
            state, werr := os.process_wait(p, 0)
            if werr != os.General_Error.Timeout { exited = true; code = state.exit_code }
        }
        if exited && closed[0] && closed[1] { break }
        now := time.tick_since(start)
        if killed {
            if now - kill_time > time.Second { break } // held by a process that left the group
        } else if now >= (exited ? limit : running_limit) {
            posix.killpg(posix.pid_t(p.pid), .SIGKILL)
            killed, timed_out, kill_time = true, true, now
        }
        if idle { time.sleep(5 * time.Millisecond) }
    }
    if !exited { host_kill(p) }
    // `timeout` ended it (124; 137 or its own death by signal 9 after -k): a
    // member of the group that ignored TERM and closed its output is still there
    if !killed && time.tick_since(start) >= limit && (code == EXIT_TIMEOUT || code == 137 || code == 9) {
        posix.killpg(posix.pid_t(p.pid), .SIGKILL)
        timed_out = true
    }
    out = fmt.tprintf("%s%s", string(text[0][:]), string(text[1][:]))
    return
}
