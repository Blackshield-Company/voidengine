package voidengine_test

import "core:strings"
import "core:testing"
import engine "../src/core"

@(private="file")
Test_Game :: struct { vars: map[string]f64, spawned: int }

@(private="file")
test_host :: proc(h: ^engine.Script_Host) {
    engine.script_host_std(h)
    engine.script_host_add(h, "spawn", proc(vm: ^engine.Script_VM, a: []engine.Script_Value) -> (engine.Script_Value, string) {
        g := (^Test_Game)(vm.user)
        if a[0].kind != .Str { return {}, "kind must be a string" }
        g.spawned += 1
        return engine.script_num(f64(g.spawned)), ""
    }, 1, 4, "spawn(kind, x, y, z)")
    h.get_var = proc(vm: ^engine.Script_VM, name: string) -> engine.Script_Value {
        g := (^Test_Game)(vm.user)
        return engine.script_num(g.vars[name])
    }
    h.set_var = proc(vm: ^engine.Script_VM, name: string, v: engine.Script_Value) -> string {
        g := (^Test_Game)(vm.user)
        if v.kind != .Num { return "game variables here are numbers" }
        g.vars[name] = v.n
        return ""
    }
}

@(private="file")
SRC :: `
# globals and functions
let count = 0
let name = "wave"
fn fib(n) {
    if n < 2 { return n }
    return fib(n - 1) + fib(n - 2)
}
fn sum_to(n) {
    let s = 0
    let i = 0
    while true {
        i = i + 1
        if i > n { break }
        if i % 2 == 0 { continue }
        s = s + i     # odd numbers only
    }
    return s
}
fn grade(x) {
    if x >= 90 { return "a" } elif x >= 50 { return "b" } else { return "c" }
}
fn logic() {
    # and / or short-circuit: the right side would fail if run
    let a = false and (1 / 0)
    let b = true or (1 / 0)
    return not a and b and (nil == nil) and ("x" != "y") and not (3 < 2)
}
on wave(n) {
    count = count + 1
    $score = $score + n * 10
    spawn("raider", 1, 2, 3)
}
count = 100 - 100   # the top level runs once
`

@(test)
test_script_language :: proc(t: ^testing.T) {
    game: Test_Game
    defer delete(game.vars)
    host: engine.Script_Host
    defer engine.script_host_destroy(&host)
    test_host(&host)
    vm: engine.Script_VM
    vm.user = &game
    err := engine.script_vm_init(&vm, SRC, "test.vsc", &host)
    defer engine.script_vm_destroy(&vm)
    testing.expectf(t, err == "", "compiles and runs: %s", err)
    r, e := engine.script_call(&vm, "fib", engine.script_num(15))
    testing.expect(t, e == "" && r.kind == .Num && r.n == 610, "fib(15) = 610")
    engine.script_tick_begin(&vm)
    r, e = engine.script_call(&vm, "sum_to", engine.script_num(10))
    testing.expect(t, e == "" && r.n == 25, "1+3+5+7+9")
    r, _ = engine.script_call(&vm, "grade", engine.script_num(95))
    testing.expect(t, r.kind == .Str && r.s == "a", "grade a")
    r, _ = engine.script_call(&vm, "grade", engine.script_num(60))
    testing.expect(t, r.s == "b", "grade b")
    r, _ = engine.script_call(&vm, "grade", engine.script_num(10))
    testing.expect(t, r.s == "c", "grade c")
    engine.script_tick_begin(&vm)
    r, e = engine.script_call(&vm, "logic")
    testing.expectf(t, e == "" && r.kind == .Bool && r.b, "logic: %v %s", r, e)
    for n in 1 ..= 3 {
        engine.script_tick_begin(&vm)
        testing.expect_value(t, engine.script_fire(&vm, "wave", engine.script_num(f64(n))), "")
    }
    testing.expect_value(t, game.vars["score"], 60)
    testing.expect_value(t, game.spawned, 3)
    testing.expect_value(t, vm.globals[0].n, 3) // count: reset by the top level, then three waves
    testing.expect_value(t, engine.script_fire(&vm, "no_such_event"), "")
    // strings: join with numbers, compare
    vm2: engine.Script_VM
    vm2.user = &game
    testing.expect_value(t, engine.script_vm_init(&vm2, `fn f(x) { return "n=" + str(x) + "/" + 2.5 }  fn g() { return "abc" < "abd" }`, "s.vsc", &host), "")
    defer engine.script_vm_destroy(&vm2)
    r, _ = engine.script_call(&vm2, "f", engine.script_num(7))
    testing.expect(t, r.kind == .Str && r.s == "n=7/2.5", "string join")
    r, _ = engine.script_call(&vm2, "g")
    testing.expect(t, r.b, "string compare")
}

@(test)
test_script_compile_errors :: proc(t: ^testing.T) {
    host: engine.Script_Host
    defer engine.script_host_destroy(&host)
    test_host(&host)
    cases := [?]struct { src, want: string }{
        {"let x = 1\nlet y = 2\nexplode(3)", "c.vsc:3: unknown function \"explode\""},
        {"fn f() { return q }", "c.vsc:1: unknown name \"q\""},
        {"fn f(a, b) { return a }\nlet z = f(1)", "c.vsc:2: f takes 2 arguments, given 1"},
        {"let s = \"open", "c.vsc:1: unterminated string"},
        {"on x() {\n  if true {\n}", "c.vsc:3: expected '}'"},
        {"let a = 1 +", "c.vsc:1: expected a value"},
        {"break", "c.vsc:1: break outside a loop"},
        {"spawn()", "c.vsc:1: spawn takes 1 to 4 arguments, given 0"},
        {"y = 3", "c.vsc:1: unknown name \"y\" (declare it with let)"},
        {"let x = 5 @ 2", "c.vsc:1: unexpected character \"@\""},
    }
    for c in cases {
        vm: engine.Script_VM
        err := engine.script_vm_init(&vm, c.src, "c.vsc", &host)
        testing.expectf(t, strings.has_prefix(err, c.want), "%q: got %q, want %q", c.src, err, c.want)
        engine.script_vm_destroy(&vm)
    }
}

