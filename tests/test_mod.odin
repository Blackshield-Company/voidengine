package voidengine_test

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(private="file")
put :: proc(t: ^testing.T, dir, rel, text: string) {
    full := fmt.tprintf("%s/%s", dir, rel)
    last := strings.last_index_byte(full, '/')
    os.make_directory_all(full[:last])
    testing.expectf(t, os.write_entire_file(full, transmute([]u8)text) == nil, "write %s", full)
}

@(private="file")
BASE :: `{"waves": {"count": 10, "hp": 20, "speed": 1.5}, "title": "Base", "drops": ["coin"]}`

// A mods folder: harder (1.0, data + script), tweaks (2.0, needs harder >= 1.0,
// data that collides with harder's), broken (bad manifest), lonely (needs a
// mod that is not there), badscript (does not compile), ping / pong (a load
// order cycle), and packed (a .vpak archive).
@(private="file")
make_mods :: proc(t: ^testing.T, dir: string) {
    put(t, dir, "harder/mod.json", `{"format": 1, "id": "harder", "name": "Harder", "version": "1.0.0",
        "data": {"rules.json": "data/rules.json"}, "scripts": ["main.vsc"]}`)
    put(t, dir, "harder/data/rules.json", `{"waves": {"hp": 40}, "drops": ["coin", "gem"]}`)
    put(t, dir, "harder/main.vsc", `
let waves = 0
on wave(n) {
    waves = waves + 1
    $score = $score + n * 10
    if n == 2 { say("Wave two", 2) emit("double", n * 2) }
}
on tick5() { $ticks = $ticks + 1 }
every("tick5", 0.5)
`)
    put(t, dir, "tweaks/mod.json", `{"format": 1, "id": "tweaks", "version": "2.0.0", "depends": ["harder>=1.0"],
        "data": {"rules.json": "rules_patch.json"}, "scripts": ["t.vsc"]}`)
    put(t, dir, "tweaks/rules_patch.json", `{"waves": {"hp": 30, "count": null}, "title": "Tweaked"}`)
    put(t, dir, "tweaks/t.vsc", `on double(x) { $doubled = x }`)
    put(t, dir, "broken/mod.json", `{"format": 1, "id": "broken", "version": `)
    put(t, dir, "lonely/mod.json", `{"format": 1, "id": "lonely", "version": "1.0", "depends": ["nowhere"]}`)
    put(t, dir, "badscript/mod.json", `{"format": 1, "id": "badscript", "version": "0.1", "scripts": ["b.vsc"]}`)
    put(t, dir, "badscript/b.vsc", "on wave(n) {\n  $score = $score +\n}\n")
    put(t, dir, "ping/mod.json", `{"format": 1, "id": "ping", "version": "1", "after": ["pong"]}`)
    put(t, dir, "pong/mod.json", `{"format": 1, "id": "pong", "version": "1", "after": ["ping"]}`)
    // an archive: built from a folder outside the mods folder
    src := fmt.tprintf("%s_src", dir)
    put(t, src, "packed/mod.json", `{"format": 1, "id": "packed", "version": "1.1", "priority": 5, "data": {"rules.json": "p.json"}}`)
    put(t, src, "packed/p.json", `{"waves": {"speed": 2}}`)
    _, ok := engine.asset_pack_build(fmt.tprintf("%s/packed", src), {"."}, fmt.tprintf("%s/packed.vpak", dir))
    testing.expect(t, ok, "archive built")
    os.remove_all(src)
}

@(private="file")
state_of :: proc(ms: ^engine.Mod_Set, id: string) -> engine.Mod_State {
    for m in ms.mods { if m.manifest.id == id { return m.state } }
    return .Broken
}

