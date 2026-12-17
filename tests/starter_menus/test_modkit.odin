package voidengine_test

// The mod kit starter (examples/modkit): the example mod's data patch changes
// exactly what it names and its script rule heals and spawns; a broken mod
// next to it is reported and a runaway script is stopped while the game
// plays on; an edited script reloads; the pilots win and lose with and
// without mods and reruns are identical; whole rounds play through the
// game's own bindings.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import mk "../../examples/modkit"
import testutil "../testutil"
import ve "voidengine:core"

@(private="file")
put :: proc(t: ^testing.T, dir, rel, text: string) {
    full := fmt.tprintf("%s/%s", dir, rel)
    last := strings.last_index_byte(full, '/')
    os.make_directory_all(full[:last])
    testing.expectf(t, os.write_entire_file(full, transmute([]u8)text) == nil, "write %s", full)
}

// The example mod, copied file by file into dir.
@(private="file")
copy_example :: proc(t: ^testing.T, dir: string) {
    src := mk.mods_dir_default()
    for rel in ([?]string{"ember_rules/mod.json", "ember_rules/data/game.json", "ember_rules/scripts/rules.vsc"}) {
        data, err := os.read_entire_file(fmt.tprintf("%s/%s", src, rel), context.temp_allocator)
        testing.expectf(t, err == nil, "read %s", rel)
        put(t, dir, rel, string(data))
    }
}

@(test)
test_modkit_example_mod :: proc(t: ^testing.T) {
    c := mk.mod_check(3, mk.mods_dir_default())
    testing.expectf(t, c.ok, "mod check: %s", c.why)
    testing.expect_value(t, c.active, 1)
    // the rule: five kills in a row heal 10
    s := new(mk.Sim)
    defer free(s)
    mk.sim_init(s, 3, mk.mods_dir_default())
    defer mk.sim_destroy(s)
    s.hp = 50
    for _ in 0 ..< 5 { mk.fire(s, "kill", ve.script_str("wisp")) }
    testing.expect_value(t, s.hp, 60)
    testing.expect_value(t, ve.mod_var_num(&s.rt, "heals"), 1)
    // a hit breaks the streak
    for _ in 0 ..< 4 { mk.fire(s, "kill", ve.script_str("wisp")) }
    mk.fire(s, "hurt", ve.script_num(10))
    mk.fire(s, "kill", ve.script_str("wisp"))
    testing.expect_value(t, s.hp, 60)
    // the second wave brings a scripted brute
    n := len(s.enemies)
    mk.fire(s, "wave", ve.script_num(2))
    testing.expect_value(t, len(s.enemies), n + 1)
    testing.expect(t, s.enemies[len(s.enemies) - 1].by_mod && s.kinds[s.enemies[len(s.enemies) - 1].kind].name == "brute", "an ember brute")
    testing.expect_value(t, len(s.rt.errors), 0)
}

@(test)
test_modkit_broken_and_runaway_mods :: proc(t: ^testing.T) {
    dir := testutil.test_tmpdir(t, "modkit_bad")
    copy_example(t, dir)
    put(t, dir, "broken/mod.json", `{"format": 1, "id": "broken", "version": `)
    put(t, dir, "badscript/mod.json", `{"format": 1, "id": "badscript", "version": "1.0", "scripts": ["b.vsc"]}`)
    put(t, dir, "badscript/b.vsc", "on kill(kind) {\n  $hp = $hp +\n}\n")
    put(t, dir, "spin/mod.json", `{"format": 1, "id": "spin", "version": "1.0", "scripts": ["s.vsc"]}`)
    put(t, dir, "spin/s.vsc", `on kill(kind) { while true { $spun = $spun + 1 } }`)
    put(t, dir, "cheat/mod.json", `{"format": 1, "id": "cheat", "version": "1.0", "scripts": ["c.vsc"]}`)
    put(t, dir, "cheat/c.vsc", `on wave(n) { $kills = 1000 }`)
    r := mk.play_run(1, true, dir)
    testing.expectf(t, r.outcome == .Win, "the game plays on past the bad mods: %v (%s)", r.outcome, r.why)
    s := new(mk.Sim)
    defer free(s)
    mk.sim_init(s, 1, dir)
    defer mk.sim_destroy(s)
    testing.expect_value(t, s.mods.found, 5)
    testing.expect_value(t, s.mods.scripts, 3) // ember_rules, spin, cheat; badscript does not compile
    report := strings.join(s.set.report[:], "\n", context.temp_allocator)
    testing.expectf(t, strings.contains(report, "badscript/b.vsc:3"), "the compile error is reported with its line: %s", report)
    testing.expect(t, s.set.mods[ve.mod_find(&s.set, "broken")].state == .Broken, "the bad manifest is reported")
    pl := mk.Pilot{good = true}
    for i := 0; i < 60 * 40 && s.outcome == .None; i += 1 { mk.sim_step(s, mk.pilot_input(&pl, s)) }
    testing.expect(t, s.rt.stats.faulted >= 1, "the runaway script was stopped for good")
    testing.expect_value(t, s.kills > 0 && ve.mod_var_num(&s.rt, "kills") == f64(s.kills), true) // $kills is the game's
    errs := strings.join(s.rt.errors[:], "\n", context.temp_allocator)
    testing.expectf(t, strings.contains(errs, "spin: stopped after") && strings.contains(errs, "$kills is read-only"), "errors: %s", errs)
    testing.expect(t, s.mod_heal > 0, "the example mod still ran")
}

