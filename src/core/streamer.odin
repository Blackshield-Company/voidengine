package voidengine

// ============================================================================
// streamer — asynchronous cell streaming (G7). The game requests cells by key
// with a priority (lower = sooner, e.g. distance to the camera); background
// worker threads run the game's load proc (file read, decode, mesh build: no
// GL calls) nearest first; the main thread polls finished cells with a
// per-frame budget and uploads / integrates them. Cells that leave range are
// cancelled: pending ones are dropped, in-flight ones are freed through the
// game's free proc when they finish instead of being delivered.
// Internal storage uses the heap allocator (thread-safe).
// ============================================================================

import "base:runtime"
import "core:sync"
import "core:thread"

Stream_Key :: [2]i32

Stream_Load_Proc :: proc(user: rawptr, key: Stream_Key) -> (data: rawptr, ok: bool)
Stream_Free_Proc :: proc(user: rawptr, key: Stream_Key, data: rawptr)

Stream_Result :: struct {
    key:  Stream_Key,
    data: rawptr,
    ok:   bool,
}

@(private="file")
Stream_State :: enum u8 { Pending, Loading, Done, Cancelled }

Streamer :: struct {
    mutex:    sync.Mutex,
    cond:     sync.Cond,
    pending:  [dynamic]Stream_Key,
    priority: map[Stream_Key]f32,
    state:    map[Stream_Key]Stream_State,
    done:     [dynamic]Stream_Result,
    workers:  []^thread.Thread,
    running:  bool,
    paused:   bool,
    load:     Stream_Load_Proc,
    free:     Stream_Free_Proc,
    user:     rawptr,
    loaded:   int, // stats
}

@(private="file")
stream_worker :: proc(t: ^thread.Thread) {
    s := (^Streamer)(t.data)
    for {
        sync.mutex_lock(&s.mutex)
        for s.running && (s.paused || len(s.pending) == 0) { sync.cond_wait(&s.cond, &s.mutex) }
        if !s.running { sync.mutex_unlock(&s.mutex); return }
        // nearest first (ties: request order)
        best := 0
        for k, i in s.pending { if s.priority[k] < s.priority[s.pending[best]] { best = i } }
        key := s.pending[best]
        ordered_remove(&s.pending, best)
        s.state[key] = .Loading
        sync.mutex_unlock(&s.mutex)

        data, ok := s.load(s.user, key)

        sync.mutex_lock(&s.mutex)
        if s.state[key] == .Cancelled {
            // free outside the lock, and only then drop the state, so
            // stream_idle stays false until the cell is really gone
            sync.mutex_unlock(&s.mutex)
            if ok && s.free != nil { s.free(s.user, key, data) }
            sync.mutex_lock(&s.mutex)
            if s.state[key] == .Cancelled {
                delete_key(&s.state, key)
                delete_key(&s.priority, key)
                sync.mutex_unlock(&s.mutex)
                continue
            }
            // re-requested while we were freeing: it has to be loaded again
            s.state[key] = .Pending
            append(&s.pending, key)
            sync.mutex_unlock(&s.mutex)
            continue
        }
        s.state[key] = .Done
        append(&s.done, Stream_Result{key, data, ok})
        s.loaded += 1
        sync.mutex_unlock(&s.mutex)
    }
}

stream_init :: proc(s: ^Streamer, load: Stream_Load_Proc, free: Stream_Free_Proc, user: rawptr, workers := 1, paused := false) {
    heap := runtime.heap_allocator()
    s.load, s.free, s.user = load, free, user
    s.pending = make([dynamic]Stream_Key, heap)
    s.done = make([dynamic]Stream_Result, heap)
    s.priority = make(map[Stream_Key]f32, heap)
    s.state = make(map[Stream_Key]Stream_State, heap)
    s.running = true
    s.paused = paused
    s.workers = make([]^thread.Thread, max(workers, 1), heap)
    for &w in s.workers {
        w = thread.create(stream_worker)
        w.data = s
        w.init_context = runtime.default_context()
        thread.start(w)
    }
}

