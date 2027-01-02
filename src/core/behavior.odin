package voidengine

// ============================================================================
// behavior — decision making for AI agents (G5):
//   * behaviour trees: one immutable Bt_Tree shared by any number of agents,
//     each with its own Bt_Instance (cursors, timers, counters). Sequence
//     remembers its running child; Selector is reactive (re-checks higher
//     priority branches every tick and aborts a lower running branch when a
//     higher one takes over). Decorators: Inverter, Succeeder, Repeat,
//     Cooldown. Leaves are plain procs over the game's `user` pointer.
//   * utility scoring: response curves and a pick with hysteresis so an
//     agent does not flip between two near-equal options every frame.
// ============================================================================

import "core:math"

Bt_Status :: enum u8 { Failure, Success, Running }

Bt_Kind :: enum u8 { Sequence, Selector, Inverter, Succeeder, Repeat, Cooldown, Leaf }

Bt_Leaf_Proc :: proc(user: rawptr, dt: f32) -> Bt_Status

Bt_Node :: struct {
    kind:     Bt_Kind,
    name:     string,
    children: []int,
    leaf:     Bt_Leaf_Proc,
    count:    int, // Repeat: times (0 = forever)
    secs:     f32, // Cooldown: seconds after a success
    condition: bool, // Leaf that only checks state: re-checked when a Sequence resumes past it
}

Bt_Tree :: struct {
    nodes: [dynamic]Bt_Node,
    root:  int,
}

Bt_Instance :: struct {
    cursor:  []int,  // Sequence: running child
    counter: []int,  // Repeat: completed runs
    timer:   []f32,  // Cooldown: seconds left
    running: []bool, // node returned Running last time it was ticked
    trace:   [dynamic]int, // leaves ticked during the last bt_tick (debugging, tests)
}

@(private="file")
bt_add :: proc(t: ^Bt_Tree, n: Bt_Node) -> int {
    append(&t.nodes, n)
    t.root = len(t.nodes) - 1 // the last node built is the root unless set
    return len(t.nodes) - 1
}

bt_leaf      :: proc(t: ^Bt_Tree, name: string, f: Bt_Leaf_Proc) -> int { return bt_add(t, {kind = .Leaf, name = name, leaf = f}) }
// A condition leaf (must not return Running): a Sequence resuming a running
// child re-checks the conditions before it and aborts if one now fails.
bt_condition :: proc(t: ^Bt_Tree, name: string, f: Bt_Leaf_Proc) -> int { return bt_add(t, {kind = .Leaf, name = name, leaf = f, condition = true}) }
bt_sequence  :: proc(t: ^Bt_Tree, children: ..int) -> int { return bt_add(t, {kind = .Sequence, children = clone_ints(children)}) }
bt_selector  :: proc(t: ^Bt_Tree, children: ..int) -> int { return bt_add(t, {kind = .Selector, children = clone_ints(children)}) }
bt_inverter  :: proc(t: ^Bt_Tree, child: int) -> int { return bt_add(t, {kind = .Inverter, children = clone_ints({child})}) }
bt_succeeder :: proc(t: ^Bt_Tree, child: int) -> int { return bt_add(t, {kind = .Succeeder, children = clone_ints({child})}) }
bt_repeat    :: proc(t: ^Bt_Tree, child: int, count := 0) -> int { return bt_add(t, {kind = .Repeat, children = clone_ints({child}), count = count}) }
bt_cooldown  :: proc(t: ^Bt_Tree, child: int, secs: f32) -> int { return bt_add(t, {kind = .Cooldown, children = clone_ints({child}), secs = secs}) }

@(private="file")
clone_ints :: proc(a: []int) -> []int {
    out := make([]int, len(a))
    copy(out, a)
    return out
}

bt_destroy :: proc(t: ^Bt_Tree) {
    for n in t.nodes { delete(n.children) }
    delete(t.nodes)
    t^ = {}
}

bt_instance_init :: proc(inst: ^Bt_Instance, t: ^Bt_Tree) {
    n := len(t.nodes)
    inst.cursor = make([]int, n)
    inst.counter = make([]int, n)
    inst.timer = make([]f32, n)
    inst.running = make([]bool, n)
    inst.trace = make([dynamic]int)
}

bt_instance_destroy :: proc(inst: ^Bt_Instance) {
    delete(inst.cursor); delete(inst.counter); delete(inst.timer); delete(inst.running); delete(inst.trace)
    inst^ = {}
}

