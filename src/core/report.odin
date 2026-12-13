package voidengine

// Crash and bug reports: one text file people attach to an issue.
//
// voidengine-report-<YYYYMMDD-HHMMSS>.txt holds the engine version and commit,
// the Odin version the game was built with, OS / arch, CPU, the GPU when a GL
// or Vulkan context existed, the command line and the last lines the engine
// (and the game, through report_log / report_logger) printed.
//
// When one is written:
// - on a crash: a panic or failed assert (when the game sets
//   context.assertion_failure_proc = report_assertion_failure), and on a fatal
//   signal (SIGSEGV, SIGILL from a bounds check or trap, SIGABRT, SIGFPE) or an
//   unhandled Windows exception. engine_init installs the signal / exception
//   hooks for every game; report_start does too, for headless runs.
// - on demand: `--dump-report` (report_start writes one, probing the GPU with a
//   hidden window, and tells main to exit) or VOIDENGINE_REPORT=1 (one more at
//   normal exit, from engine_shutdown or report_exit).
//
// Where: VOIDENGINE_REPORT_DIR, else the working directory when the hooks were
// installed, else the system temp directory. VOIDENGINE_REPORT=0 turns the
// automatic crash hooks off.
//
// Game main, first lines (the templates and genre starters do this):
//
//     context.assertion_failure_proc = ve.report_assertion_failure
//     if ve.report_start("mygame") { return } // --dump-report handled

import "base:runtime"
import "core:c/libc"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/info"
import "core:time"
import gl "vendor:OpenGL"
import SDL "vendor:sdl2"

VOIDENGINE_VERSION :: "0.6.0"
// Set when packaging a build away from the git checkout:
// -define:VOIDENGINE_COMMIT=$(git rev-parse --short HEAD). Empty: the report
// reads the checkout's .git at report time.
VOIDENGINE_COMMIT :: #config(VOIDENGINE_COMMIT, "")
@(private = "file")
REPORT_ENGINE_DIR :: #directory

REPORT_LOG_LINES :: 128
REPORT_LOG_LINE_MAX :: 240
REPORT_FILE_PREFIX :: "voidengine-report-"

@(private = "file")
Report_State :: struct {
    lock:      sync.Mutex,
    lines:     [REPORT_LOG_LINES][REPORT_LOG_LINE_MAX]u8,
    lens:      [REPORT_LOG_LINES]int,
    next:      int, // slot of the next line
    count:     int, // lines held (<= REPORT_LOG_LINES)
    start:     time.Tick,
    started:   bool,
    app:       string,
    dir:       string,
    gpu:       string,
    hooks:     bool,
    crashed:   bool, // one crash report per process (assert + its trap signal)
    at_exit:   bool, // VOIDENGINE_REPORT=1
    exit_done: bool,
}

@(private = "file")
rep: Report_State

@(private = "file")
report_now_tick :: proc() -> time.Tick {
    if !rep.started { rep.start = time.tick_now(); rep.started = true }
    return time.tick_now()
}

// Add one line to the report's log tail (kept: the last REPORT_LOG_LINES, each
// cut to REPORT_LOG_LINE_MAX bytes). Thread safe; nothing is printed.
report_log :: proc(line: string) {
    t := time.duration_seconds(time.tick_diff(rep.start, report_now_tick()))
    buf: [REPORT_LOG_LINE_MAX]u8
    s := fmt.bprintf(buf[:], "[%.3fs] %s", t, strings.trim_right(line, "\r\n"))
    sync.mutex_lock(&rep.lock)
    defer sync.mutex_unlock(&rep.lock)
    slot := &rep.lines[rep.next]
    n := copy(slot[:], s)
    rep.lens[rep.next] = n
    rep.next = (rep.next + 1) % REPORT_LOG_LINES
    rep.count = min(rep.count + 1, REPORT_LOG_LINES)
}

report_logf :: proc(format: string, args: ..any) {
    report_log(fmt.tprintf(format, ..args))
}

