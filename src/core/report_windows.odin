#+build windows
package voidengine

// Windows part of the crash reports (report.odin): Odin's bounds checks raise
// EXCEPTION_ARRAY_BOUNDS_EXCEEDED there instead of a trap signal, and access
// violations are structured exceptions too, so an unhandled-exception filter
// writes the report, then lets Windows continue its normal crash handling.

import "base:runtime"
import "core:fmt"
import win "core:sys/windows"

@(private = "package")
report_windows_install :: proc() {
    win.SetUnhandledExceptionFilter(report_windows_filter)
}

@(private = "file")
report_windows_filter :: proc "system" (info: ^win.EXCEPTION_POINTERS) -> win.LONG {
    context = runtime.default_context()
    code: u32
    if info != nil && info.ExceptionRecord != nil { code = u32(info.ExceptionRecord.ExceptionCode) }
    name := "exception"
    switch code {
    case 0xC0000005: name = "access violation"
    case 0xC000008C: name = "array bounds exceeded (bounds check)"
    case 0xC0000094: name = "integer divide by zero"
    case 0xC00000FD: name = "stack overflow"
    case 0x80000003: name = "breakpoint (trap: panic or assert)"
    case 0xC000001D: name = "illegal instruction (trap)"
    }
    report_crash_from_handler(fmt.tprintf("unhandled exception 0x%08X %s", code, name))
    return win.EXCEPTION_CONTINUE_SEARCH
}
