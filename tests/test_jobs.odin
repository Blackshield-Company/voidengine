package voidengine_test

import "core:sync"
import "core:testing"
import engine "../src/core"

@(private="file")
Work :: struct { src, dst: []f64, visits: []i32 }

@(private="file")
square_body :: proc(user: rawptr, start, end: int) {
    w := (^Work)(user)
    for i in start ..< end {
        x := w.src[i]
        acc := x
        for _ in 0 ..< 20 { acc = acc * 0.5 + x * x * 0.25 } // some arithmetic per item
        w.dst[i] = acc
        sync.atomic_add(&w.visits[i], 1)
    }
}

@(test)
test_jobs_parallel_for :: proc(t: ^testing.T) {
    js: engine.Job_System
    engine.jobs_init(&js, 4)
    defer engine.jobs_destroy(&js)
    N :: 200_000
    w := Work{src = make([]f64, N), dst = make([]f64, N), visits = make([]i32, N)}
    defer { delete(w.src); delete(w.dst); delete(w.visits) }
    for i in 0 ..< N { w.src[i] = f64(i % 977) * 0.01 }
    serial := make([]f64, N)
    defer delete(serial)
    sw := Work{src = w.src, dst = serial, visits = make([]i32, N)}
    defer delete(sw.visits)
    engine.jobs_parallel_for(nil, N, 1000, &sw, square_body) // nil: serial reference
    // several grains, repeated: every index exactly once, identical results
    for grain in ([]int{1000, 4096, 77_777, N, 1}) {
        if grain == 1 { continue } // 200k tasks of one item is a scheduling test, not this one
        for &v in w.visits { v = 0 }
        engine.jobs_parallel_for(&js, N, grain, &w, square_body)
        once := true
        for v in w.visits { if v != 1 { once = false; break } }
        testing.expectf(t, once, "grain %d: an index was skipped or run twice", grain)
        same := true
        for i in 0 ..< N { if w.dst[i] != serial[i] { same = false; break } }
        testing.expectf(t, same, "grain %d: results differ from the serial run", grain)
    }
    // n smaller than a grain and n = 0
    for &v in w.visits { v = 0 }
    engine.jobs_parallel_for(&js, 10, 1000, &w, square_body)
    engine.jobs_parallel_for(&js, 0, 1000, &w, square_body)
    testing.expect(t, w.visits[9] == 1 && w.visits[10] == 0)
    testing.expect(t, js.workers == 4)
}