// fmt.eprintln that also lands in the report's log tail (the engine's own
// warnings and errors go through this).
report_eprintln :: proc(args: ..any, sep := " ", flush := true) {
    fmt.eprintln(..args, sep = sep, flush = flush)
    report_log(fmt.tprint(..args, sep = sep))
}

// fmt.println that also lands in the report's log tail.
report_println :: proc(args: ..any, sep := " ", flush := true) {
    fmt.println(..args, sep = sep, flush = flush)
    report_log(fmt.tprint(..args, sep = sep))
}

// The log tail, oldest line first, one per line. Allocated with `allocator`.
report_log_tail :: proc(allocator := context.allocator) -> string {
    sb := strings.builder_make(allocator)
    report_log_tail_to(&sb, false)
    return strings.to_string(sb)
}

@(private = "file")
report_log_tail_to :: proc(sb: ^strings.Builder, crashing: bool) {
    // a crash may come from inside report_log: do not wait on the lock then
    locked := true
    if crashing { locked = sync.mutex_try_lock(&rep.lock) } else { sync.mutex_lock(&rep.lock) }
    defer if locked { sync.mutex_unlock(&rep.lock) }
    first := (rep.next - rep.count + REPORT_LOG_LINES) % REPORT_LOG_LINES
    for i in 0 ..< rep.count {
        k := (first + i) % REPORT_LOG_LINES
        strings.write_string(sb, string(rep.lines[k][:rep.lens[k]]))
        strings.write_byte(sb, '\n')
    }
}

// Forget the log tail (tests).
report_log_clear :: proc() {
    sync.mutex_lock(&rep.lock)
    defer sync.mutex_unlock(&rep.lock)
    rep.next, rep.count = 0, 0
}

// The GPU line of the report (gl3d / vk3d set it when their context exists).
report_set_gpu :: proc(gpu: string) {
    if gpu == rep.gpu { return }
    delete(rep.gpu, runtime.heap_allocator())
    rep.gpu = strings.clone(gpu, runtime.heap_allocator()) // process lifetime
    report_log(fmt.tprint("gpu:", gpu))
}

report_gpu :: proc() -> string { return rep.gpu }

// A core:log logger that keeps every message in the report's log tail and
// passes it on to `next` (default: the current context.logger).
report_logger :: proc(next := context.logger) -> runtime.Logger {
    data := new(runtime.Logger, runtime.heap_allocator()) // lives as long as the logger
    data^ = next
    return runtime.Logger{report_logger_proc, data, next.lowest_level, next.options}
}

@(private = "file")
report_logger_proc :: proc(data: rawptr, level: runtime.Logger_Level, text: string, options: runtime.Logger_Options, location := #caller_location) {
    report_log(fmt.tprintf("%v: %s", level, text))
    next := (^runtime.Logger)(data)
    if next != nil && next.procedure != nil && level >= next.lowest_level {
        next.procedure(next.data, level, text, options, location)
    }
}

// Call first in main. Names the game in reports, remembers where to write them,
// installs the crash hooks (unless VOIDENGINE_REPORT=0) and handles the
// on-demand switches: with `--dump-report` among `args` (default os.args) it
// writes a report now and returns true (main should return); with
// VOIDENGINE_REPORT=1 one more is written at normal exit.
// An empty `app` names the game after its executable.
report_start :: proc(app: string, args: []string = nil) -> (handled: bool) {
    report_now_tick()
    a := args if args != nil else os.args
    name := app
    if len(name) == 0 && len(a) > 0 {
        name = a[0][max(strings.last_index_byte(a[0], '/'), strings.last_index_byte(a[0], '\\')) + 1:]
        name = strings.trim_suffix(name, ".exe")
    }
    delete(rep.app, runtime.heap_allocator())
    rep.app = strings.clone(name, runtime.heap_allocator()) // process lifetime
    report_install_hooks()
    report_log(fmt.tprintf("%s started: %s", rep.app, strings.join(a, " ", context.temp_allocator)))
    for x, i in a {
        if i > 0 && x == "--dump-report" {
            report_probe_gpu()
            path, ok := report_write("on demand (--dump-report)")
            if ok { fmt.eprintln(rep.app, "report written:", path); delete(path) } else { fmt.eprintln(rep.app, "could not write a report") }
            return true
        }
    }
    return false
}

