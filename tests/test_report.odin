package voidengine_test

import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import engine "../src/core"

// Crash / bug report writer (src/core/report.odin), headless. One test: the
// report state (log ring, app name, GPU line) is process-wide.
@(test)
report_writer :: proc(t: ^testing.T) {
    tmp := os.get_env("TEMP", context.temp_allocator)
    if len(tmp) == 0 { tmp = os.get_env("TMPDIR", context.temp_allocator) }
    if len(tmp) == 0 { tmp = "/tmp" }
    dir := strings.concatenate({tmp, "/ve_report_test"}, context.temp_allocator)
    os.remove_all(dir)
    testing.expect(t, os.make_directory_all(dir) == nil, "make the report dir")
    defer os.remove_all(dir)
    os.set_env("VOIDENGINE_REPORT_DIR", dir)
    defer os.unset_env("VOIDENGINE_REPORT_DIR")
    // no crash hooks here: the test runner keeps its own signal handlers
    os.set_env("VOIDENGINE_REPORT", "0")
    defer os.unset_env("VOIDENGINE_REPORT")

    // log ring: only the last REPORT_LOG_LINES lines are kept, oldest first
    engine.report_log_clear()
    for i in 0 ..< 200 { engine.report_logf("ring line %d.", i) }
    tail := engine.report_log_tail(context.temp_allocator)
    lines := strings.split_lines(strings.trim_right(tail, "\n"), context.temp_allocator)
    testing.expect_value(t, len(lines), engine.REPORT_LOG_LINES)
    testing.expect(t, strings.contains(tail, "ring line 199."), "newest line kept")
    testing.expect(t, !strings.contains(tail, "ring line 50."), "old lines dropped")
    testing.expect(t, strings.index(tail, "ring line 190.") < strings.index(tail, "ring line 199."), "oldest first")
    long := strings.repeat("x", 1000, context.temp_allocator)
    engine.report_log(long)
    testing.expect(t, len(engine.report_log_tail(context.temp_allocator)) < engine.REPORT_LOG_LINES * (engine.REPORT_LOG_LINE_MAX + 1), "long lines are cut")

    // core:log messages go to the tail and on to the next logger
    context.logger = engine.report_logger(log.nil_logger())
    log.info("report logger works")
    testing.expect(t, strings.contains(engine.report_log_tail(context.temp_allocator), "Info: report logger works"), "logger line in the tail")

    // report_start: plain run is not handled; --dump-report writes one
    engine.report_set_gpu("Test GPU / Test Vendor / OpenGL 3.3") // skips the hidden-window probe
    testing.expect(t, !engine.report_start("reporttest", {"reporttest", "--seed", "1"}), "plain run continues")
    testing.expect(t, engine.report_start("reporttest", {"reporttest", "--dump-report"}), "--dump-report handled")

    // the text has every field a bug report needs
    text := engine.report_text("unit test reason", context.temp_allocator)
    for want in ([?]string{"reason:        unit test reason", "app:           reporttest", "engine:        Void Engine " + engine.VOIDENGINE_VERSION,
                           "engine commit:", "odin:          " + ODIN_VERSION, "os:", "cpu:", "logical cores", "gpu:           Test GPU",
                           "command line:", "last 128 log lines:", "reporttest started: reporttest --dump-report", "Info: report logger works"}) {
        testing.expectf(t, strings.contains(text, want), "report text has %q", want)
    }

    // report_write: a voidengine-report-*.txt in VOIDENGINE_REPORT_DIR
    path, ok := engine.report_write("written by the test", context.temp_allocator)
    testing.expect(t, ok, "report written")
    testing.expect(t, strings.has_prefix(path, dir), "in VOIDENGINE_REPORT_DIR")
    testing.expect(t, strings.contains(path, engine.REPORT_FILE_PREFIX) && strings.has_suffix(path, ".txt"), "report file name")
    data, err := os.read_entire_file(path, context.temp_allocator)
    testing.expect(t, err == nil, "report readable")
    testing.expect(t, strings.contains(string(data), "reason:        written by the test"), "reason in the file")
    testing.expect(t, strings.contains(string(data), "ring line 199."), "log tail in the file")
}