// Abort a subtree: forget running children and partial progress (cooldown
// timers keep counting: they are time, not progress).
bt_reset :: proc(t: ^Bt_Tree, inst: ^Bt_Instance, node: int) {
    inst.cursor[node] = 0
    inst.counter[node] = 0
    inst.running[node] = false
    for c in t.nodes[node].children { bt_reset(t, inst, c) }
}

@(private="file")
bt_run :: proc(t: ^Bt_Tree, inst: ^Bt_Instance, node: int, user: rawptr, dt: f32) -> Bt_Status {
    n := &t.nodes[node]
    st: Bt_Status
    switch n.kind {
    case .Leaf:
        append(&inst.trace, node)
        st = n.leaf(user, dt)
    case .Sequence:
        st = .Success
        start := inst.cursor[node]
        for j in 0 ..< start {
            c := n.children[j]
            if t.nodes[c].kind == .Leaf && t.nodes[c].condition && bt_run(t, inst, c, user, dt) == .Failure {
                bt_reset(t, inst, node) // the guard no longer holds: abort the running child
                inst.running[node] = false
                return .Failure
            }
        }
        for i := start; i < len(n.children); i += 1 {
            s := bt_run(t, inst, n.children[i], user, dt)
            if s == .Running { inst.cursor[node] = i; st = .Running; break }
            if s == .Failure { st = .Failure; break }
        }
        if st != .Running { inst.cursor[node] = 0 }
    case .Selector:
        st = .Failure
        chosen := -1
        for c, i in n.children {
            s := bt_run(t, inst, c, user, dt)
            if s != .Failure { st = s; chosen = i; break }
        }
        // a higher-priority branch took over: abort the lower ones still running
        for c, i in n.children { if i != chosen && inst.running[c] { bt_reset(t, inst, c) } }
    case .Inverter:
        s := bt_run(t, inst, n.children[0], user, dt)
        st = s == .Running ? .Running : (s == .Success ? .Failure : .Success)
    case .Succeeder:
        s := bt_run(t, inst, n.children[0], user, dt)
        st = s == .Running ? .Running : .Success
    case .Repeat:
        st = .Running
        s := bt_run(t, inst, n.children[0], user, dt)
        if s == .Failure { inst.counter[node] = 0; st = .Failure }
        else if s == .Success {
            inst.counter[node] += 1
            if n.count > 0 && inst.counter[node] >= n.count { inst.counter[node] = 0; st = .Success }
        }
    case .Cooldown:
        if inst.timer[node] > 0 { st = .Failure } else {
            st = bt_run(t, inst, n.children[0], user, dt)
            if st == .Success { inst.timer[node] = n.secs }
        }
    }
    inst.running[node] = st == .Running
    return st
}

// One tick of the tree for one agent.
bt_tick :: proc(t: ^Bt_Tree, inst: ^Bt_Instance, user: rawptr, dt: f32) -> Bt_Status {
    clear(&inst.trace)
    for &tm in inst.timer { tm = max(tm - dt, 0) }
    return bt_run(t, inst, t.root, user, dt)
}

// ---------------------------------------------------------------------------
// Utility scoring
// ---------------------------------------------------------------------------

Utility_Curve :: enum u8 { Linear, Quadratic, Inverse_Quadratic, Logistic, Step }

// Maps x in [0, 1] to a score in [0, 1]. `k` shapes the curve: Logistic
// steepness (default 10), Step threshold.
utility_curve :: proc "contextless" (curve: Utility_Curve, x: f32, k: f32 = 0) -> f32 {
    x := min(max(x, 0), 1)
    y: f32
    switch curve {
    case .Linear:            y = x
    case .Quadratic:         y = x * x
    case .Inverse_Quadratic: y = 1 - (1 - x) * (1 - x)
    case .Logistic:          s := k != 0 ? k : 10; y = 1 / (1 + math.exp(-s * (x - 0.5)))
    case .Step:              y = x >= k ? 1 : 0
    }
    return min(max(y, 0), 1)
}

// Index of the best score; the current option keeps the job unless another
// beats it by more than `hysteresis` (absolute). Ties: lowest index.
utility_pick :: proc "contextless" (scores: []f32, current := -1, hysteresis: f32 = 0.1) -> int {
    best := -1
    for s, i in scores { if best < 0 || s > scores[best] { best = i } }
    if current >= 0 && current < len(scores) && best != current && scores[best] <= scores[current] + hysteresis { return current }
    return best
}