// Directory reports go to (see the top of this file).
report_dir :: proc() -> string {
    if env := os.get_env("VOIDENGINE_REPORT_DIR", context.temp_allocator); len(env) > 0 { return env }
    if len(rep.dir) > 0 { return rep.dir }
    cwd, _ := os.get_working_directory(context.temp_allocator)
    return cwd
}

// Installs the crash hooks once: fatal signals everywhere, plus an unhandled-
// exception filter on Windows. Each writes a crash report, then lets the
// process die as it would have (default handler, re-raised). Also reads
// VOIDENGINE_REPORT. engine_init and report_start call it.
report_install_hooks :: proc() {
    report_now_tick()
    env := os.get_env("VOIDENGINE_REPORT", context.temp_allocator)
    if env == "1" { rep.at_exit = true }
    if rep.hooks || env == "0" { return }
    rep.hooks = true
    if len(rep.dir) == 0 {
        cwd, _ := os.get_working_directory(runtime.heap_allocator()) // process lifetime
        rep.dir = cwd
    }
    for sig in ([?]i32{libc.SIGSEGV, libc.SIGILL, libc.SIGABRT, libc.SIGFPE}) {
        libc.signal(sig, report_signal_handler)
    }
    when ODIN_OS == .Windows { report_windows_install() }
}

// Use as context.assertion_failure_proc: writes a crash report for a panic,
// failed assert or unreachable, then fails the way Odin's default does.
report_assertion_failure :: proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
    if !rep.crashed {
        rep.crashed = true
        reason := fmt.tprintf("%s: %s at %s(%d:%d) in %s", prefix, message, loc.file_path, loc.line, loc.column, loc.procedure)
        report_log(reason)
        if path, ok := report_write_crash(reason); ok { fmt.eprintln("crash report written:", path, "(attach it to the issue)") }
    }
    runtime.default_assertion_failure_proc(prefix, message, loc)
}

@(private = "file")
report_signal_handler :: proc "c" (sig: i32) {
    context = runtime.default_context()
    name := "signal"
    switch sig {
    case libc.SIGSEGV: name = "SIGSEGV (invalid memory access)"
    case libc.SIGILL:  name = "SIGILL (trap: bounds check, panic or illegal instruction)"
    case libc.SIGABRT: name = "SIGABRT (abort)"
    case libc.SIGFPE:  name = "SIGFPE (arithmetic error)"
    }
    report_crash_from_handler(fmt.tprintf("fatal signal %d %s", sig, name))
    libc.signal(sig, auto_cast libc.SIG_DFL)
    libc.raise(sig)
}

// One crash report per process (a failed assert's report comes first, its trap
// signal or exception after it writes nothing).
@(private = "package")
report_crash_from_handler :: proc(reason: string) {
    if rep.crashed { return }
    rep.crashed = true
    if path, ok := report_write_crash(reason); ok {
        fmt.eprintln("crash report written:", path, "(attach it to the issue)")
    }
}

@(private = "file")
report_write_crash :: proc(reason: string) -> (string, bool) {
    return report_write_impl(reason, true)
}

// Called by engine_shutdown; call it yourself before exiting from a headless
// path. With VOIDENGINE_REPORT=1 writes the at-exit report (once).
report_exit :: proc() {
    if !rep.at_exit || rep.exit_done { return }
    rep.exit_done = true
    if path, ok := report_write("at exit (VOIDENGINE_REPORT=1)"); ok { fmt.eprintln("report written:", path); delete(path) }
}

// Writes a report now; returns its path (allocated with `allocator`). Usable
// any time (tests, a debug key).
report_write :: proc(reason: string, allocator := context.allocator) -> (path: string, ok: bool) {
    context.allocator = allocator
    return report_write_impl(reason, false)
}

// The report text (what report_write writes). Allocated with `allocator`.
report_text :: proc(reason: string, allocator := context.allocator) -> string {
    sb := strings.builder_make(allocator)
    report_text_to(&sb, reason, false)
    return strings.to_string(sb)
}

