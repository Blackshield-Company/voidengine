package voidengine_test

import "base:runtime"
import "core:sync"
import "core:testing"
import engine "../src/core"

@(private="file")
Loader :: struct {
    mutex:  sync.Mutex,
    order:  [dynamic]engine.Stream_Key,
    freed:  int,
    gate:   sync.Sema, // when blocking: each load waits for a post
    block:  bool,
}

@(private="file")
Cell :: struct { key: engine.Stream_Key, sum: i64 }

@(private="file")
load_cell :: proc(user: rawptr, key: engine.Stream_Key) -> (rawptr, bool) {
    l := (^Loader)(user)
    if l.block { sync.sema_wait(&l.gate) }
    c := new(Cell, runtime.heap_allocator())
    c.key = key
    for i in 0 ..< 20_000 { c.sum += i64(i) * i64(key.x + 3) + i64(key.y) } // "decode"
    sync.mutex_lock(&l.mutex)
    append(&l.order, key)
    sync.mutex_unlock(&l.mutex)
    return c, key.x != 99 // cell 99 fails to load
}

@(private="file")
free_cell :: proc(user: rawptr, key: engine.Stream_Key, data: rawptr) {
    l := (^Loader)(user)
    free((^Cell)(data), runtime.heap_allocator())
    sync.mutex_lock(&l.mutex)
    l.freed += 1
    sync.mutex_unlock(&l.mutex)
}

@(private="file")
drain :: proc(s: ^engine.Streamer, got: ^[dynamic]engine.Stream_Result) {
    for !engine.stream_idle(s) {
        for r in engine.stream_poll(s, 3) { append(got, r) }
        free_all(context.temp_allocator)
    }
    for r in engine.stream_poll(s, 1000) { append(got, r) }
}

@(test)
test_streamer :: proc(t: ^testing.T) {
    l := Loader{order = make([dynamic]engine.Stream_Key, runtime.heap_allocator())}
    defer delete(l.order)
    s: engine.Streamer
    // paused: queue a 5x5 ring around the camera first, then let one worker go
    engine.stream_init(&s, load_cell, free_cell, &l, workers = 1, paused = true)
    for z in i32(-2) ..= 2 { for x in i32(-2) ..= 2 { engine.stream_request(&s, {x, z}, f32(x * x + z * z)) } }
    engine.stream_request(&s, {0, 0}, 0) // duplicate: ignored
    engine.stream_cancel(&s, {2, 2})      // left range before it started: dropped
    engine.stream_resume(&s)
    got := make([dynamic]engine.Stream_Result, runtime.heap_allocator())
    defer delete(got)
    drain(&s, &got)
    testing.expect_value(t, len(got), 24)
    testing.expect_value(t, len(l.order), 24)
    // nearest first: priorities never decrease along the load order
    prev := f32(-1)
    sorted := true
    for k in l.order { p := f32(k.x * k.x + k.y * k.y); if p < prev { sorted = false }; prev = p }
    testing.expect(t, sorted && l.order[0] == {0, 0})
    for r in got {
        c := (^Cell)(r.data)
        testing.expect(t, r.ok && c.key == r.key)
        free(c, runtime.heap_allocator())
    }
    engine.stream_destroy(&s)

    // in flight when cancelled: freed by the streamer, never delivered; failures delivered as not ok
    l2 := Loader{order = make([dynamic]engine.Stream_Key, runtime.heap_allocator()), block = true}
    defer delete(l2.order)
    s2: engine.Streamer
    engine.stream_init(&s2, load_cell, free_cell, &l2, workers = 2)
    engine.stream_request(&s2, {7, 7}, 1)
    engine.stream_request(&s2, {99, 0}, 2)
    // wait until both are loading, then cancel one and release the loads
    for {
        sync.mutex_lock(&s2.mutex)
        n := len(s2.pending)
        sync.mutex_unlock(&s2.mutex)
        if n == 0 { break }
    }
    engine.stream_cancel(&s2, {7, 7})
    sync.sema_post(&l2.gate, 2)
    got2 := make([dynamic]engine.Stream_Result, runtime.heap_allocator())
    defer delete(got2)
    drain(&s2, &got2)
    testing.expect_value(t, len(got2), 1)
    testing.expect(t, len(got2) == 1 && got2[0].key == {99, 0} && !got2[0].ok)
    if len(got2) == 1 { free((^Cell)(got2[0].data), runtime.heap_allocator()) }
    testing.expect_value(t, l2.freed, 1) // the cancelled cell
    // forget + request again reloads
    l2.block = false
    engine.stream_forget(&s2, {99, 0})
    engine.stream_request(&s2, {99, 0}, 0)
    clear(&got2)
    drain(&s2, &got2)
    testing.expect_value(t, len(got2), 1)
    for r in got2 { free((^Cell)(r.data), runtime.heap_allocator()) }
    engine.stream_destroy(&s2)
}