@(test)
test_mod_set :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "mods")
    make_mods(t, dir)
    ms: engine.Mod_Set
    defer engine.mod_set_destroy(&ms)
    n := engine.mod_set_scan(&ms, dir)
    testing.expect_value(t, n, 8)
    testing.expect_value(t, state_of(&ms, "harder"), engine.Mod_State.Ok)
    testing.expect_value(t, state_of(&ms, "tweaks"), engine.Mod_State.Ok)
    testing.expect_value(t, state_of(&ms, "packed"), engine.Mod_State.Ok)
    testing.expect_value(t, state_of(&ms, "broken"), engine.Mod_State.Broken)
    testing.expect_value(t, state_of(&ms, "lonely"), engine.Mod_State.Missing_Dependency)
    testing.expect_value(t, state_of(&ms, "ping"), engine.Mod_State.Cycle)
    testing.expect_value(t, state_of(&ms, "pong"), engine.Mod_State.Cycle)
    // order: badscript (0, its manifest is fine), harder before tweaks (dependency), packed last (priority 5)
    ids := make([dynamic]string, context.temp_allocator)
    for i in ms.order { append(&ids, ms.mods[i].manifest.id) }
    testing.expectf(t, len(ids) == 4 && ids[0] == "badscript" && ids[1] == "harder" && ids[2] == "tweaks" && ids[3] == "packed", "order %v", ids)
    report := strings.join(ms.report[:], "\n", context.temp_allocator)
    testing.expectf(t, strings.contains(report, "lonely: needs nowhere, which is not installed"), "report: %s", report)
    testing.expectf(t, strings.contains(report, "ping: its load order has a cycle"), "report: %s", report)
    testing.expectf(t, strings.contains(report, "broken: "), "report: %s", report)
    // data: patches in order, the conflict on waves.hp reported
    text, ok := engine.mod_data(&ms, "rules.json", transmute([]u8)string(BASE))
    defer delete(text)
    testing.expect(t, ok, "merged")
    Rules :: struct { waves: struct { count, hp: int, speed: f32 }, title: string, drops: []string }
    r: Rules
    testing.expect(t, json.unmarshal(transmute([]u8)text, &r, allocator = context.temp_allocator) == nil, "merged JSON reads back")
    testing.expect_value(t, r.waves.hp, 30)      // harder 40, then tweaks 30
    testing.expect_value(t, r.waves.count, 0)    // deleted by tweaks (null)
    testing.expect_value(t, r.waves.speed, 2)    // the archive
    testing.expect_value(t, r.title, "Tweaked")
    testing.expect(t, len(r.drops) == 2 && r.drops[1] == "gem", "arrays replace")
    testing.expect_value(t, len(ms.conflicts), 1)
    if len(ms.conflicts) == 1 {
        c := ms.conflicts[0]
        testing.expect(t, c.key == "waves.hp" && c.first == "harder" && c.second == "tweaks" && c.file == "rules.json", "conflict named")
    }
    // switching harder off turns tweaks off with it; the switches persist
    engine.mod_enable(&ms, "harder", false)
    testing.expect_value(t, state_of(&ms, "harder"), engine.Mod_State.Disabled)
    testing.expect_value(t, state_of(&ms, "tweaks"), engine.Mod_State.Missing_Dependency)
    cfg := test_tmpfile(dir, "mods-config.json")
    testing.expect(t, engine.mod_config_write(&ms, cfg), "config written")
    ms2: engine.Mod_Set
    defer engine.mod_set_destroy(&ms2)
    testing.expect(t, engine.mod_config_read(&ms2, cfg), "config read")
    engine.mod_set_scan(&ms2, dir)
    testing.expect_value(t, state_of(&ms2, "harder"), engine.Mod_State.Disabled)
    text2, _ := engine.mod_data(&ms2, "rules.json", transmute([]u8)string(BASE))
    defer delete(text2)
    testing.expect(t, strings.contains(text2, `"hp": 20`), "without harder and tweaks the base hp stays")
    engine.mod_enable(&ms2, "harder", true)
    testing.expect_value(t, state_of(&ms2, "tweaks"), engine.Mod_State.Ok)
    // a mod data file that is not JSON: skipped, reported, the rest applies
    put(t, dir, "harder/data/rules.json", `{"waves": {"hp": `)
    text3, ok3 := engine.mod_data(&ms2, "rules.json", transmute([]u8)string(BASE))
    defer delete(text3)
    testing.expect(t, ok3 && strings.contains(text3, `"hp": 30`), "tweaks still applies")
    testing.expect_value(t, state_of(&ms2, "harder"), engine.Mod_State.Broken)
}