@(private = "file")
report_write_impl :: proc(reason: string, crashing: bool) -> (path: string, ok: bool) {
    sb := strings.builder_make(context.temp_allocator)
    report_text_to(&sb, reason, crashing)
    now := time.now()
    y, mo, d := time.date(now)
    h, mi, s := time.clock(now)
    stamp := fmt.tprintf("%s%04d%02d%02d-%02d%02d%02d", REPORT_FILE_PREFIX, y, int(mo), d, h, mi, s)
    dirs := [2]string{report_dir(), os.get_env("TEMP", context.temp_allocator)}
    if len(dirs[1]) == 0 { dirs[1] = os.get_env("TMPDIR", context.temp_allocator) }
    when ODIN_OS != .Windows { if len(dirs[1]) == 0 { dirs[1] = "/tmp" } }
    for dir in dirs {
        if len(dir) == 0 { continue }
        p := report_join(dir, strings.concatenate({stamp, ".txt"}, context.temp_allocator))
        for n := 2; os.exists(p) && n < 100; n += 1 { // two in the same second
            p = report_join(dir, fmt.tprintf("%s-%d.txt", stamp, n))
        }
        if os.write_entire_file(p, strings.to_string(sb)) == nil {
            return strings.clone(p), true
        }
    }
    return "", false
}

@(private = "file")
report_text_to :: proc(sb: ^strings.Builder, reason: string, crashing: bool) {
    now := time.now()
    y, mo, d := time.date(now)
    h, mi, s := time.clock(now)
    line :: proc(sb: ^strings.Builder, key, value: string) { fmt.sbprintf(sb, "%-14s %s\n", key, value) }
    strings.write_string(sb, "Void Engine report (attach this file to the issue)\n\n")
    line(sb, "reason:", reason)
    line(sb, "time (UTC):", fmt.tprintf("%04d-%02d-%02d %02d:%02d:%02d", y, int(mo), d, h, mi, s))
    line(sb, "app:", len(rep.app) > 0 ? rep.app : "(unnamed; call report_start)")
    line(sb, "engine:", "Void Engine " + VOIDENGINE_VERSION)
    line(sb, "engine commit:", report_commit())
    line(sb, "odin:", fmt.tprintf("%s:%s (the compiler this build was made with)", ODIN_VERSION, ODIN_VERSION_HASH))
    line(sb, "build:", fmt.tprintf("%v%s", ODIN_OPTIMIZATION_MODE, ODIN_DEBUG ? " debug" : ""))
    osv := fmt.tprintf("%v %v", ODIN_OS, ODIN_ARCH)
    if v, vok := info.os_version(context.temp_allocator); vok && len(v.full) > 0 { osv = fmt.tprintf("%s (%s)", osv, v.full) }
    line(sb, "os:", osv)
    line(sb, "cpu:", fmt.tprintf("%s, %d logical cores", strings.trim_space(info.cpu_name()), os.get_processor_core_count()))
    if total, _, _, _, rok := info.ram_stats(); rok { line(sb, "ram:", fmt.tprintf("%d MiB", total / (1024 * 1024))) }
    line(sb, "gpu:", len(rep.gpu) > 0 ? rep.gpu : "none seen (no GL or Vulkan context in this run)")
    for k in ([?]string{"SDL_VIDEODRIVER", "XDG_SESSION_TYPE"}) {
        if v := os.get_env(k, context.temp_allocator); len(v) > 0 { line(sb, "env:", fmt.tprintf("%s=%s", k, v)) }
    }
    cwd, _ := os.get_working_directory(context.temp_allocator)
    line(sb, "working dir:", cwd)
    line(sb, "command line:", strings.join(os.args, " ", context.temp_allocator))
    fmt.sbprintf(sb, "\nlast %d log lines:\n", rep.count)
    report_log_tail_to(sb, crashing)
}

