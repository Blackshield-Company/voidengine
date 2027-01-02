#+build !windows
package voidengine_test

// voidmcp child processes on Linux: what outlives its parent, what ignores a
// polite stop, and what a child must not inherit.

import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import mcp "../tools/voidmcp/lib"

// The pids on the lines of `out` are gone, or go within two seconds (an orphan
// is reaped by init).
@(private="file")
expect_gone :: proc(t: ^testing.T, out: string, count: int, loc := #caller_location) {
    n := 0
    for l in strings.split_lines(out, context.temp_allocator) {
        pid, ok := strconv.parse_int(l)
        if !ok { continue }
        n += 1
        alive := true
        for _ in 0 ..< 200 {
            if posix.kill(posix.pid_t(pid), .NONE) != .OK { alive = false; break }
            time.sleep(10 * time.Millisecond)
        }
        testing.expectf(t, !alive, "process %d is still running", pid, loc = loc)
    }
    testing.expect_value(t, n, count, loc = loc)
}

@(test)
test_voidmcp_run_cmd_waits_for_output :: proc(t: ^testing.T) {
    s: mcp.Server
    testing.expect(t, mcp.server_init(&s, "."))
    defer mcp.server_destroy(&s)
    // the direct child returns at once, the one it left behind still writes
    code, out := mcp.run_cmd(&s, {"sh", "-c", "(sleep 0.5; echo BENCH fps 60) &"}, 20)
    testing.expect_value(t, code, 0)
    testing.expect_value(t, out, "BENCH fps 60\n")
    // more than a pipe holds, on both streams
    code, out = mcp.run_cmd(&s, {"sh", "-c", "head -c 300000 /dev/zero | tr '\\0' a; head -c 300000 /dev/zero | tr '\\0' b >&2"}, 20)
    testing.expect_value(t, len(out), 600000)
    // and it is still under the limit
    start := time.tick_now()
    code, out = mcp.run_cmd(&s, {"sh", "-c", "sleep 30 & echo $!"}, 1)
    testing.expect_value(t, code, mcp.EXIT_TIMEOUT)
    testing.expect(t, strings.contains(out, "stopped after 1 s"))
    testing.expect(t, time.tick_since(start) < 10 * time.Second)
    expect_gone(t, out, 1)
}

// bench through a launcher that returns before the game has finished.
@(test)
test_voidmcp_bench_with_detaching_launcher :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "voidmcp_bench")
    game, launcher := test_tmpfile(dir, "templar_valley"), test_tmpfile(dir, "launch.sh")
    exe := os.Permissions_Read_Write_All + os.Permissions_Execute_All
    testing.expect(t, os.write_entire_file(game, "#!/bin/sh\nsleep 0.5\necho \"BENCH fake $*\"\n", exe) == nil)
    testing.expect(t, os.write_entire_file(launcher, "#!/bin/sh\n\"$@\" &\n", exe) == nil)
    s: mcp.Server
    testing.expect(t, mcp.server_init(&s, dir))
    defer mcp.server_destroy(&s)
    s.launcher = {launcher}
    line := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"bench","arguments":{"frames":30}}}`
    out := mcp.mcp_handle(&s, line, context.temp_allocator)
    testing.expectf(t, strings.contains(out, "BENCH fake --size 1920x1080 --bench 30 --quality high") && strings.contains(out, `"isError":false`), "%s", out)
}

@(test)
test_voidmcp_timeout_kills_what_ignores_term :: proc(t: ^testing.T) {
    s: mcp.Server
    testing.expect(t, mcp.server_init(&s, "."))
    defer mcp.server_destroy(&s)
    // the command and its child both ignore TERM
    code, out := mcp.run_cmd(&s, {"sh", "-c", "trap '' TERM; echo $$; sleep 30 & echo $!; wait"}, 1, kill_after_s = 1)
    testing.expect_value(t, code, mcp.EXIT_TIMEOUT)
    expect_gone(t, out, 2)
    // only a child does, and it has closed its output
    code, out = mcp.run_cmd(&s, {"sh", "-c", "(trap '' TERM; exec sleep 30 >/dev/null 2>&1) & echo $!; sleep 30"}, 1, kill_after_s = 1)
    testing.expect_value(t, code, mcp.EXIT_TIMEOUT)
    expect_gone(t, out, 1)
}

@(test)
test_voidmcp_sockets_are_not_inherited :: proc(t: ^testing.T) {
    sock, err := net.listen_tcp({net.IP4_Loopback, 0}, 1)
    testing.expect(t, err == nil)
    defer net.close(sock)
    ep, _ := net.bound_endpoint(sock)
    client, derr := net.dial_tcp(ep)
    testing.expect(t, derr == nil)
    defer net.close(client)
    conn, _, aerr := net.accept_tcp(sock)
    testing.expect(t, aerr == nil)
    defer net.close(conn)
    s: mcp.Server
    testing.expect(t, mcp.server_init(&s, "."))
    defer mcp.server_destroy(&s)
    for f in ([]net.TCP_Socket{sock, conn}) {
        mcp.host_no_inherit_socket(f)
        st: posix.stat_t
        testing.expect(t, posix.fstat(posix.FD(f), &st) == .OK)
        // a child must not see this socket (by inode: other tests own other descriptors)
        _, out := mcp.run_cmd(&s, {"sh", "-c", "ls -l /proc/$$/fd"}, 20)
        testing.expect(t, strings.contains(out, "->"))
        testing.expectf(t, !strings.contains(out, fmt.tprintf("socket:[%d]", st.st_ino)), "inherited: %s", out)
    }
}
