package voidengine

// ============================================================================
// jobs — a small job system for parallel systems (G6): a persistent pool of
// worker threads and a blocking parallel_for that splits [0, n) into chunks
// of `grain` items. The body must only write state owned by its range (the
// sparse-set pools in ecs.odin are plain arrays, so a system can split its
// dense array this way). Results are deterministic when each index's work is
// independent. Uses the heap allocator internally (thread-safe), never the
// caller's tracking allocator.
// ============================================================================

import "base:runtime"
import "core:os"
import "core:sync"
import "core:thread"

Job_System :: struct {
    pool:    thread.Pool,
    workers: int,
    started: bool,
}

Job_Body :: proc(user: rawptr, start, end: int)

@(private="file")
Job_Chunk :: struct {
    body:       Job_Body,
    user:       rawptr,
    start, end: int,
    wg:         ^sync.Wait_Group,
}

// workers <= 0: one per core minus one (at least 1).
jobs_init :: proc(js: ^Job_System, workers := 0) {
    n := workers > 0 ? workers : max(os.get_processor_core_count() - 1, 1)
    js.workers = n
    thread.pool_init(&js.pool, runtime.heap_allocator(), n)
    thread.pool_start(&js.pool)
    js.started = true
}

jobs_destroy :: proc(js: ^Job_System) {
    if !js.started { return }
    thread.pool_finish(&js.pool)
    for { if _, ok := thread.pool_pop_done(&js.pool); !ok { break } }
    thread.pool_destroy(&js.pool)
    js^ = {}
}

@(private="file")
job_run :: proc(t: thread.Task) {
    c := (^Job_Chunk)(t.data)
    c.body(c.user, c.start, c.end)
    sync.wait_group_done(c.wg)
}

// Runs body over [0, n) in chunks of `grain` on the workers and the calling
// thread; returns when every chunk is done. js = nil runs serially.
jobs_parallel_for :: proc(js: ^Job_System, n, grain: int, user: rawptr, body: Job_Body) {
    if n <= 0 { return }
    g := max(grain, 1)
    chunks := (n + g - 1) / g
    if js == nil || !js.started || chunks == 1 {
        body(user, 0, n)
        return
    }
    heap := runtime.heap_allocator()
    data := make([]Job_Chunk, chunks, heap)
    defer delete(data, heap)
    wg: sync.Wait_Group
    sync.wait_group_add(&wg, chunks - 1)
    for i in 1 ..< chunks {
        data[i] = {body = body, user = user, start = i * g, end = min((i + 1) * g, n), wg = &wg}
        thread.pool_add_task(&js.pool, heap, job_run, &data[i], i)
    }
    body(user, 0, min(g, n)) // the caller takes the first chunk
    sync.wait_group_wait(&wg)
    for { if _, ok := thread.pool_pop_done(&js.pool); !ok { break } }
}