// "abc1234" from the build define, else from the engine checkout's .git
// (HEAD, its ref file or packed-refs), else "unknown".
report_commit :: proc() -> string {
    if len(VOIDENGINE_COMMIT) > 0 { return VOIDENGINE_COMMIT }
    git := report_join(report_join(report_join(REPORT_ENGINE_DIR, ".."), ".."), ".git")
    head_b, err := os.read_entire_file(report_join(git, "HEAD"), context.temp_allocator)
    if err != nil { return "unknown (not built from a git checkout; build with -define:VOIDENGINE_COMMIT=...)" }
    head := strings.trim_space(string(head_b))
    if !strings.has_prefix(head, "ref: ") { return report_short(head) }
    ref := head[5:]
    if b, rerr := os.read_entire_file(report_join(git, ref), context.temp_allocator); rerr == nil {
        return fmt.tprintf("%s (%s)", report_short(strings.trim_space(string(b))), ref)
    }
    if b, perr := os.read_entire_file(report_join(git, "packed-refs"), context.temp_allocator); perr == nil {
        for l in strings.split_lines(string(b), context.temp_allocator) {
            if strings.has_suffix(l, ref) && strings.index_byte(l, ' ') == len(l) - len(ref) - 1 { return fmt.tprintf("%s (%s)", report_short(l[:strings.index_byte(l, ' ')]), ref) }
        }
    }
    return fmt.tprintf("unknown (%s)", ref)
}

@(private = "file")
report_join :: proc(dir, name: string) -> string {
    if strings.has_suffix(dir, "/") || strings.has_suffix(dir, "\\") { return strings.concatenate({dir, name}, context.temp_allocator) }
    return strings.concatenate({dir, "/", name}, context.temp_allocator)
}

@(private = "file")
report_short :: proc(sha: string) -> string { return sha[:min(len(sha), 12)] }

// GL strings for the GPU line (gl3d_load_gl_procs calls it once GL is loaded).
report_gpu_from_gl :: proc() {
    if gl.GetString == nil { return }
    renderer := string(gl.GetString(gl.RENDERER))
    if len(renderer) == 0 { return }
    report_set_gpu(fmt.tprintf("%s / %s / OpenGL %s", renderer, string(gl.GetString(gl.VENDOR)), string(gl.GetString(gl.VERSION))))
}

// The SDL 2D renderer's GL strings, when SDL renders through OpenGL (its
// context is current after SDL_CreateRenderer).
report_gpu_from_sdl_gl :: proc() {
    gl.load_up_to(2, 0, SDL.gl_set_proc_address)
    report_gpu_from_gl()
}

// --dump-report without a running renderer: a hidden 1x1 window with a GL 3.3
// context to read the GPU strings, then everything is closed again.
@(private = "file")
report_probe_gpu :: proc() {
    if len(rep.gpu) > 0 { return }
    had_video := SDL.WasInit(SDL.INIT_VIDEO) != {}
    if !had_video && SDL.InitSubSystem(SDL.INIT_VIDEO) != 0 {
        report_set_gpu(fmt.tprintf("unknown (SDL video init failed: %s)", SDL.GetError()))
        return
    }
    defer if !had_video { SDL.QuitSubSystem(SDL.INIT_VIDEO) }
    SDL.GL_SetAttribute(.CONTEXT_MAJOR_VERSION, 3)
    SDL.GL_SetAttribute(.CONTEXT_MINOR_VERSION, 3)
    SDL.GL_SetAttribute(.CONTEXT_PROFILE_MASK, i32(SDL.GLprofile.CORE))
    w := SDL.CreateWindow("report", 0, 0, 1, 1, SDL.WINDOW_OPENGL | SDL.WINDOW_HIDDEN)
    if w == nil { report_set_gpu(fmt.tprintf("unknown (no window: %s)", SDL.GetError())); return }
    defer SDL.DestroyWindow(w)
    ctx := SDL.GL_CreateContext(w)
    if ctx == nil { report_set_gpu(fmt.tprintf("unknown (no OpenGL 3.3 context: %s)", SDL.GetError())); return }
    defer SDL.GL_DeleteContext(ctx)
    gl.load_up_to(3, 3, SDL.gl_set_proc_address)
    report_gpu_from_gl()
}
