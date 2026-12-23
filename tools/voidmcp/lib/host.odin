package voidmcp

// The host side of the tools: binary names, paths, temp files and child
// processes, the same on Linux and Windows. What differs between the two is
// decided by small procs that take `win` as an argument, so the tests cover the
// Windows answers on any machine; only host_kill and host_init touch the
// platform. No shell, no /dev/null, no signals: children run directly, write
// to files and are waited for with a timeout.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

HOST_WINDOWS :: ODIN_OS == .Windows

// A child's output file. Windows hands a child only handles marked inheritable.
@(private="file")
CHILD_OUT :: os.File_Flags{.Write, .Create, .Trunc, .Inheritable}

// Exit code of a command stopped by its time limit (what `timeout` reports).
EXIT_TIMEOUT :: 124

// Once at start-up, before any child runs. On Windows: children find the SDL
// DLLs that lie next to voidmcp.exe wherever their own .exe is, and do not
// inherit the client's stdio pipes (a game would keep them open after us).
host_init :: proc() {
    when HOST_WINDOWS {
        host_no_inherit_stdio()
        if dir, err := os.get_executable_directory(context.temp_allocator); err == nil {
            os.set_env("PATH", fmt.tprintf("%s;%s", dir, os.get_env("PATH", context.temp_allocator)))
        }
    }
}

// ---------------------------------------------------------------------------
// Names and paths
// ---------------------------------------------------------------------------

exe_name :: proc(name: string, win: bool) -> string {
    return win && !strings.has_suffix(name, ".exe") ? fmt.tprintf("%s.exe", name) : name
}

// '/' separated: what the editor protocol, the game and JSON take. A backslash
// is an ordinary file name character on Linux and stays.
path_slashes :: proc(path: string, win: bool) -> string {
    if !win { return path }
    out, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
    return out
}

path_is_abs :: proc(path: string, win: bool) -> bool {
    if strings.has_prefix(path, "/") { return true }
    if !win { return false }
    if strings.has_prefix(path, "\\") { return true }
    return len(path) >= 3 && path[1] == ':' && (path[2] == '/' || path[2] == '\\')
}

// A path from a client: '/' separated, and on Windows /tmp/x means a file in
// the temp folder, as it does in Git Bash.
path_from_client :: proc(path, tmp: string, win: bool) -> string {
    p := path_slashes(path, win)
    if win && strings.has_prefix(p, "/tmp/") { return fmt.tprintf("%s/%s", tmp, p[len("/tmp/"):]) }
    return p
}

// Where a client's path is on disk: absolute paths as they are, others under root.
path_resolve :: proc(root, path, tmp: string, win: bool) -> string {
    p := path_from_client(path, tmp, win)
    return path_is_abs(p, win) ? p : fmt.tprintf("%s/%s", root, p)
}

// The folder for logs, default screenshots and test binaries (no trailing slash).
host_tmp :: proc() -> string {
    when HOST_WINDOWS {
        dir, err := os.temp_directory(context.temp_allocator)
        if err == nil && len(dir) > 0 { return strings.trim_right(path_slashes(dir, true), "/") }
        return "."
    } else {
        return "/tmp"
    }
}

// Where a game binary may be, best first. Windows: absolute, because
// CreateProcess looks relative names up from our folder, not the child's; and
// build-win/ is where tools/windows/ci-build.sh puts every example.
game_candidates :: proc(root_abs, name: string, win: bool) -> []string {
    out := make([dynamic]string, context.temp_allocator)
    if win {
        append(&out, fmt.tprintf("%s/%s", path_slashes(root_abs, true), exe_name(name, true)))
        append(&out, fmt.tprintf("%s/build-win/%s", path_slashes(root_abs, true), exe_name(name, true)))
    } else {
        append(&out, fmt.tprintf("./%s", name)) // run with root as the working directory
    }
    return out[:]
}

// The command that starts a built game, or false when it is not built.
game_binary :: proc(s: ^Server, name: string) -> (cmd: string, ok: bool) {
    abs, err := os.get_absolute_path(s.root, context.temp_allocator)
    if err != nil { abs = s.root }
    for c in game_candidates(abs, name, HOST_WINDOWS) {
        if os.exists(path_is_abs(c, HOST_WINDOWS) ? c : fmt.tprintf("%s/%s", s.root, c)) { return c, true }
    }
    return exe_name(name, HOST_WINDOWS), false
}

// Splits a command line on spaces; "double quotes" keep a part with spaces
// together (C:\Program Files\...). Backslashes are plain characters.
split_command :: proc(line: string, allocator := context.allocator) -> []string {
    out := make([dynamic]string, allocator)
    cur := strings.builder_make(context.temp_allocator)
    quoted, started := false, false
    for i in 0 ..< len(line) {
        c := line[i]
        switch {
        case c == '"': quoted = !quoted; started = true
        case !quoted && (c == ' ' || c == '\t' || c == '\r' || c == '\n'):
            if started { append(&out, strings.clone(strings.to_string(cur), allocator)) }
            strings.builder_reset(&cur)
            started = false
        case: strings.write_byte(&cur, c); started = true
        }
    }
    if started { append(&out, strings.clone(strings.to_string(cur), allocator)) }
    return out[:]
}

// One protocol line as read from stdin: line end (LF or CRLF), blanks and the
// byte order mark a PowerShell pipe puts first are dropped.
clean_line :: proc(line: string) -> string {
    return strings.trim_space(strings.trim_prefix(strings.trim_space(line), "\ufeff"))
}

// ---------------------------------------------------------------------------
// Processes
// ---------------------------------------------------------------------------