@(test)
test_mod_runtime :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "modrt")
    make_mods(t, dir)
    ms: engine.Mod_Set
    defer engine.mod_set_destroy(&ms)
    engine.mod_set_scan(&ms, dir)
    rt: engine.Mod_Runtime
    defer engine.mod_runtime_destroy(&rt)
    engine.mod_runtime_init(&rt, &ms)
    engine.mod_var_set(&rt, "score", engine.script_num(0))
    engine.mod_var_set(&rt, "lives", engine.script_num(3), locked = true)
    running := engine.mod_runtime_load(&rt)
    testing.expect_value(t, running, 2) // harder and tweaks; badscript does not compile
    testing.expect_value(t, state_of(&ms, "badscript"), engine.Mod_State.Broken)
    report := strings.join(ms.report[:], "\n", context.temp_allocator)
    testing.expectf(t, strings.contains(report, "badscript/b.vsc:3: expected a value"), "compile error reported: %s", report)
    // game events and the game variables
    engine.mod_runtime_tick(&rt, 0.1)
    engine.mod_runtime_fire(&rt, "wave", engine.script_num(1))
    engine.mod_runtime_fire(&rt, "wave", engine.script_num(2))
    testing.expect_value(t, engine.mod_var_num(&rt, "score"), 30)
    testing.expect_value(t, len(rt.messages), 1)
    testing.expect(t, len(rt.messages) == 1 && rt.messages[0].text == "Wave two" && rt.messages[0].mod == "harder", "say")
    testing.expect_value(t, len(rt.emitted), 1)
    // emitted events reach other mods' handlers on the next tick
    testing.expect_value(t, engine.mod_var_num(&rt, "doubled"), 0)
    engine.mod_runtime_tick(&rt, 0.1)
    testing.expect_value(t, engine.mod_var_num(&rt, "doubled"), 4)
    // timers: every 0.5 s
    for _ in 0 ..< 20 { engine.mod_runtime_tick(&rt, 0.1) }
    testing.expectf(t, engine.mod_var_num(&rt, "ticks") >= 4 && engine.mod_var_num(&rt, "ticks") <= 5, "timer fired %v times", engine.mod_var_num(&rt, "ticks"))
    testing.expect(t, len(rt.messages) == 0, "the message timed out")
    // a read-only variable
    put(t, dir, "cheat/mod.json", `{"format": 1, "id": "cheat", "version": "1", "scripts": ["c.vsc"]}`)
    put(t, dir, "cheat/c.vsc", `on wave(n) { $lives = 99 }`)
    // reload: the new mod is found, harder's script changed, the variables stay
    put(t, dir, "harder/main.vsc", `on wave(n) { $score = $score + 1000 }`)
    testing.expect(t, engine.mod_runtime_poll_reload(&rt), "reloaded")
    testing.expect(t, !engine.mod_runtime_poll_reload(&rt), "nothing changed since")
    testing.expect_value(t, engine.mod_var_num(&rt, "score"), 30)
    engine.mod_runtime_tick(&rt, 0.1)
    engine.mod_runtime_fire(&rt, "wave", engine.script_num(3))
    testing.expect_value(t, engine.mod_var_num(&rt, "score"), 1030)
    testing.expect_value(t, engine.mod_var_num(&rt, "lives"), 3)
    errs := strings.join(rt.errors[:], "\n", context.temp_allocator)
    testing.expectf(t, strings.contains(errs, "cheat: cheat/c.vsc:1: $lives is read-only"), "errors: %s", errs)
}