@(test)
test_modkit_reload :: proc(t: ^testing.T) {
    dir := testutil.test_tmpdir(t, "modkit_reload")
    copy_example(t, dir)
    s := new(mk.Sim)
    defer free(s)
    mk.sim_init(s, 2, dir)
    defer mk.sim_destroy(s)
    testing.expect(t, !ve.mod_runtime_poll_reload(&s.rt), "nothing changed yet")
    put(t, dir, "ember_rules/scripts/rules.vsc", `on kill(kind) { $hp = $hp_max  say("Reloaded", 2) }`)
    testing.expect(t, ve.mod_runtime_poll_reload(&s.rt), "the edited script reloads")
    s.hp = 20
    mk.fire(s, "kill", ve.script_str("wisp"))
    testing.expect_value(t, s.hp, s.data.player.hp)
    // data changes play from the next round
    put(t, dir, "ember_rules/data/game.json", `{"player": {"hp": 150}}`)
    s2 := new(mk.Sim)
    defer free(s2)
    mk.sim_init(s2, 2, dir)
    defer mk.sim_destroy(s2)
    testing.expect_value(t, s2.data.player.hp, 150)
    testing.expect_value(t, len(s2.data.waves), 4) // the patch no longer adds a wave
}

@(test)
test_modkit_pilots_and_input :: proc(t: ^testing.T) {
    dir := mk.mods_dir_default()
    good := mk.play_run(1, true, dir)
    good2 := mk.play_run(1, true, dir)
    bad := mk.play_run(1, false, dir)
    plain := mk.play_run(1, true, "")
    testing.expectf(t, good.outcome == .Win, "the good pilot holds the keep: %v (%s)", good.outcome, good.why)
    testing.expect_value(t, good.waves, 5)
    testing.expectf(t, bad.outcome == .Lose && bad.why == "overrun", "the bad pilot is overrun: %v (%s)", bad.outcome, bad.why)
    testing.expectf(t, plain.outcome == .Win && plain.waves == 4 && plain.heal == 0, "without mods: %v, %d waves", plain.outcome, plain.waves)
    testing.expect_value(t, good.hash, good2.hash)
    ok, line := mk.input_check_line(1, dir)
    testing.expectf(t, ok, "input check: %s", line)
}

@(test)
test_modkit_clear_spawn_delays_victory :: proc(t: ^testing.T) {
    dir := testutil.test_tmpdir(t, "modkit_clear_spawn")
    copy_example(t, dir)
    put(t, dir, "clearspawn/mod.json", `{"format": 1, "id": "clearspawn", "version": "1.0", "scripts": ["clear.vsc"]}`)
    put(t, dir, "clearspawn/clear.vsc", `on clear(n) { spawn("wisp", 0) }`)
    s := new(mk.Sim)
    defer free(s)
    mk.sim_init(s, 1, dir)
    defer mk.sim_destroy(s)
    s.wave = len(s.data.waves)
    s.rest_t = 0
    clear(&s.enemies)
    clear(&s.queue)
    mk.sim_step(s, {})
    testing.expect(t, s.outcome != .Win && len(s.enemies) > 0)
}