@(test)
test_script_limits :: proc(t: ^testing.T) {
    game: Test_Game
    defer delete(game.vars)
    host: engine.Script_Host
    defer engine.script_host_destroy(&host)
    test_host(&host)
    src := `
let n = 0
on spin() { while true { n = n + 1 } }
on deep(k) { return deep2(k) }
fn deep2(k) { return deep2(k + 1) }
on grow() { let s = "xxxxxxxxxxxxxxxx" while true { s = s + s } }
on div() { return 1 / 0 }
on types() { return "a" - 1 }
on ok() { n = n + 1 }
`
    vm: engine.Script_VM
    vm.user = &game
    limits := engine.script_limits_default()
    limits.instructions = 5000
    limits.max_errors = 5
    testing.expect_value(t, engine.script_vm_init(&vm, src, "lim.vsc", &host, limits), "")
    defer engine.script_vm_destroy(&vm)
    // an endless loop is stopped at the budget, the host carries on
    engine.script_tick_begin(&vm)
    e := engine.script_fire(&vm, "spin")
    testing.expectf(t, strings.contains(e, "instruction budget (5000 a tick) exceeded"), "stopped: %s", e)
    testing.expect(t, vm.stats.tick_instructions <= 5000, "within the budget")
    testing.expect(t, !vm.faulted, "one error does not fault the script")
    testing.expect_value(t, vm.stats.stopped, 1)
    // within budget: runs (budget refills next tick)
    engine.script_tick_begin(&vm)
    testing.expect_value(t, engine.script_fire(&vm, "ok"), "")
    testing.expect(t, vm.stats.tick_instructions < 50, "a short handler is cheap")
    engine.script_tick_begin(&vm)
    e = engine.script_fire(&vm, "deep", engine.script_num(0))
    testing.expectf(t, strings.contains(e, "nested too deep") || strings.contains(e, "stack full"), "recursion stopped: %s", e)
    engine.script_tick_begin(&vm)
    e = engine.script_fire(&vm, "grow")
    testing.expectf(t, strings.contains(e, "memory budget") || strings.contains(e, "string longer"), "memory stopped: %s", e)
    engine.script_tick_begin(&vm)
    e = engine.script_fire(&vm, "div")
    testing.expectf(t, strings.contains(e, "lim.vsc:7: division by zero"), "div: %s", e)
    testing.expect(t, !vm.faulted, "four errors: still running")
    engine.script_tick_begin(&vm)
    e = engine.script_fire(&vm, "types")
    testing.expectf(t, strings.contains(e, "needs numbers"), "types: %s", e)
    testing.expect(t, vm.faulted, "five errors: faulted")
    testing.expect_value(t, engine.script_fire(&vm, "ok"), "") // a faulted script runs nothing
    testing.expect_value(t, len(vm.errors), 5)
    // the measurement helper runs both loops
    vm3: engine.Script_VM
    testing.expect_value(t, engine.script_vm_init(&vm3, "fn loop() { let i = 0 while i < 1000 { i = i + 1 } }", "b.vsc", &host), "")
    defer engine.script_vm_destroy(&vm3)
    with_ns, without_ns, ins := engine.script_bench_check(&vm3, "loop", 4)
    testing.expect(t, ins > 4000 && with_ns > 0 && without_ns > 0, "bench measured")
}

@(test)
test_script_rand_deterministic :: proc(t: ^testing.T) {
    host: engine.Script_Host
    defer engine.script_host_destroy(&host)
    test_host(&host)
    src := "fn r() { return rand(0, 100) + randi(1, 6) * 1000 }"
    a, b, c: engine.Script_VM
    engine.script_vm_init(&a, src, "r", &host, seed = 9)
    engine.script_vm_init(&b, src, "r", &host, seed = 9)
    engine.script_vm_init(&c, src, "r", &host, seed = 10)
    defer { engine.script_vm_destroy(&a); engine.script_vm_destroy(&b); engine.script_vm_destroy(&c) }
    same, diff := true, false
    for _ in 0 ..< 8 {
        x, _ := engine.script_call(&a, "r")
        y, _ := engine.script_call(&b, "r")
        z, _ := engine.script_call(&c, "r")
        if x.n != y.n { same = false }
        if x.n != z.n { diff = true }
    }
    testing.expect(t, same, "same seed, same numbers")
    testing.expect(t, diff, "another seed, other numbers")
}

@(test)
test_script_string_self_assignment :: proc(t: ^testing.T) {
    host: engine.Script_Host
    defer engine.script_host_destroy(&host)
    test_host(&host)
    previous := context.allocator
    poison: Poison_Allocator
    context.allocator = poison_allocator(&poison, previous)
    defer { context.allocator = previous }
    vm: engine.Script_VM
    err := engine.script_vm_init(&vm, `let s = "abc" s = s fn get() { return s }`, "self.vsc", &host)
    defer engine.script_vm_destroy(&vm)
    testing.expectf(t, err == "", "self-assignment runs: %s", err)
    r, call_err := engine.script_call(&vm, "get")
    testing.expect(t, call_err == "" && r.kind == .Str && r.s == "abc")
}