@(test)
test_mod_runaway_script :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "modrun")
    put(t, dir, "spin/mod.json", `{"format": 1, "id": "spin", "version": "1", "scripts": ["s.vsc"]}`)
    put(t, dir, "spin/s.vsc", `on wave(n) { while true { $x = $x + 1 } }`)
    put(t, dir, "good/mod.json", `{"format": 1, "id": "good", "version": "1", "scripts": ["g.vsc"]}`)
    put(t, dir, "good/g.vsc", `on wave(n) { $score = $score + 1 }`)
    ms: engine.Mod_Set
    defer engine.mod_set_destroy(&ms)
    engine.mod_set_scan(&ms, dir)
    rt: engine.Mod_Runtime
    defer engine.mod_runtime_destroy(&rt)
    limits := engine.script_limits_default()
    limits.instructions = 3000
    limits.max_errors = 3
    engine.mod_runtime_init(&rt, &ms, limits = limits)
    testing.expect_value(t, engine.mod_runtime_load(&rt), 2)
    for i in 0 ..< 5 {
        engine.mod_runtime_tick(&rt, 1.0 / 60)
        engine.mod_runtime_fire(&rt, "wave", engine.script_num(f64(i)))
    }
    testing.expect_value(t, engine.mod_var_num(&rt, "score"), 5) // the good mod ran every time
    testing.expect(t, rt.stats.stopped == 3, "the runaway was stopped three times, then faulted")
    testing.expect_value(t, rt.stats.faulted, 1)
    errs := strings.join(rt.errors[:], "\n", context.temp_allocator)
    testing.expectf(t, strings.contains(errs, "spin: stopped after 3 errors"), "errors: %s", errs)
}

@(test)
test_mod_string_self_assignment :: proc(t: ^testing.T) {
    previous := context.allocator
    poison: Poison_Allocator
    context.allocator = poison_allocator(&poison, previous)
    defer { context.allocator = previous }
    rt: engine.Mod_Runtime
    defer engine.mod_runtime_destroy(&rt)
    engine.mod_var_set(&rt, "text", {kind = .Str, s = "abc"})
    old := rt.vars["text"]
    engine.mod_var_set(&rt, "text", old)
    got := rt.vars["text"]
    testing.expect(t, got.kind == .Str && got.s == "abc")
}

@(test)
test_mod_failed_script_timers_and_cancel :: proc(t: ^testing.T) {
    dir := test_tmpdir(t, "modtimer")
    put(t, dir, "bad/mod.json", `{"format": 1, "id": "bad", "version": "1", "scripts": ["bad.vsc"]}`)
    put(t, dir, "bad/bad.vsc", `timer("stale", 0.05) let broken = 1 / 0`)
    put(t, dir, "good/mod.json", `{"format": 1, "id": "good", "version": "1", "scripts": ["good.vsc"]}`)
    put(t, dir, "good/good.vsc", `
on stale() { $fired = 1 }
on a() { cancel("a") $a = $a + 1 }
on b() { $b = $b + 1 }
every("a", 0.05)
every("b", 0.05)
`)
    ms: engine.Mod_Set
    defer engine.mod_set_destroy(&ms)
    engine.mod_set_scan(&ms, dir)
    rt: engine.Mod_Runtime
    defer engine.mod_runtime_destroy(&rt)
    engine.mod_runtime_init(&rt, &ms)
    testing.expect_value(t, engine.mod_runtime_load(&rt), 1)
    testing.expect_value(t, len(rt.timers), 2)
    for timer in rt.timers { testing.expect(t, timer.name != "stale", "a failed script leaves no timer") }
    engine.mod_runtime_tick(&rt, 0.1)
    testing.expect_value(t, engine.mod_var_num(&rt, "fired"), 0)
    testing.expect_value(t, engine.mod_var_num(&rt, "a"), 1)
    testing.expect_value(t, engine.mod_var_num(&rt, "b"), 1)
    testing.expect(t, len(rt.timers) == 1 && rt.timers[0].name == "b")
}