// The command as it is started: Linux runs heavy work under nice, and under
// timeout, which also reaches the children of make. Windows has neither
// (its timeout.exe is a different program); run_cmd's own limit does the job.
host_command :: proc(cmd: []string, timeout_s: int, heavy, win: bool) -> []string {
    if win { return cmd }
    full := make([dynamic]string, context.temp_allocator)
    append(&full, "timeout", fmt.tprintf("%d", timeout_s))
    if heavy { append(&full, "nice", "-n", "19") }
    append(&full, ..cmd)
    return full[:]
}

// Runs a command in root, waits (timeout seconds), returns exit code and
// stdout followed by stderr. The output goes through files: nothing blocks on
// a full pipe, and a grandchild that outlives the command cannot hold us up.
run_cmd :: proc(s: ^Server, cmd: []string, timeout_s: int, heavy := false) -> (int, string) {
    @(static) seq: int
    seq += 1
    base := fmt.tprintf("%s/voidmcp-run-%d-%d", host_tmp(), os.get_pid(), seq)
    paths := [2]string{fmt.tprintf("%s.out", base), fmt.tprintf("%s.err", base)}
    files: [2]^os.File
    defer for p in paths { os.remove(p) }
    for p, i in paths {
        err: os.Error
        files[i], err = os.open(p, CHILD_OUT, os.Permissions_Default_File)
        if err != nil {
            if i == 1 { os.close(files[0]) }
            return -1, fmt.tprintf("cannot write %s (%v)", p, err)
        }
    }
    p, err := os.process_start({working_dir = s.root, command = host_command(cmd, timeout_s, heavy, HOST_WINDOWS), stdout = files[0], stderr = files[1]})
    for f in files { os.close(f) }
    if err != nil { return -1, fmt.tprintf("cannot run %v (%v)", cmd, err) }
    // on Linux `timeout` acts first and this limit is only a backstop
    limit := HOST_WINDOWS ? timeout_s : timeout_s + 30
    state, werr := os.process_wait(p, time.Duration(limit) * time.Second)
    code := state.exit_code
    note := ""
    if werr != nil {
        host_kill(p)
        code = EXIT_TIMEOUT
        note = fmt.tprintf("\nstopped after %d s\n", timeout_s)
    }
    out, _ := os.read_entire_file_from_path(paths[0], context.temp_allocator)
    errb, _ := os.read_entire_file_from_path(paths[1], context.temp_allocator)
    return code, fmt.tprintf("%s%s%s%s", string(out), string(errb), note, exit_hint(code))
}

// Starts a command in root that keeps running, output to a log file (never our
// stdout, which is the stdio transport).
host_start :: proc(s: ^Server, cmd: []string, log_path: string) -> (os.Process, os.Error) {
    log, lerr := os.open(log_path, CHILD_OUT, os.Permissions_Default_File)
    if lerr != nil { return {}, lerr }
    defer os.close(log)
    return os.process_start({working_dir = s.root, command = cmd, stdout = log, stderr = log})
}

// Ends a process (on Windows with everything it started) and reaps it.
host_kill :: proc(p: os.Process) {
    when HOST_WINDOWS {
        if tk, err := os.process_start({command = {"taskkill", "/PID", fmt.tprintf("%d", p.pid), "/T", "/F"}}); err == nil {
            if _, werr := os.process_wait(tk, 10 * time.Second); werr != nil { _ = os.process_kill(tk) }
        }
    }
    _ = os.process_kill(p)
    _, _ = os.process_wait(p, 5 * time.Second)
}

// What a Windows status code means, for the ones a set-up mistake causes ("" otherwise).
exit_hint :: proc(code: int) -> string {
    switch u32(code) {
    case 0xC0000135: return "\na DLL was not found: SDL2.dll, SDL2_image.dll and SDL2_mixer.dll belong next to voidmcp.exe (tools/windows/build-voidmcp.sh puts them there)\n"
    case 0xC0000139: return "\na DLL is the wrong version (entry point not found): use the SDL2 DLLs from this Odin's vendor/sdl2\n"
    case 0xC0000005: return "\nthe program crashed (access violation); look for a voidengine-report-*.txt\n"
    }
    return ""
}

// Git Bash for the two targets that are shell scripts (samples, studio-check).
// Not `bash` from PATH: on Windows that is usually WSL's.
git_bash_candidates :: proc(override, git_exec_path, program_files, local_app_data: string) -> []string {
    out := make([dynamic]string, context.temp_allocator)
    if len(override) > 0 { append(&out, path_slashes(override, true)) }
    // C:/Program Files/Git/mingw64/libexec/git-core
    exec := strings.trim_space(path_slashes(git_exec_path, true))
    if i := strings.last_index(exec, "/mingw64/"); i > 0 { append(&out, fmt.tprintf("%s/bin/bash.exe", exec[:i])) }
    if len(program_files) > 0 { append(&out, fmt.tprintf("%s/Git/bin/bash.exe", path_slashes(program_files, true))) }
    if len(local_app_data) > 0 { append(&out, fmt.tprintf("%s/Programs/Git/bin/bash.exe", path_slashes(local_app_data, true))) }
    return out[:]
}

git_bash :: proc(s: ^Server) -> (string, bool) {
    env :: proc(k: string) -> string { return os.get_env(k, context.temp_allocator) }
    code, out := run_cmd(s, {"git", "--exec-path"}, 20)
    for c in git_bash_candidates(env("VOIDMCP_BASH"), code == 0 ? out : "", env("ProgramFiles"), env("LOCALAPPDATA")) {
        if os.exists(c) { return c, true }
    }
    return "", false
}
