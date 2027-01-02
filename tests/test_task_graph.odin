package voidengine_test

import "core:sync"
import "core:testing"
import engine "../src/core"

@(private="file")
Rec :: struct {
    clock: ^int,
    at:    int, // finish order of this task
    spin:  int,
}

@(private="file")
rec_run :: proc(user: rawptr) {
    r := (^Rec)(user)
    x := 0
    for i in 0 ..< r.spin { x += i ~ (x >> 3) } // some work so waves overlap in time
    if x == -1 { r.spin += 1 }
    r.at = sync.atomic_add(r.clock, 1)
}

// Every task finishes after all of its dependencies, on 4 workers over many
// runs; independent tasks share a wave; a cycle is reported, nothing runs.
@(test)
test_task_graph_order_and_cycles :: proc(t: ^testing.T) {
    g: engine.Task_Graph
    defer engine.task_graph_destroy(&g)
    clock := 0
    recs: [12]Rec
    for &r, i in recs { r.clock = &clock; r.spin = 2000 * (12 - i) }
    names := [12]string{"input", "ai", "physics", "anim", "audio", "camera", "particles", "cull", "ui", "net", "save", "present"}
    ids: [12]int
    for i in 0 ..< 12 { ids[i] = engine.task_add(&g, names[i], rec_run, &recs[i]) }
    edges := [][2]int{{1, 0}, {2, 1}, {3, 2}, {5, 2}, {6, 2}, {7, 5}, {7, 3}, {8, 0}, {9, 0}, {11, 7}, {11, 6}, {11, 8}, {11, 4}, {10, 9}}
    for e in edges { engine.task_after(&g, ids[e[0]], ids[e[1]]) }
    ok, _ := engine.task_graph_build(&g)
    testing.expect(t, ok)
    testing.expect_value(t, len(g.waves), 6) // input -> ai -> physics -> anim/camera -> cull -> present
    testing.expect_value(t, len(g.waves[0]), 2) // input, audio
    js: engine.Job_System
    engine.jobs_init(&js, 4)
    defer engine.jobs_destroy(&js)
    bad := 0
    for _ in 0 ..< 50 {
        clock = 0
        testing.expect(t, engine.task_graph_run(&g, &js))
        for e in edges { if recs[e[0]].at <= recs[e[1]].at { bad += 1 } }
        if clock != 12 { bad += 1 }
    }
    testing.expect_value(t, bad, 0)
    // serial: wave order, then insertion order
    clock = 0
    engine.task_graph_run(&g, nil)
    testing.expect(t, recs[0].at == 0 && recs[4].at == 1 && recs[11].at == 11)
    // a cycle: present -> input
    engine.task_after(&g, ids[0], ids[11])
    ok2, at := engine.task_graph_build(&g)
    testing.expect(t, !ok2 && at != "")
    clock = 0
    testing.expect(t, !engine.task_graph_run(&g, &js))
    testing.expect_value(t, clock, 0)
}
