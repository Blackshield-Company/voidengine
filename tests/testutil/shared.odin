package testutil

import "core:sync"
import "core:testing"
import "core:time"

// For tests that use one of the engine's per-process tables (the glyph and
// image atlases, which renderers use from one thread): tests run in parallel,
// so each holds the table's lock to its end. A test that crashes never lets
// go; the time limit then fails the ones waiting instead of hanging the run.
@(deferred_in = shared_unlock)
shared_lock :: proc(t: ^testing.T, m: ^sync.Mutex) {
    testing.set_fail_timeout(t, 2 * time.Minute)
    sync.mutex_lock(m)
}

@(private = "file")
shared_unlock :: proc(t: ^testing.T, m: ^sync.Mutex) { sync.mutex_unlock(m) }