stream_destroy :: proc(s: ^Streamer) {
    sync.mutex_lock(&s.mutex)
    s.running = false
    sync.cond_broadcast(&s.cond)
    sync.mutex_unlock(&s.mutex)
    heap := runtime.heap_allocator()
    for w in s.workers { thread.join(w); thread.destroy(w) }
    // undelivered results go back through free
    for r in s.done { if r.ok && s.free != nil { s.free(s.user, r.key, r.data) } }
    delete(s.workers, heap)
    delete(s.pending); delete(s.done); delete(s.priority); delete(s.state)
    s^ = {}
}

stream_resume :: proc(s: ^Streamer) {
    sync.mutex_lock(&s.mutex)
    s.paused = false
    sync.cond_broadcast(&s.cond)
    sync.mutex_unlock(&s.mutex)
}

// Requests a cell (or updates a pending one's priority). No-op if it is
// loading, finished or delivered (stream_forget to allow a reload).
stream_request :: proc(s: ^Streamer, key: Stream_Key, priority: f32) {
    sync.mutex_lock(&s.mutex)
    defer sync.mutex_unlock(&s.mutex)
    if st, ok := s.state[key]; ok {
        if st == .Pending { s.priority[key] = priority }
        if st == .Cancelled { s.state[key] = .Loading } // still in flight: deliver it after all
        return
    }
    s.state[key] = .Pending
    s.priority[key] = priority
    append(&s.pending, key)
    sync.cond_signal(&s.cond)
}

// The cell left range: drop it if pending, free it on arrival if loading.
// A delivered cell is the game's to unload; call stream_forget after.
stream_cancel :: proc(s: ^Streamer, key: Stream_Key) {
    sync.mutex_lock(&s.mutex)
    defer sync.mutex_unlock(&s.mutex)
    st, ok := s.state[key]
    if !ok { return }
    switch st {
    case .Pending:
        for k, i in s.pending { if k == key { ordered_remove(&s.pending, i); break } }
        delete_key(&s.state, key)
        delete_key(&s.priority, key)
    case .Loading:
        s.state[key] = .Cancelled
    case .Done, .Cancelled:
    }
}

// Forget a delivered cell so it can be requested again (after unloading it).
stream_forget :: proc(s: ^Streamer, key: Stream_Key) {
    sync.mutex_lock(&s.mutex)
    defer sync.mutex_unlock(&s.mutex)
    if st, ok := s.state[key]; ok && st == .Done {
        delete_key(&s.state, key)
        delete_key(&s.priority, key)
    }
}

// Up to `budget` finished cells, oldest first, for the main thread to
// integrate this frame (temp allocator).
stream_poll :: proc(s: ^Streamer, budget := 4) -> []Stream_Result {
    sync.mutex_lock(&s.mutex)
    defer sync.mutex_unlock(&s.mutex)
    n := min(budget, len(s.done))
    out := make([]Stream_Result, n, context.temp_allocator)
    copy(out, s.done[:n])
    remove_range(&s.done, 0, n)
    return out
}

stream_idle :: proc(s: ^Streamer) -> bool {
    sync.mutex_lock(&s.mutex)
    defer sync.mutex_unlock(&s.mutex)
    if len(s.pending) > 0 || len(s.done) > 0 { return false }
    for _, st in s.state { if st == .Loading || st == .Cancelled { return false } }
    return true
}

// True while the streamer still knows the key (pending, loading, cancelled
// in flight, or finished and not yet forgotten).
stream_is_active :: proc(s: ^Streamer, key: Stream_Key) -> bool {
    sync.mutex_lock(&s.mutex)
    defer sync.mutex_unlock(&s.mutex)
    _, ok := s.state[key]
    return ok
}
