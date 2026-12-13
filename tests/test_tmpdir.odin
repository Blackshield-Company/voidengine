package voidengine_test

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Portable scratch directories for tests: every test that writes files asks
// for its own fresh, empty directory under the OS temp directory
// (os.temp_directory: TMPDIR / TEMP / TMP / GetTempPathW), named after the
// test, the process and a counter so parallel test threads and parallel test
// runs never share one. The directory is removed when the test ends.

@(private = "file")
tmpdir_seq: int

// A fresh directory for this test ("<temp>/ve_test_<name>_<pid>_<n>", '/'
// separated). Removed (with everything in it) when the test finishes.
test_tmpdir :: proc(t: ^testing.T, name: string) -> string {
    base, _ := os.temp_directory(context.temp_allocator)
    if len(base) == 0 { base = "." }
    base, _ = strings.replace_all(base, "\\", "/", context.temp_allocator)
    base = strings.trim_right(base, "/")
    if len(base) == 0 { base = "/" } // the root itself
    n := sync.atomic_add(&tmpdir_seq, 1)
    sep := strings.has_suffix(base, "/") ? "" : "/"
    // the cleanup runs after the test's own allocations are checked: keep the
    // path out of the tracked allocator
    dir := fmt.aprintf("%s%sve_test_%s_%d_%d", base, sep, name, os.get_pid(), n, allocator = runtime.heap_allocator())
    os.remove_all(dir)
    err := os.make_directory_all(dir)
    testing.expectf(t, err == nil, "make temp dir %s: %v", dir, err)
    testing.cleanup(t, proc(p: rawptr) {
        s := (^string)(p)
        os.remove_all(s^)
        delete(s^, runtime.heap_allocator())
        free(s, runtime.heap_allocator())
    }, new_clone(dir, runtime.heap_allocator()))
    return dir
}

// A path inside the test's temp directory (temp allocator).
test_tmpfile :: proc(dir: string, name: string) -> string {
    return fmt.tprintf("%s/%s", dir, name)
}
