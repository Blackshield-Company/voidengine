package voidengine

// ============================================================================
// task_graph — a frame's systems as tasks with dependencies (G6). Build the
// graph once (task_add + task_after), then task_graph_run each frame: tasks
// are levelled into waves (a task runs after everything it depends on), each
// wave runs in parallel on the job system (jobs.odin; nil = serial, in wave
// then insertion order), and the next wave starts when the wave is done.
// Cycles are reported by task_graph_build instead of deadlocking. Tasks in one
// wave must not write the same data: that is what the edges are for.
// ============================================================================

Task_Proc :: proc(user: rawptr)

Task :: struct {
    name:  string,
    run:   Task_Proc,
    user:  rawptr,
    deps:  [dynamic]int,
    level: int,
}

Task_Graph :: struct {
    tasks:  [dynamic]Task,
    waves:  [dynamic][dynamic]int, // built: task indices per wave
    built:  bool,
}

task_add :: proc(g: ^Task_Graph, name: string, run: Task_Proc, user: rawptr = nil) -> int {
    append(&g.tasks, Task{name = name, run = run, user = user})
    g.built = false
    return len(g.tasks) - 1
}

// `task` runs after `dep` finished.
task_after :: proc(g: ^Task_Graph, task, dep: int) {
    append(&g.tasks[task].deps, dep)
    g.built = false
}

task_graph_destroy :: proc(g: ^Task_Graph) {
    for &t in g.tasks { delete(t.deps) }
    delete(g.tasks)
    for &w in g.waves { delete(w) }
    delete(g.waves)
    g^ = {}
}

// Levels the tasks into waves (longest dependency chain). Returns false and
// the name of a task on a cycle if there is one.
task_graph_build :: proc(g: ^Task_Graph) -> (ok: bool, cycle_at: string) {
    for &w in g.waves { delete(w) }
    clear(&g.waves)
    n := len(g.tasks)
    state := make([]u8, n, context.temp_allocator) // 0 new, 1 on the stack, 2 done
    level := make([]int, n, context.temp_allocator)
    // iterative DFS: level = 1 + max(level of deps)
    Frame :: struct { t, next: int }
    stack := make([dynamic]Frame, 0, 16, context.temp_allocator)
    for root in 0 ..< n {
        if state[root] == 2 { continue }
        append(&stack, Frame{root, 0})
        state[root] = 1
        for len(stack) > 0 {
            top := &stack[len(stack) - 1]
            deps := g.tasks[top.t].deps[:]
            if top.next < len(deps) {
                d := deps[top.next]
                top.next += 1
                switch state[d] {
                case 1: return false, g.tasks[d].name
                case 0: state[d] = 1; append(&stack, Frame{d, 0})
                }
                continue
            }
            lv := 0
            for d in deps { lv = max(lv, level[d] + 1) }
            level[top.t] = lv
            state[top.t] = 2
            pop(&stack)
        }
    }
    for i in 0 ..< n {
        g.tasks[i].level = level[i]
        for len(g.waves) <= level[i] { append(&g.waves, make([dynamic]int)) }
        append(&g.waves[level[i]], i)
    }
    g.built = true
    return true, ""
}

// Runs every task once, wave by wave (builds first if needed). Returns false
// if the graph has a cycle (nothing runs).
task_graph_run :: proc(g: ^Task_Graph, js: ^Job_System) -> bool {
    if !g.built {
        if ok, _ := task_graph_build(g); !ok { return false }
    }
    Ctx :: struct { g: ^Task_Graph, wave: []int }
    for w in g.waves {
        ctx := Ctx{g, w[:]}
        jobs_parallel_for(js, len(w), 1, &ctx, proc(raw: rawptr, start, end: int) {
            c := (^Ctx)(raw)
            for i in start ..< end {
                t := &c.g.tasks[c.wave[i]]
                t.run(t.user)
            }
        })
    }
    return true
}
